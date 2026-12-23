import Foundation

// Hangar — Walker: a camera that tours the base on foot, as the web version's walker.js. Pure.
//
// A leg runs from where the walker stands to a node: the A* node path is string-pulled (kept
// clear of walls and ledges), lightly meandered, smoothed with a centripetal Catmull-Rom spline,
// pushed off the walls and sampled every ~0.1 m. Speed follows a profile built backwards from
// the end (≤ 0.4 m/s² either way), slowing through sharp turns and on stairs. The body yaw follows
// the path tangent through a critically damped spring; the head (Pose.yaw) looks ahead along the
// path, glances aside now and then and leans toward the cursor. Units: metres, x east, z south;
// yaw 0 looks north (-z) and grows to the left, like a three.js camera's rotation.y.
//
// A lift edge splits a leg into pieces: walk to the boarding point, call the lift, step on, ride,
// walk off. Doors: while a door on the path lies within DOOR_NEAR metres ahead (or the walker is
// inside it) the walker announces it every step (doors.onApproach(sectorId)), so a real door
// opens ahead and stays open until the walker is through; a closed door
// (doors.isOpen(sectorId) false) makes the walker stop short of it and wait, and it never
// steps into a closed door sector, whatever its speed. By default every door is open and the lift
// is simulated here; a real lift (WalkerLift) gives ride/call with a completion, the platform height and
// optionally the ride's duration. Props (obstacles, scatter.propObstacles) count as walls: string-pulling,
// meander and the push off the walls keep the same clearance from them (plan on scatter.blockNav's graph too).

// EYE (1.7 m) is WetPlan.swift's: the same eye height the probes sit at.
private let CRUISE = 0.85, VARY = 0.15
private let ACCEL = 0.4, DECEL = 0.35 // the speed profile brakes a little gentler than the limit
private let TURN_SPEED = 0.4, TURN_LO = 20.0, TURN_HI = 45.0 // degrees of heading change over TURN_WIN
private let TURN_WIN = 0.8 // metres either side of a sample
private let STAIR_SPEED = 0.5, STAIR_WIN = 0.6
private let CLEAR_MIN = 0.35, CLEAR_PUSH = 0.5, CLEAR_LOS = 0.45
private let MAX_STEP = 0.72
private let SAMPLE = 0.1
private let BOB = 0.025, SWAY = 0.012, STRIDE = 0.65
private let BODY_TAU = 0.6, HEAD_TAU = 0.32, PITCH_TAU = 0.5, BIAS_TAU = 1.2, Y_TAU = 0.12
private let LOOK_AHEAD = 1.2 // seconds
private let HEAD_RATE = (88 * Double.pi) / 180 // hard ceiling, just under the 90°/s limit
private let HEAD_PEAK = (55 * Double.pi) / 180 // a big turn's bell-shaped speed peaks about here
private let HEAD_ACCEL = (150 * Double.pi) / 180 // rad/s²: turns ease in and out instead of snapping to a rate
private let PITCH_RATE = (60 * Double.pi) / 180
private let GAZE_YAW = (15 * Double.pi) / 180, GAZE_PITCH = (10 * Double.pi) / 180
private let LIFT_SPEED = 0.45
private let DOOR_STOP = 0.9 // metres short of a closed door
private let DOOR_NEAR = 3.0 // announce a door this far ahead along the path
private let MAX_DT = 1.0 / 15
private let DEG = Double.pi / 180

@inline(__always) private func wrap(_ a: Double) -> Double { a - 2 * Double.pi * ((a + Double.pi) / (2 * Double.pi)).rounded(.down) }
@inline(__always) private func clampD(_ v: Double, _ lo: Double, _ hi: Double) -> Double { v < lo ? lo : v > hi ? hi : v }
@inline(__always) private func headingOf(_ dx: Double, _ dz: Double) -> Double { atan2(-dx, -dz) }
@inline(__always) private func finite(_ v: Double, _ fallback: Double) -> Double { v.isFinite ? v : fallback }
@inline(__always) private func sgn(_ v: Double) -> Double { v > 0 ? 1 : v < 0 ? -1 : 0 }
@inline(__always) private func hashKey(_ cx: Double, _ cz: Double) -> Int { Int(cx) * 100003 + Int(cz) }

/// A value with a velocity, moved by `spring`.
struct Spring { var x: Double; var v: Double = 0 }

/// Critically damped spring step for value `s.x` with velocity `s.v` toward `target`.
private func spring(_ s: inout Spring, _ target: Double, _ tau: Double, _ dt: Double, _ maxRate: Double = .infinity) {
    let w = 1 / tau
    let err = s.x - target
    // Exact solution of x'' = -w²(x - t) - 2w x' over dt.
    let e = exp(-w * dt)
    let c = s.v + w * err
    let nx = target + (err + c * dt) * e
    var nv = (s.v - w * c * dt) * e
    var dx = nx - s.x
    if abs(dx) > maxRate * dt { dx = sgn(dx) * maxRate * dt; nv = clampD(nv, -maxRate, maxRate) }
    s.x += dx
    s.v = nv
}

// MARK: - What the walker is given and gives back

/// The camera pose the walker outputs each step: metres and radians, for `camera.rotation.set(pitch, yaw, roll)`
/// (three.js's default XYZ order).
struct Pose { var x: Double, y: Double, z: Double, yaw: Double, pitch: Double, roll: Double }

/// The cursor's direction from the screen centre, as angles relative to the view (radians).
struct WalkerGaze { var yaw: Double; var pitch: Double }

/// One step's input. `restedAt`: the world point under a cursor that just came to rest (y may be NaN: eye
/// height is used). `click`: where a click sends the walker (x, z; y is ignored).
struct WalkerInput {
    var gaze: WalkerGaze? = nil
    var restedAt: D3? = nil
    var click: D3? = nil
}

/// The doors as the walker sees them. `isOpen`: fully open, the walker may step in. `onApproach`: called every
/// step for each door on the path within 3 m ahead (or underfoot).
struct WalkerDoors {
    var isOpen: (String) -> Bool = { _ in true }
    var onApproach: ((String) -> Void)? = nil
}

