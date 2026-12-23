import Foundation
import Metal
import simd

// Hangar — Asset loader, standing in for the web version's assets.js: the scanned material maps, the images
// (Mars, the ground) and the models listed in assets/manifest.json.
//
// The web page fetches KTX2 files and transcodes them in a worker as they arrive. Here the transcoding was
// done at build time (tools/prepare-assets.mjs): every map is a `.tex` file of ASTC 4x4 (or EAC R11 for the
// one-channel height maps) blocks with its full mip chain, which the GPU samples as it is, and every model a
// plain GLB (`GLB.swift`). Loading one is mapping the file and one blit per mip level, so the whole set takes
// well under a second; it still happens off the main thread and in the web version's priority order, the
// scene taking each item as it lands (`onItem`), because nothing should ever wait on 400 MB of files.
//
// Keys. A texture is known by its manifest path without `assets/` and the extension ("materials/steel/color",
// "images/mars"); `texture(_:)` also takes the web version's keys ("mat:steel.color", "image.mars").
// A file that fails resolves to a neutral 1 x 1 stand-in (mid-grey colour, flat normal, AO 1 / roughness 0.7 /
// metalness 0, mid height, or an empty model) and is listed in `failures`; loading as a whole never fails.
//
// Orientation: a `.tex` keeps the KTX2's row order and three.js uploads a KTX2 unflipped, so the shaders
// sample these textures at the web version's `uv` directly (no `tv()` flip): the material maps, Mars and the
// ground maps were encoded bottom row first to suit the level's v-up UVs; the models' maps top row first to
// suit glTF's v-down UVs.
//
// Wrapping is the sampler's business, not the texture's: material maps repeat both ways; an image clamps in
// v, and in u too if its manifest entry says `clamp` (the ground maps; Mars and the Milky Way wrap in u).

/// A material's four maps (any of them may be a 1 x 1 stand-in; see `Assets.isFallback`).
struct MaterialMaps {
    var color: MTLTexture
    var normal: MTLTexture
    var orm: MTLTexture
    var height: MTLTexture
}

final class Assets {
    static let shared = Assets()

    /// Loaded first: the level's own surfaces (the start room is brown panels, steel and concrete), then the
    /// sky, so the walk starts looking right; props and the trim/variety sets follow. (app.js's ASSET_PRIORITY.)
    static let priority = ["mat:panel-brown", "mat:steel", "mat:concrete", "mat:computer", "mat:regolith", "mars", "milkyway", "ground-normal", "ground-albedo"]

    /// assets/manifest.json (empty if it could not be read; `failures` then names it).
    let manifest: Manifest
    /// Where the transcoded files are (`materials/`, `images/`, `models/`), or nil if they were not found.
    let root: URL?

    /// Called on the main queue as each item completes: kind "material", "model" or "image", and its name
    /// (a material tag, a model name, an image name). Fetch it with `material(_:)`, `model(_:)` or `image(_:)`.
    var onItem: ((_ kind: String, _ name: String) -> Void)?
    /// Called on the main queue with the fraction of bytes loaded (it never steps backwards).
    var onProgress: ((Double) -> Void)?

    private let device: MTLDevice
    private let commands: MTLCommandQueue
    private let lock = NSCondition()
    private let work = DispatchQueue(label: "hangar.assets", qos: .userInitiated)
    private var textures: [String: MTLTexture] = [:]
    private var models: [String: Model] = [:]
    private var fallbackKeys: Set<String> = []
    private var fallbacks: [String: MTLTexture] = [:]
    private var settled: Set<String> = []       // "kind:name" of the items handed out
    private var started = false
    private var finished = false
    private var bytes = 0
    private var shown = 0.0
    private var failed: [String] = []
    private let dataDirs: [URL]

    // MARK: - Finding the files

