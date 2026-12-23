import AppKit
import QuartzCore

// Diorama — the shell (app.js): the skins, the eye (camera or mouse), the window projection.

/// The skins: what lives behind the glass. The box is the plain proof of concept, kept for checking the tracking.
enum Skins {
    static let names = ["theatre": "Paper Theatre", "office": "The Office", "computer": "Computer", "box": "Test Box"]

    static func make(_ key: String, _ ctx: SkinContext) -> Skin {
        switch key {
        case "office": return Office(ctx)
        case "computer": return Computer(ctx)
        case "box": return Room(ctx)
        default: return Theatre(ctx)
        }
    }
}

/// Where Calibrate assumes the viewer is sitting: straight in front of the window's centre, this far back.
private let CALIBRATE_DISTANCE = 0.6
/// A face not seen for this long is gone, and the view drifts back to the middle.
private let LOST_AFTER = 0.6

/// The one camera and the one head it follows, shared by every screen's window.
final class HeadSource {
    static let shared = HeadSource()
    let tracker = Tracker()
    private let filter = HeadFilter()
    /// The tracker's filtered head, in the camera frame.
    private(set) var headCam: P3?
    /// When a face was last found, seconds.
    private(set) var lastSeen = -Double.infinity
    private var lastSample: Double?
    private(set) var source: Tracker.Source?
    /// A note for the viewer (the camera could not be opened, the calibration's result).
    var note: (String, Double) -> Void = { text, _ in print("Diorama: \(text)") }
    /// The wallpaper is paused (the screen is asleep or locked): the camera is released until it wakes.
    private var suspended = false

    private init() {
        tracker.focalScale = { Settings.shared.focalScale }
        tracker.onSample = { [weak self] s in self?.onSample(s) }
    }

    /// One camera frame from the tracker.
    private func onSample(_ s: Tracker.Sample) {
        let dt = lastSample.map { s.time - $0 } ?? 0
        lastSample = s.time
        if let head = s.head {
            if s.time - lastSeen > LOST_AFTER { filter.reset() } // a viewer coming back starts clean
            source = s.source
            headCam = filter.filter(head, dt)
            lastSeen = s.time
        }
    }

    var seen: Bool { CACurrentMediaTime() - lastSeen <= LOST_AFTER }

    /// The tracked head in a window's frame, or nil if no face is in view. `lens` is where the lens is in that frame.
    func trackedHead(_ lens: P3) -> P3? {
        guard let headCam, seen else { return nil }
        return cameraToWindow(headCam, lens)
    }

    /// Switches head tracking on. The first time, this is when macOS asks for the camera; refused (or with no
    /// camera) the mouse looks round instead, as in the web version.
    func startCamera() {
        suspended = false
        tracker.start { [weak self] error in
            guard let self else { return }
            if let error {
                self.note("The camera is off (\(error.why)). Move the mouse to look around instead.", 9)
            } else {
                Settings.shared.tracking = "camera"
            }
        }
    }

    func stopCamera() {
        tracker.stop()
        Settings.shared.tracking = "mouse"
    }

    /// The screen sleeps, the session is locked: let go of the camera, and take it back afterwards if tracking is on.
    func suspend() {
        guard tracker.state != .off else { return }
        suspended = true
        tracker.stop()
    }

    func resume() {
        guard suspended else { return }
        suspended = false
        if Settings.shared.tracking == "camera" { tracker.start { _ in } }
    }

    /// Sit straight in front of the middle of the screen the camera is on, 60 cm back, and call this: it measures
    /// the camera. `cam` is the lens's nominal place in that screen's window frame.
    @discardableResult func calibrate(cam m: P3) -> Bool {
        let settings = Settings.shared
        guard tracker.state == .on, tracker.hasFace, seen else {
            note("Calibrate needs head tracking on and your face in view, looking at the screen.", 9)
            return false
        }
        // The distance read off a face scales with the focal length assumed (very nearly in proportion), so one
        // known distance fixes the focal length: step the scale until the face reads 60 cm. Sideways position
        // hardly depends on it, so it must be measured again at the new scale, not scaled with the distance.
        var scale = settings.focalScale
        for _ in 0..<5 {
            guard let p = tracker.remeasure(scale) else { note("Calibrate lost your face; try again.", 9); return false }
            scale *= CALIBRATE_DISTANCE / p.z
        }
        guard let p = tracker.remeasure(scale) else { note("Calibrate lost your face; try again.", 9); return false }
        // The head is by definition in front of the window's centre, which says where the lens is: the lens is
        // at (centre + what the camera measured), and the fix is that less its nominal place.
        settings.focalScale = scale
        settings.camFixX = p.x - m.x
        settings.camFixY = p.y - m.y
        filter.reset()
        headCam = p
        note(String(format: "Calibrated: camera field of view about %.0f degrees.", cameraFov()), 4)
        return true
    }

    func resetCalibration() {
        let s = Settings.shared
        s.focalScale = 1; s.camFixX = 0; s.camFixY = 0
        note("Calibration cleared.", 3)
    }

