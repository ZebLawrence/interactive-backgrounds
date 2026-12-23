import Foundation
import Metal
import simd

// Hangar — Slime: the glowing toxic pools, their mirror pass and the green light they throw (slime.js).
//
// One flat surface per `slime` sector, SLIME_DROP below its floor (the sector's own floor is hidden; the scene
// hangs a skirt of wall below every pool edge so nothing shows under the rim). The surface is a standard
// material patched three ways:
//   - slow analytic ripples (six travelling waves, wavelengths 0.3 to 1.5 m, phase speeds 0.04 to 0.08 m/s)
//     bend the shading normal. Time wraps hourly and every wave's frequency is a whole number of cycles per
//     hour, so the wrap is seamless; a wave fades out where a pixel covers more than a sixth of it;
//   - murk: two layers of a tileable fBm field drifting a whole number of tiles per hour set where the liquid
//     is deep and dark (dim, blue-green glow), where it glows through brightly (yellow-green, above the base
//     value) and where a film of scum floats (the only lit, diffuse part; it dims the glow under it). The
//     glow's base value is #5fe23a at 2.5 (the brief's), modulated 0.3x to 1.45x by the murk and +-15% by two
//     slow swells; none of it changes under Emergency Power. Open liquid is near-black and glossy;
//   - a planar mirror: the scene rendered from the camera reflected in the plane, with the projection's near
//     plane made oblique at the surface (as three's Reflector does) so nothing under the slime reflects.
//     Everything the surface gives off (glow, scum, specular) gives way to the reflection by a Schlick
//     Fresnel term (F0 0.65: the glow sits under an oily film; at water's 0.04 a 1.9-bright glow drowned every
//     reflection but a lamp's), distorted by the ripple normal. So the walkway, rails and columns show as a
//     dark band in the pool and lamps as bright ripples.
// Pools at different heights would each need their own mirror; one render target (half the drawing buffer
// per side: it is rippled) serves the nearest pool in view each frame that is in the camera's room or within
// MIRROR_REACH, scissored to the pool's box on screen. Other pools fall back to their room probe (mirrorMix 0);
// changing pools, the mirror fades out of the old one and into the new one over MIRROR_FADE s each.
// The green light: the plan is one point light per SLIME_LIGHT_SPACING m square of pool, under the walkway
// too (wetplan.slimeLightPoints); pooled like the lamps, the SLIME_SLOTS nearest are live and fade in and
// out, unshadowed, range 8 m, 0.8 m above the surface, so walls, columns and the walkway's underside glow
// from below. The open liquid is near-black, so they barely light the surface they float over.
//
// The port: the renderer draws the mirror (`mirrorView` says from where and into what size); the surface's
// fragment function (`slimeFragment`) builds the same Surface the standard material would and calls
// `shadeSurface`, so the lighting is the standard material's.

let SLIME_COLOR = 0x5fe23a
let SLIME_GLOW: Float = 2.5
let SLIME_SLOTS = 3
private let SLIME_CD = 9.0 // candela per glow light (the pool lights its walls strongly; the walls are the bright backdrop the walkway reflects dark against)
private let PROBE_GLOW: Float = 0.25 // the slime's glow as the room probes see it (see setProbeMode)
private let SLIME_RANGE: Float = 8
let MIRROR_SCALE = 0.5 // mirror target per side, relative to the drawing buffer (it is rippled)
private let CLIP_BIAS: Float = 0.003
private let MIRROR_REACH: Float = 8 // m
private let MIRROR_FADE = 0.5 // s
private let MIN_SCREEN_SHARE: Float = 0.004 // pools smaller than this share of the screen are not mirrored
private let MIRROR_MARGIN: Float = 0.04 // screen fraction added round a pool's box for the ripples' distortion

