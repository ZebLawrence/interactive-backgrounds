import Foundation

// Where she goes, and how she is steered there (nav.js). Pure.
//
// The chart is whatever `depthAt(x, z)` returns — in the scene that is the land's own baked height
// field, so the autopilot and the picture cannot disagree about where the rocks are.
//
// Picking a passage is a grid search over a window round the boat, on cells about a hundred and
// twenty metres across. The cost of a cell is not simply its length: water with little under the
// keel costs far more, so the route comes out down the middle of a sound rather than shaving the
// headlands, which is how anyone with a chart would take it. The result is string-pulled (the
// corners cut away wherever the straight line is clear) and then rounded, because a boat cannot
// turn a corner and a route of right angles makes her snake.
//
// Steering is a rudder worked from two errors at once: where she is pointing against where the
// leg runs, and how far she has drifted off it. That is a real autopilot, and it is why she
// settles back onto a line after a sea knocks her off it instead of sawing at the wheel.

enum NAV {
    static let cell = 120.0 // m: the search grid
    static let size = 128 // cells across the window, so about 15 km
    static let safeDepth = 9.0 // m: less than this is foul ground as far as the planner is concerned
    static let wantDepth = 28.0 // m: water she is happy in; anything shallower costs more
    static let clearance = 260.0 // m: how far off the rocks she likes to be
    static let legMin = 2200.0 // m: how far away a destination has to be to be worth going to
    static let legMax = 7000.0
    // How she handles.
    static let headingGain = 1.5 // rudder per radian of heading error
    static let crossGain = 0.0016 // rudder per metre off the track
    static let rateGain = 2.6 // rudder per rad/s of swing: the damping that stops her hunting
    static let arrive = 180.0 // m: how close counts as there
}

/// A square window of the chart, as costs. `clear` is the distance in cells to the nearest foul
/// ground, from a two-pass chamfer transform.
struct Chart {
    var size: Int
    var cell: Double
    var x0: Double
    var z0: Double
    var depth: [Float]
    var clear: [Float]
}

typealias ChartPoint = (x: Double, z: Double)

func buildChart(_ depthAt: (Double, Double) -> Double, _ cx: Double, _ cz: Double, cell: Double = NAV.cell, size: Int = NAV.size,
                safeDepth: Double = NAV.safeDepth) -> Chart {
    var depth = [Float](repeating: 0, count: size * size)
    var clear = [Float](repeating: 0, count: size * size)
    let x0 = cx - (Double(size) * cell) / 2
    let z0 = cz - (Double(size) * cell) / 2
    let BIG = Float(size * 4)
    for j in 0..<size {
        for i in 0..<size {
            let d = depthAt(x0 + (Double(i) + 0.5) * cell, z0 + (Double(j) + 0.5) * cell)
            depth[j * size + i] = Float(d)
            clear[j * size + i] = d < safeDepth ? 0 : BIG
        }
    }
    // Chamfer distance transform, forward then backward: cheap, and good to a few per cent.
    func at(_ i: Int, _ j: Int) -> Float { i < 0 || j < 0 || i >= size || j >= size ? 0 : clear[j * size + i] }
    for j in 0..<size {
        for i in 0..<size {
            let k = j * size + i
            if clear[k] == 0 { continue }
            clear[k] = min(clear[k], at(i - 1, j) + 1, at(i, j - 1) + 1, at(i - 1, j - 1) + 1.414, at(i + 1, j - 1) + 1.414)
        }
    }
    for j in stride(from: size - 1, through: 0, by: -1) {
        for i in stride(from: size - 1, through: 0, by: -1) {
            let k = j * size + i
            if clear[k] == 0 { continue }
            clear[k] = min(clear[k], at(i + 1, j) + 1, at(i, j + 1) + 1, at(i + 1, j + 1) + 1.414, at(i - 1, j + 1) + 1.414)
        }
    }
    return Chart(size: size, cell: cell, x0: x0, z0: z0, depth: depth, clear: clear)
}

func chartIndex(_ chart: Chart, _ x: Double, _ z: Double) -> Int {
    let i = Int(((x - chart.x0) / chart.cell).rounded(.down))
    let j = Int(((z - chart.z0) / chart.cell).rounded(.down))
    if i < 0 || j < 0 || i >= chart.size || j >= chart.size { return -1 }
    return j * chart.size + i
}

func chartPoint(_ chart: Chart, _ k: Int) -> ChartPoint {
    (chart.x0 + (Double(k % chart.size) + 0.5) * chart.cell, chart.z0 + (Double(k / chart.size) + 0.5) * chart.cell)
}