    private init() {
        // GPU.shared compiles the shaders; touching it here keeps that on whichever thread asked first.
        device = GPU.shared.device
        commands = GPU.shared.queue
        let fm = FileManager.default
        let args = CommandLine.arguments
        func isDir(_ u: URL) -> Bool { var d: ObjCBool = false; return fm.fileExists(atPath: u.path, isDirectory: &d) && d.boolValue }

        // The repository, when run from a checkout (`.build/release/Hangar --render ...`): the nearest folder
        // above the executable or the working directory that holds hangar/html/data.
        var repo: URL?
        let starts = [Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent(), URL(fileURLWithPath: fm.currentDirectoryPath)]
        search: for start in starts.compactMap({ $0 }) {
            var dir = start
            for _ in 0..<12 {
                if isDir(dir.appendingPathComponent("hangar/html/data")) { repo = dir; break search }
                let up = dir.deletingLastPathComponent()
                if up.path == dir.path { break }
                dir = up
            }
        }

        // The transcoded files: `--assets <dir>`, the app bundle's Resources/assets, or the checkout's cache.
        var roots: [URL] = []
        if let i = args.firstIndex(of: "--assets"), i + 1 < args.count { roots.append(URL(fileURLWithPath: args[i + 1])) }
        if let r = Bundle.main.resourceURL { roots.append(r.appendingPathComponent("assets")) }
        if let repo { roots.append(repo.appendingPathComponent("hangar/swift/assets-cache")) }
        root = roots.first { isDir($0.appendingPathComponent("materials")) || isDir($0.appendingPathComponent("images")) }

        // The plain data files (the level, the terrain heights, the star catalogue, the shared Milky Way map)
        // and the manifest: the bundle's Resources, or where the checkout keeps each.
        var dirs: [URL] = []
        if let i = args.firstIndex(of: "--assets"), i + 1 < args.count { dirs.append(URL(fileURLWithPath: args[i + 1])) }
        if let r = Bundle.main.resourceURL { dirs.append(r) }
        if let repo {
            dirs += ["hangar/html/data", "hangar/html/assets", "assets/sky/build", "hangar/swift/assets-cache"].map { repo.appendingPathComponent($0) }
        }
        dataDirs = dirs

        var loadedManifest: Manifest?
        for d in dirs {
            if let data = try? Data(contentsOf: d.appendingPathComponent("manifest.json")), let m = Manifest(json: data) { loadedManifest = m; break }
        }
        if loadedManifest == nil {
            NSLog("Hangar: could not load the asset manifest")
            failed.append("assets/manifest.json")
        }
        if root == nil { NSLog("Hangar: the transcoded assets were not found (run hangar/swift/tools/prepare-assets.sh, or pass --assets <dir>)") }
        manifest = loadedManifest ?? Manifest()
    }

