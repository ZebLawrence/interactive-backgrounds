import Foundation
import Metal
import simd

// The sea (ocean.js): three spectral cascades inverse-transformed on the GPU every frame, drawn on
// a clipmap centred on the boat, and shaded against the same atmosphere as the sky.
//
// The maths is in OceanSpec.swift (the spectrum, checked against the Douglas scale and Cox-Munk) and
// Fft.swift (the transform, checked against a direct one). What is here is the plumbing and the look.
//
// Per frame, for each of the three cascades:
//   spectrum   h0(k) and its partner evolve by e^{i w(k) t} into four complex fields, written to
//              two RGBA32F textures at once
//   transform  eight butterfly passes along x, eight along y, ping-ponging between two pairs
//   assemble   the eight real fields become a displacement map (Dx, Dy, Dz, Jacobian) and a
//              derivative map (dDy/dx, dDy/dz, folding), both mipmapped so distance filters them
//   foam       the folding feeds a buffer that decays over about twelve seconds and drifts
//              downwind, so a whitecap leaves a trail behind it instead of blinking
//
// The web version runs these as full-screen fragment passes, which is the only way WebGL 2 has of
// computing into a texture. Here they are Metal compute kernels, texel for texel the same
// arithmetic (see the README for why the transform stays on the GPU rather than moving to vDSP).
//
// The clipmap is a centre patch of 0.25 m cells and ten rings, each twice the last, out to 16 km.
// Each ring samples each cascade's displacement at the mip level that matches its own cell size,
// so a ring with 8 m cells gets the swell and none of the chop, and nothing aliases. Vertices morph
// onto the next coarser grid at the outer edge of each ring, which closes the seams.
//
// The sea is drawn on a curved earth: every vertex drops by d^2/2R. From a 5.6 m eye that puts the
// horizon 8.4 km away, which is what lets an island rise over it instead of standing on it.

let EARTH_R = 6371000.0
let CLIP_LEVELS = 10 // rings beyond the centre patch
let CLIP_GRID = 128 // cells across a patch or a ring
let CENTRE_HALF = 16.0 // m: half-width of the finest patch (0.25 m cells)

// MARK: - The simulation

/// One cascade's worth of GPU state.
private final class Cascade {
    let spec: CascadeSpec
    let n: Int
    /// The two pairs of complex fields the transform ping-pongs between.
    let ping: [MTLTexture]
    let pong: [MTLTexture]
    /// The maps the water reads: half float, linear, mipmapped, and wrapping with the tile.
    let displacement: MTLTexture
    let derivatives: MTLTexture
    let foam: [MTLTexture]
    var foamIndex = 0
    let h0: MTLTexture
    /// Each texel's angular frequency as a whole number of cycles per hourly wrap (see Ocean.time).
    let cycles: MTLTexture
    var meanSquareSlope = 0.0
    var variance = 0.0

    var foamTexture: MTLTexture { foam[foamIndex] }

    init(_ spec: CascadeSpec, _ n: Int) {
        self.spec = spec
        self.n = n
        let gpu = GPU.shared
        func field() -> MTLTexture { gpu.target(.rgba32Float, width: n, height: n, write: true) }
        ping = [field(), field()]
        pong = [field(), field()]
        displacement = gpu.target(.rgba16Float, width: n, height: n, mipmaps: true, write: true)
        derivatives = gpu.target(.rgba16Float, width: n, height: n, mipmaps: true, write: true)
        // The foam is one number a texel (the web version's RGBA target carries it in red).
        foam = (0..<2).map { _ in gpu.target(.r16Float, width: n, height: n, mipmaps: true, write: true) }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: n, height: n, mipmapped: false)
        d.usage = .shaderRead
        h0 = gpu.device.makeTexture(descriptor: d)!
        var c = [Float](repeating: 0, count: n * n)
        let dk = 2 * Double.pi / spec.size
        for z in 0..<n {
            let mz = Double(z < n / 2 ? z : z - n)
            for x in 0..<n {
                let mx = Double(x < n / 2 ? x : x - n)
                let k = (mx * mx + mz * mz).squareRoot() * dk
                c[z * n + x] = Float((OceanSpec.dispersion(k) * QK).rounded())
            }
        }
        cycles = gpu.dataFloat(c, width: n, height: n, channels: 1)
    }

    func setSpectrum(_ data: [Float], _ variance: Double, _ mss: Double) {
        data.withUnsafeBytes {
            h0.replace(region: MTLRegionMake2D(0, 0, n, n), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: n * 16)
        }
        self.variance = variance
        meanSquareSlope = mss
    }
}

// MARK: - Ocean

final class Ocean: SeaSurface {
    let rng: Rng
    let weather: Weather
    /// Seconds of sea. Every wave's frequency is rounded to a whole number of cycles an hour
    /// (util.js: quantize, 0.0009 rad/s at most), on the GPU and in the sum the hull rides alike, so
    /// the phase can be taken from the clock modulo the hour: the web version multiplies its
    /// unbounded clock by the frequency in single precision, which after a day at sea leaves the
    /// ripples a tenth of a radian of jitter. A wallpaper runs for days.
    private(set) var time = 0.0
    var seaLevel: Double? { weather.derived.sea }
    var windDirection: Double? { weather.windDir }

    private let cascades: [Cascade]
    private let butterfly: MTLTexture
    private let stages: Int
    private(set) var components: [WaveComponent] = []
    private var cascadeData0: [Float] = []
    private var builtSea = -1.0
    private var builtSwell = -1.0
    private(set) var hs = 0.0
    private(set) var variance = 0.0
    private(set) var meanSquareSlope = 0.0

    // The clipmap.
    private struct Level { let hollow: Bool; let half: Float; let cell: Float }
    private var levels: [Level] = []
    private let centreMesh: GPUMesh
    private let ringMesh: GPUMesh
    private var centre = V2(0, 0)
    private var camPos = V3.zero
    private var pixelAngle: Float = 0.0005
    private var cascadeMss = V3.zero
    private var unresolvedMss: Float = 0.01

    // What the next simulation pass will do: several steps between two frames fold into one.
    private var pendingDt = 0.0
    private var pendingDrift = 0.0
    private var simulated = false

