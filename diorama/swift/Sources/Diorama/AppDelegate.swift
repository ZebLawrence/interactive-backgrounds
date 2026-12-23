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
    private let head = HeadSource.shared

    private func number(after flag: String, _ k: Int = 1) -> Double? {
        args.firstIndex(of: flag).flatMap { $0 + k < args.count ? Double(args[$0 + k]) : nil }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let seed = number(after: "--seed") { Rand.seeded = Seeded(Int(seed)) }
        if args.contains("--selftest") { exit(SelfTest.run() == 0 ? 0 : 1) }
        if let i = args.firstIndex(of: "--face-image"), i + 1 < args.count {
            print(Tracker.report(imageAt: args[i + 1]))
            exit(0)
        }
        if let i = args.firstIndex(of: "--render"), i + 1 < args.count {
            renderHeadless(to: args[i + 1])
            exit(0)
        }
        buildWindows()
        setupStatusItem()
        updateClickMonitor()
        head.note = { [weak self] text, seconds in
            print("Diorama: \(text)")
            self?.windows.forEach { $0.say(text, seconds: seconds) }
        }

        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(pause), name: NSWorkspace.screensDidSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(pause), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        ws.addObserver(self, selector: #selector(resume), name: NSWorkspace.screensDidWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(resume), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)

        // The eye: the camera if that is what was chosen, and on the very first launch too (macOS then asks; a
        // "no" leaves the mouse looking round, as the web version's first question does).
        let mode = settings.tracking
        if mode == "camera" || mode == "" { head.startCamera() }
        if mode == "" { windows.forEach { $0.say("Diorama follows your head with the camera (nothing is recorded or sent). Turn it off in the menu bar to use the mouse.", seconds: 12) } }

        if let x = number(after: "--head"), let y = number(after: "--head", 2), let z = number(after: "--head", 3) {
            windows.forEach { $0.scene.pinned = P3(x, y, z) }
        }
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            runSnapshot(to: args[i + 1])
        }
    }

    func applicationWillTerminate(_ notification: Notification) { head.tracker.stop() }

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

    // The screens sleep or the session is locked: stop drawing, and let go of the camera (its light goes out)
    // until they are back.
    @objc private func pause() {
        windows.forEach { $0.setPaused(true) }
        head.suspend()
    }

    @objc private func resume() {
        windows.forEach { $0.setPaused(false) }
        head.resume()
    }

    // MARK: - Clicks on the desktop: a knock on the glass

    private func updateClickMonitor() {
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
        guard settings.clickToKnock else { return }
        // Global mouse monitors don't need Accessibility permission. Our windows ignore clicks,
        // so they pass straight through to Finder as usual; we only watch.
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            let p = NSEvent.mouseLocation
            guard let self, DesktopHitTest.isDesktop(at: p) else { return }
            for w in self.windows where w.screenFrame.contains(p) { w.scene.skin.knock() }
        }
    }

    // MARK: - Menu bar

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let img = NSImage(systemSymbolName: "cube.transparent", accessibilityDescription: "Diorama") ?? NSImage(systemSymbolName: "cube", accessibilityDescription: "Diorama") {
            img.isTemplate = true
            statusItem.button?.image = img
        } else {
            statusItem.button?.title = "◫"
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let header = NSMenuItem(title: "Diorama", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        // The scene: what lives behind the glass.
        for key in Settings.skins {
            let i = item(Skins.names[key] ?? key, #selector(chooseSkin(_:)))
            i.representedObject = key
            i.state = settings.skin == key ? .on : .off
            menu.addItem(i)
        }
        // The skin's own mood or chapter (the computer's lighting, the office's night, the theatre's scene).
        if let skin = windows.first?.scene.skin, let name = skin.modeName {
            menu.addItem(.separator())
            menu.addItem(item("\(skin.modeLabel): \(name)", #selector(cycleMode), "l"))
        }
        menu.addItem(.separator())

        let cam = item("Head Tracking (Camera)", #selector(toggleCamera), "c")
        cam.state = head.tracker.state != .off ? .on : .off
        menu.addItem(cam)
        menu.addItem(item("Calibrate (sit centred, 60 cm back)", #selector(calibrate), "k"))
        menu.addItem(item("Clear Calibration", #selector(uncalibrate)))
        let hud = item("Readout", #selector(toggleHud), "h")
        hud.state = settings.hud ? .on : .off
        menu.addItem(hud)
        if settings.hud, let w = windows.first {
            for line in w.readout {
                let l = NSMenuItem(title: line, action: nil, keyEquivalent: "")
                l.isEnabled = false
                menu.addItem(l)
            }
        }
        menu.addItem(.separator())

        let click = item("Click Desktop to Knock", #selector(toggleClick))
        click.state = settings.clickToKnock ? .on : .off
        menu.addItem(click)
        let full = item("Full Resolution", #selector(toggleFullRes))
        full.state = settings.fullRes ? .on : .off
        menu.addItem(full)
        let low = item("Low Power (30 fps)", #selector(toggleLowPower))
        low.state = settings.lowPower ? .on : .off
        menu.addItem(low)
        let login = item("Launch at Login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(item("Quit Diorama", #selector(quit), "q"))
    }

    private func item(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    @objc private func chooseSkin(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String, key != settings.skin else { return }
        settings.skin = key
        windows.forEach { $0.rebuildSkin() }
    }

    @objc private func cycleMode() {
        var saved: String?
        for w in windows { if let key = w.scene.skin.cycleMode() { saved = saved ?? key } }
        if let saved { settings.ledMode = saved }
    }

    @objc private func toggleCamera() {
        if head.tracker.state == .off { head.startCamera() } else { head.stopCamera() }
    }

    @objc private func calibrate() {
        // The viewer sits in front of the middle of the screen the camera is on.
        let cam = Physical.cameraScreen
        guard let w = windows.first(where: { $0.screen === cam }) ?? windows.first else { return }
        head.calibrate(cam: w.scene.metrics.cam)
    }

    @objc private func uncalibrate() { head.resetCalibration() }
    @objc private func toggleHud() { settings.hud.toggle() }

    @objc private func toggleClick() {
        settings.clickToKnock.toggle()
        updateClickMonitor()
    }

    @objc private func toggleFullRes() {
        settings.fullRes.toggle()
        windows.forEach { $0.applySettings(rebuild: true) }
    }

    @objc private func toggleLowPower() {
        settings.lowPower.toggle()
        windows.forEach { $0.applySettings(rebuild: true) }
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't change the login item"
            alert.informativeText = "\(error.localizedDescription)\n\nMake sure Diorama.app is in your Applications folder."
            alert.runModal()
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: - Test renders

    /// `Diorama --render out.png [--px width height] [--at seconds] [--skin name] [--mode name] [--event name]
    /// [--head x y z] [--cursor fx fy] [--crop x y k] [--knock-at seconds] [--diag inches] [--low-power]
    /// [--seed n] [--show-nan] [--log] [--bench frames]`: no window, no camera, simulated time (sixty steps a
    /// second, as fast as it can), so it works with the display asleep. The window is taken to be a whole
    /// display of `--diag` inches (16 if not given). `--head` fixes the eye (metres from the window's centre: x
    /// right, y up, z out toward the viewer); without it the eye is the mouse's stand-in for `--cursor` (the
    /// middle if not given). `--bench` then renders that many more frames and prints the average GPU time.
    private func renderHeadless(to path: String) {
        let pw = Int(number(after: "--px") ?? 2560), ph = Int(number(after: "--px", 2) ?? 1600)
        let metrics = windowMetrics(diagonalInches: settings.diagonalOverride ?? 16, screenW: Double(pw) / 2, screenH: Double(ph) / 2,
                                    innerW: Double(pw) / 2, innerH: Double(ph) / 2)
        let scene = Diorama(metrics: metrics, screenFrame: nil)
        scene.say = { text in print("caption: \(text)") }
        let renderer = Renderer()
        renderer.sampleCount = settings.lowPower ? 1 : 4
        configureTest(scene)
        let end = number(after: "--at") ?? 6
        let knock = number(after: "--knock-at")
        let dt: Float = 1.0 / Float(settings.framesPerSecond)
        var t = 0.0
        while t < end {
            scene.step(dt)
            t += Double(dt)
            if let knock, knock <= t, knock > t - Double(dt) { scene.skin.knock() }
            // Every frame is drawn, small, as the web version draws every frame: the light probes, the reflection
            // cube and the shadow maps are brought up to date a little each frame, whatever size the picture is.
            _ = renderer.renderOffscreen(scene.frameInput(), width: 320, height: 200, capture: false)
        }
        if args.contains("--log") { scene.skin.log() }
        // Twice at full size: the first builds the full-size targets (and takes its share of the probes).
        _ = renderer.renderOffscreen(scene.frameInput(), width: pw, height: ph, capture: false)
        let (image, _) = renderer.renderOffscreen(scene.frameInput(), width: pw, height: ph, capture: true)
        if let image {
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            print("wrote \(path)")
        } else {
            print("Diorama: the frame could not be read back")
        }
        if let n = number(after: "--bench").map(Int.init), n > 0 {
            var gpu = 0.0, cpu = 0.0
            for _ in 0..<n {
                let start = CACurrentMediaTime()
                scene.step(dt)
                let input = scene.frameInput()
                cpu += CACurrentMediaTime() - start
                gpu += renderer.renderOffscreen(input, width: pw, height: ph, capture: false).1
            }
            print(String(format: "GPU %.2f ms/frame at %dx%d (%@, %@); the scene's own step %.2f ms/frame on the CPU", gpu / Double(n) * 1000, pw, ph,
                         settings.skin, settings.lowPower ? "low power" : "4x MSAA", cpu / Double(n) * 1000))
        }
    }

    /// The fixed eye, the stand-in pointer and the close-up for test renders.
    private func configureTest(_ scene: Diorama) {
        if let x = number(after: "--head"), let y = number(after: "--head", 2), let z = number(after: "--head", 3) {
            scene.pinned = P3(x, y, z)
        }
        if let x = number(after: "--cursor"), let y = number(after: "--cursor", 2) {
            scene.fakePointer = CGPoint(x: x, y: y)
        } else if scene.screenFrame == nil || args.contains("--snapshot") {
            scene.fakePointer = CGPoint(x: 0.5, y: 0.5)
        }
        if let x = number(after: "--crop"), let y = number(after: "--crop", 2), let k = number(after: "--crop", 3), k > 1 {
            scene.crop = (x, y, k)
        }
    }

    /// `Diorama --snapshot out.png [--at seconds]` plus the options above: the same in a preview window and in
    /// real time, saving a frame and quitting. It never starts the camera (unless `--camera` is given).
    private func runSnapshot(to path: String) {
        guard let w = windows.first else { return }
        configureTest(w.scene)
        if let at = number(after: "--knock-at") {
            DispatchQueue.main.asyncAfter(deadline: .now() + at) { w.scene.skin.knock() }
        }
        let at = number(after: "--at") ?? 6
        // A window nobody can see (covered, or on another Space) is not sent frames, so there would be nothing
        // to save and no reason to stop: give up instead of leaving a preview window behind.
        DispatchQueue.main.asyncAfter(deadline: .now() + at + 8) {
            print("Diorama: no frame was drawn to save (is the preview window hidden?); use --render, which needs no window")
            exit(2)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + at) {
            if self.args.contains("--log") { w.scene.skin.log() }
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
