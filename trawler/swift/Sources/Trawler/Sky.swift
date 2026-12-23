import Foundation
import Metal
import simd

// The sky (sky.js): the atmosphere's lookup tables, the sun and the moon on their real paths, the
// Hipparcos stars, the cloud layers, and the lights the rest of the scene is lit by.
//
// The clock. One day is DAY_SECONDS of wall time (24 minutes by default: a minute an hour), and the
// scene is at 62 deg N on the Norwegian coast on a date that reseeds pick from late summer to
// autumn. Early September (day 250) is the default because it gives both a 34 deg noon sun and a
// midnight sun 22 deg below the horizon: a real day *and* a properly dark night, with the long low
// light either side that is the best thing this sky can do. Midsummer there never gets dark, which
// would quietly break "full day and night cycles".
//
// Where the sun and the moon are is not invented: `solarPosition` is the usual low-precision solar
// formula (mean longitude, equation of centre, obliquity) and `lunarPosition` is the
// Astronomical Almanac's low-precision lunar series, both reduced to right ascension and
// declination and then turned into the local horizon frame by the same matrix as the star
// catalogue. The moon therefore rises in the right place relative to the sun and shows the right
// phase, and the stars turn about a pole 62 deg up in the north.
//
// World axes: +x east, +z south (so north is -z), +y up, y = 0 at mean sea level.
//
// The stars and the Milky Way are the repository's shared files (assets/sky: the Hipparcos
// catalogue and NASA's Deep Star Maps band), which the web version loads through realsky.js and
// then draws with shaders of its own, divided by this scene's exposure. So this file reads the two
// files itself and draws them as sky.js does, rather than through the shared RealSky.swift, whose
// own drawing assumes a fixed exposure.

let LATITUDE = 62.0 // deg N: the mid-Norwegian coast
let DAY_SECONDS = 24.0 * 60 // wall seconds for one full day/night cycle
let SKY_RADIUS: Float = 9000 // m: where the sun, moon and star frame sit (inside the far plane)

// The sun's spectral irradiance at the top of the atmosphere, normalised to green = 1 and scaled so
// that a clear noon sun lands near 6 on three's physical light scale (as Hangar's sun did).
private let SUN_IRRADIANCE = D3(1.474 / 1.8504, 1.0, 1.91198 / 1.8504) * 6.4
// The moon is 1/400,000 of the sun, but the eye adapts: drawn at 1/2800, which is the ratio that
// makes a full moon read as a moonlit night rather than a black screen.
private let MOON_IRRADIANCE = D3(0.92, 0.96, 1.08) * (6.4 / 25000)
private let MS_ISO = 0.12 // isotropic stand-in for multiple scattering (tuned: blue hour and twilight)

private let TRANS_SIZE = 64
private let SKY_LUT_W = 192, SKY_LUT_H = 108

// MARK: - Positions of things in the sky

/// Days since J2000.0 for a day-of-year and a fraction of the day (UT), in 2026.
func julianDays(_ dayOfYear: Double, _ dayFraction: Double) -> Double {
    // 2026-01-01 00:00 UT is JD 2461041.5, i.e. 9497.0 days after J2000.0.
    9497 + (dayOfYear - 1) + dayFraction
}

/// Right ascension and declination of the sun (radians), low precision (0.01 deg is plenty).
func solarPosition(_ n: Double) -> (ra: Double, dec: Double, lambda: Double) {
    let L = (280.46 + 0.9856474 * n) * DEGd
    let g = (357.528 + 0.9856003 * n) * DEGd
    let lambda = L + 1.915 * DEGd * sin(g) + 0.02 * DEGd * sin(2 * g)
    let eps = (23.439 - 4e-7 * n) * DEGd
    return (atan2(cos(eps) * sin(lambda), cos(lambda)), asin(sin(eps) * sin(lambda)), lambda)
}

/// Ecliptic longitude, latitude and distance of the moon (radians, earth radii): the Astronomical
/// Almanac's low-precision series (about 0.3 deg, well inside what a 0.5 deg disc needs).
func lunarPosition(_ n: Double) -> (ra: Double, dec: Double, lambda: Double, beta: Double) {
    let T = n / 36525
    func d(_ x: Double) -> Double { x * DEGd }
    let lambda = d(218.32 + 481267.881 * T
        + 6.29 * sin(d(135.0 + 477198.87 * T))
        - 1.27 * sin(d(259.3 - 413335.36 * T))
        + 0.66 * sin(d(235.7 + 890534.22 * T))
        + 0.21 * sin(d(269.9 + 954397.74 * T))
        - 0.19 * sin(d(357.5 + 35999.05 * T))
        - 0.11 * sin(d(186.5 + 966404.03 * T)))
    let beta = d(5.13 * sin(d(93.3 + 483202.02 * T))
        + 0.28 * sin(d(228.2 + 960400.89 * T))
        - 0.28 * sin(d(318.3 + 6003.15 * T))
        - 0.17 * sin(d(217.6 - 407332.21 * T)))
    let eps = (23.439 - 4e-7 * n) * DEGd
    let cb = cos(beta), sb = sin(beta), cl = cos(lambda), sl = sin(lambda)
    let ra = atan2(sl * cb * cos(eps) - sb * sin(eps), cl * cb)
    let dec = asin(sb * cos(eps) + cb * sin(eps) * sl)
    return (ra, dec, lambda, beta)
}

/// The matrix that takes an ICRS equatorial unit vector to this scene's world frame (x east, y up,
/// z south) for a local sidereal time `lst` and latitude `lat` (radians). The stars, the sun and the
/// moon all go through it, which is why they agree.
func equatorialToWorld(_ lst: Double, _ lat: Double) -> simd_double3x3 {
    let c = cos(lat), s = sin(lat)
    // Rz(-lst) puts the meridian on +x, then the rows pick out east, up and south.
    let rz = simd_double3x3(rows: [D3(cos(lst), sin(lst), 0), D3(-sin(lst), cos(lst), 0), D3(0, 0, 1)])
    let horizon = simd_double3x3(rows: [D3(0, 1, 0), D3(c, 0, s), D3(s, 0, -c)])
    return horizon * rz
}

/// An (ra, dec) pair as a unit vector in this scene's world frame.
func skyDirection(_ ra: Double, _ dec: Double, _ mat: simd_double3x3) -> D3 {
    simd_normalize(mat * D3(cos(dec) * cos(ra), cos(dec) * sin(ra), sin(dec)))
}

// MARK: - The atmosphere on the CPU: the same integral as the shader, for the light colours

private let R_GROUND = 6360000.0, R_TOP = 6420000.0
private let BETA_R = [5.802e-6, 13.558e-6, 33.1e-6]
private let BETA_O = [0.65e-6, 1.881e-6, 0.085e-6]
private let BETA_M_E = 4.44e-6

private func hitSphere(_ oy: Double, _ dy: Double, _ dxz: Double, _ r: Double) -> Double {
    // Earth-centred: o = (0, oy, 0) with |o| = oy; d = (dxz, dy, 0), unit.
    let b = oy * dy
    let c = oy * oy - r * r
    let disc = b * b - c
    if disc < 0 { return -1 }
    let sd = disc.squareRoot()
    let t0 = -b - sd, t1 = -b + sd
    return t0 >= 0 ? t0 : t1
}

/// Transmittance from altitude `h` along a direction whose vertical component is `mu`, as [r, g, b].
/// Zero when the ray runs into the earth, which is what puts the sun out at sunset and draws the
/// earth's shadow up through a twilight sky. The same integral the shader's table bakes.
func cpuTransmittanceAt(_ h: Double, _ mu: Double, steps: Int = 16) -> [Double] {
    let oy = R_GROUND + max(h, 2)
    let dy = mu, dxz = max(0, 1 - mu * mu).squareRoot()
    if hitSphere(oy, dy, dxz, R_GROUND) > 0 { return [0, 0, 0] }
    let top = hitSphere(oy, dy, dxz, R_TOP)
    if !(top > 0) { return [1, 1, 1] }
    var tau = [0.0, 0.0, 0.0]
    for i in 0..<steps {
        let x0 = Double(i) / Double(steps), x1 = Double(i + 1) / Double(steps)
        let s0 = top * x0 * x0, s1 = top * x1 * x1
        let ds = s1 - s0, sm = 0.5 * (s0 + s1)
        let px = dxz * sm, py = oy + dy * sm
        let h = (px * px + py * py).squareRoot() - R_GROUND
        let dr = exp(-h / 8000), dm = exp(-h / 1200)
        let dz = max(0, 1 - abs(h - 25000) / 15000)
        for c in 0..<3 { tau[c] += (BETA_R[c] * dr + BETA_M_E * dm + BETA_O[c] * dz) * ds }
    }
    return tau.map { exp(-$0) }
}

