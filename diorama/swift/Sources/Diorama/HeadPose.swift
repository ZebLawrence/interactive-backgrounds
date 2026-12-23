import Foundation

// Diorama — from a face in a camera picture to an eye position in front of the screen, in metres (headpose.js).
// Pure maths.
//
// Frames of reference, all right-handed, all in metres:
//
//   camera frame   origin at the camera's lens; +x to the picture's right, +y down the picture, +z out of the
//                  lens toward the viewer. This is the frame a pinhole camera measures in.
//   window frame   origin at the centre of the screen; +x to the viewer's right as they face the screen,
//                  +y up, +z out of the screen toward the viewer. This is the world the box is built in.
//
// A camera faces the viewer, so its picture is not a mirror: someone who steps to THEIR right moves to the
// picture's LEFT. Both x and y flip between the two frames; z does not.

/// The diameter of a human iris (the horizontal visible iris diameter). It is close to 11.7 mm in every adult,
/// +/- 0.5 mm, whatever the size of the face, which makes it the best ruler a single camera has for distance.
let IRIS_DIAMETER = 0.0117

/// Where the viewer is assumed to be until a face is seen, and where the view returns when they leave.
let REST_HEAD = P3(0, 0, 0.6)

/// One landmark in normalised picture coordinates (x, y in 0..1 from the picture's top-left; z in the same
/// scale as x, where the tracker gives one; `visibility` where the tracker says how sure it is).
struct Landmark {
    var x: Double, y: Double
    var z: Double? = nil
    var visibility: Double? = nil
    init(_ x: Double, _ y: Double, z: Double? = nil, visibility: Double? = nil) { self.x = x; self.y = y; self.z = z; self.visibility = visibility }
}

// MediaPipe Face Landmarker indices (the 478-point mesh with refined irises), which the web version's maths is
// written in; the native tracker (Tracker.swift) fills in the same slots from Vision's landmarks. Each iris is
// a centre and four points round its edge, in the order right, top, left, bottom of the picture. Each eye is
// its two corners and the middle of its upper and lower lids.
enum FaceIndex {
    static let irises = [[469, 470, 471, 472], [474, 475, 476, 477]]
    static let irisCentres = [468, 473]
    static let eyes: [(outer: Int, inner: Int, upper: Int, lower: Int)] = [(33, 133, 159, 145), (263, 362, 386, 374)]
    static let last = 477
}

/// The distance between the outer corners of a typical adult's eyes, in metres, used until this viewer's own
/// has been measured against their irises (a second or so). It varies by about 5% between people.
let EYE_SPAN_DEFAULT = 0.09
/// An eye counts as open when its lids are at least this fraction of its width apart. Wide open is about 0.3,
/// a smiling face measured 0.24, shut is under 0.1.
private let OPEN_EYE = 0.16

/// The focal length in pixels of a camera whose picture is `width` pixels across a `fovDeg` horizontal field.
func focalFromFov(_ width: Double, _ fovDeg: Double) -> Double {
    (width / 2) / tan((fovDeg * .pi / 180) / 2)
}

/// The unit ray from the lens through a landmark, in the camera frame.
private func ray(_ px: Double, _ py: Double, _ w: Double, _ h: Double, _ f: Double) -> (Double, Double, Double) {
    let x = (px * w - w / 2) / f, y = (py * h - h / 2) / f, l = (x * x + y * y + 1).squareRoot()
    return (x / l, y / l, 1 / l)
}
private func ray(_ p: Landmark, _ w: Double, _ h: Double, _ f: Double) -> (Double, Double, Double) { ray(p.x, p.y, w, h, f) }

/// The angle between two unit rays; the chord form keeps its precision for the small angles an iris subtends.
private func angle(_ a: (Double, Double, Double), _ b: (Double, Double, Double)) -> Double {
    let dx = a.0 - b.0, dy = a.1 - b.1, dz = a.2 - b.2
    return 2 * asin(min(1, (dx * dx + dy * dy + dz * dz).squareRoot() / 2))
}

