import Foundation
import Metal
import MetalKit
import simd

// Hangar — Models: a small binary glTF 2.0 (.glb) loader, standing in for three.js's GLTFLoader.
//
// It reads what a plain GLB holds: the scene's node tree (flattened to world matrices), triangle meshes
// (POSITION, NORMAL, TEXCOORD_0 as floats or normalised integers, with or without a byteStride; indices of
// any width, or none), and metallic-roughness materials with their textures. It does not decompress anything:
// the web version's models are meshopt-compressed and quantised with Basis Universal textures, so the build
// (tools/prepare-assets.mjs) re-packs each one as a plain GLB whose images are external `.tex` files (ASTC,
// see `TextureFile`); a GLB that still needs EXT_meshopt_compression, Draco or KHR_texture_basisu is refused
// with a message. PNG and JPEG images (embedded or beside the file) load through MetalKit.
//
// Texture coordinates are glTF's: v runs down the image, and the image's first row is the texture's row 0, so
// the shaders sample a model's maps at `uv` as it is (three.js does the same: flipY is off for glTF textures).
// Normal maps are OpenGL-style (green up), as glTF requires; no tangents are read, so shade with the
// derivative-based tangent frame three.js uses when a mesh has none.

/// A glTF material (the metallic-roughness model three.js turns into a MeshStandardMaterial).
struct ModelMaterial {
    enum AlphaMode { case opaque, mask, blend }
    var name = ""
    /// Linear RGBA factor, multiplied with the base colour map.
    var baseColorFactor = V4(1, 1, 1, 1)
    var metallicFactor: Float = 1
    var roughnessFactor: Float = 1
    var emissiveFactor = V3.zero
    var normalScale: Float = 1
    var occlusionStrength: Float = 1
    var doubleSided = false
    var alphaMode = AlphaMode.opaque
    var alphaCutoff: Float = 0.5
    /// sRGB.
    var baseColor: MTLTexture?
    /// Linear, tangent space, green up.
    var normal: MTLTexture?
    /// Linear: g = roughness, b = metalness (and r = occlusion when `occlusion` is the same texture).
    var metallicRoughness: MTLTexture?
    /// Linear: r = occlusion.
    var occlusion: MTLTexture?
    /// sRGB.
    var emissive: MTLTexture?
}

/// One primitive of a model: its triangles in its node's frame, the node's world matrix (the manifest's scale
/// included), and its material.
struct ModelPart {
    var name: String
    var mesh: MeshData
    var matrix: simd_float4x4
    var material: ModelMaterial
}

struct Model {
    var name = ""
    var parts: [ModelPart] = []
    /// The manifest's scale (already in every part's matrix).
    var scale: Float = 1
    /// The bounds of every part through its matrix, as three's `Box3.setFromObject`.
    var boundsMin = V3.zero
    var boundsMax = V3.zero
    /// Bytes of texture this model holds on the GPU.
    var gpuBytes = 0
    /// An empty stand-in for a model that could not be loaded.
    var isFallback = false

    var size: V3 { boundsMax - boundsMin }
    var center: V3 { (boundsMax + boundsMin) / 2 }
    var vertexCount: Int { parts.reduce(0) { $0 + $1.mesh.positions.count } }
    var triangleCount: Int { parts.reduce(0) { $0 + $1.mesh.indices.count / 3 } }
}

enum GLBError: Error, CustomStringConvertible {
    case notGLB(String)
    case unsupported(String)
    case malformed(String)

    var description: String {
        switch self {
        case .notGLB(let s): return "not a binary glTF 2 file: \(s)"
        case .unsupported(let s): return "unsupported: \(s)"
        case .malformed(let s): return "malformed: \(s)"
        }
    }
}

enum GLB {
    /// Extensions a file may *require* and still be read (they change nothing this loader looks at).
    private static let harmless: Set<String> = ["KHR_mesh_quantization", "KHR_materials_emissive_strength"]

