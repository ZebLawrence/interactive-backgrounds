import Foundation

// The asset job list checked against hangar/tests/assetjobs.test.mjs, and the manifest against the transcoded
// files (the native half of hangar/tests/manifest.test.mjs: the web files themselves are that test's business).
extension SelfTest {
    static func assets() {
        section("assetjobs")
        func maps(_ s: String) -> [String: String] { ["color": "\(s)/c", "normal": "\(s)/n", "orm": "\(s)/o", "height": "\(s)/h"] }
        var manifest = Manifest()
        manifest.materials = ["a", "b", "c"].map { ("mat:\($0)", ManifestMaterial(tile: 2, maps: maps($0))) }
        manifest.models = [("barrel", ManifestModel(file: "m/barrel.glb", scale: 2))]
        manifest.images = [("mars", ManifestImage(file: "i/mars.ktx2"))]

        // without priority, items keep manifest order: materials, models, images
        equal("manifest order", manifestItems(manifest).map { $0.name }, ["mat:a", "mat:b", "mat:c", "barrel", "mars"])

        // priority items come first in the order given, the rest keep manifest order
        equal("priority order", manifestItems(manifest, ["mars", "mat:c", "nonexistent"]).map { "\($0.kind):\($0.name)" },
              ["image:mars", "material:mat:c", "material:mat:a", "material:mat:b", "model:barrel"])

        // jobs list every file once, priority files first, tagged with their item
        let jobs = manifestJobs(manifest, ["mat:b"])
        equal("job count", jobs.count, 3 * 4 + 1 + 1)
        equal("priority files first", jobs.prefix(4).map { $0.key }, ["mat:b.color", "mat:b.normal", "mat:b.orm", "mat:b.height"])
        check("priority files are item 0", jobs.prefix(4).allSatisfy { $0.item == 0 })
        let model = jobs.first { $0.kind == "model" }
        check("model job", model?.key == "barrel" && model?.path == "m/barrel.glb" && model?.scale == 2)
        equal("image job's map", jobs.first { $0.key == "image.mars" }?.map, "image")

        // an empty or missing manifest gives no jobs
        check("empty manifest", manifestJobs(Manifest()).isEmpty)
        check("missing manifest", manifestJobs(nil).isEmpty)

        // progress is weighted by bytes, not by file count
        var files = [FileProgress(loaded: 100, total: 100, done: true), FileProgress(loaded: 0, total: 900, done: false)]
        close("progress by bytes", progressFraction(files), 0.1)
        files[1].loaded = 450
        close("progress half way", progressFraction(files), 0.55)

        // unsized files weigh the mean known size; finished files are complete; never reaches 1 early
        close("unsized files", progressFraction([FileProgress(loaded: 0, total: 0, done: true), FileProgress(loaded: 0, total: 0, done: false)]), 0.5)
        let f = progressFraction([FileProgress(loaded: 200, total: 200, done: false)])
        check("never 1 early", f < 1 && f >= 0.98)
        close("no files", progressFraction([]), 1)

        section("manifest")
        let assets = Assets.shared
        let m = assets.manifest
        check("manifest has materials, models and images", !m.materials.isEmpty && !m.models.isEmpty && !m.images.isEmpty)
        // The order of the file, which the load order follows (JSONSerialization would have lost it).
        equal("materials in file order", m.materials.first?.tag, "mat:computer")
        equal("models in file order", m.models.map { $0.name }, ["drum-blue", "drum-red", "power-box"])
        equal("images in file order", m.images.map { $0.name }, ["mars", "milkyway", "ground-albedo", "ground-normal"])
        check("ground maps clamp, the ground normal is linear",
              m.image("ground-albedo")?.clamp == true && m.image("ground-albedo")?.linear == false
              && m.image("ground-normal")?.clamp == true && m.image("ground-normal")?.linear == true && m.image("mars")?.clamp == false)
        for (tag, e) in m.materials {
            // every material has colour, normal, orm and height maps
            for k in MAP_KEYS { check("\(tag): has a \(k) map", e.maps[k] != nil) }
            check("\(tag): tile \(e.tile)", e.tile.isFinite && e.tile > 0)
        }
        equal("priority items first",
              manifestItems(m, Assets.priority).prefix(Assets.priority.count).map { $0.name }, Assets.priority)
        equal("texture key", Assets.key(forPath: "assets/materials/steel/color.ktx2"), "materials/steel/color")

        // Every file the manifest references has its transcoded copy, a real one.
        guard let root = assets.root else { check("the transcoded assets were found (run tools/prepare-assets.sh)", false); return }
        let MIN_BYTES = 16 * 1024 // smaller than any real 2K map or model: catches empty or truncated outputs
        func head(_ u: URL, _ n: Int) -> Data? { (try? FileHandle(forReadingFrom: u)).flatMap { h in defer { try? h.close() }; return try? h.read(upToCount: n) } }
        func u32(_ d: Data, _ o: Int) -> Int { Int(d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt32.self) }) }
        func size(_ u: URL) -> Int { ((try? FileManager.default.attributesOfItem(atPath: u.path)[.size]) as? NSNumber)?.intValue ?? -1 }
        for job in manifestJobs(m) where job.key != "image.milkyway" {
            let key = Assets.key(forPath: job.path)
            let url = root.appendingPathComponent(key + (job.kind == "model" ? ".glb" : ".tex"))
            let bytes = size(url)
            check("\(job.key): \(url.lastPathComponent) exists and is not truncated (\(bytes) bytes)", bytes >= MIN_BYTES)
            guard bytes >= MIN_BYTES, let h = head(url, 32) else { continue }
            if job.kind == "model" {
                check("\(job.key): binary glTF 2 whose header length matches the file",
                      String(decoding: h.prefix(4), as: UTF8.self) == "glTF" && u32(h, 4) == 2 && u32(h, 8) == bytes)
            } else {
                let w = u32(h, 8), hgt = u32(h, 12), levels = u32(h, 16), format = u32(h, 20), srgb = u32(h, 24) & 1 == 1
                check("\(job.key): a .tex file", String(decoding: h.prefix(8), as: UTF8.self) == "HGRTEX01")
                check("\(job.key): full mip chain (\(w) x \(hgt), \(levels) levels)", w > 0 && hgt > 0 && levels == Int(log2(Double(max(w, hgt)))) + 1)
                check("\(job.key): height maps are EAC R11, the rest ASTC 4x4", format == (job.map == "height" ? 2 : 1))
                check("\(job.key): sRGB only for colour and non-linear images", srgb == ((job.map == "color" || job.map == "image") && !job.linear))
                // tile gives at least 1024 px per metre, from each map's real pixel width
                if let tile = m.material(String(job.key.prefix { $0 != "." }))?.tile {
                    check("\(job.key): \(Double(w) / tile) px per metre", Double(w) / tile >= 1024)
                }
            }
        }
        check("the shared Milky Way map (assets/sky/tools/prepare-macos.sh)", assets.dataURL("milkyway.astc") != nil)
        for name in ["e1m1.json", "ground.bin", "stars.bin"] { check("data file \(name)", assets.dataURL(name) != nil) }
    }
}
