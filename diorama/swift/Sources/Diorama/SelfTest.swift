import Foundation
import simd

// `Diorama --selftest`: the web version's tests of its pure modules (diorama/tests/*.test.mjs), run against
// the Swift ports with the same inputs and the same expected values.

final class SelfTest {
    private(set) var failures = 0
    private(set) var checks = 0
    private var current = ""

    func test(_ name: String, _ body: () -> Void) {
        current = name
        let before = failures
        body()
        print("\(failures == before ? "ok  " : "FAIL") \(name)")
    }

    func ok(_ cond: Bool, _ what: @autoclosure () -> String = "") {
        checks += 1
        if !cond { failures += 1; print("     failed: \(what())") }
    }

    func near(_ a: Double, _ b: Double, _ eps: Double = 1e-9, _ what: @autoclosure () -> String = "") {
        ok(abs(a - b) <= eps, "\(a) != \(b) (within \(eps)) \(what())")
    }

    func equal<T: Equatable>(_ a: T, _ b: T, _ what: @autoclosure () -> String = "") { ok(a == b, "\(a) != \(b) \(what())") }

    /// Runs everything; returns the number of failures.
    static func run() -> Int {
        let t = SelfTest()
        offaxis(t)
        governor(t)
        headpose(t)
        bodymeter(t)
        triangulation(t)
        stagePlaySelfTest(t)
        noirStorySelfTest(t)
        print("\(t.checks) checks, \(t.failures) failed")
        return t.failures
    }

    // MARK: - offaxis.test.mjs

    private static func offaxis(_ t: SelfTest) {
        let HW = 0.30, HH = 0.17 // a 27-inch display's half size, metres
        let EYES = [P3(0, 0, 0.6), P3(0.25, 0.1, 0.5), P3(-0.4, -0.2, 0.9), P3(0.5, 0.3, 0.2)]
        t.test("a centred eye gets a symmetric frustum") {
            let f = windowFrustum(P3(0, 0, 0.6), HW, HH, near: 0.01)
            t.near(f.left, -f.right); t.near(f.bottom, -f.top)
            t.near(f.right, HW * 0.01 / 0.6)
        }
        t.test("the four corners of the window land on the four corners of the screen, wherever the eye is") {
            for eye in EYES {
                let f = windowFrustum(eye, HW, HH, near: 0.01)
                for (sx, sy) in [(-1.0, -1.0), (1, -1), (1, 1), (-1, 1)] {
                    let p = projectToNdc(P3(sx * HW, sy * HH, 0), eye, f)!
                    t.near(p.x, sx, 1e-9); t.near(p.y, sy, 1e-9)
                }
            }
        }
        t.test("a point in the plane of the glass does not move on screen as the head moves") {
            let pt = P3(0.1, -0.05, 0)
            for eye in EYES {
                let p = projectToNdc(pt, eye, windowFrustum(eye, HW, HH, near: 0.01))!
                t.near(p.x, pt.x / HW, 1e-9); t.near(p.y, pt.y / HH, 1e-9)
            }
        }
        t.test("moving the head right slides the back of the box right on screen and shows more of the left wall") {
            func at(_ pt: P3, _ x: Double) -> Double { let e = P3(x, 0, 0.6); return projectToNdc(pt, e, windowFrustum(e, HW, HH, near: 0.01))!.x }
            let back = P3(0, 0, -0.5)
            t.ok(at(back, 0.2) > at(back, 0), "things behind the glass follow the head")
            t.near(at(back, 0), 0)
            // The left wall's far edge (x = -HW at the back) is further from the left screen edge when the head is right.
            let left = P3(-HW, 0, -0.5)
            t.ok(at(left, 0.2) > at(left, 0) && at(left, 0) > at(left, -0.2))
            // ... and with the head far enough right, the right wall is edge-on or hidden.
            t.ok(at(P3(HW, 0, -0.5), HW) >= 1 - 1e-9)
        }
        t.test("a point in front of the glass moves against the head") {
            let e = P3(0.2, 0, 0.6)
            t.ok(projectToNdc(P3(0, 0, 0.07), e, windowFrustum(e, HW, HH, near: 0.01))!.x < 0)
        }
        t.test("an eye at or behind the glass is held off it and never gives NaN") {
            for z in [0, -1, MIN_EYE_Z / 2] {
                let f = windowFrustum(P3(0.1, 0, z), HW, HH, near: 0.01)
                for v in [f.left, f.right, f.bottom, f.top, f.near, f.far] { t.ok(v.isFinite) }
                t.ok(f.right > f.left && f.top > f.bottom)
            }
        }
        t.test("the Metal projection puts the window's corners on the screen's corners too") {
            for eye in EYES {
                let f = windowFrustum(eye, HW, HH, near: 0.01, far: 40)
                let m = f.matrix * simd_float4x4(translation: -P3(eye.x, eye.y, max(eye.z, MIN_EYE_Z)).v3)
                for (sx, sy) in [(-1.0, -1.0), (1, -1), (1, 1), (-1, 1)] {
                    let c = m * V4(Float(sx * HW), Float(sy * HH), 0, 1)
                    t.near(Double(c.x / c.w), sx, 1e-4); t.near(Double(c.y / c.w), sy, 1e-4)
                    t.ok(c.z / c.w > 0 && c.z / c.w < 1, "depth in 0..1")
                }
            }
        }
    }

