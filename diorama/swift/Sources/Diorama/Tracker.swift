import AVFoundation
import CoreGraphics
import ImageIO
import QuartzCore
import Vision

// Diorama — the camera and the face tracker (tracker.js).
//
// The picture never leaves the app: frames come from AVFoundation at a low resolution, each is handed to the
// Vision framework on this Mac, and what comes out is a handful of points on the face. Only where the eyes are
// is kept. Nothing is recorded, stored or sent anywhere, and when tracking is off (or the screen sleeps, or the
// wallpaper is paused) the capture session is torn down, so the camera's light is out.
//
// The web version tracks with MediaPipe's Face Landmarker (478 points, with the irises); Vision gives the
// outline of each eye and no iris. headpose.js's maths is written in MediaPipe's landmark slots, so the eye
// outlines are put into the slots it reads (the two corners and the two lids of each eye), and the measurement
// runs unchanged. What Vision cannot supply:
//
//   the iris ring   so the eye-corner ruler is never taught this viewer's own span, and stays at the typical
//                   90 mm (`hasIrises: false`). Calibrate takes the resulting error in distance out.
//   landmark depth  MediaPipe's z says how far the head is turned; Vision reports the turn itself (yaw), which
//                   is turned into the same depth difference between the two outer corners.
//
// The backup (the web's Pose Landmarker) is Vision's body pose request: nose, eyes, ears and shoulders.

/// A laptop or desktop webcam's horizontal field of view, in degrees, before calibration. They run from about
/// 55 (older laptop cameras) to 80 (wide desk cameras); the Calibrate action replaces the guess with a
/// measurement, so this only has to be near enough for the first look. (`--camera-fov` sets another.)
let DEFAULT_CAMERA_FOV: Double = {
    let a = CommandLine.arguments
    if let i = a.firstIndex(of: "--camera-fov"), i + 1 < a.count, let v = Double(a[i + 1]), v > 20, v < 150 { return v }
    return 62
}()

/// While the face tracker has the viewer, the pose request runs only on every Nth camera frame: often enough to
/// keep learning the viewer's shoulders, seldom enough to cost little. When the face is lost it runs on every frame.
private let POSE_EVERY = 6

enum TrackerError: Error {
    case denied, noCamera, failed(String)
    /// As the web version's note words it.
    var why: String {
        switch self {
        case .denied: return "permission was not given"
        case .noCamera: return "no camera was found"
        case let .failed(s): return s
        }
    }
}

/// What Vision found in one picture, in the web version's terms.
struct VisionFrame {
    /// MediaPipe-indexed face landmarks (only the eyes' slots are filled), or nil if no face was found.
    var landmarks: [Landmark]?
    /// MediaPipe-indexed pose landmarks (head and shoulders), or nil if not asked for or not found.
    var pose: [Landmark]?
    var width: Double, height: Double
}

/// Vision on one picture. Used from the camera's queue, and by `--face-image` on a still.
final class FaceFinder {
    private let face = VNDetectFaceLandmarksRequest()
    private let body = VNDetectHumanBodyPoseRequest()
    private var frames = 0

    /// - Parameter wantPose: nil runs the backup as the tracker does (when the face is lost, and every Nth frame).
    func find(_ handler: VNImageRequestHandler, width: Double, height: Double, wantPose: Bool? = nil) -> VisionFrame {
        var out = VisionFrame(landmarks: nil, pose: nil, width: width, height: height)
        do {
            try handler.perform([face])
            // The biggest face is the viewer.
            if let obs = (face.results ?? []).max(by: { $0.boundingBox.width < $1.boundingBox.width }) {
                out.landmarks = FaceFinder.landmarks(obs, width, height)
            }
        } catch {
            print("Diorama: the face tracker failed on a frame: \(error.localizedDescription)")
        }
        frames += 1
        if wantPose ?? (out.landmarks == nil || frames % POSE_EVERY == 0) {
            do {
                try handler.perform([body])
                if let obs = body.results?.first { out.pose = FaceFinder.pose(obs) }
            } catch {
                print("Diorama: the pose backup failed on a frame: \(error.localizedDescription)")
            }
        }
        return out
    }

