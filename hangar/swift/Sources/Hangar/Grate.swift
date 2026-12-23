import Foundation
import Metal
import simd

// Hangar — Walkway: real bar grating, its frame, columns and railings over the slime (Ruling R15) (grate.js).
//
// Geometry comes from grateplan.walkwayPlan. Everything is merged into a few meshes (bars per sector, one
// for the frame and columns, one for the railings) wearing the scanned brushed steel (materials.partMaterial,
// so no parallax: the relief is the mesh). Bars, frame and rails cast shadows, so the nearest shadowed lamp
// throws the grid onto the slime below.
//
// Thin bars alias once a 5 mm bar is under a pixel, so the grating has two levels of detail crossfaded by
// distance from the camera (GRATE_NEAR to GRATE_FAR), with no discard and no screen-space noise anywhere:
//   - near: the bar meshes (opaque close by; alpha to coverage, a per-pixel MSAA sample mask, from where the
//     widening starts). A bar never gets thinner on screen than BAR_MIN_PX pixels: its
//     vertex shader widens it to that, and the alpha of its top and bottom drops by the same factor (true
//     width / drawn width; its sides keep their full strength, as their screen size is the bar's depth),
//     so it covers the right share of each pixel (a coverage-preserving prefilter: a wide faint line, not
//     a thin one flickering in and out of samples). Over the band's second half its alpha eases to 0;
//   - far: the walkway's own floor polygon (the nav collider) wears a transparent "grating coverage" material:
//     the fraction of each pixel covered by bars, integrated analytically over the pixel's footprint (a
//     box-filtered pulse train, so it never shimmers), with the bars' depth seen at the view angle (looking
//     across the bearing bars at a low angle, their sides close the gaps, as on a real grating). It fades in
//     as the bars fade out (drawn after them, pulled forward in depth) and shows the slime through the gaps at
//     any distance. At every distance the two together cover what the real grating covers.
// The scanned grate texture (mat:grate and its parallax stopgap) is no longer drawn on the walkway: its
// pattern would not line up with the bars. The scene keeps it off these floors.

// The bars are on their own layer (`Layers.bars`): the main camera and the probes see them, the slime's mirror
// does not (its view of the walkway is from below and at least 2 m off, where the far grating stands in at full
// strength: setMirrorPass). That saves the mirror the bars' 90 000 triangles of overdraw.
let GRATE_NEAR: Float = 4
let GRATE_FAR: Float = 6
let BAR_MIN_PX: Float = 1.2
private let BAR_PIECE = 1.5 // m: bars are built in pieces this long, so each piece can drop out on its own
// (Bar bottoms are not built: the mirror never sees the bars and the deck is only walked from above.)
private let STEEL_GREY = 0x8a9097

/// The shared band uniforms. gratePx: metres per pixel per metre of distance (2 tan(fov / 2) / drawing-buffer
/// height), set each frame.
enum GrateFade {
    nonisolated(unsafe) static var near: Float = GRATE_NEAR
    nonisolated(unsafe) static var far: Float = GRATE_FAR
    nonisolated(unsafe) static var px: Float = 0.0016
    nonisolated(unsafe) static var split: Float = 2.5
}

/// `GrateParams` in the shaders (vertex buffer 5, fragment buffer 3).
private struct GrateParams {
    var fade: V4 // x = grateNear, y = grateFar, z = gratePx, w = grateSplit
    var pattern: V4 // xy = grateDir, zw = grateOrigin (the far grating)
}

private func grateParams(_ ctx: DrawContext, dir: V2 = .zero, origin: V2 = .zero) -> GrateParams {
    // During the slime's mirror pass the far grating is drawn at every distance (the bars are not there).
    let mirror = ctx.pass == .mirror
    return GrateParams(fade: V4(mirror ? -2 : GrateFade.near, mirror ? -1 : GrateFade.far, GrateFade.px, GrateFade.split),
                       pattern: V4(dir.x, dir.y, origin.x, origin.y))
}