/// Transmittance from sea level: the sun's or the moon's colour at the boat.
func cpuTransmittance(_ mu: Double, steps: Int = 24) -> [Double] { cpuTransmittanceAt(2, mu, steps: steps) }

// The brightness of the Milky Way map's stored value, on the screen, before the exposure divides
// it. The map holds radiance / 0.2 sRGB-encoded in an sRGB texture format, so the sampler hands
// back linear values and this gain is against those.
//
// Set by measurement. On a moonless night at this gain, looking at Cygnus 54 degrees up: the
// frame's median pixel is 4 of 255 and its ninetieth percentile 16, against 3.3 and 10.3 for a
// frame the same size 36 degrees off the galactic plane. Turn the band off and the same frame
// falls to 0.23, so out here it is the Milky Way, not the airglow, that lights the night sky -
// which is what a sea with no coast to windward actually looks like. The map's own plane-to-pole
// ratio of 4.4 survives into the render, and nothing in the band is near clipping.
private let MW_GAIN = 0.25

/// The Milky Way sphere's own frame, as a matrix taking its local axes to ICRS. three's
/// SphereGeometry wraps u round its local +y and puts u = 0 at local (-1, 0, 0); the map puts
/// right ascension a at u = 0.5 - a / 2pi with north at the top. Equating the two: local +y is the
/// north celestial pole (ICRS +z), and the local x and z axes are ICRS x and y. So the frame is the
/// identity with y and z exchanged, and setClock multiplies it by the equatorial-to-world matrix.
private let MW_FRAME = simd_double3x3(rows: [D3(1, 0, 0), D3(0, 0, 1), D3(0, 1, 0)])

// MARK: - Sky

final class Sky {
    /// A three.js light as the standard shader needs it: colour x intensity, and whether it is on.
    struct Light {
        var color = V3.zero
        var intensity: Float = 0
        var visible = false
        var irradiance: V3 { visible ? color * intensity : .zero }
    }

    let transLut: MTLTexture
    let skyLut: MTLTexture

    let dayOfYear: Double
    /// 0..1 of the day; set by setClock.
    private(set) var dayTime = 0.0
    private(set) var cycling = true

    private(set) var sunDir = D3(0, 1, 0)
    private(set) var moonDir = D3(0, -1, 0)
    private var moonElongation = 0.0
    private var skyMatrix = matrix_identity_double3x3

    // The shared uniforms this module owns (shaders.js: G).
    private(set) var sunColor = V3.zero
    private(set) var moonColor = V3.zero
    private(set) var skyLight = V3.zero
    private(set) var seaBounce = V3.zero
    private(set) var keyDir = V3(0, 1, 0)
    private(set) var keyColor = V3.zero
    private(set) var night: Float = 0
    private(set) var cloudDrift = 0.0
    private(set) var cloud = V4(0.30, 700, 900, 0.22)

    // The lights. The sun's shadow map is fitted to the boat (sunShadowMatrix).
    private(set) var sunLight = Light()
    private(set) var moonLight = Light()
    private var ambient = Light()
    private var ambientGround = V3(0.26, 0.40, 0.52)
    private var fill = Light()

    private let cloudSeed: Double

    // The cloud field, baked (see Shaders.sky: cloudCover): the broad noise over 320 km, which is as far
    // as a ray meets the cloud's shell, and the fine octaves over the 84 km within which they are used.
    // Both are squares of the field's own plane, which the wind carries over the world, so they only
    // have to be baked again when the camera has moved a good way across them.
    let cloudBroad: MTLTexture
    let cloudFine: MTLTexture
    private static let broadHalf = 160000.0, fineHalf = 42000.0
    private var broadCentre: D2?
    private var fineCentre: D2?
    /// The night sky's place among the transparent things (the scene adds it to its graph).
    let node = Node("sky")
    private var exposure = 1.0
    private var skyLuminance = 0.0
    private var moonGlow: Float = 1

    // The star points, the band and the moon.
    private var starBuffer: MTLBuffer?
    private var starCount = 0
    private var starScale: Float = 1.6
    private var starGain: Float = 1
    private var starCull: Float = 0.0015
    private var starsVisible = false
    private var mwMap: MTLTexture?
    private let mwMesh: GPUMesh
    private var mwGain: Float = 0
    private var mwVisible = false
    private let moonMesh: GPUMesh
    private let moonColorMap: MTLTexture?
    private let moonBumpMap: MTLTexture?
    private let moonDistance: Float
    private var moonMatrix = matrix_identity_float4x4
    private var moonSun = V3(1, 0, 0)
    private var moonGain: Float = 1
    private var moonVisible = false

    /// `dayOfYear` nil: reseeds pick a date from late summer to mid autumn: early dates give a bright,
    /// short night and late ones a long dark one, and both keep the long low light this latitude is
    /// worth having.
    init(_ rng: Rng, dayOfYear: Double? = nil, dayTime: Double = 0.30) {
        let gpu = GPU.shared
        transLut = gpu.target(.rgba16Float, width: TRANS_SIZE, height: TRANS_SIZE)
        skyLut = gpu.target(.rgba16Float, width: SKY_LUT_W, height: SKY_LUT_H)
        cloudBroad = gpu.target(.r16Float, width: 2048, height: 2048)
        cloudFine = gpu.target(.r16Float, width: 2048, height: 2048)
        self.dayOfYear = dayOfYear ?? Double(rng.int(225, 285))

        // buildMilkyWay / buildMoon.
        mwMesh = Geometry.sphere(radius: 1, widthSegments: 96, heightSegments: 48).upload()
        let distance = SKY_RADIUS * 0.9
        let radius = distance * tan(0.259 * DEG) // the moon is about 0.518 deg across
        moonMesh = Geometry.sphere(radius: radius, widthSegments: 72, heightSegments: 48).upload()
        moonDistance = distance
        moonColorMap = Assets.url("lroc_color_2k.jpg").flatMap { gpu.load($0, srgb: true) }
        moonBumpMap = Assets.url("ldem_3_8bit.jpg").flatMap { gpu.load($0, srgb: false) }

        cloudSeed = rng.range(0, 1000)
        bakeTransmittance()
        loadRealSky()
        setCloud(cloud.x, cloud.y, cloud.z, cloud.w)
        setClock(dayTime)
        node.layers = [.default, .world, .skyOnly]
        node.renderOrder = 900.5
        node.customDraw = { [unowned self] ctx, _ in self.drawNight(ctx) }
    }

    // MARK: Baking the tables

    private func bake(_ fragment: String, _ target: MTLTexture, _ params: V4) {
        let gpu = GPU.shared
        guard let cb = gpu.queue.makeCommandBuffer() else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let e = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        e.setRenderPipelineState(gpu.pipeline("postVertex", fragment, color: target.pixelFormat, depth: false))
        var p = (V4(Float(target.width), Float(target.height), 0, 0), params)
        e.setFragmentBytes(&p, length: MemoryLayout<(V4, V4)>.stride, index: 0)
        e.setFragmentTexture(transLut, index: 0)
        e.setFragmentSamplerState(gpu.lutSampler, index: 0)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        e.endEncoding()
        cb.commit()
    }

    private func bakeTransmittance() { bake("skyTransBake", transLut, .zero) }

