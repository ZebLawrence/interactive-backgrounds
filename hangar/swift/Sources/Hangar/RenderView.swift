import AppKit
import Metal
import QuartzCore

/// A Metal-backed view that draws the base only when asked (once per simulation step), so the frame rate is
/// under our control. The passes themselves are the scene's (`Scene.render`) and the renderer's
/// (`FrameRenderer`): shadow maps, a room probe, the slime's mirror, the scene into a multisampled HDR target,
/// ambient occlusion, haze, bloom, ACES tone mapping and sRGB encoding into the window.
final class RenderView: NSView {
    private let gpu = GPU.shared
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    let renderer = FrameRenderer()

    /// Low Power (Ruling R26): the drawing buffer is capped at about 1920x1080 pixels in all (the layer scales
    /// it up to the window). Default mode never goes below native.
    var lowPower = false {
        didSet { if lowPower != oldValue { updateDrawableSize() } }
    }

    private let inFlight = DispatchSemaphore(value: FrameRing.count)
    private var pendingCapture: ((CGImage?) -> Void)?
    /// `--stats` (the web version's `?perf`): log frame timing every few seconds.
    static let logStats = CommandLine.arguments.contains("--stats")
    private var statTime: Double = 0
    private var statFrames = 0
    /// Called on the main queue with each frame's GPU time in ms (the governor's probe).
    var onGpuTime: ((Double) -> Void)?
    /// A line for the `--stats` log (the governor's state, the scene's memory).
    var statsNote: (() -> String)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func makeBackingLayer() -> CALayer {
        let l = CAMetalLayer()
        l.device = gpu.device
        l.pixelFormat = GPU.drawableFormat
        l.framebufferOnly = true
        l.isOpaque = true
        l.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        return l
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    /// Native resolution: the view's size x the backing scale, capped at 2 (app.js applyPixelRatio).
    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let dpr = min(Double(scale), 2)
        let ratio = lowPower ? Settings.lowPowerRatio(Double(bounds.width), Double(bounds.height), dpr) : dpr
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: max(1, (Double(bounds.width) * ratio).rounded()), height: max(1, (Double(bounds.height) * ratio).rounded()))
    }

    var drawablePixels: (Int, Int) { (Int(metalLayer.drawableSize.width), Int(metalLayer.drawableSize.height)) }

    /// Read back the next presented frame (used by the `--snapshot` debug flag).
    func captureNextFrame(_ completion: @escaping (CGImage?) -> Void) {
        metalLayer.framebufferOnly = false
        pendingCapture = completion
    }

    // MARK: - Frame

    func draw(scene: Scene) {
        let size = metalLayer.drawableSize
        guard size.width > 0, size.height > 0 else { return }
        // Don't run more than `FrameRing.count` frames ahead of the GPU.
        guard inFlight.wait(timeout: .now() + 0.1) == .success else { return }
        guard let drawable = metalLayer.nextDrawable(), let cb = gpu.queue.makeCommandBuffer() else {
            inFlight.signal()
            return
        }
        let w = drawable.texture.width, h = drawable.texture.height
        scene.render(cb, output: drawable.texture)
        if let capture = pendingCapture {
            pendingCapture = nil
            encodeCapture(cb, drawable.texture, capture)
        }
        cb.addCompletedHandler { [inFlight, weak self] cb in
            inFlight.signal()
            let gpuTime = cb.gpuEndTime - cb.gpuStartTime
            DispatchQueue.main.async {
                guard let self else { return }
                self.onGpuTime?(gpuTime * 1000)
                guard RenderView.logStats else { return }
                self.statTime += gpuTime
                self.statFrames += 1
                if self.statFrames == 180 {
                    print(String(format: "GPU %.2f ms/frame at %dx%d%@", self.statTime / 180 * 1000, w, h, self.statsNote.map { " · " + $0() } ?? ""))
                    fflush(stdout)
                    self.statTime = 0
                    self.statFrames = 0
                }
            }
        }
        cb.present(drawable)
        cb.commit()
    }

    /// Render without a window (the display may be asleep): step nothing, draw one frame of `scene`
    /// into an offscreen texture and wait for it. Returns the image if `capture`, and the GPU time.
    func renderOffscreen(scene: Scene, width w: Int, height h: Int, capture: Bool) -> (CGImage?, Double) {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: GPU.drawableFormat, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        if offscreen?.width != w || offscreen?.height != h { offscreen = gpu.device.makeTexture(descriptor: d) }
        let out = offscreen!
        let cb = gpu.queue.makeCommandBuffer()!
        scene.render(cb, output: out)
        var image: CGImage?
        if capture { encodeCapture(cb, out) { image = $0 } }
        cb.commit()
        cb.waitUntilCompleted()
        if let error = cb.error { NSLog("Hangar: the frame's command buffer failed: \(error)") }
        if capture {
            // The capture's completion hops to the main queue; let it run.
            let until = Date().addingTimeInterval(2)
            while image == nil && Date() < until { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        }
        return (image, cb.gpuEndTime - cb.gpuStartTime)
    }

    private var offscreen: MTLTexture?

    private func encodeCapture(_ cb: MTLCommandBuffer, _ tex: MTLTexture, _ capture: @escaping (CGImage?) -> Void) {
        let w = tex.width, h = tex.height, bytesPerRow = w * 4
        guard let buffer = gpu.device.makeBuffer(length: bytesPerRow * h, options: .storageModeShared),
              let blit = cb.makeBlitCommandEncoder() else { capture(nil); return }
        blit.copy(from: tex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: w, height: h, depth: 1), to: buffer,
                  destinationOffset: 0, destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: bytesPerRow * h)
        blit.endEncoding()
        cb.addCompletedHandler { _ in
            let data = Data(bytes: buffer.contents(), count: bytesPerRow * h)
            let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info,
                                provider: CGDataProvider(data: data as CFData)!, decode: nil,
                                shouldInterpolate: false, intent: .defaultIntent)
            DispatchQueue.main.async { capture(image) }
        }
    }
}
