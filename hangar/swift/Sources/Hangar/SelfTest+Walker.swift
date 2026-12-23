import Foundation

/// The checks of hangar/tests/tour.test.mjs, governor.test.mjs and walker.test.mjs.
extension SelfTest {
    static func walker() {
        let level = loadTestLevel()
        let graph = buildNavGraph(level)
        tourChecks(level)
        governorChecks()
        walkerChecks(level, graph)
    }

    // MARK: - tour.test.mjs

    private static func tourChecks(_ level: Level) {
        section("tour")
        let pois = level.pois

        // no poi repeats within 4 picks over 1 000 picks
        do {
            let tour = makeTour(pois, Rng(1))
            var picks: [Poi] = []
            var ok = true, fromList = true
            for i in 0..<1000 {
                let p = tour.next()
                if !pois.contains(where: { $0 === p }) { fromList = false }
                for k in 1...4 where i - k >= 0 { if p.id == picks[i - k].id { ok = false } }
                picks.append(p)
            }
            check("picks come from the poi list", fromList)
            check("no poi repeats within 4 picks over 1 000 picks", ok)
        }

        // window and view pois are picked more often than room pois
        do {
            let tour = makeTour(pois, Rng(7))
            var count: [String: Int] = [:]
            for _ in 0..<5000 { count[tour.next().id, default: 0] += 1 }
            func mean(_ kinds: [String]) -> Double {
                let ps = pois.filter { kinds.contains($0.kind) }
                return Double(ps.reduce(0) { $0 + (count[$1.id] ?? 0) }) / Double(ps.count)
            }
            check("window/view \(mean(["window", "view"])) vs room \(mean(["room"]))", mean(["window", "view"]) > mean(["room"]))
        }

        // nearer pois are weighted higher, and the poi you stand at is never picked
        do {
            let from = pois.first { $0.id == "start" }!
            let near = pois.first { $0.id == "start-window" }!
            let far = pois.first { $0.id == "exit-view" }! // same kind, on the other side of the base
            var n = 0, f = 0, never = true
            let rng = Rng(3)
            for i in 0..<3000 {
                let p = makeTour(pois, rng.fork(String(i))).next(from)
                if p.id == from.id { never = false }
                if p === near { n += 1 }
                if p === far { f += 1 }
            }
            check("the poi you stand at is never picked", never)
            check("near \(n) vs far \(f)", Double(n) > Double(f) * 1.5)
        }

        // next() accepts a plain point to measure from, and is deterministic per seed
        do {
            let a = makeTour(pois, Rng(5)), b = makeTour(pois, Rng(5))
            var same = true
            for i in 0..<50 {
                let at = D2(60 + Double(i), 100)
                if a.next(at: at).id != b.next(at: at).id { same = false }
            }
            check("deterministic per seed from a plain point", same)
        }
    }

    // MARK: - governor.test.mjs

