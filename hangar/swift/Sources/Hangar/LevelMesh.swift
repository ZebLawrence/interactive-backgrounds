import Metal
import simd

// Hangar — Level mesh: turns the pure Level into meshes (floors, ceilings, wall quads) (levelmesh.js).

/// The scene's camera: three's PerspectiveCamera with rotation order YXZ (rotation.set(pitch, yaw, roll)).
struct Camera {
    var position = V3.zero
    var pitch: Float = 0
    var yaw: Float = 0
    var roll: Float = 0
    /// Vertical field of view in degrees.
    var fov: Float = 70
    var aspect: Float = 1
    var near: Float = 0.05
    // Far enough for the ground out to 2 km (the sky itself sits on the far plane, whatever it is).
    var far: Float = 2500

    var rotation: simd_quatf { simd_quatf(euler: V3(pitch, yaw, roll), order: "YXZ") }
    /// matrixWorld.
    var world: simd_float4x4 { compose(position, rotation) }
    var view: simd_float4x4 { world.inverse }
    /// Metal's 0...1 depth; the same depth values as WebGL's 0...1 window depth.
    var proj: simd_float4x4 { simd_float4x4(perspectiveFovY: fov * .pi / 180, aspect: aspect, near: near, far: far) }
    var viewProj: simd_float4x4 { proj * view }
    /// getWorldDirection: where the camera looks (-z).
    var direction: V3 { rotation.act(V3(0, 0, -1)) }
    var right: V3 { rotation.act(V3(1, 0, 0)) }
    var up: V3 { rotation.act(V3(0, 1, 0)) }

    /// The world-space ray through a screen point in normalised device coordinates (x right, y up, -1...1),
    /// as Raycaster.setFromCamera.
    func ray(ndc: V2) -> (origin: V3, direction: V3) {
        let t = tan(fov * .pi / 360)
        let d = rotation.act(V3(ndc.x * t * aspect, ndc.y * t, -1))
        return (position, simd_normalize(d))
    }
}

/// Triangles (index triples) of a simple polygon, by ear clipping (three's ShapeUtils.triangulateShape for a
/// contour without holes). Any valid triangulation draws the same flat floor.
func triangulate(_ poly: [D2]) -> [[Int]] {
    var pts = poly
    if pts.count > 2, pts.first! == pts.last! { pts.removeLast() }
    let n = pts.count
    if n < 3 { return [] }
    var idx = Array(0..<n)
    var area = 0.0
    for i in 0..<n { let a = pts[i], b = pts[(i + 1) % n]; area += a[0] * b[1] - b[0] * a[1] }
    if area < 0 { idx.reverse() } // counter-clockwise from here on
    func cross(_ a: D2, _ b: D2, _ c: D2) -> Double { (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]) }
    func inside(_ p: D2, _ a: D2, _ b: D2, _ c: D2) -> Bool {
        cross(a, b, p) >= -1e-12 && cross(b, c, p) >= -1e-12 && cross(c, a, p) >= -1e-12
    }
    var out: [[Int]] = []
    var guardCount = 0
    while idx.count > 3 && guardCount < n * n {
        guardCount += 1
        var clipped = false
        for i in 0..<idx.count {
            let ia = idx[(i + idx.count - 1) % idx.count], ib = idx[i], ic = idx[(i + 1) % idx.count]
            let a = pts[ia], b = pts[ib], c = pts[ic]
            let cr = cross(a, b, c)
            if cr < -1e-12 { continue } // reflex
            if abs(cr) <= 1e-12 { idx.remove(at: i); clipped = true; break } // a straight corner: drop the vertex
            var ear = true
            for j in idx where j != ia && j != ib && j != ic {
                let p = pts[j]
                if p == a || p == b || p == c { continue }
                if inside(p, a, b, c) { ear = false; break }
            }
            if !ear { continue }
            out.append([ia, ib, ic])
            idx.remove(at: i)
            clipped = true
            break
        }
        if !clipped {
            // No clean ear (a degenerate outline): cut the least reflex corner so the loop always ends.
            out.append([idx[idx.count - 1], idx[0], idx[1]])
            idx.remove(at: 0)
        }
    }
    if idx.count == 3 { out.append(idx) }
    return out
}