    /// Re-bakes the sky table for the sun's current elevation. Cheap: 32 steps and one table read.
    private func bakeSky(_ sunY: Double) {
        bake("skyLutBake", skyLut, V4(Float(SUN_IRRADIANCE.x), Float(SUN_IRRADIANCE.y), Float(SUN_IRRADIANCE.z), Float(sunY)))
    }

    /// Keeps the baked cloud field under the camera. `camera`: its position in the true world
    /// (render position + origin); `wind`: the wind's direction, as the shaders have it.
    func updateCloudField(camera: D2, wind: D2) {
        // The field's own plane: the world, carried downwind (cloudField in the shader).
        let p = camera - wind * cloudDrift
        func centre(_ old: D2?, half: Double, slack: Double, size: Int) -> D2? {
            if let old, abs(p.x - old.x) < slack, abs(p.y - old.y) < slack { return nil }
            // On the texel grid, so a re-bake lays the same samples down where the two squares overlap.
            let texel = 2 * half / Double(size)
            return D2((p.x / texel).rounded() * texel, (p.y / texel).rounded() * texel)
        }
        if let c = centre(broadCentre, half: Sky.broadHalf, slack: 6000, size: cloudBroad.width) {
            broadCentre = c
            bake("skyCloudBroadBake", cloudBroad, V4(Float(c.x), Float(c.y), Float(Sky.broadHalf), 0))
        }
        if let c = centre(fineCentre, half: Sky.fineHalf, slack: 1500, size: cloudFine.width) {
            fineCentre = c
            bake("skyCloudFineBake", cloudFine, V4(Float(c.x), Float(c.y), Float(Sky.fineHalf), 0))
        }
    }

    // MARK: The shared sky files