/// A box corner: its position, the direction from the box's centre line out to it and the half width
/// (barSide), and the box's centre (barMid).
private struct BoxCorner {
    var p: D3
    var side: D3
    var mid: D2
}

/// Arrays for a merged mesh of boxes.
private final class Boxes {
    var mesh = MeshData()
    var side: [V4] = [] // per vertex: (barSide.xy, barSide.z, 0), (barMid.xy, 0, 0)

    func quad(_ a: BoxCorner, _ b0: BoxCorner, _ c: BoxCorner, _ d0: BoxCorner, _ n: D3, _ uvs0: [D2]) {
        // Wind counter-clockwise seen from the side the normal points to, whatever order the corners came in.
        var b = b0, d = d0, uvs = uvs0
        let e1 = b.p - a.p, e2 = c.p - a.p
        if simd_dot(simd_cross(e1, e2), n) < 0 { swap(&b, &d); uvs = [uvs[0], uvs[3], uvs[2], uvs[1]] }
        let o = UInt32(mesh.positions.count)
        for (k, p) in [a, b, c, d].enumerated() {
            mesh.positions.append(p.p.f)
            mesh.normals.append(n.f)
            mesh.uvs.append(uvs[k].f)
            side.append(V4(Float(p.side.x), Float(p.side.y), Float(p.side.z), 0))
            side.append(V4(Float(p.mid.x), Float(p.mid.y), 0, 0))
        }
        mesh.indices += [o, o + 1, o + 2, o, o + 2, o + 3]
    }

    /// A box along the horizontal segment (x0, z0) -> (x1, z1), `w` wide across it, from y0 to y1, shifted
    /// `off` across (positive to the left of the direction). `ends`: draw the end caps. `bottom`: draw the base.
    func box(_ x0: Double, _ z0: Double, _ x1: Double, _ z1: Double, _ w: Double, _ y0: Double, _ y1: Double,
             off: Double = 0, ends: Bool = true, bottom: Bool = true) {
        let L = hypot(x1 - x0, z1 - z0)
        if L < 1e-5 { return }
        let dx = (x1 - x0) / L, dz = (z1 - z0) / L
        let lx = dz, lz = -dx // left of the direction seen from above (y up, z south)
        let h = w / 2
        // Each corner also carries (direction from the box's centre line out to it, half width): barSide.
        let mx = (x0 + x1) / 2 + lx * off, mz = (z0 + z1) / 2 + lz * off // and the box's centre: barMid
        func sign(_ s: Double) -> Double { s > 0 ? 1 : (s < 0 ? -1 : 0) }
        func P(_ t: Double, _ s: Double, _ y: Double) -> BoxCorner {
            BoxCorner(p: D3(x0 + dx * t + lx * (off + s), y, z0 + dz * t + lz * (off + s)), side: D3(sign(s) * lx, sign(s) * lz, h), mid: D2(mx, mz))
        }
        let u = L / 2, v = w / 2, hh = (y1 - y0) / 2
        // top (+y), sides, bottom, ends. Corners wound counter-clockwise seen from outside.
        quad(P(0, -h, y1), P(0, h, y1), P(L, h, y1), P(L, -h, y1), D3(0, 1, 0), [D2(0, 0), D2(0, v), D2(u, v), D2(u, 0)])
        quad(P(0, h, y0), P(L, h, y0), P(L, h, y1), P(0, h, y1), D3(lx, 0, lz), [D2(0, 0), D2(u, 0), D2(u, hh), D2(0, hh)])
        quad(P(L, -h, y0), P(0, -h, y0), P(0, -h, y1), P(L, -h, y1), D3(-lx, 0, -lz), [D2(0, 0), D2(u, 0), D2(u, hh), D2(0, hh)])
        if bottom { quad(P(0, -h, y0), P(L, -h, y0), P(L, h, y0), P(0, h, y0), D3(0, -1, 0), [D2(0, 0), D2(u, 0), D2(u, v), D2(0, v)]) }
        if ends {
            quad(P(0, -h, y0), P(0, h, y0), P(0, h, y1), P(0, -h, y1), D3(-dx, 0, -dz), [D2(0, 0), D2(v, 0), D2(v, hh), D2(0, hh)])
            quad(P(L, h, y0), P(L, -h, y0), P(L, -h, y1), P(L, h, y1), D3(dx, 0, dz), [D2(0, 0), D2(v, 0), D2(v, hh), D2(0, hh)])
        }
    }
}