/// A real lift. `ride(from, to, done)` carries the walker and `call(from, to, done)` brings the platform to
/// where it waits; each calls `done` when the platform has arrived (the JavaScript's promise). `height(sector)`
/// is the platform's height now (NaN: unknown), `duration(from, to)` how long a move takes (s),
/// `settled(h)` whether it rests at h.
struct WalkerLift {
    var ride: (Double, Double, @escaping () -> Void) -> Void
    var call: ((Double, Double, @escaping () -> Void) -> Void)? = nil
    var height: ((String) -> Double)? = nil
    var duration: ((Double, Double) -> Double)? = nil
    var settled: ((Double) -> Bool)? = nil
}

struct WalkerOptions {
    var doors = WalkerDoors()
    var lift: WalkerLift? = nil
    /// Props (scatter.propObstacles' `distance(x, z)`): paths keep clear of them as of walls.
    var obstacles: ((Double, Double) -> Double)? = nil
}

// ---------------------------------------------------------------------------------------------
// Per-graph caches: main connected component and the node each poi is reached at.

final class WalkerInfo {
    fileprivate var comp: [Int] = []
    fileprivate var main = -1
    /// Poi (by identity) -> the node it is reached at.
    fileprivate var poiNodes: [ObjectIdentifier: Int] = [:]
    fileprivate var lifts: [String: LiftDef] = [:]
    fileprivate weak var graph: NavGraph?

    func inMain(_ id: Int) -> Bool { comp[id] == main }
    func poiNode(_ p: Poi) -> Int? { poiNodes[ObjectIdentifier(p)] }
}

nonisolated(unsafe) private var infoCache: [ObjectIdentifier: WalkerInfo] = [:]

func infoFor(_ level: Level, _ graph: NavGraph) -> WalkerInfo {
    if let per = infoCache[ObjectIdentifier(graph)], per.graph === graph { return per }
    infoCache = infoCache.filter { $0.value.graph != nil } // graphs that have gone (a reseed)
    let per = WalkerInfo()
    per.graph = graph
    // Largest connected component (the outdoor ring and the ledge have nodes but no route in).
    var comp = [Int](repeating: -1, count: graph.nodes.count)
    var sizes: [Int] = []
    for n in graph.nodes {
        if comp[n.id] >= 0 { continue }
        let c = sizes.count
        var stack = [n.id]
        comp[n.id] = c
        var size = 0
        while let id = stack.popLast() {
            size += 1
            for e in graph.edges[id] ?? [] where comp[e.to] < 0 { comp[e.to] = c; stack.append(e.to) }
        }
        sizes.append(size)
    }
    per.comp = comp
    per.main = sizes.firstIndex(of: sizes.max() ?? 0) ?? -1
    for p in level.pois {
        let own = sectorAt(level, p.x, p.z)
        var best: Int? = nil, bd = Double.infinity
        for n in graph.nodes {
            if !per.inMain(n.id) || own == nil || n.sector != own!.id { continue }
            let d = hypot(n.x - p.x, n.z - p.z)
            if d < bd { bd = d; best = n.id }
        }
        if best == nil { best = nearestNode(graph, p.x, p.z) }
        if let b = best, per.inMain(b) { per.poiNodes[ObjectIdentifier(p)] = b }
    }
    for l in level.lifts { per.lifts[l.sector] = l }
    infoCache[ObjectIdentifier(graph)] = per
    return per
}

/// Where a click on the world sends the walker: the nearest reachable node within 3 m
/// horizontally of the hit and at a plausible height (a hit high in the sky, or on a pool floor
/// far from any walkway, gives nil). `hit.y` may be NaN (height then does not count).
func resolveClickTarget(_ level: Level, _ graph: NavGraph, _ hit: D3?) -> D2? {
    guard let hit, hit.x.isFinite, hit.z.isFinite else { return nil }
    let info = infoFor(level, graph)
    let y: Double? = hit.y.isFinite ? hit.y : nil
    let H = 4.0, R = 3.0
    var best: NavNode? = nil, bs = Double.infinity
    let cx = (hit.x / H).rounded(.down), cz = (hit.z / H).rounded(.down)
    for i in -1...1 {
        for j in -1...1 {
            guard let list = graph.hash[hashKey(cx + Double(i), cz + Double(j))] else { continue }
            for n in list {
                let h = hypot(n.x - hit.x, n.z - hit.z)
                if h > R || !info.inMain(n.id) { continue }
                var score = h
                if let y {
                    let dy = y - n.floor
                    if dy < -1.0 || dy > 3.0 { continue } // far below the floor, or up in the sky / on a ceiling
                    score += 0.5 * max(0, abs(dy) - 0.1)
                }
                if score < bs { bs = score; best = n }
            }
        }
    }
    return best.map { D2($0.x, $0.z) }
}

// ---------------------------------------------------------------------------------------------
// Path building

private func centripetal(_ p0: D2, _ p1: D2, _ p2: D2, _ p3: D2, _ out: inout [D2]) {
    func d(_ a: D2, _ b: D2) -> Double { max(1e-4, hypot(b[0] - a[0], b[1] - a[1]).squareRoot()) }
    let t0 = 0.0, t1 = t0 + d(p0, p1), t2 = t1 + d(p1, p2), t3 = t2 + d(p2, p3)
    let n = max(1, Int((hypot(p2[0] - p1[0], p2[1] - p1[1]) / SAMPLE).rounded(.up)))
    for k in 1...n {
        let t = t1 + ((t2 - t1) * Double(k)) / Double(n)
        var pt = D2(0, 0)
        for c in 0..<2 {
            let a1 = ((t1 - t) * p0[c] + (t - t0) * p1[c]) / (t1 - t0)
            let a2 = ((t2 - t) * p1[c] + (t - t1) * p2[c]) / (t2 - t1)
            let a3 = ((t3 - t) * p2[c] + (t - t2) * p3[c]) / (t3 - t2)
            let b1 = ((t2 - t) * a1 + (t - t0) * a2) / (t2 - t0)
            let b2 = ((t3 - t) * a2 + (t - t1) * a3) / (t3 - t1)
            pt[c] = ((t2 - t) * b1 + (t - t1) * b2) / (t2 - t1)
        }
        out.append(pt)
    }
}

/// A stretch of a walk piece inside a door sector: arc length where it starts (s) and ends (e).
struct DoorRun { var i: Int; var s: Double; var e: Double; var sector: String }

