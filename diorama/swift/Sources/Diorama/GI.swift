import Metal
import simd

// Diorama — global illumination: light that has bounced, and what the shiny things reflect (gi.js).
//
// A lamp lights a surface only with light that comes straight from it. In a closed box that is most of
// the way to wrong: the underside of a graphics card is lit by the floor it lights, a heatsink in shadow is lit
// by the wall beside it, and everything takes the colour of what is near it. This module supplies the missing
// light, measured from the scene itself and kept up to date while it runs.
//
// Diffuse: an irradiance volume.
//   A grid of probes fills the box. At each one the scene is rendered into a small cube map (what light
//   arrives at this point from every direction), which is reduced to four numbers per colour channel: the
//   light's average and its lean along x, y and z (order-1 spherical harmonics, convolved with the cosine
//   lobe, so what is stored is irradiance as a linear function of the surface normal). Those go into a 3D
//   texture; a surface looks its own irradiance up there, interpolated between the eight probes round it.
//
//   The probes see surfaces lit by the lamps AND by the volume as it stood a moment ago, so every pass round
//   the grid adds another bounce, and the light converges on the full multi-bounce answer. A few probes are
//   redone each frame, for ever: when an LED changes colour the bounced light follows within a second or so.
//
// Specular: one reflection cube.
//   A cube map rendered from the middle of the box, one face a frame, with mip levels standing in for
//   roughness. Because the box is small and the viewer's head moves, the lookup is parallax-corrected against
//   the box's own walls (a reflected ray is followed to the wall it would hit, and the cube is asked for
//   THAT point), so reflections slide over the metal as they should when the head moves. A reflection is
//   also held down where the volume says little light arrives, which keeps a bright wall from shining out of
//   a crevice that cannot see it.
//
// Both are applied in the standard material's shader (`Material.gi`, set by `patch`), so they obey its BRDF,
// its roughness and metalness maps and its energy conservation. The drawing itself (the probes' cube maps, the
// reduction, the reflection cube's faces) is `Renderer.updateGI`, which does a frame's share each frame.

final class GI {
    static let probeFace = 32   // pixels across one face of a probe's cube map
    static let envFace = 256

    let min: V3, size: V3
    let counts: (Int, Int, Int)
    let total: Int
    let reflectBoxMin: V3, reflectBoxMax: V3
    let probeLayers: UInt32, envLayers: UInt32
    let near: Float, far: Float
    let envPosition: V3
    /// How far off a surface its irradiance is looked up (`giBias`).
    var bias: Float

    private(set) var cursor = 0
    private(set) var sweeps = 0
    var envFaceIndex = 0
    var envPrimed = false
    /// Sweeps still to be done at full speed (the first few, and after a change of lighting).
    private(set) var hurry = 3
    private(set) var giOn: Float = 0
    var giEnvOn: Float = 0
    /// Probes to redo this frame when nothing is pressing; nil until the scene asks (`update`).
    private(set) var pending: Int?

    // The volume: 4 coefficient blocks side by side along x. Two copies: surfaces read one while probes are
    // written into the other, and they swap at the end of each pass round the grid.
    private(set) var front: MTLTexture
    private(set) var back: MTLTexture
    let probeTarget: MTLTexture
    let probeDepth: MTLTexture
    // Two reflection cubes: surfaces read one while the other is redrawn a face at a time (a material cannot
    // sample the texture it is being rendered into), and they swap when all six faces are done.
    private(set) var envFront: MTLTexture
    private(set) var envTarget: MTLTexture
    let envDepth: MTLTexture

    /// - Parameters:
    ///   - min, max: the box the probes fill (world metres)
    ///   - counts: probes along x, y, z
    ///   - reflectBoxMax: the far corner reflections are followed to (the open, glass side reaches out into the room)
    ///   - probeLayers, envLayers: the layers the probes and the reflection cube draw
    init(min: V3, max: V3, counts: (Int, Int, Int), reflectBoxMax: V3? = nil, probeLayers: [Int] = [0], envLayers: [Int] = [0]) {
        self.min = min
        size = max - min
        self.counts = counts
        total = counts.0 * counts.1 * counts.2
        reflectBoxMin = min
        self.reflectBoxMax = reflectBoxMax ?? max
        self.probeLayers = probeLayers.reduce(0) { $0 | (1 << UInt32($1)) }
        self.envLayers = envLayers.reduce(0) { $0 | (1 << UInt32($1)) }
        near = Swift.min(size.x, size.y, size.z) * 0.004
        far = size.length * 12
        envPosition = min + size * 0.5
        bias = Swift.min(size.x / Float(counts.0), size.y / Float(counts.1), size.z / Float(counts.2)) * 0.35
        let gpu = GPU.shared
        func volume() -> MTLTexture {
            let t = gpu.target(GPU.sceneFormat, width: counts.0 * 4, height: counts.1, depth: Swift.max(counts.2, 2))
            return t
        }
        front = volume(); back = volume()
        probeTarget = gpu.target(GPU.sceneFormat, width: GI.probeFace, height: GI.probeFace, cube: true, mipmapped: true)
        probeDepth = gpu.target(GPU.depthFormat, width: GI.probeFace, height: GI.probeFace)
        envFront = gpu.target(GPU.sceneFormat, width: GI.envFace, height: GI.envFace, cube: true, mipmapped: true)
        envTarget = gpu.target(GPU.sceneFormat, width: GI.envFace, height: GI.envFace, cube: true, mipmapped: true)
        envDepth = gpu.target(GPU.depthFormat, width: GI.envFace, height: GI.envFace)
    }

    /// Makes a standard material take its indirect light from this volume and cube.
    @discardableResult func patch(_ material: Material) -> Material { material.gi = true; return material }

    /// Lighting changed in a way a slow follow would show (a mode switch): redo the grid at full speed for a while.
    func rush(_ sweeps: Int = 2) { hurry = Swift.max(hurry, sweeps) }

    /// Where probe number i stands.
    func probePosition(_ i: Int) -> V3 {
        let (nx, ny, nz) = counts
        let x = i % nx, y = (i / nx) % ny, z = i / (nx * ny)
        return V3(min.x + (Float(x) + 0.5) / Float(nx) * size.x, min.y + (Float(y) + 0.5) / Float(ny) * size.y, min.z + (Float(z) + 0.5) / Float(nz) * size.z)
    }

    /// The texel of the volume probe i's coefficient `c` is kept in: (x, y, slice).
    func texel(_ i: Int, _ c: Int) -> (Int, Int, Int) {
        let (nx, ny, _) = counts
        return (c * nx + i % nx, (i / nx) % ny, i / (nx * ny))
    }

    /// Asks for a frame's share of the work before the next frame is drawn: some probes and one face of the
    /// reflection cube. `budget` is how many probes to redo when nothing is pressing.
    func update(_ budget: Int = 2) { pending = budget }

    /// How many probes to do now (and the request is taken).
    func take() -> Int? {
        guard let budget = pending else { return nil }
        pending = nil
        return hurry > 0 ? Int((Float(total) / 10).rounded(.up)) : budget
    }

    /// One probe has been written into the back volume.
    func advance() {
        cursor += 1
        if cursor >= total {
            cursor = 0; sweeps += 1
            if hurry > 0 { hurry -= 1 }
            swap(&front, &back)
            giOn = 1
        }
    }

    func swapEnv() { swap(&envFront, &envTarget) }

    /// The roughest mip a reflection is read at (`giEnvMip`).
    var envMip: Float { log2(Float(GI.envFace)) - 1 }
}