    /// A plain data file by name: "e1m1.json", "ground.bin", "stars.bin", "milkyway.astc", "manifest.json", "ltc.bin".
    func dataURL(_ name: String) -> URL? {
        for d in dataDirs {
            let u = d.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return nil
    }

    /// Manifest path "assets/materials/steel/color.ktx2" -> texture key "materials/steel/color".
    static func key(forPath path: String) -> String {
        var p = path.hasPrefix("assets/") ? String(path.dropFirst(7)) : path
        if let dot = p.lastIndex(of: "."), p[dot...].firstIndex(of: "/") == nil { p = String(p[..<dot]) }
        return p
    }

    /// Either kind of texture key -> the path kind ("mat:steel.color" -> "materials/steel/color").
    private func canonical(_ key: String) -> String {
        if key.hasPrefix("image.") {
            if let e = manifest.image(String(key.dropFirst(6))) { return Assets.key(forPath: e.file) }
        } else if key.hasPrefix("mat:"), let dot = key.lastIndex(of: ".") {
            if let p = manifest.material(String(key[..<dot]))?.maps[String(key[key.index(after: dot)...])] { return Assets.key(forPath: p) }
        }
        return key
    }

    // MARK: - What has been loaded

    /// A loaded texture (or the stand-in a failed one resolved to), nil until its file has been read.
    func texture(_ key: String) -> MTLTexture? {
        let k = canonical(key)
        lock.lock(); defer { lock.unlock() }
        return textures[k]
    }

    /// Is this texture a 1 x 1 stand-in for a file that could not be loaded?
    func isFallback(_ key: String) -> Bool {
        let k = canonical(key)
        lock.lock(); defer { lock.unlock() }
        return fallbackKeys.contains(k)
    }

    /// A material's four maps, once all of them have settled (nil before that, and for an unknown tag).
    func material(_ tag: String) -> MaterialMaps? {
        guard let m = manifest.material(tag) else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard settled.contains("material:\(tag)") else { return nil }
        func map(_ kind: String) -> MTLTexture { m.maps[kind].flatMap { textures[Assets.key(forPath: $0)] } ?? fallbackLocked(kind) }
        return MaterialMaps(color: map("color"), normal: map("normal"), orm: map("orm"), height: map("height"))
    }

    /// An image ("mars", "ground-albedo", "ground-normal", "milkyway") once loaded.
    func image(_ name: String) -> MTLTexture? { texture("image.\(name)") }

    /// A loaded model (an empty one, `isFallback`, if its file failed), nil until then.
    func model(_ key: String) -> Model? {
        lock.lock(); defer { lock.unlock() }
        return models[key]
    }

    /// The manifest paths that could not be loaded.
    var failures: [String] { lock.lock(); defer { lock.unlock() }; return failed }
    /// Bytes of texture on the GPU so far (every mip level of every map and of the models' maps).
    var gpuBytes: Int { lock.lock(); defer { lock.unlock() }; return bytes }
    /// The fraction of bytes loaded, 0...1.
    var progress: Double { lock.lock(); defer { lock.unlock() }; return finished ? 1 : shown }
    /// Has every file settled?
    var done: Bool { lock.lock(); defer { lock.unlock() }; return finished }

    // MARK: - Stand-ins

    // Stand-in texel per map kind (RGBA8). orm = AO 1, roughness 0.7, metalness 0.
    private static let FALLBACK: [String: [UInt8]] = [
        "color": [128, 128, 128, 255],
        "normal": [128, 128, 255, 255],
        "orm": [255, 179, 0, 255],
        "height": [128, 128, 128, 255],
        "image": [128, 128, 128, 255],
    ]

    /// A 1 x 1 texture of the neutral value for this map kind ("color", "normal", "orm", "height", "image");
    /// sRGB for colour and images, as the web version's `fallbackTexture`.
    func fallbackTexture(_ kind: String) -> MTLTexture {
        lock.lock(); defer { lock.unlock() }
        return fallbackLocked(kind)
    }

    private func fallbackLocked(_ kind: String) -> MTLTexture {
        if let t = fallbacks[kind] { return t }
        let srgb = kind == "color" || kind == "image"
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: srgb ? .rgba8Unorm_srgb : .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        d.usage = .shaderRead
        d.storageMode = .shared
        let t = device.makeTexture(descriptor: d)!
        var px = Assets.FALLBACK[kind] ?? Assets.FALLBACK["color"]!
        t.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &px, bytesPerRow: 4)
        t.label = "fallback.\(kind)"
        fallbacks[kind] = t
        return t
    }

    // MARK: - Loading

    /// Start loading everything in the background, `priority` items first (material tags, model names, image
    /// names). Does nothing if loading has already started. `onItem` fires on the main queue per item.
    func start(priority: [String] = Assets.priority) {
        lock.lock()
        if started { lock.unlock(); return }
        started = true
        lock.unlock()
        work.async { self.run(priority, synchronous: false) }
    }

    /// Load everything now, on this thread (the headless renders, which must come out the same every time).
    /// `onItem` and `onProgress` are called directly. If a background load is already running, waits for it.
    func loadAll(priority: [String] = Assets.priority) {
        lock.lock()
        if started {
            while !finished { lock.wait() }
            lock.unlock()
            return
        }
        started = true
        lock.unlock()
        run(priority, synchronous: true)
    }

    /// Block until the named items (material tags, model names, image names) have settled, or `timeout`
    /// seconds have passed: the first area's surfaces, before the first frame. Returns whether they all did.
    /// Do not call it on the main thread expecting `onItem` to have run: those are delivered afterwards.
    @discardableResult func wait(for names: [String], timeout: TimeInterval = 10) -> Bool {
        let want = manifestItems(manifest, []).filter { names.contains($0.name) }.map { "\($0.kind):\($0.name)" }
        let until = Date().addingTimeInterval(timeout)
        lock.lock(); defer { lock.unlock() }
        while !want.allSatisfy({ settled.contains($0) }) {
            if !lock.wait(until: until) { return false }
        }
        return true
    }

