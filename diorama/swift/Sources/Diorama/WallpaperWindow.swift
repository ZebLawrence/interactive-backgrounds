import AppKit

/// A borderless window that lives at the desktop level: above the system wallpaper,
/// below the desktop icons and every normal window. It never takes mouse clicks.
final class WallpaperWindow: NSWindow {
    let view: RenderView
    let screenFrame: CGRect
    private let homeScreen: NSScreen
    private(set) var scene: Diorama
    private var displayLink: CADisplayLink?
    private var lastTimestamp: CFTimeInterval?
    private var governor: Governor
    /// Builds, resizes and mode changes compile shaders and warm the light probes: the frame rate is not judged until then.
    private var settleUntil: CFTimeInterval = 0
    private let caption = NSTextField(labelWithString: "")
    private var captionTimer: Timer?

    init(screen: NSScreen, preview: Bool = false) {
        let frame = preview
            ? NSRect(x: screen.frame.midX - 640, y: screen.frame.midY - 400, width: 1280, height: 800)
            : screen.frame
        screenFrame = frame
        homeScreen = screen
        view = RenderView(frame: NSRect(origin: .zero, size: frame.size))
        governor = Governor(allowScale: !Settings.shared.fullRes, fps: Settings.shared.framesPerSecond)
        scene = Diorama(metrics: Physical.metrics(frame: frame, on: screen), screenFrame: frame)

        super.init(contentRect: frame,
                   styleMask: preview ? [.titled, .closable, .miniaturizable] : [.borderless],
                   backing: .buffered, defer: false)

        isReleasedWhenClosed = false
        backgroundColor = .black
        hasShadow = preview
        isOpaque = true

        if preview {
            title = "Diorama Preview"
        } else {
            level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
            collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
            ignoresMouseEvents = true
            setFrame(frame, display: false)
        }

        view.autoresizingMask = [.width, .height]
        contentView = view
        setupCaption()
        scene.say = { [weak self] text in self?.say(text) }
        start()
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    // MARK: - Captions

    /// Where the web version shows its hint and the chapters' captions: small, low, in the middle.
    private func setupCaption() {
        caption.font = NSFont.systemFont(ofSize: 13, weight: .regular)
        caption.textColor = NSColor(white: 1, alpha: 0.78)
        caption.alignment = .center
        caption.wantsLayer = true
        caption.alphaValue = 0
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(white: 0, alpha: 0.8)
        shadow.shadowBlurRadius = 6
        caption.shadow = shadow
        caption.frame = NSRect(x: 40, y: 64, width: view.bounds.width - 80, height: 20)
        caption.autoresizingMask = [.width, .maxYMargin]
        view.addSubview(caption)
    }

    /// A line from the skin (a chapter's caption) or a note from the shell, shown for a while and faded out again.
    func say(_ text: String, seconds: Double = 9) {
        caption.stringValue = text
        NSAnimationContext.runAnimationGroup { $0.duration = 0.6; caption.animator().alphaValue = 1 }
        captionTimer?.invalidate()
        captionTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            NSAnimationContext.runAnimationGroup { $0.duration = 1.6; self?.caption.animator().alphaValue = 0 }
        }
    }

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
        settle(1.5)
    }

    private func settle(_ seconds: Double = 4) {
        settleUntil = CACurrentMediaTime() + seconds
        governor.settle()
    }

    private func applyRate() {
        // `--bench`: as fast as the display allows, so the GPU stays at full clock and the frame
        // rate shows what a frame really costs.
        let fps = WallpaperWindow.bench ? 120 : Float(governor.fps)
        displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: fps / 2, maximum: fps, preferred: fps)
    }

    /// Low Power or Full Resolution changed: the governor starts again from the top, and the skin is rebuilt
    /// (it makes its own savings).
    func applySettings(rebuild: Bool = false) {
        let s = Settings.shared
        governor = Governor(allowScale: !s.fullRes, fps: s.framesPerSecond)
        view.renderer.renderScale = governor.scale
        view.renderer.sampleCount = s.lowPower ? 1 : 4
        applyRate()
        if rebuild { scene.buildSkin() }
        settle()
    }

    /// Another scene, or the same one again.
    func rebuildSkin() {
        scene.buildSkin()
        governor = Governor(allowScale: !Settings.shared.fullRes, fps: Settings.shared.framesPerSecond)
        view.renderer.renderScale = governor.scale
        applyRate()
        settle()
    }

    /// The window was dragged (a preview) or the screens were rearranged: where the lens is has changed.
    func remeasure() {
        let f = isVisible && styleMask.contains(.titled) ? contentRect(forFrameRect: frame) : screenFrame
        scene.remeasure(Physical.metrics(frame: f, on: screen ?? homeScreen), screenFrame: f)
    }

    var readout: [String] {
        let size = view.drawableSize
        let drawn = view.renderer.renderSize(outWidth: Int(size.width), outHeight: Int(size.height))
        return scene.readout(drawn: drawn, scale: governor.scale, fps: governor.fps)
    }

    /// Render exactly one frame per simulation step.
    static let bench = CommandLine.arguments.contains("--bench")
    private var benchStart: CFTimeInterval?
    private var benchFrames = 0
    private var lastFrameKey = ""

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
        // The governor: hold the frame rate by drawing fewer pixels, and only then by halving the rate.
        if let last = lastTimestamp, CACurrentMediaTime() >= settleUntil, !WallpaperWindow.bench,
           let stepped = governor.frame((now - last) * 1000) {
            if stepped == .scale { view.renderer.renderScale = governor.scale } else { applyRate() }
            settle(1.5)
        }
        let dt = Float(min(now - (lastTimestamp ?? now), 1.0 / 15))
        lastTimestamp = now
        // A window dragged across the screen moves relative to the lens; notice, without rebuilding anything.
        if styleMask.contains(.titled) {
            let key = NSStringFromRect(frame)
            if key != lastFrameKey { lastFrameKey = key; remeasure() }
        }
        scene.step(dt)
        view.draw(scene.frameInput())
    }
}
