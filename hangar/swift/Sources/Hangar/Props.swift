import Foundation
import Metal
import simd

// Hangar — Props: the seeded dressing (Scatter.swift plans it) as meshes (props.js).
//
// Dressing(level, plan, materials, sunlit) builds, for one seed:
//   - the scanned models (Poly Haven, CC0) as they arrive (setModel): each model's meshes merged per material
//     once for the app (normalised: footprint centred on the origin, base at y = 0, front +z), then one
//     instanced item per material and sector, so every prop of a kind in a room is one draw and wears its
//     room's probe. The prepared geometry and materials are the app's, shared by every seed.
//   - the props built here from primitives and the scanned materials (Ruling R14): a cable reel (rubber cable
//     wound on rusty flanges), scrap (diamond-plate and hazard offcuts and a rusty pipe end), wall junction boxes
//     with conduit up to the ceiling; instanced the same way.
//   - pipe runs along the walls (Ruling R15: real geometry with flanges, brackets, clamps and elbows into the
//     wall), merged per sector and material.
//   - a contact shade under every prop (a soft rounded ellipse at 1.3 x its footprint, darkest at the prop) and
//     behind every wall-mounted box, multiplied into what is behind it; and lit wall decals: grime at the foot of
//     the walls, shade in the room corners and leak streaks (rust, or water with a wet sheen) down the walls.
//     All are drawn analytically per pixel (outlines antialiased with fwidth), so they are sharp at any distance
//     and no texel density applies.
// `materials` is the scene's PropMaterials (greybox until the scanned sets arrive).
//
// A three.js Group is `items` here: the scene adds `drainNew()` to its World after the constructor and after
// every setModel that returns true.

private let SHADE_SCALE = 1.3
private let SHADE_STRENGTH: Float = 0.72
// Mounted boxes: their height, for the shade behind them on the wall.
private let MOUNT_H: [String: Double] = ["junction-box": 0.26, "power-box": 0.5]

// Parts of a model file to keep (by triangle centroid in the model's own space): the power box scan has an open
// door that would stick out 35 cm from the wall.
private let KEEP: [String: (Float, Float, Float) -> Bool] = [
    "power-box": { _, _, z in z < 0.06 },
]

// Small props cast no shadow from the lamps (their contact shade seats them); each shadow-casting lamp draws its
// casters six times.
private let NO_CAST: Set<String> = ["power-box", "junction-box", "scrap"]

/// One material's share of a prop: its geometry on the GPU, its bounding sphere, and either the scanned
/// material's tag (the props built here) or the model's own material.
struct PropPart {
    var mesh: GPUMesh
    var center: V3
    var radius: Float
    var tag: String?
    var material: Material?
}

/// A scanned model made ready: merged per material, footprint-centred, base at 0.
struct PreparedModel {
    var parts: [PropPart]
    var size: V3
}

// App-owned prepared models: name -> parts and size (kept across reseeds).
nonisolated(unsafe) private var prepared: [String: PreparedModel] = [:]

private func boundingSphere(_ g: MeshData) -> (V3, Float) {
    guard let first = g.positions.first else { return (.zero, 0) }
    var lo = first, hi = first
    for p in g.positions { lo = simd_min(lo, p); hi = simd_max(hi, p) }
    let c = (lo + hi) / 2
    var r: Float = 0
    for p in g.positions { r = max(r, simd_distance(p, c)) }
    return (c, r)
}

