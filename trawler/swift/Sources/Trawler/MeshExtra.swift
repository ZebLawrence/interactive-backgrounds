import Metal
import simd

// The rest of three.js's geometry that the wheelhouse is built from: shapes with holes, extrusions
// with a bevel, discs, and the helpers materials.js uses to lay UVs out in metres.

// MARK: - Shape (THREE.Shape / THREE.Path)

/// A 2D outline built with moveTo / lineTo / curves, with holes; `points(_:)` flattens it as
/// three's `getPoints(divisions)` does.
struct Shape2D {
    private enum Segment {
        case line(V2, V2)
        case quadratic(V2, V2, V2)
        case cubic(V2, V2, V2, V2)
        case arc(center: V2, radius: V2, start: Float, end: Float, clockwise: Bool)
    }

    private var segments: [Segment] = []
    private var current = V2.zero
    var holes: [Shape2D] = []

    init() {}

    /// A closed polygon through these points.
    init(points: [V2]) {
        guard let first = points.first else { return }
        moveTo(first.x, first.y)
        for p in points.dropFirst() { lineTo(p.x, p.y) }
    }

    mutating func moveTo(_ x: Float, _ y: Float) { current = V2(x, y) }

    mutating func lineTo(_ x: Float, _ y: Float) {
        segments.append(.line(current, V2(x, y)))
        current = V2(x, y)
    }

    mutating func quadraticCurveTo(_ cx: Float, _ cy: Float, _ x: Float, _ y: Float) {
        segments.append(.quadratic(current, V2(cx, cy), V2(x, y)))
        current = V2(x, y)
    }

    mutating func bezierCurveTo(_ c1x: Float, _ c1y: Float, _ c2x: Float, _ c2y: Float, _ x: Float, _ y: Float) {
        segments.append(.cubic(current, V2(c1x, c1y), V2(c2x, c2y), V2(x, y)))
        current = V2(x, y)
    }

    /// `absarc` / `absellipse`: an arc about an absolute centre; joined to the path by a line if it
    /// does not start where the path is.
    mutating func absarc(_ x: Float, _ y: Float, _ radius: Float, _ start: Float, _ end: Float, _ clockwise: Bool = false) {
        absellipse(x, y, radius, radius, start, end, clockwise)
    }

    mutating func absellipse(_ x: Float, _ y: Float, _ rx: Float, _ ry: Float, _ start: Float, _ end: Float, _ clockwise: Bool = false) {
        let seg = Segment.arc(center: V2(x, y), radius: V2(rx, ry), start: start, end: end, clockwise: clockwise)
        if !segments.isEmpty {
            let first = Shape2D.point(seg, 0)
            if first != current { lineTo(first.x, first.y) }
        }
        segments.append(seg)
        current = Shape2D.point(seg, 1)
    }

    private static func point(_ s: Segment, _ t: Float) -> V2 {
        switch s {
        case let .line(a, b):
            return a + (b - a) * t
        case let .quadratic(a, c, b):
            let k = 1 - t
            return a * (k * k) + c * (2 * k * t) + b * (t * t)
        case let .cubic(a, c1, c2, b):
            let k = 1 - t
            return a * (k * k * k) + c1 * (3 * k * k * t) + c2 * (3 * k * t * t) + b * (t * t * t)
        case let .arc(center, radius, start, end, clockwise):
            var delta = end - start
            let same = abs(delta) < Float.ulpOfOne
            while delta < 0 { delta += TAU }
            while delta > TAU { delta -= TAU }
            if delta < Float.ulpOfOne { delta = same ? 0 : TAU }
            if clockwise && !same { delta = delta == TAU ? -TAU : delta - TAU }
            let a = start + t * delta
            return V2(center.x + radius.x * cos(a), center.y + radius.y * sin(a))
        }
    }

    /// The outline as points: `divisions` per curve, twice that per arc, the ends of each line.
    func points(_ divisions: Int = 12) -> [V2] {
        var out: [V2] = []
        for s in segments {
            let resolution: Int
            switch s {
            case .line: resolution = 1
            case .arc: resolution = divisions * 2
            default: resolution = divisions
            }
            for i in 0...resolution {
                let p = Shape2D.point(s, Float(i) / Float(resolution))
                if let last = out.last, last == p { continue }
                out.append(p)
            }
        }
        return out
    }
}