    private static func governorChecks() {
        section("governor")
        // Feed n intervals of `ms` starting at time t (s); returns the time after.
        func run(_ g: FrameGovernor, _ n: Int, _ ms: Double, _ t0: Double = 0) -> Double {
            var t = t0
            for _ in 0..<n { t += ms / 1000; g.interval(ms, t) }
            return t
        }
        func probes(_ g: FrameGovernor, _ n: Int, _ ms: Double, _ t0: Double) -> Double {
            var t = t0
            for _ in 0..<n { t += 1; g.probe(ms, t) }
            return t
        }

        do { // holds 60 when frames arrive on time, with the odd late one
            let g = FrameGovernor()
            var t = 0.0
            for _ in 0..<20 { t = run(g, 9, 16.7, t); t = run(g, 1, 33.4, t) } // 10% late
            t = probes(g, 10, 13, t) // within budget
            equal("holds 60 with the odd late frame", g.fps, 60)
        }
        do { // drops to 30 when a quarter of frames miss vsync
            let g = FrameGovernor()
            var t = 0.0
            var k = 0
            while k < 30 && g.fps == 60 { t = run(g, 2, 16.7, t); t = run(g, 2, 33.4, t); k += 1 }
            equal("drops to 30 when a quarter of frames miss vsync", g.fps, 30)
        }
        do { // drops to 30 when probed frames cost more than 15 ms, not on one spike
            let g = FrameGovernor()
            var t = probes(g, 4, 9, 0)
            t = probes(g, 1, 40, t) // one spike: median still 9
            equal("one spike keeps 60", g.fps, 60)
            t = probes(g, 5, 18, t)
            equal("slow probes drop to 30", g.fps, 30)
        }
        do { // gaps (sleep, pauses) are not counted as late frames
            let g = FrameGovernor()
            var t = 0.0
            for _ in 0..<100 { t = run(g, 1, 16.7, t); t = run(g, 1, 5000, t) }
            equal("gaps are not late frames", g.fps, 60)
        }
        do { // hysteresis: climbs back only with clear headroom and after the cooldown
            let g = FrameGovernor()
            var t = probes(g, 5, 20, 0)
            equal("drop on 20 ms", g.fps, 30)
            // 13 ms: fits 60 on paper, but not clear headroom (needs < 11): stays at 30.
            t = probes(g, 30, 13, t)
            equal("13 ms is not clear headroom", g.fps, 30)
            // Fast frames right after the drop wait out the cooldown.
            let g2 = FrameGovernor()
            var t2 = probes(g2, 5, 20, 0)
            let d2 = t2
            while g2.fps == 30 { t2 = probes(g2, 1, 8, t2) }
            check("climbed after \(t2 - d2) s", t2 - d2 >= GOVERNOR.cooldown)
        }
        do { // a climb that fails soon after doubles the cooldown, so it does not flap
            let g = FrameGovernor()
            var t = probes(g, 5, 20, 0)
            var waits: [Double] = []
            for _ in 0..<4 {
                let d = t
                while g.fps == 30 { t = probes(g, 1, 8, t) } // headroom at 30 ...
                waits.append(t - d)
                t = probes(g, 5, 20, t) // ... but 60 can't hold
                equal("60 can't hold", g.fps, 30)
            }
            for k in 1..<waits.count { check("waits \(waits)", waits[k] >= 2 * waits[k - 1] - 1) }
            // A long stable stretch at 60 resets the cooldown to the base.
            while g.fps == 30 { t = probes(g, 1, 8, t) }
            t = run(g, 10, 16.7, t + GOVERNOR.flapWindow + 1)
            t = probes(g, 5, 20, t)
            equal("cooldown back to the base", g.cooldown, GOVERNOR.cooldown)
        }
        do { // describe names the state
            let g = FrameGovernor()
            check("describe at 60", g.describe(0).hasPrefix("60"))
            _ = probes(g, 5, 20, 0)
            let d = g.describe(5)
            check("describe at 30: \(d)", d.range(of: #"^30 \(frame 20\.0 ms; retry in \d+ s\)"#, options: .regularExpression) != nil)
        }
        do { // probes once a second at 30, never at 60 unless synced
            let g = FrameGovernor()
            func due(_ from: Double, _ to: Double, _ synced: Bool = false) -> Int {
                var n = 0
                var t = from
                while t < to { if g.wantsProbe(t, synced) { n += 1 }; t += 1.0 / 60 }
                return n
            }
            equal("no probes while holding 60", due(0, 10), 0)
            equal("synced probes at 60 too", due(10, 13, true), 3)
            g.drop(13, "test")
            equal("dropped", g.fps, 30)
            equal("once a second at 30", due(13, 18), 5)
        }
    }

    // MARK: - walker.test.mjs

    private static func walkerChecks(_ level: Level, _ graph: NavGraph) {
        section("walker")
        let DT = 1.0 / 60
        let DEG = Double.pi / 180
        let NONE = WalkerInput()

        func makeWalker(_ seed: Int, _ opts: WalkerOptions = WalkerOptions()) -> Walker {
            let rng = Rng(seed)
            return Walker(level, graph, makeTour(level.pois, rng.fork("tour")), rng.fork("walk"), opts)
        }
        func wrap(_ a: Double) -> Double { atan2(sin(a), cos(a)) }
        func finite(_ p: Pose) -> Bool { [p.x, p.y, p.z, p.yaw, p.pitch, p.roll].allSatisfy { $0.isFinite } }

        // 30 simulated minutes: pace, clearance, no NaN, yaw rate, and at least 6 pois
        do {
            let w = makeWalker(1)
            var prev = w.step(DT, NONE)
            var minClear = Double.infinity, maxDy = 0.0, prevRate = 0.0, maxAccel = 0.0, maxSpeed = 0.0, maxYawRate = 0.0
            var atCap = 0, steps = 0
            var nan = 0, drift = 0
            var reached = Set<String>(), states = Set<String>()
            for i in 0..<(30 * 60 * 60) {
                let p = w.step(DT, NONE)
                if !finite(p) { nan += 1 }
                let speed = hypot(p.x - prev.x, p.z - prev.z) / DT
                let yawRate = abs(wrap(p.yaw - prev.yaw)) / DT
                let clear = clearanceAt(level, p.x, p.z)
                maxSpeed = max(maxSpeed, speed)
                maxYawRate = max(maxYawRate, yawRate)
                minClear = min(minClear, clear)
                maxDy = max(maxDy, abs(p.y - prev.y))
                // Head turns ease in and out: bounded angular acceleration, and almost never at the rate cap.
                let rate = wrap(p.yaw - prev.yaw) / DT
                if i > 0 { maxAccel = max(maxAccel, abs(rate - prevRate) / DT) }
                prevRate = rate
                if yawRate > 80 * DEG { atCap += 1 }
                steps += 1
                // Never drifts sideways or backwards: while moving, it goes the way the body faces.
                if speed > 0.1 {
                    let off = abs(wrap(atan2(-(p.x - prev.x), -(p.z - prev.z)) - w.body.x))
                    if !(off < 90 * DEG) { drift += 1 }
                }
                states.insert(w.state)
                if w.state == "pausing", let t = w.target { reached.insert(t.id) }
                prev = p
            }
            equal("no NaN in the pose", nan, 0)
            equal("never moves off the body's facing", drift, 0)
            check("speed \(maxSpeed) m/s <= 1", maxSpeed <= 1.0)
            check("clearance \(minClear) m >= 0.35", minClear >= 0.35)
            check("yaw rate \(maxYawRate / DEG) deg/s <= 90", maxYawRate <= 90 * DEG + 1e-9)
            check("yaw acceleration \(maxAccel / DEG) deg/s²", maxAccel <= 150 * DEG + 1e-6)
            check("\(100 * Double(atCap) / Double(steps))% of steps turning faster than 80 deg/s", Double(atCap) / Double(steps) < 0.001)
            check("reached \(reached.count) pois", reached.count >= 6)
            check("walks and pauses", states.contains("walking") && states.contains("pausing"))
            check("vertical jump of \(maxDy) m in one step (stairs must be smoothed)", maxDy < 0.03)
        }

        // 2 simulated hours with one restedAt at the start: the tour never stalls
        do {
            let w = makeWalker(1)
            let hit = D3(level.start.x + 4, 1.5, level.start.z - 2)
            var prev = w.step(DT, WalkerInput(restedAt: hit))
            var still = 0.0, stalled = 0.0, longest = 0.0
            let steps = 2 * 3600 * 60
            for _ in 0..<steps {
                let p = w.step(DT, NONE)
                let speed = hypot(p.x - prev.x, p.z - prev.z) / DT
                if speed < 0.02 { still += DT } else {
                    if still > 12 { stalled += still }
                    longest = max(longest, still); still = 0
                }
                prev = p
            }
            if still > 12 { stalled += still }
            longest = max(longest, still)
            check("\(100 * stalled / (Double(steps) * DT))% of time in long stops", stalled / (Double(steps) * DT) < 0.1)
        }

        // a single huge step (asleep for an hour) moves at most 1/15 s of travel
        do {
            let w = makeWalker(2)
            var n = 0
            while !(w.state == "walking" && w.speed > 0.5) && n < 60 * 600 { w.step(DT, NONE); n += 1 }
            equal("walking before the huge step", w.state, "walking")
            let a = w.step(DT, NONE)
            let b = w.step(3600, WalkerInput())
            check("finite after a huge step", finite(b))
            let moved = hypot(b.x - a.x, b.z - a.z)
            check("moved \(moved) m in one step", moved <= 1.0 / 15 + 1e-6)
        }

        // restedAt pauses about 4 s looking at the point, then the tour carries on
        do {
            let w = makeWalker(3)
            for _ in 0..<(60 * 30) { w.step(DT, NONE) }
            while w.state != "walking" { w.step(DT, NONE) }
            for _ in 0..<60 { w.step(DT, NONE) }
            let p0 = w.step(DT, NONE)
            let look = D3(p0.x + 5 * sin(-p0.yaw + Double.pi / 2), p0.y, p0.z + 5 * cos(-p0.yaw + Double.pi / 2))
            w.step(DT, WalkerInput(restedAt: look))
            equal("looking after restedAt", w.state, "looking")
            var t = 0.0
            while w.state == "looking" && t < 20 { w.step(DT, NONE); t += DT }
            check("looked for \(t) s", t > 3.5 && t < 8)
            // Facing the rested point at the end of the look.
            let p = w.step(DT, NONE)
            let want = atan2(-(look.x - p.x), -(look.z - p.z))
            check("yaw off by \(wrap(p.yaw - want) / DEG) deg", abs(wrap(p.yaw - want)) < 20 * DEG)
            var moved = 0.0
            for _ in 0..<(60 * 30) { let q = w.step(DT, NONE); moved = max(moved, hypot(q.x - p.x, q.z - p.z)) }
            check("carries on touring after the look", moved > 2)
        }

        // resolveClickTarget: sky and slime give nil, the start-room floor gives a node
        do {
            let yard = level.sectors.first { $0.id == "yard-east" }!
            let cx = yard.poly.reduce(0) { $0 + $1[0] } / Double(yard.poly.count)
            let cz = yard.poly.reduce(0) { $0 + $1[1] } / Double(yard.poly.count)
            equal("yard-east centroid", sectorAt(level, cx, cz)?.id, "yard-east")
            check("sky gives nil", resolveClickTarget(level, graph, D3(cx, yard.floor + 50, cz)) == nil)
            check("nil hit gives nil", resolveClickTarget(level, graph, nil) == nil)

            // The point of the slime pools farthest from any walkable node.
            var best: (x: Double, z: Double, d: Double, y: Double)? = nil
            for s in level.sectors where s.tags.contains("slime") && !s.tags.contains("sky") {
                let xs = s.poly.map { $0[0] }, zs = s.poly.map { $0[1] }
                var x = xs.min()!
                while x <= xs.max()! {
                    var z = zs.min()!
                    while z <= zs.max()! {
                        if sectorAt(level, x, z) === s {
                            let d = graph.nodes.map { hypot($0.x - x, $0.z - z) }.min()!
                            if best == nil || d > best!.d { best = (x, z, d, s.floor) }
                        }
                        z += 0.25
                    }
                    x += 0.25
                }
            }
            check("slime pool point \(best!.d) m from the walkway", best!.d > 3)
            check("slime gives nil", resolveClickTarget(level, graph, D3(best!.x, best!.y, best!.z)) == nil)

            let plat = sectorAt(level, level.start.x, level.start.z)!
            let r = resolveClickTarget(level, graph, D3(level.start.x + 0.3, plat.floor, level.start.z + 0.2))
            check("start-room floor gives a node", r != nil && r![0].isFinite && r![1].isFinite)
            if let r {
                check("within 3 m", hypot(r[0] - level.start.x, r[1] - level.start.z) <= 3)
                check("returns a node position", graph.nodes.contains { $0.x == r[0] && $0.z == r[1] })
            }
        }

        // a click sends the walker there, then it resumes touring
        do {
            let w = makeWalker(4)
            for _ in 0..<(60 * 20) { w.step(DT, NONE) }
            if let target = resolveClickTarget(level, graph, D3(54, 0, 96)) {
                w.step(DT, WalkerInput(click: D3(target[0], 0, target[1])))
                var t = 0.0, arrived = false
                while t < 300 {
                    let p = w.step(DT, NONE); t += DT
                    if hypot(p.x - target[0], p.z - target[1]) < 0.6 && w.speed < 0.05 { arrived = true; break }
                }
                check("reached the clicked spot", arrived)
                let at = w.step(DT, NONE)
                var moved = 0.0
                for _ in 0..<(60 * 40) { let q = w.step(DT, NONE); moved = max(moved, hypot(q.x - at.x, q.z - at.z)) }
                check("resumes touring from there", moved > 2)
            } else {
                check("a node at the test spot", false)
            }
        }

        // it rides the lift up to the exit room at a gentle pace
        do {
            let w = makeWalker(5)
            let exit = level.pois.first { $0.id == "exit-view" }!
            w.goTo(exit.x, exit.z)
            var rode = false, maxVy = 0.0, prev = w.step(DT, NONE), checked = false
            var i = 0
            while i < 60 * 600 && !(w.state == "pausing" && rode) {
                let p = w.step(DT, NONE)
                if w.state == "riding" { rode = true }
                // Halfway up, it looks out over the room below, not at the riser of the landing ahead.
                if w.state == "riding", let pc = w.piece, pc.kind == "ride", !checked, let rd = w.ride, rd.t > rd.dur * 0.45 {
                    checked = true
                    let o = pc.open!, want = atan2(-(o[0] - p.x), -(o[1] - p.z))
                    check("mid-ride yaw \(wrap(p.yaw - want) / DEG) deg off the open side", abs(wrap(p.yaw - want)) < 45 * DEG)
                }
                maxVy = max(maxVy, abs(p.y - prev.y) / DT)
                prev = p
                i += 1
            }
            check("rode the lift", rode && checked)
            let room = level.sectors.first { $0.id == "exit-room" }!
            check("eye at \(prev.y) in the exit room", abs(prev.y - (room.floor + 1.7)) < 0.1)
            check("vertical speed \(maxVy) m/s", maxVy < 1.0)
        }

        // a closed door makes it stop short and wait, then walk through once open
        do {
            var open = false
            let w = makeWalker(6, WalkerOptions(doors: WalkerDoors(isOpen: { _ in open })))
            let comp = level.pois.first { $0.id == "comp-consoles" }!
            w.goTo(comp.x, comp.z)
            for _ in 0..<(60 * 120) { w.step(DT, NONE) }
            let p = w.step(DT, NONE)
            let s = sectorAt(level, p.x, p.z)
            check("stopped in \(s?.id ?? "-"), not through a closed door", s != nil && !s!.tags.contains("door") && s!.id != "comp-main")
            check("waiting at the door", w.speed < 0.05)
            open = true
            var got = false
            var i = 0
            while i < 60 * 120 && !got { let q = w.step(DT, NONE); got = sectorAt(level, q.x, q.z)?.id == "comp-main"; i += 1 }
            check("went through once the door opened", got)
        }

        // doors that open only on approach: never walks through a closed door in 30 minutes, and keeps touring
        do {
            // A doors stub like the real Doors: a door opens only when the walker announces it (onApproach) from
            // within 3 m, takes 1.2 s to open, and closes (at once impassable) 4 s after the last announcement.
            final class Door { var open = 0.0; var last = -Double.infinity }
            var doors: [String: Door] = [:]
            for d in level.doors { doors[d.sector] = Door() }
            func distTo(_ id: String, _ x: Double, _ z: Double) -> Double {
                let poly = level.byId[id]!.poly
                if sectorAt(level, x, z)?.id == id { return 0 }
                var best = Double.infinity
                for i in poly.indices {
                    let a = poly[i], b = poly[(i + 1) % poly.count]
                    let dx = b[0] - a[0], dz = b[1] - a[1]
                    var L = dx * dx + dz * dz
                    if L == 0 { L = 1 }
                    let t = max(0, min(1, ((x - a[0]) * dx + (z - a[1]) * dz) / L))
                    best = min(best, hypot(a[0] + dx * t - x, a[1] + dz * t - z))
                }
                return best
            }
            var time = 0.0, calls = 0, farCalls = 0
            var w: Walker! = nil
            let hooks = WalkerDoors(
                isOpen: { id in doors[id].map { $0.open >= 1 } ?? true },
                onApproach: { id in
                    guard let d = doors[id] else { return }
                    calls += 1
                    if distTo(id, w.x, w.z) > 3 + 1e-6 { farCalls += 1; return }
                    d.last = time
                })
            func tick(_ dt: Double) {
                time += dt
                for d in doors.values {
                    let want = time - d.last < 4
                    d.open = want ? min(1, d.open + dt / 1.2) : 0
                }
            }
            w = makeWalker(7, WalkerOptions(doors: hooks))
            var reached = Set<String>()
            var passed: [String: Int] = [:] // door sector -> times walked through
            var inDoor: String? = nil
            var insideClosed = 0
            for _ in 0..<(30 * 60 * 60) {
                tick(DT)
                w.step(DT, NONE)
                let s = sectorAt(level, w.x, w.z)
                if let s, s.tags.contains("door") {
                    if !hooks.isOpen(s.id) { insideClosed += 1 }
                    inDoor = s.id
                } else if let d = inDoor { passed[d, default: 0] += 1; inDoor = nil }
                if w.state == "pausing", let t = w.target { reached.insert(t.id) }
            }
            let through = passed.values.reduce(0, +)
            equal("steps inside a closed door", insideClosed, 0)
            check("announced a door from more than 3 m away (\(farCalls) of \(calls) calls)", farCalls == 0)
            check("walked through doors \(through) times", through >= 6)
            check("reached \(reached.count) pois", reached.count >= 6)
        }
    }
}