/// The model's meshes in its own space, filtered by KEEP, merged per material, footprint-centred, base at 0.
private func prepare(_ name: String, _ model: Model) -> PreparedModel {
    if let hit = prepared[name] { return hit }
    var order: [String] = []
    var byMat: [String: (material: ModelMaterial, geos: [MeshData])] = [:]
    let keep = KEEP[name]
    for part in model.parts {
        if part.mesh.positions.isEmpty { continue }
        // The build step already dequantised the file into plain float position / normal / uv.
        var g = part.mesh.transformed(part.matrix)
        if g.normals.count != g.positions.count { g.computeVertexNormals() }
        if g.uvs.count != g.positions.count { g.uvs = [V2](repeating: .zero, count: g.positions.count) }
        if let keep {
            // Triangle soup of the kept triangles, so the bounds below are those of what is left.
            var out = MeshData()
            for t in stride(from: 0, to: g.indices.count, by: 3) {
                let ia = Int(g.indices[t]), ib = Int(g.indices[t + 1]), ic = Int(g.indices[t + 2])
                let c = (g.positions[ia] + g.positions[ib] + g.positions[ic]) / 3
                if !keep(c.x, c.y, c.z) { continue }
                for i in [ia, ib, ic] {
                    out.indices.append(UInt32(out.positions.count))
                    out.positions.append(g.positions[i]); out.normals.append(g.normals[i]); out.uvs.append(g.uvs[i])
                }
            }
            g = out
        }
        if g.positions.isEmpty { continue }
        // The same glTF material: the same name over the same colour map.
        let key = part.material.name + "|" + (part.material.baseColor.map { "\(ObjectIdentifier($0 as AnyObject).hashValue)" } ?? "")
        if byMat[key] == nil { order.append(key); byMat[key] = (part.material, []) }
        byMat[key]!.geos.append(g)
    }
    var lo = V3(repeating: .infinity), hi = V3(repeating: -.infinity)
    for k in order { for g in byMat[k]!.geos { for p in g.positions { lo = simd_min(lo, p); hi = simd_max(hi, p) } } }
    if order.isEmpty { lo = .zero; hi = .zero }
    let c = (lo + hi) / 2
    var parts: [PropPart] = []
    for k in order {
        let (mm, list) = byMat[k]!
        let geometry = MeshData.merged(list).translated(V3(-c.x, -lo.y, -c.z))
        let m = Material(mm.name)
        m.color = V3(mm.baseColorFactor.x, mm.baseColorFactor.y, mm.baseColorFactor.z)
        m.opacity = mm.baseColorFactor.w
        m.roughness = mm.roughnessFactor
        m.metalness = mm.metallicFactor
        m.emissive = mm.emissiveFactor
        m.map = mm.baseColor
        m.normalMap = mm.normal
        m.normalScale = mm.normalScale
        // GLTFLoader negates normalScale.y for models without tangents (these store none).
        m.normalFlipY = true
        m.ormMap = mm.metallicRoughness
        // Red is occlusion only when the occlusion map is the metallic-roughness map itself.
        m.aoFromOrm = mm.occlusion != nil && mm.occlusion === mm.metallicRoughness
        if mm.alphaMode == .blend { m.blend = .alpha }
        // The little gauge and lamp glasses come as KHR_materials_transmission on the web, which three renders
        // with a whole transmission pass; the web version turns them into plain 35% glass. The three models the
        // manifest lists carry no such material once re-packed, so there is nothing to turn here.
        // Closed solids: glTF marks them double-sided, which doubles their shadow and fragment cost for nothing.
        m.side = .front
        let (bc, br) = boundingSphere(geometry)
        parts.append(PropPart(mesh: geometry.upload(), center: bc, radius: br, tag: nil, material: m))
    }
    let out = PreparedModel(parts: parts, size: hi - lo)
    prepared[name] = out
    return out
}

// ---------------------------------------------------------------------------------------------
// Geometry helpers. Scanned materials expect UVs in metres / 2 (Ruling R3).

/// Scale a geometry's uv by (su, sv).
private func uvScale(_ g: MeshData, _ su: Double, _ sv: Double) -> MeshData {
    var o = g
    let s = V2(Float(su), Float(sv))
    o.uvs = g.uvs.map { $0 * s }
    return o
}

/// three's CylinderGeometry(r, r, h, seg, 1, openEnded).
private func cylinderGeo(_ r: Double, _ h: Double, _ seg: Int, _ open: Bool) -> MeshData {
    var g = Geometry.cylinder(top: Float(r), bottom: Float(r), height: Float(h), radialSegments: seg)
    if open {
        // The side comes first: two rings of seg + 1 vertices and seg quads; the caps follow.
        let nv = 2 * (seg + 1)
        g.positions = Array(g.positions[0..<nv]); g.normals = Array(g.normals[0..<nv]); g.uvs = Array(g.uvs[0..<nv])
        g.indices = Array(g.indices[0..<(seg * 6)])
    }
    return g
}

/// A cylinder of radius r from a to b, metric UVs, open or capped.
private func tube(_ r: Double, _ a: D3, _ b: D3, _ open: Bool = true, _ seg: Int = 16) -> MeshData {
    let d = b - a, L = hypot3(d[0], d[1], d[2])
    let g = uvScale(cylinderGeo(r, L, seg, open), (2 * Double.pi * r) / 2, L / 2)
    let dir = V3(Float(d[0] / L), Float(d[1] / L), Float(d[2] / L))
    // setFromUnitVectors: straight down has no single shortest turn; half a turn about x does.
    let q = dir.y < -0.999999 ? simd_quatf(angle: .pi, axis: V3(1, 0, 0)) : simd_quatf(from: V3(0, 1, 0), to: dir)
    let mid = ((a + b) / 2).f
    return g.transformed(simd_float4x4(translation: mid) * simd_float4x4(q))
}

/// doors.js's boxGeo: a box whose UVs are in metres / 2.
private func box(_ sx: Double, _ sy: Double, _ sz: Double) -> MeshData { boxGeo(sx, sy, sz) }

private func rotX(_ g: MeshData, _ a: Double) -> MeshData { g.transformed(simd_float4x4(rotationX: Float(a))) }
private func rotY(_ g: MeshData, _ a: Double) -> MeshData { g.transformed(simd_float4x4(rotationY: Float(a))) }
private func move(_ g: MeshData, _ x: Double, _ y: Double, _ z: Double) -> MeshData { g.translated(V3(Float(x), Float(y), Float(z))) }
private let merge = MeshData.merged