// MARK: - Triangulation

enum Triangulate {
    static func area(_ c: [V2]) -> Float {
        var a: Float = 0
        var p = c.count - 1
        for q in c.indices {
            a += c[p].x * c[q].y - c[q].x * c[p].y
            p = q
        }
        return a * 0.5
    }

    /// three's `ShapeUtils.isClockWise`.
    static func isClockwise(_ c: [V2]) -> Bool { area(c) < 0 }

    private static func cross(_ a: V2, _ b: V2, _ c: V2) -> Float { (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x) }

    private static func inTriangle(_ p: V2, _ a: V2, _ b: V2, _ c: V2) -> Bool {
        cross(a, b, p) >= 0 && cross(b, c, p) >= 0 && cross(c, a, p) >= 0
    }

    /// Triangles (counter-clockwise, y up) over a contour with holes, as indices into the contour's
    /// points followed by each hole's: what `ShapeUtils.triangulateShape` returns. Ear clipping,
    /// with each hole bridged to the outline first.
    static func shape(_ contour: [V2], _ holes: [[V2]]) -> [[Int]] {
        var pts = contour
        // The working ring, as indices into `pts`, counter-clockwise.
        var ring = Array(contour.indices)
        if area(contour) < 0 { ring.reverse() }
        var holeRings: [[Int]] = []
        for h in holes {
            let base = pts.count
            pts += h
            var r = Array(base..<(base + h.count))
            if area(h) > 0 { r.reverse() } // holes run clockwise
            holeRings.append(r)
        }
        // Bridge the holes, rightmost first.
        holeRings.sort { a, b in (a.map { pts[$0].x }.max() ?? 0) > (b.map { pts[$0].x }.max() ?? 0) }
        for h in holeRings where !h.isEmpty {
            let mi = h.indices.max { pts[h[$0]].x < pts[h[$1]].x }!
            let m = pts[h[mi]]
            // The nearest point of the outline on the ray from m toward +x.
            var bestX = Float.infinity
            var bestEdge = -1
            for i in ring.indices {
                let a = pts[ring[i]], b = pts[ring[(i + 1) % ring.count]]
                if (a.y > m.y) == (b.y > m.y) { continue }
                let x = a.x + (m.y - a.y) / (b.y - a.y) * (b.x - a.x)
                if x >= m.x && x < bestX { bestX = x; bestEdge = i }
            }
            guard bestEdge >= 0 else { continue }
            let ia = bestEdge, ib = (bestEdge + 1) % ring.count
            var pick = pts[ring[ia]].x > pts[ring[ib]].x ? ia : ib
            // Any outline vertex inside the triangle (m, hit, pick) hides `pick`; take the one that
            // makes the smallest angle with the ray instead.
            let hit = V2(bestX, m.y), p = pts[ring[pick]]
            var bestTan = Float.infinity
            for i in ring.indices where i != pick {
                let v = pts[ring[i]]
                if v.x < m.x { continue }
                let inside = m.y < p.y ? inTriangle(v, m, hit, p) : inTriangle(v, m, p, hit)
                if inside && v != p {
                    let t = abs(v.y - m.y) / max(v.x - m.x, 1e-12)
                    if t < bestTan { bestTan = t; pick = i }
                }
            }
            // Splice: ... pick, hole from m round to m, pick ...
            var spliced = Array(ring[0...pick])
            for k in 0...h.count { spliced.append(h[(mi + k) % h.count]) }
            spliced.append(ring[pick])
            if pick + 1 < ring.count { spliced += ring[(pick + 1)...] }
            ring = spliced
        }

        // Clip ears.
        var tris: [[Int]] = []
        var guardCount = ring.count * ring.count + 16
        var i = 0
        while ring.count > 3 && guardCount > 0 {
            guardCount -= 1
            let n = ring.count
            let i0 = ring[(i + n - 1) % n], i1 = ring[i % n], i2 = ring[(i + 1) % n]
            let a = pts[i0], b = pts[i1], c = pts[i2]
            var ear = cross(a, b, c) > 0
            if ear {
                for k in ring where k != i0 && k != i1 && k != i2 {
                    let p = pts[k]
                    if p == a || p == b || p == c { continue }
                    if inTriangle(p, a, b, c) { ear = false; break }
                }
            } else if cross(a, b, c) == 0 && (a == c || a == b || b == c) {
                // A degenerate spike left by a bridge: drop it.
                ring.remove(at: i % n)
                i = 0
                continue
            }
            if ear {
                tris.append([i0, i1, i2])
                ring.remove(at: i % n)
                i = max(i - 1, 0)
                guardCount = ring.count * ring.count + 16
            } else {
                i += 1
                if i >= ring.count { i = 0 }
            }
        }
        if ring.count == 3 { tris.append([ring[0], ring[1], ring[2]]) }
        return tris
    }
}