    init(_ rng: Rng, _ weather: Weather) {
        self.rng = rng
        self.weather = weather
        stages = Fft.log2i(FFT_N)
        butterfly = GPU.shared.dataFloat(Fft.butterflyData(FFT_N), width: stages, height: FFT_N)
        cascades = OceanSpec.cascades.map { Cascade($0, FFT_N) }
        centreMesh = Ocean.gridGeometry(CLIP_GRID, false)
        ringMesh = Ocean.gridGeometry(CLIP_GRID, true)
        rebuildSpectrum()
        buildMesh()
    }

    // MARK: The spectrum

    /// Rebuilds h0 for the current weather. A few milliseconds, so it is done rarely and eased into.
    func rebuildSpectrum() {
        let w = weather
        let d = w.derived
        let rng = self.rng.fork("sea:\(Int(w.time.rounded()))")
        let built = OceanSpec.buildSea(Wind(u10: d.u10, fetch: d.fetch, dirRad: w.windDir), w.swell, { rng.normal() })
        for (i, b) in built.cascades.enumerated() { cascades[i].setSpectrum(b.data, b.variance, b.meanSquareSlope) }
        hs = built.hs
        variance = built.variance
        meanSquareSlope = built.meanSquareSlope
        // The waves the hull feels: the same realisation, summed on the CPU.
        // What the hull feels. Cascade 0 carries everything over 16 m; a 22 m boat also answers to the
        // 6-16 m chop, so the long end of cascade 1 comes too. Both are the same realisation the GPU
        // draws, so the hull rides the waves on the screen (verify checks exactly that).
        components = OceanSpec.longWaveComponents(built.cascades[0].data, size: OceanSpec.cascades[0].size, n: FFT_N, minWavelength: 10, maxCount: 300, keepVariance: 0.94)
            + OceanSpec.longWaveComponents(built.cascades[1].data, size: OceanSpec.cascades[1].size, n: FFT_N, minWavelength: 6, maxCount: 160, keepVariance: 0.9)
        for i in components.indices { components[i].omega = quantize(components[i].omega) }
        cascadeData0 = built.cascades[0].data // kept for verify()
        builtSea = w.sea
        builtSwell = w.swell.height
        applySpectrumUniforms()
    }

    private func applySpectrumUniforms() {
        let mss = cascades.map(\.meanSquareSlope)
        let resolved = mss[0] + mss[1] + mss[2]
        cascadeMss = V3(Float(mss[0]), Float(mss[1]), Float(mss[2]))
        unresolvedMss = Float(max(OceanSpec.coxMunkSlopeVariance(weather.derived.u10) - resolved, 0.0008))
    }

    // MARK: The surface, on the CPU

    /// The sea's elevation at a world point, summed from the long components of the same realisation
    /// the GPU is drawing. This is what the hull floats on.
    func heightAt(_ x: Double, _ z: Double, _ t: Double? = nil) -> Double {
        let t = t ?? time
        var h = 0.0
        for w in components { h += w.amp * cos(w.kx * x + w.kz * z + w.dir * w.omega * t + w.phase) }
        return h
    }

    /// The surface slope (dy/dx, dy/dz) at a world point: what the hull's trim lines up with.
    func slopeAt(_ x: Double, _ z: Double, _ t: Double? = nil) -> (sx: Double, sz: Double) {
        let s = sample(x, z, t ?? time)
        return (s.sx, s.sz)
    }

    /// Elevation and slope in one pass, which is what the boat actually wants.
    func sample(_ x: Double, _ z: Double, _ t: Double) -> (h: Double, sx: Double, sz: Double) {
        var h = 0.0, sx = 0.0, sz = 0.0
        components.withUnsafeBufferPointer { c in
            for w in c {
                let ph = w.kx * x + w.kz * z + w.dir * w.omega * t + w.phase
                h += w.amp * cos(ph)
                let s = -w.amp * sin(ph)
                sx += s * w.kx
                sz += s * w.kz
            }
        }
        return (h, sx, sz)
    }

    // MARK: The mesh

    private func buildMesh() {
        levels.append(Level(hollow: false, half: Float(CENTRE_HALF), cell: Float(2 * CENTRE_HALF / Double(CLIP_GRID))))
        for i in 0..<CLIP_LEVELS {
            let half = CENTRE_HALF * pow(2, Double(i + 1))
            levels.append(Level(hollow: true, half: Float(half), cell: Float(2 * half / Double(CLIP_GRID))))
        }
    }

    /// A grid of `n` x `n` cells over [-1, 1], as positions in the xz plane. With `hollow`, the central
    /// quarter is left out, which makes the ring that surrounds the next finer level.
    private static func gridGeometry(_ n: Int, _ hollow: Bool) -> GPUMesh {
        var pos = [V2](repeating: .zero, count: (n + 1) * (n + 1))
        for z in 0...n {
            for x in 0...n { pos[z * (n + 1) + x] = V2(Float(x) / Float(n) * 2 - 1, Float(z) / Float(n) * 2 - 1) }
        }
        let lo = n / 4, hi = 3 * n / 4
        var idx: [UInt32] = []
        for z in 0..<n {
            for x in 0..<n {
                if hollow && x >= lo && x < hi && z >= lo && z < hi { continue }
                let a = UInt32(z * (n + 1) + x)
                let b = a + 1
                let c = a + UInt32(n + 1)
                let d = c + 1
                idx += [a, c, b, b, c, d]
            }
        }
        let gpu = GPU.shared
        return GPUMesh(vertices: gpu.buffer(pos), indices: gpu.buffer(idx), count: idx.count)
    }

    // MARK: The frame

    /// `camera`: the main camera's position; `fov` in degrees; `pixelHeight`: the picture's height in pixels.
    func step(_ dt: Double, camera: V3, fov: Double, pixelHeight: Double) {
        let w = weather
        time += dt
        // The spectrum is a few milliseconds of work, so it is rebuilt only when the weather has
        // really moved: an eighth of the scale, or a change of swell.
        if abs(w.sea - builtSea) > 0.045 || abs(w.swell.height - builtSwell) > 0.25 { rebuildSpectrum() }

        // Foam drifts downwind at roughly 3% of the wind, the Stokes rate for a wind sea.
        pendingDrift += w.derived.u10 * 0.03 * dt
        pendingDt += dt
        place(camera, fov, pixelHeight)
    }