    /// Load a .glb. `scale` multiplies the whole model (the manifest's `scale`). `texture(url, srgb)` loads an
    /// external `.tex` image (nil if it can't) and returns its GPU size; PNG and JPEG images are loaded here.
    static func load(_ url: URL, scale: Float = 1, device: MTLDevice,
                     texture: (URL, Bool) -> (MTLTexture, Int)?) throws -> Model {
        let file = try Data(contentsOf: url, options: .alwaysMapped)
        guard file.count >= 20, file.u32(0) == 0x4654_6C67, file.u32(4) == 2 else { throw GLBError.notGLB(url.lastPathComponent) }
        var json: [String: Any]?
        var bin: Data?
        var o = 12
        while o + 8 <= file.count {
            let len = Int(file.u32(o)), type = file.u32(o + 4)
            guard o + 8 + len <= file.count else { throw GLBError.malformed("chunk runs past the end of the file") }
            let chunk = file.subdata(in: (o + 8)..<(o + 8 + len))
            if type == 0x4E4F_534A { json = try JSONSerialization.jsonObject(with: chunk) as? [String: Any] }
            else if type == 0x004E_4942, bin == nil { bin = chunk }
            o += 8 + len + (4 - len % 4) % 4
        }
        guard let g = json else { throw GLBError.malformed("no JSON chunk") }
        for e in (g["extensionsRequired"] as? [String]) ?? [] where !harmless.contains(e) {
            throw GLBError.unsupported("\(url.lastPathComponent) requires \(e); run it through tools/prepare-assets.mjs")
        }

        func arr(_ k: String) -> [[String: Any]] { (g[k] as? [[String: Any]]) ?? [] }
        func int(_ v: Any?) -> Int? { (v as? NSNumber)?.intValue }
        func flt(_ v: Any?) -> Float? { (v as? NSNumber)?.floatValue }
        func floats(_ v: Any?) -> [Float]? { (v as? [Any])?.compactMap { ($0 as? NSNumber)?.floatValue } }
        let dir = url.deletingLastPathComponent()

        // Buffers: the GLB's own binary chunk, a file beside it, or a data: URI.
        var buffers: [Data] = []
        for (i, b) in arr("buffers").enumerated() {
            if let uri = b["uri"] as? String {
                guard let d = dataURI(uri) ?? (try? Data(contentsOf: dir.appendingPathComponent(uri.removingPercentEncoding ?? uri), options: .alwaysMapped)) else {
                    throw GLBError.malformed("buffer \(i): can't read \(uri.prefix(60))")
                }
                buffers.append(d)
            } else if i == 0, let bin {
                buffers.append(bin)
            } else {
                throw GLBError.unsupported("buffer \(i) has no data (a compression fallback buffer?)")
            }
        }
        let views = arr("bufferViews"), accessors = arr("accessors")

        func viewData(_ index: Int) throws -> (Data, stride: Int?) {
            guard index < views.count else { throw GLBError.malformed("bufferView \(index)") }
            let v = views[index]
            if let ext = v["extensions"] as? [String: Any], !ext.isEmpty { throw GLBError.unsupported("bufferView extensions \(ext.keys.sorted())") }
            guard let b = int(v["buffer"]), b < buffers.count, let len = int(v["byteLength"]) else { throw GLBError.malformed("bufferView \(index)") }
            let off = int(v["byteOffset"]) ?? 0
            guard off + len <= buffers[b].count else { throw GLBError.malformed("bufferView \(index) runs past its buffer") }
            let base = buffers[b].startIndex
            return (buffers[b].subdata(in: (base + off)..<(base + off + len)), int(v["byteStride"]))
        }

        /// An accessor's values as floats, `n` per element (normalised integers scaled to -1...1 or 0...1).
        func read(_ index: Int) throws -> (values: [Float], n: Int) {
            guard index < accessors.count else { throw GLBError.malformed("accessor \(index)") }
            let a = accessors[index]
            if a["sparse"] != nil { throw GLBError.unsupported("sparse accessors") }
            guard let ct = int(a["componentType"]), let count = int(a["count"]), let type = a["type"] as? String,
                  let n = ["SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT4": 16][type],
                  let size = [5120: 1, 5121: 1, 5122: 2, 5123: 2, 5125: 4, 5126: 4][ct] else { throw GLBError.malformed("accessor \(index)") }
            guard let bv = int(a["bufferView"]) else { return ([Float](repeating: 0, count: count * n), n) }
            let (data, s) = try viewData(bv)
            let stride = s ?? size * n, off = int(a["byteOffset"]) ?? 0
            guard count == 0 || off + (count - 1) * stride + size * n <= data.count else { throw GLBError.malformed("accessor \(index) runs past its view") }
            let normalized = (a["normalized"] as? NSNumber)?.boolValue ?? false
            var out = [Float](repeating: 0, count: count * n)
            data.withUnsafeBytes { raw in
                for i in 0..<count {
                    for k in 0..<n {
                        let p = off + i * stride + k * size
                        var v: Float
                        switch ct {
                        case 5120: v = Float(raw.loadUnaligned(fromByteOffset: p, as: Int8.self)); if normalized { v = max(v / 127, -1) }
                        case 5121: v = Float(raw.loadUnaligned(fromByteOffset: p, as: UInt8.self)); if normalized { v /= 255 }
                        case 5122: v = Float(raw.loadUnaligned(fromByteOffset: p, as: Int16.self)); if normalized { v = max(v / 32767, -1) }
                        case 5123: v = Float(raw.loadUnaligned(fromByteOffset: p, as: UInt16.self)); if normalized { v /= 65535 }
                        case 5125: v = Float(raw.loadUnaligned(fromByteOffset: p, as: UInt32.self))
                        default: v = raw.loadUnaligned(fromByteOffset: p, as: Float.self)
                        }
                        out[i * n + k] = v
                    }
                }
            }
            return (out, n)
        }

        func readIndices(_ index: Int) throws -> [UInt32] {
            guard index < accessors.count else { throw GLBError.malformed("accessor \(index)") }
            let a = accessors[index]
            guard let ct = int(a["componentType"]), let count = int(a["count"]), let bv = int(a["bufferView"]),
                  let size = [5121: 1, 5123: 2, 5125: 4][ct] else { throw GLBError.malformed("index accessor \(index)") }
            let (data, s) = try viewData(bv)
            let stride = s ?? size, off = int(a["byteOffset"]) ?? 0
            guard count == 0 || off + (count - 1) * stride + size <= data.count else { throw GLBError.malformed("index accessor \(index) runs past its view") }
            var out = [UInt32](repeating: 0, count: count)
            data.withUnsafeBytes { raw in
                for i in 0..<count {
                    let p = off + i * stride
                    switch ct {
                    case 5121: out[i] = UInt32(raw.loadUnaligned(fromByteOffset: p, as: UInt8.self))
                    case 5123: out[i] = UInt32(raw.loadUnaligned(fromByteOffset: p, as: UInt16.self))
                    default: out[i] = raw.loadUnaligned(fromByteOffset: p, as: UInt32.self)
                    }
                }
            }
            return out
        }

        // Textures, loaded once per (image, colour space).
        var model = Model(name: url.deletingPathExtension().lastPathComponent, scale: scale)
        let textures = arr("textures"), images = arr("images")
        var loaded: [String: MTLTexture] = [:]
        func map(_ info: Any?, srgb: Bool) throws -> MTLTexture? {
            guard let info = info as? [String: Any], let ti = int(info["index"]), ti < textures.count else { return nil }
            if let ext = info["extensions"] as? [String: Any], ext["KHR_texture_transform"] != nil { throw GLBError.unsupported("KHR_texture_transform") }
            let t = textures[ti]
            if let ext = t["extensions"] as? [String: Any], ext["KHR_texture_basisu"] != nil {
                throw GLBError.unsupported("KHR_texture_basisu; run the model through tools/prepare-assets.mjs")
            }
            guard let si = int(t["source"]), si < images.count else { return nil }
            let key = "\(si)|\(srgb)"
            if let have = loaded[key] { return have }
            let image = images[si]
            var made: MTLTexture?
            if let uri = image["uri"] as? String, uri.hasSuffix(".tex") {
                if let (tex, bytes) = texture(dir.appendingPathComponent(uri.removingPercentEncoding ?? uri), srgb) {
                    made = tex
                    model.gpuBytes += bytes
                }
            } else {
                var data: Data?
                if let uri = image["uri"] as? String {
                    data = dataURI(uri) ?? (try? Data(contentsOf: dir.appendingPathComponent(uri.removingPercentEncoding ?? uri)))
                } else if let bv = int(image["bufferView"]) {
                    data = try viewData(bv).0
                }
                if let data {
                    // The image's first row is the texture's row 0, as glTF's texture coordinates expect.
                    made = try? MTKTextureLoader(device: device).newTexture(data: data, options: [
                        .SRGB: srgb, .generateMipmaps: true,
                        .textureUsage: MTLTextureUsage.shaderRead.rawValue,
                        .textureStorageMode: MTLStorageMode.private.rawValue,
                        .origin: MTKTextureLoader.Origin.topLeft.rawValue,
                    ])
                    if let made { model.gpuBytes += made.width * made.height * 4 * 4 / 3 }
                }
            }
            if made == nil { NSLog("Hangar: %@: image %d could not be loaded", url.lastPathComponent, si) }
            loaded[key] = made
            return made
        }

        var materials: [ModelMaterial] = []
        for m in arr("materials") {
            var out = ModelMaterial()
            out.name = m["name"] as? String ?? ""
            let pbr = (m["pbrMetallicRoughness"] as? [String: Any]) ?? [:]
            if let f = floats(pbr["baseColorFactor"]), f.count == 4 { out.baseColorFactor = V4(f[0], f[1], f[2], f[3]) }
            out.metallicFactor = flt(pbr["metallicFactor"]) ?? 1
            out.roughnessFactor = flt(pbr["roughnessFactor"]) ?? 1
            if let f = floats(m["emissiveFactor"]), f.count == 3 { out.emissiveFactor = V3(f[0], f[1], f[2]) }
            if let ext = m["extensions"] as? [String: Any], let es = ext["KHR_materials_emissive_strength"] as? [String: Any], let k = flt(es["emissiveStrength"]) {
                out.emissiveFactor *= k
            }
            out.doubleSided = (m["doubleSided"] as? NSNumber)?.boolValue ?? false
            switch m["alphaMode"] as? String {
            case "MASK": out.alphaMode = .mask
            case "BLEND": out.alphaMode = .blend
            default: out.alphaMode = .opaque
            }
            out.alphaCutoff = flt(m["alphaCutoff"]) ?? 0.5
            out.baseColor = try map(pbr["baseColorTexture"], srgb: true)
            out.metallicRoughness = try map(pbr["metallicRoughnessTexture"], srgb: false)
            out.normal = try map(m["normalTexture"], srgb: false)
            out.normalScale = flt((m["normalTexture"] as? [String: Any])?["scale"]) ?? 1
            out.occlusion = try map(m["occlusionTexture"], srgb: false)
            out.occlusionStrength = flt((m["occlusionTexture"] as? [String: Any])?["strength"]) ?? 1
            out.emissive = try map(m["emissiveTexture"], srgb: true)
            materials.append(out)
        }

        // Meshes, read once each (a mesh may hang on several nodes).
        let meshes = arr("meshes")
        var meshParts: [Int: [(String, MeshData, ModelMaterial)]] = [:]
        func parts(ofMesh mi: Int) throws -> [(String, MeshData, ModelMaterial)] {
            if let have = meshParts[mi] { return have }
            var out: [(String, MeshData, ModelMaterial)] = []
            let mesh = meshes[mi]
            for (pi, p) in ((mesh["primitives"] as? [[String: Any]]) ?? []).enumerated() {
                if let ext = p["extensions"] as? [String: Any], !ext.isEmpty { throw GLBError.unsupported("primitive extensions \(ext.keys.sorted())") }
                guard (int(p["mode"]) ?? 4) == 4 else { continue } // triangles only
                guard let attrs = p["attributes"] as? [String: Any], let pa = int(attrs["POSITION"]) else { continue }
                var m = MeshData()
                let (pos, pn) = try read(pa)
                guard pn == 3 else { throw GLBError.malformed("POSITION is not a VEC3") }
                m.positions = stride(from: 0, to: pos.count, by: 3).map { V3(pos[$0], pos[$0 + 1], pos[$0 + 2]) }
                if let ua = int(attrs["TEXCOORD_0"]) {
                    let (uv, un) = try read(ua)
                    if un == 2 { m.uvs = stride(from: 0, to: uv.count, by: 2).map { V2(uv[$0], uv[$0 + 1]) } }
                }
                if m.uvs.count != m.positions.count { m.uvs = [V2](repeating: .zero, count: m.positions.count) }
                if let ia = int(p["indices"]) { m.indices = try readIndices(ia) } else { m.indices = (0..<UInt32(m.positions.count)).map { $0 } }
                m.indices.removeLast(m.indices.count % 3)
                if m.indices.contains(where: { $0 >= UInt32(m.positions.count) }) { throw GLBError.malformed("an index past the last vertex") }
                if let na = int(attrs["NORMAL"]), case let (nrm, nn) = try read(na), nn == 3, nrm.count == pos.count {
                    // Quantised normals come back a little short or long of a unit.
                    m.normals = stride(from: 0, to: nrm.count, by: 3).map {
                        let v = V3(nrm[$0], nrm[$0 + 1], nrm[$0 + 2])
                        return v.lengthSquared > 1e-12 ? simd_normalize(v) : V3(0, 1, 0)
                    }
                } else {
                    m.computeVertexNormals()
                }
                let material = int(p["material"]).flatMap { $0 < materials.count ? materials[$0] : nil } ?? ModelMaterial()
                let name = (mesh["name"] as? String ?? "mesh\(mi)") + (pi > 0 ? ".\(pi)" : "")
                out.append((name, m, material))
            }
            meshParts[mi] = out
            return out
        }

        // The scene's nodes, flattened.
        let nodes = arr("nodes")
        func local(_ n: [String: Any]) -> simd_float4x4 {
            if let m = floats(n["matrix"]), m.count == 16 {
                return simd_float4x4(columns: (V4(m[0], m[1], m[2], m[3]), V4(m[4], m[5], m[6], m[7]), V4(m[8], m[9], m[10], m[11]), V4(m[12], m[13], m[14], m[15])))
            }
            var t = V3.zero, s = V3(1, 1, 1), q = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
            if let v = floats(n["translation"]), v.count == 3 { t = V3(v[0], v[1], v[2]) }
            if let v = floats(n["scale"]), v.count == 3 { s = V3(v[0], v[1], v[2]) }
            if let v = floats(n["rotation"]), v.count == 4 { q = simd_normalize(simd_quatf(ix: v[0], iy: v[1], iz: v[2], r: v[3])) }
            return simd_float4x4(translation: t) * simd_float4x4(q) * simd_float4x4(scale: s)
        }
        func visit(_ ni: Int, _ parent: simd_float4x4, _ depth: Int) throws {
            guard ni < nodes.count, depth < 64 else { return }
            let n = nodes[ni]
            let world = parent * local(n)
            if let mi = int(n["mesh"]), mi < meshes.count {
                for (name, mesh, material) in try parts(ofMesh: mi) {
                    model.parts.append(ModelPart(name: (n["name"] as? String).map { "\($0)/\(name)" } ?? name, mesh: mesh, matrix: world, material: material))
                }
            }
            for c in (n["children"] as? [Any]) ?? [] { if let ci = int(c) { try visit(ci, world, depth + 1) } }
        }
        let scenes = arr("scenes")
        let rootMatrix = simd_float4x4(scale: V3(scale, scale, scale))
        if !scenes.isEmpty {
            let si = min(int(g["scene"]) ?? 0, scenes.count - 1)
            for r in (scenes[si]["nodes"] as? [Any]) ?? [] { if let ri = int(r) { try visit(ri, rootMatrix, 0) } }
        } else {
            // No scene: every node that is nobody's child is a root.
            var child = Set<Int>()
            for n in nodes { for c in (n["children"] as? [Any]) ?? [] { if let ci = int(c) { child.insert(ci) } } }
            for i in nodes.indices where !child.contains(i) { try visit(i, rootMatrix, 0) }
        }

        var lo = V3(repeating: .infinity), hi = V3(repeating: -.infinity)
        for p in model.parts {
            for v in p.mesh.positions {
                let w = p.matrix * V4(v, 1)
                lo = simd_min(lo, V3(w.x, w.y, w.z)); hi = simd_max(hi, V3(w.x, w.y, w.z))
            }
        }
        if lo.x <= hi.x { model.boundsMin = lo; model.boundsMax = hi }
        return model
    }

    /// The bytes of a base64 `data:` URI, or nil if `uri` isn't one.
    private static func dataURI(_ uri: String) -> Data? {
        guard uri.hasPrefix("data:"), let comma = uri.firstIndex(of: ",") else { return nil }
        return Data(base64Encoded: String(uri[uri.index(after: comma)...]))
    }
}

private extension Data {
    func u32(_ offset: Int) -> UInt32 {
        withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
    }
}
