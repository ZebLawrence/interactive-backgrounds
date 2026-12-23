import Foundation
import simd

// More of three.js's geometry generators, for Diorama (Mesh.swift is shared with the other apps).

extension MeshData {
    /// `toNonIndexed()`: every triangle with its own three vertices.
    func nonIndexed() -> MeshData {
        var o = MeshData()
        o.positions = indices.map { positions[Int($0)] }
        o.normals = indices.map { normals[Int($0)] }
        o.uvs = uvs.count == positions.count ? indices.map { uvs[Int($0)] } : []
        o.indices = (0..<UInt32(indices.count)).map { $0 }
        return o
    }

    func scaled(_ x: Float, _ y: Float, _ z: Float) -> MeshData { transformed(simd_float4x4(scale: V3(x, y, z))) }
    func rotatedX(_ a: Float) -> MeshData { transformed(simd_float4x4(rotationX: a)) }
    func rotatedY(_ a: Float) -> MeshData { transformed(simd_float4x4(rotationY: a)) }
    func rotatedZ(_ a: Float) -> MeshData { transformed(simd_float4x4(rotationZ: a)) }

    /// The triangles' winding reversed (a mirrored transform needs this to stay front-facing).
    func flipped() -> MeshData {
        var o = self
        for t in stride(from: 0, to: indices.count, by: 3) { o.indices.swapAt(t + 1, t + 2) }
        return o
    }