/// What it costs to pass through a cell: deep water in the middle of a channel is cheapest.
func cellCost(_ chart: Chart, _ k: Int) -> Double {
    let d = Double(chart.depth[k])
    if d < NAV.safeDepth { return .infinity }
    let shoal = 1 + 3.5 * clamp01((NAV.wantDepth - d) / NAV.wantDepth)
    let want = NAV.clearance / chart.cell
    let tight = 1 + 4.0 * pow(clamp01((want - Double(chart.clear[k])) / want), 2)
    return shoal * tight
}

/// A* from one cell to another over the chart. Returns the cells of the route, or nil if there is
/// no way through. Eight-connected, with the diagonal costed properly.
func findRoute(_ chart: Chart, _ startK: Int, _ goalK: Int) -> [Int]? {
    if startK < 0 || goalK < 0 { return nil }
    if !cellCost(chart, goalK).isFinite { return nil }
    let n = chart.size
    var g = [Float](repeating: .infinity, count: n * n)
    var from = [Int32](repeating: -1, count: n * n)
    var seen = [Bool](repeating: false, count: n * n)
    let gx = goalK % n, gz = goalK / n
    func h(_ k: Int) -> Double {
        let dx = Double(k % n - gx), dz = Double(k / n - gz)
        return (dx * dx + dz * dz).squareRoot()
    }
    // A binary heap, because a 16,000-cell search with a linear scan is milliseconds of jank.
    var heap: [(k: Int, f: Double)] = []
    func push(_ k: Int, _ f: Double) {
        heap.append((k, f))
        var i = heap.count - 1
        while i > 0 {
            let p = (i - 1) >> 1
            if heap[p].f <= heap[i].f { break }
            heap.swapAt(p, i)
            i = p
        }
    }
    func pop() -> (k: Int, f: Double) {
        let top = heap[0]
        let last = heap.removeLast()
        if !heap.isEmpty {
            heap[0] = last
            var i = 0
            while true {
                let l = i * 2 + 1, r = l + 1
                var m = i
                if l < heap.count && heap[l].f < heap[m].f { m = l }
                if r < heap.count && heap[r].f < heap[m].f { m = r }
                if m == i { break }
                heap.swapAt(m, i)
                i = m
            }
        }
        return top
    }
    g[startK] = 0
    push(startK, h(startK))
    var guardCount = 0
    while !heap.isEmpty && guardCount < n * n * 4 {
        guardCount += 1
        let k = pop().k
        if k == goalK { break }
        if seen[k] { continue }
        seen[k] = true
        let i = k % n, j = k / n
        for dj in -1...1 {
            for di in -1...1 {
                if di == 0 && dj == 0 { continue }
                let ni = i + di, nj = j + dj
                if ni < 0 || nj < 0 || ni >= n || nj >= n { continue }
                let nk = nj * n + ni
                if seen[nk] { continue }
                let c = cellCost(chart, nk)
                if !c.isFinite { continue }
                // A diagonal that squeezes between two foul cells is not a way through.
                if di != 0 && dj != 0 && (!cellCost(chart, j * n + ni).isFinite || !cellCost(chart, nj * n + i).isFinite) { continue }
                let step = (di != 0 && dj != 0 ? 1.414 : 1) * c
                // (The web version keeps g in a Float32Array; so does this, so ties break the same way.)
                let ng = Float(Double(g[k]) + step)
                if ng < g[nk] {
                    g[nk] = ng
                    from[nk] = Int32(k)
                    push(nk, Double(g[k]) + step + h(nk))
                }
            }
        }
    }
    if !g[goalK].isFinite { return nil }
    var out: [Int] = []
    var k = goalK
    while k != -1 {
        out.append(k)
        k = Int(from[k])
    }
    return out.reversed()
}

/// Is the straight line between two points clear of foul ground the whole way?
func lineClear(_ chart: Chart, _ a: ChartPoint, _ b: ChartPoint, margin: Double = NAV.clearance * 0.6) -> Bool {
    let dist = ((b.x - a.x) * (b.x - a.x) + (b.z - a.z) * (b.z - a.z)).squareRoot()
    let steps = max(2, Int((dist / (chart.cell * 0.5)).rounded(.up)))
    let want = margin / chart.cell
    for i in 0...steps {
        let t = Double(i) / Double(steps)
        let k = chartIndex(chart, lerp(a.x, b.x, t), lerp(a.z, b.z, t))
        if k < 0 { return false }
        if Double(chart.depth[k]) < NAV.safeDepth { return false }
        if Double(chart.clear[k]) < want { return false }
    }
    return true
}

/// Cuts the corners off a cell route wherever the straight line between two points is clear.
func stringPull(_ chart: Chart, _ cells: [Int]) -> [ChartPoint] {
    let pts = cells.map { chartPoint(chart, $0) }
    var out = [pts[0]]
    var i = 0
    while i < pts.count - 1 {
        var j = pts.count - 1
        while j > i + 1 && !lineClear(chart, pts[i], pts[j]) { j -= 1 }
        out.append(pts[j])
        i = j
    }
    return out
}