// ---------------------------------------------------------------------------------------------
// The props built here, each as [(tag, geometry)] in its own space (front +z, base y = 0, footprint-centred).

private func cableReel() -> [(String, MeshData)] {
    let R = 0.36, T = 0.03, HALF = 0.23 // flange radius and thickness; half the depth
    var flanges: [MeshData] = []
    for s in [-1.0, 1.0] {
        var g = uvScale(cylinderGeo(R, T, 40, false), Double.pi * R, T / 2)
        g = rotX(g, Double.pi / 2)
        g = move(g, 0, R, s * (HALF - T / 2))
        flanges.append(g)
        // Bolt heads round the hub.
        for k in 0..<6 {
            let a = (Double(k) / 6) * Double.pi * 2
            flanges.append(move(box(0.025, 0.025, 0.012), cos(a) * 0.17, R + sin(a) * 0.17, s * (HALF + 0.006)))
        }
    }
    var hub = uvScale(cylinderGeo(0.05, 2 * HALF + 0.04, 16, false), 0.16, HALF)
    hub = rotX(hub, Double.pi / 2)
    hub = move(hub, 0, R, 0)
    flanges.append(hub)
    // The cable: rows of turns across the drum, three layers deep, the top layer part-wound.
    var cable: [MeshData] = []
    let tr = 0.02, rows = Int(((2 * (HALF - T)) / (2 * tr)).rounded(.down))
    for layer in 0..<4 {
        let rr = 0.2 + Double(layer) * 2 * tr * 0.92
        let n = layer == 3 ? Int((Double(rows) * 0.55).rounded(.down)) : rows
        for k in 0..<n {
            let g = uvScale(Geometry.torus(radius: Float(rr), tube: Float(tr), radialSegments: 6, tubularSegments: 28), (2 * Double.pi * rr) / 2, (2 * Double.pi * tr) / 2)
            cable.append(move(g, 0, R, -(HALF - T) + tr + Double(k) * 2 * tr + Double(layer % 2) * tr * 0.5))
        }
    }
    return [("mat:rust", merge(flanges)), ("mat:rubber", merge(cable))]
}

private func scrap() -> [(String, MeshData)] {
    // Within 0.62 x 0.5, back at z = -0.25.
    // A plate leaning back against the wall: its bottom edge on the floor, its top edge on the footprint's back
    // line (the item stands FLUSH_GAP off the wall, so the plate touches it).
    var plate = rotX(box(0.5, 0.38, 0.006), -0.32)
    let minY = plate.positions.map { $0.y }.min()!, minZ = plate.positions.map { $0.z }.min()!
    plate = plate.translated(V3(-0.02, -minY, -0.25 - minZ))
    let flat = move(rotY(box(0.34, 0.006, 0.22), 0.35), 0.1, 0.003, 0.08)
    let hazard = move(rotY(box(0.26, 0.005, 0.12), -0.5), -0.16, 0.0085, 0.12)
    let pipe = tube(0.04, D3(-0.22, 0.04, 0.0), D3(0.24, 0.04, -0.1), false)
    let stub = tube(0.025, D3(0.18, 0.025, 0.2), D3(0.28, 0.025, 0.05), false)
    return [("mat:diamond-plate", merge([plate, flat])), ("mat:hazard", merge([hazard])), ("mat:rust", merge([pipe, stub]))]
}

private func junctionBox() -> [(String, MeshData)] {
    // 0.34 x 0.26, 0.12 deep on its plate (0.14 in all), back at z = -0.07, base at y = 0.
    let plate = move(box(0.34, 0.26, 0.02), 0, 0.13, -0.06)
    let body = move(box(0.3, 0.22, 0.1), 0, 0.13, 0.0)
    let band = move(box(0.3, 0.035, 0.004), 0, 0.2, 0.052)
    let gland = tube(0.022, D3(0.09, 0.24, -0.01), D3(0.09, 0.27, -0.01), false)
    return [("mat:steel-brushed", merge([plate, gland])), ("mat:steel", merge([body])), ("mat:hazard", merge([band]))]
}

private let BUILT: [(String, () -> [(String, MeshData)])] = [("cable-reel", cableReel), ("scrap", scrap), ("junction-box", junctionBox)]

// ---------------------------------------------------------------------------------------------
// Decals: contact shade under props (instanced quads) and grime / corner / leak decals on walls (one merged mesh).
//
// The web version multiplies the contact shade into what is behind it (blend factors zero, source colour) with
// the colour 1 - strength x a. Here it is black at alpha strength x a under ordinary alpha blending, which
// leaves the same dst x (1 - strength x a). Both kinds sit on their surface by a polygon offset (-2, -4).

private let KIND: [String: Float] = ["grime": 0, "corner": 1, "leak": 2]
private let PAINTS = [0x8a7a2a, 0x3f5a46, 0x6d7276] // ochre, pipe green, grey