// MARK: - Geometry

extension Geometry {
    /// `CircleGeometry`: a disc in the xy plane facing +z.
    static func circle(radius r: Float, segments: Int = 32, thetaStart: Float = 0, thetaLength: Float = TAU) -> MeshData {
        var m = MeshData()
        m.positions.append(.zero)
        m.normals.append(V3(0, 0, 1))
        m.uvs.append(V2(0.5, 0.5))
        for s in 0...segments {
            let a = thetaStart + Float(s) / Float(segments) * thetaLength
            let p = V3(r * cos(a), r * sin(a), 0)
            m.positions.append(p)
            m.normals.append(V3(0, 0, 1))
            m.uvs.append(V2((p.x / r + 1) / 2, (p.y / r + 1) / 2))
        }
        for i in 1...UInt32(segments) { m.indices += [i, i + 1, 0] }
        return m
    }

    /// `CylinderGeometry` with all its arguments: height segments, open ends, a partial sweep.
    static func cylinder(top rt: Float, bottom rb: Float, height h: Float, radialSegments n: Int, heightSegments hs: Int,
                         openEnded: Bool = false, thetaStart: Float = 0, thetaLength: Float = TAU) -> MeshData {
        var m = MeshData()
        let half = h / 2, slope = (rb - rt) / h
        var grid: [[UInt32]] = []
        for y in 0...hs {
            let v = Float(y) / Float(hs)
            let r = v * (rb - rt) + rt
            var row: [UInt32] = []
            for x in 0...n {
                let u = Float(x) / Float(n), theta = u * thetaLength + thetaStart
                m.positions.append(V3(r * sin(theta), -v * h + half, r * cos(theta)))
                m.normals.append(V3(sin(theta), slope, cos(theta)).normalized)
                m.uvs.append(V2(u, 1 - v))
                row.append(UInt32(m.positions.count - 1))
            }
            grid.append(row)
        }
        for x in 0..<n {
            for y in 0..<hs {
                let a = grid[y][x], b = grid[y + 1][x], c = grid[y + 1][x + 1], d = grid[y][x + 1]
                m.indices += [a, b, d, b, c, d]
            }
        }
        if !openEnded {
            for top in [true, false] {
                let sign: Float = top ? 1 : -1, r = top ? rt : rb
                if r <= 0 { continue }
                let centreStart = UInt32(m.positions.count)
                for _ in 1...n {
                    m.positions.append(V3(0, half * sign, 0))
                    m.normals.append(V3(0, sign, 0))
                    m.uvs.append(V2(0.5, 0.5))
                }
                let centreEnd = UInt32(m.positions.count)
                for x in 0...n {
                    let theta = Float(x) / Float(n) * thetaLength + thetaStart
                    m.positions.append(V3(r * sin(theta), half * sign, r * cos(theta)))
                    m.normals.append(V3(0, sign, 0))
                    m.uvs.append(V2(cos(theta) * 0.5 + 0.5, sin(theta) * 0.5 * sign + 0.5))
                }
                for x in 0..<UInt32(n) {
                    let c = centreStart + x, i = centreEnd + x
                    m.indices += top ? [i, i + 1, c] : [i + 1, i, c]
                }
            }
        }
        return m
    }