    // MARK: - Shapes (no web counterpart: three.js has earcut for this)

    private static func triangulation(_ t: SelfTest) {
        func check(_ name: String, _ outline: [V2], holes: [[V2]] = []) {
            let pts = outline + holes.flatMap { $0 }
            let tris = Triangulate.shape(outline, holes: holes)
            var sum = 0.0, worst = 0.0
            for k in stride(from: 0, to: tris.count, by: 3) {
                let a = pts[Int(tris[k])], b = pts[Int(tris[k + 1])], c = pts[Int(tris[k + 2])]
                let area = Double((b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)) / 2
                sum += area; worst = min(worst, area)
            }
            let want = Double(abs(Triangulate.area(outline))) - holes.reduce(0.0) { $0 + Double(abs(Triangulate.area($1))) }
            t.near(sum, want, want * 1e-3, name)
            t.ok(worst >= -want * 1e-6, "\(name): a triangle is wound backwards")
        }
        t.test("an outline with notches, straight runs and doubled-back edges is filled exactly") {
            // A row of gabled houses as the theatre's town cuts them: walls that step up and down on the same line.
            var town: [V2] = [V2(-150, 0)]
            var x: Float = -150
            let hs: [Float] = [50, 40, 62, 45, 62, 39, 66, 41, 55]
            for (i, h) in hs.enumerated() {
                let w: Float = 30, roof: Float = 18
                town.append(V2(x, h))
                if i % 3 == 1 { town += [V2(x, h + 2), V2(x + w * 0.25, h + roof * 0.5), V2(x + w * 0.25, h + roof), V2(x + w * 0.75, h + roof), V2(x + w * 0.75, h + roof * 0.5), V2(x + w, h + 2)] }
                else { town.append(V2(x + w / 2, h + roof)) }
                town.append(V2(x + w, h))
                x += w
            }
            town.append(V2(x, 0))
            check("town", town)
            check("town, the other way round", town.reversed())
            check("town, millimetres", town.map { $0 * 0.001 })
            let square: [V2] = [V2(0, 0), V2(10, 0), V2(10, 10), V2(0, 10)]
            check("a square with two holes", square, holes: [[V2(1, 1), V2(3, 1), V2(3, 3), V2(1, 3)], [V2(5, 5), V2(8, 5), V2(8, 8), V2(5, 8)]])
        }
    }

    // MARK: - governor.test.mjs

