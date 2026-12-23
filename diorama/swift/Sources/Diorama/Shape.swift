import Foundation
import simd

/// three.js's `Path`: an outline in the xy plane made of lines, curves and arcs.
final class Path2 {
    private enum Segment {
        case line(V2, V2)
        case quad(V2, V2, V2)
        case cubic(V2, V2, V2, V2)
        case arc(centre: V2, radius: V2, start: Float, end: Float, clockwise: Bool)
    }
    private var segments: [Segment] = []
    private(set) var current = V2.zero

    init() {}

    /// A closed polygon through `points`.
    convenience init(points: [V2]) {
        self.init()
        guard let first = points.first else { return }
        moveTo(first.x, first.y)
        for p in points.dropFirst() { lineTo(p.x, p.y) }
    }

    @discardableResult func moveTo(_ x: Float, _ y: Float) -> Self { current = V2(x, y); return self }

    @discardableResult func lineTo(_ x: Float, _ y: Float) -> Self {
        segments.append(.line(current, V2(x, y))); current = V2(x, y); return self
    }

    @discardableResult func quadraticCurveTo(_ cx: Float, _ cy: Float, _ x: Float, _ y: Float) -> Self {
        segments.append(.quad(current, V2(cx, cy), V2(x, y))); current = V2(x, y); return self
    }

    @discardableResult func bezierCurveTo(_ c1x: Float, _ c1y: Float, _ c2x: Float, _ c2y: Float, _ x: Float, _ y: Float) -> Self {
        segments.append(.cubic(current, V2(c1x, c1y), V2(c2x, c2y), V2(x, y))); current = V2(x, y); return self
    }

    /// `absarc(x, y, radius, start, end, clockwise)`.
    @discardableResult func absarc(_ x: Float, _ y: Float, _ r: Float, _ start: Float, _ end: Float, _ clockwise: Bool = false) -> Self {
        absellipse(x, y, r, r, start, end, clockwise)
    }

    @discardableResult func absellipse(_ x: Float, _ y: Float, _ rx: Float, _ ry: Float, _ start: Float, _ end: Float, _ clockwise: Bool = false) -> Self {
        let seg = Segment.arc(centre: V2(x, y), radius: V2(rx, ry), start: start, end: end, clockwise: clockwise)
        let first = Path2.point(seg, 0)
        if !segments.isEmpty, simd_distance(first, current) > 1e-9 { segments.append(.line(current, first)) }
        segments.append(seg)
        current = Path2.point(seg, 1)
        return self
    }

    private static func point(_ s: Segment, _ t: Float) -> V2 {
        switch s {
        case let .line(a, b): return a + (b - a) * t
        case let .quad(a, c, b):
            let k = 1 - t
            return a * (k * k) + c * (2 * k * t) + b * (t * t)
        case let .cubic(a, c1, c2, b):
            let k = 1 - t
            return a * (k * k * k) + c1 * (3 * k * k * t) + c2 * (3 * k * t * t) + b * (t * t * t)
        case let .arc(centre, radius, start, end, clockwise):
            // three.js's EllipseCurve.getPoint.
            var delta = end - start
            let same = abs(delta) < Float.ulpOfOne
            while delta < 0 { delta += TAU }
            while delta > TAU { delta -= TAU }
            if delta < Float.ulpOfOne { delta = same ? 0 : TAU }
            if clockwise && !same { delta = delta == TAU ? -TAU : delta - TAU }
            let a = start + t * delta
            return V2(centre.x + radius.x * cos(a), centre.y + radius.y * sin(a))
        }
    }

    /// `Path.getPoints(divisions)`: lines as their ends, curves in `divisions` steps, arcs in twice that; closed.
    func points(_ divisions: Int = 12) -> [V2] {
        var out: [V2] = []
        for s in segments {
            let n: Int
            switch s {
            case .line: n = 1
            case .arc: n = divisions * 2
            default: n = divisions
            }
            for i in 0...n {
                let p = Path2.point(s, Float(i) / Float(n))
                if let last = out.last, last == p { continue }
                out.append(p)
            }
        }
        if out.count > 1, let first = out.first, out.last == first { out.removeLast() }
        return out
    }
}

/// three.js's `Shape`: an outline with holes.
final class Shape2 {
    let outline: Path2
    var holes: [Path2] = []

    init() { outline = Path2() }
    init(_ outline: Path2) { self.outline = outline }
    convenience init(points: [V2]) { self.init(Path2(points: points)) }