    /// stars.bin: ten bytes a star: int16 x, y, z of the ICRS unit vector x 32767, uint8 (V + 2) x 16,
    /// uint8 r, g, b; brightest first. milkyway.astc: "MWASTC01", uint32 width, height, levels, then
    /// per level uint32 size and ASTC 4x4 sRGB blocks. Whichever is missing is simply absent.
    private func loadRealSky() {
        let gpu = GPU.shared
        if let url = Assets.sky("stars", "bin", repoPath: "hangar/html/data/stars.bin"), let data = try? Data(contentsOf: url) {
            let count = data.count / 10
            var verts = [V4](repeating: .zero, count: count * 2)
            data.withUnsafeBytes { raw in
                for i in 0..<count {
                    let o = i * 10
                    let x = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: o, as: Int16.self)))
                    let y = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: o + 2, as: Int16.self)))
                    let z = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: o + 4, as: Int16.self)))
                    let len = (x * x + y * y + z * z).squareRoot()
                    let l = len == 0 ? 1 : len
                    let mag = Float(raw[o + 6]) / 16 - 2
                    verts[i * 2] = V4(x / l, y / l, z / l, mag)
                    verts[i * 2 + 1] = V4(Float(raw[o + 7]) / 255, Float(raw[o + 8]) / 255, Float(raw[o + 9]) / 255, 0)
                }
            }
            starBuffer = gpu.buffer(verts)
            starCount = count
        } else {
            NSLog("Trawler: the star catalogue is missing; the sky goes without stars")
        }
        if let url = Assets.sky("milkyway", "astc", repoPath: "assets/sky/build/milkyway.astc"), let data = try? Data(contentsOf: url),
           data.count > 20, String(data: data.prefix(8), encoding: .ascii) == "MWASTC01" {
            data.withUnsafeBytes { raw in
                func u32(_ o: Int) -> Int { Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: o, as: UInt32.self))) }
                let w = u32(8), h = u32(12), levels = u32(16)
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .astc_4x4_srgb, width: w, height: h, mipmapped: true)
                d.mipmapLevelCount = min(levels, d.mipmapLevelCount)
                d.usage = .shaderRead
                guard let t = gpu.device.makeTexture(descriptor: d) else { return }
                var o = 20
                for level in 0..<d.mipmapLevelCount {
                    guard o + 4 <= raw.count else { return }
                    let size = u32(o)
                    o += 4
                    guard o + size <= raw.count else { return }
                    let lw = max(1, w >> level), lh = max(1, h >> level)
                    t.replace(region: MTLRegionMake2D(0, 0, lw, lh), mipmapLevel: level, slice: 0, withBytes: raw.baseAddress! + o,
                              bytesPerRow: ((lw + 3) / 4) * 16, bytesPerImage: 0)
                    o += size
                }
                mwMap = t
            }
        } else {
            NSLog("Trawler: milkyway.astc is missing; the sky goes without the Milky Way")
        }
    }

    // MARK: The clock

    /// Puts the clock at `t` in [0, 1) of the day and recomputes everything that follows from it.
    func setClock(_ t: Double) {
        dayTime = t - floor(t)
        let n = julianDays(dayOfYear, dayTime)
        let lat = LATITUDE * DEGd
        let sun = solarPosition(n)
        // Local sidereal time, defined so that dayTime 0.5 is local solar noon (the sun's hour angle
        // zero). Because the sun's right ascension creeps about a degree a day, the stars drift four
        // minutes a day against the clock on their own, which is exactly what they do.
        let lst = sun.ra + (dayTime - 0.5) * TAUd
        let mat = equatorialToWorld(lst, lat)
        skyMatrix = mat

        let moon = lunarPosition(n)
        sunDir = skyDirection(sun.ra, sun.dec, mat)
        moonDir = skyDirection(moon.ra, moon.dec, mat)
        // Phase: the moon's elongation from the sun along the ecliptic decides which limb is lit.
        moonElongation = atan2(sin(moon.lambda - sun.lambda), cos(moon.lambda - sun.lambda))
        applyLights()
    }

    private static func setLight(_ light: inout Light, _ irradiance: D3, _ cutoff: Double) {
        let m = max(irradiance.x, irradiance.y, irradiance.z)
        light.intensity = Float(m)
        light.visible = m > cutoff
        if m > 1e-8 { light.color = V3(Float(irradiance.x / m), Float(irradiance.y / m), Float(irradiance.z / m)) }
    }

    /// The sun and moon colours, the sky's ambient, and the lights, from the two directions.
    func applyLights() {
        let sy = sunDir.y, my = moonDir.y
        // Direct sunlight: the real transmittance, faded out through the last degree at the horizon
        // (refraction and the disc's own size make the last of it soft rather than a step).
        let st = cpuTransmittance(max(sy, 0))
        let sunFade = smoothstep(-0.012, 0.025, sy)
        let sun = D3(st[0] * SUN_IRRADIANCE.x * sunFade, st[1] * SUN_IRRADIANCE.y * sunFade, st[2] * SUN_IRRADIANCE.z * sunFade)
        let mt = cpuTransmittance(max(my, 0))
        let moonFade = smoothstep(-0.012, 0.03, my)
        // The moon's own brightness by phase: a thin crescent gives almost nothing.
        let phase = 0.5 * (1 + cos(moonElongation))
        let lit = pow(phase, 1.7) * 0.92 + 0.02
        let moonK: Double = moonFade * lit
        let moon = D3(mt[0] * MOON_IRRADIANCE.x * moonK, mt[1] * MOON_IRRADIANCE.y * moonK, mt[2] * MOON_IRRADIANCE.z * moonK)

        sunColor = V3(sun)
        moonColor = V3(moon)
        bakeSky(sy)

        // Sky light: what the whole hemisphere puts on an upward face. Integrated from the same model
        // over a handful of directions, which is cheap and keeps the ambient honest at twilight.
        let skyIrr = skyIrradiance(sy, moon)
        night = Float(smoothstep(0.02, -0.09, sy)) // 0 by day, 1 once the sun is 5 deg down
        skyLight = V3(skyIrr)
        // The sea bounces a little light back up under the bulwarks and into the house.
        let bounce: D3 = skyIrr * D3(0.16, 0.19, 0.22) + sun * 0.02
        seaBounce = V3(bounce)

        let sunStrong = simd_length(sun) >= simd_length(moon)
        keyDir = V3(sunStrong ? sunDir : moonDir)
        keyColor = V3(sunStrong ? sun : moon)

        Sky.setLight(&sunLight, sun, 0.002)
        Sky.setLight(&moonLight, moon, 0.0004)
        // Three r155+ lights are physical: a hemisphere light of intensity 1 gives about albedo/pi, so
        // the sky's irradiance has to be multiplied up to read as the light it really is.
        let m = max(skyIrr.x, skyIrr.y, skyIrr.z)
        // The floor is starlight on the deck: small, so that at night the boat's own lamps are the
        // light and not this (the wheelhouse is lit by this too, there being no way to keep it out).
        ambient.intensity = Float(max(m * 3.0, 0.0004))
        let skyHue: V3 = V3(skyIrr / max(m, 1e-30))
        if m > 1e-8 { ambient.color = skyHue }
        // Looking down you see the sea, which is darker and bluer than the sky above it.
        ambientGround = V3(0.26, 0.40, 0.52)
        // The floor is a moonless night's starlight and airglow, and it has to stay small: the
        // wheelhouse lamps put about 0.00025 on their surfaces, and a floor of 0.0008 was three times
        // that - one big flat light behind the camera that washed the cabin out and buried every
        // shadow the lamps cast.
        fill.intensity = Float(max(m * 0.9, 0.0002))
        if m > 1e-8 { fill.color = skyHue }

        // The moon's disc: where it sits, which way it faces, and which limb its sun lights.
        let md = V3(moonDir)
        let toViewer = -md
        let q = quatFromTo(V3(1, 0, 0), toViewer)
        moonMatrix = simd_float4x4(translation: md * moonDistance) * simd_float4x4(q)
        // The moon's sun lies at the elongation angle from the direction back to us, in the plane
        // through the moon, the earth and the sun (approximated by the ecliptic's local plane).
        var right = toViewer.cross(V3(0, 1, 0))
        if right.lengthSquared < 1e-6 { right = V3(1, 0, 0) }
        right = right.normalized
        let e = Float(moonElongation)
        moonSun = (toViewer * cos(e) + right * sin(e)).normalized
        moonVisible = my > -0.05

        skyLuminance = skyIrr.y
        applyExposure()
        moonGlow = Float(smoothstep(-0.03, 0.05, my))
    }

    /// The sky's irradiance on a horizontal surface, as a linear RGB vector: the same single-scattering
    /// integral as the table, summed over nine directions with cosine weights. Three steps each, which
    /// is rough but only ever feeds a light's intensity.
    private func skyIrradiance(_ sunY: Double, _ moonIrr: D3?) -> D3 {
        let dirs: [(Double, Double)] = [
            (0, 1), (0.5, 0.866), (-0.5, 0.866), (0.87, 0.5), (-0.87, 0.5),
            (0.99, 0.14), (-0.99, 0.14), (0.7, 0.71), (-0.7, 0.71),
        ]
        var r = 0.0, g = 0.0, b = 0.0, wsum = 0.0
        let sxz = max(0, 1 - sunY * sunY).squareRoot()
        for (h, y) in dirs {
            let w = max(y, 0)
            let cosT = clamp(h * sxz + y * sunY, -1, 1)
            let L = scatterAlong(y, cosT, sunY)
            r += L[0] * w; g += L[1] * w; b += L[2] * w
            wsum += w
        }
        let k = (Double.pi / max(wsum, 1e-6)) * 0.42
        var out = D3(r * k, g * k, b * k)
        // The night floor: the moon lights the whole sky, and airglow and starlight light the rest.
        // The airglow figure is tiny on purpose; the camera's adaptation is what makes a moonless
        // night readable, not a fake ambient that would flatten the moonlight when there is one.
        if let moonIrr { out += moonIrr * 0.5 }
        out.x += 1.1e-5; out.y += 1.4e-5; out.z += 2.0e-5
        return out
    }

    /// One direction's single-scattered radiance, six steps, with the sun's transmittance taken at
    /// each sample's own altitude. That last part is the whole of twilight: once the sun is below the
    /// observer's horizon the low samples sit in the earth's shadow and only the high ones are lit,
    /// so the glow rises up the sky and dies the way it really does. A sample `h` metres up sees the
    /// sun `sqrt(2h/R)` radians higher than the observer does, which is the horizon dip.
    private func scatterAlong(_ dirY: Double, _ cosT: Double, _ sunY: Double) -> [Double] {
        let oy = R_GROUND + 2
        let dy = max(dirY, 0.004), dxz = max(0, 1 - dy * dy).squareRoot()
        let top = hitSphere(oy, dy, dxz, R_TOP)
        let pR = 0.05968310365 * (1 + cosT * cosT)
        let gm = 0.8, g2 = gm * gm
        let pM = 0.1193662073 * (1 - g2) / ((2 + g2) * pow(max(1 + g2 - 2 * gm * cosT, 1e-4), 1.5))
        var L = [0.0, 0.0, 0.0]
        var T = [1.0, 1.0, 1.0]
        let N = 6
        let sunIrr = [SUN_IRRADIANCE.x, SUN_IRRADIANCE.y, SUN_IRRADIANCE.z]
        for i in 0..<N {
            let x0 = Double(i) / Double(N), x1 = Double(i + 1) / Double(N)
            let s0 = top * x0 * x0, s1 = top * x1 * x1
            let ds = s1 - s0, sm = 0.5 * (s0 + s1)
            let px = dxz * sm, py = oy + dy * sm
            let h = (px * px + py * py).squareRoot() - R_GROUND
            let dr = exp(-h / 8000), dm = exp(-h / 1200)
            let dz = max(0, 1 - abs(h - 25000) / 15000)
            let muSun = sunY + max(2 * h / R_GROUND, 0).squareRoot()
            let ts = muSun > 0 ? cpuTransmittanceAt(h, muSun, steps: 10) : [0, 0, 0]
            for c in 0..<3 {
                let sR = BETA_R[c] * dr, sM = 3.996e-6 * dm
                L[c] += T[c] * ts[c] * (sR * pR + sM * pM + (sR + sM) * MS_ISO) * ds * sunIrr[c]
                T[c] *= exp(-(BETA_R[c] * dr + BETA_M_E * dm + BETA_O[c] * dz) * ds)
            }
        }
        return L
    }

    // MARK: The frame

    /// Advances the clock (when it is not pinned) and the cloud drift.
    func step(_ dt: Double, windSpeed: Double, pixelRatio: Float) {
        if cycling { setClock(dayTime + dt / DAY_SECONDS) } else { applyLights() }
        // Cloud drifts downwind at about 60% of the surface wind: a distance, not a clock, so that a
        // rising wind really does push the sky along faster. Wrapped so the field keeps its precision.
        cloudDrift = (cloudDrift + dt * windSpeed * 0.6).truncatingRemainder(dividingBy: 2000000)
        starScale = 1.3 * pixelRatio
    }

    /// Tells the sky what exposure the camera has settled on. The stars and the moon are drawn at a
    /// fixed screen brightness, so they are divided by it; they also wash out as the sky brightens,
    /// which is the real reason you cannot see a star at noon.
    func setExposure(_ exposure: Double) {
        self.exposure = exposure
        applyExposure()
    }

    private func applyExposure() {
        let e = max(exposure, 1e-3)
        let lum = skyLuminance
        let wash = clamp01(1 - smoothstep(0.0012, 0.03, lum))
        starGain = Float((wash * 1.35) / e)
        // Both of these are brightnesses on the screen, so both are divided by the exposure.
        starCull = Float(0.0015 / e)
        starsVisible = starBuffer != nil && Double(starGain) * e > 0.012
        // The band washes out faster than the stars do: a star is a point and survives a brightening
        // sky for a while, where the Milky Way is a low-contrast smear over a large solid angle and
        // is the first thing to go. Hence the same wash raised to a power.
        mwGain = Float((MW_GAIN * wash * wash) / e)
        mwVisible = mwMap != nil && Double(mwGain) * e > 0.0006
        // The moon is bright enough to stay visible by day, but it should never bloom at night.
        moonGain = Float((18 * smoothstep(-0.03, 0.04, moonDir.y)) / e)
    }

    /// Sets the cloud state (cover 0..1, base m, thickness m, darkness 0..1) in the shared uniform.
    func setCloud(_ cover: Float, _ base: Float, _ thickness: Float, _ darkness: Float) {
        cloud = V4(cover, base, thickness, darkness)
    }

    /// Pins the clock to `t` (0..1), or lets it run again with nil.
    func setTime(_ t: Double?) {
        cycling = t == nil
        if let t { setClock(t) }
    }

    /// The sun's shadow camera, kept on the boat (scene.js: followShadow; sky.js: the light's box). The
    /// shadow only ever has to cover the boat: she is the only thing in this scene that casts one
    /// anybody can see. A 38 m box round her at 2048 is 1.9 cm a texel, which is enough for a stay's
    /// shadow across the deck.
    func sunShadowMatrix(boat p: V3) -> simd_float4x4 {
        let target = V3(p.x, p.y + 3, p.z)
        let s = V3(sunDir)
        let eye = V3(p.x + s.x * 120, p.y + s.y * 120 + 3, p.z + s.z * 120)
        let view = simd_float4x4(lookAt: eye, target: target, up: V3(0, 1, 0))
        return simd_float4x4(orthoLeft: -19, right: 19, bottom: -19, top: 19, near: 1, far: 220) * view
    }

    /// three's shadow.bias and shadow.normalBias of the sun.
    static let sunShadowBias = V4(0.04, 0.0005, 0, 0)

    /// Copies what the sky decided into a frame's uniforms.
    func write(_ f: inout FrameData) {
        f.clock.y = Float(dayTime)
        f.clock.z = night
        f.sunDir = V4(V3(sunDir), f.sunDir.w)
        f.moonDir = V4(V3(moonDir), 0)
        f.sunColor = V4(sunColor, 0)
        f.moonColor = V4(moonColor, 0)
        f.keyDir = V4(keyDir, 0)
        f.keyColor = V4(keyColor, 0)
        f.skyLight = V4(skyLight, 0)
        f.seaBounce = V4(seaBounce, 0)
        f.cloud = cloud
        if let b = broadCentre { setElement(&f.spare, 0, V4(Float(b.x), Float(b.y), Float(0.5 / Sky.broadHalf), 0)) }
        if let c = fineCentre { setElement(&f.spare, 1, V4(Float(c.x), Float(c.y), Float(0.5 / Sky.fineHalf), 0)) }
        f.origin.z = Float(cloudDrift)
        let fillC = fill.color * fill.intensity
        f.hemiSky = V4(ambient.color * ambient.intensity + fillC, 0)
        f.hemiGround = V4(ambientGround * ambient.intensity + fillC, 0)
        setElement(&f.dirDir, 0, V4(V3(sunDir), 0))
        setElement(&f.dirColor, 0, V4(sunLight.irradiance, sunLight.visible ? 0 : -1))
        setElement(&f.dirDir, 1, V4(V3(moonDir), 0))
        setElement(&f.dirColor, 1, V4(moonLight.irradiance, -1))
    }

    // MARK: Drawing

    private struct SkyParams {
        var model = matrix_identity_float4x4
        var a = V4.zero
        var b = V4.zero
    }

    /// The dome (render order 900, an opaque thing): after the opaque world, with the depth test on so
    /// it only costs the pixels nothing else covered, and before anything transparent.
    func drawDome(_ ctx: DrawContext) {
        guard !ctx.isShadow, ctx.shows([.default, .world, .skyOnly]) else { return }
        let e = ctx.encoder, gpu = GPU.shared
        e.setCullMode(.none)
        // One screen-filling triangle at the far plane.
        ctx.use("skyVertex", "skyFragment", depthWrite: false)
        e.setDepthStencilState(gpu.depthTestEqual)
        var p = SkyParams(a: V4(0.00465, moonGlow, 0, 0))
        e.setFragmentBytes(&p, length: MemoryLayout<SkyParams>.stride, index: 1)
        e.setFragmentTexture(cloudBroad, index: 0)
        e.setFragmentTexture(cloudFine, index: 1)
        e.setFragmentSamplerState(gpu.repeatLinearSampler, index: 4)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }

    /// The band, the stars and the moon, in that order (render orders 900.5, 901, 902), among the
    /// transparent things: after the spray, before the glass.
    private func drawNight(_ ctx: DrawContext) {
        let e = ctx.encoder, gpu = GPU.shared
        e.setCullMode(.none)

        // The Milky Way: after the dome, which is opaque, and with the stars and the moon over it.
        if mwVisible, let map = mwMap {
            ctx.use("skyBandVertex", "skyBandFragment", blend: .additive, depthWrite: false)
            e.setDepthStencilState(gpu.depthTestEqual)
            let m = skyMatrix * MW_FRAME
            var p = SkyParams(model: Sky.matrix4(m), a: V4(mwGain, 0, 0, 0))
            e.setVertexBytes(&p, length: MemoryLayout<SkyParams>.stride, index: 2)
            e.setFragmentBytes(&p, length: MemoryLayout<SkyParams>.stride, index: 1)
            e.setFragmentTexture(map, index: 0)
            e.setFragmentSamplerState(gpu.skySampler, index: 4)
            mwMesh.draw(e)
        }

        if starsVisible, let stars = starBuffer {
            ctx.use("skyStarVertex", "skyStarFragment", blend: .additive, depthWrite: false)
            e.setDepthStencilState(gpu.depthTestEqual)
            var p = SkyParams(model: Sky.matrix4(skyMatrix), a: V4(starScale, starGain, starCull, 0))
            e.setVertexBytes(&p, length: MemoryLayout<SkyParams>.stride, index: 2)
            e.setVertexBuffer(stars, offset: 0, index: 0)
            e.drawPrimitives(type: .point, vertexStart: 0, vertexCount: starCount)
        }

        if moonVisible {
            ctx.use("skyMoonVertex", "skyMoonFragment", blend: .additive, depthWrite: false)
            e.setDepthStencilState(gpu.depthTestEqual)
            e.setFrontFacing(ctx.frontFacing)
            e.setCullMode(.back)
            var p = SkyParams(model: moonMatrix, a: V4(moonSun, moonGain))
            e.setVertexBytes(&p, length: MemoryLayout<SkyParams>.stride, index: 2)
            e.setFragmentBytes(&p, length: MemoryLayout<SkyParams>.stride, index: 1)
            e.setFragmentTexture(moonColorMap ?? gpu.white, index: 0)
            e.setFragmentTexture(moonBumpMap ?? gpu.blank, index: 1)
            moonMesh.draw(e)
            e.setCullMode(.none)
        }
    }

    private static func matrix4(_ m: simd_double3x3) -> simd_float4x4 {
        simd_float4x4(columns: (V4(V3(m.columns.0), 0), V4(V3(m.columns.1), 0), V4(V3(m.columns.2), 0), V4(0, 0, 0, 1)))
    }
}

