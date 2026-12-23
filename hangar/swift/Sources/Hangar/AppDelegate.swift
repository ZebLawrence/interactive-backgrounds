import AppKit
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var windows: [WallpaperWindow] = []
    private var statusItem: NSStatusItem!
    private var clickMonitor: Any?
    private var keyMonitor: Any?
    private var screenSignature = ""
    private let settings = Settings.shared
    private let args = CommandLine.arguments
    private var isPreview: Bool { args.contains("--preview") || args.contains("--snapshot") }

    private func number(after flag: String, _ k: Int = 1) -> Double? {
        args.firstIndex(of: flag).flatMap { $0 + k < args.count ? Double(args[$0 + k]) : nil }
    }

    private func word(after flag: String, _ k: Int = 1) -> String? {
        args.firstIndex(of: flag).flatMap { $0 + k < args.count ? args[$0 + k] : nil }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // `--emergency` / `--noemergency` and `--low-power`, as the web version's `?emergency` / `?noemergency`
        // and `?lowpower`: they override the saved settings for testing.
        if args.contains("--emergency") { settings.emergencyOverride = true }
        if args.contains("--noemergency") { settings.emergencyOverride = false }
        if args.contains("--low-power") { settings.lowPowerOverride = true }
        if args.contains("--selftest") {
            // The pure modules against the web version's tests (hangar/tests).
            SelfTest.plans()
            SelfTest.walker()
            SelfTest.outside()
            SelfTest.assets()
            exit(SelfTest.summary())
        }
        if let path = word(after: "--render") {
            renderHeadless(to: path)
            exit(0)
        }
        // The scanned materials, images and models load in the background, the first area's first; each scene
        // swaps its greybox for the real thing as they arrive, the tour already running.
        Assets.shared.onItem = { [weak self] kind, name in
            self?.windows.forEach { $0.scene.applyAsset(kind, name) }
        }
        Assets.shared.start()
        buildWindows()
        if !args.contains("--snapshot") || args.contains("--preview") { setupStatusItem() }
        updateMonitors()

        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(pause), name: NSWorkspace.screensDidSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(pause), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        ws.addObserver(self, selector: #selector(resume), name: NSWorkspace.screensDidWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(resume), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)

        if let path = word(after: "--snapshot") { runSnapshot(to: path) }
    }

    // MARK: - Windows

    private func buildWindows() {
        windows.forEach { $0.stop(); $0.orderOut(nil) }
        windows.removeAll()
        let screens = isPreview ? Array(NSScreen.screens.prefix(1)) : NSScreen.screens
        screenSignature = NSScreen.screens.map { NSStringFromRect($0.frame) }.joined(separator: "|")
        for screen in screens {
            let w = WallpaperWindow(screen: screen, preview: isPreview)
            w.orderFrontRegardless()
            windows.append(w)
        }
    }

    @objc private func screensChanged() {
        // This fires for many reasons (Dock resize, etc.); only rebuild when the screen layout changed.
        let sig = NSScreen.screens.map { NSStringFromRect($0.frame) }.joined(separator: "|")
        if sig != screenSignature { buildWindows() }
    }

    @objc private func pause() { windows.forEach { $0.setPaused(true) } }
    @objc private func resume() { windows.forEach { $0.setPaused(false) } }

    // MARK: - Clicks on the desktop: somewhere to walk, or a door, switch or console to work

    private func updateMonitors() {
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
        // Global mouse monitors don't need Accessibility permission. Our windows ignore clicks,
        // so they pass straight through to Finder as usual; we only watch.
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            let p = NSEvent.mouseLocation
            guard let self else { return }
            for w in self.windows {
                let f = w.isVisible && self.isPreview ? w.frame : w.screenFrame
                guard f.contains(p), self.isPreview || DesktopHitTest.isDesktop(at: p) else { continue }
                w.scene.click(Double(p.x - f.minX), Double(p.y - f.minY))
            }
        }
        // A preview window is an ordinary window: clicks inside it reach the app itself, not the global monitor.
        if isPreview, keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] e in
                guard let self, let w = e.window as? WallpaperWindow, let v = w.contentView else { return e }
                let p = v.convert(e.locationInWindow, from: nil)
                if v.bounds.contains(p) { w.scene.click(Double(p.x), Double(p.y)) }
                return e
            }
        }
    }

    // MARK: - Menu bar

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let img = NSImage(systemSymbolName: "door.sliding.left.hand.open", accessibilityDescription: "Hangar")
            ?? NSImage(systemSymbolName: "building.2", accessibilityDescription: "Hangar") {
            img.isTemplate = true
            statusItem.button?.image = img
        } else {
            statusItem.button?.title = "H"
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let header = NSMenuItem(title: "Hangar", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        menu.addItem(item("New Tour", #selector(newTour)))
        menu.addItem(.separator())
        let emergency = item("Emergency Power", #selector(toggleEmergency), "e")
        emergency.state = settings.emergency ? .on : .off
        menu.addItem(emergency)
        let low = item("Low Power (30 fps)", #selector(toggleLowPower))
        low.state = settings.lowPower ? .on : .off
        menu.addItem(low)
        let login = item("Launch at Login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(item("Quit Hangar", #selector(quit), "q"))
    }

    private func item(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    @objc private func newTour() { windows.forEach { $0.reseed() } }
    @objc private func toggleEmergency() { settings.emergency.toggle() }

    @objc private func toggleLowPower() {
        settings.lowPower.toggle()
        windows.forEach { $0.applySettings() }
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't change the login item"
            alert.informativeText = "\(error.localizedDescription)\n\nMake sure Hangar.app is in your Applications folder."
            alert.runModal()
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: - Test renders

    /// The camera, the cursor and the debug aids for test renders (see the README's developer flags).
    private func configureTest(_ scene: Scene) {
        if let id = word(after: "--poi"), !scene.teleport(toPoi: id) {
            print("unknown or unreachable tour stop \"\(id)\"; the stops are: \(scene.poiIds.joined(separator: ", "))")
        }
        if let x = number(after: "--lamp"), let y = number(after: "--lamp", 2), let z = number(after: "--lamp", 3) {
            scene.setDebugLamp(Float(x), Float(y), Float(z), intensity: Float(number(after: "--lamp", 4) ?? 6), distance: Float(number(after: "--lamp", 5) ?? 8))
        }
        if args.contains("--no-relief") { scene.setRelief(false) }
    }

    /// `--look x y z yawDeg pitchDeg [fov]` (the web version's `hangar.look`) and `--hide name`, applied after
    /// the walk has run to `--at`.
    private func aim(_ scene: Scene) {
        if let x = number(after: "--look"), let y = number(after: "--look", 2), let z = number(after: "--look", 3) {
            scene.look(Float(x), Float(y), Float(z), yawDeg: Float(number(after: "--look", 4) ?? 0), pitchDeg: Float(number(after: "--look", 5) ?? 0),
                       fov: Float(number(after: "--look", 6) ?? 70))
        }
        var i = 0
        while i < args.count {
            if args[i] == "--hide", i + 1 < args.count {
                let name = args[i + 1]
                for it in scene.world.items where it.name.contains(name) || it.material.name.contains(name) { it.visible = false }
            }
            i += 1
        }
    }

    private func pointer(_ w: Double, _ h: Double) -> Pointer {
        guard let fx = number(after: "--cursor"), let fy = number(after: "--cursor", 2) else { return Pointer() }
        return Pointer(x: w * fx, y: h * fy, inside: true)
    }

    /// Clicks and operations at set times: `--click-at seconds fx fy`, `--operate kind id [--operate-at seconds]`.
    private func events(_ scene: Scene, _ w: Double, _ h: Double) -> [(Double, () -> Void)] {
        var out: [(Double, () -> Void)] = []
        if let at = number(after: "--click-at") {
            let x = w * (number(after: "--click-at", 2) ?? 0.5), y = h * (number(after: "--click-at", 3) ?? 0.3)
            out.append((at, { scene.click(x, y) }))
        }
        if let kind = word(after: "--operate"), let id = word(after: "--operate", 2) {
            out.append((number(after: "--operate-at") ?? 0, { scene.operate(kind: kind, id: id) }))
        }
        return out
    }

    /// `Hangar --render out.png [--px width height] [--at seconds] [--bench frames]` plus the options above:
    /// without a window and in simulated time (sixty steps a second, as fast as it can), so it works with the
    /// display asleep and comes out the same every time. Every asset is loaded first. `--bench` then renders
    /// that many more frames, still stepping, and prints the average GPU time per frame.
    private func renderHeadless(to path: String) {
        let pw = Int(number(after: "--px") ?? 2560), ph = Int(number(after: "--px", 2) ?? 1600)
        let w = Double(pw) / 2, h = Double(ph) / 2
        let t0 = Date()
        Assets.shared.loadAll()
        let loaded = Date().timeIntervalSince(t0)
        let view = RenderView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        let seed = Settings.seedOverride ?? 1
        let scene = Scene(renderer: view.renderer, width: w, height: h, settings: settings.scene, seed: seed)
        let built = Date().timeIntervalSince(t0) - loaded
        configureTest(scene)
        let fires = events(scene, w, h)
        let cursor = pointer(w, h)
        let end = number(after: "--at") ?? 2
        let dt = 1.0 / 60
        // The first frame bakes every room probe (twice).
        _ = view.renderOffscreen(scene: scene, width: pw, height: ph, capture: false)
        let baked = Date().timeIntervalSince(t0) - loaded - built
        var t = 0.0
        while t < end - 1e-9 {
            for (at, fire) in fires where at >= t && at < t + dt { fire() }
            scene.step(dt, cursor, settings.scene)
            t += dt
            // The last few frames are drawn, so the shadow maps and the slots' fades are current.
            if end - t < 4.0 / 60 { _ = view.renderOffscreen(scene: scene, width: pw, height: ph, capture: false) }
        }
        aim(scene)
        // Probes queued on the way (Emergency Power settling, a switch thrown) bake one a frame.
        var guardFrames = 0
        while scene.probesQueued > 0 && guardFrames < 200 {
            _ = view.renderOffscreen(scene: scene, width: pw, height: ph, capture: false)
            guardFrames += 1
        }
        _ = view.renderOffscreen(scene: scene, width: pw, height: ph, capture: false)
        if args.contains("--log") {
            scene.log()
            print(String(format: "assets %.2f s, scene %.2f s, first frame (probes) %.2f s", loaded, built, baked))
        }
        let (image, _) = view.renderOffscreen(scene: scene, width: pw, height: ph, capture: true)
        if let image {
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            print("wrote \(path)")
            if FrameRenderer.showNaN { print("non-finite pixels in the beauty pass: \(AppDelegate.magentaPixels(image))") }
        }
        if let n = number(after: "--bench").map(Int.init), n > 0 {
            var total = 0.0, worst = 0.0
            let wall = Date()
            for _ in 0..<n {
                if !scene.held { scene.step(dt, cursor, settings.scene) }
                let g = view.renderOffscreen(scene: scene, width: pw, height: ph, capture: false).1
                total += g
                worst = max(worst, g)
            }
            let elapsed = Date().timeIntervalSince(wall)
            print(String(format: "GPU %.2f ms/frame (max %.2f) at %dx%d; %.2f ms/frame wall, CPU and GPU, one frame at a time", total / Double(n) * 1000, worst * 1000, pw, ph, elapsed / Double(n) * 1000))
            print(String(format: "memory: %.0f MB resident, %.0f MB GPU allocated (%.0f MB scanned maps and models, %.0f MB targets, shadow maps and probes)",
                         AppDelegate.residentMB(), Double(GPU.shared.device.currentAllocatedSize) / 1_048_576,
                         Double(Assets.shared.gpuBytes) / 1_048_576, Double(view.renderer.targetBytes) / 1_048_576))
        }
    }

    /// Pure magenta pixels of a `--show-nan` render.
    private static func magentaPixels(_ image: CGImage) -> Int {
        guard let data = image.dataProvider?.data, let p = CFDataGetBytePtr(data) else { return -1 }
        var n = 0
        let count = image.width * image.height
        for i in 0..<count where p[i * 4] == 255 && p[i * 4 + 1] == 0 && p[i * 4 + 2] == 255 { n += 1 }
        return n
    }

    /// The process's physical footprint in MB (what Activity Monitor shows as Memory).
    private static func residentMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    /// `Hangar --snapshot out.png [--at seconds]` plus the options above: the same in a preview window in real
    /// time with the assets streaming in, saves a frame and exits. Useful for checking the app as it really
    /// runs without touching the desktop.
    private func runSnapshot(to path: String) {
        guard let w = windows.first else { return }
        let f = w.screenFrame
        configureTest(w.scene)
        let cursor = pointer(Double(f.width), Double(f.height))
        w.fakePointer = cursor
        for (at, fire) in events(w.scene, Double(f.width), Double(f.height)) {
            DispatchQueue.main.asyncAfter(deadline: .now() + at) { fire() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (number(after: "--at") ?? 6)) {
            self.aim(w.scene)
            if self.args.contains("--log") { w.scene.log() }
            w.view.captureNextFrame { image in
                guard let image else { exit(1) }
                let rep = NSBitmapImageRep(cgImage: image)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                print("wrote \(path)")
                exit(0)
            }
        }
    }
}

/// Decides whether a click landed on the bare desktop rather than on a window, the Dock or the menu bar.
enum DesktopHitTest {
    static func isDesktop(at p: NSPoint) -> Bool {
        guard let primary = NSScreen.screens.first else { return false }
        // Window bounds use top-left-origin coordinates relative to the primary screen.
        let q = CGPoint(x: p.x, y: primary.frame.height - p.y)
        let screenRects = NSScreen.screens.map {
            CGRect(x: $0.frame.minX, y: primary.frame.height - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height)
        }
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return false }
        for info in list {
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
            guard layer >= 0, alpha > 0.01,
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict as CFDictionary),
                  bounds.contains(q) else { continue }
            // Skip invisible full-screen overlays some system services keep above the desktop.
            if layer > 0 && screenRects.contains(where: { $0.equalTo(bounds) }) { continue }
            return false
        }
        return true
    }
}