/// Measures where the viewer's eyes are from one face's landmarks.
///
/// Distance needs a ruler of known length on the face, and there are two candidates, each with a flaw:
///
///   the iris           11.7 mm in everyone, so it needs no calibration to the person. But it is 20 pixels
///                      across, so the distance read from it is noisy, and when the viewer BLINKS the lids
///                      cover it, the landmarks collapse, and the distance jumps: the scene lurches in and out.
///   the eye corners    the span between the outer corners of the eyes is 150 pixels across, rigid, and does
///                      not care about blinking. But it differs from person to person.
///
/// So the corners are the ruler, and the irises calibrate it: while the eyes are open, the span's length for
/// this viewer is learned slowly as (11.7 mm x the span's angular size / the iris's angular size). A blink
/// teaches nothing and changes nothing.
///
/// Sizes are compared as ANGLES between rays from the lens, not as pixel lengths. A flat picture stretches
/// things toward its edges (by 1 / cos of the angle off the axis, along the radius), so a face near the side
/// of the frame looks bigger in pixels than it is, reads as nearer, and its sideways position comes out short.
/// Angles do not have that error.
///
/// A turned head foreshortens the span. The landmarks carry a relative depth, so the span's true length in
/// the picture's own scale is known in 3D, and the part of it that lies across the line of sight follows.
final class HeadMeter {
    private(set) var span = EYE_SPAN_DEFAULT
    private(set) var samples = 0

    /// Forget the viewer: someone else may have sat down.
    func reset() { span = EYE_SPAN_DEFAULT; samples = 0 }

    /// The point midway between the eyes in the camera frame, in metres, or nil when the landmarks cannot give
    /// one. `learn: false` measures without updating the viewer's span (for calibration, which measures twice).
    /// `hasIrises: false` says the landmarks carry no iris rings (Vision gives none), so nothing can be learned.
    func measure(_ lm: [Landmark]?, _ width: Double, _ height: Double, _ focalPx: Double, learn: Bool = true, hasIrises: Bool = true) -> P3? {
        guard let lm, lm.count > FaceIndex.last, focalPx > 0 else { return nil }
        let E = FaceIndex.eyes
        let a = lm[E[0].outer], b = lm[E[1].outer]
        let across = hypot((b.x - a.x) * width, (b.y - a.y) * height)
        let deep = hypot(across, ((b.z ?? 0) - (a.z ?? 0)) * width)
        if !(across > 1e-3) { return nil }
        // How much of the span lies across the line of sight (1 face-on, cos of the yaw when turned).
        let facing = max(0.5, across / deep)
        // The angle the span would subtend if it were face-on.
        let spanAngle = angle(ray(a, width, height, focalPx), ray(b, width, height, focalPx)) / facing
        if !(spanAngle > 1e-5) { return nil }

        if learn && hasIrises && E.allSatisfy({ openness(lm, $0, width, height) > OPEN_EYE }) {
            var irisAngle = 0.0
            for ring in FaceIndex.irises {
                let r = ray(lm[ring[0]], width, height, focalPx), t = ray(lm[ring[1]], width, height, focalPx)
                let l = ray(lm[ring[2]], width, height, focalPx), d = ray(lm[ring[3]], width, height, focalPx)
                irisAngle += max(angle(r, l), angle(t, d)) / Double(FaceIndex.irises.count) // a glance aside squeezes one of the two
            }
            let s = IRIS_DIAMETER * spanAngle / irisAngle
            // A span no adult has, or one that disagrees with what has been learned, is a bad frame (a half blink,
            // a hand across the face), not news.
            let plausible = s > 0.07 && s < 0.115 && (samples < 30 || abs(s / span - 1) < 0.15)
            if plausible {
                samples += 1
                span += (s - span) * max(0.02, 1 / Double(samples)) // an average at first, then a slow follow
            }
        }

        let range = span / (2 * tan(spanAngle / 2)) // along the line of sight
        let m = ray((a.x + b.x) / 2, (a.y + b.y) / 2, width, height, focalPx)
        let p = P3(m.0 * range, m.1 * range, m.2 * range)
        return (p.x + p.y + p.z).isFinite ? p : nil
    }

    /// How far apart an eye's lids are, as a fraction of its width.
    func openness(_ lm: [Landmark], _ eye: (outer: Int, inner: Int, upper: Int, lower: Int), _ width: Double, _ height: Double) -> Double {
        func d(_ i: Int, _ j: Int) -> Double { hypot((lm[i].x - lm[j].x) * width, (lm[i].y - lm[j].y) * height) }
        return d(eye.upper, eye.lower) / max(1e-6, d(eye.outer, eye.inner))
    }
}

// MediaPipe Pose Landmarker indices (33 points on the body; the ones on the head and the shoulders).
enum PoseIndex {
    static let nose = 0, eyeA = 2, eyeB = 5, earA = 7, earB = 8, shoulderA = 11, shoulderB = 12
}
/// The shoulder ruler before it has been taught, in metres. It is an EFFECTIVE width: the shoulders are measured
/// as if they were at the eyes' distance, and they are really some 8 cm further from the lens and well below
/// its axis, so a typical adult's 37 cm (joint to joint, as the pose model marks them) counts as about 31.
let SHOULDER_SPAN_DEFAULT = 0.31
/// A pose landmark the model is at least this sure it can see counts as seen.
private let SEEN = 0.5