/// Rounds the corners: a boat cannot turn one, and a route of right angles makes her snake.
func smoothRoute(_ points: [ChartPoint], passes: Int = 2) -> [ChartPoint] {
    var pts = points
    for _ in 0..<passes {
        if pts.count < 3 { break }
        var out = [pts[0]]
        for i in 0..<(pts.count - 1) {
            let a = pts[i], b = pts[i + 1]
            out.append((lerp(a.x, b.x, 0.25), lerp(a.z, b.z, 0.25)))
            out.append((lerp(a.x, b.x, 0.75), lerp(a.z, b.z, 0.75)))
        }
        out.append(pts[pts.count - 1])
        pts = out
    }
    return pts
}

/// The autopilot (nav.js: Pilot; renamed, because the pilot house is `Pilot` here). Give it a chart
/// and a boat and it will find somewhere to be, take her there, and then find somewhere else.
final class Autopilot {
    enum State: String { case thinking, passage, altering, avoiding, loitering }

    let rng: Rng
    private(set) var route: [ChartPoint]?
    private(set) var leg = 0
    private(set) var state = State.thinking
    private var hold = 0.0
    private(set) var chart: Chart?
    private(set) var target: ChartPoint?
    private(set) var orderedHeading = 0.0
    private var lastReplan = -1e9
    private var time = 0.0
    private(set) var courseOverride: Double?
    private var overrideUntil = 0.0
    private var lastFrom: ChartPoint?
    private(set) var crossTrack: Double?

    init(_ rng: Rng) { self.rng = rng }

    /// The chart the planner works on; the scene hands in a fresh one when the boat has run far.
    func setChart(_ chart: Chart) {
        self.chart = chart
        if let target { replan(lastFrom ?? target) }
    }

    /// The render origin moved by (dx, dz): everything held in render space moves with it.
    func shiftOrigin(_ dx: Double, _ dz: Double) {
        route = route?.map { ($0.x - dx, $0.z - dz) }
        if let t = target { target = (t.x - dx, t.z - dz) }
        if let f = lastFrom { lastFrom = (f.x - dx, f.z - dz) }
        if var c = chart { c.x0 -= dx; c.z0 -= dz; chart = c }
    }

    /// Picks somewhere worth going: far enough to be a passage, in water she is happy in, and
    /// reachable. Tries a few bearings before giving up and taking whatever it can get.
    private func chooseDestination(_ from: ChartPoint) -> (p: ChartPoint, route: [Int]?)? {
        guard let chart else { return nil }
        var fallback: ChartPoint?
        for _ in 0..<40 {
            let a = rng.range(0, TAUd)
            let r = rng.range(NAV.legMin, NAV.legMax)
            let p: ChartPoint = (from.x + cos(a) * r, from.z + sin(a) * r)
            let k = chartIndex(chart, p.x, p.z)
            if k < 0 { continue }
            if Double(chart.depth[k]) < NAV.wantDepth { continue }
            if Double(chart.clear[k]) < NAV.clearance / chart.cell { continue }
            if fallback == nil { fallback = p }
            if let route = findRoute(chart, chartIndex(chart, from.x, from.z), k), route.count > 3 { return (p, route) }
        }
        return fallback.map { ($0, nil) }
    }

    @discardableResult func replan(_ from: ChartPoint) -> Bool {
        guard let chart else { return false }
        guard let chosen = chooseDestination(from) else { route = nil; return false }
        guard let cells = chosen.route ?? findRoute(chart, chartIndex(chart, from.x, from.z), chartIndex(chart, chosen.p.x, chosen.p.z)) else {
            route = nil
            return false
        }
        route = smoothRoute(stringPull(chart, cells))
        leg = 1
        target = chosen.p
        state = .passage
        lastReplan = time
        lastFrom = from
        return true
    }

    /// Tells her to come round to a bearing and hold it for a while, whatever the route says.
    func steerCourse(_ heading: Double, seconds: Double = 95) {
        courseOverride = heading
        overrideUntil = time + seconds
        state = .altering
    }

    /// Gives her back her own passage: whatever course the owner handed her is let go now rather
    /// than when it runs out, and she goes back to the route she was on. This is what clicking the
    /// wheel does.
    func releaseCourse() {
        courseOverride = nil
        overrideUntil = 0
        if state == .altering { state = .passage }
    }