extension Shaders {
    static let propsShaders = """

    // MARK: - Props: the contact shade and the wall decals (props.js)

    /// A rounded ellipse (superellipse, exponent 4) so a box's corners are inside it: the footprint's edge sits
    /// at 1 / SHADE_SCALE; darkest there and in, fading to nothing at the quad's edge. P.extra.z = strength.
    fragment float4 propShadeFragment(PbrOut in [[stage_in]], constant ItemParams& P [[buffer(1)]]) {
        float2 q = abs(in.uv0 * 2.0 - 1.0);
        float r = pow(pow(q.x, 4.0) + pow(q.y, 4.0), 0.25);
        float a = 1.0 - smoothstep(0.68, 1.0, r);
        a *= 2.0 - a; // full strength up to the footprint, then an eased fall to nothing at the quad's edge
        return float4(0.0, 0.0, 0.0, P.extra.z * a);
    }

    // Wall decals are lit: a physical surface of their own (colour, roughness) blended over the wall by an
    // analytic coverage, so a rust streak shows its colour and a water streak its sheen even on the dark panels,
    // where a darkening alone would vanish. kind 0 grime at a wall's foot (ragged top edge), 1 corner shade (dark
    // toward the corner edge), 2 leak (a stain at the top and drips running down; rust, or water with a wet
    // sheen). Every outline is antialiased with fwidth.
    struct DecalOut {
        float4 position [[position]];
        float3 world;
        float3 normal;
        float2 m;           // metres across and up the decal
        float4 meta;        // kind, strength, seed, side
        float2 size;        // metres
    };

    /// `decal`: (duv x size, size), (kind, strength, seed, side) per vertex.
    vertex DecalOut decalVertex(uint vid [[vertex_id]], device const float4* verts [[buffer(0)]],
                                constant Frame& F [[buffer(1)]], constant ItemParams& P [[buffer(2)]],
                                device const float4* decal [[buffer(4)]]) {
        float4 a = verts[vid * 2], b = verts[vid * 2 + 1];
        float4 w = P.model * float4(a.xyz, 1.0);
        DecalOut o;
        o.world = w.xyz;
        o.normal = transformNormal(P.model, b.xyz);
        o.m = decal[vid * 2].xy;
        o.size = decal[vid * 2].zw;
        o.meta = decal[vid * 2 + 1];
        o.position = F.viewProj * w;
        return o;
    }

    inline float dH(float n) { return fract(sin(n * 12.9898) * 43758.5453); }
    inline float dN(float x) { float i = floor(x), f = fract(x); return mix(dH(i), dH(i + 1.0), f * f * (3.0 - 2.0 * f)); }
    inline float dFbm(float x) { return 0.5 * dN(x) + 0.3 * dN(x * 2.13 + 7.1) + 0.2 * dN(x * 4.71 + 3.3); }
    inline float dCover(float d) { float aa = max(fwidthf(d), 1e-5); return smoothstep(-0.5 * aa, 0.5 * aa, d); }

    fragment float4 decalFragment(DecalOut in [[stage_in]], constant Frame& F [[buffer(0)]],
                                  constant ItemParams& P [[buffer(1)]], constant Lights& lights [[buffer(2)]],
                                  LIGHT_TEX_DECL) {
        float kind = in.meta.x, s = in.meta.z;
        float2 m = in.m, S = in.size;
        float3 ng = safeNormalize(in.normal, float3(0.0, 1.0, 0.0));
        float geoRough = geometryRoughness(ng);
        float a = 0.0;
        float3 tint = float3(0.03, 0.025, 0.02);
        float decalRough = 0.95;
        if (kind < 0.5) {
            float top = S.y * (0.4 + 0.55 * dFbm(m.x * 1.9 + s));
            float body = dCover(top - m.y) * (0.35 + 0.65 * (1.0 - m.y / max(top, 1e-3)));
            float tide = dCover(top - m.y) * (1.0 - dCover(top - 0.012 - m.y)) * 0.3; // a thin tide line at the edge
            float ends = smoothstep(0.0, 0.35, m.x) * smoothstep(0.0, 0.35, S.x - m.x);
            a = min(1.0, body + tide) * ends;
        } else if (kind < 1.5) {
            float dx = in.meta.w > 0.0 ? S.x - m.x : m.x;
            float reach = S.x * (0.7 + 0.3 * dFbm(m.y * 2.3 + s));
            float fall = 1.0 - smoothstep(0.0, reach, dx);
            float up = 1.0 - smoothstep(S.y * 0.45, S.y, m.y);
            a = fall * fall * (0.55 + 0.45 * up);
            tint = float3(0.012, 0.011, 0.01);
        } else {
            float H = S.y, down = H - m.y; // metres below the top
            float stain = dCover(0.06 + 0.12 * dFbm(m.x * 6.0 + s) - down) * smoothstep(0.0, 0.08, m.x) * smoothstep(0.0, 0.08, S.x - m.x);
            float drips = 0.0;
            for (int i = 0; i < 4; i++) {
                float fi = float(i) + s;
                float cx = S.x * (0.15 + 0.7 * dH(fi * 1.7));
                float len = H * (0.35 + 0.65 * dH(fi * 3.1));
                float w = 0.008 + 0.022 * dH(fi * 5.3);
                float t = clamp(down / len, 0.0, 1.0);
                float wob = 0.012 * sin(m.y * 9.0 + fi) + 0.006 * sin(m.y * 23.0 + 2.0 * fi);
                float edge = w * (1.0 - 0.6 * t) - abs(m.x - cx - wob);
                drips = max(drips, dCover(edge) * dCover(len - down) * (1.0 - 0.6 * t));
            }
            float wash = 0.35 * (1.0 - smoothstep(0.0, S.x * 0.5, abs(m.x - S.x * 0.5))) * (1.0 - smoothstep(0.0, H, down));
            a = max(max(stain * 0.85, drips), wash);
            bool rust = dH(s * 0.37) < 0.6;
            tint = rust ? float3(0.2, 0.075, 0.025) : float3(0.02, 0.02, 0.02);
            decalRough = rust ? 0.85 : 0.18;
        }
        float alpha = clamp(a * in.meta.y, 0.0, 1.0) * P.color.a;
        // Nothing of the decal here: blending would leave the wall as it is, so skip the lights.
        if (alpha <= 0.0) return float4(0.0);

        float3 toEye = F.camera.xyz - in.world;
        Surface sf;
        sf.p = in.world;
        sf.n = ng;
        sf.ng = ng;
        sf.v = toEye / max(length(toEye), 1e-6);
        sf.diffuse = tint * P.color.rgb;
        sf.f0 = float3(0.04);
        sf.roughness = min(max(decalRough, 0.0525) + geoRough, 1.0);
        sf.ao = 1.0;
        sf.probe = P.extra.x;
        sf.envIntensity = P.emissive.w;
        sf.flags = int(P.material.z + 0.5);
        return float4(shadeSurface(sf, lights, LIGHT_TEX_ARGS), alpha);
    }

    """
}