/// The backup: where the viewer's eyes are when the face tracker cannot say.
///
/// The face tracker needs the face: both eyes, more or less front-on, inside the picture. It lets go when the
/// viewer turns their head aside or leans toward the edge of the camera's view, which is exactly when they are
/// looking round the side of the box. A body-pose model does not need the face. It finds the nose, the eyes,
/// the ears and the shoulders from the whole outline of the head and upper body, in profile, from behind a
/// hand, and with half of the viewer out of the frame.
///
/// It is cruder, so it is the backup and not the source, and the face tracker teaches it while both can see
/// the viewer:
///
///   the ruler      the shoulders, which do not turn with the head. Their width for this viewer is learned
///                  from the distance the face tracker reads. When the shoulders are out of the picture the
///                  last known distance from the screen is held: a head that turns aside, or slides along
///                  the desk toward the edge of the view, stays as far from the screen as it was.
///   the eye point  the pose model's idea of where the eyes are differs a little from the face tracker's;
///                  the difference is learned, so the view does not jump when one hands over to the other.
final class BodyMeter {
    private(set) var shoulders = SHOULDER_SPAN_DEFAULT
    private(set) var taught = 0
    private var bias = P3(0, 0, 0)
    /// The last known distance of the eyes from the lens's plane (camera z), metres.
    private var depth: Double?

    func reset() { shoulders = SHOULDER_SPAN_DEFAULT; taught = 0; bias = P3(0, 0, 0); depth = nil }

    /// The point to take as "between the eyes", in normalised picture coordinates, or nil if the head is not seen.
    static func headPoint(_ pose: [Landmark]) -> (x: Double, y: Double)? {
        func seen(_ i: Int) -> Bool { i < pose.count && (pose[i].visibility ?? 1) >= SEEN }
        func mid(_ i: Int, _ j: Int) -> (x: Double, y: Double) { ((pose[i].x + pose[j].x) / 2, (pose[i].y + pose[j].y) / 2) }
        let P = PoseIndex.self
        if seen(P.eyeA) && seen(P.eyeB) { return mid(P.eyeA, P.eyeB) }
        if seen(P.nose) && seen(P.earA) && seen(P.earB) {
            // Eyes hidden: the bridge of the nose is level with the ears and above the nose's tip.
            let ears = mid(P.earA, P.earB), n = pose[P.nose]
            return ((ears.x + n.x) / 2, ears.y)
        }
        if seen(P.nose) { return (pose[P.nose].x, pose[P.nose].y) }
        if seen(P.earA) && seen(P.earB) { return mid(P.earA, P.earB) }
        return nil
    }

    /// The angle the shoulders would subtend seen square-on, or nil if both are not in view.
    static func shoulderAngle(_ pose: [Landmark], _ width: Double, _ height: Double, _ focalPx: Double) -> Double? {
        guard pose.count > PoseIndex.shoulderB else { return nil }
        let a = pose[PoseIndex.shoulderA], b = pose[PoseIndex.shoulderB]
        if (a.visibility ?? 1) < SEEN || (b.visibility ?? 1) < SEEN { return nil }
        let across = hypot((b.x - a.x) * width, (b.y - a.y) * height)
        if !(across > 1e-3) { return nil }
        let facing = max(0.5, across / hypot(across, ((b.z ?? 0) - (a.z ?? 0)) * width))
        let ang = angle(ray(a, width, height, focalPx), ray(b, width, height, focalPx)) / facing
        return ang > 1e-4 ? ang : nil
    }

    /// The raw estimate, before the learned correction, or nil.
    func estimate(_ pose: [Landmark]?, _ width: Double, _ height: Double, _ focalPx: Double) -> P3? {
        guard let pose, pose.count >= 13, focalPx > 0 else { return nil }
        guard let at = BodyMeter.headPoint(pose) else { return nil }
        let ang = BodyMeter.shoulderAngle(pose, width, height, focalPx)
        let m = ray(at.x, at.y, width, height, focalPx)
        let range: Double
        if let ang { range = shoulders / (2 * tan(ang / 2)) } else if let depth { range = depth / m.2 } else { return nil }
        if !(range > 0) { return nil } // no shoulders and no memory of a distance: nothing to go on
        let p = P3(m.0 * range, m.1 * range, m.2 * range)
        return (p.x + p.y + p.z).isFinite ? p : nil
    }