    private static func governor(_ t: SelfTest) {
        func feed(_ g: Governor, _ ms: Double, _ n: Int = 90) -> Governor.Step? {
            var r: Governor.Step?
            for _ in 0..<n { r = g.frame(ms) ?? r }
            return r
        }
        let TIERS = Governor.tiers
        t.test("a machine that holds 60 is left alone") {
            let g = Governor()
            for _ in 0..<20 { t.equal(feed(g, 16.7), nil) }
            t.equal(g.scale, 1); t.equal(g.fps, 60)
        }
        t.test("one that cannot gives up resolution a step at a time, then the frame rate, and never climbs back") {
            let g = Governor()
            for i in 1..<TIERS.count { t.equal(feed(g, 33.3), .scale); t.equal(g.scale, TIERS[i]) }
            t.equal(feed(g, 33.3), .fps); t.equal(g.fps, 30)
            t.equal(feed(g, 33.3), nil)  // 30 is being held
            t.equal(feed(g, 16.7), nil)  // and a fast spell does not send it back up
            t.equal(g.scale, TIERS[TIERS.count - 1]); t.equal(g.fps, 30)
        }
        t.test("with full resolution asked for, only the frame rate steps") {
            let g = Governor(allowScale: false)
            t.equal(feed(g, 33.3), .fps)
            t.equal(g.scale, 1); t.equal(g.fps, 30)
        }
        t.test("a few late frames are not a verdict, a quarter of them are; hitches and hidden tabs do not count") {
            let g = Governor()
            for i in 0..<90 { t.equal(g.frame(i % 10 == 0 ? 33.3 : 16.7), nil) }
            var r: Governor.Step?
            for i in 0..<90 { r = g.frame(i % 3 == 0 ? 33.3 : 16.7) ?? r }
            t.equal(r, .scale)
            let h = Governor()
            for _ in 0..<500 { t.equal(h.frame(4000), nil) }
            t.equal(h.frame(.nan), nil); t.equal(h.frame(-1), nil)
            h.settle()
            t.equal(feed(h, 16.7), nil)
        }
    }

    // MARK: - headpose.test.mjs

    private static let W = 1280.0, H = 720.0
    private static let F = focalFromFov(1280, 62)

    /// The landmarks a pinhole camera would see of a face whose mid-eye point is at `p` in the camera frame.
    private static func fakeFace(_ p: P3, yaw: Double = 0, flat: Bool = false, lids: Double = 1, iris: Double = 1, span: Double = 0.094) -> [Landmark] {
        var lm = [Landmark](repeating: Landmark(0.5, 0.5, z: 0), count: 478)
        let range = (p.x * p.x + p.y * p.y + p.z * p.z).squareRoot(), sight = (p.x / range, p.y / range, p.z / range)
        let offAxis = atan2(p.x, p.z)
        let turn = (flat ? 0 : offAxis) + yaw // about the vertical
        let right = (cos(turn), 0.0, -sin(turn)), down = (0.0, 1.0, 0.0)
        func put(_ i: Int, _ u: Double, _ v: Double) {
            let q = (p.x + right.0 * u + down.0 * v, p.y + right.1 * u + down.1 * v, p.z + right.2 * u + down.2 * v)
            let depth = (q.0 - p.x) * sight.0 + (q.1 - p.y) * sight.1 + (q.2 - p.z) * sight.2
            lm[i] = Landmark((W / 2 + F * q.0 / q.2) / W, (H / 2 + F * q.1 / q.2) / H, z: depth * (F / p.z) / W)
        }
        let eyeX = 0.032, eyeW = 0.03, gap = 0.0105 * lids, r = IRIS_DIAMETER / 2 * iris
        put(33, -span / 2, 0); put(263, span / 2, 0)
        put(133, -span / 2 + eyeW, 0); put(362, span / 2 - eyeW, 0)
        put(159, -eyeX, -gap / 2); put(145, -eyeX, gap / 2); put(386, eyeX, -gap / 2); put(374, eyeX, gap / 2)
        for (c, x) in [(468, -eyeX), (473, eyeX)] {
            put(c, x, 0); put(c + 1, x + r, 0); put(c + 2, x, -r); put(c + 3, x - r, 0); put(c + 4, x, r)
        }
        return lm
    }

    private static func relErr(_ h: P3, _ p: P3) -> Double {
        let dx = h.x - p.x, dy = h.y - p.y, dz = h.z - p.z
        return (dx * dx + dy * dy + dz * dz).squareRoot() / (p.x * p.x + p.y * p.y + p.z * p.z).squareRoot()
    }