/// One piece of a leg. `kind` "walk": the sampled path (xs, zs, arc lengths ss, floors, speed limits vmax,
/// headings hd, sectors, door runs). "call": wait for the lift at height `h`, facing `face`. "ride": ride it
/// `from` → `to` standing at (x, z), looking at `open` and then at `face`.
final class WalkerPiece {
    let kind: String
    // walk
    var n = 0
    var xs: [Double] = [], zs: [Double] = [], ss: [Double] = [], floors: [Double] = [], vmax: [Double] = [], hd: [Double] = []
    var sectors: [Sector?] = []
    var doors: [DoorRun] = []
    var len = 0.0
    // call / ride
    var lift = ""
    var h = 0.0
    var from = 0.0, to = 0.0
    var x = 0.0, z = 0.0
    var face = D2(0, 0)
    var open: D2? = nil

    init(kind: String) { self.kind = kind }
}

/// The lift move in progress while `state` is "riding".
final class WalkerRide {
    var t = 0.0
    let dur: Double, start: Double, target: Double
    var done: Bool
    var wait: Double
    init(dur: Double, start: Double, target: Double, done: Bool, wait: Double) {
        self.dur = dur; self.start = start; self.target = target; self.done = done; self.wait = wait
    }
}

private final class PathBuilder {
    let level: Level
    let rng: Rng
    let liftSector: String?
    let liftFloor: Double
    let obstacles: ((Double, Double) -> Double)?

    init(_ level: Level, _ rng: Rng, _ liftSector: String?, _ liftFloor: Double, _ obstacles: ((Double, Double) -> Double)? = nil) {
        self.level = level; self.rng = rng; self.liftSector = liftSector; self.liftFloor = liftFloor; self.obstacles = obstacles
    }

    /// Clearance from walls and ledges, and from the props when there are any (they count as walls).
    func clear(_ x: Double, _ z: Double) -> Double {
        let c = clearanceAt(level, x, z)
        if let o = obstacles { return min(c, o(x, z)) }
        return c
    }

    func sector(_ x: Double, _ z: Double) -> Sector? { sectorAt(level, x, z) }

    func floorOf(_ s: Sector) -> Double { s.id == liftSector ? liftFloor : s.floor }

    func walkable(_ s: Sector?) -> Bool {
        guard let s else { return false }
        return !s.tags.contains("slime") && !s.tags.contains("window") && s.ceil - s.floor >= 2.0 - 1e-6
    }

    /// Straight walk from a to b stays clear of walls and never steps over a ledge.
    func los(_ a: D2, _ b: D2, _ need: Double = CLEAR_LOS) -> Bool {
        let len = hypot(b[0] - a[0], b[1] - a[1])
        let n = max(1, Int((len / 0.2).rounded(.up)))
        var prev: Double? = nil
        for i in 0...n {
            let x = a[0] + ((b[0] - a[0]) * Double(i)) / Double(n), z = a[1] + ((b[1] - a[1]) * Double(i)) / Double(n)
            if i > 0 && i < n && clear(x, z) < need { return false }
            guard let s = sector(x, z) else { continue } // exactly on a boundary
            if !walkable(s) { return false }
            let f = floorOf(s)
            if let p = prev, abs(f - p) > MAX_STEP + 1e-6 { return false }
            prev = f
        }
        return true
    }

    /// Control points: string-pulled, with gentle sideways meander on long straights.
    func controls(_ pts: [D2]) -> [D2] {
        var out = [pts[0]]
        var i = 0
        while i < pts.count - 1 {
            var j = i + 1
            var k = pts.count - 1
            while k > i + 1 {
                if los(pts[i], pts[k]) { j = k; break }
                k -= 1
            }
            let a = pts[i], b = pts[j]
            let len = hypot(b[0] - a[0], b[1] - a[1])
            if len > 4 {
                // Low-frequency sideways drift: two sines with random phase and wavelength, faded to
                // zero at both ends, up to ~1 m in open space and scaled down by the room available.
                let m = max(2, Int((len / 3).rounded()))
                let nx = -(b[1] - a[1]) / len, nz = (b[0] - a[0]) / len
                let amp = rng.range(0.6, 1.0)
                let w1 = len / rng.range(9, 16), w2 = len / rng.range(4, 7)
                let p1 = rng.range(0, 2 * Double.pi), p2 = rng.range(0, 2 * Double.pi)
                var last = a
                if m > 1 {
                    for q in 1..<m {
                        let f = Double(q) / Double(m)
                        let bx = a[0] + (b[0] - a[0]) * f, bz = a[1] + (b[1] - a[1]) * f
                        let room = max(0, clear(bx, bz) - 0.9)
                        var off = amp * sin(Double.pi * f) * (0.65 * sin(2 * Double.pi * w1 * f + p1) + 0.35 * sin(2 * Double.pi * w2 * f + p2))
                        off = clampD(off, -room, room)
                        for _ in 0..<3 {
                            let c = D2(bx + nx * off, bz + nz * off)
                            if clear(c[0], c[1]) >= 0.7 && los(last, c) && los(c, b) { out.append(c); last = c; break }
                            off *= 0.5
                        }
                    }
                }
            }
            out.append(b)
            i = j
        }
        return out
    }

    func push(_ p: inout D2, _ ref: Sector?) {
        var x = p[0], z = p[1]
        for _ in 0..<6 {
            let c = clear(x, z)
            if c >= CLEAR_PUSH { break }
            let h = 0.02
            let gx = (clear(x + h, z) - clear(x - h, z)) / (2 * h)
            let gz = (clear(x, z + h) - clear(x, z - h)) / (2 * h)
            let g = hypot(gx, gz)
            if !(g > 1e-6) { break }
            let nx = x + (gx / g) * (CLEAR_PUSH - c + 0.01), nz = z + (gz / g) * (CLEAR_PUSH - c + 0.01)
            let s = sector(nx, nz)
            if !walkable(s) { break }
            if let ref, abs(floorOf(s!) - floorOf(ref)) > MAX_STEP { break }
            x = nx; z = nz
        }
        p[0] = x; p[1] = z
    }