    /// Both trackers can see the viewer: `head` is the face tracker's answer for the same camera frame. Learn from it.
    func learn(_ pose: [Landmark]?, _ width: Double, _ height: Double, _ focalPx: Double, _ head: P3) {
        let range = (head.x * head.x + head.y * head.y + head.z * head.z).squareRoot()
        depth = head.z
        if let pose, pose.count >= 13, let ang = BodyMeter.shoulderAngle(pose, width, height, focalPx) {
            let s = 2 * tan(ang / 2) * range
            if s > 0.2 && s < 0.6 {
                taught += 1
                shoulders += (s - shoulders) * max(0.05, 1 / Double(taught))
            }
        }
        if let e = estimate(pose, width, height, focalPx) {
            let k = taught <= 1 ? 1 : 0.2
            bias.x += (head.x - e.x - bias.x) * k
            bias.y += (head.y - e.y - bias.y) * k
            bias.z += (head.z - e.z - bias.z) * k
        }
    }

    /// The face tracker has lost the viewer: the point between the eyes in the camera frame from the pose alone, or nil.
    func measure(_ pose: [Landmark]?, _ width: Double, _ height: Double, _ focalPx: Double) -> P3? {
        guard let e = estimate(pose, width, height, focalPx) else { return nil }
        let p = P3(e.x + bias.x, e.y + bias.y, max(0.1, e.z + bias.z))
        depth = p.z
        return p
    }
}

/// Camera frame to window frame. `cam` is where the lens is in the window frame (see `windowMetrics`); the
/// lens is taken to look straight out of the screen. A lens that is tilted (a laptop lid) puts a constant
/// error on the result at any one distance, which calibration takes out.
func cameraToWindow(_ p: P3, _ cam: P3) -> P3 {
    P3(cam.x - p.x, cam.y - p.y, cam.z + p.z)
}

struct WindowMetrics {
    var width: Double, height: Double, metresPerPx: Double
    var cam: P3
}

/// The physical size of a window and where the camera is relative to its centre, as the web version works it
/// out from a display's diagonal (the native app measures the display instead: see `Diorama.metrics`).
/// `diagonalInches` is the size of the whole display the window is on; the rest are in points. The camera is
/// assumed to sit on top of that display, in the middle. In metres.
func windowMetrics(diagonalInches: Double, screenW: Double, screenH: Double, innerW: Double, innerH: Double,
                   outerW: Double? = nil, outerH: Double? = nil, winX: Double = 0, winY: Double = 0) -> WindowMetrics {
    let outerW = outerW ?? innerW, outerH = outerH ?? innerH
    let metresPerPx = diagonalInches * 0.0254 / hypot(screenW, screenH)
    // The page is the bottom of the browser window: toolbars and tabs are above it, and side borders are equal.
    let centreX = winX + (outerW - innerW) / 2 + innerW / 2
    let centreY = winY + (outerH - innerH) + innerH / 2
    return WindowMetrics(width: innerW * metresPerPx, height: innerH * metresPerPx, metresPerPx: metresPerPx,
                         cam: P3((screenW / 2 - centreX) * metresPerPx, (centreY + 0) * metresPerPx + 0.008, 0))
}

/// The One Euro filter (Casiez, Roussel and Vogel, CHI 2012): a low-pass whose cutoff rises with speed. A
/// still head is smoothed hard, so the picture does not shiver with the tracker's noise; a moving head is
/// hardly smoothed at all, so the picture does not lag behind it. Those are the two ways head tracking fails.
final class OneEuro {
    let minCutoff: Double, beta: Double, dCutoff: Double
    private var x: Double?
    private var dx = 0.0

    init(_ minCutoff: Double = 1, _ beta: Double = 0, _ dCutoff: Double = 1) {
        self.minCutoff = minCutoff; self.beta = beta; self.dCutoff = dCutoff
    }

    func reset() { x = nil; dx = 0 }

    static func alpha(_ cutoff: Double, _ dt: Double) -> Double { let tau = 1 / (2 * .pi * cutoff); return 1 / (1 + tau / dt) }

    /// Feed one sample taken `dt` seconds after the last; returns the filtered value.
    func filter(_ value: Double, _ dt: Double) -> Double {
        guard let last = x, dt > 0 else { x = value; dx = 0; return value }
        let d = (value - last) / dt
        dx += (d - dx) * OneEuro.alpha(dCutoff, dt)
        let cutoff = minCutoff + beta * abs(dx)
        let next = last + (value - last) * OneEuro.alpha(cutoff, dt)
        x = next
        return next
    }
}

/// Three One Euro filters for a position. Depth is the noisiest axis, so it gets more.
final class HeadFilter {
    private let fx = OneEuro(1.0, 9), fy = OneEuro(1.0, 9), fz = OneEuro(0.5, 2.5)
    func reset() { fx.reset(); fy.reset(); fz.reset() }
    func filter(_ p: P3, _ dt: Double) -> P3 { P3(fx.filter(p.x, dt), fy.filter(p.y, dt), fz.filter(p.z, dt)) }
}
