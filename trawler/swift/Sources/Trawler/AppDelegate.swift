import AppKit
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var windows: [WallpaperWindow] = []
    private var statusItem: NSStatusItem!
    private var clickMonitor: Any?
    private var screenSignature = ""
    private let settings = Settings.shared
    private let args = CommandLine.arguments
    private var isPreview: Bool { args.contains("--preview") || args.contains("--snapshot") }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The mode flags (`--calm` ... `--storm`, `--dawn` ... `--night`, `--rain`, `--red`, `--low-power`,
        // `--sea v`, `--time v`) are read by Settings itself.
        if let i = args.firstIndex(of: "--render"), i + 1 < args.count {
            renderHeadless(to: args[i + 1])
            exit(0)
        }
        buildWindows()
        setupStatusItem()
        updateClickMonitor()

        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(pause), name: NSWorkspace.screensDidSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(pause), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        ws.addObserver(self, selector: #selector(resume), name: NSWorkspace.screensDidWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(resume), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)

        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            runSnapshot(to: args[i + 1])
        }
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

    // MARK: - Clicks on the desktop: a control worked, or a new course

    private func updateClickMonitor() {
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
        guard settings.clickToSteer else { return }
        // Global mouse monitors don't need Accessibility permission. Our windows ignore clicks,
        // so they pass straight through to Finder as usual; we only watch.
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            let p = NSEvent.mouseLocation
            guard let self, DesktopHitTest.isDesktop(at: p) else { return }
            for w in self.windows where w.screenFrame.contains(p) {
                let f = w.screenFrame
                w.scene.click(x: Double(p.x - f.minX), y: Double(p.y - f.minY))
            }
        }
    }

    // MARK: - Menu bar

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let img = NSImage(systemSymbolName: "ferry", accessibilityDescription: "Trawler") ?? NSImage(systemSymbolName: "water.waves", accessibilityDescription: "Trawler") {
            img.isTemplate = true
            statusItem.button?.image = img
        } else {
            statusItem.button?.title = "T"
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    private static let seaTitles = ["drift": "Drifting weather", "calm": "Calm", "moderate": "Moderate", "rough": "Rough", "storm": "Storm"]
    private static let clockTitles = ["cycle": "Full day and night", "dawn": "Dawn", "noon": "Midday", "dusk": "Dusk", "night": "Night"]

    /// The web version's menu, item for item (index.html), plus the shell's own.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func heading(_ title: String) {
            let h = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            h.isEnabled = false
            menu.addItem(h)
        }
        heading("Trawler")
        menu.addItem(.separator())

        heading("Sea state")
        for (n, mode) in Settings.seaModes.enumerated() {
            let i = item(AppDelegate.seaTitles[mode] ?? mode, #selector(pickSea(_:)), "\(n)")
            i.keyEquivalentModifierMask = []
            i.representedObject = mode
            i.state = settings.seaMode == mode ? .on : .off
            menu.addItem(i)
        }
        heading("Clock")
        for mode in Settings.timeModes {
            let i = item(AppDelegate.clockTitles[mode] ?? mode, #selector(pickClock(_:)), mode == "night" ? "n" : "")
            i.keyEquivalentModifierMask = []
            i.representedObject = mode
            i.state = settings.timeMode == mode ? .on : .off
            menu.addItem(i)
        }
        menu.addItem(.separator())

        let rain = item("Rain", #selector(toggleRain), "r")
        rain.keyEquivalentModifierMask = []
        rain.state = settings.rain ? .on : .off
        menu.addItem(rain)
        let red = item("Red night lighting", #selector(toggleRed), "l")
        red.keyEquivalentModifierMask = []
        red.state = settings.redLight ? .on : .off
        menu.addItem(red)
        let low = item("Low Power (30 fps)", #selector(toggleLowPower))
        low.state = settings.lowPower ? .on : .off
        menu.addItem(low)
        menu.addItem(.separator())

        menu.addItem(item("New Waters", #selector(newWaters)))
        let click = item("Click Desktop to Steer", #selector(toggleClick))
        click.state = settings.clickToSteer ? .on : .off
        menu.addItem(click)
        let login = item("Launch at Login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(item("Quit Trawler", #selector(quit), "q"))
    }

    private func item(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    @objc private func pickSea(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? String else { return }
        settings.seaMode = mode
        windows.forEach { $0.applyModes() }
    }

    @objc private func pickClock(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? String else { return }
        settings.timeMode = mode
        windows.forEach { $0.applyModes() }
    }

    @objc private func toggleRain() {
        settings.rain.toggle()
        windows.forEach { $0.applyModes() }
    }

    @objc private func toggleRed() {
        settings.redLight.toggle()
        windows.forEach { $0.applyModes() }
    }

    @objc private func newWaters() { windows.forEach { $0.reseed() } }

    @objc private func toggleClick() {
        settings.clickToSteer.toggle()
        updateClickMonitor()
    }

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
            alert.informativeText = "\(error.localizedDescription)\n\nMake sure Trawler.app is in your Applications folder."
            alert.runModal()
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: - Developer renders

    private func number(after flag: String, _ k: Int = 1) -> Double? {
        args.firstIndex(of: flag).flatMap { $0 + k < args.count ? Double(args[$0 + k]) : nil }
    }

    /// The simulated cursor and camera for test renders: `--cursor fx fy` rests the cursor at that
    /// fraction of the window (y up) after travelling there, which is the "resting cursor" verb;
    /// without it there is no cursor and she looks dead ahead. `--look x y z yaw pitch fov` holds the
    /// camera at a point in render coordinates (degrees; the web version's trawler.look).
    private func configureTest(_ scene: Trawler, width: Double, height: Double) -> (Double) -> Pointer {
        if let x = number(after: "--look"), let y = number(after: "--look", 2), let z = number(after: "--look", 3) {
            scene.freeCamera = (V3(Float(x), Float(y), Float(z)), Float(number(after: "--look", 4) ?? 0) * DEG,
                                Float(number(after: "--look", 5) ?? 0) * DEG, Float(number(after: "--look", 6) ?? 62))
        }
        guard let fx = number(after: "--cursor"), !args.contains("--no-cursor") else { return { _ in Pointer() } }
        let fy = number(after: "--cursor", 2) ?? 0.5
        // It arrives over the first tenth of a second, so the scene sees it travel and then rest.
        return { t in Pointer(x: width * (t < 0.1 ? 0.5 : fx), y: height * (t < 0.1 ? 0.5 : fy), inside: true) }
    }

    /// `Trawler --render out.png [--px width height] [--at seconds] [--bench frames]` plus the test
    /// options (`--cursor`, `--click-at seconds fx fy`, `--look`, `--log`, `--seed`, and every mode
    /// flag): the same as a window would show, without one and in simulated time (sixty steps a
    /// second, as fast as it can), so it works with the display asleep and comes out the same every
    /// time. `--bench` then renders that many more frames, still stepping, and prints the average
    /// GPU time per frame.
    private func renderHeadless(to path: String) {
        let pw = Int(number(after: "--px") ?? 2560), ph = Int(number(after: "--px", 2) ?? 1600)
        let w = Double(pw) / 2, h = Double(ph) / 2
        let scene = Trawler(width: w, height: h, pixelRatio: 2, settings: settings, seed: WallpaperWindow.initialSeed())
        let view = RenderView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        view.sampleCount = settings.lowPower ? 1 : 4
        let pointer = configureTest(scene, width: w, height: h)
        var events: [(Double, () -> Void)] = []
        if let at = number(after: "--click-at") {
            let x = w * (number(after: "--click-at", 2) ?? 0.5), y = h * (number(after: "--click-at", 3) ?? 0.5)
            events.append((at, { scene.click(x: x, y: y) }))
        }
        let end = number(after: "--at") ?? 6
        let dt = 1.0 / Double(settings.framesPerSecond)
        var t = 0.0
        // The first frame is drawn before any step, as the web version's first render is: the land's
        // bakes and the shadow maps are made by drawing.
        _ = view.renderOffscreen(scene: scene, width: pw, height: ph, capture: false)
        while t < end {
            scene.step(dt, pointer(t), settings)
            t += dt
            for (at, fire) in events where at <= t && at > t - dt { fire() }
            // Every frame is encoded so the things that live on the GPU (the foam, her trail, the
            // maps refreshed in turn) are what they would be; `--fast` draws only the last second.
            if !args.contains("--fast") || end - t < 1 { _ = view.renderOffscreen(scene: scene, width: pw, height: ph, capture: false) }
        }
        if args.contains("--log") { print(scene.describe()) }
        let (image, _) = view.renderOffscreen(scene: scene, width: pw, height: ph, capture: true)
        if let image {
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            print("wrote \(path)")
        }
        if let n = number(after: "--bench").map(Int.init), n > 0 {
            var total = 0.0
            for _ in 0..<n {
                scene.step(dt, pointer(t), settings)
                t += dt
                total += view.renderOffscreen(scene: scene, width: pw, height: ph, capture: false).1
            }
            print(String(format: "GPU %.2f ms/frame at %dx%d", total / Double(n) * 1000, pw, ph))
        }
    }

    /// `Trawler --snapshot out.png [--at seconds] [...]`: the same in a preview window in real time,
    /// saving a frame and exiting. Useful for checking the shell without touching the real desktop.
    private func runSnapshot(to path: String) {
        guard let w = windows.first else { return }
        let f = w.screenFrame
        w.fakePointer = configureTest(w.scene, width: Double(f.width), height: Double(f.height))
        if let at = number(after: "--click-at") {
            let x = Double(f.width) * (number(after: "--click-at", 2) ?? 0.5), y = Double(f.height) * (number(after: "--click-at", 3) ?? 0.5)
            DispatchQueue.main.asyncAfter(deadline: .now() + at) { w.scene.click(x: x, y: y) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (number(after: "--at") ?? 6)) {
            if self.args.contains("--log") { print(w.scene.describe()) }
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