    /// The box that holds every vertex.
    var bounds: (min: V3, max: V3) {
        var lo = V3(repeating: .infinity), hi = V3(repeating: -.infinity)
        for p in positions { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        return (lo, hi)
    }
}

extension Geometry {
    /// `SphereGeometry` with its phi and theta ranges (a cap, a bowl).
    static func sphere(radius r: Float, widthSegments ws: Int, heightSegments hs: Int, phiStart: Float, phiLength: Float,
                       thetaStart: Float, thetaLength: Float) -> MeshData {
        var m = MeshData()
        var grid: [[UInt32]] = []
        let thetaEnd = min(thetaStart + thetaLength, .pi)
        for iy in 0...hs {
            let v = Float(iy) / Float(hs)
            var row: [UInt32] = []
            for ix in 0...ws {
                let u = Float(ix) / Float(ws)
                let p = V3(-r * cos(phiStart + u * phiLength) * sin(thetaStart + v * thetaLength), r * cos(thetaStart + v * thetaLength),
                           r * sin(phiStart + u * phiLength) * sin(thetaStart + v * thetaLength))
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

    /// `CylinderGeometry` with height segments, optionally without its caps, optionally part of the way round.
    static func cylinder(top rt: Float, bottom rb: Float, height h: Float, radialSegments n: Int, heightSegments hs: Int = 1,
                         openEnded: Bool, thetaStart: Float = 0, thetaLength: Float = TAU) -> MeshData {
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
                if rt > 0 || y != 0 { m.indices += [a, b, d] }
                if rb > 0 || y != hs - 1 { m.indices += [b, c, d] }
            }
        }
        if openEnded { return m }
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
        return m
    }

    /// `TorusGeometry` part of the way round (`arc`).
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

    /// `CircleGeometry`: a disc (or a sector of one) in the xy plane, facing +z.
    static func circle(radius: Float, segments: Int, thetaStart: Float = 0, thetaLength: Float = TAU) -> MeshData {
        var m = MeshData()
        m.positions.append(.zero); m.normals.append(V3(0, 0, 1)); m.uvs.append(V2(0.5, 0.5))
        for s in 0...segments {
            let a = thetaStart + Float(s) / Float(segments) * thetaLength
            let p = V3(radius * cos(a), radius * sin(a), 0)
            m.positions.append(p); m.normals.append(V3(0, 0, 1))
            m.uvs.append(V2((p.x / radius + 1) / 2, (p.y / radius + 1) / 2))
        }
        for i in 1...UInt32(segments) { m.indices += [i, i + 1, 0] }
        return m
    }

    /// `PolyhedronGeometry`: faces subdivided `detail` times and pushed out to the sphere, as a triangle soup
    /// with flat normals at detail 0 (as three.js leaves them) and smooth ones above.
    static func polyhedron(_ v: [V3], _ faces: [Int], radius: Float, detail: Int) -> MeshData {
        var m = MeshData()
        func push(_ p: V3) {
            let n = p.normalized
            m.positions.append(n * radius)
            m.normals.append(n)
            m.uvs.append(V2(atan2(n.z, -n.x) / TAU + 0.5, atan2(-n.y, (n.x * n.x + n.z * n.z).squareRoot()) / .pi + 0.5))
            m.indices.append(UInt32(m.positions.count - 1))
        }
        let cols = detail + 1
        for f in stride(from: 0, to: faces.count, by: 3) {
            let a = v[faces[f]], b = v[faces[f + 1]], c = v[faces[f + 2]]
            var g: [[V3]] = []
            for i in 0...cols {
                let aj = lerp(a, c, Float(i) / Float(cols)), bj = lerp(b, c, Float(i) / Float(cols))
                let rows = cols - i
                g.append((0...rows).map { j in (j == 0 && i == cols) ? aj : lerp(aj, bj, Float(j) / Float(max(rows, 1))) })
            }
            for i in 0..<cols {
                for j in 0..<(2 * (cols - i) - 1) {
                    let k = j / 2
                    if j % 2 == 0 { push(g[i][k + 1]); push(g[i + 1][k]); push(g[i][k]) }
                    else { push(g[i][k + 1]); push(g[i + 1][k + 1]); push(g[i + 1][k]) }
                }
            }
        }
        if detail == 0 { m.computeVertexNormals() }
        return m
    }

    static func octahedron(radius: Float, detail: Int = 0) -> MeshData {
        polyhedron([V3(1, 0, 0), V3(-1, 0, 0), V3(0, 1, 0), V3(0, -1, 0), V3(0, 0, 1), V3(0, 0, -1)],
                   [0, 2, 4, 0, 4, 3, 0, 3, 5, 0, 5, 2, 1, 2, 5, 1, 5, 3, 1, 3, 4, 1, 4, 2], radius: radius, detail: detail)
    }

    static func tetrahedron(radius: Float, detail: Int = 0) -> MeshData {
        polyhedron([V3(1, 1, 1), V3(-1, -1, 1), V3(-1, 1, -1), V3(1, -1, -1)], [2, 1, 0, 0, 3, 2, 1, 3, 0, 2, 3, 1], radius: radius, detail: detail)
    }

    /// `IcosahedronGeometry` with flat faces at detail 0, as three.js has it.
    static func icosahedronFlat(radius: Float, detail: Int = 0) -> MeshData {
        var m = icosahedron(radius: radius, detail: detail)
        if detail == 0 { m.computeVertexNormals() }
        return m
    }

    /// `BoxGeometry` with `s` segments along every edge.
    static func box(_ width: Float, _ height: Float, _ depth: Float, segments s: Int) -> MeshData {
        var m = MeshData()
        let faces: [(Int, Int, Int, Float, Float, Float, Float, Float)] = [
            (2, 1, 0, -1, -1, depth, height, width), (2, 1, 0, 1, -1, depth, height, -width),
            (0, 2, 1, 1, 1, width, depth, height), (0, 2, 1, 1, -1, width, depth, -height),
            (0, 1, 2, 1, -1, width, height, depth), (0, 1, 2, -1, -1, width, height, -depth),
        ]
        for (u, v, w, udir, vdir, fw, fh, fd) in faces {
            let base = UInt32(m.positions.count)
            for iy in 0...s {
                let y = Float(iy) * fh / Float(s) - fh / 2
                for ix in 0...s {
                    let x = Float(ix) * fw / Float(s) - fw / 2
                    var p = V3.zero, n = V3.zero
                    p[u] = x * udir; p[v] = y * vdir; p[w] = fd / 2
                    n[w] = fd > 0 ? 1 : -1
                    m.positions.append(p); m.normals.append(n)
                    m.uvs.append(V2(Float(ix) / Float(s), 1 - Float(iy) / Float(s)))
                }
            }
            let row = UInt32(s + 1)
            for iy in 0..<UInt32(s) {
                for ix in 0..<UInt32(s) {
                    let a = base + ix + row * iy, b = base + ix + row * (iy + 1), c = base + ix + 1 + row * (iy + 1), d = base + ix + 1 + row * iy
                    m.indices += [a, b, d, b, c, d]
                }
            }
        }
        return m
    }

    /// three.js's `RoundedBoxGeometry(width, height, depth, segments, radius)`: a box whose edges and corners
    /// are turned to `radius`, as a triangle soup.
    static func roundedBox(_ width: Float, _ height: Float, _ depth: Float, segments: Int = 2, radius: Float) -> MeshData {
        let s = segments * 2 + 1
        let r = min(width / 2, height / 2, depth / 2, radius)
        var m = box(1, 1, 1, segments: s).nonIndexed()
        let inner = V3(width, height, depth) / 2 - V3(repeating: r)
        let halfSegment = 0.5 / Float(s)
        func sgn(_ x: Float) -> Float { x > 0 ? 1 : x < 0 ? -1 : 0 }
        for i in m.positions.indices {
            let p = m.positions[i]
            let n = V3(p.x - sgn(p.x) * halfSegment, p.y - sgn(p.y) * halfSegment, p.z - sgn(p.z) * halfSegment).normalized
            m.positions[i] = V3(inner.x * sgn(p.x), inner.y * sgn(p.y), inner.z * sgn(p.z)) + n * r
            m.normals[i] = n
        }
        return m
    }
}

// MARK: - The parts' shared helpers (pcparts.js: `at`, `box`, `rbox`, `post`, `worldUV`, `Batch`)

/// Moves a geometry: rotate (x, then y, then z), then place.
func at(_ geo: MeshData, _ x: Float = 0, _ y: Float = 0, _ z: Float = 0, _ rx: Float = 0, _ ry: Float = 0, _ rz: Float = 0) -> MeshData {
    geo.transformed(compose(V3(x, y, z), simd_quatf(euler: V3(rx, ry, rz), order: "ZYX")))
}

func box(_ w: Float, _ h: Float, _ d: Float) -> MeshData { Geometry.box(w, h, d) }

/// A box with rounded edges: an edge that catches a highlight is most of what makes a part look made.
func rbox(_ w: Float, _ h: Float, _ d: Float, _ r: Float = 0.0008) -> MeshData {
    Geometry.roundedBox(w, h, d, segments: 2, radius: min(r, w / 2.01, h / 2.01, d / 2.01))
}

/// A cylinder standing along z (out of the board).
func post(_ r: Float, _ h: Float, _ seg: Int = 20) -> MeshData {
    Geometry.cylinder(top: r, bottom: r, height: h, radialSegments: seg).rotatedX(.pi / 2)
}

extension MeshData {
    /// Texture coordinates from position: each triangle is projected along the axis its face looks down.
    /// The result is a triangle soup (as the web version's merged, unindexed geometry is).
    func worldUV(_ tile: Float) -> MeshData {
        var g = positions.count == indices.count && uvs.count == positions.count ? self : nonIndexed()
        if g.uvs.count != g.positions.count { g.uvs = [V2](repeating: .zero, count: g.positions.count) }
        for i in stride(from: 0, to: g.positions.count, by: 3) {
            let a = g.positions[i], b = g.positions[i + 1], c = g.positions[i + 2]
            let n = (b - a).cross(c - a)
            let ax = abs(n.x), ay = abs(n.y), az = abs(n.z)
            for k in 0..<3 {
                let p = g.positions[i + k]
                let uv = ax >= ay && ax >= az ? V2(p.z, p.y) : ay >= az ? V2(p.x, p.z) : V2(p.x, p.y)
                g.uvs[i + k] = uv / tile
            }
        }
        return g
    }
}

/// Static geometry is collected in a Batch and merged into one mesh per material, because the scene is drawn
/// many times a frame (the light probes, the reflection cube), and what costs there is the number of draw
/// calls. Merged meshes get their texture coordinates from world position (a box projection per triangle,
/// in units of the material's tile), so a scanned material has the same scale on every part and no part needs
/// unwrapping.
final class Batch {
    private var keys: [String] = []
    private var items: [String: [MeshData]] = [:]

    @discardableResult func add(_ key: String, _ geo: MeshData) -> Batch {
        if items[key] == nil { keys.append(key); items[key] = [] }
        items[key]!.append(geo)
        return self
    }

    /// The merged geometry of one material, unindexed, with world texture coordinates.
    func merged(_ key: String, tile: Float) -> MeshData? {
        guard let list = items[key] else { return nil }
        return MeshData.merged(list.map { $0.positions.count == $0.indices.count ? $0 : $0.nonIndexed() }).worldUV(tile)
    }

    /// One mesh per material. `materials[key]` is (material, tile).
    func build(_ materials: [String: (material: Material, tile: Float)]) -> [Node] {
        var meshes: [Node] = []
        for key in keys {
            guard let spec = materials[key] else { print("Diorama: no material for \"\(key)\""); continue }
            let node = Node(mesh: merged(key, tile: spec.tile)!.upload(), material: spec.material)
            node.name = key
            node.castShadow = true; node.receiveShadow = true
            meshes.append(node)
        }
        return meshes
    }
}