// [direction x, z (normalised in the shader), wavelength m, amplitude m, cycles per hour]. Speed = L * c / 3600.
private let WAVES: [[Double]] = [
    [1.0, 0.31, 1.5, 0.0085, 173], // 0.072 m/s
    [-0.42, 1.0, 1.13, 0.0062, 166], // 0.052
    [0.77, -0.64, 0.82, 0.0042, 290], // 0.066
    [-0.95, -0.3, 0.57, 0.0027, 290], // 0.046
    [0.2, -1.0, 0.41, 0.0019, 650], // 0.074
    [0.66, 0.75, 0.3, 0.0013, 528], // 0.044
]

/// The view the renderer draws the mirror from: the scene (main layer only, `Pass.mirror`) into an
/// rgba16Float target of `width` x `height` with its own depth buffer, cleared to black, scissored to
/// `scissor`. The view is a proper rotation (three's Reflector reflects the eye, the look direction and the
/// up vector, then builds an ordinary camera from them), so winding and handedness are the main pass's own:
/// `ctx.mirrored` stays false and `F.camera.w` is +1.
struct MirrorView {
    var view: simd_float4x4
    /// The main camera's projection with its near plane made oblique at the slime surface (Metal 0...1 depth).
    var proj: simd_float4x4
    var position: V3
    var width: Int
    var height: Int
    /// Only the pool's part of the target (pixels, origin top-left): nothing outside it is read.
    var scissor: MTLScissorRect
}

/// `SlimeParams` in the shader (fragment buffer 3).
private struct SlimeParams {
    var mirrorMatrix: simd_float4x4 // world to the mirror target's clip space (the un-clipped projection)
    var params: V4 // x = slimeTime (s, wraps hourly), y = mirrorMix
}

final class Slime {
    final class Plane {
        let y: Float
        var items: [Item] = []
        var lo = V3(repeating: .infinity), hi = V3(repeating: -.infinity)
        let material: Material
        var mirrorMix = 0.0
        var roomSet = Set<Int>()
        var rect: (x0: Float, y0: Float, x1: Float, y1: Float, area: Float)?
        init(y: Float, material: Material) { self.y = y; self.material = material }
    }

    /// The group: every pool's surface.
    private(set) var items: [Item] = []
    private(set) var planes: [Plane] = []
    private let level: Level
    private let rooms: [String: Int]
    private var active: Plane?
    private var time = 0.0
    private let points: [SlimeLightPoint]
    private let slots: [LightSlot]
    private var saved: [Double]?
    private var mirrorMatrix = matrix_identity_float4x4
    /// The live glow lights (PointLights: colour x candela, range 8 m, decay 2), for `Lights.pointPos/pointColor`.
    private(set) var glowLights: [(position: V3, color: V3, range: Float, decay: Float)] = []
    /// The drawing buffer in pixels (the scene sets it at start and on every resize): the mirror is
    /// MIRROR_SCALE of it per side.
    var drawableSize: (width: Int, height: Int) = (1, 1)

    init(_ level: Level) {
        self.level = level
        let rooms = lightRooms(level)
        self.rooms = rooms
        points = slimeLightPoints(level)
        slots = (0..<SLIME_SLOTS).map { _ in LightSlot() }
        // One plane per distinct surface height (pools at the same level share a material and a mirror).
        var byY: [Double: Plane] = [:]
        let under = slimeUnder(level) // the slime also runs on under the walkway's open grating
        for s in level.sectors where s.tags.contains("slime") || under[s.id] != nil {
            let raw = s.tags.contains("slime") ? s.floor - SLIME_DROP : under[s.id]!
            let y = (raw * 1e4).rounded() / 1e4
            if byY[y] == nil {
                let p = Plane(y: Float(y), material: Slime.makeMaterial())
                byY[y] = p
                planes.append(p)
            }
            let p = byY[y]!
            let geo = flatGeometry(s.poly, y, true, 2)
            if geo.indices.isEmpty { continue }
            let item = Item(geo, p.material, name: "slime.\(s.id)")
            item.layers = .slime
            item.receiveShadow = true
            item.castShadow = false
            item.sector = s.id
            item.bind = { [weak self, weak p] ctx, _ in
                guard let self, let p else { return }
                var u = SlimeParams(mirrorMatrix: self.mirrorMatrix, params: V4(Float(self.time), ctx.pass == .main && ctx.mirror != nil ? Float(p.mirrorMix) : 0, 0, 0))
                ctx.encoder.setFragmentBytes(&u, length: MemoryLayout<SlimeParams>.stride, index: 3)
                ctx.encoder.setFragmentTexture(ctx.mirror ?? GPU.shared.blank, index: 10)
            }
            items.append(item)
            p.items.append(item)
            for v in geo.positions { p.lo = simd_min(p.lo, v); p.hi = simd_max(p.hi, v) }
        }
        for p in planes { p.roomSet = Set(p.items.compactMap { $0.sector.flatMap { rooms[$0] } }) }
    }