    /// Dense, smoothed, wall-clear samples through `pts` ([x, z] pairs, first = start).
    func build(_ pts: [D2], _ cruise: Double) -> WalkerPiece {
        // Drop near-duplicate points.
        var clean = [pts[0]]
        for p in pts.dropFirst() {
            let q = clean[clean.count - 1]
            if hypot(p[0] - q[0], p[1] - q[1]) > 0.05 { clean.append(p) }
        }
        if clean.count == 1 { clean.append(clean[0]) }
        let cp = controls(clean)
        var samples = [cp[0]]
        for i in 0..<(cp.count - 1) {
            let p1 = cp[i], p2 = cp[i + 1]
            let p0 = i > 0 ? cp[i - 1] : D2(2 * p1[0] - p2[0], 2 * p1[1] - p2[1])
            let p3 = i + 2 < cp.count ? cp[i + 2] : D2(2 * p2[0] - p1[0], 2 * p2[1] - p1[1])
            centripetal(p0, p1, p2, p3, &samples)
        }
        // Push off the walls, smooth the kinks the push made, push again.
        let refs = samples.map { sector($0[0], $0[1]) }
        let cnt = samples.count
        for round in 0..<3 {
            if cnt > 2 { for i in 1..<(cnt - 1) { push(&samples[i], refs[i]) } }
            if round == 2 { break }
            for _ in 0..<2 {
                let prev = samples
                if cnt > 2 {
                    for i in 1..<(cnt - 1) {
                        samples[i][0] = 0.25 * prev[i - 1][0] + 0.5 * prev[i][0] + 0.25 * prev[i + 1][0]
                        samples[i][1] = 0.25 * prev[i - 1][1] + 0.5 * prev[i][1] + 0.25 * prev[i + 1][1]
                    }
                }
            }
        }
        var kept: [D2] = []
        for (i, p) in samples.enumerated() where i == 0 || hypot(p[0] - samples[i - 1][0], p[1] - samples[i - 1][1]) > 1e-4 || i == cnt - 1 {
            kept.append(p)
        }
        return profile(kept, cruise)
    }

    func profile(_ samples: [D2], _ cruise: Double) -> WalkerPiece {
        let n = samples.count
        var xs = [Double](repeating: 0, count: n), zs = xs, ss = xs
        var floors = xs, vmax = xs, hd = xs
        var sectors = [Sector?](repeating: nil, count: n)
        for i in 0..<n {
            xs[i] = samples[i][0]; zs[i] = samples[i][1]
            if i > 0 { ss[i] = ss[i - 1] + hypot(xs[i] - xs[i - 1], zs[i] - zs[i - 1]) }
        }
        var lastS: Sector? = nil
        for i in 0..<n {
            let s = sector(xs[i], zs[i]) ?? lastS ?? sector(xs[i] + 0.01, zs[i] + 0.01)
            sectors[i] = s; lastS = s
        }
        let firstFound = sectors.first { $0 != nil } ?? nil
        for i in 0..<n where sectors[i] == nil { sectors[i] = firstFound }
        var raw = [Double](repeating: 0, count: n)
        for i in 0..<n { raw[i] = sectors[i].map { floorOf($0) } ?? 0 }
        // Floor smoothed along the path (a triangle filter about 1.2 m wide), ends pinned.
        func box(_ src: [Double], _ half: Double) -> [Double] {
            var out = [Double](repeating: 0, count: n)
            var lo = 0, hi = 0, sum = 0.0
            for i in 0..<n {
                while hi < n && ss[hi] <= ss[i] + half { sum += src[hi]; hi += 1 }
                while ss[lo] < ss[i] - half { sum -= src[lo]; lo += 1 }
                out[i] = sum / Double(hi - lo)
            }
            return out
        }
        let sm = box(box(raw, 0.3), 0.3)
        let pin = 0.6
        for i in 0..<n {
            let fromEnd = min(ss[i], ss[n - 1] - ss[i])
            let k = clampD(fromEnd / pin, 0, 1)
            floors[i] = raw[i] + (sm[i] - raw[i]) * k
        }
        if n > 1 { for i in 0..<(n - 1) { hd[i] = headingOf(xs[i + 1] - xs[i], zs[i + 1] - zs[i]) } }
        hd[n - 1] = n > 1 ? hd[n - 2] : 0
        // Speed limits: cruise, turns, stairs; then brake backwards from a stop at the end.
        var a = 0, b = 0, sa = 0, sb = 0
        for i in 0..<n {
            while ss[a] < ss[i] - TURN_WIN { a += 1 }
            while b < n - 1 && ss[b + 1] <= ss[i] + TURN_WIN { b += 1 }
            // Total absolute turning inside the window.
            var turn = 0.0
            var k = max(a, 1)
            while k <= min(b, n - 2) { turn += abs(wrap(hd[k] - hd[k - 1])); k += 1 }
            let t = clampD((turn / DEG - TURN_LO) / (TURN_HI - TURN_LO), 0, 1)
            var v = cruise + (min(cruise, TURN_SPEED) - cruise) * t
            while ss[sa] < ss[i] - STAIR_WIN { sa += 1 }
            while sb < n - 1 && ss[sb + 1] <= ss[i] + STAIR_WIN { sb += 1 }
            if abs(raw[sa] - raw[sb]) > 0.01 || abs(raw[i] - raw[sa]) > 0.01 { v = min(v, STAIR_SPEED) }
            vmax[i] = v
        }
        vmax[n - 1] = 0
        if n > 1 {
            for i in stride(from: n - 2, through: 0, by: -1) {
                vmax[i] = min(vmax[i], (vmax[i + 1] * vmax[i + 1] + 2 * DECEL * (ss[i + 1] - ss[i])).squareRoot())
            }
        }
        // Door runs: arc length where each stretch inside a door sector starts (s) and ends (e).
        var doors: [DoorRun] = []
        for i in 0..<n {
            let s = sectors[i]
            if let s, s.tags.contains("door"), i == 0 || sectors[i - 1] !== s {
                doors.append(DoorRun(i: i, s: ss[i], e: ss[n - 1], sector: s.id))
            } else if !doors.isEmpty, i > 0, sectors[i] !== sectors[i - 1], sectors[i - 1]?.id == doors[doors.count - 1].sector {
                doors[doors.count - 1].e = ss[i]
            }
        }
        let p = WalkerPiece(kind: "walk")
        p.n = n; p.xs = xs; p.zs = zs; p.ss = ss; p.floors = floors; p.vmax = vmax; p.hd = hd
        p.sectors = sectors; p.doors = doors; p.len = ss[n - 1]
        return p
    }
}

// ---------------------------------------------------------------------------------------------