    /// One step. `sea` and `windDir` are the weather's; `depthAt` is the chart function for the
    /// close-in safety check.
    @discardableResult func step(_ dt: Double, _ boat: Boat, sea: Double?, windDir: Double?, _ depthAt: (Double, Double) -> Double) -> State {
        time += dt
        let from: ChartPoint = (boat.position.x, boat.position.z)

        // The one thing that overrides everything: water shoaling under her.
        let ahead = 180 + boat.speedKnots * 28
        func look(_ bearing: Double, _ range: Double) -> Double {
            depthAt(from.x + sin(bearing) * range, from.z - cos(bearing) * range)
        }
        let straight = look(boat.heading, ahead)
        var avoid = 0.0
        if straight < NAV.safeDepth * 2.2 {
            // Feel either side and go the deeper way, hard.
            let port = look(boat.heading - 0.6, ahead * 0.85)
            let stbd = look(boat.heading + 0.6, ahead * 0.85)
            avoid = stbd > port ? 1 : -1
            state = .avoiding
        }

        var wantHeading = boat.heading
        var wantSpeed = 0.62

        if let override = courseOverride, time < overrideUntil {
            wantHeading = override
        } else {
            if courseOverride != nil { courseOverride = nil; state = .passage }
            if route == nil && time - lastReplan > 4 { replan(from) }
            if let route {
                // Advance along the legs as she passes them.
                while leg < route.count - 1 {
                    let p = route[leg]
                    if ((p.x - from.x) * (p.x - from.x) + (p.z - from.z) * (p.z - from.z)).squareRoot() < NAV.arrive { leg += 1 } else { break }
                }
                let target = route[min(leg, route.count - 1)]
                let prev = route[max(leg - 1, 0)]
                // Where the leg runs, and how far off it she is.
                let legX = target.x - prev.x, legZ = target.z - prev.z
                let l = (legX * legX + legZ * legZ).squareRoot()
                let legLen = l == 0 ? 1 : l
                let ux = legX / legLen, uz = legZ / legLen
                let cross = (from.x - prev.x) * uz - (from.z - prev.z) * ux
                crossTrack = cross
                let legHeading = atan2(ux, -uz)
                // Steer the leg, corrected by the cross-track error: a real autopilot, not a chase.
                wantHeading = legHeading - clamp(cross * NAV.crossGain, -0.7, 0.7)
                let dest = self.target ?? target
                let toGo = ((dest.x - from.x) * (dest.x - from.x) + (dest.z - from.z) * (dest.z - from.z)).squareRoot()
                if leg >= route.count - 1 && toGo < NAV.arrive * 2.5 {
                    // Arrived. Lie about for a while looking at the place before going on.
                    state = .loitering
                    hold = rng.range(40, 150)
                    self.route = nil
                }
            }
        }

        if state == .loitering {
            hold -= dt
            wantSpeed = 0.1
            if hold <= 0 { state = .thinking; replan(from) }
        }

        // Speed: easy through narrows, easy round corners, and easy in a sea.
        let room = clamp01((depthAt(from.x, from.z) - NAV.safeDepth) / 40)
        let turning = clamp01(abs(angleDiff(boat.heading, wantHeading)) / 0.6)
        // As the web version has it: `(weather?.sea ?? 0 - 0.35) / 0.65` binds as `sea ?? -0.35`, so
        // with weather this is sea / 0.65. Kept, because her speed in a seaway is tuned to it.
        let rough = clamp01((sea ?? -0.35) / 0.65)
        if state != .loitering {
            wantSpeed = lerp(0.3, 0.72, room) * lerp(1, 0.6, turning) * lerp(1, 0.55, rough)
        }
        // In a real blow she heads up into it and eases down: nobody runs a trawler before a gale.
        if let sea, sea > 0.78 && state != .avoiding {
            let into = windDir ?? 0
            let upwind = atan2(cos(into), -sin(into)) + Double.pi
            wantHeading = lerp(wantHeading, wantHeading + angleDiff(wantHeading, upwind), clamp01((sea - 0.78) / 0.22) * 0.55)
            wantSpeed *= 0.7
        }
        if avoid != 0 {
            wantHeading = boat.heading + avoid * 0.8
            wantSpeed = min(wantSpeed, 0.35)
        }

        orderedHeading = wantHeading
        // The rudder: heading error, cross-track already folded in, and rate damping.
        let err = angleDiff(boat.heading, wantHeading)
        let rudder = clamp(err * NAV.headingGain - boat.rate.z * NAV.rateGain, -1, 1) * boat.hull.maxRudder
        boat.orderRudder(rudder)
        boat.orderThrottle(wantSpeed)
        return state
    }

    /// A line for the --stats overlay.
    func describe() -> String {
        let legs = route.map { "\(leg)/\($0.count)" } ?? "-"
        return "\(state.rawValue) · leg \(legs)" + (crossTrack.map { String(format: " · %.0f m off track", $0) } ?? "")
    }
}
