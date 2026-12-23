import Foundation
import ImageIO
import Metal
import simd

// The model half of assets.js: the glTF props listed under "models" in assets/manifest.json, read
// into `Node` trees. The web version hands the files to three's GLTFLoader; this is the part of
// that loader the props need, written against the same rules so a prop comes out as three builds it:
//
//   - the default scene's nodes under one root (three's `gltf.scene`), each node with its own
//     translation, rotation and scale (a `matrix` is decomposed, as three does);
//   - a mesh with one primitive is the node itself, a mesh with several is the node with one child
//     for each;
//   - a material is a MeshStandardMaterial: base colour factor and texture (sRGB), the
//     metallic-roughness texture (linear; roughness in green, metalness in blue, which is the
//     packing `Material.ormMap` reads), the normal texture and its scale, occlusion, emissive
//     (three leaves the emissive colour black unless the file gives an `emissiveFactor`, so an
//     emissive texture on its own lights nothing), KHR_materials_emissive_strength, alpha mode,
//     double sided, and the offset and scale of KHR_texture_transform.
//
// A file that fails is logged and comes back nil, where the web version stands an empty group in:
// a missing prop should not take the sea down with it.
//
// Texture orientation. A glTF's texture coordinates have v = 0 at the TOP of the image, and three
// loads its textures unflipped to match. three also knows that a mesh without tangents gets its
// tangent frame from the screen-space derivatives of those same coordinates, where v now runs the
// other way from the image's "up", and corrects for it by negating the normal map's green
// (GLTFLoader.assignFinalMaterial: `normalScale.y *= -1`). The standard shader here has one scalar
// normal scale, so the same result is reached from the other end: the loader turns v over once
// (v -> 1 - v) and leaves the material sampling the way every other loaded image is sampled
// (`flipY`, which turns it back). The texel read is the one the file asks for, and the derivative
// frame has v running up the image, which is what the green channel of an OpenGL normal map means.

enum Gltf {
    /// One entry for every model asked for; nil inside for a file that could not be read.
    private static var cache: [String: Node?] = [:]

    /// A fresh copy of a model's tree (sharing its meshes and materials), or nil if the manifest
    /// does not list it or its file is missing or broken. The root is three's `gltf.scene`: its
    /// name is the model's, and `userData["scale"]` the manifest's scale (which nothing applies:
    /// the props are modelled at their real size in metres).
    static func load(_ name: String) -> Node? {
        if let cached = cache[name] { return cached?.cloneTree() }
        var root: Node?
        if let model = Materials.shared.models[name] {
            if let url = Assets.url(model.file), let node = GltfDocument(url)?.scene(name) {
                node.userData["scale"] = model.scale
                root = node
            } else {
                NSLog("Trawler: could not load \(model.file)")
            }
        } else {
            NSLog("Trawler: no model named \(name) in the manifest")
        }
        cache[name] = .some(root)
        return root?.cloneTree()
    }
}

extension Node {
    /// three's `clone(true)`: a copy of this node and everything under it. Meshes and materials are
    /// shared, as three shares geometries and materials between clones.
    func cloneTree() -> Node {
        let n = Node(name)
        n.position = position
        n.quaternion = quaternion
        n.scale = scale
        n.visible = visible
        n.mesh = mesh
        n.material = material
        n.customDraw = customDraw
        n.layers = layers
        n.castShadow = castShadow
        n.receiveShadow = receiveShadow
        n.renderOrder = renderOrder
        n.matrix = matrix
        n.userData = userData
        for c in children { n.add(c.cloneTree()) }
        return n
    }

    /// three's `new Box3().setFromObject(node)`: the box round every mesh under this node, in the
    /// world. As three does it (without `precise`), each mesh adds the box round the eight corners
    /// of its own bounding box carried into the world, not its vertices one by one, so a turned prop
    /// has a slightly roomier box than its vertices need. Placement is worked out from this box, so
    /// it has to be the same one. Hidden nodes count, as they do in three.
    func box3() -> (min: V3, max: V3) {
        var lo = V3(repeating: .infinity), hi = V3(repeating: -.infinity)
        func visit(_ n: Node, _ parent: simd_float4x4) {
            let world = parent * n.localMatrix
            if let mesh = n.mesh, !mesh.positions.isEmpty {
                let a = mesh.boundsMin, b = mesh.boundsMax
                for i in 0..<8 {
                    let p = world.point(V3(i & 1 == 0 ? a.x : b.x, i & 2 == 0 ? a.y : b.y, i & 4 == 0 ? a.z : b.z))
                    lo = simd_min(lo, p)
                    hi = simd_max(hi, p)
                }
            }
            for c in n.children { visit(c, world) }
        }
        visit(self, parent?.worldMatrix ?? matrix_identity_float4x4)
        return (lo, hi)
    }
}