    @discardableResult func moveTo(_ x: Float, _ y: Float) -> Self { outline.moveTo(x, y); return self }
    @discardableResult func lineTo(_ x: Float, _ y: Float) -> Self { outline.lineTo(x, y); return self }
    @discardableResult func quadraticCurveTo(_ cx: Float, _ cy: Float, _ x: Float, _ y: Float) -> Self { outline.quadraticCurveTo(cx, cy, x, y); return self }
    @discardableResult func bezierCurveTo(_ a: Float, _ b: Float, _ c: Float, _ d: Float, _ x: Float, _ y: Float) -> Self { outline.bezierCurveTo(a, b, c, d, x, y); return self }
    @discardableResult func absarc(_ x: Float, _ y: Float, _ r: Float, _ s: Float, _ e: Float, _ cw: Bool = false) -> Self { outline.absarc(x, y, r, s, e, cw); return self }
}

/// Triangulating outlines: a port of earcut (mapbox/earcut 2.2, ISC licence), which three.js uses for its
/// ShapeGeometry and ExtrudeGeometry, without its z-order hashing (the outlines here are small). The painted
/// pieces lean on how it copes with outlines that are not quite proper: doubled points, straight runs, edges
/// that double back and curves that cross themselves a little, so it is the same algorithm, pass for pass.
enum Triangulate {
    static func area(_ p: [V2]) -> Float {
        var a: Float = 0
        var j = p.count - 1
        for i in p.indices { a += (p[j].x + p[i].x) * (p[j].y - p[i].y); j = i }
        return -a / 2
    }

    private final class N {
        let i: Int, x: Double, y: Double
        var prev: N!, next: N!
        var steiner = false
        init(_ i: Int, _ x: Double, _ y: Double) { self.i = i; self.x = x; self.y = y }
    }