/// Segments [x0, z0, x1, z1] cut into pieces at most BAR_PIECE long.
private func pieces(_ segs: [D4]) -> [D4] {
    var out: [D4] = []
    for s in segs {
        let x0 = s[0], z0 = s[1], x1 = s[2], z1 = s[3]
        let n = max(1, Int((hypot(x1 - x0, z1 - z0) / BAR_PIECE).rounded(.up)))
        for k in 0..<n {
            let a = Double(k) / Double(n), b = Double(k + 1) / Double(n)
            out.append(D4(x0 + (x1 - x0) * a, z0 + (z1 - z0) * a, x0 + (x1 - x0) * b, z0 + (z1 - z0) * b))
        }
    }
    return out
}

final class Walkway {
    let plan: WalkwayPlan
    /// The group: bars (two items per sector), the frame and columns, the railings.
    private(set) var items: [Item] = []
    let barMat: Material
    let barMatFar: Material
    let frameMat: Material
    let railMat: Material
    /// sectorId -> coverage material (the far grating, worn by the walkway's own floor polygon: `wearFloor`).
    private(set) var floorMats: [String: Material] = [:]
    private var patterns: [String: (dir: V2, origin: V2)] = [:]

    init(_ level: Level) {
        plan = walkwayPlan(level)
        barMat = Walkway.barMaterial(true)
        barMatFar = Walkway.barMaterial(false)
        frameMat = Materials.partMaterial(STEEL_GREY)
        railMat = Materials.partMaterial(STEEL_GREY)
        // All of the walkway is in one room, so every item carries that room's sector for its probe.
        buildBars()
    }

    /// The bars' material: `near` plain opaque (pieces up to grateSplit), else the band's: alpha to coverage,
    /// so the alpha (coverage) becomes the share of the pixel's 4 MSAA samples the bar writes. That is a
    /// per-pixel hardware coverage mask (no discard, no noise texture), it keeps the bars in the opaque pass
    /// with early depth test, and costs a third of blending them (measured 25 vs 33 ms a frame at the landing
    /// on the web: blended bars shade every side behind the front one).
    private static func barMaterial(_ near: Bool) -> Material {
        let m = Materials.partMaterial(STEEL_GREY)
        m.name = near ? "bars-near" : "bars"
        if !near { m.alphaToCoverage = true }
        m.vertex = near ? "grateBarNearVertex" : "grateBarVertex"
        m.fragment = near ? "grateBarNearFragment" : "grateBarFragment"
        return m
    }