    private static func makeMaterial() -> Material {
        let m = Material(hex: 0xffffff, roughness: 0.14, metalness: 0, name: "slime")
        m.emissive = linearColor(SLIME_COLOR) * SLIME_GLOW
        m.fragment = "slimeFragment"
        return m
    }

    /// Every slime material.
    var materials: [Material] { planes.map { $0.material } }

    /// Probe bakes. The mirror is set up for the main camera only, so cube faces see plain slime; and the glow
    /// is dimmed to PROBE_GLOW of itself there. A probe is one point per room, so a pool at full glow in it lit
    /// every wall of the hall the same flat green up to the ceiling (its diffuse term); the glow's light on the
    /// walls comes from the point lights instead, which fall off with height and distance as it should.
    func setProbeMode(_ on: Bool) {
        if on {
            saved = planes.map { $0.mirrorMix }
            for p in planes { p.mirrorMix = 0; p.material.emissive = linearColor(SLIME_COLOR) * (SLIME_GLOW * PROBE_GLOW) }
        } else if let saved {
            for (i, p) in planes.enumerated() { p.mirrorMix = saved[i]; p.material.emissive = linearColor(SLIME_COLOR) * SLIME_GLOW }
            self.saved = nil
        }
    }

    /// dt in s; camera the main camera (picks the pool to mirror and the live glow lights).
    func update(_ dt: Double, _ camera: Camera) {
        time = (time + dt).truncatingRemainder(dividingBy: 3600) // hourly wrap; every frequency is whole cycles per hour
        let cp = camera.position
        updateSlots(slots, pickNearest(points, D3(Double(cp.x), Double(cp.y), Double(cp.z)), SLIME_SLOTS), dt, 0.8)
        let color = linearColor(SLIME_COLOR)
        glowLights = slots.map { s in
            guard let id = s.id else { return (V3.zero, V3.zero, SLIME_RANGE, 2) }
            let p = points[id]
            let intensity = SLIME_CD * p.power * s.w * s.w * (3 - 2 * s.w)
            return (V3(Float(p.x), Float(p.y), Float(p.z)), color * Float(intensity), SLIME_RANGE, 2)
        }
        // The pool to mirror: in view, below the eye, nearest.
        let planesOfView = Frustum(camera.viewProj).planes
        func inView(_ p: Plane) -> Bool {
            for pl in planesOfView {
                // The box's corner furthest along the plane's normal.
                let v = V3(pl.x > 0 ? p.hi.x : p.lo.x, pl.y > 0 ? p.hi.y : p.lo.y, pl.z > 0 ? p.hi.z : p.lo.z)
                if simd_dot(V3(pl.x, pl.y, pl.z), v) + pl.w < 0 { return false }
            }
            return true
        }
        var best: Plane?, bd = Float.infinity
        let camRoom = sectorAt(level, Double(cp.x), Double(cp.z)).flatMap { rooms[$0.id] }
        let view = camera.view, proj = camera.proj
        for p in planes {
            if cp.y < p.y + 0.02 || !inView(p) { continue }
            // Mirror a pool from its own room or from close by; seen through a far window, the probe will do.
            let d = simd_length(simd_max(simd_max(p.lo - cp, cp - p.hi), V3.zero))
            if d > MIRROR_REACH && !(camRoom.map { p.roomSet.contains($0) } ?? false) { continue }
            let rect = screenRect(p, view, proj, camera.near)
            p.rect = rect
            if rect.area < MIN_SCREEN_SHARE { continue } // a sliver through a far window: the probe will do
            if d < bd { bd = d; best = p }
        }
        // The mirror serves one pool at a time. Changing pools, the one it serves fades out first (still mirrored),
        // then the new one fades in, MIRROR_FADE s each way, so no pool's reflection pops on or off.
        let step = dt / MIRROR_FADE
        if let a = active, a !== best {
            a.mirrorMix = max(0, a.mirrorMix - step)
            if a.mirrorMix == 0 { active = nil }
        }
        if active == nil, let best { active = best }
        if let a = active, a === best { a.mirrorMix = min(1, a.mirrorMix + step) }
        for p in planes where p !== active { p.mirrorMix = 0 }
    }