    /// Where a manifest path's transcoded file is: `.ktx2` became `.tex`; the Milky Way is the shared
    /// milkyway.astc every app uses (assets/sky), not a file of this cache.
    private func fileURL(_ job: AssetJob) -> URL? {
        if job.key == "image.milkyway" { return dataURL("milkyway.astc") }
        guard let root else { return nil }
        let key = Assets.key(forPath: job.path)
        return root.appendingPathComponent(key + (job.kind == "model" ? ".glb" : ".tex"))
    }

    private func run(_ priority: [String], synchronous: Bool) {
        let items = manifestItems(manifest, priority)
        let jobs = items.enumerated().flatMap { i, item in item.files.map { f -> AssetJob in var j = f; j.item = i; return j } }
        // Byte-weighted progress (see progressFraction); here every size is known before anything is read.
        var prog = jobs.map { job -> FileProgress in
            let size = fileURL(job).flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? NSNumber }?.doubleValue ?? 0
            return FileProgress(loaded: 0, total: size, done: false)
        }
        func deliver(_ body: @escaping () -> Void) { if synchronous { body() } else { DispatchQueue.main.async(execute: body) } }
        func report() {
            lock.lock()
            // Never step backwards.
            shown = max(shown, progressFraction(prog))
            let f = shown
            lock.unlock()
            deliver { self.onProgress?(f) }
        }
        report()

        // An item is handed to onItem once all of its files have settled (loaded or stood in).
        var left = items.map { $0.files.count }
        for (i, job) in jobs.enumerated() {
            let key = Assets.key(forPath: job.path)
            if job.kind == "texture" {
                // Colour maps and images are sRGB unless the manifest marks the image linear; the file says
                // the same (the build checked the KTX2's transfer function against this rule).
                let srgb = (job.map == "color" || job.map == "image") && !job.linear
                let loaded = fileURL(job).flatMap { TextureFile.load($0, srgb: srgb, device: device, queue: commands) }
                lock.lock()
                if let (t, n) = loaded {
                    t.label = job.key
                    textures[key] = t
                    bytes += n
                } else {
                    NSLog("Hangar: could not load %@", job.path)
                    failed.append(job.path)
                    textures[key] = fallbackLocked(job.map ?? "color")
                    fallbackKeys.insert(key)
                }
                lock.unlock()
            } else {
                var model: Model?
                if let url = fileURL(job) {
                    do {
                        model = try GLB.load(url, scale: Float(job.scale ?? 1), device: device) { u, srgb in
                            TextureFile.load(u, srgb: srgb, device: self.device, queue: self.commands)
                        }
                        model?.name = job.key
                    } catch {
                        NSLog("Hangar: %@: %@", job.path, String(describing: error))
                    }
                }
                lock.lock()
                if let model {
                    models[job.key] = model
                    bytes += model.gpuBytes
                } else {
                    NSLog("Hangar: could not load %@", job.path)
                    failed.append(job.path)
                    models[job.key] = Model(name: job.key, scale: Float(job.scale ?? 1), isFallback: true)
                }
                lock.unlock()
            }
            prog[i].done = true
            report()
            left[job.item] -= 1
            if left[job.item] == 0 {
                let item = items[job.item]
                lock.lock()
                settled.insert("\(item.kind):\(item.name)")
                lock.broadcast()
                lock.unlock()
                deliver { self.onItem?(item.kind, item.name) }
            }
        }
        lock.lock()
        finished = true
        lock.broadcast()
        lock.unlock()
        deliver { self.onProgress?(1) }
    }
}