    private func buildBars() {
        let frame = Boxes()
        for s in plan.sectors {
            let bars = Boxes()
            let top = s.y, P = D2(-s.dir[1], s.dir[0])
            for b in pieces(barSegments(s.poly, s.dir, GRATE.pitch, 0.01)) { bars.box(b[0], b[1], b[2], b[3], GRATE.barT, top - GRATE.barD, top, ends: false, bottom: false) }
            for b in pieces(barSegments(s.poly, P, GRATE.crossPitch, 0.01)) { bars.box(b[0], b[1], b[2], b[3], GRATE.crossW, top - 0.001 - GRATE.crossW, top - 0.001, ends: false, bottom: false) }
            // Banding bar round the panel, just inside every edge.
            for e in s.edges {
                let n = inward(s, e)
                for b in pieces([D4(e.a[0], e.a[1], e.b[0], e.b[1])]) { bars.box(b[0], b[1], b[2], b[3], GRATE.band, top - GRATE.barD, top - 0.0005, off: n * GRATE.band / 2 + n * 0.0005) }
            }
            if !bars.mesh.indices.isEmpty {
                let geo = bars.mesh.upload()
                let side = GPU.shared.buffer(bars.side)
                for near in [true, false] {
                    let item = Item(geo, near ? barMat : barMatFar, name: "bars.\(s.id)")
                    item.setBounds(bars.mesh)
                    item.layers = .bars
                    item.castShadow = near // the depth pass draws every piece in full: one caster is enough
                    item.receiveShadow = true
                    item.sector = s.id
                    item.bind = { ctx, _ in
                        if ctx.isShadow { return } // the shadow pass draws the bars as built
                        var u = grateParams(ctx)
                        ctx.encoder.setVertexBuffer(side, offset: 0, index: 4)
                        ctx.encoder.setVertexBytes(&u, length: MemoryLayout<GrateParams>.stride, index: 5)
                        ctx.encoder.setFragmentBytes(&u, length: MemoryLayout<GrateParams>.stride, index: 3)
                    }
                    items.append(item)
                }
            }
            floorMats[s.id] = coverMaterial(s)
            patterns[s.id] = (V2(Float(s.dir[0]), Float(s.dir[1])), V2(Float(s.poly[0][0]), Float(s.poly[0][1])))
        }
        // Stringers under drop edges (C channels: web at the edge, flanges inward), beams under the rest.
        for b in plan.beams {
            let ax = b.a[0], az = b.a[1], bx = b.b[0], bz = b.b[1]
            var L = hypot(bx - ax, bz - az)
            if L == 0 { L = 1 }
            let lx = (bz - az) / L, lz = -(bx - ax) / L // left of a->b
            let nIn: Double = lx * b.inward[0] + lz * b.inward[1] > 0 ? 1 : -1
            let top = b.y
            if b.kind == "drop" {
                frame.box(ax, az, bx, bz, 0.008, top - b.depth, top, off: nIn * 0.004)
                frame.box(ax, az, bx, bz, 0.06, top - GRATE.barD - 0.008, top - GRATE.barD, off: nIn * 0.03)
                frame.box(ax, az, bx, bz, 0.075, top - b.depth, top - b.depth + 0.009, off: nIn * 0.0375)
            } else {
                frame.box(ax, az, bx, bz, 0.1, top - GRATE.barD - b.depth, top - GRATE.barD - 0.0005, off: b.kind == "open" ? 0 : nIn * 0.05)
            }
        }
        for c in plan.supports { frame.box(c.x - 0.075, c.z, c.x + 0.075, c.z, 0.15, c.bottom, c.top) }
        if !frame.mesh.indices.isEmpty {
            let fm = Item(frame.mesh, frameMat, name: "walkway-frame")
            fm.castShadow = true
            fm.receiveShadow = true
            fm.sector = plan.sectors.first?.id
            items.append(fm)
        }
        if let rails = buildRails() { items.append(rails) }
    }

    private func inward(_ s: GrateSector, _ e: GrateEdge) -> Double {
        var L = hypot(e.b[0] - e.a[0], e.b[1] - e.a[1])
        if L == 0 { L = 1 }
        let lx = (e.b[1] - e.a[1]) / L, lz = -(e.b[0] - e.a[0]) / L
        let mx = (e.a[0] + e.b[0]) / 2 + lx * 0.05, mz = (e.a[1] + e.b[1]) / 2 + lz * 0.05
        return insidePoly(s.poly, mx, mz) ? 1 : -1
    }