// MARK: - The document

/// One .gltf file: its JSON, the buffers beside it, and the textures and materials made from it.
private final class GltfDocument {
    typealias Json = [String: Any]

    let url: URL
    let json: Json
    private let accessors: [Json]
    private let bufferViews: [Json]
    private let nodes: [Json]
    private let meshes: [Json]
    private let materialDefs: [Json]
    private let textureDefs: [Json]
    private let imageDefs: [Json]
    private let samplerDefs: [Json]
    private var buffers: [Int: Data] = [:]
    private var images: [Int: (bytes: [UInt8], width: Int, height: Int)] = [:]
    private var textures: [String: MTLTexture] = [:]
    private var materials: [Int: Material] = [:]
    private var built: [Int: [(mesh: Mesh, material: Material)]] = [:]
    private lazy var defaultMaterial: Material = {
        // GLTFLoader's default: white, fully rough, fully metallic, front sided.
        let m = Material(color: V3(1, 1, 1), roughness: 1, metalness: 1)
        m.emissive = .zero
        return m
    }()

    init?(_ url: URL) {
        guard let data = try? Data(contentsOf: url), let json = try? JSONSerialization.jsonObject(with: data) as? Json else { return nil }
        self.url = url
        self.json = json
        accessors = json["accessors"] as? [Json] ?? []
        bufferViews = json["bufferViews"] as? [Json] ?? []
        nodes = json["nodes"] as? [Json] ?? []
        meshes = json["meshes"] as? [Json] ?? []
        materialDefs = json["materials"] as? [Json] ?? []
        textureDefs = json["textures"] as? [Json] ?? []
        imageDefs = json["images"] as? [Json] ?? []
        samplerDefs = json["samplers"] as? [Json] ?? []
        for ext in json["extensionsRequired"] as? [String] ?? []
        where !["KHR_materials_emissive_strength", "KHR_texture_transform", "EXT_texture_webp"].contains(ext) {
            NSLog("Trawler: \(url.lastPathComponent) requires \(ext), which is not read")
        }
    }

    // MARK: numbers out of the JSON

    private static func int(_ v: Any?) -> Int? { (v as? NSNumber)?.intValue }
    private static func float(_ v: Any?) -> Float? { (v as? NSNumber)?.floatValue }
    private static func floats(_ v: Any?) -> [Float]? { (v as? [Any])?.compactMap { ($0 as? NSNumber)?.floatValue } }

    // MARK: the scene

    /// The default scene (or the first), as three's `gltf.scene`: a group holding its root nodes.
    func scene(_ name: String) -> Node? {
        let scenes = json["scenes"] as? [Json] ?? []
        let root = Node(name)
        if scenes.isEmpty {
            // No scene at all: every node that is nobody's child.
            var isChild = Set<Int>()
            for n in nodes { for c in n["children"] as? [Any] ?? [] { if let i = Self.int(c) { isChild.insert(i) } } }
            for i in nodes.indices where !isChild.contains(i) { if let n = node(i, depth: 0) { root.add(n) } }
        } else {
            let index = Self.int(json["scene"]) ?? 0
            guard scenes.indices.contains(index) else { return nil }
            for v in scenes[index]["nodes"] as? [Any] ?? [] {
                if let i = Self.int(v), let n = node(i, depth: 0) { root.add(n) }
            }
        }
        var any = false
        root.traverse { if $0.mesh != nil { any = true } }
        return any ? root : nil
    }