// ---------------------------------------------------------------------------------------------

final class Dressing {
    /// Everything built so far (the web version's `group`).
    private(set) var items: [Item] = []
    private var fresh: [Item] = []
    let level: Level
    let placements: [PropPlacement]
    let pipes: [PipeRun]
    let decals: [Decal]
    let mats: PropMaterials
    /// Sectors the sun reaches.
    let sunlit: Set<String>
    /// The scene refreshes the sun's shadow map when this is set: some of the dressing stands in the sun.
    let sunChanged: Bool
    /// name -> the items of its instances.
    private var models: [String: [Item]] = [:]
    private var paints: [Material] = []
    private var shadeMat: Material!

    /// plan: placements (Scatter.scatterProps), pipes (planPipes), decals (planDecals); `materials` a
    /// PropMaterials; sunlit: the sectors the sun reaches.
    init(_ level: Level, placements: [PropPlacement], pipes: [PipeRun], decals: [Decal], _ materials: PropMaterials, sunlit: Set<String> = []) {
        self.level = level
        self.placements = placements
        self.pipes = pipes
        self.decals = decals
        mats = materials
        self.sunlit = sunlit
        sunChanged = placements.contains { sunlit.contains($0.sector) } || pipes.contains { sunlit.contains($0.sector) }
        buildBuilt()
        buildPipes()
        buildShades()
        buildDecals()
    }

    /// The items added since the last call (the constructor's, then each arriving model's), for the World.
    func drainNew() -> [Item] {
        let out = fresh
        fresh = []
        return out
    }

    private func add(_ item: Item) {
        items.append(item)
        fresh.append(item)
    }

    /// Instance matrices for placements: base at y, turned by yaw (+ spin for round ones), scaled. `depth` is the
    /// model's own depth (front to back): an item backed onto a wall (it has a `gap`) slides back by however much
    /// shallower than its footprint the model is, so its back, not its centre, keeps the planned gap.
    private func matrices(_ list: [PropPlacement], _ depth: Double? = nil) -> [simd_float4x4] {
        list.map { pl in
            let q = quatAxis(Float(pl.yaw + pl.spin), 0, 1, 0)
            let s = Float(pl.scale)
            let back = depth != nil && pl.gap != nil ? (pl.d - depth! * pl.scale) / 2 : 0
            let p = V3(Float(pl.x - sin(pl.yaw) * back), Float(pl.y), Float(pl.z - cos(pl.yaw) * back))
            return compose(p, q, V3(s, s, s))
        }
    }

    /// A sphere round every instance of a part (its own sphere through each matrix).
    private func instanceBounds(_ ms: [simd_float4x4], _ center: V3, _ radius: Float) -> (V3, Float) {
        let cs = ms.map { $0.point(center) }
        var lo = cs[0], hi = cs[0]
        for c in cs { lo = simd_min(lo, c); hi = simd_max(hi, c) }
        let mid = (lo + hi) / 2
        var r: Float = 0
        for (i, c) in cs.enumerated() {
            let s = max(simd_length(ms[i].columns.0), simd_length(ms[i].columns.1), simd_length(ms[i].columns.2))
            r = max(r, simd_distance(c, mid) + radius * s)
        }
        return (mid, max(r, 1e-4))
    }