    /// `SphereGeometry` with a partial sweep (phi round the y axis, theta down from the pole).
    static func sphere(radius r: Float, widthSegments ws: Int, heightSegments hs: Int, phiStart: Float, phiLength: Float,
                       thetaStart: Float = 0, thetaLength: Float = .pi) -> MeshData {
        var m = MeshData()
        var grid: [[UInt32]] = []
        let thetaEnd = min(thetaStart + thetaLength, .pi)
        for iy in 0...hs {
            let v = Float(iy) / Float(hs)
            var row: [UInt32] = []
            for ix in 0...ws {
                let u = Float(ix) / Float(ws)
                let phi = phiStart + u * phiLength, theta = thetaStart + v * thetaLength
                let p = V3(-r * cos(phi) * sin(theta), r * cos(theta), r * sin(phi) * sin(theta))
                m.positions.append(p)
                m.normals.append(p.normalized)
                m.uvs.append(V2(u, 1 - v))
                row.append(UInt32(m.positions.count - 1))
            }
            grid.append(row)
        }
        for iy in 0..<hs {
            for ix in 0..<ws {
                let a = grid[iy][ix + 1], b = grid[iy][ix], c = grid[iy + 1][ix], d = grid[iy + 1][ix + 1]
                if iy != 0 || thetaStart > 0 { m.indices += [a, b, d] }
                if iy != hs - 1 || thetaEnd < .pi { m.indices += [b, c, d] }
            }
        }
        return m
    }

    /// `TorusGeometry` over part of a turn.
    static func torus(radius: Float, tube: Float, radialSegments: Int, tubularSegments: Int, arc: Float) -> MeshData {
        var m = MeshData()
        for j in 0...radialSegments {
            for i in 0...tubularSegments {
                let u = Float(i) / Float(tubularSegments) * arc
                let v = Float(j) / Float(radialSegments) * TAU
                let p = V3((radius + tube * cos(v)) * cos(u), (radius + tube * cos(v)) * sin(u), tube * sin(v))
                m.positions.append(p)
                m.normals.append((p - V3(radius * cos(u), radius * sin(u), 0)).normalized)
                m.uvs.append(V2(Float(i) / Float(tubularSegments), Float(j) / Float(radialSegments)))
            }
        }
        let row = UInt32(tubularSegments + 1)
        for j in 1...UInt32(radialSegments) {
            for i in 1...UInt32(tubularSegments) {
                let a = row * j + i - 1, b = row * (j - 1) + i - 1, c = row * (j - 1) + i, d = row * j + i
                m.indices += [a, b, d, b, c, d]
            }
        }
        return m
    }

    /// `ShapeGeometry`: the shape as a flat face in the xy plane facing +z; UVs are x and y.
    static func shape(_ shape: Shape2D, curveSegments: Int = 12) -> MeshData {
        var contour = dedupe(shape.points(curveSegments))
        if !Triangulate.isClockwise(contour) { contour.reverse() }
        var holes = shape.holes.map { dedupe($0.points(curveSegments)) }
        for i in holes.indices where Triangulate.isClockwise(holes[i]) { holes[i].reverse() }
        let faces = Triangulate.shape(contour, holes)
        var m = MeshData()
        for p in contour + holes.flatMap({ $0 }) {
            m.positions.append(V3(p.x, p.y, 0))
            m.normals.append(V3(0, 0, 1))
            m.uvs.append(p)
        }
        for f in faces { m.indices += f.map { UInt32($0) } }
        return m
    }

    private static func dedupe(_ pts: [V2]) -> [V2] {
        var p = pts
        if p.count > 2, p.first == p.last { p.removeLast() }
        return p
    }