    private static func headpose(_ t: SelfTest) {
        let SPAN = 0.094
        /// A meter that has watched this viewer with their eyes open for a couple of seconds.
        func taught(_ p: P3 = P3(0, 0, 0.6)) -> HeadMeter {
            let m = HeadMeter()
            for _ in 0..<60 { _ = m.measure(fakeFace(p), W, H, F) }
            return m
        }
        t.test("the viewer's own eye span is learned from their irises, and a head is then recovered where it was put") {
            let m = HeadMeter()
            t.near(m.span, EYE_SPAN_DEFAULT, 0)
            let first = m.measure(fakeFace(P3(0, 0, 0.6)), W, H, F)!
            t.near(first.z, 0.6, 0.003) // the very first frame already uses the iris
            let meter = taught()
            t.near(meter.span, SPAN, 0.0005)
            for p in [P3(0, 0, 0.6), P3(0.1, -0.08, 0.45), P3(-0.15, 0.1, 1.1)] {
                t.ok(relErr(meter.measure(fakeFace(p), W, H, F)!, p) < 0.01, "\(p)")
            }
        }
        t.test("near the side of the picture the sideways position is not short") {
            let meter = taught()
            for p in [P3(0.35, 0, 0.6), P3(-0.35, 0.05, 0.6)] {
                for flat in [false, true] {
                    let h = meter.measure(fakeFace(p, flat: flat), W, H, F, learn: false)!
                    t.ok(relErr(h, p) < (flat ? 0.04 : 0.01), "\(p) flat \(flat): \(h)")
                }
            }
            let p = P3(0.35, 0, 0.6), lm = fakeFace(p)
            let px = hypot((lm[263].x - lm[33].x) * W, (lm[263].y - lm[33].y) * H)
            let naiveZ = F * SPAN / px, naiveX = ((lm[33].x + lm[263].x) / 2 * W - W / 2) / F * naiveZ
            t.ok(naiveX < p.x * 0.9, "the pixel method gives x = \(naiveX)")
        }
        t.test("a turned head still measures the right distance") {
            let meter = taught()
            for yaw in [-0.45, 0.3] {
                let p = P3(0.05, 0, 0.6)
                t.ok(relErr(meter.measure(fakeFace(p, yaw: yaw), W, H, F, learn: false)!, p) < 0.02, "yaw \(yaw)")
            }
        }
        t.test("a blink changes nothing: not the distance, not the position, not what was learned") {
            let meter = taught()
            let p = P3(0.12, -0.04, 0.6)
            let open = meter.measure(fakeFace(p), W, H, F)!
            let span = meter.span, samples = meter.samples
            for (lids, iris) in [(0.6, 0.8), (0.3, 0.5), (0.05, 0.3), (0, 0.2), (0.05, 0.3), (0.5, 0.7)] {
                let h = meter.measure(fakeFace(p, lids: lids, iris: iris), W, H, F)!
                t.near(h.z, open.z, 0.002); t.near(h.x, open.x, 0.0005); t.near(h.y, open.y, 0.0005)
            }
            t.near(meter.span, span, 0.0002)
            t.ok(meter.samples - samples <= 1, "the half-shut frames taught it nothing")
        }
        t.test("a webcam picture is not a mirror: a viewer who moves to their right is on the picture's left") {
            let lens = P3(0, 0.18, 0) // on top of the display
            let lm = fakeFace(P3(-0.2, -0.05, 0.6)) // in the picture: left of centre, above centre
            t.ok(lm[33].x < 0.5 && lm[263].x < 0.5)
            let head = cameraToWindow(taught().measure(lm, W, H, F, learn: false)!, lens)
            t.ok(head.x > 0, "the viewer is to the right of the window centre")
            t.near(head.x, 0.2, 0.004)
            t.near(head.y, 0.18 + 0.05, 0.004) // above the lens, which is above the centre
            t.near(head.z, 0.6, 0.006)
        }
        t.test("sideways position hardly depends on the focal length, distance does: calibration must not scale one with the other") {
            let meter = taught()
            let p = P3(0.25, 0, 0.6), lm = fakeFace(p)
            let wrong = meter.measure(lm, W, H, F * 0.75, learn: false)!
            t.near(wrong.z / p.z, 0.75, 0.05)
            t.ok(abs(wrong.x / p.x - 1) < 0.06, "x came out \(wrong.x)")
        }
        t.test("bad landmarks give nil, never NaN") {
            let m = HeadMeter()
            t.ok(m.measure(nil, W, H, F) == nil)
            t.ok(m.measure([], W, H, F) == nil)
            t.ok(m.measure([Landmark](repeating: Landmark(0.5, 0.5), count: 478), W, H, F) == nil) // a face of no size
            t.ok(m.measure(fakeFace(P3(0, 0, 0.6)), W, H, 0) == nil)
            t.near(m.span, EYE_SPAN_DEFAULT, 0)
            let noDepth = fakeFace(P3(0, 0, 0.6)).map { Landmark($0.x, $0.y) } // no z on the landmarks
            t.ok(m.measure(noDepth, W, H, F)?.z.isFinite ?? false)
        }
        t.test("without irises (Vision's landmarks) the typical span is kept and the head still measured") {
            let m = HeadMeter()
            let p = P3(0.1, -0.05, 0.6)
            for _ in 0..<60 { _ = m.measure(fakeFace(p, span: EYE_SPAN_DEFAULT), W, H, F, hasIrises: false) }
            t.near(m.span, EYE_SPAN_DEFAULT, 0); t.equal(m.samples, 0)
            t.ok(relErr(m.measure(fakeFace(p, span: EYE_SPAN_DEFAULT), W, H, F, hasIrises: false)!, p) < 0.01)
        }
        t.test("the window is measured in metres and the lens placed on top of the display") {
            let full = windowMetrics(diagonalInches: 27, screenW: 3840, screenH: 2160, innerW: 3840, innerH: 2160)
            t.near(full.width, 0.5977, 5e-4); t.near(full.height, 0.3362, 5e-4)
            t.near(full.cam.x, 0, 1e-9); t.near(full.cam.y, full.height / 2 + 0.008, 1e-9)
            let half = windowMetrics(diagonalInches: 27, screenW: 3840, screenH: 2160, innerW: 1920, innerH: 2080, outerW: 1920, outerH: 2160, winX: 0, winY: 0)
            t.near(half.width, full.width / 2, 1e-9)
            t.near(half.cam.x, full.width / 4, 1e-9) // the lens is to the right of this window's centre
            t.ok(half.cam.y > full.cam.y)            // and further above it
        }
        t.test("One Euro: a still head is steadied, a moving one is followed") {
            var seed = 7.0
            func rnd() -> Double { seed = (seed * 16807).truncatingRemainder(dividingBy: 2147483647); return seed / 2147483647 - 0.5 }
            let f = OneEuro(1.0, 9)
            var lo = Double.infinity, hi = -Double.infinity
            for i in 0..<300 { let y = f.filter(0.1 + rnd() * 0.002, 1.0 / 30); if i > 60 { lo = min(lo, y); hi = max(hi, y) } }
            t.ok(hi - lo < 0.0012, "wobble \(hi - lo)")
            let g = OneEuro(1.0, 9)
            var lag = 0.0
            for i in 0..<90 { let x = 0.4 * Double(i) / 30; lag = x - g.filter(x, 1.0 / 30) }
            t.ok(lag >= 0 && lag < 0.02, "lag \(lag)")
            t.ok(OneEuro().filter(1, 0).isFinite)
        }
    }