final class Walker {
    let level: Level
    let graph: NavGraph
    let tour: Tour
    let rng: Rng
    var doors: WalkerDoors
    var lift: WalkerLift?
    // Props (scatter.propObstacles): paths keep clear of them as of walls. Plan on scatter.blockNav's graph too.
    var obstacles: ((Double, Double) -> Double)?
    let info: WalkerInfo
    private(set) var liftY: [String: Double] = [:]

    /// Where the walker stands (the feet's plan position; `pose` adds the sway) and the floor under it.
    private(set) var x: Double, z: Double
    private(set) var floor: Double
    private(set) var speed = 0.0
    private(set) var body: Spring
    private(set) var head: Spring
    private var pitchS = Spring(x: 0)
    private var biasYaw = Spring(x: 0)
    private var biasPitch = Spring(x: 0)
    private var yS: Spring
    private var bobAmp = Spring(x: 0)
    private var phase = 0.0
    private(set) var time = 0.0
    private var wob: [Double]

    /// "pausing", "walking" or "riding" (`state` adds "looking").
    private(set) var baseState = "pausing"
    /// The poi of the current leg (nil for a click).
    private(set) var target: Poi? = nil
    private(set) var pieces: [WalkerPiece] = []
    private(set) var piece: WalkerPiece? = nil
    private(set) var s = 0.0
    private var idx = 0
    private var cruise = CRUISE
    private(set) var leg: (poi: Poi?, goal: D2)? = nil
    private var pauseT: Double
    private var pauseLen: Double
    private(set) var lookPoint: D3? = nil
    /// { point, t } while looking at a rested-cursor point.
    private(set) var attn: (point: D3, t: Double)? = nil
    private var pendingGoal: (id: Int, poi: Poi?)? = nil
    private var glance = 0.0
    private var glanceT: Double
    private var glanceHold = 0.0
    private(set) var ride: WalkerRide? = nil
    private(set) var lastPoi: Poi? = nil
    private var tall = false
    private var headTau: Double? = nil
    private(set) var pose: Pose

    init(_ level: Level, _ graph: NavGraph, _ tour: Tour, _ rng: Rng, _ opts: WalkerOptions = WalkerOptions()) {
        self.level = level
        self.graph = graph
        self.tour = tour
        self.rng = rng
        doors = opts.doors
        lift = opts.lift
        obstacles = opts.obstacles
        info = infoFor(level, graph)
        for l in level.lifts { liftY[l.sector] = l.low }

        let st = level.start
        let s0 = sectorAt(level, st.x, st.z)
        x = st.x; z = st.z
        floor = s0?.floor ?? 0
        body = Spring(x: st.yaw)
        head = Spring(x: st.yaw)
        yS = Spring(x: floor + EYE)
        wob = [rng.range(0, 6.28), rng.range(0, 6.28)]
        pauseT = rng.range(1.5, 3)
        pauseLen = pauseT
        glanceT = rng.range(6, 15)
        pose = Pose(x: x, y: yS.x, z: z, yaw: st.yaw, pitch: 0, roll: 0)
    }

    /// "looking" (at a rested-cursor point), "pausing", "walking" or "riding".
    var state: String { attn != nil ? "looking" : baseState }

    /// Walk to the node nearest (x, z), then resume touring from there.
    @discardableResult func goTo(_ x: Double, _ z: Double) -> Bool {
        guard let id = nearestNode(graph, x, z), info.inMain(id) else { return false }
        pendingGoal = (id, nil)
        attn = nil
        if baseState == "pausing" { pauseT = 0 }
        return true
    }

    /// For test renders (not in the web version): stand at a poi at once, facing what it shows, as if the
    /// walker had just arrived there; the tour carries on from it after the usual pause. False for an unknown or
    /// unreachable poi.
    @discardableResult func teleport(toPoi id: String) -> Bool {
        guard let poi = level.pois.first(where: { $0.id == id }), let nid = info.poiNode(poi) else { return false }
        let n = graph.nodes[nid]
        place(n.x, n.z, yaw: headingOf(poi.look[0] - n.x, poi.look[2] - n.z))
        leg = (poi, D2(n.x, n.z))
        target = poi
        arrive()
        return true
    }

    /// For test renders: stand at (x, z) at once, facing `yaw` (radians; 0 = north, growing to the left), and
    /// pause there as after a click. The point should be walkable; the next leg starts from the nearest node.
    func teleport(x: Double, z: Double, yaw: Double) {
        place(x, z, yaw: yaw)
        leg = nil
        target = nil
        arrive()
    }

    private func place(_ px: Double, _ pz: Double, yaw: Double) {
        x = px; z = pz
        let sec = sectorAt(level, px, pz)
        floor = sec.map { liftY[$0.id] ?? $0.floor } ?? floor
        speed = 0
        body = Spring(x: yaw); head = Spring(x: yaw)
        pitchS = Spring(x: 0); bobAmp = Spring(x: 0)
        yS = Spring(x: floor + EYE)
        phase = 0; headTau = nil
        pieces = []; piece = nil; s = 0; idx = 0
        ride = nil; attn = nil; pendingGoal = nil
        glance = 0; glanceHold = 0
        pose = Pose(x: x, y: yS.x, z: z, yaw: yaw, pitch: 0, roll: 0)
    }

    // MARK: planning

    private func startNode() -> Int? {
        let g = graph, H = 4.0
        let cx = (x / H).rounded(.down), cz = (z / H).rounded(.down)
        var cand: [(Double, NavNode)] = []
        for i in -1...1 {
            for j in -1...1 {
                for n in g.hash[hashKey(cx + Double(i), cz + Double(j))] ?? [] {
                    if !info.inMain(n.id) || abs(n.floor - floor) > MAX_STEP { continue }
                    cand.append((hypot(n.x - x, n.z - z), n))
                }
            }
        }
        // A stable sort, as JavaScript's (ties keep their order).
        cand = cand.enumerated().sorted { $0.element.0 != $1.element.0 ? $0.element.0 < $1.element.0 : $0.offset < $1.offset }.map { $0.element }
        let pb = PathBuilder(level, rng, nil, 0, obstacles)
        for (d, n) in cand.prefix(8) where d < 0.05 || pb.los(D2(x, z), D2(n.x, n.z), CLEAR_MIN) { return n.id }
        return cand.isEmpty ? nearestNode(g, x, z, floor) : cand[0].1.id
    }