    /// Posts (49 mm tube), top and mid rails (43 mm tube, RAIL.pipeR), toe plate, along each railing polyline.
    private func buildRails() -> Item? {
        var merged = MeshData()
        func tube(_ a: V3, _ b: V3, _ r: Float) {
            let d = b - a, L = simd_length(d)
            if L < 1e-6 { return }
            var g = Geometry.cylinder(top: r, bottom: r, height: L, radialSegments: 14)
            g.uvs = g.uvs.map { V2(($0.x * 2 * .pi * r) / 2, ($0.y * L) / 2) }
            let dir = d / L
            // setFromUnitVectors((0, 1, 0), dir); a post already points up.
            if dir.y < 0.999999 { g = g.transformed(simd_float4x4(quatFromTo(V3(0, 1, 0), dir))) }
            merged.append(g.translated((a + b) / 2))
        }
        func knuckle(_ p: V3, _ r: Float) { merged.append(Geometry.sphere(radius: r, widthSegments: 12, heightSegments: 8).translated(p)) }
        let toe = Boxes()
        let pipeR = Float(RAIL.pipeR)
        for r in plan.rails {
            let y = r.y, pts = r.points
            func at(_ p: D2, _ h: Double) -> V3 { V3(Float(p[0]), Float(y + h), Float(p[1])) }
            for h in [RAIL.top - RAIL.pipeR, RAIL.mid] {
                for i in 1..<max(1, pts.count) { tube(at(pts[i - 1], h), at(pts[i], h), pipeR) }
                if pts.count > 2 { for i in 1..<(pts.count - 1) { knuckle(at(pts[i], h), pipeR) } }
            }
            for p in postPoints(pts) {
                tube(at(p, 0), at(p, RAIL.top - RAIL.pipeR), pipeR + 0.003)
                // Base plate bolted to the grating.
                toe.box(p[0] - 0.06, p[1], p[0] + 0.06, p[1], 0.12, y, y + 0.008)
            }
            for i in 1..<max(1, pts.count) { toe.box(pts[i - 1][0], pts[i - 1][1], pts[i][0], pts[i][1], 0.006, y, y + RAIL.toe) }
        }
        merged.append(toe.mesh)
        if merged.indices.isEmpty { return nil }
        let item = Item(merged, railMat, name: "walkway-rails")
        item.castShadow = true
        item.receiveShadow = true
        item.sector = plan.sectors.first?.id
        return item
    }

    /// The far grating for one sector's floor polygon (see the header).
    private func coverMaterial(_ s: GrateSector) -> Material {
        let m = Materials.partMaterial(STEEL_GREY, side: .double)
        m.name = "grating"
        m.blend = .alpha
        m.depthWrite = false
        // Transparent, so drawn after the (opaque) bars, and pulled forward a little in depth,
        // so it lies over the bar tops it shares a plane with.
        m.slopeBias = -1
        m.depthBias = -4
        m.fragment = "grateCoverFragment"
        return m
    }

    /// The walkway sector's own floor polygon becomes the far grating: its coverage material, and the
    /// pattern's direction and origin with every draw (the scene calls this where scene.js assigns
    /// `floorMats.get(sector)`).
    func wearFloor(_ item: Item, sector: String) {
        guard let m = floorMats[sector], let pat = patterns[sector] else { return }
        item.material = m
        item.bind = { ctx, _ in
            if ctx.isShadow { return }
            var u = grateParams(ctx, dir: pat.dir, origin: pat.origin)
            ctx.encoder.setFragmentBytes(&u, length: MemoryLayout<GrateParams>.stride, index: 3)
        }
    }

    /// Each frame before rendering: the screen's pixel size for the bars' minimum width. `bufferHeight` is the
    /// drawing buffer's height in pixels.
    func update(_ camera: Camera, bufferHeight: Int) {
        let h = Float(max(1, bufferHeight))
        GrateFade.px = (2 * tan(camera.fov * .pi / 360)) / h
        // Where a bearing bar starts to need widening (the narrowest bar), less a piece, and never past the band.
        let widen = Float(min(GRATE.barT, GRATE.crossW)) / (BAR_MIN_PX * GrateFade.px)
        GrateFade.split = min(widen - Float(BAR_PIECE), GRATE_NEAR)
    }

    /// During the slime's mirror pass the far grating is drawn at every distance (the bars are not there).
    /// (The items also check the pass they are drawn in, so the mirror gets this whether or not it is called.)
    func setMirrorPass(_ on: Bool) {
        GrateFade.near = on ? -2 : GRATE_NEAR
        GrateFade.far = on ? -1 : GRATE_FAR
    }

