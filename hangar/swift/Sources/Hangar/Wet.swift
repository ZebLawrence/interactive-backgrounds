import Foundation
import Metal
import simd

// Hangar — Wet floors: puddles as thin decals over the floor (positions: wetplan.planWetPatches) (wet.js).
//
// A patch is a flat disc 3 mm above the floor, stretched and turned. Its outline is procedural, evaluated
// per pixel: a radius that wobbles with the angle (four harmonics, seeded per patch by `shape`), cut with a
// one-pixel antialiased edge (fwidth), so the water's edge is crisp at any distance and texel density is not
// a question. Inside, the film darkens the floor a little (more where it is deeper, toward the middle, and
// in a thin wet margin along the edge) and reflects: a smooth water material (roughness 0.05 to 0.15, ior
// 1.33) whose light is added at full strength (ONE, ONE_MINUS_SRC_ALPHA), so the nearest lamp shows in it
// as the live light's sharp highlight and in the room probe.

/// `WetParams` in the shader (fragment buffer 3).
private struct WetParams {
    var amp: V4
    var phase: V4
    var shape: V4 // x = wetR0, y = wetMetres (metres per unit of the disc coordinate: the patch's shorter half-axis)
}

/// `new THREE.CircleGeometry(0.5, 48).rotateX(-Math.PI / 2)`: unit diameter, facing up.
private func wetDisc() -> MeshData {
    var m = MeshData()
    let segments = 48
    m.positions.append(.zero)
    m.normals.append(V3(0, 1, 0))
    m.uvs.append(V2(0.5, 0.5))
    for s in 0...segments {
        let a = Float(s) / Float(segments) * TAU
        let x = 0.5 * cos(a), y = 0.5 * sin(a)
        m.positions.append(V3(x, 0, -y))
        m.normals.append(V3(0, 1, 0))
        m.uvs.append(V2((x / 0.5 + 1) / 2, (y / 0.5 + 1) / 2))
    }
    for i in 1...segments { m.indices += [UInt32(i), UInt32(i + 1), 0] }
    return m
}

/// Builds the patches; each item has its sector and its own material (for its probe and its roughness).
func buildWetPatches(_ patches: [WetPatch]) -> [Item] {
    let geo = wetDisc()
    let mesh = geo.upload()
    return patches.map { p in
        let m = Material(hex: 0x0a0a0a, roughness: Float(p.roughness), metalness: 0, name: "wet")
        m.opacity = 0.32
        // The web version blends (ONE, ONE_MINUS_SRC_ALPHA); the fragment divides its light by the alpha it
        // returns, so plain alpha blending adds the same light and keeps the same share of the floor.
        m.blend = .alpha
        m.depthWrite = false
        m.slopeBias = -2
        m.depthBias = -2
        m.fragment = "wetFragment"
        let rng = Rng(p.shape)
        let amp = V4(Float(rng.range(0.06, 0.13)), Float(rng.range(0.04, 0.09)), Float(rng.range(0.02, 0.05)), Float(rng.range(0.01, 0.03)))
        let phase = V4(Float(rng.range(0, 6.3)), Float(rng.range(0, 6.3)), Float(rng.range(0, 6.3)), Float(rng.range(0, 6.3)))
        // wetR0 0.74: the harmonics' sum stays under 0.3, so the outline stays inside the disc.
        let own = WetParams(amp: amp, phase: phase, shape: V4(0.74, Float(p.r), 0, 0))
        let item = Item(mesh, m, name: "wet")
        item.setBounds(geo)
        item.model = compose(V3(Float(p.x), Float(p.y + 0.003), Float(p.z)), quatAxis(Float(p.rot), 0, 1, 0), V3(Float(2 * p.r * p.stretch), 1, Float(2 * p.r)))
        item.receiveShadow = true
        item.sector = p.sector
        item.bind = { ctx, _ in
            var u = own
            ctx.encoder.setFragmentBytes(&u, length: MemoryLayout<WetParams>.stride, index: 3)
        }
        return item
    }
}

extension Shaders {
    static let wetShaders = """

    // MARK: - Wet floors (wet.js)

    struct WetParams {
        float4 wetAmp;
        float4 wetPhase;
        float4 shape;       // x = wetR0, y = wetMetres
    };

    /// MeshPhysicalMaterial (ior 1.33, no maps) with the patch's procedural outline as its alpha.
    fragment float4 wetFragment(PbrOut in [[stage_in]], constant Frame& F [[buffer(0)]], constant ItemParams& P [[buffer(1)]],
                                constant Lights& L [[buffer(2)]], constant WetParams& W [[buffer(3)]], LIGHT_TEX_DECL) {
        float2 vWetQ = in.uv0 * 2.0 - 1.0;
        // Outline radius at angle th: wetR0 x (1 + harmonics 2, 3, 5, 7); continuous across atan's branch cut.
        float r = length(vWetQ);
        float th = atan2(vWetQ.y, vWetQ.x);
        float rho = W.shape.x * (1.0 + W.wetAmp.x * cos(2.0 * th + W.wetPhase.x) + W.wetAmp.y * cos(3.0 * th + W.wetPhase.y)
            + W.wetAmp.z * cos(5.0 * th + W.wetPhase.z) + W.wetAmp.w * cos(7.0 * th + W.wetPhase.w));
        float aa = max(fwidthf(r), 1e-5);
        float wetCover = smoothstep(-0.5, 0.5, (rho - r) / aa);
        float inside = max(rho - r, 0.0) * W.shape.y;              // metres in from the edge
        float margin = 1.0 - smoothstep(0.004, 0.02, inside);      // the wet margin along the edge
        float depth = smoothstep(0.0, 0.25, inside);               // deeper toward the middle
        float film = 0.55 + 0.45 * depth + 0.3 * margin;
        float alpha = P.color.a * wetCover * film;

        float3 ng = safeNormalize(in.normal, float3(0.0, 1.0, 0.0));
        float3 toEye = F.camera.xyz - in.world;
        Surface s;
        s.p = in.world;
        s.n = ng;
        s.ng = ng;
        s.v = toEye / max(length(toEye), 1e-6);
        s.diffuse = P.color.rgb * (1.0 - P.material.y);
        // ior 1.33: F0 = ((ior - 1) / (ior + 1))^2.
        s.f0 = mix(float3(0.0200567), P.color.rgb, P.material.y);
        s.roughness = min(max(P.material.x, 0.0525) + geometryRoughness(ng), 1.0);
        s.ao = 1.0;
        s.probe = P.extra.x;
        s.envIntensity = P.emissive.w;
        s.flags = int(P.material.z + 0.5);
        float3 outgoing = shadeSurface(s, L, LIGHT_TEX_ARGS) + P.emissive.rgb;
        // The web version writes (outgoing x wetCover, alpha) and blends ONE, ONE_MINUS_SRC_ALPHA. With
        // SRC_ALPHA in its place the same sum needs the light divided by the alpha: wetCover cancels, and
        // what is left (opacity x film, at least 0.176) never comes near zero.
        return float4(outgoing / max(P.color.a * film, 1e-3), alpha);
    }

    """
}