    /// Snaps the clipmap under the camera.
    func place(_ cam: V3, _ fov: Double, _ pixelHeight: Double) {
        pixelAngle = Float((fov * Double.pi / 180) / max(pixelHeight, 1))
        // One centre for every level, snapped to the finest level's grid.
        //
        // Each level used to snap to twice its *own* cell, which is the textbook arrangement and is
        // wrong here. A level's outer edge sits at its centre plus its half-width and the next ring's
        // hole at *its* centre plus the same half-width, so two centres that differ - and snapping to
        // different grids guarantees they do, by up to three of the finer level's cells - leave the
        // two edges a metre or two apart. That gap is a crack in the sea, and what shows through it is
        // the sea bed: the thin dark lines across the water the owner reported, which moved and
        // flickered because the centres re-snap at different moments as she goes along.
        //
        // Sharing a centre makes the shared edges the same points by construction. The cost is that a
        // coarse ring's vertices now move in half-metre steps rather than in steps of its own cell -
        // which costs nothing, because this surface is a function of world position: the water is
        // sampled where the vertex *is*, so moving the vertices does not move the waves.
        let snap = 2 * levels[0].cell
        centre = V2((cam.x / snap).rounded() * snap, (cam.z / snap).rounded() * snap)
        camPos = cam
    }

    /// Everything for the three cascades, from h0 to the maps the water reads.
    func encode(_ cb: MTLCommandBuffer) {
        guard pendingDt > 0 || !simulated, let e = cb.makeComputeCommandEncoder() else { return }
        simulated = true
        let gpu = GPU.shared
        let d = weather.derived
        let n = FFT_N
        func dispatch(_ name: String) {
            let p = gpu.computePipeline(name)
            e.setComputePipelineState(p)
            let w = p.threadExecutionWidth, h = p.maxTotalThreadsPerThreadgroup / w
            e.dispatchThreads(MTLSize(width: n, height: n, depth: 1), threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
        }
        // The clock as a fraction of the hourly wrap, in 2^-20 steps and what is left over: the kernel
        // multiplies it by a whole number of cycles in integers, so the phase is exact.
        let t01 = time.truncatingRemainder(dividingBy: TIME_WRAP) / TIME_WRAP * 1048576
        let ticks = floor(t01)
        let chop = d.choppiness
        let decay = exp(-pendingDt / 12)
        let birth = clamp01(0.25 + d.whitecap * 3.6)
        let threshold = lerp(0.55, 0.18, clamp01(d.sea * 1.3))
        let windX = cos(weather.windDir), windZ = sin(weather.windDir)
        for c in cascades {
            var p = (V4(Float(ticks), Float(t01 - ticks), Float(c.spec.size), Float(chop)), V4(Float(n), 0, 0, 0))
            let length = MemoryLayout<(V4, V4)>.stride
            e.setTexture(c.h0, index: 0)
            e.setTexture(c.cycles, index: 1)
            e.setTexture(c.ping[0], index: 2)
            e.setTexture(c.ping[1], index: 3)
            e.setBytes(&p, length: length, index: 0)
            dispatch("oceanSpectrum")

            var src = c.ping, dst = c.pong
            for dir in 0..<2 {
                for s in 0..<stages {
                    p.1 = V4(Float(n), Float(s), Float(dir), 0)
                    e.setTexture(src[0], index: 0)
                    e.setTexture(src[1], index: 1)
                    e.setTexture(butterfly, index: 2)
                    e.setTexture(dst[0], index: 3)
                    e.setTexture(dst[1], index: 4)
                    e.setBytes(&p, length: length, index: 0)
                    dispatch("oceanButterfly")
                    swap(&src, &dst)
                }
            }
            e.setTexture(src[0], index: 0)
            e.setTexture(src[1], index: 1)
            e.setTexture(c.displacement, index: 2)
            e.setTexture(c.derivatives, index: 3)
            dispatch("oceanAssemble")

            let next = 1 - c.foamIndex
            p.0 = V4(Float(windX * pendingDrift / c.spec.size), Float(windZ * pendingDrift / c.spec.size), Float(decay), Float(birth))
            p.1 = V4(Float(n), Float(threshold), 0, 0)
            e.setTexture(c.foam[c.foamIndex], index: 0)
            e.setTexture(c.derivatives, index: 1)
            e.setTexture(c.foam[next], index: 2)
            e.setSamplerState(gpu.repeatLinearSampler, index: 0)
            e.setBytes(&p, length: length, index: 0)
            dispatch("oceanFoam")
            c.foamIndex = next
        }
        e.endEncoding()
        if let blit = cb.makeBlitCommandEncoder() {
            for c in cascades {
                blit.generateMipmaps(for: c.displacement)
                blit.generateMipmaps(for: c.derivatives)
                blit.generateMipmaps(for: c.foamTexture)
            }
            blit.endEncoding()
        }
        pendingDt = 0
        pendingDrift = 0
    }

    private struct OceanParams {
        var patch: V4
        var cam: V4
        var cascadeSize: V4
        var cascadeMss: V4
        var cascadeFine: V4
        var seaDeep: V4
        var seaShallow: V4
        var foamColor: V4
    }

    /// The clipmap: opaque, after the rest of the opaque world (render order 10), in the picture and in
    /// the chrome's cube map. It casts no shadow and is not in the land's mirror image.
    func draw(_ ctx: DrawContext, sky: Sky) {
        guard !ctx.isShadow, ctx.shows([.default, .world]) else { return }
        let e = ctx.encoder
        ctx.use("oceanVertex", "oceanFragment")
        e.setFrontFacing(ctx.frontFacing)
        e.setCullMode(.back)
        for (i, c) in cascades.enumerated() {
            e.setVertexTexture(c.displacement, index: i)
            e.setFragmentTexture(c.derivatives, index: i)
            e.setFragmentTexture(c.foamTexture, index: 3 + i)
        }
        // The cloud field the reflected sky is read from.
        e.setFragmentTexture(sky.cloudBroad, index: 6)
        e.setFragmentTexture(sky.cloudFine, index: 7)
        e.setFragmentSamplerState(GPU.shared.repeatLinearSampler, index: 4)
        let sizes = OceanSpec.cascades.map { Float($0.size) }
        let d = weather.derived
        // Diffuse reflectances, linear, not sRGB: what deep water actually sends back up is a
        // few per cent, and only in the blue-green. Over a sand or kelp shelf more of it comes
        // back and the balance shifts to green, which is the colour of the water close inshore.
        var p = OceanParams(
            patch: V4(centre.x, centre.y, 1, 1),
            cam: V4(camPos, pixelAngle),
            cascadeSize: V4(sizes[0], sizes[1], sizes[2], Float(FFT_N)),
            cascadeMss: V4(cascadeMss, unresolvedMss),
            cascadeFine: V4(2 * sizes[0] / Float(FFT_N), 2 * sizes[1] / Float(FFT_N), 2 * sizes[2] / Float(FFT_N),
                            Float(time.truncatingRemainder(dividingBy: 3600))),
            seaDeep: V4(0.0055, 0.030, 0.042, 1),
            seaShallow: V4(0.030, 0.098, 0.088, Float(d.whitecap)),
            foamColor: V4(srgbLinear(0.86, 0.91, 0.94), 0))
        for lvl in levels {
            p.patch.z = lvl.half
            p.patch.w = lvl.cell
            e.setVertexBytes(&p, length: MemoryLayout<OceanParams>.stride, index: 2)
            e.setFragmentBytes(&p, length: MemoryLayout<OceanParams>.stride, index: 1)
            let mesh = lvl.hollow ? ringMesh : centreMesh
            e.setVertexBuffer(mesh.vertices, offset: 0, index: 0)
            e.drawIndexedPrimitives(type: .triangle, indexCount: mesh.count, indexType: .uint32, indexBuffer: mesh.indices, indexBufferOffset: 0)
        }
        e.setCullMode(.none)
    }

    /// Reads one cascade's displacement map back off the GPU as floats (level 0, RGBA half floats
    /// widened). Only ever called by the self-test: it drains the pipeline.
    func readDisplacement(_ index: Int = 0) -> [Float] {
        let gpu = GPU.shared
        let n = FFT_N
        guard let cb = gpu.queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() else { return [] }
        let buffer = gpu.buffer(length: n * n * 8)
        blit.copy(from: cascades[index].displacement, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: n, height: n, depth: 1), to: buffer, destinationOffset: 0,
                  destinationBytesPerRow: n * 8, destinationBytesPerImage: n * n * 8)
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        let half = buffer.contents().bindMemory(to: Float16.self, capacity: n * n * 4)
        return (0..<n * n * 4).map { Float(half[$0]) }
    }