    /// The pool's bounding box on screen, as fractions of the screen (x right, y up) { x0, y0, x1, y1, area },
    /// widened by MIRROR_MARGIN for the ripple's distortion. A box reaching behind the camera counts as the
    /// whole screen.
    private func screenRect(_ p: Plane, _ view: simd_float4x4, _ proj: simd_float4x4, _ near: Float) -> (x0: Float, y0: Float, x1: Float, y1: Float, area: Float) {
        var x0 = Float.infinity, y0 = Float.infinity, x1 = -Float.infinity, y1 = -Float.infinity
        for i in 0..<8 {
            let w = V3(i & 1 != 0 ? p.hi.x : p.lo.x, i & 2 != 0 ? p.hi.y : p.lo.y, i & 4 != 0 ? p.hi.z : p.lo.z)
            let v = view * V4(w, 1)
            if v.z > -near { return (0, 0, 1, 1, 1) }
            let c = proj * v
            let x = c.x / c.w, y = c.y / c.w
            x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
        }
        func c(_ t: Float) -> Float { min(1, max(0, t)) }
        let r = (c((x0 + 1) / 2 - MIRROR_MARGIN), c((y0 + 1) / 2 - MIRROR_MARGIN), c((x1 + 1) / 2 + MIRROR_MARGIN), c((y1 + 1) / 2 + MIRROR_MARGIN))
        return (r.0, r.1, r.2, r.3, max(0, r.2 - r.0) * max(0, r.3 - r.1))
    }

    /// The mirror for the active pool, to be rendered before the main pass (it never re-renders shadow maps);
    /// nil when no pool is mirrored this frame (the last mirror then stays bound, unread: every mix is 0).
    func mirrorView(_ camera: Camera) -> MirrorView? {
        guard let p = active, p.mirrorMix > 0 else { return nil }
        let w = max(1, Int((Double(drawableSize.width) * MIRROR_SCALE).rounded()))
        let h = max(1, Int((Double(drawableSize.height) * MIRROR_SCALE).rounded()))

        // Reflect the camera in the plane y = p.y (three's Reflector, for a horizontal mirror): the eye, the
        // point it looks at and its up vector are reflected, and an ordinary camera looks along them.
        let cp = camera.position
        let eye = V3(cp.x, 2 * p.y - cp.y, cp.z)
        var look = cp + camera.direction
        look.y = 2 * p.y - look.y
        var up = camera.up
        up.y = -up.y
        let view = simd_float4x4(lookAt: eye, target: look, up: up)
        let cameraProj = camera.proj
        mirrorMatrix = cameraProj * view
        // Oblique near plane at the slime surface (Lengyel), so geometry below it is clipped. For Metal's
        // 0...1 depth the clip-space z row becomes the plane itself, scaled so that the far corner Q of the
        // frustum on the plane's side still lands on z = w: row = C / (C . Q), with Q the view-space point
        // whose clip coordinates are (sign Cx, sign Cy, 1, 1). CLIP_BIAS moved GL's -1...1 depth by 0.003;
        // here it is half that of the 0...1 range.
        let c = view.inverse.transpose * V4(0, 1, 0, -p.y) // the plane in the mirror camera's view space
        func sign(_ x: Float) -> Float { x > 0 ? 1 : (x < 0 ? -1 : 0) }
        let q = cameraProj.inverse * V4(sign(c.x), sign(c.y), 1, 1)
        var proj = cameraProj
        let cq = simd_dot(c, q)
        if abs(cq) > 1e-12 {
            let row = c / cq
            // Row 3 (clip w) of the perspective projection is (0, 0, -1, 0).
            proj.columns.0.z = row.x
            proj.columns.1.z = row.y
            proj.columns.2.z = row.z - 0.5 * CLIP_BIAS
            proj.columns.3.z = row.w
        }

        // Only the pool's part of the screen. The mirror camera's right is the main camera's reflected and
        // negated, so the pool's box on the main screen appears flipped left to right in the target (its
        // height on screen is the same); Metal's scissor counts rows from the top.
        let rc = p.rect ?? (x0: 0, y0: 0, x1: 1, y1: 1, area: 1)
        let sx0 = max(0, min(w - 1, Int(((1 - rc.x1) * Float(w)).rounded(.down))))
        let sy0 = max(0, min(h - 1, Int(((1 - rc.y1) * Float(h)).rounded(.down))))
        let sw = min(w - sx0, Int(((rc.x1 - rc.x0) * Float(w)).rounded(.up)) + 1)
        let sh = min(h - sy0, Int(((rc.y1 - rc.y0) * Float(h)).rounded(.up)) + 1)
        return MirrorView(view: view, proj: proj, position: eye, width: w, height: h,
                          scissor: MTLScissorRect(x: sx0, y: sy0, width: max(1, sw), height: max(1, sh)))
    }
}