    /// The camera's horizontal field of view that the calibration implies, in degrees.
    func cameraFov() -> Double {
        let base = tan((DEFAULT_CAMERA_FOV * .pi / 180) / 2)
        return 2 * atan(base / Settings.shared.focalScale) * 180 / .pi
    }
}

/// The physical size of the screens and where the camera is among them.
///
/// The web version asks for the display's diagonal; macOS knows the panel's size in millimetres
/// (`CGDisplayScreenSize`), so the glass is measured, not guessed. There is one camera and one head. The camera
/// is taken to sit on top of the built-in display, in the middle (or of the main display, on a Mac without one),
/// and every other screen is placed beside it as the Displays arrangement has it, each at its own scale, all
/// in one plane: so each screen's window gets the head's position relative to its own centre, and each draws its
/// own correct view of its own box.
enum Physical {
    static func displayID(_ s: NSScreen) -> CGDirectDisplayID {
        (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
    }

    /// Metres per point on a screen.
    static func metresPerPoint(_ s: NSScreen) -> Double {
        let f = s.frame
        if let d = Settings.shared.diagonalOverride { return d * 0.0254 / hypot(f.width, f.height) }
        let mm = CGDisplayScreenSize(displayID(s))
        if mm.width > 10 { return Double(mm.width) / 1000 / f.width }
        // A display that does not say (a projector, some adapters): the web version's guess.
        let builtin = CGDisplayIsBuiltin(displayID(s)) != 0
        let guess: Double = builtin ? (f.width <= 1470 ? 14 : 16) : (f.width >= 3000 ? 27 : 24)
        return guess * 0.0254 / hypot(f.width, f.height)
    }

    /// The screen the camera is on.
    static var cameraScreen: NSScreen? {
        NSScreen.screens.first { CGDisplayIsBuiltin(displayID($0)) != 0 } ?? NSScreen.screens.first
    }

    /// A window's size in metres and where the lens is from its centre. `frame` is in global points (y up).
    static func metrics(frame: CGRect, on screen: NSScreen) -> WindowMetrics {
        let mpp = metresPerPoint(screen)
        let cam = cameraScreen ?? screen
        let cf = cam.frame, cmpp = metresPerPoint(cam)
        // From the camera screen's centre to the window's centre: the part inside the camera's screen at that
        // screen's scale, the rest at this screen's.
        func span(_ d: Double, _ half: Double) -> Double {
            let inside = clamp(d, -half, half)
            return inside * cmpp + (d - inside) * (screen === cam ? cmpp : mpp)
        }
        let cx = span(frame.midX - cf.midX, cf.width / 2), cy = span(frame.midY - cf.midY, cf.height / 2)
        // The lens: top centre of its screen, 8 mm above the picture's edge.
        let lens = P3(0 - cx, cf.height / 2 * cmpp + 0.008 - cy, 0)
        return WindowMetrics(width: frame.width * mpp, height: frame.height * mpp, metresPerPx: mpp, cam: lens)
    }
}

/// One window's diorama: its skin, built to the window's physical size, and the eye it is drawn for.
final class Diorama {
    let settings = Settings.shared
    private(set) var metrics: WindowMetrics
    private(set) var skin: Skin!
    private(set) var skinKey: String
    /// The window in global points, for the mouse (nil in a test render).
    var screenFrame: CGRect?
    /// The eye the frame is drawn for, in the window frame, metres.
    private(set) var eye = REST_HEAD
    /// A fixed eye (`--head x y z`).
    var pinned: P3?
    /// A debugging close-up (`--crop x y k`): the same view, a part of it filling the screen.
    var crop: (x: Double, y: Double, k: Double)?
    /// The mouse's stand-in for the head's distance. (The web version's wheel changes it; a wallpaper gets no wheel.)
    var mouseZ = REST_HEAD.z
    /// A pointer for test renders, as fractions of the window (y up).
    var fakePointer: CGPoint?
    private(set) var time: Float = 0
    /// A line from the skin (a chapter's caption).
    var say: (String) -> Void = { _ in }
    private var eventAt: Float?
    private var eventName: String?

    init(metrics: WindowMetrics, screenFrame: CGRect?) {
        self.metrics = metrics
        self.screenFrame = screenFrame
        skinKey = settings.skin
        buildSkin()
    }

    /// Replaces what is behind the glass.
    func buildSkin() {
        skinKey = settings.skin
        skin = nil // let go of the old one's textures before the new one makes its own
        skin = Skins.make(skinKey, SkinContext(width: Float(metrics.width), height: Float(metrics.height), lowPower: settings.lowPower,
                                               mode: settings.ledMode, say: { [weak self] text in self?.say(text) }))
        armEvent()
    }

    /// `--event name`, a flag for testing: start one of the skin's random events once it has settled (3 s in).
    private func armEvent() {
        let a = CommandLine.arguments
        if let i = a.firstIndex(of: "--event"), i + 1 < a.count { eventName = a[i + 1]; eventAt = time + 3 }
    }