    /// Checks that the surface the GPU draws is the surface the hull rides. Sums every component of
    /// cascade 0 on the CPU at a handful of grid points and compares with what came back off the GPU.
    /// Returns the worst disagreement in metres and the surface's RMS height for scale: a sign error
    /// or a wrong normalisation shows up as a mismatch the size of the waves themselves.
    func verify(_ points: Int = 24) -> (worstError: Double, meanError: Double, rmsHeight: Double, components: Int) {
        let data = readDisplacement(0)
        guard !data.isEmpty else { return (.infinity, .infinity, 0, 0) }
        let size = OceanSpec.cascades[0].size, n = FFT_N
        var all = OceanSpec.longWaveComponents(cascadeData0, size: size, n: n, minWavelength: 0.001, maxCount: 1_000_000_000, keepVariance: 1)
        for i in all.indices { all[i].omega = quantize(all[i].omega) }
        var worst = 0.0, sum = 0.0, rms = 0.0
        for i in 0..<n * n { rms += Double(data[i * 4 + 1]) * Double(data[i * 4 + 1]) }
        rms = (rms / Double(n * n)).squareRoot()
        for p in 0..<points {
            let m = (p * 37) % n, q = (p * 61) % n
            let x = Double(m) * size / Double(n), z = Double(q) * size / Double(n)
            var h = 0.0
            for w in all { h += w.amp * cos(w.kx * x + w.kz * z + w.dir * w.omega * time + w.phase) }
            let e = abs(Double(data[(q * n + m) * 4 + 1]) - h)
            worst = max(worst, e)
            sum += e
        }
        return (worst, sum / Double(points), rms, all.count)
    }

    /// The sea's state in one line.
    func describe() -> String {
        let d = weather.derived
        return String(format: "sea %.2f · U10 %.1f m/s · Hs %.2f m · %d wave components", d.sea, d.u10, hs, components.count)
    }
}

// MARK: - Shaders