    /// Plan pieces from here to node `goal`. Returns false when there is no route.
    private func plan(_ goal: Int, _ poi: Poi?) -> Bool {
        guard let from = startNode() else { return false }
        guard let ids = findPath(graph, from, goal) else { return false }
        let nodes = graph.nodes
        func kindOf(_ a: Int, _ b: Int) -> String? { graph.edges[a]?.first { $0.to == b }?.kind }
        cruise = min(CRUISE * (1 + rng.range(-VARY, VARY)), 0.98)
        var pieces: [WalkerPiece] = []
        var pts = [D2(x, z)]
        var liftCtx: (sector: String?, floor: Double) = (nil, 0) // lift height the current walk piece sees
        func flush() {
            let pb = PathBuilder(level, rng, liftCtx.sector, liftCtx.floor, obstacles)
            pieces.append(pb.build(pts, cruise))
        }
        func xz(_ q: Int) -> D2 { D2(nodes[q].x, nodes[q].z) }
        var segStart = 0
        var k = 0
        while k < ids.count {
            let id = ids[k]
            if k + 1 < ids.count, kindOf(id, ids[k + 1]) == "lift" {
                let next = ids[k + 1]
                // id and next are the two ends; the low end lies inside the lift sector.
                let a = nodes[id], b = nodes[next]
                let liftSec = info.lifts[a.sector] != nil ? a.sector : b.sector
                let lift = info.lifts[liftSec]!
                let low = a.sector == liftSec ? a : b
                let up = a === low
                let from = up ? lift.low : lift.high, to = up ? lift.high : lift.low
                // Board from the last node before the walker would set foot in the lift sector.
                func onLift(_ n: NavNode) -> Bool { n.sector == liftSec || sectorAt(level, n.x, n.z)?.id == liftSec }
                var board = k
                while board > segStart && onLift(nodes[ids[board]]) { board -= 1 }
                let before = segStart <= board ? ids[segStart...board].map(xz) : []
                let ontoEnd = min(ids.count, up ? k + 1 : k + 2)
                let onto = board < ontoEnd ? ids[board..<ontoEnd].map(xz) : []
                pts.append(contentsOf: before)
                liftCtx = (liftSec, from)
                flush()
                // Face the lift while it comes, and the way off it while riding.
                let offIndex = up ? k + 1 : k + 2
                let off = nodes[offIndex < ids.count ? ids[offIndex] : next]
                let call = WalkerPiece(kind: "call")
                call.lift = liftSec; call.h = from; call.face = D2(low.x, low.z)
                pieces.append(call)
                pts = onto
                if pts.count > 1 { flush() }
                // While the platform moves, look out over the lower room (behind on the way up, ahead on
                // the way down) rather than at the riser of the upper landing; turn to the exit near the top.
                let open = up ? nodes[ids[board]] : off
                let ride = WalkerPiece(kind: "ride")
                ride.lift = liftSec; ride.from = from; ride.to = to; ride.x = low.x; ride.z = low.z
                ride.face = D2(off.x, off.z); ride.open = D2(open.x, open.z)
                pieces.append(ride)
                liftCtx = (liftSec, to)
                pts = [D2(low.x, low.z)]
                segStart = up ? k + 1 : k + 2
                if !up { k += 1 } // the low node is already in pts
            }
            k += 1
        }
        if segStart < ids.count { pts.append(contentsOf: ids[segStart...].map(xz)) }
        flush()
        self.pieces = pieces.filter { $0.kind != "walk" || $0.len > 0.02 }
        target = poi
        leg = (poi, D2(nodes[goal].x, nodes[goal].z))
        nextPiece()
        return true
    }

    private func nextPiece() {
        piece = pieces.isEmpty ? nil : pieces.removeFirst()
        s = 0
        idx = 0
        guard let p = piece else { arrive(); return }
        if p.kind == "walk" { baseState = "walking" } else { startRide(p) }
    }

    private func startRide(_ p: WalkerPiece) {
        baseState = "riding"
        let cur = liftY[p.lift] ?? 0
        let target = p.kind == "call" ? p.h : p.to
        let start = p.kind == "call" ? cur : p.from
        let own = lift?.duration?(start, target) ?? Double.nan
        let dur = own.isFinite && own >= 0 ? own : abs(target - start) / LIFT_SPEED * 1.3 + (p.kind == "ride" ? 0.8 : 0)
        let r = WalkerRide(dur: dur, start: start, target: target, done: lift == nil, wait: p.kind == "ride" ? 0.8 : 0.3)
        ride = r
        if let lift {
            if p.kind == "call" {
                if let call = lift.call { call(start, target) { r.done = true } } else { r.done = true }
            } else {
                lift.ride(start, target) { r.done = true }
            }
        }
    }

    private func arrive() {
        baseState = "pausing"
        if let poi = leg?.poi {
            lastPoi = poi
            lookPoint = poi.look
            pauseT = rng.range(4, 12)
        } else {
            let f = body.x
            lookPoint = D3(x - sin(f) * 6, floor + EYE, z - cos(f) * 6)
            pauseT = rng.range(3, 6)
        }
        pauseLen = pauseT
        let sec = sectorAt(level, x, z)
        tall = sec.map { $0.tags.contains("sky") || $0.ceil - $0.floor > 3 * EYE } ?? false
    }

    private func nextLeg() {
        if let g = pendingGoal {
            pendingGoal = nil
            if plan(g.id, g.poi) { return }
        }
        let from = leg?.poi ?? lastPoi
        let here = D2(x, z)
        // Measure from here after a click, otherwise from the poi the walker stands at.
        let atPoi: Poi? = (leg != nil && leg!.poi == nil) ? nil : from
        for tries in 0..<8 {
            let poi = tries == 0 && atPoi != nil ? tour.next(atPoi) : tour.next(at: here)
            guard let goal = info.poiNode(poi) else { continue }
            let g = graph.nodes[goal]
            if hypot(g.x - x, g.z - z) < 1.0 { continue }
            if plan(goal, poi) { return }
        }
        baseState = "pausing"
        pauseT = 2
        pauseLen = 2
    }

    // MARK: stepping