// MARK: - Shaders

extension Shaders {
    static let sky = """

    // MARK: - Sky (sky.js)

    struct BakeParams { float4 size; float4 p; };

    /// Looks the transmittance table up while the sky table is being baked (ATMOS_BAKE).
    inline float3 lookupTrans(texture2d<float> trans, sampler s, float h, float mu) {
        return trans.sample(s, transUv(h, mu), level(0.0)).rgb;
    }

    fragment float4 skyTransBake(PostOut in [[stage_in]], constant BakeParams& P [[buffer(0)]]) {
        float2 uv = in.position.xy / P.size.xy;
        float mu = uv.x * 2.0 - 1.0;
        float h = uv.y * uv.y * LUT_MAX_ALT;
        float3 o = float3(0.0, R_GROUND + h, 0.0);
        float3 d = float3(sqrt(max(0.0, 1.0 - mu * mu)), mu, 0.0);
        // A ray that runs into the earth carries no sunlight: that is the earth's shadow at twilight.
        if (atmosHit(o, d, R_GROUND) > 0.0) return float4(0.0, 0.0, 0.0, 1.0);
        float top = atmosHit(o, d, R_TOP);
        float3 tau = float3(0.0);
        const int N = 40;
        for (int i = 0; i < N; i++) {
            float x0 = float(i) / float(N), x1 = float(i + 1) / float(N);
            float s0 = top * x0 * x0, s1 = top * x1 * x1;
            float ds = s1 - s0, sm = 0.5 * (s0 + s1);
            float hh = length(o + d * sm) - R_GROUND;
            float3 dens = atmosDensity(hh);
            tau += (BETA_R * dens.x + float3(BETA_M_E) * dens.y + BETA_O * dens.z) * ds;
        }
        return float4(exp(-tau), 1.0);
    }

    /// p.xyz = the sun's irradiance, p.w = the sun's vertical component; in this table the sun is at azimuth 0.
    fragment float4 skyLutBake(PostOut in [[stage_in]], constant BakeParams& P [[buffer(0)]],
                               texture2d<float> transLut [[texture(0)]], sampler s [[sampler(0)]]) {
        float2 uv = in.position.xy / P.size.xy;
        float sunY = P.p.w;
        float az = uv.x * 3.14159265;
        // The inverse of skyUv's v: rows below the horizon repeat the grazing ray.
        float t = uv.y * uv.y * 1.1 - 0.1;
        float y = clamp(t, 0.0, 1.0);
        float horiz = sqrt(max(0.0, 1.0 - y * y));
        float3 dir = float3(horiz * cos(az), y, horiz * sin(az));
        float3 sun = float3(sqrt(max(0.0, 1.0 - sunY * sunY)), sunY, 0.0);
        float cosT = dot(dir, sun);
        float pR = phaseRayleigh(cosT), pM = phaseMie(cosT);

        float3 o = float3(0.0, R_GROUND + 2.0, 0.0);
        float top = atmosHit(o, dir, R_TOP);
        float3 L = float3(0.0);
        float3 T = float3(1.0);
        const int N = 32;
        for (int i = 0; i < N; i++) {
            float x0 = float(i) / float(N), x1 = float(i + 1) / float(N);
            float s0 = top * x0 * x0, s1 = top * x1 * x1;
            float ds = s1 - s0, sm = 0.5 * (s0 + s1);
            float3 p = o + dir * sm;
            float h = length(p) - R_GROUND;
            float3 dens = atmosDensity(h);
            float3 ext = BETA_R * dens.x + float3(BETA_M_E) * dens.y + BETA_O * dens.z;
            float3 up = normalize(p);
            // Sunlight reaching this sample: blocked by the earth, else the baked outward transmittance.
            float3 Tsun = atmosHit(p, sun, R_GROUND) > 0.0 ? float3(0.0) : lookupTrans(transLut, s, h, dot(up, sun));
            float3 sR = BETA_R * dens.x, sM = float3(BETA_M_S) * dens.y;
            L += T * Tsun * (sR * pR + sM * pM + (sR + sM) * \(MS_ISO)) * ds;
            T *= exp(-ext * ds);
        }
        return float4(L * P.p.xyz, 1.0);
    }

    // Clouds. Both layers sit on spherical shells, so they come down to the horizon at the right
    // distance (a 700 m base meets the sea about 95 km away) rather than running off to infinity on a
    // flat plane, and the slab is genuinely marched through: six steps between the base shell and the
    // top shell, each one lit by three taps toward the sun. That is what gives a cumulus a dark base,
    // a bright crown, a lit rim where the sun is behind it, and an edge you can see into.
    //
    // The horizontal field is coverage; the vertical profile turns it into a body: a flat base, a
    // swelling middle, and a top that rises higher where the coverage is deeper, because that is what
    // a convective cloud does. Detail octaves fade out with distance so nothing shimmers at the rim,
    // and the marched length is capped so a grazing ray near the horizon does not take six samples
    // 18 km apart (its density is scaled instead).

    /// Billowed noise in 0..1: |n| creases give the cauliflower lumps a smooth fbm never has.
    float billow(float2 p) {
        float v = 0.0, a = 0.5;
        for (int i = 0; i < 3; i++) {
            v += a * abs(vnoise(p) * 2.0 - 1.0);
            p = p * 2.17 + 9.3;
            a *= 0.5;
        }
        return v * 1.142857; // three octaves sum to 0.875 at most
    }

    /// fbm2d normalised to 0..1, so thresholds below mean what they say.
    float fbmN(float2 p, int octaves) {
        float norm = octaves == 2 ? 1.333333 : (octaves == 3 ? 1.142857 : 1.066667);
        return fbm2d(p, octaves) * norm;
    }

    /// The cloud field's own horizontal coordinate: the world, carried downwind.
    inline float2 cloudField(constant Frame& F, float2 p, float driftScale) {
        return p + F.origin.xy - F.weather.zw * (F.origin.z * driftScale);
    }

    /// The cloud field's two noises at a point of its own plane (the world carried downwind), before
    /// the weather's threshold: the broad field, and the fine octaves that break its edges up.
    /// One big domain warp curls the cells into fronts instead of a grid of blobs.
    float cloudBroad(float2 field) {
        float2 q2 = field * 0.00035;
        float2 w = float2(fbmN(q2 * 0.4 + 3.1, 2), fbmN(q2 * 0.4 + 8.7, 2)) - 0.5;
        q2 += w * 1.1;
        return fbmN(q2, 3) * 0.7 + (1.0 - billow(q2 * 2.1)) * 0.3;
    }
    float cloudFine(float2 field) {
        float2 q2 = field * 0.00035;
        float2 w = float2(fbmN(q2 * 0.4 + 3.1, 2), fbmN(q2 * 0.4 + 8.7, 2)) - 0.5;
        q2 += w * 1.1;
        return 1.0 - billow(q2 * 7.4 + 21.0);
    }

    /// The two noises laid out over a square of the field (Sky.updateCloudField). p.xy = the square's
    /// centre, p.z = its half extent.
    fragment float4 skyCloudBroadBake(PostOut in [[stage_in]], constant BakeParams& P [[buffer(0)]]) {
        float2 uv = in.position.xy / P.size.xy;
        return float4(cloudBroad(P.p.xy + (uv * 2.0 - 1.0) * P.p.z), 0.0, 0.0, 1.0);
    }
    fragment float4 skyCloudFineBake(PostOut in [[stage_in]], constant BakeParams& P [[buffer(0)]]) {
        float2 uv = in.position.xy / P.size.xy;
        return float4(cloudFine(P.p.xy + (uv * 2.0 - 1.0) * P.p.z), 0.0, 0.0, 1.0);
    }

    /// The baked field: the broad noise out to the horizon and the fine one round the boat, and where
    /// each lies (Frame.spare[0] and [1]: centre x, z, 1 / (2 x half extent)).
    struct CloudField { texture2d<float> broad; texture2d<float> fine; sampler s; };

    /// The horizontal coverage field, 0..1. 'detail' keeps the fine octaves; 0 at the far horizon.
    /// The web version works the ten octaves of noise out at every one of the march's samples (and
    /// thirteen with the detail); here they are read from the two bakes, which is the same field.
    float cloudCover(constant Frame& F, CloudField C, float2 p, float detail) {
        float2 field = cloudField(F, p, 1.0);
        float n = C.broad.sample(C.s, (field - F.spare[0].xy) * F.spare[0].z + 0.5, level(0.0)).r;
        if (detail > 0.01) {
            float fine = C.fine.sample(C.s, (field - F.spare[1].xy) * F.spare[1].z + 0.5, level(0.0)).r;
            n = mix(n, n * 0.74 + fine * 0.26, detail);
        }
        // The field sits around 0.5, so the threshold runs from a near-clear sky to an overcast one.
        float thr = 0.52 + (0.5 - F.cloud.x) * 0.62;
        return sstep(thr, thr + 0.17, n);
    }

    /// Density inside the slab at a horizontal point and a height fraction 'h' (0 at the base, 1 at the
    /// top). The profile is the cloud's body; the erosion at the top is what makes a ragged crown.
    float cloudDensity(constant Frame& F, float2 p, float h, float cov, float detail) {
        if (cov < 0.002) return 0.0;
        // Deeper coverage builds higher: a fair-weather puff fills a third of the slab, a shower cloud
        // most of it.
        float top = mix(0.30, 1.0, cov);
        float body = sstep(0.0, 0.10, h) * (1.0 - sstep(top * 0.55, top, h));
        float d = cov * body;
        if (detail > 0.01) {
            // Erode the edges and the crown, more the higher up and the thinner the cloud.
            float2 q2 = cloudField(F, p, 1.0) * 0.0021;
            float e = billow(q2 + float2(0.0, h * 3.0)) * detail * (0.25 + 0.5 * h);
            d -= e * (1.0 - cov) * 1.1;
        }
        return max(d, 0.0);
    }

    /// Where a ray from sea level meets a shell 'alt' metres up, and how far that is.
    float cloudShellHit(float3 ro, float3 rd, float alt) {
        float oy = R_GROUND + max(ro.y, 0.0);
        return atmosHit(float3(0.0, oy, 0.0), rd, R_GROUND + alt);
    }

    /// Henyey-Greenstein, the phase function clouds are usually given.
    float hg(float c, float g) {
        float g2 = g * g;
        return 0.0795774715 * (1.0 - g2) / pow(max(1.0 + g2 - 2.0 * g * c, 1e-4), 1.5);
    }

    /// The cumulus layer along a ray: (rgb, alpha), premultiplied by nothing (mix with it).
    /// 'quality' 1 is the sky's own pass; the water's reflection pays about a third of it.
    float4 cumulus(constant Frame& F, Atmos A, CloudField C, float3 ro, float3 rd, float3 sunDir, float3 sunCol, float quality) {
        if (rd.y < 0.0015 || F.cloud.x < 0.02) return float4(0.0);
        float base = F.cloud.y, thick = F.cloud.z;
        float dB = cloudShellHit(ro, rd, base);
        float dT = cloudShellHit(ro, rd, base + thick);
        if (dB <= 0.0 || dT <= dB) return float4(0.0);
        // A grazing ray crosses tens of kilometres of slab; march a capped length and carry the rest as
        // extra density, so the horizon stays thick without paying for samples 18 km apart.
        float full = dT - dB;
        float span = min(full, 26000.0);
        float pathScale = min(full / span, 5.0);

        int steps = quality > 0.6 ? 6 : 3;
        float stepLen = span / float(steps) * pathScale;
        float detail0 = quality * (1.0 - sstep(5000.0, 40000.0, dB));
        // Extinction per metre at density 1: a 900 m cloud at full density is all but opaque.
        float sigma0 = 0.0055 * mix(1.0, 2.0, F.cloud.w);
        float cosS = dot(rd, sunDir);
        // Two lobes: the strong forward one that makes a silver lining, and a near-isotropic one.
        // Henyey-Greenstein's forward peak is unbounded as the scattering angle goes to zero, and a
        // cloud lit from directly behind would come out at forty times the sun. Real multiple scattering
        // smears that peak out, so it is capped; uncapped it blows a handful of pixels to white wherever
        // a wave happens to reflect a ray straight at the sun through a cloud.
        float phase = min(mix(hg(cosS, 0.74), hg(cosS, -0.15), 0.42), 4.5);
        float3 ambientUp = skyRadiance(F, A, float3(0.0, 1.0, 0.0)) * mix(1.4, 0.4, F.cloud.w);
        float3 ambientDown = skyRadiance(F, A, normalize(float3(rd.x, 0.06, rd.z))) * 0.35;

        float transmit = 1.0;
        float3 scattered = float3(0.0);
        for (int i = 0; i < 6; i++) {
            if (i >= steps) break;
            float f = (float(i) + 0.5) / float(steps);
            float t = dB + span * f;
            float3 p = ro + rd * t;
            float alt = length(float3(0.0, R_GROUND + max(ro.y, 0.0), 0.0) + rd * t) - R_GROUND;
            float h = clamp((alt - base) / thick, 0.0, 1.0);
            float detail = detail0 * (1.0 - sstep(5000.0, 40000.0, t));
            float cov = cloudCover(F, C, p.xz, detail);
            float d = cloudDensity(F, p.xz, h, cov, detail);
            if (d < 0.002) continue;
            float sigma = d * sigma0;

            // Light: three taps toward the sun through the slab, at a step that keeps them inside it.
            float lightStep = thick * 0.33 / max(abs(sunDir.y), 0.2);
            float tau = 0.0;
            for (int j = 1; j <= 3; j++) {
                if (quality < 0.6 && j > 1) break;
                float3 sp = p + sunDir * (lightStep * float(j));
                float sAlt = alt + sunDir.y * lightStep * float(j);
                float sh = clamp((sAlt - base) / thick, 0.0, 1.0);
                float sCov = cloudCover(F, C, sp.xz, detail * 0.5);
                tau += cloudDensity(F, sp.xz, sh, sCov, 0.0) * sigma0 * lightStep;
            }
            if (quality < 0.6) tau *= 3.0;
            float sunT = exp(-tau);
            // Beer-powder: the dark core of a cumulus, and the bright scattering just inside its edge.
            float powder = 1.0 - exp(-d * 6.0);
            float3 L = sunCol * sunT * phase * 3.1 * mix(0.35, 1.0, powder)
                     + mix(ambientDown, ambientUp, h) * mix(0.35, 1.0, 1.0 - d);
            float a = 1.0 - exp(-sigma * stepLen);
            scattered += transmit * a * L;
            transmit *= 1.0 - a;
            if (transmit < 0.01) break;
        }
        float alpha = 1.0 - transmit;
        if (alpha < 0.004) return float4(0.0);
        // Thirty kilometres of air between us and a cloud is as much air as the cloud is cloud: without
        // this the horizon band stays a crisp white frieze instead of fading into the sky behind it.
        return float4(applyAerial(F, A, scattered / alpha, rd, dB), alpha);
    }

    /// A thin cirrus veil much higher up: cheap, and it is what makes a fine day look fine.
    float4 cirrus(constant Frame& F, Atmos A, float3 ro, float3 rd, float3 sunDir, float3 sunCol) {
        if (rd.y < 0.004) return float4(0.0);
        float d = cloudShellHit(ro, rd, 8200.0);
        if (d <= 0.0) return float4(0.0);
        float2 p = cloudField(F, ro.xz + rd.xz * d, 2.2) * 0.00009;
        // Stretched along the wind: cirrus comes in streaks, not puffs.
        float2 q2 = float2(p.x * 0.3, p.y * 1.7);
        float n = fbmN(q2 + float2(fbmN(q2 * 2.1, 2), 0.0) * 0.7, 3);
        float cov = sstep(0.50, 0.86, n) * (0.42 - 0.34 * F.cloud.w);
        if (cov < 0.004) return float4(0.0);
        float cosS = dot(rd, sunDir);
        // Ice crystals forward-scatter hard, which is why cirrus near the sun glows.
        float3 color = sunCol * (0.42 + 2.2 * min(hg(cosS, 0.62), 3.0)) + skyRadiance(F, A, float3(0.0, 1.0, 0.0)) * 0.7;
        return float4(applyAerial(F, A, color, rd, d), cov * 0.6);
    }

    // The sky pass: one screen-filling triangle drawn after the opaque world, with the depth test on,
    // so it only costs the pixels nothing else covered. The view ray is rebuilt from the clip position.

    struct SkyParams { float4x4 model; float4 a; float4 b; };
    struct SkyOut { float4 position [[position]]; float3 ray; };

    inline float3 rotateOnly(float4x4 m, float3 v) { return (m * float4(v, 0.0)).xyz; }

    vertex SkyOut skyVertex(uint vid [[vertex_id]], constant Frame& F [[buffer(1)]]) {
        float2 p = float2(float((vid << 1) & 2), float(vid & 2)) * 2.0 - 1.0;
        float4 v = F.invProj * float4(p, 1.0, 1.0);
        SkyOut o;
        o.ray = rotateOnly(F.camWorld, v.xyz / v.w);
        o.position = float4(p, 1.0, 1.0); // the far plane
        return o;
    }

    /// a.x = the sun's angular radius, a.y = the moon's glow.
    fragment float4 skyFragment(SkyOut in [[stage_in]], constant Frame& F [[buffer(0)]], constant SkyParams& P [[buffer(1)]],
                                texture2d<float> skyLut [[texture(8)]], texture2d<float> transLut [[texture(9)]],
                                texture2d<float> cloudBroadTex [[texture(0)]], texture2d<float> cloudFineTex [[texture(1)]],
                                sampler lut [[sampler(3)]], sampler fieldSampler [[sampler(4)]]) {
        Atmos A = { skyLut, transLut, lut };
        CloudField C = { cloudBroadTex, cloudFineTex, fieldSampler };
        float3 rd = normalize(in.ray);
        float3 sky = skyRadiance(F, A, rd);
        float3 sunDir = F.sunDir.xyz, sunColor = F.sunColor.xyz;

        // The sun's disc, with a soft limb and the aureole the Mie lobe gives it near the horizon.
        float cs = dot(rd, sunDir);
        float disc = sstep(cos(P.a.x * 2.2), cos(P.a.x * 0.85), cs);
        sky += sunColor * disc * 42.0;
        // A little glare round it, which is what sells a low sun over water.
        sky += sunColor * pow(max(cs, 0.0), 1400.0) * 0.7 + sunColor * pow(max(cs, 0.0), 48.0) * 0.055;

        // The moon's own glow (the disc itself is a textured sphere, drawn separately).
        float cm = dot(rd, F.moonDir.xyz);
        sky += F.moonColor.xyz * (pow(max(cm, 0.0), 700.0) * 6.0 + pow(max(cm, 0.0), 22.0) * 0.5) * P.a.y;

        // Cloud over the top of it, then the air between us and the cloud.
        float3 cam = F.camera.xyz;
        float4 ci = cirrus(F, A, cam, rd, sunDir, sunColor);
        sky = mix(sky, ci.rgb, ci.a);
        float4 cu = cumulus(F, A, C, cam, rd, sunDir, sunColor, 1.0);
        sky = mix(sky, cu.rgb, cu.a);

        // Haze: the near air in front of the cloud and the sky, thickest at the horizon.
        float horizon = 1.0 - sstep(0.0, 0.16, rd.y);
        float3 hazeCol = skyRadiance(F, A, normalize(float3(rd.x, 0.02, rd.z)));
        sky = mix(sky, hazeCol, horizon * horizon * clamp((F.haze.x - 1.0) * 0.45, 0.0, 0.85));
        return float4(sky, 1.0);
    }

    // Stars: the Hipparcos catalogue, each at its measured place, V magnitude and B-V colour. The
    // brightness step is 1.5x a magnitude rather than the true 2.512x, so the naked-eye stars stand
    // out while the faint ones still dust the sky (as Hangar's do).

    struct StarOut { float4 position [[position]]; float size [[point_size]]; float3 star; };

    /// a.x = uStarScale, a.y = uStarGain, a.z = uStarCull (the gain below which a star is not worth a point).
    vertex StarOut skyStarVertex(uint vid [[vertex_id]], device const float4* stars [[buffer(0)]],
                                 constant Frame& F [[buffer(1)]], constant SkyParams& P [[buffer(2)]]) {
        float4 s0 = stars[vid * 2];
        float mag = s0.w;
        float3 w = rotateOnly(P.model, s0.xyz);
        // Below the horizon there is sea, not sky.
        float above = sstep(-0.02, 0.03, w.y);
        float b = P.a.y * exp2(-0.585 * mag) * above;
        StarOut o;
        o.star = stars[vid * 2 + 1].xyz * min(b, 2.0);
        float big = clamp((2.0 - mag) / 3.5, 0.0, 1.0);
        o.size = P.a.x * (1.5 + 2.4 * big);
        float4 p = F.proj * float4(rotateOnly(F.view, w), 1.0);
        p.z = p.w * 0.9999975;
        // A star is dropped when it would not be seen. The threshold has to be in the same units as b,
        // and b is divided by the camera's exposure (every emissive thing in this scene is), so a fixed
        // number here would throw away the whole sky the moment the camera adapts to a dark night: at an
        // exposure of 957 the brightest star in the catalogue comes out at 0.0014. The CPU scales it.
        o.position = b < P.a.z ? float4(2.0, 2.0, 2.0, 1.0) : p;
        return o;
    }

    fragment float4 skyStarFragment(StarOut in [[stage_in]], float2 pc [[point_coord]]) {
        float2 q2 = pc * 2.0 - 1.0;
        float a = exp(-3.2 * dot(q2, q2));
        return float4(in.star * a, 1.0);
    }

    // The Milky Way: NASA's Deep Star Maps 2020, the band with the Hipparcos and Tycho stars taken
    // back out of it, so it lies under the catalogue stars instead of drawing the bright ones twice.

    struct BandOut { float4 position [[position]]; float2 uv; float3 dir; };

    vertex BandOut skyBandVertex(uint vid [[vertex_id]], device const float4* verts [[buffer(0)]],
                                 constant Frame& F [[buffer(1)]], constant SkyParams& P [[buffer(2)]]) {
        BandOut o;
        o.uv = float2(verts[vid * 2].w, verts[vid * 2 + 1].w);
        o.dir = rotateOnly(P.model, verts[vid * 2].xyz);
        float4 p = F.proj * float4(rotateOnly(F.view, o.dir), 1.0);
        p.z = p.w * 0.9999975;
        o.position = p;
        return o;
    }

    /// The file is encoded bottom row first, which puts north at v = 1 - the end the sphere puts at
    /// +y - so the geometry's own uv reads it with no flip (see assets/sky).
    fragment float4 skyBandFragment(BandOut in [[stage_in]], constant SkyParams& P [[buffer(1)]],
                                    texture2d<float> map [[texture(0)]], sampler s [[sampler(4)]]) {
        // Below the horizon there is sea, not sky - the same cut the stars take.
        float above = sstep(-0.02, 0.03, normalize(in.dir).y);
        return float4(map.sample(s, in.uv).rgb * P.a.x * above, 1.0);
    }

    struct MoonOut { float4 position [[position]]; float2 uv; float3 n; float3 rel; };

    vertex MoonOut skyMoonVertex(uint vid [[vertex_id]], device const float4* verts [[buffer(0)]],
                                 constant Frame& F [[buffer(1)]], constant SkyParams& P [[buffer(2)]]) {
        MoonOut o;
        o.uv = float2(verts[vid * 2].w, verts[vid * 2 + 1].w);
        o.n = normalize(rotateOnly(P.model, verts[vid * 2 + 1].xyz));
        float4 wp = P.model * float4(verts[vid * 2].xyz, 1.0);
        o.rel = wp.xyz;
        float4 p = F.proj * float4(rotateOnly(F.view, wp.xyz), 1.0);
        p.z = p.w * 0.999995;
        o.position = p;
        return o;
    }

    /// a.xyz = the direction of the moon's sun, a.w = the gain.
    fragment float4 skyMoonFragment(MoonOut in [[stage_in]], constant SkyParams& P [[buffer(1)]],
                                    texture2d<float> map [[texture(0)]], texture2d<float> bump [[texture(1)]],
                                    sampler s [[sampler(1)]]) {
        float2 uv = tv(in.uv);
        float3 albedo = map.sample(s, uv).rgb;
        float h = bump.sample(s, uv).r;
        float3 sx = dfdx(in.rel), sy = dFdyGL(in.rel), n = normalize(in.n);
        float3 r1 = cross(sy, n), r2 = cross(n, sx);
        float det = dot(sx, r1);
        float3 grad = sign(det) * (dfdx(h) * r1 + dFdyGL(h) * r2) * 1.6;
        n = normalize(abs(det) * n - grad);
        // The lunar surface backscatters: a full moon is nearly flat-lit, not a shaded ball.
        float nl = max(dot(n, P.a.xyz), 0.0);
        float term = sstep(-0.02, 0.10, dot(normalize(in.n), P.a.xyz));
        float lit = term * mix(nl, pow(nl, 0.45), 0.75);
        return float4(albedo * lit * P.a.w * float3(1.0, 0.985, 0.95), 1.0);
    }
    """
}