    /// One instanced item per sector for `parts` over `list` placements.
    @discardableResult
    private func instance(_ name: String, _ parts: [PropPart], _ list: [PropPlacement], _ depth: Double? = nil) -> [Item] {
        var order: [String] = []
        var bySector: [String: [PropPlacement]] = [:]
        for p in list {
            if bySector[p.sector] == nil { order.append(p.sector) }
            bySector[p.sector, default: []].append(p)
        }
        var made: [Item] = []
        for sector in order {
            let ms = matrices(bySector[sector]!, depth)
            for part in parts {
                let im = Item(part.mesh, part.material ?? Material(), name: name)
                if let tag = part.tag { im.material = mats.get(tag, im) }
                im.setInstances(ms.map { ItemInstance(model: $0) }, bounds: instanceBounds(ms, part.center, part.radius))
                im.castShadow = !NO_CAST.contains(name)
                im.receiveShadow = true
                im.sector = sector
                add(im)
                made.append(im)
            }
        }
        return made
    }

    /// A merged mesh of one sector wearing a scanned material (or `material`).
    private func addMesh(_ geos: [MeshData], _ tag: String?, _ material: Material?, _ sector: String, _ name: String) {
        if geos.isEmpty { return }
        let m = Item(merge(geos), material ?? Material(), name: name)
        if let tag { m.material = mats.get(tag, m) }
        m.castShadow = true
        m.receiveShadow = true
        m.sector = sector
        add(m)
    }

    private func buildBuilt() {
        for (name, make) in BUILT {
            let list = placements.filter { $0.name == name }
            if list.isEmpty { continue }
            let parts = make().map { tag, geometry -> PropPart in
                let (c, r) = boundingSphere(geometry)
                return PropPart(mesh: geometry.upload(), center: c, radius: r, tag: tag, material: nil)
            }
            instance(name, parts, list)
        }
        // Conduit from each junction box up to the ceiling, clipped to the wall every 0.8 m. Where a pipe run passes
        // above the box on the same wall, the conduit stops under the lowest pipe and turns into the wall.
        let boxes = placements.filter { $0.name == "junction-box" }
        var order: [String] = []
        var bySector: [String: (conduit: [MeshData], clips: [MeshData])] = [:]
        let CR = 0.016, COFF = 0.035 // conduit radius; its centre this far out from the wall
        for p in boxes {
            guard let s = level.byId[p.sector] else { continue }
            let bx = sin(p.yaw), bz = cos(p.yaw), ax = cos(p.yaw), az = -sin(p.yaw)
            let wall = -p.d / 2 - (p.gap ?? 0) // the wall plane, in the box's depth axis
            func at(_ u: Double, _ v: Double, _ y: Double) -> D3 { D3(p.x + ax * u + bx * v, y, p.z + az * u + bz * v) }
            let y0 = p.y + 0.26
            let c0 = at(0.09, wall, 0)
            var y1 = s.ceil, elbow = false
            for r in pipes {
                if r.sector != p.sector { continue }
                // Same wall: the run's wall line passes through the conduit's foot, and the conduit lies within its span.
                let wx = r.a[0] - r.n[0] * r.off, wz = r.a[1] - r.n[1] * r.off
                let L = hypot(r.b[0] - r.a[0], r.b[1] - r.a[1]), ux = (r.b[0] - r.a[0]) / L, uz = (r.b[1] - r.a[1]) / L
                let dx = c0[0] - wx, dz = c0[2] - wz, t = dx * ux + dz * uz
                if abs(dx * r.n[0] + dz * r.n[1]) > 0.02 || t < -0.25 || t > L + 0.25 { continue }
                let under = r.y - Double(r.count - 1) * r.pitch - r.r - 0.06
                if under > y0 + 0.1 && under < y1 { y1 = under; elbow = true }
            }
            if bySector[p.sector] == nil { order.append(p.sector); bySector[p.sector] = ([], []) }
            let off = wall + COFF
            bySector[p.sector]!.conduit.append(tube(CR, at(0.09, off, y0), at(0.09, off, y1), false, 10))
            if elbow {
                let e = at(0.09, off, y1)
                bySector[p.sector]!.conduit.append(move(uvScale(Geometry.sphere(radius: Float(CR * 1.05), widthSegments: 10, heightSegments: 6), 0.05, 0.05), e[0], e[1], e[2]))
                bySector[p.sector]!.conduit.append(tube(CR, at(0.09, off, y1), at(0.09, wall - 0.01, y1), false, 10))
            }
            // Clips: a saddle from the wall face out over the conduit.
            var y = y0 + 0.3
            while y < y1 - 0.1 {
                let depth = COFF + CR + 0.006
                let q = at(0.09, wall + depth / 2, y)
                bySector[p.sector]!.clips.append(move(rotY(box(0.05, 0.03, depth), p.yaw), q[0], q[1], q[2]))
                y += 0.8
            }
        }
        for sector in order {
            let (conduit, clips) = bySector[sector]!
            addMesh(conduit, "mat:steel-brushed", nil, sector, "conduit")
            addMesh(clips, "mat:steel", nil, sector, "conduit")
        }
    }