    private func node(_ index: Int, depth: Int) -> Node? {
        // A file whose nodes loop back on themselves is not a tree; stop rather than recurse for ever.
        guard nodes.indices.contains(index), depth < 64 else { return nil }
        let def = nodes[index]
        let n = Node(def["name"] as? String ?? "")
        if let m = Self.floats(def["matrix"]), m.count == 16 {
            // Column major, as simd is. three decomposes it into position, quaternion and scale.
            let mat = simd_float4x4(columns: (V4(m[0], m[1], m[2], m[3]), V4(m[4], m[5], m[6], m[7]),
                                              V4(m[8], m[9], m[10], m[11]), V4(m[12], m[13], m[14], m[15])))
            let u = mat.upper3
            var sx = u.columns.0.length
            let sy = u.columns.1.length, sz = u.columns.2.length
            if simd_determinant(u) < 0 { sx = -sx }
            n.position = mat.translation
            n.scale = V3(sx, sy, sz)
            if sx != 0, sy != 0, sz != 0 {
                n.quaternion = simd_quatf(simd_float3x3(u.columns.0 / sx, u.columns.1 / sy, u.columns.2 / sz))
            }
        } else {
            if let t = Self.floats(def["translation"]), t.count == 3 { n.position = V3(t[0], t[1], t[2]) }
            if let r = Self.floats(def["rotation"]), r.count == 4 {
                let q = simd_quatf(ix: r[0], iy: r[1], iz: r[2], r: r[3])
                if simd_length(q) > 0 { n.quaternion = simd_normalize(q) }
            }
            if let s = Self.floats(def["scale"]), s.count == 3 { n.scale = V3(s[0], s[1], s[2]) }
        }
        if let mi = Self.int(def["mesh"]) {
            let parts = primitives(mi)
            if parts.count == 1 {
                n.mesh = parts[0].mesh
                n.material = parts[0].material
            } else {
                // three makes a group of one mesh for each primitive.
                let meshName = meshes.indices.contains(mi) ? (meshes[mi]["name"] as? String ?? "") : ""
                for (k, part) in parts.enumerated() { n.add(Node(part.mesh, part.material, name: "\(meshName)_\(k)")) }
            }
        }
        for v in def["children"] as? [Any] ?? [] {
            if let i = Self.int(v), let c = node(i, depth: depth + 1) { n.add(c) }
        }
        return n
    }

    // MARK: meshes

    /// A mesh's primitives, each as a geometry and its material (built once, shared by every node
    /// that names the mesh).
    private func primitives(_ index: Int) -> [(mesh: Mesh, material: Material)] {
        if let done = built[index] { return done }
        var out: [(mesh: Mesh, material: Material)] = []
        if meshes.indices.contains(index) {
            for prim in meshes[index]["primitives"] as? [Json] ?? [] {
                guard let data = geometry(prim) else { continue }
                let material = Self.int(prim["material"]).flatMap { self.material($0) } ?? defaultMaterial
                out.append((Mesh(data), material))
            }
        }
        built[index] = out
        return out
    }

    private func geometry(_ prim: Json) -> MeshData? {
        let attributes = prim["attributes"] as? Json ?? [:]
        guard let pi = Self.int(attributes["POSITION"]), let pos = accessor(pi), pos.size == 3 else {
            NSLog("Trawler: \(url.lastPathComponent): a primitive without positions")
            return nil
        }
        let count = pos.values.count / 3
        var m = MeshData()
        m.positions = (0..<count).map { V3(pos.values[$0 * 3], pos.values[$0 * 3 + 1], pos.values[$0 * 3 + 2]) }
        if let ti = Self.int(attributes["TEXCOORD_0"]), let uv = accessor(ti), uv.size == 2, uv.values.count == count * 2 {
            // v turned over once here: see the note on texture orientation at the top of the file.
            m.uvs = (0..<count).map { V2(uv.values[$0 * 2], 1 - uv.values[$0 * 2 + 1]) }
        } else {
            m.uvs = [V2](repeating: .zero, count: count)
        }

        // The triangles, whatever the indices are stored as, and whichever way they are strung.
        var order: [UInt32]
        if let ii = Self.int(prim["indices"]) {
            guard let idx = accessor(ii), idx.size == 1 else { return nil }
            order = idx.values.map { UInt32(max(0, $0)) }
            // Floats hold whole numbers exactly only up to 2^24; a bigger mesh reads its indices raw.
            if count > 1 << 24, let raw = indexAccessor(ii) { order = raw }
        } else {
            order = (0..<UInt32(count)).map { $0 }
        }
        switch Self.int(prim["mode"]) ?? 4 {
        case 4:
            m.indices = Array(order.prefix(order.count / 3 * 3))
        case 5:
            // A strip: every other triangle is wound the other way.
            for i in 2..<max(order.count, 2) {
                m.indices += i % 2 == 0 ? [order[i - 2], order[i - 1], order[i]] : [order[i], order[i - 1], order[i - 2]]
            }
        case 6:
            for i in 2..<max(order.count, 2) { m.indices += [order[0], order[i - 1], order[i]] }
        default:
            NSLog("Trawler: \(url.lastPathComponent): points and lines are not read")
            return nil
        }
        guard m.indices.allSatisfy({ Int($0) < count }) else {
            NSLog("Trawler: \(url.lastPathComponent): an index past the end of its vertices")
            return nil
        }

        if let ni = Self.int(attributes["NORMAL"]), let nor = accessor(ni), nor.size == 3, nor.values.count == count * 3 {
            m.normals = (0..<count).map { V3(nor.values[$0 * 3], nor.values[$0 * 3 + 1], nor.values[$0 * 3 + 2]) }
        } else {
            // No normals: three shades it flat, which is every triangle with a normal of its own.
            m = m.nonIndexed()
            m.computeFlatNormals()
        }
        // TANGENT is not read: the standard shader takes its tangent frame from screen-space
        // derivatives, as three does for a mesh without one. COLOR_0, skins and morph targets are
        // not read either; none of the props has them.
        return m
    }

