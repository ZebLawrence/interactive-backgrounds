import Foundation

// Hangar — Asset job list, as the web version's assetjobs.js (pure: no Metal). Turns the manifest into the
// files to load, grouped by item (a material's four maps, a model, an image) and ordered so priority items
// come first.

let MAP_KEYS = ["color", "normal", "orm", "height"]

/// One material of the manifest: its tile size in metres and its maps' paths (relative to hangar/html/).
struct ManifestMaterial {
    var tile: Double = 2
    var maps: [String: String] = [:]
    var name = "", source = "", author = "", license = ""
}

struct ManifestModel {
    var file: String
    var scale: Double = 1
    var name = "", source = "", author = "", license = ""
}

/// `linear` (a normal map, say) skips the sRGB decode; `clamp` stops it wrapping (a map of one place).
struct ManifestImage {
    var file: String
    var linear = false
    var clamp = false
    var name = "", source = "", author = "", license = ""
}

/// assets/manifest.json. The sections are arrays in the file's order (a JavaScript object keeps its keys in
/// insertion order and the load order follows it; a Swift dictionary would not).
struct Manifest {
    var materials: [(tag: String, entry: ManifestMaterial)] = []
    var models: [(name: String, entry: ManifestModel)] = []
    var images: [(name: String, entry: ManifestImage)] = []

    func material(_ tag: String) -> ManifestMaterial? { materials.first { $0.tag == tag }?.entry }
    func model(_ name: String) -> ManifestModel? { models.first { $0.name == name }?.entry }
    func image(_ name: String) -> ManifestImage? { images.first { $0.name == name }?.entry }

    init() {}

    /// Parse the manifest's JSON text. JSONSerialization loses the order of an object's keys, so each
    /// section's keys are put back in the order they appear in the text.
    init?(json data: Data) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        func ordered(_ section: String) -> [(String, [String: Any])] {
            guard let dict = root[section] as? [String: Any] else { return [] }
            let from = text.range(of: "\"\(section)\"")?.upperBound ?? text.startIndex
            func position(_ key: String) -> String.Index {
                let escaped = key.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "/", with: "\\/")
                return text.range(of: "\"\(key)\"", range: from..<text.endIndex)?.lowerBound
                    ?? text.range(of: "\"\(escaped)\"", range: from..<text.endIndex)?.lowerBound ?? text.endIndex
            }
            var found: [(at: String.Index, key: String, entry: [String: Any])] = []
            for (k, v) in dict { if let e = v as? [String: Any] { found.append((position(k), k, e)) } }
            found.sort { a, b in a.at != b.at ? a.at < b.at : a.key < b.key }
            return found.map { ($0.key, $0.entry) }
        }
        func s(_ e: [String: Any], _ k: String) -> String { e[k] as? String ?? "" }
        func n(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
        func b(_ v: Any?) -> Bool { (v as? NSNumber)?.boolValue ?? false }
        for (tag, e) in ordered("materials") {
            var m = ManifestMaterial(tile: n(e["tile"]) ?? 2, maps: [:], name: s(e, "name"), source: s(e, "source"), author: s(e, "author"), license: s(e, "license"))
            for (k, v) in (e["maps"] as? [String: Any]) ?? [:] { if let p = v as? String { m.maps[k] = p } }
            materials.append((tag, m))
        }
        for (name, e) in ordered("models") {
            guard let file = e["file"] as? String else { continue }
            models.append((name, ManifestModel(file: file, scale: n(e["scale"]) ?? 1, name: s(e, "name"), source: s(e, "source"), author: s(e, "author"), license: s(e, "license"))))
        }
        for (name, e) in ordered("images") {
            guard let file = e["file"] as? String else { continue }
            images.append((name, ManifestImage(file: file, linear: b(e["linear"]), clamp: b(e["clamp"]), name: s(e, "name"), source: s(e, "source"), author: s(e, "author"), license: s(e, "license"))))
        }
    }
}

/// One file to load. `kind` "texture" or "model"; `key` is `<tag>.<map>` for a material map (`mat:steel.normal`),
/// `image.<name>` for an image, the model's name for a model; `map` is the map kind ("color", "normal", "orm",
/// "height" or "image"), nil for a model; `item` is the index of its item in the list (`manifestJobs` sets it).
struct AssetJob: Equatable {
    var kind: String
    var key: String
    var path: String
    var map: String? = nil
    var scale: Double? = nil
    var linear = false
    var clamp = false
    var item = 0
}

/// `kind` "material", "model" or "image".
struct AssetItem {
    var kind: String
    var name: String
    var files: [AssetJob]
}

/// The manifest's items in load order: `priority` names first, in the order given, then everything else in
/// manifest order. A priority name matches a material tag (`mat:steel`), a model name or an image name;
/// unknown names are ignored.
func manifestItems(_ manifest: Manifest?, _ priority: [String] = []) -> [AssetItem] {
    var items: [AssetItem] = []
    for (tag, m) in manifest?.materials ?? [] {
        let files = MAP_KEYS.filter { m.maps[$0] != nil }.map { map in AssetJob(kind: "texture", key: "\(tag).\(map)", path: m.maps[map]!, map: map) }
        items.append(AssetItem(kind: "material", name: tag, files: files))
    }
    for (name, m) in manifest?.models ?? [] {
        items.append(AssetItem(kind: "model", name: name, files: [AssetJob(kind: "model", key: name, path: m.file, scale: m.scale)]))
    }
    for (name, m) in manifest?.images ?? [] {
        // `linear` (a normal map, say) skips the sRGB decode; `clamp` stops it wrapping (a map of one place).
        items.append(AssetItem(kind: "image", name: name, files: [AssetJob(kind: "texture", key: "image.\(name)", path: m.file, map: "image", linear: m.linear, clamp: m.clamp)]))
    }
    var rank: [String: Int] = [:]
    for (i, name) in priority.enumerated() where rank[name] == nil { rank[name] = i }
    func r(_ it: AssetItem) -> Int { rank[it.name] ?? Int.max }
    // A stable sort, so non-priority items keep manifest order (sorting on (rank, index) makes it so whatever
    // the library's sort does).
    return items.enumerated().sorted { (r($0.element), $0.offset) < (r($1.element), $1.offset) }.map { $0.element }
}

/// Every file in load order (priority items' files first), each tagged with its item index.
func manifestJobs(_ manifest: Manifest?, _ priority: [String] = []) -> [AssetJob] {
    manifestItems(manifest, priority).enumerated().flatMap { i, item in
        item.files.map { f in var j = f; j.item = i; return j }
    }
}

/// One file's load state for `progressFraction`.
struct FileProgress {
    var loaded: Double = 0
    var total: Double = 0
    var done = false
}

/// Byte-weighted load fraction. `total` is 0 until a file's size is known. A file of unknown size weighs the
/// mean of the known sizes (or `guess` bytes before any size is known), so the bar doesn't jump when big files
/// report late. Finished files count as complete.
func progressFraction(_ files: [FileProgress], _ guess: Double = 4 * 1024 * 1024) -> Double {
    if files.isEmpty { return 1 }
    var known = 0.0, nKnown = 0.0
    for f in files where f.total > 0 { known += f.total; nKnown += 1 }
    let unit = nKnown > 0 ? known / nKnown : guess
    var got = 0.0, all = 0.0
    for f in files {
        let w = f.total > 0 ? f.total : unit
        all += w
        got += f.done ? w : min(f.total > 0 ? f.loaded : 0, w * 0.99)
    }
    return all > 0 ? got / all : 1
}