    /// Advance by `dt` seconds (clamped to 1/15 s) and return the camera pose.
    @discardableResult func step(_ dtIn: Double, _ inp: WalkerInput = WalkerInput()) -> Pose {
        let dt = clampD(finite(dtIn, 0), 0, MAX_DT)
        time += dt
        if let c = inp.click, c.x.isFinite, c.z.isFinite { goTo(c.x, c.z) }
        if let r = inp.restedAt, r.x.isFinite, r.z.isFinite, baseState != "riding" {
            attn = (D3(r.x, finite(r.y, floor + EYE), r.z), 4)
        }

        var targetSpeed = 0.0
        var tangent = body.x
        var headTarget = head.x
        var pitchTarget = 0.0
        let eye = yS.x

        if baseState == "walking", let p = piece {
            tangent = p.hd[idx]
            // Speed: profile at s, waiting for closed doors, slower while the body is still turning.
            var v = profileAt(p, s)
            let wobble = 0.965 + 0.035 * sin(time * 0.37 + wob[0]) * sin(time * 0.23 + wob[1])
            v *= wobble
            announceDoors(p, s)
            for d in p.doors {
                if d.s + 0.05 < s { continue }
                if d.s - s > 4 { break }
                if !doors.isOpen(d.sector) { v = min(v, (2 * DECEL * max(0, d.s - s - DOOR_STOP)).squareRoot()) }
                break
            }
            let misalign = abs(wrap(tangent - body.x)) / DEG
            // Turn first, then walk: no speed while the body faces more than 90° off the path, easing
            // in as it comes round (fully on below 30°).
            let ease = clampD((90 - misalign) / 60, 0, 1)
            v *= ease * ease * (3 - 2 * ease)
            if attn != nil || pendingGoal != nil { v = 0 }
            targetSpeed = v
            // Head: a point LOOK_AHEAD seconds ahead along the path.
            let ahead = max(1.0, LOOK_AHEAD * max(speed, cruise * 0.8))
            let (ax, az, af) = pointAt(p, min(p.len, s + ahead))
            let dx = ax - x, dz = az - z, dist = hypot(dx, dz)
            headTarget = dist > 0.3 ? head.x + wrap(headingOf(dx, dz) - head.x) : head.x + wrap(tangent - head.x)
            pitchTarget = atan2(af + EYE - eye, max(dist, 0.5)) * 0.7 - 2 * DEG
            // Approaching the poi: turn the head toward what it came to see.
            let rem = p.len - s
            if let poi = leg?.poi, pieces.isEmpty, rem < 2 {
                let L = poi.look
                let want = headingOf(L[0] - x, L[2] - z)
                let k = 1 - rem / 2
                headTarget += k * wrap(want - headTarget)
            }
            // Glances.
            glanceT -= dt
            if glanceHold > 0 {
                glanceHold -= dt
                if glanceHold <= 0 { glance = 0 }
            } else if glanceT <= 0 {
                glance = (rng.next() < 0.5 ? -1 : 1) * rng.range(12, 35) * DEG
                glanceHold = rng.range(1, 3)
                glanceT = rng.range(6, 15)
            }
            headTarget += glance
        } else {
            glance = 0
            glanceHold = 0
        }

        if baseState == "pausing" {
            if attn == nil { pauseT -= dt }
            if let L = lookPoint {
                let dx = L.x - x, dz = L.z - z
                let h = hypot(dx, dz)
                if h > 0.3 { headTarget = head.x + wrap(headingOf(dx, dz) - head.x) }
                pitchTarget = atan2(L.y - eye, max(h, 0.5))
            }
            // Idle drift: slow and peaceful, never still.
            headTarget += 4 * DEG * sin(time * 0.31 + wob[0])
            let f = 1 - pauseT / max(pauseLen, 1e-3)
            if tall && f > 0.3 && f < 0.75 { pitchTarget = max(pitchTarget, 0) + 24 * DEG }
            if pauseT <= 0 && attn == nil { nextLeg() }
        } else if baseState == "riding", let rd = ride, let p = piece {
            rd.t += dt
            let k = clampD(rd.t / max(rd.dur, 1e-3), 0, 1)
            let e = k * k * (3 - 2 * k)
            let h = rd.start + (rd.target - rd.start) * e
            let hh = lift?.height.map { finite($0(p.lift), h) } ?? h
            liftY[p.lift] = hh
            if p.kind == "ride" { floor = hh }
            // Near the end of the ride, open the door the next walk starts through.
            if k > 0.7, let nx = pieces.first, nx.kind == "walk" { announceDoors(nx, 0) }
            let look = (p.open != nil && k < 0.7) ? p.open! : p.face
            let fx = look[0] - x, fz = look[1] - z
            let face = hypot(fx, fz) > 0.2 ? headingOf(fx, fz) : body.x
            headTarget = head.x + wrap(face - head.x) + 6 * DEG * sin(time * 0.4 + wob[1])
            pitchTarget = p.kind == "ride" && p.open != nil && k < 0.7 ? -sgn(p.to - p.from) * 10 * DEG : 0
            // Done when the lift reported it (its completion ran), or when it reports itself at rest there.
            if k >= 1 && (rd.done || lift == nil || (lift?.settled?(rd.target) ?? false)) {
                rd.wait -= dt
                if rd.wait <= 0 { liftY[p.lift] = rd.target; nextPiece() }
            }
        }

        if var at = attn {
            at.t -= dt
            let L = at.point
            let dx = L.x - x, dz = L.z - z, h = hypot(dx, dz)
            if h > 0.3 { headTarget = head.x + wrap(headingOf(dx, dz) - head.x) }
            pitchTarget = atan2(L.y - eye, max(h, 0.5))
            attn = at.t <= 0 ? nil : at
        }

        // Gaze bias toward the cursor.
        let gy = inp.gaze.flatMap { $0.yaw.isFinite ? clampD($0.yaw * 0.4, -GAZE_YAW, GAZE_YAW) : nil } ?? 0
        let gp = inp.gaze.flatMap { $0.pitch.isFinite ? clampD($0.pitch * 0.4, -GAZE_PITCH, GAZE_PITCH) : nil } ?? 0
        spring(&biasYaw, gy, BIAS_TAU, dt)
        spring(&biasPitch, gp, BIAS_TAU, dt)
        headTarget += biasYaw.x
        pitchTarget += biasPitch.x

        // Speed and position along the path.
        if baseState == "walking", let p = piece {
            let dv = clampD(targetSpeed - speed, -ACCEL * dt, ACCEL * dt)
            speed = max(0, speed + dv)
            let rem = p.len - s
            var ds = speed * dt
            // Never stall a hair short of the end.
            if attn == nil && pendingGoal == nil && rem < 0.05 { ds = min(rem, max(ds, 0.03 * dt)) }
            var s1 = min(p.len, s + ds)
            // Never step into a closed door: the braking above stops short of it, but a door that shuts
            // inside the braking distance must not let the 0.4 m/s² limit carry the walker in.
            for d in p.doors {
                if d.s + 0.05 < s { continue }
                if d.s > s1 + 0.05 { break }
                if !doors.isOpen(d.sector) && s < d.s {
                    s1 = max(s, min(s1, d.s - 0.06))
                    if s1 <= s + 1e-9 { speed = 0 }
                }
                break
            }
            s = s1
            while idx < p.n - 2 && p.ss[idx + 1] <= s { idx += 1 }
            let (px, pz, pf) = pointAt(p, s)
            x = px; z = pz; floor = pf
            if pendingGoal != nil && speed < 0.03 { speed = 0; nextLeg() }
            else if s >= p.len - 1e-6 { speed = 0; nextPiece() }
        } else {
            speed = max(0, speed - ACCEL * dt)
            if pendingGoal != nil && baseState != "riding" { nextLeg() }
        }

        // Body follows the path tangent; when standing it turns to where the head looks.
        let standing = speed < 0.08 && (baseState != "walking" || attn != nil)
        let bodyTarget = standing ? head.x + wrap(headTarget - head.x) * 0.7 : body.x + wrap(tangent - body.x)
        spring(&body, bodyTarget, BODY_TAU, dt)
        // Keep the head within 100° of the body, then spring it with the 90°/s limit.
        let rel = wrap(headTarget - body.x)
        headTarget = body.x + clampD(rel, -100 * DEG, 100 * DEG) + (headTarget - body.x - rel)
        turnHead(headTarget, dt)
        spring(&pitchS, clampD(pitchTarget, -45 * DEG, 50 * DEG), PITCH_TAU, dt, PITCH_RATE)

        // Step bob and sway, fading with speed.
        spring(&bobAmp, clampD(speed / 0.45, 0, 1), 0.4, dt)
        phase = (phase + 2 * Double.pi * (speed / STRIDE) * dt).truncatingRemainder(dividingBy: 4 * Double.pi)
        spring(&yS, floor + EYE, Y_TAU, dt)
        let amp = bobAmp.x
        let bob = BOB * amp * sin(phase)
        let sway = SWAY * amp * sin(phase / 2)
        let by = body.x
        let rx = cos(by), rz = -sin(by) // body's right

        pose.x = finite(x + rx * sway, pose.x)
        pose.z = finite(z + rz * sway, pose.z)
        pose.y = finite(yS.x + bob, pose.y)
        pose.yaw = finite(head.x, pose.yaw)
        pose.pitch = finite(pitchS.x, pose.pitch)
        pose.roll = finite(0.25 * DEG * amp * sin(phase / 2) - clampD(body.v * 0.012, -DEG, DEG), 0)
        // Keep the internal state sane if anything ever went non-finite.
        if !head.x.isFinite { head = Spring(x: pose.yaw) }
        if !body.x.isFinite { body = Spring(x: pose.yaw) }
        if !pitchS.x.isFinite { pitchS = Spring(x: 0) }
        return pose
    }