    // MARK: accessors

    private static func componentSize(_ type: Int) -> Int? {
        switch type {
        case 5120, 5121: return 1
        case 5122, 5123: return 2
        case 5125, 5126: return 4
        default: return nil
        }
    }

    private static func typeSize(_ type: String) -> Int? {
        ["SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT2": 4, "MAT3": 9, "MAT4": 16][type]
    }

    private func buffer(_ index: Int) -> Data? {
        if let b = buffers[index] { return b }
        let defs = json["buffers"] as? [Json] ?? []
        guard defs.indices.contains(index), let uri = defs[index]["uri"] as? String, let data = resource(uri) else {
            NSLog("Trawler: \(url.lastPathComponent): buffer \(index) could not be read")
            return nil
        }
        buffers[index] = data
        return data
    }

    /// A buffer's or an image's bytes: a data URI, or a file beside the .gltf.
    private func resource(_ uri: String) -> Data? {
        if uri.hasPrefix("data:") {
            guard let comma = uri.firstIndex(of: ",") else { return nil }
            return Data(base64Encoded: String(uri[uri.index(after: comma)...]), options: .ignoreUnknownCharacters)
        }
        return fileURL(uri).flatMap { try? Data(contentsOf: $0) }
    }

    private func fileURL(_ uri: String) -> URL? {
        guard !uri.hasPrefix("data:") else { return nil }
        let u = url.deletingLastPathComponent().appendingPathComponent(uri.removingPercentEncoding ?? uri)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    /// The bytes a buffer view covers, and its stride (0 = tightly packed).
    private func view(_ index: Int) -> (data: Data, stride: Int)? {
        guard bufferViews.indices.contains(index) else { return nil }
        let v = bufferViews[index]
        guard let bi = Self.int(v["buffer"]), let data = buffer(bi), let length = Self.int(v["byteLength"]) else { return nil }
        let offset = Self.int(v["byteOffset"]) ?? 0
        guard offset >= 0, length >= 0, offset + length <= data.count else { return nil }
        return (data.subdata(in: offset..<(offset + length)), Self.int(v["byteStride"]) ?? 0)
    }

    private static func read(_ p: UnsafeRawBufferPointer, _ at: Int, _ type: Int, _ normalized: Bool) -> Float {
        switch type {
        case 5120:
            let v = Float(p.loadUnaligned(fromByteOffset: at, as: Int8.self))
            return normalized ? max(v / 127, -1) : v
        case 5121:
            let v = Float(p.loadUnaligned(fromByteOffset: at, as: UInt8.self))
            return normalized ? v / 255 : v
        case 5122:
            let v = Float(Int16(littleEndian: p.loadUnaligned(fromByteOffset: at, as: Int16.self)))
            return normalized ? max(v / 32767, -1) : v
        case 5123:
            let v = Float(UInt16(littleEndian: p.loadUnaligned(fromByteOffset: at, as: UInt16.self)))
            return normalized ? v / 65535 : v
        case 5125:
            return Float(UInt32(littleEndian: p.loadUnaligned(fromByteOffset: at, as: UInt32.self)))
        default:
            return Float(bitPattern: UInt32(littleEndian: p.loadUnaligned(fromByteOffset: at, as: UInt32.self)))
        }
    }

    /// `count` elements of `size` components from a view, honouring its stride.
    private func elements(view vi: Int, offset: Int, count: Int, size: Int, type: Int, normalized: Bool) -> [Float]? {
        guard let v = view(vi), let cs = Self.componentSize(type), count >= 0 else { return nil }
        let stride = v.stride > 0 ? v.stride : size * cs
        guard count == 0 || offset + stride * (count - 1) + size * cs <= v.data.count else { return nil }
        var out = [Float](repeating: 0, count: count * size)
        v.data.withUnsafeBytes { p in
            for e in 0..<count {
                let base = offset + stride * e
                for c in 0..<size { out[e * size + c] = Self.read(p, base + c * cs, type, normalized) }
            }
        }
        return out
    }

    /// An accessor's numbers as floats, `size` to an element: any component type, normalised
    /// integers scaled as the format says, a strided view, and a sparse accessor's substitutions.
    private func accessor(_ index: Int) -> (values: [Float], size: Int)? {
        guard accessors.indices.contains(index) else { return nil }
        let a = accessors[index]
        guard let count = Self.int(a["count"]), let type = Self.int(a["componentType"]),
              let size = (a["type"] as? String).flatMap(Self.typeSize) else { return nil }
        let normalized = (a["normalized"] as? Bool) ?? false
        var values: [Float]
        if let vi = Self.int(a["bufferView"]) {
            guard let v = elements(view: vi, offset: Self.int(a["byteOffset"]) ?? 0, count: count, size: size, type: type,
                                   normalized: normalized) else {
                NSLog("Trawler: \(url.lastPathComponent): accessor \(index) runs past its buffer")
                return nil
            }
            values = v
        } else {
            // No view: zeros, for a sparse accessor to write into.
            values = [Float](repeating: 0, count: count * size)
        }
        if let sparse = a["sparse"] as? Json, let n = Self.int(sparse["count"]), n > 0,
           let si = sparse["indices"] as? Json, let sv = sparse["values"] as? Json,
           let iv = Self.int(si["bufferView"]), let it = Self.int(si["componentType"]), let vv = Self.int(sv["bufferView"]),
           let where_ = elements(view: iv, offset: Self.int(si["byteOffset"]) ?? 0, count: n, size: 1, type: it, normalized: false),
           let what = elements(view: vv, offset: Self.int(sv["byteOffset"]) ?? 0, count: n, size: size, type: type, normalized: normalized) {
            for k in 0..<n {
                let e = Int(where_[k])
                guard e >= 0, e < count else { continue }
                for c in 0..<size { values[e * size + c] = what[k * size + c] }
            }
        }
        return (values, size)
    }

    /// 32-bit indices read as integers, for a mesh too big for a float to count.
    private func indexAccessor(_ index: Int) -> [UInt32]? {
        let a = accessors[index]
        guard Self.int(a["componentType"]) == 5125, let count = Self.int(a["count"]), let vi = Self.int(a["bufferView"]),
              let v = view(vi) else { return nil }
        let offset = Self.int(a["byteOffset"]) ?? 0, stride = v.stride > 0 ? v.stride : 4
        guard count == 0 || offset + stride * (count - 1) + 4 <= v.data.count else { return nil }
        return v.data.withUnsafeBytes { p in
            (0..<count).map { UInt32(littleEndian: p.loadUnaligned(fromByteOffset: offset + stride * $0, as: UInt32.self)) }
        }
    }

    // MARK: images and textures

    /// An image's pixels, RGBA8 with row 0 at the top, exactly as stored (no colour management).
    private func image(_ index: Int) -> (bytes: [UInt8], width: Int, height: Int)? {
        if let i = images[index] { return i }
        guard imageDefs.indices.contains(index) else { return nil }
        let def = imageDefs[index]
        var decoded: (bytes: [UInt8], width: Int, height: Int)?
        if let uri = def["uri"] as? String {
            if let file = fileURL(uri) { decoded = GPU.decode(file) } else if let data = resource(uri) { decoded = Self.decode(data) }
        } else if let vi = Self.int(def["bufferView"]), let v = view(vi) {
            decoded = Self.decode(v.data)
        }
        guard let decoded else {
            NSLog("Trawler: \(url.lastPathComponent): image \(def["uri"] as? String ?? "\(index)") could not be read")
            return nil
        }
        images[index] = decoded
        return decoded
    }

    /// An image held in memory (a data URI or a buffer view), decoded as `GPU.decode` does a file.
    private static func decode(_ data: Data) -> (bytes: [UInt8], width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let w = image.width, h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let opaque = image.alphaInfo == .none || image.alphaInfo == .noneSkipLast || image.alphaInfo == .noneSkipFirst
        let info = (opaque ? CGImageAlphaInfo.noneSkipLast : CGImageAlphaInfo.premultipliedLast).rawValue
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space, bitmapInfo: info)
                ?? CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info) else { return false }
            ctx.interpolationQuality = .none
            ctx.setBlendMode(.copy)
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        for i in stride(from: 0, to: bytes.count, by: 4) {
            let a = Int(bytes[i + 3])
            if opaque || a == 255 { bytes[i + 3] = 255; continue }
            if a == 0 { continue }
            // Core Graphics premultiplies; the file's own colours are wanted.
            for c in 0..<3 { bytes[i + c] = UInt8(min(255, (Int(bytes[i + c]) * 255 + a / 2) / a)) }
        }
        return (bytes, w, h)
    }

    /// The image a texture shows (EXT_texture_webp names it in an extension).
    private func source(_ texture: Int) -> Int? {
        guard textureDefs.indices.contains(texture) else { return nil }
        let def = textureDefs[texture]
        if let ext = (def["extensions"] as? Json)?["EXT_texture_webp"] as? Json, let s = Self.int(ext["source"]) { return s }
        return Self.int(def["source"])
    }

    /// A texture reference ({ index, ... }) as a GPU texture, one for each image and colour space.
    private func texture(_ info: Json?, srgb: Bool) -> MTLTexture? {
        guard let info, let ti = Self.int(info["index"]), let si = source(ti) else { return nil }
        let key = "\(si).\(srgb)"
        if let t = textures[key] { return t }
        guard let img = image(si) else { return nil }
        let t = GPU.shared.data(img.bytes, width: img.width, height: img.height, channels: 4, srgb: srgb, mipmaps: true)
        t.label = "\(url.deletingPathExtension().lastPathComponent).\(imageDefs[si]["name"] as? String ?? "\(si)")"
        textures[key] = t
        return t
    }

    /// Occlusion and metallic-roughness from two different images, packed into the one texture the
    /// standard material reads: occlusion's red, then the other's green and blue (white where there
    /// is no metallic-roughness image at all, so the factors stand as they are).
    private func packedOrm(occlusion: Int, metalRough: Int?) -> MTLTexture? {
        let key = "orm.\(occlusion).\(metalRough ?? -1)"
        if let t = textures[key] { return t }
        guard let ao = image(occlusion) else { return nil }
        let mr = metalRough.flatMap { image($0) }
        let w = mr?.width ?? ao.width, h = mr?.height ?? ao.height
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            // Nearest texel of the occlusion image when the two are different sizes.
            let ay = min(ao.height - 1, y * ao.height / h)
            for x in 0..<w {
                let k = (y * w + x) * 4
                bytes[k] = ao.bytes[(ay * ao.width + min(ao.width - 1, x * ao.width / w)) * 4]
                if let mr {
                    bytes[k + 1] = mr.bytes[k + 1]
                    bytes[k + 2] = mr.bytes[k + 2]
                }
            }
        }
        let t = GPU.shared.data(bytes, width: w, height: h, channels: 4, srgb: false, mipmaps: true)
        t.label = "\(url.deletingPathExtension().lastPathComponent).orm"
        textures[key] = t
        return t
    }

    // MARK: materials

    private func material(_ index: Int) -> Material? {
        if let m = materials[index] { return m }
        guard materialDefs.indices.contains(index) else { return nil }
        let def = materialDefs[index]
        let pbr = def["pbrMetallicRoughness"] as? Json ?? [:]
        let ext = def["extensions"] as? Json ?? [:]
        let m = Material()
        m.name = def["name"] as? String ?? ""
        // Sampled through `flipY` with v turned over in the mesh: see the top of the file.
        m.flipY = true
        m.uvRepeat = V2(1, 1)

        // The factors are linear already.
        let base = Self.floats(pbr["baseColorFactor"]) ?? [1, 1, 1, 1]
        if base.count == 4 {
            m.color = V3(base[0], base[1], base[2])
            m.opacity = base[3]
        }
        m.metalness = Self.float(pbr["metallicFactor"]) ?? 1
        m.roughness = Self.float(pbr["roughnessFactor"]) ?? 1

        let baseInfo = pbr["baseColorTexture"] as? Json
        m.map = texture(baseInfo, srgb: true)

        // Metallic-roughness and occlusion. glTF packs roughness in green and metalness in blue and
        // lets occlusion ride in the red of the same image, which is exactly the ORM packing the
        // standard material reads; red is only believed when the file says it is occlusion.
        let mrInfo = pbr["metallicRoughnessTexture"] as? Json
        let aoInfo = def["occlusionTexture"] as? Json
        let mrSource = mrInfo.flatMap { Self.int($0["index"]) }.flatMap { source($0) }
        let aoSource = aoInfo.flatMap { Self.int($0["index"]) }.flatMap { source($0) }
        if let aoSource, aoSource != mrSource {
            m.ormMap = packedOrm(occlusion: aoSource, metalRough: mrSource) ?? texture(mrInfo, srgb: false)
            m.aoIntensity = Self.float(aoInfo?["strength"]) ?? 1
        } else {
            m.ormMap = texture(mrInfo, srgb: false)
            // The same image, or no occlusion at all (then the red channel is not occlusion and is left out).
            m.aoIntensity = aoSource != nil ? (Self.float(aoInfo?["strength"]) ?? 1) : 0
        }

        if let normalInfo = def["normalTexture"] as? Json {
            m.normalMap = texture(normalInfo, srgb: false)
            m.normalScale = Self.float(normalInfo["scale"]) ?? 1
        }

        // three's emissive is black until the file gives a factor, so a texture alone lights nothing.
        if let e = Self.floats(def["emissiveFactor"]), e.count == 3 { m.emissive = V3(e[0], e[1], e[2]) } else { m.emissive = .zero }
        m.emissiveIntensity = Self.float((ext["KHR_materials_emissive_strength"] as? Json)?["emissiveStrength"]) ?? 1
        m.emissiveMap = texture(def["emissiveTexture"] as? Json, srgb: true)

        if (def["doubleSided"] as? Bool) ?? false { m.side = .double }
        switch def["alphaMode"] as? String ?? "OPAQUE" {
        case "BLEND":
            // As GLTFLoader: blended, and out of the depth buffer (three.js issue 17706).
            m.transparent = true
            m.depthWrite = false
        case "MASK":
            m.alphaTest = Self.float(def["alphaCutoff"]) ?? 0.5
        default:
            break
        }

        // KHR_texture_transform, read off the base colour texture (or whichever map has one): the
        // standard material has one transform for all its maps, as three's has one `uv` transform a
        // texture but these files, like most, give every map the same one. With v turned over
        // (v' = 1 - v) and sampled through flipY, a glTF transform  v * s + o  becomes a repeat of s
        // and an offset of 1 - s - o.
        let transformed = [baseInfo, mrInfo, def["normalTexture"] as? Json, aoInfo, def["emissiveTexture"] as? Json]
            .compactMap { ($0?["extensions"] as? Json)?["KHR_texture_transform"] as? Json }.first
        if let t = transformed {
            let s = Self.floats(t["scale"]) ?? [1, 1], o = Self.floats(t["offset"]) ?? [0, 0]
            if s.count == 2, o.count == 2 {
                m.uvRepeat = V2(s[0], s[1])
                m.uvOffset = V2(o[0], 1 - s[1] - o[1])
            }
            if let r = Self.float(t["rotation"]), r != 0 {
                NSLog("Trawler: \(url.lastPathComponent): a rotated texture transform is not read")
            }
        }

        // The sampler: the standard shader repeats unless told to clamp.
        if let ti = baseInfo.flatMap({ Self.int($0["index"]) }), textureDefs.indices.contains(ti),
           let si = Self.int(textureDefs[ti]["sampler"]), samplerDefs.indices.contains(si) {
            let s = samplerDefs[si]
            if Self.int(s["wrapS"]) == 33071 && Self.int(s["wrapT"]) == 33071 { m.clampMaps = true }
        }

        materials[index] = m
        return m
    }
}