    /// Triangles (counter-clockwise, as indices into outline + holes laid end to end) filling `outline` less `holes`.
    static func shape(_ outline: [V2], holes: [[V2]] = []) -> [UInt32] {
        var pts = outline
        var starts: [Int] = []
        for h in holes { starts.append(pts.count); pts += h }
        var all: [N] = []
        var out: [Int] = []

        func insert(_ i: Int, _ last: N?) -> N {
            let p = N(i, Double(pts[i].x), Double(pts[i].y))
            all.append(p)
            if let last { p.next = last.next; p.prev = last; last.next.prev = p; last.next = p } else { p.prev = p; p.next = p }
            return p
        }
        func remove(_ p: N) { p.next.prev = p.prev; p.prev.next = p.next }
        func equals(_ a: N, _ b: N) -> Bool { a.x == b.x && a.y == b.y }
        func ar(_ p: N, _ q: N, _ r: N) -> Double { (q.y - p.y) * (r.x - q.x) - (q.x - p.x) * (r.y - q.y) }
        func signedArea(_ start: Int, _ end: Int) -> Double {
            var sum = 0.0, j = end - 1
            for i in start..<end { sum += Double(pts[j].x - pts[i].x) * Double(pts[i].y + pts[j].y); j = i }
            return sum
        }
        func linkedList(_ start: Int, _ end: Int, _ clockwise: Bool) -> N? {
            var last: N?
            if clockwise == (signedArea(start, end) > 0) { for i in start..<end { last = insert(i, last) } }
            else { for i in stride(from: end - 1, through: start, by: -1) { last = insert(i, last) } }
            if let l = last, equals(l, l.next) { remove(l); last = l.next }
            return last
        }
        func filterPoints(_ start: N?, _ endIn: N? = nil) -> N? {
            guard let start else { return nil }
            var end: N = endIn ?? start
            var p: N = start
            var again = false
            repeat {
                again = false
                if !p.steiner && (equals(p, p.next) || ar(p.prev, p, p.next) == 0) {
                    remove(p)
                    p = p.prev; end = p
                    if p === p.next { break }
                    again = true
                } else { p = p.next }
            } while again || p !== end
            return end
        }
        func pointInTriangle(_ ax: Double, _ ay: Double, _ bx: Double, _ by: Double, _ cx: Double, _ cy: Double, _ px: Double, _ py: Double) -> Bool {
            let e0 = (cx - px) * (ay - py) >= (ax - px) * (cy - py)
            let e1 = (ax - px) * (by - py) >= (bx - px) * (ay - py)
            let e2 = (bx - px) * (cy - py) >= (cx - px) * (by - py)
            return e0 && e1 && e2
        }
        func isEar(_ ear: N) -> Bool {
            let a: N = ear.prev, b = ear, c: N = ear.next
            if ar(a, b, c) >= 0 { return false } // reflex, can't be an ear
            var p: N = c.next
            while p !== a {
                if pointInTriangle(a.x, a.y, b.x, b.y, c.x, c.y, p.x, p.y) && ar(p.prev, p, p.next) >= 0 { return false }
                p = p.next
            }
            return true
        }
        func sign(_ v: Double) -> Int { v > 0 ? 1 : v < 0 ? -1 : 0 }
        func onSegment(_ p: N, _ q: N, _ r: N) -> Bool { q.x <= max(p.x, r.x) && q.x >= min(p.x, r.x) && q.y <= max(p.y, r.y) && q.y >= min(p.y, r.y) }
        func intersects(_ p1: N, _ q1: N, _ p2: N, _ q2: N) -> Bool {
            let o1 = sign(ar(p1, q1, p2)), o2 = sign(ar(p1, q1, q2)), o3 = sign(ar(p2, q2, p1)), o4 = sign(ar(p2, q2, q1))
            if o1 != o2 && o3 != o4 { return true }
            if o1 == 0 && onSegment(p1, p2, q1) { return true }
            if o2 == 0 && onSegment(p1, q2, q1) { return true }
            if o3 == 0 && onSegment(p2, p1, q2) { return true }
            if o4 == 0 && onSegment(p2, q1, q2) { return true }
            return false
        }
        func locallyInside(_ a: N, _ b: N) -> Bool {
            if ar(a.prev, a, a.next) < 0 { return ar(a, b, a.next) >= 0 && ar(a, a.prev, b) >= 0 }
            return ar(a, b, a.prev) < 0 || ar(a, a.next, b) < 0
        }
        func middleInside(_ a: N, _ b: N) -> Bool {
            var p: N = a
            var inside = false
            let px = (a.x + b.x) / 2, py = (a.y + b.y) / 2
            repeat {
                let n: N = p.next
                if (p.y > py) != (n.y > py) && n.y != p.y {
                    let x = (n.x - p.x) * (py - p.y) / (n.y - p.y) + p.x
                    if px < x { inside.toggle() }
                }
                p = n
            } while p !== a
            return inside
        }
        func intersectsPolygon(_ a: N, _ b: N) -> Bool {
            var p: N = a
            repeat {
                let n: N = p.next
                if p.i != a.i && n.i != a.i && p.i != b.i && n.i != b.i && intersects(p, n, a, b) { return true }
                p = n
            } while p !== a
            return false
        }
        func isValidDiagonal(_ a: N, _ b: N) -> Bool {
            if a.next.i == b.i || a.prev.i == b.i || intersectsPolygon(a, b) { return false }
            let flat = ar(a.prev, a, b.prev) != 0 || ar(a, b.prev, b) != 0
            let proper = locallyInside(a, b) && locallyInside(b, a) && middleInside(a, b) && flat
            return proper || (equals(a, b) && ar(a.prev, a, a.next) > 0 && ar(b.prev, b, b.next) > 0)
        }
        func splitPolygon(_ a: N, _ b: N) -> N {
            let a2 = N(a.i, a.x, a.y), b2 = N(b.i, b.x, b.y)
            all.append(a2); all.append(b2)
            let an: N = a.next, bp: N = b.prev
            a.next = b; b.prev = a
            a2.next = an; an.prev = a2
            b2.next = a2; a2.prev = b2
            bp.next = b2; b2.prev = bp
            return b2
        }
        func cureLocalIntersections(_ startIn: N) -> N? {
            var start = startIn
            var p: N = start
            repeat {
                let a: N = p.prev, b: N = p.next.next
                if !equals(a, b) && intersects(a, p, p.next, b) && locallyInside(a, b) && locallyInside(b, a) {
                    out += [a.i, p.i, b.i]
                    remove(p); remove(p.next)
                    p = b; start = b
                }
                p = p.next
            } while p !== start
            return filterPoints(p)
        }
        var splitEarcut: (N) -> Void = { _ in }
        func earcutLinked(_ earIn: N?, _ pass: Int) {
            guard var ear = earIn else { return }
            var stop = ear
            while ear.prev !== ear.next {
                let prev: N = ear.prev, next: N = ear.next
                if isEar(ear) {
                    out += [prev.i, ear.i, next.i]
                    remove(ear)
                    ear = next.next; stop = next.next
                    continue
                }
                ear = next
                if ear === stop {
                    // No ear left: tidy the ring and try again, then cut out small self-intersections, then split it in two.
                    if pass == 0 { earcutLinked(filterPoints(ear), 1) }
                    else if pass == 1 { if let tidy = filterPoints(ear), let cured = cureLocalIntersections(tidy) { earcutLinked(cured, 2) } }
                    else if pass == 2 { splitEarcut(ear) }
                    break
                }
            }
        }
        splitEarcut = { start in
            var a: N = start
            repeat {
                var b: N = a.next.next
                while b !== a.prev {
                    if a.i != b.i && isValidDiagonal(a, b) {
                        let c = splitPolygon(a, b)
                        let a1 = filterPoints(a, a.next), c1 = filterPoints(c, c.next)
                        earcutLinked(a1, 0)
                        earcutLinked(c1, 0)
                        return
                    }
                    b = b.next
                }
                a = a.next
            } while a !== start
        }
        func sectorContainsSector(_ m: N, _ p: N) -> Bool { ar(m.prev, m, p.prev) < 0 && ar(p.next, m, m.next) < 0 }
        func findHoleBridge(_ hole: N, _ outer: N) -> N? {
            var p: N = outer
            let hx = hole.x, hy = hole.y
            var qx = -Double.infinity
            var m: N?
            repeat {
                let n: N = p.next
                if hy <= p.y && hy >= n.y && n.y != p.y {
                    let x = p.x + (hy - p.y) * (n.x - p.x) / (n.y - p.y)
                    if x <= hx && x > qx {
                        qx = x
                        m = p.x < n.x ? p : n
                        if x == hx { return m } // the hole touches the outline's edge
                    }
                }
                p = n
            } while p !== outer
            guard var best = m else { return nil }
            // A point of the outline inside the triangle (hole point, hit point, that end of the edge) would block
            // the bridge: take the one at the smallest angle to the ray instead.
            let stop = best, mx = best.x, my = best.y
            var tanMin = Double.infinity
            p = best
            repeat {
                if hx >= p.x && p.x >= mx && hx != p.x && pointInTriangle(hy < my ? hx : qx, hy, mx, my, hy < my ? qx : hx, hy, p.x, p.y) {
                    let tan = abs(hy - p.y) / (hx - p.x)
                    let closer = tan < tanMin || (tan == tanMin && (p.x > best.x || (p.x == best.x && sectorContainsSector(best, p))))
                    if locallyInside(p, hole) && closer { best = p; tanMin = tan }
                }
                p = p.next
            } while p !== stop
            return best
        }
        func leftmost(_ start: N) -> N {
            var p = start, l = start
            repeat {
                if p.x < l.x || (p.x == l.x && p.y < l.y) { l = p }
                p = p.next
            } while p !== start
            return l
        }

        var outer = linkedList(0, outline.count, true)
        if let o = outer, o.next !== o.prev {
            if !holes.isEmpty {
                var queue: [N] = []
                for (k, h) in holes.enumerated() {
                    guard let list = linkedList(starts[k], starts[k] + h.count, false) else { continue }
                    if list === list.next { list.steiner = true }
                    queue.append(leftmost(list))
                }
                queue.sort { $0.x < $1.x }
                for hole in queue {
                    guard let o = outer, let bridge = findHoleBridge(hole, o) else { continue }
                    let bridgeReverse = splitPolygon(bridge, hole)
                    _ = filterPoints(bridgeReverse, bridgeReverse.next)
                    outer = filterPoints(bridge, bridge.next)
                }
            }
            earcutLinked(outer, 0)
        }
        splitEarcut = { _ in }
        for n in all { n.prev = nil; n.next = nil } // the ring holds itself; let it go
        // Counter-clockwise, whichever way round the ring was walked.
        var tris: [UInt32] = []
        tris.reserveCapacity(out.count)
        for t in stride(from: 0, to: out.count, by: 3) {
            let a = pts[out[t]], b = pts[out[t + 1]], c = pts[out[t + 2]]
            let cr = Double(b.x - a.x) * Double(c.y - a.y) - Double(b.y - a.y) * Double(c.x - a.x)
            if cr >= 0 { tris += [UInt32(out[t]), UInt32(out[t + 1]), UInt32(out[t + 2])] } else { tris += [UInt32(out[t]), UInt32(out[t + 2]), UInt32(out[t + 1])] }
        }
        return tris
    }
}