    private func buildPipes() {
        var order: [String] = []
        var groups: [String: [MeshData]] = [:] // "sector|mat" -> geometries
        func push(_ sector: String, _ mat: String, _ g: MeshData) {
            let k = "\(sector)|\(mat)"
            if groups[k] == nil { order.append(k) }
            groups[k, default: []].append(g)
        }
        for r in pipes {
            // Math.round: halves go up.
            let mat = r.mat == "paint" ? "paint\(Int(abs((r.y * 100 + r.a[0] * 10 + 0.5).rounded(.down))) % PAINTS.count)" : r.mat
            let ax = r.a[0], az = r.a[1], bx = r.b[0], bz = r.b[1], nx = r.n[0], nz = r.n[1]
            let L = hypot(bx - ax, bz - az), ux = (bx - ax) / L, uz = (bz - az) / L
            for k in 0..<r.count {
                let y = r.y - Double(k) * r.pitch
                push(r.sector, mat, tube(r.r, D3(ax, y, az), D3(bx, y, bz)))
                // Elbows into the wall at both ends: a ball joint and a stub through the stand-off.
                for (ex, ez) in [(ax, az), (bx, bz)] {
                    push(r.sector, mat, uvScale(move(Geometry.sphere(radius: Float(r.r * 1.04), widthSegments: 16, heightSegments: 8), ex, y, ez), r.r * 3, r.r * 3))
                    push(r.sector, mat, tube(r.r, D3(ex, y, ez), D3(ex - nx * (r.off + 0.02), y, ez - nz * (r.off + 0.02))))
                    push(r.sector, mat, tube(r.r * 1.5, D3(ex - nx * (r.off - 0.012), y, ez - nz * (r.off - 0.012)), D3(ex - nx * r.off, y, ez - nz * r.off), false)) // wall flange
                }
                // Flanged joints every 3 m or so.
                let joints = Int((L / 3).rounded(.down))
                if joints >= 1 {
                    for j in 1...joints {
                        let t = (L * Double(j)) / Double(joints + 1), cx = ax + ux * t, cz = az + uz * t
                        push(r.sector, mat, tube(r.r * 1.35, D3(cx - ux * 0.015, y, cz - uz * 0.015), D3(cx + ux * 0.015, y, cz + uz * 0.015), false))
                    }
                }
            }
            // Brackets: a wall plate behind the stack, an arm and a clamp ring per pipe.
            let yaw = atan2(nx, nz) // local +z into the room, local x along the run
            let span = Double(r.count - 1) * r.pitch
            for b in r.brackets {
                let px = b[0], pz = b[1]
                let wx = px - nx * r.off, wz = pz - nz * r.off // on the wall
                push(r.sector, "mat:steel-brushed", move(rotY(box(0.06, span + 0.08, 0.008), yaw), wx + nx * 0.004, r.y - span / 2, wz + nz * 0.004))
                for k in 0..<r.count {
                    let y = r.y - Double(k) * r.pitch
                    let armL = r.off - r.r
                    push(r.sector, "mat:steel-brushed", move(rotY(box(0.02, 0.012, armL), yaw), wx + nx * armL / 2, y - r.r * 0.6, wz + nz * armL / 2))
                    var ring = uvScale(Geometry.torus(radius: Float(r.r + 0.004), tube: 0.005, radialSegments: 6, tubularSegments: 20), 0.1, 0.02)
                    ring = rotY(ring, Double.pi / 2) // axis along local x
                    ring = rotY(ring, yaw)
                    push(r.sector, "mat:steel-brushed", move(ring, px, y, pz))
                }
            }
        }
        paints = PAINTS.map { Material(hex: $0, roughness: 0.62, metalness: 0.35, name: "pipe paint") }
        for key in order {
            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
            let sector = parts[0], mat = parts[1]
            if mat.hasPrefix("paint") {
                addMesh(groups[key]!, nil, paints[Int(mat.dropFirst(5)) ?? 0], sector, "pipes")
            } else {
                addMesh(groups[key]!, mat, nil, sector, "pipes")
            }
        }
    }

