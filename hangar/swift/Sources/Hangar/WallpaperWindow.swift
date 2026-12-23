import AppKit

/// A borderless window that lives at the desktop level: above the system wallpaper,
/// below the desktop icons and every normal window. It never takes mouse clicks.
final class WallpaperWindow: NSWindow {
    let view: RenderView
    let screenFrame: CGRect
    private(set) var scene: Scene
    private(set) var seed: UInt32
    private var displayLink: CADisplayLink?
    private var lastTimestamp: CFTimeInterval?
    // Ruling R17: 60, or a steady 30 when 60 can't hold (Low Power is always 30). Resolution never moves.
    let governor = FrameGovernor()
    private var settleUntil: CFTimeInterval = 0 // no timing until builds, resizes and mode changes have settled
    private var probing = false
    /// Test renders: a cursor fixed at a point of the window (points, y up), or none at all.
    var fakePointer: Pointer?

    init(screen: NSScreen, preview: Bool = false) {
        let frame = preview
            ? NSRect(x: screen.frame.midX - 640, y: screen.frame.midY - 400, width: 1280, height: 800)
            : screen.frame
        screenFrame = frame
        view = RenderView(frame: NSRect(origin: .zero, size: frame.size))
        seed = Settings.seedOverride ?? Settings.newSeed()
        scene = Scene(renderer: view.renderer, width: Double(frame.width), height: Double(frame.height), settings: Settings.shared.scene, seed: seed)

        super.init(contentRect: frame,
                   styleMask: preview ? [.titled, .closable, .miniaturizable] : [.borderless],
                   backing: .buffered, defer: false)

        isReleasedWhenClosed = false
        backgroundColor = .black
        hasShadow = preview
        isOpaque = true

        if preview {
            title = "Hangar Preview"
        } else {
            level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
            collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
            ignoresMouseEvents = true
            setFrame(frame, display: false)
        }

        view.autoresizingMask = [.width, .height]
        contentView = view
        view.onGpuTime = { [weak self] ms in
            guard let self, self.probing else { return }
            self.probing = false
            self.governor.probe(ms, CACurrentMediaTime())
            self.applyFrameRate()
        }
        view.statsNote = { [weak self] in
            guard let self else { return "" }
            let mode = Settings.shared.lowPower ? "Low Power: 30" : "governor: \(self.governor.describe(CACurrentMediaTime()))"
            return String(format: "%@ · textures %.0f MB", mode, Double(self.scene.textureBytes()) / 1_048_576)
        }
        start()
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    // MARK: - Frame loop

    func start() {
        let link = view.displayLink(target: self, selector: #selector(step(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
        applySettings()
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
    }

    func setPaused(_ paused: Bool) {
        displayLink?.isPaused = paused
        lastTimestamp = nil
        settle()
    }

    /// Builds, mode changes and a returning display compile shaders and re-bake: don't time frames for a while.
    private func settle(_ seconds: Double = 3) {
        settleUntil = CACurrentMediaTime() + seconds
        governor.reset()
    }

    /// The frame rate to hold: Low Power's 30, else the governor's 60 or 30.
    private var fps: Int { Settings.shared.lowPower ? 30 : governor.fps }

    private func applyFrameRate() {
        // `--bench`: as fast as the display allows, so the GPU stays at full clock and the frame
        // rate shows what a frame really costs.
        let rate = WallpaperWindow.bench ? 120 : Float(fps)
        displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: rate / 2, maximum: rate, preferred: rate)
    }

    func applySettings() {
        let s = Settings.shared
        view.lowPower = s.lowPower
        scene.setLowPower(s.lowPower)
        applyFrameRate()
        settle()
    }

    /// A new tour: another seed, so other props, quirks and route; the loaded assets stay.
    func reseed() {
        seed = Settings.newSeed()
        scene = Scene(renderer: view.renderer, width: Double(screenFrame.width), height: Double(screenFrame.height), settings: Settings.shared.scene, seed: seed)
        settle()
    }

    /// The cursor in the window's points (y up), polled: the window takes no mouse events.
    private var pointer: Pointer {
        if let fakePointer { return fakePointer }
        let p = NSEvent.mouseLocation
        let f = isVisible ? frame : screenFrame
        return Pointer(x: Double(p.x - f.minX), y: Double(p.y - f.minY), inside: f.contains(p))
    }

    /// Render exactly one frame per simulation step.
    static let bench = CommandLine.arguments.contains("--bench")
    private var benchStart: CFTimeInterval?
    private var benchFrames = 0

    @objc private func step(_ link: CADisplayLink) {
        let now = link.timestamp
        if WallpaperWindow.bench {
            benchFrames += 1
            if let start = benchStart, now - start >= 4 {
                print(String(format: "%.1f fps, %.2f ms/frame", Double(benchFrames) / (now - start), (now - start) / Double(benchFrames) * 1000))
                fflush(stdout)
                benchStart = now
                benchFrames = 0
            } else if benchStart == nil {
                benchStart = now
            }
        }
        let since = lastTimestamp.map { now - $0 }
        let dt = min(since ?? 0, 1.0 / 15)
        lastTimestamp = now
        let s = Settings.shared
        let settled = Assets.shared.done && CACurrentMediaTime() >= settleUntil
        let govern = settled && !s.lowPower && !WallpaperWindow.bench
        if govern, let since {
            let before = governor.fps
            governor.interval(since * 1000, now)
            if governor.fps != before { applyFrameRate() }
        }
        scene.step(dt, pointer, s.scene)
        // About once a second while governing at 30 a frame's GPU time is fed to the governor: the only way to
        // see headroom for a climb. (The web version has to drain the GPU either side of the frame to time it;
        // Metal reports each command buffer's GPU time by itself.)
        if govern && governor.wantsProbe(now) { probing = true }
        view.draw(scene: scene)
    }
}