    /// Head yaw: a critically damped spring whose time constant stretches for big turns, so a
    /// turn's speed is bell-shaped and peaks near HEAD_PEAK, with angular acceleration capped at
    /// HEAD_ACCEL and the rate hard-capped at HEAD_RATE. The stretched time constant relaxes over
    /// ~1.6 s, so the tail of a big turn does not speed up again.
    private func turnHead(_ target: Double, _ dt: Double) {
        let err = target - head.x
        let need = abs(err) / (M_E * HEAD_PEAK)
        let tau = max(HEAD_TAU, need, (headTau ?? HEAD_TAU) * exp(-dt / 1.6))
        headTau = tau
        let w = 1 / tau
        let acc = clampD(w * w * err - 2 * w * head.v, -HEAD_ACCEL, HEAD_ACCEL)
        head.v = clampD(head.v + acc * dt, -HEAD_RATE, HEAD_RATE)
        head.x += head.v * dt
    }

    /// Tells the doors about every door of walk piece `p` within DOOR_NEAR ahead of arc length `s`, or underfoot.
    private func announceDoors(_ p: WalkerPiece, _ s: Double) {
        guard let fn = doors.onApproach else { return }
        for d in p.doors {
            if d.e < s - 0.05 { continue }
            if d.s - s > DOOR_NEAR { break }
            fn(d.sector)
        }
    }

    private func profileAt(_ p: WalkerPiece, _ s: Double) -> Double {
        if p.n < 2 { return p.vmax[0] }
        var i = idx
        while i < p.n - 2 && p.ss[i + 1] <= s { i += 1 }
        let t = clampD((s - p.ss[i]) / max(p.ss[i + 1] - p.ss[i], 1e-9), 0, 1)
        return p.vmax[i] + (p.vmax[i + 1] - p.vmax[i]) * t
    }

    /// Position and floor at arc length s.
    private func pointAt(_ p: WalkerPiece, _ s: Double) -> (Double, Double, Double) {
        var i = idx
        while i < p.n - 2 && p.ss[i + 1] <= s { i += 1 }
        if p.n == 1 { return (p.xs[0], p.zs[0], p.floors[0]) }
        let t = clampD((s - p.ss[i]) / max(p.ss[i + 1] - p.ss[i], 1e-9), 0, 1)
        return (p.xs[i] + (p.xs[i + 1] - p.xs[i]) * t, p.zs[i] + (p.zs[i + 1] - p.zs[i]) * t, p.floors[i] + (p.floors[i + 1] - p.floors[i]) * t)
    }

    /// One line of state for `--log`.
    func describe() -> String {
        let sec = sectorAt(level, x, z)?.id ?? "-"
        return String(format: "walker %@ at (%.2f, %.2f) floor %.2f in %@, speed %.2f, yaw %.1f°, target %@",
                      state, x, z, floor, sec, speed, pose.yaw / DEG, target?.id ?? "-")
    }
}