extension Geometry {
    /// `ShapeGeometry`: the shape as a flat face in the xy plane, facing +z; uv = position.
    static func shape(_ shape: Shape2, curveSegments: Int = 12) -> MeshData {
        let outline = shape.outline.points(curveSegments), holes = shape.holes.map { $0.points(curveSegments) }
        var m = MeshData()
        for p in outline + holes.flatMap({ $0 }) {
            m.positions.append(V3(p.x, p.y, 0))
            m.normals.append(V3(0, 0, 1))
            m.uvs.append(p)
        }
        m.indices = Triangulate.shape(outline, holes: holes)
        return m
    }

    /// `ExtrudeGeometry`: the shapes pushed `depth` along +z from z = 0, as a triangle soup with flat normals.
    /// A bevel, as in three.js, grows the body outward by `bevelSize` and adds `bevelThickness` to both ends.
    /// uv = (x, y) on the faces, as three's world uv generator has it; the sides get (x or y, z).
    static func extrude(_ shapes: [Shape2], depth: Float, curveSegments: Int = 12, bevelThickness: Float = 0, bevelSize: Float = 0,
                        bevelSegments: Int = 0) -> MeshData {
        var m = MeshData()
        func tri(_ a: V3, _ b: V3, _ c: V3, side: Bool) {
            let n = (b - a).cross(c - a).normalized
            for p in [a, b, c] {
                m.positions.append(p)
                m.normals.append(n)
                m.uvs.append(side ? (abs(n.y) > abs(n.x) ? V2(p.x, p.z) : V2(p.y, p.z)) : V2(p.x, p.y))
                m.indices.append(UInt32(m.positions.count - 1))
            }
        }
        for shape in shapes {
            var outline = shape.outline.points(curveSegments)
            if outline.count < 3 { continue }
            if Triangulate.area(outline) < 0 { outline.reverse() }
            let holes: [[V2]] = shape.holes.map { h in
                let p = h.points(curveSegments)
                return Triangulate.area(p) > 0 ? p.reversed() : p
            }.filter { $0.count >= 3 }
            let rings = [outline] + holes
            // The way each vertex moves for a unit of bevel: out of the material, mitred between its two edges.
            let moves: [[V2]] = rings.map { ring in
                ring.indices.map { i in
                    let p = ring[(i + ring.count - 1) % ring.count], c = ring[i], q = ring[(i + 1) % ring.count]
                    let d1 = simd_normalize(c - p), d2 = simd_normalize(q - c)
                    let n1 = V2(d1.y, -d1.x), n2 = V2(d2.y, -d2.x)
                    let k = 1 + simd_dot(n1, n2)
                    if k > 0.25 { return (n1 + n2) / k }
                    // An edge that doubles back on itself has no outward direction (and normalising nothing is NaN).
                    let sum = n1 + n2
                    return simd_length(sum) > 1e-6 ? simd_normalize(sum) * 2 : .zero
                }
            }
            // Layers from the front bevel to the back one: (z, how far out).
            var layers: [(Float, Float)] = []
            let bevel = bevelSegments > 0 && (bevelThickness > 0 || bevelSize > 0)
            if bevel {
                for b in 0..<bevelSegments {
                    let t = Float(b) / Float(bevelSegments)
                    layers.append((-bevelThickness * cos(t * .pi / 2), bevelSize * sin(t * .pi / 2)))
                }
            }
            layers.append((0, bevel ? bevelSize : 0))
            layers.append((depth, bevel ? bevelSize : 0))
            if bevel {
                for b in stride(from: bevelSegments - 1, through: 0, by: -1) {
                    let t = Float(b) / Float(bevelSegments)
                    layers.append((depth + bevelThickness * cos(t * .pi / 2), bevelSize * sin(t * .pi / 2)))
                }
            }
            func point(_ r: Int, _ i: Int, _ l: Int) -> V3 {
                let p = layers[l].1 == 0 ? rings[r][i] : rings[r][i] + moves[r][i] * layers[l].1
                return V3(p.x, p.y, layers[l].0)
            }
            // The two faces.
            var owner: [(Int, Int)] = []
            for (r, ring) in rings.enumerated() { for i in ring.indices { owner.append((r, i)) } }
            let faces = Triangulate.shape(outline, holes: holes)
            let last = layers.count - 1
            for t in stride(from: 0, to: faces.count, by: 3) {
                let a = owner[Int(faces[t])], b = owner[Int(faces[t + 1])], c = owner[Int(faces[t + 2])]
                tri(point(c.0, c.1, 0), point(b.0, b.1, 0), point(a.0, a.1, 0), side: false)
                tri(point(a.0, a.1, last), point(b.0, b.1, last), point(c.0, c.1, last), side: false)
            }
            // The walls: outward of an anticlockwise outline, into a clockwise hole.
            for (r, ring) in rings.enumerated() {
                for j in ring.indices {
                    let k = (j + ring.count - 1) % ring.count
                    for l in 0..<last {
                        let k0 = point(r, k, l), j0 = point(r, j, l), j1 = point(r, j, l + 1), k1 = point(r, k, l + 1)
                        tri(k0, j0, j1, side: true)
                        tri(k0, j1, k1, side: true)
                    }
                }
            }
        }
        return m
    }
}