    /// One face's eye outlines, put where headpose.js looks for them. Coordinates are normalised to the
    /// picture with y DOWN (Vision's own origin is the bottom-left corner).
    static func landmarks(_ obs: VNFaceObservation, _ width: Double, _ height: Double) -> [Landmark]? {
        guard let l = obs.landmarks, let e0 = l.leftEye, let e1 = l.rightEye else { return nil }
        let size = CGSize(width: width, height: height)
        func points(_ r: VNFaceLandmarkRegion2D) -> [(Double, Double)] {
            r.pointsInImage(imageSize: size).map { (Double($0.x), height - Double($0.y)) } // pixels, y down
        }
        let pa = points(e0), pb = points(e1)
        guard pa.count >= 4, pb.count >= 4 else { return nil }
        func centre(_ p: [(Double, Double)]) -> (Double, Double) {
            (p.reduce(0) { $0 + $1.0 } / Double(p.count), p.reduce(0) { $0 + $1.1 } / Double(p.count))
        }
        // Whichever Vision calls left, the eye on the picture's left goes into MediaPipe's first eye (the
        // viewer's right: 33, 133, 159, 145) and the other into the second (263, 362, 386, 374).
        var first = pa, second = pb
        if centre(first).0 > centre(second).0 { swap(&first, &second) }
        let c0 = centre(first), c1 = centre(second)
        var ax = c1.0 - c0.0, ay = c1.1 - c0.1 // the line through both eyes, from the picture's left to its right
        let al = hypot(ax, ay)
        guard al > 1e-6 else { return nil }
        ax /= al; ay /= al
        /// An eye's corners (its extremes along the line of the eyes) and its lids (its extremes across it).
        func eye(_ p: [(Double, Double)]) -> (lo: (Double, Double), hi: (Double, Double), upper: (Double, Double), lower: (Double, Double)) {
            func along(_ q: (Double, Double)) -> Double { q.0 * ax + q.1 * ay }
            func across(_ q: (Double, Double)) -> Double { -q.0 * ay + q.1 * ax } // down the face
            let lo = p.min { along($0) < along($1) }!, hi = p.max { along($0) < along($1) }!
            let upper = p.min { across($0) < across($1) }!, lower = p.max { across($0) < across($1) }!
            return (lo, hi, upper, lower)
        }
        let a = eye(first), b = eye(second)
        var lm = [Landmark](repeating: Landmark(0, 0, z: 0), count: FaceIndex.last + 1)
        func put(_ i: Int, _ q: (Double, Double), z: Double = 0) { lm[i] = Landmark(q.0 / width, q.1 / height, z: z) }
        let E = FaceIndex.eyes
        // A turned head: the far outer corner is deeper than the near one by (the span across) x tan(yaw), in
        // the landmarks' own scale (the picture's width), which is all the measurement uses the depth for.
        let acrossPx = hypot(b.hi.0 - a.lo.0, b.hi.1 - a.lo.1)
        let yaw = abs(obs.yaw?.doubleValue ?? 0)
        let dz = yaw < 1.4 ? acrossPx * tan(yaw) / width : 0
        put(E[0].outer, a.lo); put(E[0].inner, a.hi); put(E[0].upper, a.upper); put(E[0].lower, a.lower)
        put(E[1].outer, b.hi, z: dz); put(E[1].inner, b.lo); put(E[1].upper, b.upper); put(E[1].lower, b.lower)
        // The pupils stand in for the iris centres (the preview and nothing else reads them).
        if let p0 = l.leftPupil.map(points)?.first, let p1 = l.rightPupil.map(points)?.first {
            let (l0, l1) = p0.0 < p1.0 ? (p0, p1) : (p1, p0)
            put(FaceIndex.irisCentres[0], l0); put(FaceIndex.irisCentres[1], l1)
        }
        return lm
    }