    /// `ExtrudeGeometry`: the shape pulled from z = 0 to `depth`, with three's bevel (which stands
    /// outside both ends and outside the outline). Flat shaded, as three's is (it is not indexed).
    static func extrude(_ shape: Shape2D, depth: Float, bevelEnabled: Bool = true, bevelThickness: Float = 0.2, bevelSize: Float? = nil,
                        bevelOffset: Float = 0, bevelSegments: Int = 3, curveSegments: Int = 12, steps: Int = 1) -> MeshData {
        let bevelThickness = bevelEnabled ? bevelThickness : 0
        let bevelSize = bevelEnabled ? (bevelSize ?? bevelThickness - 0.1) : 0
        let bevelOffset = bevelEnabled ? bevelOffset : 0
        let bevelSegments = bevelEnabled ? bevelSegments : 0

        var contour = dedupe(shape.points(curveSegments))
        var holes = shape.holes.map { dedupe($0.points(curveSegments)) }
        if !Triangulate.isClockwise(contour) {
            contour.reverse()
            for i in holes.indices where Triangulate.isClockwise(holes[i]) { holes[i].reverse() }
        }
        let faces = Triangulate.shape(contour, holes)
        let vertices = contour + holes.flatMap { $0 }
        let vlen = vertices.count

        func bevelVec(_ pt: V2, _ prev: V2, _ next: V2) -> V2 {
            let eps = Float.ulpOfOne
            var tx: Float, ty: Float, shrink: Float
            let px = pt.x - prev.x, py = pt.y - prev.y
            let nx = next.x - pt.x, ny = next.y - pt.y
            let plen2 = px * px + py * py
            let collinear = px * ny - py * nx
            if abs(collinear) > eps {
                let plen = plen2.squareRoot()
                let nlen = (nx * nx + ny * ny).squareRoot()
                let psx = prev.x - py / plen, psy = prev.y + px / plen
                let nsx = next.x - ny / nlen, nsy = next.y + nx / nlen
                let sf = ((nsx - psx) * ny - (nsy - psy) * nx) / (px * ny - py * nx)
                tx = psx + px * sf - pt.x
                ty = psy + py * sf - pt.y
                let tl2 = tx * tx + ty * ty
                if tl2 <= 2 { return V2(tx, ty) }
                shrink = (tl2 / 2).squareRoot()
            } else {
                var same = false
                if px > eps {
                    if nx > eps { same = true }
                } else if px < -eps {
                    if nx < -eps { same = true }
                } else if (py > 0) == (ny > 0) && (py < 0) == (ny < 0) {
                    same = true
                }
                if same {
                    tx = -py; ty = px
                    shrink = plen2.squareRoot()
                } else {
                    tx = px; ty = py
                    shrink = (plen2 / 2).squareRoot()
                }
            }
            return V2(tx / shrink, ty / shrink)
        }

        func movements(_ c: [V2]) -> [V2] {
            let n = c.count
            return (0..<n).map { bevelVec(c[$0], c[($0 + n - 1) % n], c[($0 + 1) % n]) }
        }
        let moves = movements(contour) + holes.flatMap { movements($0) }

        // The layers of placed vertices, back bevel first.
        var placed: [V3] = []
        for b in 0..<bevelSegments {
            let t = Float(b) / Float(bevelSegments)
            let z = bevelThickness * cos(t * .pi / 2)
            let bs = bevelSize * sin(t * .pi / 2) + bevelOffset
            for i in 0..<vlen { let p = vertices[i] + moves[i] * bs; placed.append(V3(p.x, p.y, -z)) }
        }
        let bs = bevelSize + bevelOffset
        for i in 0..<vlen {
            let p = bevelEnabled ? vertices[i] + moves[i] * bs : vertices[i]
            placed.append(V3(p.x, p.y, 0))
        }
        for s in 1...steps {
            for i in 0..<vlen {
                let p = bevelEnabled ? vertices[i] + moves[i] * bs : vertices[i]
                placed.append(V3(p.x, p.y, depth / Float(steps) * Float(s)))
            }
        }
        for b in stride(from: bevelSegments - 1, through: 0, by: -1) {
            let t = Float(b) / Float(bevelSegments)
            let z = bevelThickness * cos(t * .pi / 2)
            let bs = bevelSize * sin(t * .pi / 2) + bevelOffset
            for i in 0..<vlen { let p = vertices[i] + moves[i] * bs; placed.append(V3(p.x, p.y, depth + z)) }
        }

        var m = MeshData()
        func push(_ i: Int, _ uv: V2) {
            m.positions.append(placed[i])
            m.uvs.append(uv)
            m.indices.append(UInt32(m.positions.count - 1))
        }
        func f3(_ a: Int, _ b: Int, _ c: Int) {
            for i in [a, b, c] { push(i, V2(placed[i].x, placed[i].y)) }
        }
        func f4(_ a: Int, _ b: Int, _ c: Int, _ d: Int) {
            let pa = placed[a], pb = placed[b], pc = placed[c], pd = placed[d]
            let uv: [V2] = abs(pa.y - pb.y) < abs(pa.x - pb.x)
                ? [V2(pa.x, 1 - pa.z), V2(pb.x, 1 - pb.z), V2(pc.x, 1 - pc.z), V2(pd.x, 1 - pd.z)]
                : [V2(pa.y, 1 - pa.z), V2(pb.y, 1 - pb.z), V2(pc.y, 1 - pc.z), V2(pd.y, 1 - pd.z)]
            push(a, uv[0]); push(b, uv[1]); push(d, uv[3])
            push(b, uv[1]); push(c, uv[2]); push(d, uv[3])
        }
        // Lids.
        let topOffset = vlen * (steps + bevelSegments * 2)
        for f in faces { f3(f[2], f[1], f[0]) }
        for f in faces { f3(f[0] + topOffset, f[1] + topOffset, f[2] + topOffset) }
        // Walls.
        func sidewalls(_ count: Int, _ layerOffset: Int) {
            var i = count - 1
            while i >= 0 {
                let j = i
                let k = i - 1 < 0 ? count - 1 : i - 1
                for s in 0..<(steps + bevelSegments * 2) {
                    let s1 = vlen * s, s2 = vlen * (s + 1)
                    f4(layerOffset + j + s1, layerOffset + k + s1, layerOffset + k + s2, layerOffset + j + s2)
                }
                i -= 1
            }
        }
        var layerOffset = 0
        sidewalls(contour.count, layerOffset)
        layerOffset += contour.count
        for h in holes {
            sidewalls(h.count, layerOffset)
            layerOffset += h.count
        }
        m.computeFlatNormals()
        return m
    }
}