/// Triangulate a sector polygon at height y, facing up (floor) or down (ceiling), UVs planar in world x/z.
func flatGeometry(_ poly: [D2], _ y: Double, _ up: Bool, _ tile: Double) -> MeshData {
    var m = MeshData()
    for t in triangulate(poly) {
        let a = poly[t[0]]
        var b = poly[t[1]], c = poly[t[2]]
        let crossY = (b[1] - a[1]) * (c[0] - a[0]) - (b[0] - a[0]) * (c[1] - a[1]) // +y when the triangle faces up
        if (crossY > 0) != up { swap(&b, &c) }
        for p in [a, b, c] {
            m.indices.append(UInt32(m.positions.count))
            m.positions.append(V3(Float(p[0]), Float(y), Float(p[1])))
            m.uvs.append(V2(Float(p[0] / tile), Float(p[1] / tile)))
            m.normals.append(V3(0, up ? 1 : -1, 0))
        }
    }
    return m
}

func quadGeometry(_ quads: [WallQuad]) -> MeshData {
    var m = MeshData()
    for (i, q) in quads.enumerated() {
        for k in 0..<4 {
            m.positions.append(q.corners[k].f)
            m.uvs.append(V2(Float(q.uv[k][0]), Float(q.uv[k][1])))
            m.normals.append(q.normal.f)
        }
        let o = UInt32(i * 4)
        m.indices += [o, o + 2, o + 1, o, o + 3, o + 2]
    }
    return m
}

/// The built level: every mesh, each sector's meshes, and the ones a click or a sun ray can hit.
final class LevelMesh {
    var items: [Item] = []
    var bySector: [String: [Item]] = [:]
    var colliders: [Item] = []
}

/// Build the level. `materials` maps a material key to a Material. `keyOf(sectorId, mat, surface)` picks the
/// key for a sector's family `mat` ("steel", "concrete", ..., "window") on a surface ("floor", "ceil" or
/// "wall"); by default the key is the family itself. Each item records sector, mat, surface and key.
/// Window openings are two thin sill sectors, so each opening yields two window walls; only one pane (the
/// first per sill sector) is kept, the rest of the opening is left open. `skipWall(quad)` drops walls (the
/// solid lower walls under the open walkway); `extraQuads` adds walls in wallQuads' format (the skirts below
/// the slime's rim), merged into their sector's wall mesh.
func buildLevelMesh(_ level: Level, _ materials: [String: Material], tile: Double = LEVEL_TILE,
                    keyOf: (String, String, String) -> String = { _, mat, _ in mat },
                    skipWall: (WallQuad) -> Bool = { _ in false }, extraQuads: [WallQuad] = []) -> LevelMesh {
    let out = LevelMesh()
    func add(_ sector: String, _ mat: String, _ surface: String, _ geo: MeshData, _ collider: Bool) {
        let key = mat == "window" ? mat : keyOf(sector, mat, surface)
        guard let m = materials[key] else { fatalError("Hangar: levelmesh: no material for \"\(key)\"") }
        if geo.indices.isEmpty { return }
        let item = Item(geo, m, name: "\(sector).\(surface)", keep: true)
        item.sector = sector; item.mat = mat; item.surface = surface; item.key = key
        out.items.append(item)
        out.bySector[sector, default: []].append(item)
        if collider { out.colliders.append(item) }
    }
    for s in level.sectors {
        guard let tag = s.matTag else { fatalError("Hangar: levelmesh: sector \"\(s.id)\" has no mat: tag") }
        let mat = String(tag.dropFirst(4))
        add(s.id, mat, "floor", flatGeometry(s.poly, s.floor, true, tile), true)
        if !s.has("sky") { add(s.id, mat, "ceil", flatGeometry(s.poly, s.ceil, false, tile), false) }
    }
    var order: [String] = []
    var bySectorMat: [String: [WallQuad]] = [:]
    var panes = Set<String>()
    for q in wallQuads(level, tile).filter({ !skipWall($0) }) + extraQuads {
        if q.kind == "window" {
            let back = q.back ?? ""
            if panes.contains(back) { continue } // one pane per opening
            panes.insert(back)
        }
        let k = "\(q.sector)|\(q.mat)"
        if bySectorMat[k] == nil { order.append(k) }
        bySectorMat[k, default: []].append(q)
    }
    for k in order {
        let parts = k.split(separator: "|", maxSplits: 1).map(String.init)
        add(parts[0], parts[1], "wall", quadGeometry(bySectorMat[k]!), parts[1] != "window")
    }
    return out
}
