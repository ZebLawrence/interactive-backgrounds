import AppKit

/// A borderless window that lives at the desktop level: above the system wallpaper,
/// below the desktop icons and every normal window. It never takes mouse clicks.
final class WallpaperWindow: NSWindow {
    let view: RenderView
    let screenFrame: CGRect
    private(set) var scene: Trawler
    private var displayLink: CADisplayLink?
    private var lastTimestamp: CFTimeInterval?
    /// The frame-rate governor (governor.js): 60, or a steady 30 when 60 cannot hold.
    private let governor = FrameGovernor()
    private var settleUntil: CFTimeInterval = 0
    /// A simulated cursor for the test flags, in window points (origin bottom left); nil = the real one.
    var fakePointer: ((Double) -> Pointer)?

    /// `--seed n`: the same waters every launch.
    static func initialSeed() -> UInt32 {
        let a = CommandLine.arguments
        if let i = a.firstIndex(of: "--seed"), i + 1 < a.count, let v = Double(a[i + 1]), v.isFinite {
            return UInt32(truncatingIfNeeded: Int64(v))
        }
        return UInt32.random(in: 0...UInt32.max)
    }

    private static func pixelRatio(_ screen: NSScreen?) -> Double { min(Double(screen?.backingScaleFactor ?? 2), 2) }

    init(screen: NSScreen, preview: Bool = false) {
        let frame = preview
            ? NSRect(x: screen.frame.midX - 640, y: screen.frame.midY - 400, width: 1280, height: 800)
            : screen.frame
        screenFrame = frame
        view = RenderView(frame: NSRect(origin: .zero, size: frame.size))
        scene = Trawler(width: Double(frame.width), height: Double(frame.height), pixelRatio: WallpaperWindow.pixelRatio(screen),
                        settings: Settings.shared, seed: WallpaperWindow.initialSeed())

        super.init(contentRect: frame,
                   styleMask: preview ? [.titled, .closable, .miniaturizable] : [.borderless],
                   backing: .buffered, defer: false)

        isReleasedWhenClosed = false
        backgroundColor = .black
        hasShadow = preview
        isOpaque = true

        if preview {
            title = "Trawler Preview"
        } else {
            level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
            collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
            ignoresMouseEvents = true
            setFrame(frame, display: false)
        }

        view.autoresizingMask = [.width, .height]
        contentView = view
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

    /// Give the governor a few seconds' grace after anything that makes frames late for its own reasons.
    private func settle(_ seconds: Double = 3) {
        settleUntil = CACurrentMediaTime() + seconds
        governor.reset()
    }

    private var framesPerSecond: Int { Settings.shared.lowPower ? 30 : governor.fps }

    private func applyFrameRate() {
        // `--bench`: as fast as the display allows, so the GPU stays at full clock and the frame
        // rate shows what a frame really costs.
        let fps = WallpaperWindow.bench ? 120 : Float(framesPerSecond)
        displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: fps / 2, maximum: fps, preferred: fps)
    }

    func applySettings() {
        let s = Settings.shared
        applyFrameRate()
        view.sampleCount = s.lowPower ? 1 : 4
        scene.setLowPower(s.lowPower)
        settle()
    }

    /// Pushes the menu's modes (sea state, clock, rain, red light) into the scene.
    func applyModes() {
        scene.applyModes(Settings.shared)
        settle()
    }

    /// New Waters: another seed, another archipelago, another day.
    func reseed() {
        let free = scene.freeCamera
        scene = Trawler(width: Double(screenFrame.width), height: Double(screenFrame.height), pixelRatio: scene.pixelRatio,
                        settings: Settings.shared, seed: UInt32.random(in: 0...UInt32.max))
        scene.freeCamera = free
        scene.setLowPower(Settings.shared.lowPower)
        settle()
    }

    /// The cursor, polled each frame: the window takes no events, so nothing would tell us it moved.
    private func pointer(_ t: Double) -> Pointer {
        if let fake = fakePointer { return fake(t) }
        let p = NSEvent.mouseLocation
        return Pointer(x: Double(p.x - screenFrame.minX), y: Double(p.y - screenFrame.minY), inside: screenFrame.contains(p))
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
        // The governor: late frames at 60 drop it to 30; the GPU's own time for a frame, which the
        // command buffer reports, is the probe that lets it climb back.
        if now >= settleUntil && !Settings.shared.lowPower && !WallpaperWindow.bench {
            let before = governor.fps
            if let since { governor.interval(since * 1000, now) }
            if governor.wantsProbe(now), let ms = view.lastGpuMs { governor.probe(ms, now) }
            if governor.fps != before { applyFrameRate() }
        }
        scene.step(dt, pointer(scene.time), Settings.shared)
        view.draw(scene: scene)
    }
}