    /// The window moved or changed screens: measure again (cheap; nothing is rebuilt unless its size changed).
    func remeasure(_ m: WindowMetrics, screenFrame: CGRect?) {
        let resized = abs(m.width - metrics.width) > 1e-6 || abs(m.height - metrics.height) > 1e-6
        metrics = m
        self.screenFrame = screenFrame
        if resized { buildSkin() }
    }

    /// Where the lens is in the window frame: on top of the display, in the middle, moved by the calibration.
    var lens: P3 {
        let c = metrics.cam
        return P3(c.x + settings.camFixX, c.y + settings.camFixY, c.z)
    }

    /// The pointer's place in the window, as fractions (y up).
    private var pointer: CGPoint {
        if let fakePointer { return fakePointer }
        guard let f = screenFrame else { return CGPoint(x: 0.5, y: 0.5) }
        let p = NSEvent.mouseLocation
        // On another screen the pointer still leans the view, but only so far.
        return CGPoint(x: clamp((p.x - f.minX) / f.width, -0.5, 1.5), y: clamp((p.y - f.minY) / f.height, -0.5, 1.5))
    }

    /// The eye a mouse stands in for: the pointer's place in the window is the head's place in front of it.
    private func mouseHead() -> P3 {
        let m = metrics, p = pointer
        return P3((p.x - 0.5) * max(0.7, m.width * 1.6), (p.y - 0.5) * max(0.45, m.height * 1.6), mouseZ)
    }

    private func updateEye(_ dt: Double) {
        if let pinned { eye = pinned; return }
        let target: P3, tau: Double
        let head = HeadSource.shared
        if head.tracker.state == .on {
            let h = head.trackedHead(lens)
            // Tracking: follow at once (the filter has done the smoothing; this only spans the gap between camera
            // frames). Face lost: drift back to the middle slowly, so a glance away does not jerk the picture.
            target = h ?? REST_HEAD; tau = h != nil ? 0.03 : 1.4
        } else {
            target = mouseHead(); tau = 0.1
        }
        let k = 1 - exp(-dt / tau)
        eye.x += (target.x - eye.x) * k
        eye.y += (target.y - eye.y) * k
        eye.z += (target.z - eye.z) * k
        eye.z = max(eye.z, MIN_EYE_Z)
    }

    func step(_ dt: Float) {
        time += dt
        updateEye(Double(dt))
        if let at = eventAt, time >= at {
            eventAt = nil
            skin.trigger(eventName)
        }
        skin.step(dt, time, eye.v3)
    }

    /// What the renderer needs for this frame.
    func frameInput() -> FrameInput {
        let m = metrics, e = eye
        var f = windowFrustum(e, m.width / 2, m.height / 2, near: 0.01, far: 40)
        if let crop {
            let cx = (f.left + f.right) / 2 + crop.x * (f.right - f.left) / 2, cy = (f.bottom + f.top) / 2 + crop.y * (f.top - f.bottom) / 2
            let hw = (f.right - f.left) / 2 / crop.k, hh = (f.top - f.bottom) / 2 / crop.k
            f.left = cx - hw; f.right = cx + hw; f.bottom = cy - hh; f.top = cy + hh
        }
        skin.update()
        // A skin may say how it wants to be finished (contact shadows, bloom, exposure); the box asks for little.
        let look = skin.look ?? Look(ao: Look.AO(radius: Float(m.height) * 0.12, intensity: 0.6), bloom: nil)
        return FrameInput(world: skin.world, look: look, gi: skin.gi, eye: P3(e.x, e.y, max(e.z, MIN_EYE_Z)).v3, frustum: f, time: time,
                          lowPower: settings.lowPower, layers: skin.cameraLayers)
    }

    // MARK: - The readout

    func readout(drawn: (Int, Int), scale: Double, fps: Int) -> [String] {
        func cm(_ v: Double) -> String { String(format: "%@%4.1f cm", v >= 0 ? "+" : "−", abs(v * 100)) }
        let e = eye, m = metrics, head = HeadSource.shared, t = head.tracker
        let source: String
        if pinned != nil { source = "pinned from the command line" } else if t.state == .on {
            let what = !head.seen ? "nobody in view: drifting to centre" : head.source == .body ? "face lost: following your head and shoulders" : "face in view"
            source = String(format: "camera %.0f Hz · %@", t.rate, what)
        } else { source = t.state == .starting ? "camera starting…" : "mouse" }
        return [
            "eye   x \(cm(e.x))   y \(cm(e.y))   distance \(String(format: "%.1f", e.z * 100)) cm",
            "input \(source)",
            String(format: "ruler eye corners %.1f mm apart (typical; Vision gives no iris to measure by) · backup %@", t.meter.span * 1000,
                   t.poseSeen ? String(format: "ready, shoulders %.0f cm%@", t.body.shoulders * 100, t.body.taught > 0 ? "" : " (typical)") : "not seen yet"),
            "drawn \(drawn.0) x \(drawn.1) (\(Int((scale * 100).rounded()))% of native) at \(fps) fps",
            String(format: "glass %.1f x %.1f cm · camera fov ≈ %.0f°", m.width * 100, m.height * 100, head.cameraFov()),
        ]
    }
}