    /// A body's head and shoulders in MediaPipe's pose slots (0 nose, 2 and 5 the eyes, 7 and 8 the ears, 11 and
    /// 12 the shoulders); `visibility` is Vision's confidence, 0 for a joint it did not find.
    static func pose(_ obs: VNHumanBodyPoseObservation) -> [Landmark]? {
        guard let pts = try? obs.recognizedPoints(.all) else { return nil }
        var pose = [Landmark](repeating: Landmark(0, 0, z: 0, visibility: 0), count: 13)
        let slots: [(VNHumanBodyPoseObservation.JointName, Int)] = [(.nose, PoseIndex.nose), (.leftEye, PoseIndex.eyeA), (.rightEye, PoseIndex.eyeB),
                                                                    (.leftEar, PoseIndex.earA), (.rightEar, PoseIndex.earB),
                                                                    (.leftShoulder, PoseIndex.shoulderA), (.rightShoulder, PoseIndex.shoulderB)]
        var any = false
        for (joint, i) in slots {
            guard let p = pts[joint], p.confidence > 0 else { continue }
            pose[i] = Landmark(Double(p.location.x), 1 - Double(p.location.y), z: 0, visibility: Double(p.confidence))
            any = true
        }
        return any ? pose : nil
    }
}

final class Tracker: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    enum State { case off, starting, on }
    enum Source { case face, body }

    struct Sample {
        /// The point between the eyes in the camera frame in metres, or nil when the viewer was not found.
        let head: P3?
        let source: Source?
        let time: Double
    }

    /// Called on the main thread for every camera frame.
    var onSample: ((Sample) -> Void)?
    /// The calibration's correction to the default focal length (1 before calibration).
    var focalScale: () -> Double = { 1 }

    let meter = HeadMeter()
    let body = BodyMeter()
    private(set) var state = State.off
    /// Camera frames tracked per second, smoothed.
    private(set) var rate = 0.0
    /// Whether the backup has answered yet.
    private(set) var poseSeen = false
    /// The latest face's landmarks, kept for calibration.
    private var last: (landmarks: [Landmark], width: Double, height: Double)?
    private var lastTime: Double?

    private var session: AVCaptureSession?
    private let queue = DispatchQueue(label: "com.zeblawrence.diorama.camera", qos: .userInitiated)
    private var finder = FaceFinder()
    /// start/stop pairs: a start that finishes after a stop must not come alive.
    private var generation = 0
    /// Read on the camera's queue: frames from a session that has been stopped are dropped.
    private let live = Live()
    private final class Live { private let lock = NSLock(); private var g = -1
        var generation: Int { get { lock.lock(); defer { lock.unlock() }; return g } set { lock.lock(); g = newValue; lock.unlock() } } }

    /// Switches the camera on. If macOS has not been asked for the camera yet, this is what makes it ask.
    /// `done` is called on the main thread: nil, or why not (permission refused, no camera).
    func start(_ done: @escaping (TrackerError?) -> Void) {
        guard state == .off else { done(nil); return }
        generation += 1
        let gen = generation
        state = .starting
        func fail(_ e: TrackerError) {
            if gen == generation { stop() }
            done(e)
        }
        func open() {
            guard gen == generation else { return }
            guard let device = AVCaptureDevice.default(for: .video) else { fail(.noCamera); return }
            let session = AVCaptureSession()
            do {
                let input = try AVCaptureDeviceInput(device: device)
                session.beginConfiguration()
                // A small picture is plenty: the eyes' corners are found to a fraction of a pixel, and a face
                // tracker's cost goes with the pixels.
                if session.canSetSessionPreset(.vga640x480) { session.sessionPreset = .vga640x480 }
                guard session.canAddInput(input) else { throw TrackerError.failed("it could not be opened") }
                session.addInput(input)
                let output = AVCaptureVideoDataOutput()
                output.alwaysDiscardsLateVideoFrames = true
                output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
                output.setSampleBufferDelegate(self, queue: queue)
                guard session.canAddOutput(output) else { throw TrackerError.failed("it could not be opened") }
                session.addOutput(output)
                // The picture as the lens sees it, not a mirror: headpose's frames of reference assume that.
                if let c = output.connection(with: .video), c.isVideoMirroringSupported {
                    c.automaticallyAdjustsVideoMirroring = false
                    c.isVideoMirrored = false
                }
                session.commitConfiguration()
                // Thirty frames a second is as fast as the head needs following; cameras that offer more are held to it.
                if (try? device.lockForConfiguration()) != nil {
                    let want = CMTime(value: 1, timescale: 30)
                    if device.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.minFrameDuration <= want && want <= $0.maxFrameDuration }) {
                        device.activeVideoMinFrameDuration = want
                        device.activeVideoMaxFrameDuration = want
                    }
                    device.unlockForConfiguration()
                }
            } catch let e as TrackerError {
                fail(e); return
            } catch {
                fail(.failed(error.localizedDescription)); return
            }
            self.session = session
            live.generation = gen
            finder = FaceFinder()
            state = .on
            lastTime = nil
            poseSeen = false
            meter.reset()
            body.reset()
            queue.async { session.startRunning() }
            done(nil)
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: open()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                DispatchQueue.main.async { if ok { open() } else { fail(.denied) } }
            }
        default: fail(.denied)
        }
    }

    /// Switches the camera off and lets go of it: the session is stopped and released, so the light goes out.
    func stop() {
        generation += 1
        live.generation = -1
        state = .off
        if let s = session {
            session = nil
            queue.async {
                s.stopRunning()
                for i in s.inputs { s.removeInput(i) }
                for o in s.outputs { s.removeOutput(o) }
            }
        }
        last = nil
        rate = 0
    }

    /// The camera's focal length in pixels: the default field of view, corrected by the calibration (or by `scale`).
    func focal(_ width: Double, scale: Double? = nil) -> Double {
        focalFromFov(width, DEFAULT_CAMERA_FOV) * (scale ?? focalScale())
    }

    /// The latest face measured again at another focal scale, without teaching the meter anything.
    func remeasure(_ scale: Double) -> P3? {
        guard let l = last else { return nil }
        return meter.measure(l.landmarks, l.width, l.height, focal(l.width, scale: scale), learn: false, hasIrises: false)
    }

    var hasFace: Bool { last != nil }

    // One camera frame, on the camera's queue: Vision here, the measuring on the main thread.
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let gen = live.generation
        guard gen >= 0, let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let w = Double(CVPixelBufferGetWidth(pixels)), h = Double(CVPixelBufferGetHeight(pixels))
        let found = finder.find(VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up, options: [:]), width: w, height: h)
        let now = CACurrentMediaTime()
        DispatchQueue.main.async { [weak self] in
            guard let self, gen == self.generation, self.state == .on else { return }
            self.tick(found, now)
        }
    }

    /// tracker.js's `tick`, from the measuring on.
    private func tick(_ v: VisionFrame, _ now: Double) {
        if let lastTime {
            let dt = now - lastTime
            if dt > 0 { rate += (1 / dt - rate) * 0.1 }
        }
        lastTime = now
        let w = v.width, h = v.height, f = focal(w)
        var head = v.landmarks.flatMap { meter.measure($0, w, h, f, hasIrises: false) }
        last = head != nil ? (v.landmarks!, w, h) : nil
        var source: Source? = head != nil ? .face : nil
        if let pose = v.pose {
            poseSeen = true
            if let head { body.learn(pose, w, h, f, head) } else {
                head = body.measure(pose, w, h, f)
                if head != nil { source = .body }
            }
        }
        onSample?(Sample(head: head, source: source, time: now))
    }

    // MARK: - `--face-image`

    /// Runs the tracker's whole path on a still picture, as if it were one camera frame, and says what it found.
    static func report(imageAt path: String) -> String {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return "could not read \(path)" }
        let w = Double(image.width), h = Double(image.height)
        let start = CACurrentMediaTime()
        let found = FaceFinder().find(VNImageRequestHandler(cgImage: image, orientation: .up, options: [:]), width: w, height: h, wantPose: true)
        let took = CACurrentMediaTime() - start
        let f = focalFromFov(w, DEFAULT_CAMERA_FOV)
        var lines = [String(format: "picture %.0f x %.0f, camera field of view %.0f degrees (focal length %.0f px); Vision took %.0f ms (first use, models loading)", w, h, DEFAULT_CAMERA_FOV, f, took * 1000)]
        func show(_ name: String, _ p: P3?) {
            guard let p else { lines.append("\(name): not found"); return }
            // The lens is taken to be at the top of a 16-inch display, in the middle (as a test render's is).
            let m = windowMetrics(diagonalInches: Settings.shared.diagonalOverride ?? 16, screenW: 1280, screenH: 800, innerW: 1280, innerH: 800)
            let q = cameraToWindow(p, m.cam)
            lines.append(String(format: "%@: camera frame (%+.3f, %+.3f, %.3f) m; window frame (%+.3f, %+.3f, %.3f) m", name, p.x, p.y, p.z, q.x, q.y, q.z))
        }
        let meter = HeadMeter()
        if let lm = found.landmarks {
            let E = FaceIndex.eyes
            lines.append(String(format: "face: outer eye corners at (%.3f, %.3f) and (%.3f, %.3f) of the picture, eyes open %.2f and %.2f, turn %.0f degrees",
                                lm[E[0].outer].x, lm[E[0].outer].y, lm[E[1].outer].x, lm[E[1].outer].y,
                                meter.openness(lm, E[0], w, h), meter.openness(lm, E[1], w, h),
                                atan(((lm[E[1].outer].z ?? 0) * w) / max(1e-6, hypot((lm[E[1].outer].x - lm[E[0].outer].x) * w, (lm[E[1].outer].y - lm[E[0].outer].y) * h))) * 180 / .pi))
        }
        let head = meter.measure(found.landmarks, w, h, f, hasIrises: false)
        show("head (face)", head)
        let body = BodyMeter()
        if let pose = found.pose {
            if let at = BodyMeter.headPoint(pose) { lines.append(String(format: "body: head point at (%.3f, %.3f) of the picture", at.x, at.y)) }
            if let head { body.learn(pose, w, h, f, head) }
            lines.append(String(format: "body: shoulders %@", BodyMeter.shoulderAngle(pose, w, h, f).map { String(format: "subtend %.1f degrees", $0 * 180 / .pi) } ?? "not both in view"))
            // The backup alone, with the typical shoulder ruler (untaught), as it would answer with the face lost.
            show("head (body backup, untaught)", BodyMeter().measure(pose, w, h, f))
            if head != nil { show("head (body backup, taught by this face)", body.measure(pose, w, h, f)) }
        } else {
            lines.append("body: not found")
        }
        // A second pass, timed: what a camera frame costs once the models are loaded.
        let finder = FaceFinder()
        _ = finder.find(VNImageRequestHandler(cgImage: image, orientation: .up, options: [:]), width: w, height: h, wantPose: false)
        var faceTime = 0.0, bothTime = 0.0
        let n = 20
        for _ in 0..<n {
            var t = CACurrentMediaTime()
            _ = finder.find(VNImageRequestHandler(cgImage: image, orientation: .up, options: [:]), width: w, height: h, wantPose: false)
            faceTime += CACurrentMediaTime() - t
            t = CACurrentMediaTime()
            _ = finder.find(VNImageRequestHandler(cgImage: image, orientation: .up, options: [:]), width: w, height: h, wantPose: true)
            bothTime += CACurrentMediaTime() - t
        }
        lines.append(String(format: "cost: %.1f ms a frame for the face, %.1f ms with the body backup (wall time on this picture, average of %d)",
                            faceTime / Double(n) * 1000, bothTime / Double(n) * 1000, n))
        return lines.joined(separator: "\n")
    }
}