    /// Scanned steel arrives: every walkway material wears it.
    func setMaps(_ maps: MaterialMaps?, tile: Double = 2) {
        for m in materials { Materials.setMaps(m, maps, tile: tile) }
    }

    /// Every material.
    var materials: [Material] { [barMat, barMatFar, frameMat, railMat] + floorMats.values }
}

extension Shaders {
    private static func g(_ x: Double) -> String { String(format: "%.4f", x) }

    static let grateShaders = """

    // MARK: - Walkway grating (grate.js)

    struct GrateParams {
        float4 fade;        // x = grateNear, y = grateFar, z = gratePx, w = grateSplit
        float4 pattern;     // xy = grateDir, zw = grateOrigin
    };

    // Bars: widened to at least BAR_MIN_PX on screen with alpha scaled to keep their coverage, eased out
    // across the band. Bar meshes are merged in world space (identity model matrix), so the widening is in x/z.
    // `bar`: (barSide.xy, half width, 0), (barMid.xy, 0, 0) per vertex. The alpha rides in PbrOut.color.a.
    inline PbrOut grateBar(uint vid, device const float4* verts, device const float4* bar, constant Frame& F,
                           constant ItemParams& P, constant GrateParams& G, bool nearPiece) {
        const float BAR_PIECE = \(String(format: "%.2f", BAR_PIECE));
        float4 a = verts[vid * 2], b = verts[vid * 2 + 1];
        float3 transformed = a.xyz, normal = b.xyz;
        float3 barSide = bar[vid * 2].xyz;
        float2 barMid = bar[vid * 2 + 1].xy;
        float3 bw = (P.model * float4(transformed, 1.0)).xyz;
        float hw = barSide.z;
        float hv = max(hw, 0.5 * \(String(format: "%.2f", BAR_MIN_PX)) * G.fade.z * length(bw - F.camera.xyz));
        // Tops and bottoms get wider and fainter; the sides (whose normal runs along barSide) keep their full
        // strength: their size on screen is the bar's depth, which the widening does not change.
        float side = abs(dot(normal.xz, barSide.xy));
        float barAlpha = hw > 0.0 ? mix(hw / hv, 1.0, side) : 1.0;
        transformed.xz += barSide.xy * (hv - hw);
        // Past the band the far grating has taken over: a whole piece of bar collapses to its centre, so it is
        // never rasterised (an alpha-0 bar would still be shaded and blended, layer on layer, at a distance
        // where the widened bars overlap).
        // Each piece is drawn by exactly one of the two bar materials, by its centre's distance: the opaque one
        // up to grateSplit, where no widening has begun (so both draw a piece there the same way),
        // and the blended one from there to the end of the band. Near pieces stay opaque: early depth test,
        // no blending, no overdraw cost where the deck fills the screen.
        float dm = length(float3(barMid.x, bw.y, barMid.y) - F.camera.xyz);
        bool drop = nearPiece ? (dm > G.fade.w) : (dm <= G.fade.w || dm > G.fade.y + BAR_PIECE);
        if (drop) transformed = float3(barMid.x, transformed.y, barMid.y);
        return pbrOut(F, P, P.model, transformed, normal, float2(a.w, b.w), float4(1.0, 1.0, 1.0, barAlpha));
    }

    vertex PbrOut grateBarNearVertex(uint vid [[vertex_id]], device const float4* verts [[buffer(0)]], constant Frame& F [[buffer(1)]],
                                     constant ItemParams& P [[buffer(2)]], device const float4* bar [[buffer(4)]],
                                     constant GrateParams& G [[buffer(5)]]) {
        return grateBar(vid, verts, bar, F, P, G, true);
    }

    vertex PbrOut grateBarVertex(uint vid [[vertex_id]], device const float4* verts [[buffer(0)]], constant Frame& F [[buffer(1)]],
                                 constant ItemParams& P [[buffer(2)]], device const float4* bar [[buffer(4)]],
                                 constant GrateParams& G [[buffer(5)]]) {
        return grateBar(vid, verts, bar, F, P, G, false);
    }

    /// materials.partMaterial lit: MeshPhysicalMaterial with the scanned colour (already in `diffuseColor`),
    /// normal and ORM maps, no relief. The same steps as `pbrFragment` without its parallax and grime.
    float3 gratePartLit(PbrOut in, bool front, float3 diffuseColor, constant Frame& F, constant ItemParams& P, constant Lights& L,
                        texture2d<float> normalMap, texture2d<float> ormMap, sampler rs, LIGHT_TEX_PARAMS) {
        int flags = int(P.material.z + 0.5);
        float2 dUvX = dfdx(in.uv), dUvY = dfdy(in.uv);
        float3 dPx = dfdx(in.world), dPy = dfdy(in.world);
        float3 toEye = F.camera.xyz - in.world;
        float3 V = toEye / max(length(toEye), 1e-6);
        float3 ng = safeNormalize(in.normal, float3(0.0, 1.0, 0.0));
        bool isFront = (F.camera.w > 0.0) ? front : !front;
        if ((flags & F_DOUBLE) && !isFront) ng = -ng;
        float geoRough = geometryRoughness(ng);
        float roughnessFactor = P.material.x, metalnessFactor = P.material.y, ao = 1.0;
        float4 orm = ormMap.sample(rs, in.uv);
        float3 mapN = normalMap.sample(rs, in.uv).xyz * 2.0 - 1.0;
        if (flags & F_ORM) {
            roughnessFactor *= orm.g;
            metalnessFactor *= orm.b;
            ao = orm.r;
        }
        float3 n = ng;
        if (flags & F_NORMAL) {
            mapN.xy *= P.extra.y;
            n = perturbNormal(in.world, ng, dUvX, dUvY, dPx, dPy, mapN, F.camera.w);
        }
        Surface s;
        s.p = in.world;
        s.n = n;
        s.ng = ng;
        s.v = V;
        s.diffuse = diffuseColor * (1.0 - metalnessFactor);
        s.f0 = mix(float3(0.04), diffuseColor, metalnessFactor);
        s.roughness = min(max(roughnessFactor, 0.0525) + geoRough, 1.0);
        s.ao = ao;
        s.probe = P.extra.x;
        s.envIntensity = P.emissive.w;
        s.flags = flags;
        return shadeSurface(s, L, LIGHT_TEX_ARGS) + P.emissive.rgb;
    }

    /// The opaque bars close by.
    fragment float4 grateBarNearFragment(PbrOut in [[stage_in]], bool front [[front_facing]], constant Frame& F [[buffer(0)]],
                                         constant ItemParams& P [[buffer(1)]], constant Lights& L [[buffer(2)]],
                                         texture2d<float> map [[texture(0)]], texture2d<float> normalMap [[texture(1)]],
                                         texture2d<float> ormMap [[texture(2)]], LIGHT_TEX_DECL, sampler rs [[sampler(0)]]) {
        int flags = int(P.material.z + 0.5);
        float4 diffuseColor = P.color;
        float4 texel = map.sample(rs, in.uv);
        if (flags & F_MAP) diffuseColor *= texel;
        return float4(gratePartLit(in, front, diffuseColor.rgb, F, P, L, normalMap, ormMap, rs, LIGHT_TEX_ARGS), 1.0);
    }

    /// The band's bars: the alpha is the share of the pixel's samples they cover (alpha to coverage).
    fragment float4 grateBarFragment(PbrOut in [[stage_in]], bool front [[front_facing]], constant Frame& F [[buffer(0)]],
                                     constant ItemParams& P [[buffer(1)]], constant Lights& L [[buffer(2)]],
                                     constant GrateParams& G [[buffer(3)]],
                                     texture2d<float> map [[texture(0)]], texture2d<float> normalMap [[texture(1)]],
                                     texture2d<float> ormMap [[texture(2)]], LIGHT_TEX_DECL, sampler rs [[sampler(0)]]) {
        int flags = int(P.material.z + 0.5);
        float4 diffuseColor = P.color;
        float4 texel = map.sample(rs, in.uv);
        if (flags & F_MAP) diffuseColor *= texel;
        float alpha = in.color.a * (1.0 - smoothstep(0.5 * (G.fade.x + G.fade.y), G.fade.y, length(in.world - F.camera.xyz)));
        return float4(gratePartLit(in, front, diffuseColor.rgb, F, P, L, normalMap, ormMap, rs, LIGHT_TEX_ARGS), alpha);
    }

    // Far grating: coverage of a pixel by bars, filtered over its footprint.
    // Fraction of [u - fw/2, u + fw/2] covered by pulses [kP, kP + w]: the pulse train's integral, differenced.
    inline float grateCover(float u, float fw, float P, float w) {
        float a = u - 0.5 * fw, b = u + 0.5 * fw;
        float Fa = floor(a / P) * w + min(fmodGL(a, P), w);
        float Fb = floor(b / P) * w + min(fmodGL(b, P), w);
        return clamp((Fb - Fa) / fw, 0.0, 1.0);
    }

    fragment float4 grateCoverFragment(PbrOut in [[stage_in]], bool front [[front_facing]], constant Frame& F [[buffer(0)]],
                                       constant ItemParams& P [[buffer(1)]], constant Lights& L [[buffer(2)]],
                                       constant GrateParams& G [[buffer(3)]],
                                       texture2d<float> map [[texture(0)]], texture2d<float> normalMap [[texture(1)]],
                                       texture2d<float> ormMap [[texture(2)]], LIGHT_TEX_DECL, sampler rs [[sampler(0)]]) {
        int flags = int(P.material.z + 0.5);
        float4 diffuseColor = P.color;
        float4 texel = map.sample(rs, in.uv);
        if (flags & F_MAP) diffuseColor *= texel;
        float2 grateDir = G.pattern.xy, grateOrigin = G.pattern.zw;
        float2 gq = in.world.xz - grateOrigin;
        float2 gp = float2(-grateDir.y, grateDir.x); // across the bearing bars
        // Pattern coordinates, shifted so bar k spans [kP, kP + w].
        float uB = dot(gq, gp) + \(g(GRATE.pitch / 2 + GRATE.barT / 2));
        float uC = dot(gq, -grateDir) + \(g(GRATE.crossPitch / 2 + GRATE.crossW / 2));
        float fwB = max(fwidthf(uB), 1e-4);
        float fwC = max(fwidthf(uC), 1e-4);
        float3 toEye = F.camera.xyz - in.world;
        float gd = length(toEye);
        float3 gV = toEye / max(gd, 1e-6);
        float gvy = max(abs(gV.y), 0.03);
        // Seen at an angle, a bar hides its depth's worth of gap on one side.
        float wB = min(\(g(GRATE.barT)) + \(g(GRATE.barD)) * abs(dot(gV.xz, gp)) / gvy, \(g(GRATE.pitch)));
        float wC = min(\(g(GRATE.crossW)) + \(g(GRATE.crossW)) * abs(dot(gV.xz, grateDir)) / gvy, \(g(GRATE.crossPitch)));
        float cB = grateCover(uB, fwB, \(g(GRATE.pitch)), wB);
        float cC = grateCover(uC, fwC, \(g(GRATE.crossPitch)), wC);
        float cover = 1.0 - (1.0 - cB) * (1.0 - cC);
        // The part of the cover that is bar side, not bar top, is in the bars' own shade.
        float sideShare = clamp(1.0 - \(g(GRATE.barT)) / wB, 0.0, 1.0) * cB / max(cover, 1e-3);
        diffuseColor.rgb *= mix(1.0, 0.45, sideShare);
        // In over the band's first half, while the bars only leave over its second half: through the band the
        // two overlap (a little too solid at worst) and never leave a see-through gap between them.
        float alpha = cover * smoothstep(G.fade.x, 0.5 * (G.fade.x + G.fade.y), gd);
        return float4(gratePartLit(in, front, diffuseColor.rgb, F, P, L, normalMap, ormMap, rs, LIGHT_TEX_ARGS), alpha);
    }

    """
}