extension Shaders {
    static let ocean = """

    // MARK: - Ocean (ocean.js): the simulation

    struct OceanSim { float4 a; float4 b; };

    inline float2 oceanCmul(float2 a, float2 b) { return float2(a.x * b.x - a.y * b.y, a.x * b.y + a.y * b.x); }

    /// Evolves h0 into the four complex fields the transform needs (SPECTRUM_FRAG).
    /// a: x, y = the clock in 2^-20ths of the hourly wrap (whole and fraction), z = the patch size in
    /// metres, w = uChop; b.x = N.
    kernel void oceanSpectrum(texture2d<float, access::read> h0Tex [[texture(0)]], texture2d<float, access::read> cyclesTex [[texture(1)]],
                              texture2d<float, access::write> fieldA [[texture(2)]], texture2d<float, access::write> fieldB [[texture(3)]],
                              constant OceanSim& P [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
        float4 h0 = h0Tex.read(gid);
        float N = P.b.x, chop = P.a.w;
        int2 c = int2(gid);
        float mx = c.x < int(N) / 2 ? float(c.x) : float(c.x) - N;
        float mz = c.y < int(N) / 2 ? float(c.y) : float(c.y) - N;
        float dk = 6.28318530718 / P.a.z;
        float2 k = float2(mx, mz) * dk;
        float kl = length(k);
        if (kl < 1e-6) { fieldA.write(float4(0.0), gid); fieldB.write(float4(0.0), gid); return; }
        // Deep water with the capillary term (below a couple of centimetres surface tension rules),
        // rounded on the CPU to a whole number of cycles per hourly wrap. The product with the clock is
        // taken in integers modulo one cycle, so the phase is exact however long she has been at sea.
        uint m = uint(cyclesTex.read(gid).r);
        uint whole = (m * uint(P.a.x)) & 0xFFFFFu;
        float phase = (float(whole) + float(m) * P.a.y) * (6.28318530718 / 1048576.0);
        float2 e = float2(cos(phase), sin(phase));
        float2 ec = float2(e.x, -e.y);
        // h(k, t) = h0 e^{iwt} + conj(h0(-k)) e^{-iwt}
        float2 h = oceanCmul(h0.xy, e) + oceanCmul(h0.zw, ec);
        float2 ih = float2(-h.y, h.x); // i * h
        float2 kn = k / kl;

        // Four complex fields, each one Hermitian on its own, so each transform's real and imaginary
        // parts come out as two independent real fields:
        //   A.rg -> ( Dy, Dx )      A.ba -> ( Dz, dDy/dx )
        //   B.rg -> ( dDy/dz, dDx/dx )   B.ba -> ( dDz/dz, dDx/dz )
        float2 sDy = h;
        float2 sDx = -ih * kn.x * chop;
        float2 sDz = -ih * kn.y * chop;
        float2 sDyDx = ih * k.x;
        float2 sDyDz = ih * k.y;
        float2 sDxDx = -h * k.x * kn.x * chop;
        float2 sDzDz = -h * k.y * kn.y * chop;
        float2 sDxDz = -h * k.y * kn.x * chop;

        fieldA.write(float4(sDy + float2(-sDx.y, sDx.x), sDz + float2(-sDyDx.y, sDyDx.x)), gid);
        fieldB.write(float4(sDyDz + float2(-sDxDx.y, sDxDx.x), sDzDz + float2(-sDxDz.y, sDxDz.x)), gid);
    }

    /// One butterfly pass, the exact counterpart of Fft.butterflyPass (BUTTERFLY_FRAG). b: y = stage, z = vertical.
    kernel void oceanButterfly(texture2d<float, access::read> srcA [[texture(0)]], texture2d<float, access::read> srcB [[texture(1)]],
                               texture2d<float, access::read> butterfly [[texture(2)]],
                               texture2d<float, access::write> outA [[texture(3)]], texture2d<float, access::write> outB [[texture(4)]],
                               constant OceanSim& P [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
        bool vertical = P.b.z > 0.5;
        uint idx = vertical ? gid.y : gid.x;
        float4 bf = butterfly.read(uint2(uint(P.b.y), idx));
        uint2 top = vertical ? uint2(gid.x, uint(bf.z)) : uint2(uint(bf.z), gid.y);
        uint2 bot = vertical ? uint2(gid.x, uint(bf.w)) : uint2(uint(bf.w), gid.y);
        float2 w = bf.xy;
        float4 pa = srcA.read(top), qa = srcA.read(bot);
        float4 pb = srcB.read(top), qb = srcB.read(bot);
        outA.write(float4(pa.rg + oceanCmul(w, qa.rg), pa.ba + oceanCmul(w, qa.ba)), gid);
        outB.write(float4(pb.rg + oceanCmul(w, qb.rg), pb.ba + oceanCmul(w, qb.ba)), gid);
    }

    /// Turns the transformed fields into the two maps the water shader reads (ASSEMBLE_FRAG):
    /// outDisp = Dx, Dy, Dz, Jacobian; outDeriv = dDy/dx, dDy/dz, folding, unused.
    kernel void oceanAssemble(texture2d<float, access::read> texA [[texture(0)]], texture2d<float, access::read> texB [[texture(1)]],
                              texture2d<float, access::write> outDisp [[texture(2)]], texture2d<float, access::write> outDeriv [[texture(3)]],
                              uint2 gid [[thread_position_in_grid]]) {
        float4 a = texA.read(gid);
        float4 b = texB.read(gid);
        float Dy = a.r, Dx = a.g, Dz = a.b, dYdX = a.a;
        float dYdZ = b.r, dXdX = b.g, dZdZ = b.b, dXdZ = b.a;
        // The Jacobian of the horizontal displacement. Under one the surface is being squeezed toward a
        // crest; under zero it has folded through itself, which is a breaking wave.
        float jxx = 1.0 + dXdX;
        float jzz = 1.0 + dZdZ;
        float jac = jxx * jzz - dXdZ * dXdZ;
        outDisp.write(float4(Dx, Dy, Dz, jac), gid);
        // Folding, not steepness: only where the Jacobian really collapses is the surface turning over
        // on itself. A plain 1 - J marks every steep crest and paints solid white ribbons along them.
        outDeriv.write(float4(dYdX, dYdZ, sstep(0.5, 0.0, jac), 0.0), gid);
    }

    /// Foam (FOAM_FRAG). Folding puts it there, it fades over about twelve seconds, and it drifts
    /// downwind at the Stokes rate, so a whitecap leaves a wake rather than flickering on and off in
    /// place. a: xy = uDrift (uv the field has moved since the last step), z = uDecay, w = uBirth;
    /// b: x = N, y = uThreshold.
    kernel void oceanFoam(texture2d<float, access::sample> prevTex [[texture(0)]], texture2d<float, access::read> deriv [[texture(1)]],
                          texture2d<float, access::write> outFoam [[texture(2)]], sampler s [[sampler(0)]],
                          constant OceanSim& P [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
        float2 uv = (float2(gid) + 0.5) / P.b.x;
        float prev = prevTex.sample(s, uv - P.a.xy, level(0.0)).r * P.a.z;
        float fold = deriv.read(gid).b;
        float born = sstep(P.b.y, P.b.y + 0.45, fold) * P.a.w;
        outFoam.write(float4(max(prev, born), 0.0, 0.0, 1.0), gid);
    }

    // MARK: - Ocean: the water's own shaders

    constant float OCEAN_EARTH_R = \(EARTH_R);

    struct OceanParams {
        float4 patch;        // xy = uPatchCentre, z = uPatchScale, w = uCell (this clipmap level's cell size, metres)
        float4 cam;          // xyz = uCamPos (the main camera, which the clipmap follows), w = uPixelAngle
        float4 cascadeSize;  // the three patch sizes, metres; w = uFftN (texels across a cascade)
        float4 cascadeMss;   // mean square slope held by each cascade; w = uUnresolvedMss
        float4 cascadeFine;  // the shortest wavelength each cascade carries; w = uTime
        float4 seaDeep;      // rgb; w = uFoamAmount
        float4 seaShallow;   // rgb; w = uWhitecap
        float4 foamColor;
    };

    /// The mip level at which a cascade's texels are the size of this level's cells. A ring of 8 m
    /// cells reading a 1024 m cascade whose texels are 4 m across wants level 1: anything finer it
    /// could not draw anyway, and sampling it would only alias.
    inline float cascadeLod(float fftN, float size, float cell) {
        return max(0.0, log2(max(cell * fftN / size, 1e-4)));
    }

    /// How much of a cascade still means anything at this cell size: 1 resolved, 0 fully averaged.
    inline float cascadeWeight(float lod) {
        return 1.0 - sstep(5.0, 7.0, lod);
    }

    struct OceanOut { float4 position [[position]]; float3 world; float2 flat; float distance; };

    /// The clipmap's vertices are bare (x, z) pairs in [-1, 1].
    vertex OceanOut oceanVertex(uint vid [[vertex_id]], device const float2* verts [[buffer(0)]],
                                constant Frame& F [[buffer(1)]], constant OceanParams& P [[buffer(2)]],
                                texture2d<float> disp0 [[texture(0)]], texture2d<float> disp1 [[texture(1)]],
                                texture2d<float> disp2 [[texture(2)]], sampler rs [[sampler(0)]]) {
        float2 position = verts[vid];
        float2 centre = P.patch.xy;
        float cell = P.patch.w;
        // The patch is built in [-1, 1]; the clipmap's snapped centre and this level's scale put it in
        // the world. Every level shares one centre (Ocean.place) so that a level's outer edge and
        // the next ring's inner edge are the same points and not merely near each other.
        float2 p = centre + position * P.patch.z;
        // Morph onto the next coarser grid toward the outer edge, which closes the seam with the ring
        // outside: the extra vertices along the shared edge collapse onto their coarse neighbours.
        //
        // The snap is taken *relative to the patch centre*, not to the world origin. Against the world
        // origin it lands on a lattice the coarse ring's vertices are not necessarily on - the centre is
        // snapped in half-metre steps and a far ring's cells are hundreds of metres - so the two sides
        // of the shared edge end up at different points and the sea opens along it.
        float edge = max(abs(position.x), abs(position.y));
        float morph = sstep(0.78, 0.97, edge);
        float2 coarse = centre + floor((p - centre) / (2.0 * cell) + 0.5) * (2.0 * cell);
        p = mix(p, coarse, morph);

        // The displaced position at p, as seen by a patch whose cells are the given size in metres. The
        // cell size is ramped from this level's to the next one's across the same band the positions
        // morph over because of the seam: the vertices along a ring's outer edge are shared with the
        // coarser ring outside it, and if the two sides read the cascades at different levels of detail
        // they displace that shared vertex to two different places and the sea opens a hairline crack
        // along the whole ring. By the time a vertex reaches the shared edge both sides agree.
        float c2 = cell * mix(1.0, 2.0, morph);
        float l0 = cascadeLod(P.cascadeSize.w, P.cascadeSize.x, c2);
        float l1 = cascadeLod(P.cascadeSize.w, P.cascadeSize.y, c2);
        float l2 = cascadeLod(P.cascadeSize.w, P.cascadeSize.z, c2);
        float3 d = disp0.sample(rs, p / P.cascadeSize.x, level(l0)).xyz * cascadeWeight(l0)
                 + disp1.sample(rs, p / P.cascadeSize.y, level(l1)).xyz * cascadeWeight(l1)
                 + disp2.sample(rs, p / P.cascadeSize.z, level(l2)).xyz * cascadeWeight(l2);
        float3 world = float3(p.x + d.x, d.y, p.y + d.z);
        // Her own wake lifts the water here; the white that goes with it is worked out per pixel in the
        // fragment shader, because a clipmap cell out here is eight metres across and a foam edge
        // interpolated across one comes out as a staircase.
        world.y += kelvinWake(F, world.xz).x;
        OceanOut o;
        o.flat = p;
        float horiz = length(world.xz - P.cam.xz);
        // A curved earth: the sea falls away as the square of the distance, which is what puts the
        // horizon 8.4 km off a 5.6 m eye and lets an island rise over it.
        world.y -= horiz * horiz / (2.0 * OCEAN_EARTH_R);
        o.world = world;
        o.distance = length(world - P.cam.xyz);
        o.position = F.viewProj * float4(world, 1.0);
        return o;
    }

    fragment float4 oceanFragment(OceanOut in [[stage_in]], constant Frame& F [[buffer(0)]], constant OceanParams& P [[buffer(1)]],
                                  texture2d<float> deriv0 [[texture(0)]], texture2d<float> deriv1 [[texture(1)]],
                                  texture2d<float> deriv2 [[texture(2)]], texture2d<float> foam0 [[texture(3)]],
                                  texture2d<float> foam1 [[texture(4)]], texture2d<float> foam2 [[texture(5)]],
                                  texture2d<float> cloudBroadTex [[texture(6)]], texture2d<float> cloudFineTex [[texture(7)]],
                                  texture2d<float> skyLut [[texture(8)]], texture2d<float> transLut [[texture(9)]],
                                  texture2d<float> reflection [[texture(12)]], texture2d<float> landNear [[texture(13)]],
                                  texture2d<float> landFar [[texture(14)]], texture2d<float> wakeTex [[texture(15)]],
                                  sampler rs [[sampler(0)]], sampler lut [[sampler(3)]], sampler fieldSampler [[sampler(4)]]) {
        Atmos A = { skyLut, transLut, lut };
        CloudField C = { cloudBroadTex, cloudFineTex, fieldSampler };
        float3 vWorld = in.world;
        float2 vFlat = in.flat;
        float vDistance = in.distance;
        float uTime = P.cascadeFine.w;
        float uWhitecap = P.seaShallow.w;
        float3 sunDir = F.sunDir.xyz, moonDir = F.moonDir.xyz, sunColor = F.sunColor.xyz, moonColor = F.moonColor.xyz;

        float3 toEye = F.camera.xyz - vWorld;
        float eyeDist = length(toEye);
        float3 V = toEye / max(eyeDist, 1e-4);
        // How much water one pixel covers: across the view, and then widened for how edge-on the sea is
        // from here. The floor on the grazing term stops the horizon asking for an infinite footprint.
        float grazing = clamp(abs(toEye.y) / max(eyeDist, 1e-4), 0.07, 1.0);
        float footprint = eyeDist * P.cam.w * rsqrt(grazing);

        // The three cascades' slopes and foam at this point, each at the mip the pixel's footprint asks
        // for - and asked for *explicitly*, which is the whole point.
        //
        // Letting the hardware choose the mip from the screen-space derivative of vFlat draws a hairline
        // across the sea at every clipmap ring boundary. vFlat is the undisplaced position *after* the
        // vertex morph, and the morph works by collapsing pairs of vertices onto the coarser ring's grid
        // as they approach the shared edge: along that last row of triangles two neighbouring vertices
        // hold the same vFlat, the derivative goes to nothing or to twice itself, and the hardware jumps
        // a mip level for one row of pixels. Measured on open water, the row-to-row jump at the 512 m and
        // 1024 m ring edges was fifty and nineteen times the surrounding noise. Do not infer the level
        // of detail from geometry that is discontinuous, state it.
        //
        // The footprint is how many metres of water a pixel covers. Across the view that is distance
        // times the angle a pixel subtends; along it, on a surface this close to edge-on, it is much
        // more, so the footprint is widened by the grazing angle. Over-blurring is the safe direction
        // here: under-blurring is what makes the horizon crawl.
        float2 u0 = vFlat / P.cascadeSize.x, u1 = vFlat / P.cascadeSize.y, u2 = vFlat / P.cascadeSize.z;
        float l0 = cascadeLod(P.cascadeSize.w, P.cascadeSize.x, footprint);
        float l1 = cascadeLod(P.cascadeSize.w, P.cascadeSize.y, footprint);
        float l2 = cascadeLod(P.cascadeSize.w, P.cascadeSize.z, footprint);
        float4 d0 = deriv0.sample(rs, u0, level(l0));
        float4 d1 = deriv1.sample(rs, u1, level(l1));
        float4 d2 = deriv2.sample(rs, u2, level(l2));
        float2 slope = d0.xy + d1.xy + d2.xy;
        float fold = max(max(d0.z, d1.z), d2.z);
        float foam = max(max(foam0.sample(rs, u0, level(l0)).r, foam1.sample(rs, u1, level(l1)).r),
                         foam2.sample(rs, u2, level(l2)).r);

        // Past a few hundred metres a wave is smaller than a pixel, so the surface stops being geometry
        // and becomes a statistic: the slopes average to nothing, the folding is unreadable, and the
        // whitecaps are just the coverage the wind implies. Keeping the maps out there instead reads a
        // texture through its coarsest mip levels, which is where the bright blocks along the horizon
        // come from, and it crawls as the boat moves.
        float farOff = sstep(400.0, 2600.0, vDistance);
        slope = mix(slope, float2(0.0), farOff);
        fold = mix(fold, 0.0, farOff);
        foam = mix(foam, uWhitecap * 0.75, farOff);
        float3 N = normalize(float3(-slope.x, 1.0, -slope.y));

        // What the pixel cannot resolve becomes roughness instead of detail. Without this the sun's
        // glitter path turns into a field of crawling white dots at the horizon.
        float mss = 0.0;
        mss += P.cascadeMss.x * sstep(P.cascadeFine.x, P.cascadeSize.x * 0.1, footprint);
        mss += P.cascadeMss.y * sstep(P.cascadeFine.y, P.cascadeSize.y * 0.1, footprint);
        mss += P.cascadeMss.z * sstep(P.cascadeFine.z, P.cascadeSize.z * 0.1, footprint);
        // Everything finer than 25 cm, which no map here resolves: the difference between what the
        // cascades carry and what Cox and Munk measured for this wind. It is what turns a pin-sharp
        // glint into the soft sparkle of real water; without it every facet is a mirror.
        mss += P.cascadeMss.w;
        float2 rms = sqrt(float2(max(mss, 1e-6)));

        float ndvRaw = dot(N, V);
        // A microfacet model divides by n.v, and at the horizon n.v goes to zero: the Smith term cancels
        // most of it but not all, and what is left is a handful of blown-out blobs strung along the
        // horizon wherever the half vector lands near a likely facet. Real water does not do that,
        // because at those angles every facet is shadowed by the wave in front of it. So the denominator
        // is floored and the sun's lobe is faded out over the last few degrees; the sky's own reflection,
        // which is what really lights the horizon, is left alone.
        float ndv = max(ndvRaw, 0.018);
        float horizonFade = sstep(0.0, 0.07, ndvRaw);
        float fres = fresnelWater(max(ndvRaw, 1e-3));

        // --- what comes down: the sky, and the sun as a rough specular lobe -------------------------
        float3 R = reflect(-V, N);
        // A reflected ray that dips below the horizon would be looking at more water, not sky; bend it
        // back up along the horizon, which is what the far sea does to a grazing reflection anyway.
        R.y = abs(R.y) * 0.5 + R.y * 0.5 + 0.004;
        R = normalize(R);
        float3 sky = skyRadiance(F, A, R);
        // The reflected cloud, softened: a rough surface reflects a cone of sky, not a mirror image.
        float4 refl = cumulus(F, A, C, vWorld, R, sunDir, sunColor, 0.3);
        sky = mix(sky, refl.rgb, refl.a * 0.8);
        // The land in the water. The sky is the LUT's, per reflected ray, which is the better sky; the
        // shore, the islands and the mountains come from a mirror render of the terrain, looked up
        // where this point projects in the mirrored camera and nudged by the wave slope - which is what
        // breaks a shoreline's reflection into the streaks real water makes of it.
        if (F.origin.w > 0.5) {
            float4 rp = F.reflectVP * float4(vWorld, 1.0);
            if (rp.w > 0.0) {
                float2 ruv = rp.xy / rp.w * 0.5 + 0.5 + N.xz * 0.06;
                if (all(ruv > float2(0.0)) && all(ruv < float2(1.0))) {
                    // The mirror image is a render target: its row 0 is the top.
                    float4 land = reflection.sample(lut, float2(ruv.x, 1.0 - ruv.y));
                    sky = mix(sky, land.rgb, land.a);
                }
            }
        }

        // Cook-Torrance: the outgoing radiance from an irradiance measured normal to the sun is
        // D * G * F / (4 n.v); the cosine at the surface is already inside G's other half.
        float3 H = normalize(sunDir + V);
        float ndl = max(dot(N, sunDir), 1e-3);
        float g = smithG1(ndv, rms.x) * smithG1(ndl, rms.x);
        float3 glitter = sunColor * (ggxAniso(H, rms) * g * fres / (4.0 * ndv)) * horizonFade * step(0.0, sunDir.y);
        float3 Hm = normalize(moonDir + V);
        float ndlm = max(dot(N, moonDir), 1e-3);
        glitter += moonColor * (ggxAniso(Hm, rms) * smithG1(ndv, rms.x) * smithG1(ndlm, rms.x) * fres / (4.0 * ndv))
                 * horizonFade * step(0.0, moonDir.y);
        // The channel marks' lights on the water: the same rough-specular lobe, from a point source that
        // falls off with distance, in the colour of the light. Its strength is a screen brightness, like
        // the lens on the mark itself, because a lantern's true radiance against a night sea is far past
        // anything a display can hold and the lens is drawn at a chosen brightness for the same reason.
        // The horizon fade here is gentler than the sun's: a lamp's streak lives right at the horizon.
        float lampFade = sstep(0.0, 0.02, ndvRaw);
        for (int i = 0; i < 4; i++) {
            float4 lamp = F.markLamps[i];
            if (lamp.w <= 0.0) continue;
            float3 toLamp = lamp.xyz - vWorld;
            float dd = max(dot(toLamp, toLamp), 1.0);
            float3 Lm = toLamp * rsqrt(dd);
            float3 Hl = normalize(Lm + V);
            float ndll = max(dot(N, Lm), 1e-3);
            glitter += F.markLampColor[i].rgb * (ggxAniso(Hl, rms) * smithG1(ndv, rms.x) * smithG1(ndll, rms.x) * fres / (4.0 * ndv))
                     * (lamp.w / dd) * lampFade;
        }

        // --- what comes up: the water's own colour ---------------------------------------------------
        // Red light is gone within a couple of metres and green within ten, so what comes back out of
        // deep water is the blue-green of what is left. Over a shelf the bottom returns some of it.
        // Deep water returns about six per cent of what falls on it, and only in the blue-green: that
        // is the whole of the sea's own colour. The downwelling irradiance is the sky plus the sun (and
        // the moon) on a horizontal surface, so the sea darkens honestly as the sun goes down.
        float3 E = F.skyLight.xyz + sunColor * max(sunDir.y, 0.0) + moonColor * max(moonDir.y, 0.0);
        // How deep it is here. Over a shelf some of the light comes back off the bottom, which is why
        // the water inshore is green and the water in the fairway is slate blue.
        float bed = landHeightAt(F, landNear, landFar, lut, vWorld.xz);
        float depth = max(-bed, 0.0);
        float shelf = 1.0 - sstep(1.0, 16.0, depth);
        float3 body = mix(P.seaDeep.rgb, P.seaShallow.rgb, shelf * 0.85);
        float3 upwelling = body * E * 0.31830989;
        // The classic backlit crest: where the sun is beyond a wave, light comes through its shoulder.
        float through = pow(clamp(dot(safeNormalize(float3(sunDir.x, 0.0, sunDir.z)), -V) * 0.5 + 0.5, 0.0, 1.0), 3.0);
        float crest = clamp((N.y - 0.92) * -6.0 + max(-slope.y, 0.0) * 1.4, 0.0, 1.0);
        upwelling += P.seaShallow.rgb * sunColor * through * crest * (1.0 - farOff) * 0.5 * max(sunDir.y, 0.0);

        float3 color = mix(upwelling, sky + glitter, fres);

        // --- foam -------------------------------------------------------------------------------------
        float coverage = clamp(foam * P.seaDeep.w + fold * 0.22, 0.0, 1.0);
        coverage *= sstep(0.0, 0.10, uWhitecap + 0.004);
        // Her own wake does not need a wind to be white: the trail she has laid down and the white
        // along the arms of the Kelvin wedge, both worked out here rather than at the vertices.
        float wake = max(kelvinWake(F, vWorld.xz).y, wakeFoam(F, wakeTex, lut, vWorld.xz));
        coverage = max(coverage, clamp(wake * 0.85 * (1.0 - farOff * 0.8), 0.0, 1.0));
        // Surf. In shoal water a wave feels the bottom, steepens and breaks, so there is white along
        // every rock whatever the sea is doing offshore. The band travels in at the shallow-water
        // celerity, sqrt(g h), which is what makes it look like it is running at the shore.
        if (depth < 24.0) {
            float shoal = sstep(22.0, 1.5, depth);
            float celerity = sqrt(9.81 * max(depth, 0.4));
            float phase = (depth * 0.22 - uTime * celerity * 0.1);
            float band = 0.5 + 0.5 * sin(phase * 6.2831853);
            float surf = shoal * (0.35 + 0.65 * pow(band, 3.0)) * (0.55 + 0.45 * F.weather.x);
            surf *= 0.55 + 0.45 * vnoise(vFlat * 0.35 + uTime * 0.05);
            // Right at the rock it is all white water.
            surf = max(surf, sstep(2.4, 0.1, depth));
            coverage = max(coverage, clamp(surf, 0.0, 1.0));
        }
        // Foam is not paint: it is a layer of bubbles, bright, rough and a little see-through. The grain
        // is high-frequency noise, so it has to fade out before a pixel covers more than one bubble.
        float grainFade = 1.0 - sstep(25.0, 180.0, vDistance);
        float grain = (vnoise(vFlat * 2.6) * 0.5 + vnoise(vFlat * 9.0) * 0.3 + 0.2) * grainFade + (1.0 - grainFade) * 0.5;
        float f = clamp(coverage * (0.5 + grain * 0.8), 0.0, 1.0);
        f *= sstep(0.03, 0.26, coverage);
        float3 foamLit = P.foamColor.rgb * E * 0.30;
        color = mix(color, foamLit, f);

        // --- the air in between -------------------------------------------------------------------------
        float3 dir = normalize(vWorld - F.camera.xyz);
        color = applyAerial(F, A, color, dir, vDistance);

        return float4(color, 1.0);
    }
    """
}