/// The transcoded texture files.
///
/// `.tex` (tools/prepare-assets.mjs), little-endian: "HGRTEX01"; uint32 width, height, levels; uint32 format
/// (1 = ASTC 4x4, 2 = EAC R11); uint32 flags (bit 0 = sRGB); uint32 0; then per level uint32 offset and byte
/// count; then the levels' blocks, each on a 16-byte boundary. Row 0 is the KTX2's row 0.
///
/// milkyway.astc (assets/sky/tools/milkyway-astc.mjs), which every app shares: "MWASTC01"; uint32 width,
/// height, levels; then per level a uint32 byte count and that many bytes of ASTC 4x4 blocks.
enum TextureFile {
    /// Map the file and copy each level's blocks into a GPU-private texture. Returns it with its size in bytes
    /// on the GPU. `srgb` is used for a file that does not say (the Milky Way); a `.tex` carries its own flag.
    static func load(_ url: URL, srgb: Bool, device: MTLDevice, queue: MTLCommandQueue) -> (MTLTexture, Int)? {
        // The file is mapped, not read, and the blit copies straight out of the mapping: nothing is held twice.
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size >= 32 else { return nil }
        let size = Int(st.st_size), page = Int(getpagesize())
        let mapped = (size + page - 1) / page * page
        // Private and writable (copy-on-write, never written): Metal wants pages it may treat as its own.
        guard let base = mmap(nil, mapped, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0), base != MAP_FAILED else { return nil }
        var owned = false
        defer { if !owned { munmap(base, mapped) } }
        func u32(_ o: Int) -> Int { Int(base.loadUnaligned(fromByteOffset: o, as: UInt32.self)) }

        let magic = String(decoding: UnsafeRawBufferPointer(start: base, count: 8), as: UTF8.self)
        var levels: [(offset: Int, count: Int)] = []
        var format = MTLPixelFormat.astc_4x4_ldr, blockBytes = 16
        let w = u32(8), h = u32(12), n = u32(16)
        guard w > 0, h > 0, n > 0, n <= 16 else { return nil }
        if magic == "HGRTEX01" {
            let isSRGB = u32(24) & 1 == 1
            switch u32(20) {
            case 1: format = isSRGB ? .astc_4x4_srgb : .astc_4x4_ldr
            case 2: format = .eac_r11Unorm; blockBytes = 8
            default: return nil
            }
            guard 32 + n * 8 <= size else { return nil }
            for i in 0..<n { levels.append((u32(32 + i * 8), u32(36 + i * 8))) }
        } else if magic == "MWASTC01" {
            format = srgb ? .astc_4x4_srgb : .astc_4x4_ldr
            var o = 20
            for _ in 0..<n {
                guard o + 4 <= size else { return nil }
                let c = u32(o)
                levels.append((o + 4, c))
                o += 4 + c
            }
        } else {
            return nil
        }

        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: n > 1)
        d.mipmapLevelCount = n
        d.usage = .shaderRead
        d.storageMode = .private
        guard let texture = device.makeTexture(descriptor: d),
              let source = device.makeBuffer(bytesNoCopy: base, length: mapped, options: .storageModeShared, deallocator: { p, len in munmap(p, len) }),
              let cb = queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() else { return nil }
        owned = true
        var total = 0
        for (i, level) in levels.enumerated() {
            let lw = max(1, w >> i), lh = max(1, h >> i)
            let rowBytes = (lw + 3) / 4 * blockBytes, imageBytes = rowBytes * ((lh + 3) / 4)
            guard level.count == imageBytes, level.offset + imageBytes <= size else { blit.endEncoding(); return nil }
            var buffer = source, offset = level.offset
            if offset % blockBytes != 0 {
                // A level that does not start on a block boundary of the file (milkyway.astc) goes by way of a copy.
                guard let copy = device.makeBuffer(bytes: base + offset, length: imageBytes, options: .storageModeShared) else { blit.endEncoding(); return nil }
                buffer = copy
                offset = 0
            }
            blit.copy(from: buffer, sourceOffset: offset, sourceBytesPerRow: rowBytes, sourceBytesPerImage: imageBytes,
                      sourceSize: MTLSize(width: lw, height: lh, depth: 1), to: texture, destinationSlice: 0,
                      destinationLevel: i, destinationOrigin: MTLOrigin())
            total += imageBytes
        }
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        return cb.status == .completed ? (texture, total) : nil
    }
}