// MARK: - MeshData helpers (BufferGeometry's)

extension MeshData {
    /// Face normals for a mesh whose triangles share no vertices (three's computeVertexNormals on a
    /// non-indexed geometry).
    mutating func computeFlatNormals() {
        normals = [V3](repeating: V3(0, 0, 1), count: positions.count)
        for t in stride(from: 0, to: indices.count, by: 3) {
            let a = Int(indices[t]), b = Int(indices[t + 1]), c = Int(indices[t + 2])
            let n = (positions[c] - positions[b]).cross(positions[a] - positions[b]).normalized
            normals[a] = n; normals[b] = n; normals[c] = n
        }
    }

    /// The same mesh with every triangle its own three vertices (`toNonIndexed`).
    func nonIndexed() -> MeshData {
        var m = MeshData()
        for i in indices {
            let k = Int(i)
            m.positions.append(positions[k])
            m.normals.append(k < normals.count ? normals[k] : V3(0, 1, 0))
            m.uvs.append(k < uvs.count ? uvs[k] : .zero)
            m.indices.append(UInt32(m.positions.count - 1))
        }
        return m
    }

    func rotatedX(_ a: Float) -> MeshData { transformed(simd_float4x4(rotationX: a)) }
    func rotatedY(_ a: Float) -> MeshData { transformed(simd_float4x4(rotationY: a)) }
    func rotatedZ(_ a: Float) -> MeshData { transformed(simd_float4x4(rotationZ: a)) }
    func scaled(_ x: Float, _ y: Float, _ z: Float) -> MeshData { transformed(simd_float4x4(scale: V3(x, y, z))) }
    func translated(_ x: Float, _ y: Float, _ z: Float) -> MeshData { translated(V3(x, y, z)) }

    /// The bounding box.
    var bounds: (min: V3, max: V3) {
        var lo = V3(repeating: .infinity), hi = V3(repeating: -.infinity)
        for p in positions { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        return (lo, hi)
    }

    /// Flip the winding and the normals (a face seen from the other side).
    func flipped() -> MeshData {
        var m = self
        for t in stride(from: 0, to: m.indices.count, by: 3) { m.indices.swapAt(t + 1, t + 2) }
        m.normals = normals.map { -$0 }
        return m
    }
}