extension Shaders {
    private static let slimeWaveCalls: String = WAVES.map { w in
        let n = hypot(w[0], w[1])
        return String(format: "        sg += slimeWave(in.world.xz, float2(%.5f, %.5f), %.3f, %.5f, %.1f, sfp, slimeTime);", w[0] / n, w[1] / n, w[2], w[3], w[4])
    }.joined(separator: "\n")

    static let slimeShaders = """

    // MARK: - Slime (slime.js)

    struct SlimeParams {
        float4x4 mirrorMatrix;  // world to the mirror target's clip space
        float4 params;          // x = slimeTime (s, wraps hourly), y = mirrorMix
    };

    // One travelling wave's slope. fp is the pixel footprint in metres: a wave a pixel cannot resolve
    // fades out instead of aliasing.
    inline float2 slimeWave(float2 p, float2 d, float L, float A, float cyc, float fp, float slimeTime) {
        float k = 6.2831853 / L;
        float fade = clamp(1.5 - fp * 6.0 / L, 0.0, 1.0);
        float ph = k * dot(d, p) - 6.2831853 * cyc * slimeTime / 3600.0;
        return d * (cos(ph) * k * A * fade);
    }

    fragment float4 slimeFragment(PbrOut in [[stage_in]], constant Frame& F [[buffer(0)]], constant ItemParams& P [[buffer(1)]],
                                  constant Lights& L [[buffer(2)]], constant SlimeParams& S [[buffer(3)]],
                                  texture2d<float> slimeMurkMap [[texture(9)]], texture2d<float> mirrorMap [[texture(10)]],
                                  LIGHT_TEX_DECL, sampler rs [[sampler(0)]]) {
        const float SLIME_F0 = 0.65;
        float slimeTime = S.params.x, mirrorMix = S.params.y;
        float sfp = max(length(dfdx(in.world.xz)), length(dfdy(in.world.xz)));
        float3 ng = safeNormalize(in.normal, float3(0.0, 1.0, 0.0));
        float geoRough = geometryRoughness(ng);

        // Murk: two layers of the tileable fBm field (materials.macroTexture, mipmapped, so nothing
        // shimmers), 11 m and 4.3 m across, drifting by a whole number of tiles per hour (0.007 and 0.004 m/s),
        // so the hourly wrap is seamless. They set where the liquid is deep and dark, where it glows through
        // brightly, and where a film of scum floats on it. The film is the only lit, diffuse part; open liquid is
        // near-black glossy (it takes the lamps only as specular and mirror).
        float tH = slimeTime / 3600.0;
        float4 ma = slimeMurkMap.sample(rs, in.world.xz / 11.0 + float2(1.0, 2.0) * tH);
        float4 mb = slimeMurkMap.sample(rs, float2x2(float2(0.8, 0.6), float2(-0.6, 0.8)) * in.world.xz / 4.3 + float2(-3.0, 1.0) * tH);
        float slimeMurk = smoothstep(0.22, 0.78, 0.65 * ma.r + 0.35 * mb.r); // 0 deep, dark murk .. 1 a bright glowing patch
        float slimeFilm = smoothstep(0.6, 0.8, 0.55 * ma.g + 0.45 * mb.g);   // 0 open liquid .. 1 under a floating film of scum
        float3 diffuseColor = mix(float3(0.012, 0.02, 0.008), float3(0.075, 0.085, 0.04), slimeFilm);

        // The ripples.
        float2 sg = float2(0.0);
    \(slimeWaveCalls)
        float3 slimeNW = normalize(float3(-sg.x, 1.0, -sg.y));

        float3 toEye = F.camera.xyz - in.world;
        float3 sV = toEye / max(length(toEye), 1e-6);
        Surface s;
        s.p = in.world;
        s.n = slimeNW;
        s.ng = ng;
        s.v = sV;
        s.diffuse = diffuseColor * (1.0 - P.material.y);
        s.f0 = mix(float3(0.04), diffuseColor, P.material.y);
        s.roughness = min(max(P.material.x, 0.0525) + geoRough, 1.0);
        s.ao = 1.0;
        s.probe = P.extra.x;
        s.envIntensity = P.emissive.w;
        s.flags = int(P.material.z + 0.5);
        float3 lit = shadeSurface(s, L, LIGHT_TEX_ARGS);

        // Glow: deep murk is dim and blue-green, bright patches are yellow-green and above the base value; a
        // film dims what is under it. Plus two slow crossing swells of +-15%, whole cycles per hour.
        float sw = sin(dot(in.world.xz, float2(0.53, 0.21)) + 6.2831853 * 7.0 * slimeTime / 3600.0)
                 * sin(dot(in.world.xz, float2(-0.17, 0.61)) - 6.2831853 * 5.0 * slimeTime / 3600.0);
        float3 emissive = P.emissive.rgb;
        float3 deep = emissive * float3(0.35, 0.75, 0.65);
        float3 bright = emissive * float3(1.3, 1.05, 0.6);
        emissive = mix(deep, bright, slimeMurk) * mix(0.3, 1.45, slimeMurk) * (1.0 - 0.75 * slimeFilm);
        emissive *= 1.0 + 0.15 * sw;

        float3 outgoing = lit + emissive;
        if (mirrorMix > 0.0) {
            float sc = clamp(dot(slimeNW, sV), 0.0, 1.0);
            float sF = SLIME_F0 + (1.0 - SLIME_F0) * pow(1.0 - sc, 5.0);
            // The mirror's clip coordinates as texture coordinates (v runs down in Metal), pushed about by the
            // ripple normal (0.05 of the screen per unit of slope, as the web version's texture matrix has it).
            float4 mc = S.mirrorMatrix * float4(in.world, 1.0);
            float2 muv = float2(0.5 + 0.5 * mc.x / mc.w, 0.5 - 0.5 * mc.y / mc.w) + float2(slimeNW.x, -slimeNW.z) * 0.05;
            float3 refl = max(mirrorMap.sample(lin, muv, level(0.0)).rgb, float3(0.0));
            if (any(!isfinite(refl)) || mc.w <= 0.0) refl = float3(0.0);
            // Everything the surface gives off (scum, glow, its own specular) gives way to the mirror by Fresnel,
            // so the walkway, rails and columns over it show as a dark band.
            outgoing = mix(outgoing, refl, sF * mirrorMix);
        }
        return float4(outgoing, 1.0);
    }

    """
}
