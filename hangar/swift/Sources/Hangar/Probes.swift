import Metal
import simd

// Hangar — Room probes: one cube capture per room, filtered for roughness, as each surface's reflection
// (probes.js).
//
// wetplan.planProbes places one probe per room at eye height (small rooms, such as sills, doors and single
// steps, share the nearest); each probe renders the scene into a 128 px half-float cube (the slime layer
// included, its mirror off) and filters it into the probe's own slices of one cube array. Re-bakes reuse
// those slices, so an index handed out stays valid and items never need touching again: queue() marks probes
// dirty (nearest to a point first) and the scene bakes one per frame, so a re-bake (Emergency Power settling,
// materials arriving) costs no stall.
//
// Where the web version runs three's PMREMGenerator (its own packed layout and blur table), the port keeps a
// plain mip chain per probe: level m is the capture convolved with the GGX lobe of roughness m / 5
// (`probeFilterFragment`), and a surface reads the level its roughness asks for (`probeSample`).

let PROBE_SIZE = 128
/// 128, 64, 32, 16, 8, 4: roughness 0, 0.2, ..., 1.
let PROBE_MIPS = 6

final class ProbeMap {
    let probes: [Probe]
    let bySector: [String: Int]
    /// The capture: a cube with mipmaps (the filter reads the level that matches each sample's solid angle).
    let capture: MTLTexture
    let captureDepth: MTLTexture
    /// Every probe, filtered: a cube array of `probes.count` cubes.
    let array: MTLTexture
    private(set) var dirty: [Int] = []
    var bakes = 0

    init(_ level: Level) {
        let plan = planProbes(level)
        probes = plan.probes
        bySector = plan.bySector
        let device = GPU.shared.device
        let c = MTLTextureDescriptor.textureCubeDescriptor(pixelFormat: GPU.sceneFormat, size: PROBE_SIZE, mipmapped: true)
        c.usage = [.renderTarget, .shaderRead]
        c.storageMode = .private
        capture = device.makeTexture(descriptor: c)!
        capture.label = "probe-capture"
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: GPU.depthFormat, width: PROBE_SIZE, height: PROBE_SIZE, mipmapped: false)
        d.usage = .renderTarget
        d.storageMode = .private
        captureDepth = device.makeTexture(descriptor: d)!
        array = ProbeMap.cubeArray(count: max(1, probes.count), size: PROBE_SIZE, mips: PROBE_MIPS)
        array.label = "probes"
    }

    static func cubeArray(count: Int, size: Int, mips: Int) -> MTLTexture {
        let a = MTLTextureDescriptor()
        a.textureType = .typeCubeArray
        a.pixelFormat = GPU.sceneFormat
        a.width = size
        a.height = size
        a.arrayLength = count
        a.mipmapLevelCount = mips
        a.usage = [.renderTarget, .shaderRead]
        a.storageMode = .private
        return GPU.shared.device.makeTexture(descriptor: a)!
    }

    /// The probe index for a sector, or nil.
    func index(for sectorId: String) -> Int? { bySector[sectorId] }

    /// Mark every probe for re-baking, nearest to `near` first.
    func queue(near: (x: Double, z: Double)? = nil) {
        let order = probes.enumerated().map { i, p in (near.map { hypot(p.x - $0.x, p.z - $0.z) } ?? Double(i), i) }
        dirty = order.sorted { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }.map { $0.1 }
    }

    /// The next queued probe to bake, if any.
    func next() -> Int? { dirty.isEmpty ? nil : dirty.removeFirst() }

    func clearQueue() { dirty.removeAll() }

    /// GPU bytes of the capture and the array (for `--stats`).
    var bytes: Int {
        let face = PROBE_SIZE * PROBE_SIZE * 8
        return face * 6 * 4 / 3 + PROBE_SIZE * PROBE_SIZE * 4 + probes.count * face * 6 * 4 / 3
    }
}