    // MARK: - bodymeter.test.mjs

    private static func fakePose(_ p: P3, hide: [Int] = [], skew: (x: Double, y: Double) = (0, 0), shoulders: Double = 0.41) -> [Landmark] {
        var lm = [Landmark](repeating: Landmark(0.5, 0.5, z: 0, visibility: 0), count: 33)
        func put(_ i: Int, _ dx: Double, _ dy: Double, _ dz: Double = 0) {
            let q = (p.x + dx, p.y + dy, p.z + dz)
            lm[i] = Landmark((W / 2 + F * q.0 / q.2) / W, (H / 2 + F * q.1 / q.2) / H, z: dz * (F / p.z) / W, visibility: hide.contains(i) ? 0.1 : 0.95)
        }
        put(0, skew.x, 0.035 + skew.y, -0.03)                              // nose tip
        put(2, -0.032 + skew.x, skew.y); put(5, 0.032 + skew.x, skew.y)    // eyes
        put(7, -0.075, 0.01, 0.09); put(8, 0.075, 0.01, 0.09)              // ears
        put(11, -shoulders / 2, 0.24, 0.08); put(12, shoulders / 2, 0.24, 0.08)
        return lm
    }

    private static func bodymeter(_ t: SelfTest) {
        let SHOULDERS = 0.41
        func taught(_ skew: (x: Double, y: Double) = (0, 0)) -> BodyMeter {
            let b = BodyMeter()
            for i in 0..<40 {
                let p = P3(0.05 * sin(Double(i)), 0, 0.6 + 0.03 * cos(Double(i)))
                b.learn(fakePose(p, skew: skew), W, H, F, p)
            }
            return b
        }
        t.test("the backup learns the viewer's shoulders from the face tracker, then finds the head without it") {
            let b = taught()
            t.ok(b.shoulders > 0.3 && b.shoulders < SHOULDERS, "learned \(b.shoulders)")
            t.ok(b.shoulders != SHOULDER_SPAN_DEFAULT)
            for p in [P3(0, 0, 0.6), P3(0.3, 0.02, 0.55), P3(-0.25, -0.05, 0.8)] {
                let h = b.measure(fakePose(p), W, H, F)!
                t.near(h.x, p.x, 0.03); t.near(h.y, p.y, 0.03); t.near(h.z, p.z, 0.05)
            }
        }
        t.test("handing over from the face tracker does not jump, even where the two disagree about the eyes") {
            let skew = (x: 0.012, y: -0.02)
            let b = taught(skew)
            let p = P3(0.05, 0, 0.6)
            let h = b.measure(fakePose(p, skew: skew), W, H, F)!
            t.near(h.x, p.x, 0.004); t.near(h.y, p.y, 0.004); t.near(h.z, p.z, 0.02)
        }
        t.test("with the shoulders out of the picture the last distance is held and the head still followed") {
            let b = taught()
            let from = P3(0.1, 0, 0.6)
            b.learn(fakePose(from), W, H, F, from) // the face tracker's last word
            for x in [0.2, 0.3, 0.38] {
                let h = b.measure(fakePose(P3(x, 0, 0.6), hide: [11, 12]), W, H, F)!
                t.near(h.x, x, 0.02)
                t.near(h.z, from.z, 0.01) // as far from the screen as when last measured
            }
        }
        t.test("in profile, with the eyes hidden, the head is still found") {
            let b = taught()
            let p = P3(-0.2, 0, 0.6)
            let viaEars = b.measure(fakePose(p, hide: [2, 5]), W, H, F)!
            t.near(viaEars.x, p.x, 0.04); t.near(viaEars.z, p.z, 0.06)
            let noseOnly = b.measure(fakePose(p, hide: [2, 5, 7, 8]), W, H, F)!
            t.near(noseOnly.x, p.x, 0.03)
        }
        t.test("a backup that was never taught still works from typical proportions; nothing to see gives nil") {
            let b = BodyMeter()
            let h = b.measure(fakePose(P3(0.1, 0, 0.6), shoulders: 0.37), W, H, F)! // a typical adult
            t.near(h.x, 0.1, 0.02); t.near(h.z, 0.6, 0.06)
            let blind = BodyMeter()
            t.ok(blind.measure(fakePose(P3(0, 0, 0.6), hide: [0, 2, 5, 7, 8]), W, H, F) == nil) // no head
            t.ok(blind.measure(fakePose(P3(0, 0, 0.6), hide: [11, 12]), W, H, F) == nil)         // no ruler, no memory
            t.ok(blind.measure(nil, W, H, F) == nil)
            t.ok(blind.measure([], W, H, F) == nil)
        }
    }
}