    private func buildShades() {
        let mat = Material("contact shade")
        mat.fragment = "propShadeFragment"
        mat.blend = .alpha
        mat.depthWrite = false
        mat.castShadow = false
        mat.slopeBias = -2
        mat.depthBias = -4
        shadeMat = mat
        let floor = placements.filter { $0.mount == nil }
        let wall = placements.filter { $0.mount != nil }
        func shade(_ geo: MeshData, _ ms: [simd_float4x4], _ name: String) {
            let im = Item(geo.upload(), mat, name: name)
            let (c, r) = boundingSphere(geo)
            im.setInstances(ms.map { ItemInstance(model: $0) }, bounds: instanceBounds(ms, c, r))
            im.extra = V2(SHADE_STRENGTH, 0)
            im.renderOrder = 2
            im.noProbe = true
            add(im)
        }
        if !floor.isEmpty {
            let geo = Geometry.plane(1, 1).transformed(simd_float4x4(rotationX: -.pi / 2))
            shade(geo, floor.map { p in
                compose(V3(Float(p.x), Float(p.y + 0.003), Float(p.z)), quatAxis(Float(p.yaw), 0, 1, 0), V3(Float(p.w * SHADE_SCALE), 1, Float(p.d * SHADE_SCALE)))
            }, "contact shade")
        }
        if !wall.isEmpty {
            // Behind a wall box: a quad on the wall, a little below centre (light comes from above).
            shade(Geometry.plane(1, 1), wall.map { p in
                let h = MOUNT_H[p.name] ?? 0.3
                let back = p.d / 2 + (p.gap ?? 0) // on the wall plane itself (the shade's polygon offset lifts it)
                return compose(V3(Float(p.x - sin(p.yaw) * back), Float(p.y + h / 2 - 0.02), Float(p.z - cos(p.yaw) * back)),
                               quatAxis(Float(p.yaw), 0, 1, 0), V3(Float(p.w * SHADE_SCALE + 0.05), Float(h * SHADE_SCALE + 0.05), 1))
            }, "wall shade")
        }
    }

    private func buildDecals() {
        var order: [String] = []
        var bySector: [String: [Decal]] = [:]
        for d in decals {
            if bySector[d.sector] == nil { order.append(d.sector) }
            bySector[d.sector, default: []].append(d)
        }
        if order.isEmpty { return }
        // A standard material (white, roughness 1, metalness 0) whose colour, coverage and roughness the decal
        // shader paints (the web version patches MeshStandardMaterial).
        let mat = Material("wall decals")
        mat.vertex = "decalVertex"
        mat.fragment = "decalFragment"
        mat.blend = .alpha
        mat.depthWrite = false
        mat.castShadow = false
        mat.slopeBias = -2
        mat.depthBias = -4
        for sector in order {
            let ds = bySector[sector]!
            var g = MeshData()
            var extra: [V4] = []
            for d in ds {
                let ux = -d.nz, uz = d.nx // along the wall (a -> b), since n = (u.z, -u.x)
                let off = 0.004 + (d.kind == "leak" ? 0.001 : d.kind == "corner" ? 0.0005 : 0)
                let cx = d.x + d.nx * off, cz = d.z + d.nz * off
                // Wound to face into the room (u x up = -n would face the wall, so go the other way round).
                for (u, v) in [(0.0, 0.0), (1.0, 1.0), (1.0, 0.0), (0.0, 0.0), (0.0, 1.0), (1.0, 1.0)] {
                    g.indices.append(UInt32(g.positions.count))
                    g.positions.append(V3(Float(cx + ux * (u - 0.5) * d.w), Float(d.y0 + v * d.h), Float(cz + uz * (u - 0.5) * d.w)))
                    g.normals.append(V3(Float(d.nx), 0, Float(d.nz)))
                    g.uvs.append(V2(Float(u), Float(v)))
                    extra.append(V4(Float(u * d.w), Float(v * d.h), Float(d.w), Float(d.h)))
                    extra.append(V4(KIND[d.kind] ?? 0, Float(d.strength), Float(Double(d.seed % 997) * 0.37), Float(d.side ?? 0)))
                }
            }
            let mesh = Item(g, mat, name: "wall decals")
            let buffer = GPU.shared.buffer(extra)
            mesh.bind = { ctx, _ in ctx.encoder.setVertexBuffer(buffer, offset: 0, index: 4) }
            mesh.receiveShadow = true
            mesh.renderOrder = 2
            mesh.sector = sector
            add(mesh)
        }
    }

    /// A scanned model arrived: build its instances (true if this seed uses it).
    @discardableResult
    func setModel(_ name: String, _ root: Model?) -> Bool {
        guard let root, !root.isFallback, models[name] == nil else { return false }
        let list = placements.filter { $0.name == name }
        if list.isEmpty { return false }
        let model = prepare(name, root)
        let p0 = list[0]
        let w = Double(model.size.x) * p0.scale, d = Double(model.size.z) * p0.scale
        if abs(w - p0.w) > 0.06 || abs(d - p0.d) > 0.06 {
            NSLog("Hangar: %@ measures %.2f x %.2f m, its footprint is %.2f x %.2f", name, w, d, p0.w, p0.d)
        }
        models[name] = instance(name, model.parts, list, Double(model.size.z))
        return true
    }

    /// True if any of `name`'s instances stand where the sun reaches.
    func sunlitModel(_ name: String) -> Bool { placements.contains { $0.name == name && sunlit.contains($0.sector) } }
}
