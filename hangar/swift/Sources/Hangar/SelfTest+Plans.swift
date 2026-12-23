import Foundation

/// The checks of hangar/tests/{rng,level,navgraph,lightplan,wetplan,materialplan,hazeplan,grateplan,propplan}.test.mjs,
/// plus literal values read from the JavaScript modules for seeds 1, 7 and 12345 (so the Swift plans are the
/// web version's plans, number for number).
extension SelfTest {
    private static func r6(_ v: Double) -> Double { (v * 1e6).rounded() / 1e6 }
    private static func has(_ s: Sector, _ t: String) -> Bool { s.tags.contains(t) }

    static func plans() {
        let level = loadTestLevel()
        rngChecks()
        levelChecks(level)
        // The pure planners that the doors' moving `ceil` would disturb all run on a fresh level, as in the tests.
        navChecks(level)
        lightChecks(level)
        wetChecks(level)
        materialChecks(level)
        hazeChecks(level)
        grateChecks(level)
        propChecks(level)
    }

    // MARK: - rng.test.mjs

    private static func rngChecks() {
        section("rng")
        let a = Rng(42), b = Rng(42)
        var same = true
        for _ in 0..<100 where a.next() != b.next() { same = false }
        check("same seed gives the same first 100 values", same)
        let r42 = Rng(42)
        equal("seed 42 #1 as the JavaScript", r42.next(), 0.6011037519201636)
        equal("seed 42 #2", r42.next(), 0.44829055899754167)
        equal("seed 42 #3", r42.next(), 0.8524657934904099)
        equal("fork('props') of seed 5", Rng(5).fork("props").next(), 0.7456847063731402)
        equal("int(1,6) of seed 3", Rng(3).int(1, 6), 5)
        let r7 = Rng(7)
        var inRange = true
        for _ in 0..<10000 { let v = r7.next(); if !(v >= 0 && v < 1) { inRange = false } }
        check("next() stays in [0,1)", inRange)
        let r3 = Rng(3)
        var seen = Set<Int>()
        for _ in 0..<10000 { seen.insert(r3.int(1, 6)) }
        check("int(1,6) is inclusive on both ends", seen == Set(1...6))
        let r9 = Rng(9), arr = ["a", "b", "c"]
        var ok = true
        for _ in 0..<1000 { let v = r9.range(2, 5); if !(v >= 2 && v < 5) || !arr.contains(r9.pick(arr)) { ok = false } }
        check("range and pick stay in bounds", ok)
        func seq(_ r: Rng) -> [Double] { (0..<20).map { _ in r.next() } }
        let p = seq(Rng(5).fork("props")), t = seq(Rng(5).fork("tour"))
        check("forks are distinct", p != t)
        check("forks are reproducible", p == seq(Rng(5).fork("props")))
        let parent = Rng(5); parent.next(); parent.next()
        check("drawing from the parent does not shift a fork", p == seq(parent.fork("props")))
    }

    // MARK: - level.test.mjs

    private static func levelChecks(_ level: Level) {
        section("level")
        func walkable(_ s: Sector) -> Bool { !has(s, "slime") }
        func height(_ s: Sector) -> Double { s.ceil - s.floor }
        let EPS = 1e-9
        equal("sectors", level.sectors.count, 65)
        equal("walls", level.walls.count, 365)
        equal("pois", level.pois.count, 18)
        equal("fixtures", level.fixtures.count, 33)
        for s in level.sectors {
            check("\(s.id): at least 3 points", s.poly.count >= 3)
            check("\(s.id): no repeated point", Set(s.poly.map { "\($0[0]),\($0[1])" }).count == s.poly.count)
            check("\(s.id): CCW", signedArea(s.poly) > 0)
            equal("\(s.id): material tags", s.tagList.filter { $0.hasPrefix("mat:") }.count, 1)
            check("\(s.id): light", s.light >= 0 && s.light <= 255)
            if !has(s, "sky") && walkable(s) { check("\(s.id): headroom", height(s) >= 2.0 - EPS) }
        }
        equal("unique ids", Set(level.sectors.map { $0.id }).count, level.sectors.count)
        check("has walls", !level.walls.isEmpty)
        for w in level.walls {
            check("front \(w.front)", level.byId[w.front] != nil)
            check("back", w.back == nil || level.byId[w.back!] != nil)
            check("kind \(w.kind)", ["solid", "upper", "lower", "window"].contains(w.kind))
            check("solid has no back", (w.kind == "solid") == (w.back == nil))
            check("\(w.front) \(w.kind): top > bottom", w.top > w.bottom)
        }
        // Adjacent sectors share exact vertices.
        var edges: [(id: String, a: D2, b: D2)] = []
        for s in level.sectors { for (i, a) in s.poly.enumerated() { edges.append((s.id, a, s.poly[(i + 1) % s.poly.count])) } }
        func cross(_ o: D2, _ p: D2, _ q: D2) -> Double { (p[0] - o[0]) * (q[1] - o[1]) - (p[1] - o[1]) * (q[0] - o[0]) }
        for i in edges.indices {
            let e = edges[i]
            let len = hypot(e.b[0] - e.a[0], e.b[1] - e.a[1])
            let dir = D2((e.b[0] - e.a[0]) / len, (e.b[1] - e.a[1]) / len)
            for j in (i + 1)..<max(edges.count, i + 1) {
                let f = edges[j]
                if f.id == e.id { continue }
                if abs(cross(e.a, e.b, f.a)) / len > 0.01 || abs(cross(e.a, e.b, f.b)) / len > 0.01 { continue }
                let ta = (f.a[0] - e.a[0]) * dir[0] + (f.a[1] - e.a[1]) * dir[1]
                let tb = (f.b[0] - e.a[0]) * dir[0] + (f.b[1] - e.a[1]) * dir[1]
                let overlap = min(len, max(ta, tb)) - max(0, min(ta, tb))
                if overlap <= 0.01 { continue }
                check("\(e.id) partly overlaps \(f.id)", f.a == e.b && f.b == e.a)
            }
        }
        // Sectors do not overlap.
        let xs = level.sectors.flatMap { $0.poly.map { $0[0] } }, zs = level.sectors.flatMap { $0.poly.map { $0[1] } }
        var overlaps = 0
        var x = xs.min()! + 0.0137
        while x < xs.max()! {
            var z = zs.min()! + 0.0291
            while z < zs.max()! {
                if level.sectors.filter({ insidePoly($0.poly, x, z) }).count > 1 { overlaps += 1 }
                z += 0.37
            }
            x += 0.37
        }
        equal("sectors do not overlap", overlaps, 0)
        equal("exactly one exit", level.sectors.filter { has($0, "exit") }.count, 1)
        for t in ["slime", "sky", "walkway", "door", "lift", "computer", "dark", "corridor", "courtyard", "window"] {
            check("a sector tagged \(t)", level.sectors.contains { has($0, t) })
        }
        check("doors and lifts exist", !level.doors.isEmpty && !level.lifts.isEmpty)
        for d in level.doors {
            let s = level.byId[d.sector]
            check("door \(d.sector)", s != nil && has(s!, "door") && abs(s!.ceil - d.openCeil) < EPS)
        }
        for l in level.lifts {
            let s = level.byId[l.sector]
            check("lift \(l.sector)", s != nil && has(s!, "lift") && l.high > l.low && abs(s!.floor - l.low) < EPS && s!.ceil - l.high >= 2.0 - EPS)
        }
        for s in level.sectors {
            if has(s, "door") { check("\(s.id) in doors", level.doors.contains { $0.sector == s.id }) }
            if has(s, "lift") { check("\(s.id) in lifts", level.lifts.contains { $0.sector == s.id }) }
        }
        let st = sectorAt(level, level.start.x, level.start.z)
        check("start in a walkable sector", st != nil && walkable(st!) && !has(st!, "sky") && level.start.yaw.isFinite)
        check("sectorAt far away is nil", sectorAt(level, 1e5, 1e5) == nil && sectorAt(level, -1e5, 3) == nil)
        check("12-20 pois", level.pois.count >= 12 && level.pois.count <= 20)
        check("4 windows or views", level.pois.filter { $0.kind == "window" || $0.kind == "view" }.count >= 4)
        equal("poi ids unique", Set(level.pois.map { $0.id }).count, level.pois.count)
        for p in level.pois {
            check("poi kind \(p.kind)", ["window", "view", "slime", "room", "console"].contains(p.kind))
            let s = sectorAt(level, p.x, p.z)
            check("poi \(p.id) walkable", s != nil && walkable(s!))
            check("poi \(p.id) look", p.look.x.isFinite && p.look.y.isFinite && p.look.z.isFinite)
        }
        check("at least 12 fixtures", level.fixtures.count >= 12)
        for f in level.fixtures {
            check("fixture kind", ["strip", "lamp", "emergency"].contains(f.kind))
            if let s = sectorAt(level, f.x, f.z) {
                check("fixture height \(f.y) in \(s.id)", f.y > s.floor && (has(s, "sky") || f.y <= s.ceil + EPS))
            } else { check("fixture outside the map", false) }
            if let len = f.len { check("fixture len", len > 0) }
        }
        let indoor = level.sectors.filter { !has($0, "sky") }, corridors = level.sectors.filter { has($0, "corridor") }
        check("squeeze then release", !corridors.isEmpty && indoor.map(height).max()! >= 3 * corridors.map(height).min()!)
        for s in level.sectors where walkable(s) && signedArea(s.poly) > 20 {
            let angled = s.poly.enumerated().contains { i, a in
                let b = s.poly[(i + 1) % s.poly.count]
                let deg = (atan2(abs(b[1] - a[1]), abs(b[0] - a[0])) * 180) / Double.pi
                return min(deg, 90 - deg) > 5
            }
            check("\(s.id) is not a plain box", angled)
        }

        // loadLevel converts Doom units to metres with y up and north as -z.
        let tiny = loadLevel([
            "unit": 0.03,
            "sectors": [
                ["id": "a", "poly": [[0, 0], [0, 100], [100, 100], [100, 0]], "floor": 0, "ceil": 100, "tags": ["mat:steel"], "light": 200],
                ["id": "b", "poly": [[100, 0], [100, 100], [200, 100], [200, 0]], "floor": 20, "ceil": 80, "tags": ["mat:steel", "window"], "light": 200],
            ],
            "doors": [[String: Any]](), "lifts": [[String: Any]](), "start": ["x": 50, "y": 50, "angle": 90],
            "pois": [["id": "p", "x": 50, "y": 50, "look": [150, 50, 40], "kind": "window"]],
            "fixtures": [["kind": "lamp", "x": 50, "y": 60, "z": 90]],
        ])
        let a = tiny.byId["a"]!
        check("reversed to CCW", signedArea(a.poly) > 0)
        close("100 units square = 3 m square", signedArea(a.poly), 9)
        check("y=100 north maps to z=-3", a.poly.contains { abs($0[0] - 3) < EPS && abs($0[1] + 3) < EPS })
        close("ceil", a.ceil, 3)
        check("tiny start", abs(tiny.start.x - 1.5) < EPS && abs(tiny.start.z + 1.5) < EPS && abs(tiny.start.yaw) < EPS)
        check("tiny poi look", r6(tiny.pois[0].look.x) == 4.5 && r6(tiny.pois[0].look.y) == 1.2 && r6(tiny.pois[0].look.z) == -1.5)
        check("tiny fixture", abs(tiny.fixtures[0].y - 2.7) < EPS && abs(tiny.fixtures[0].z + 1.8) < EPS)
        equal("tiny wall kinds", tiny.walls.map { $0.kind }.sorted(), ["lower", "solid", "solid", "solid", "solid", "solid", "solid", "upper", "window"])
        let lower = tiny.walls.first { $0.kind == "lower" }!
        check("tiny lower", lower.front == "a" && lower.back == "b" && abs(lower.bottom) < EPS && abs(lower.top - 0.6) < EPS)
        let upper = tiny.walls.first { $0.kind == "upper" }!
        check("tiny upper", upper.front == "a" && abs(upper.bottom - 2.4) < EPS && abs(upper.top - 3) < EPS)
        let win = tiny.walls.first { $0.kind == "window" }!
        check("tiny window", abs(win.bottom - 0.6) < EPS && abs(win.top - 2.4) < EPS)

        // wallQuads.
        let quads = wallQuads(level)
        check("more than 100 quads", quads.count > 100)
        var checked = 0
        for q in quads {
            let A = q.corners[0], B = q.corners[1], D = q.corners[3]
            let len = hypot(B[0] - A[0], B[2] - A[2])
            let mx = (A[0] + B[0]) / 2, mz = (A[2] + B[2]) / 2
            check("unit horizontal normal", abs(hypot3(q.normal[0], q.normal[1], q.normal[2]) - 1) < 1e-9 && q.normal[1] == 0)
            if len > 0.3 { // very short edges can have the probe land past the neighbouring sector
                check("\(q.sector): normal faces front", sectorAt(level, mx + q.normal[0] * 0.1, mz + q.normal[2] * 0.1)?.id == q.sector)
                checked += 1
            }
            check("u span", abs(abs(q.uv[1][0] - q.uv[0][0]) - len / 2) < 1e-6)
            check("v span", abs(q.uv[3][1] - q.uv[0][1] - (D[1] - A[1]) / 2) < 1e-6)
            check("v is world height / tile", abs(q.uv[0][1] - A[1] / 2) < 1e-6)
        }
        check("checked more than 100 normals", checked > 100)
    }

    // MARK: - navgraph.test.mjs

    private static func navChecks(_ level: Level) {
        section("navgraph")
        let graph = buildNavGraph(level)
        let exitSector = level.sectors.first { has($0, "exit") }!
        let startId = nearestNode(graph, level.start.x, level.start.z)!
        let xs = exitSector.poly.map { $0[0] }, zs = exitSector.poly.map { $0[1] }
        let exitId = nearestNode(graph, (xs.min()! + xs.max()!) / 2, (zs.min()! + zs.max()!) / 2)!
        func kindsOf(_ path: [Int]) -> [NavEdge] { path.dropFirst().enumerated().map { i, id in graph.edges[path[i]]!.first { $0.to == id }! } }

        // As the JavaScript builds it.
        equal("node count", graph.nodes.count, 2361)
        equal("edge count", graph.edges.values.reduce(0) { $0 + $1.count }, 16356)
        equal("total edge cost", r6(graph.nodes.reduce(0.0) { $0 + graph.edges[$1.id]!.reduce(0.0) { $0 + $1.cost } }), 18958.031123)
        equal("start node", startId, 545)
        equal("exit node", exitId, 1930)
        let path = findPath(graph, startId, exitId)
        equal("exit path length", path?.count ?? 0, 123)
        equal("exit path head", Array((path ?? []).prefix(6)), [545, 544, 543, 2184, 515, 2133])
        equal("exit path tail", Array((path ?? []).suffix(3)), [1928, 1929, 1930])
        equal("path lengths to the pois", level.pois.map { findPath(graph, startId, nearestNode(graph, $0.x, $0.z)!)?.count ?? 0 },
              [3, 12, 29, 20, 44, 44, 54, 68, 74, 81, 77, 89, 136, 149, 135, 115, 113, 124])
        equal("clearance at the start", r6(clearanceAt(level, level.start.x, level.start.z)), 1.2)
        equal("clearance at (30, 100)", r6(clearanceAt(level, 30, 100)), 7.842449)

        check("more than 500 nodes", graph.nodes.count > 500)
        check("ids are dense", graph.nodes.enumerated().allSatisfy { $0.offset == $0.element.id })
        var symmetric = true, costs = true, steps = true
        for (a, list) in graph.edges {
            for e in list {
                if !(graph.edges[e.to]?.contains { $0.to == a } ?? false) { symmetric = false }
                if !(e.cost > 0 && e.cost.isFinite) { costs = false }
                let d = abs(graph.nodes[a].floor - graph.nodes[e.to].floor)
                if e.kind != "lift" ? !(d <= 0.72 + 1e-9) : !(d > 0.72) { steps = false }
            }
        }
        check("symmetric edges", symmetric)
        check("positive finite costs", costs)
        check("floor never changes by more than 0.72 m along an edge except on lifts", steps)
        equal("exit node is in the exit sector", sectorAt(level, graph.nodes[exitId].x, graph.nodes[exitId].z)?.id, exitSector.id)
        check("start -> exit", path != nil)
        for p in level.pois {
            // Strict: the node must belong to the poi's own sector.
            let own = sectorAt(level, p.x, p.z)!
            let mine = graph.nodes.filter { $0.sector == own.id || sectorAt(level, $0.x, $0.z)?.id == own.id }
            guard var m = mine.first else { check("\(p.id): sector \(own.id) has nodes", false); continue }
            for n in mine where hypot(n.x - p.x, n.z - p.z) < hypot(m.x - p.x, m.z - p.z) { m = n }
            check("\(p.id): a node nearby", hypot(m.x - p.x, m.z - p.z) < 3)
            check("start -> poi \(p.id)", findPath(graph, startId, m.id) != nil)
        }
        var clean = true
        for n in graph.nodes {
            guard let s = sectorAt(level, n.x, n.z) else { clean = false; continue }
            if has(s, "slime") || has(s, "window") || !(clearanceAt(level, n.x, n.z) >= 0.4 - 1e-6) { clean = false }
        }
        check("no node in slime or a window; every node has clearance >= 0.4", clean)
        let all = graph.edges.values.flatMap { $0 }
        check("door edges", all.contains { $0.kind == "door" })
        check("stairs edges", all.contains { $0.kind == "stairs" })
        equal("one lift, stored both ways", all.filter { $0.kind == "lift" }.count, 2)
        if let path {
            let es = kindsOf(path)
            check("exit only by the lift", es.contains { $0.kind == "lift" })
            check("exit path passes a door", es.contains { $0.kind == "door" })
            check("paths never touch slime or a window", path.allSatisfy { id in
                let s = sectorAt(level, graph.nodes[id].x, graph.nodes[id].z)!
                return !has(s, "slime") && !has(s, "window")
            })
        }
        // findPath returns nil between disconnected rooms.
        func sector(_ id: String, _ poly: [D2]) -> Sector { Sector(id: id, poly: poly, floor: 0, ceil: 3, tags: ["mat:steel"], light: 160) }
        func level2(_ sectors: [Sector]) -> Level {
            Level(unit: 0.03, sectors: sectors, walls: [], doors: [], lifts: [], start: LevelStart(x: 0, z: 0, yaw: 0), pois: [], fixtures: [])
        }
        let g = buildNavGraph(level2([sector("a", [D2(0, 0), D2(6, 0), D2(6, 6), D2(0, 6)]), sector("b", [D2(10, 0), D2(16, 0), D2(16, 6), D2(10, 6)])]))
        let na = nearestNode(g, 3, 3)!, nb = nearestNode(g, 13, 3)!
        check("two rooms, two nodes", na != nb)
        check("no path between separate rooms", findPath(g, na, nb) == nil)
        equal("path to itself", findPath(g, na, na) ?? [], [na])
        let g2 = buildNavGraph(level2([
            sector("a", [D2(0, 0), D2(6, 0), D2(6, 2), D2(6, 4), D2(6, 6), D2(0, 6)]),
            sector("h", [D2(6, 4), D2(6, 2), D2(10, 2), D2(10, 4)]),
            sector("b", [D2(10, 0), D2(16, 0), D2(16, 6), D2(10, 6), D2(10, 4), D2(10, 2)]),
        ]))
        check("rooms joined by a hall connect", findPath(g2, nearestNode(g2, 3, 3)!, nearestNode(g2, 13, 3)!) != nil)
        check("nearestNode on an empty graph", nearestNode(NavGraph(nodes: [], edges: [:]), 0, 0) == nil)
        let top = graph.nodes.first { abs($0.floor - 3.12) < 1e-6 }
        check("a node on the lift", graph.nodes.contains { $0.sector == "exit-lift" })
        check("nearestNode honours floorY", top != nil && nearestNode(graph, top!.x, top!.z, 3.12) == top!.id)
    }

    // MARK: - lightplan.test.mjs

    private static func lightSig(_ plan: [Fixture]) -> String {
        plan.enumerated().compactMap { i, f -> String? in
            if f.dead { return "d\(i)" }
            if let fl = f.flicker { return "f\(i):\(r6(fl.rate)):\(r6(fl.depth)):\(r6(fl.phase))" }
            return nil
        }.joined(separator: " ")
    }

    private static func lightChecks(_ level: Level) {
        section("lightplan")
        let fixtures = annotateFixtures(level)
        func mains(_ plan: [Fixture]) -> [Fixture] { plan.filter { $0.kind != "emergency" } }
        let plan1 = planLights(fixtures, Rng(1).fork("lights"))

        equal("rooms as the JavaScript", fixtures.map { $0.room },
              [12, 12, 12, 12, 12, 12, 12, 0, 0, 0, 19, 11, 22, 22, 22, 22, 22, 25, 27, 28, 28, 28, 28, 42, 50, 56, 56, 56, 56, 56, 62, 62, 62])
        equal("seed 1", lightSig(plan1), "f16:0.219524:0.930239:371.904005 f21:0.309532:0.86715:720.2337 d23")
        equal("seed 7", lightSig(planLights(fixtures, Rng(7).fork("lights"))), "f17:0.230574:0.706529:0.713027 d18 f28:0.328681:0.750672:411.124836")
        equal("seed 12345", lightSig(planLights(fixtures, Rng(12345).fork("lights"))), "f14:0.288062:0.780104:785.259498 f19:0.415654:0.868231:46.127639 d29")

        equal("one annotated fixture each", fixtures.count, level.fixtures.count)
        check("every fixture has a sector and a room", fixtures.allSatisfy { $0.sector != nil && $0.room >= 0 })
        check("fixtures 0..6 are the start room's and kept lit", (0...6).allSatisfy { fixtures[$0].start && fixtures[$0].keepLit })
        check("the computer room is kept lit", fixtures[12].keepLit && fixtures[15].keepLit)
        check("the dim corridors are not", !fixtures[10].keepLit && !fixtures[23].keepLit)
        let rooms = lightRooms(level)
        check("the start room is not the armour room", rooms["start-pit"] != rooms["armor-room"])
        check("the start platform and pit are one room", rooms["start-pit"] == rooms["start-plat"])

        func fractions(_ p: [Fixture]) -> (Double, Double) {
            let m = mains(p)
            return (Double(m.filter { $0.flicker != nil }.count) / Double(m.count), Double(m.filter { $0.dead }.count) / Double(m.count))
        }
        let (flick, dead) = fractions(plan1)
        check("seed 1 flicker fraction \(flick)", flick >= 0.04 && flick <= 0.12)
        check("seed 1 dead fraction \(dead)", dead >= 0.025 && dead <= 0.075)
        check("emergency fixtures never fail", plan1.filter { $0.kind == "emergency" }.allSatisfy { !$0.dead && $0.flicker == nil })
        check("flicker fields sane; a dead light does not flicker", plan1.allSatisfy { f in
            f.flicker.map { $0.rate > 0 && $0.depth > 0 && $0.depth <= 1 && !f.dead } ?? true
        })
        for seed in 0..<60 {
            let p = planLights(fixtures, Rng(seed).fork("lights"))
            let (fl, de) = fractions(p)
            check("seed \(seed) flicker \(fl)", fl >= 0.04 && fl <= 0.12)
            check("seed \(seed) dead \(de)", de >= 0.025 && de <= 0.075)
            let deads = p.filter { $0.dead }
            check("seed \(seed): no dead light in a kept-lit room", deads.allSatisfy { !$0.keepLit && !$0.start })
            check("seed \(seed): the start room never flickers", p.allSatisfy { !$0.start || $0.flicker == nil })
            for i in deads.indices { for j in (i + 1)..<max(deads.count, i + 1) {
                check("seed \(seed): dead lights apart", hypot(deads[i].x - deads[j].x, deads[i].z - deads[j].z) >= DEAD_SPACING)
            } }
        }
        let a = planLights(fixtures, Rng(5).fork("lights")), b = planLights(fixtures, Rng(5).fork("lights"))
        check("reproducible per seed", lightSig(a) == lightSig(b))
        check("differs across seeds", Set((1...8).map { lightSig(planLights(fixtures, Rng($0).fork("lights"))) }).count > 2)
        check("keeps each fixture's fields", a.count == fixtures.count && zip(a, fixtures).allSatisfy { $0.kind == $1.kind && $0.x == $1.x && $0.y == $1.y })
        check("the planner does not mutate its input", fixtures.allSatisfy { !$0.dead && $0.flicker == nil })

        let cam = D3(31.7, 1.7, 106)
        for n in [0, 1, 2, 4, 40] {
            let idx = pickShadowCasters(plan1, cam, n)
            check("at most \(n) casters", idx.count <= n)
            let d = idx.map { hypot3(plan1[$0].x - cam.x, plan1[$0].y - cam.y, plan1[$0].z - cam.z) }
            check("nearest first", zip(d, d.dropFirst()).allSatisfy { $1 >= $0 })
            check("only live lamps", idx.allSatisfy { plan1[$0].kind == "lamp" && !plan1[$0].dead })
        }
        equal("every live lamp", pickShadowCasters(plan1, cam, 40).count, plan1.filter { $0.kind == "lamp" && !$0.dead }.count)
        equal("the four start-room lamps", pickShadowCasters(plan1, cam, 4), [6, 5, 4, 3])
        equal("with a view direction", pickShadowCasters(plan1, cam, 6, D3(1, 0, 0)), [6, 5, 4, 3, 16, 8])
        let withDead = plan1.enumerated().map { i, f -> Fixture in let o = f.copy(); if i == 5 { o.dead = true }; return o }
        check("a dead lamp is skipped", !pickShadowCasters(withDead, D3(28.1, 3, 102.4), 4).contains(5))
        var lights = [Fixture(kind: "lamp", x: 0, y: 3, z: 4), Fixture(kind: "lamp", x: 0, y: 3, z: -4), Fixture(kind: "strip", x: 0, y: 3, z: -1)]
        equal("lamps in front win", pickShadowCasters(lights, D3(0, 1.7, 0), 1, D3(0, 0, -1)), [1])
        lights.append(Fixture(kind: "lamp", x: 0, y: 3, z: -30))
        equal("a lamp just behind still beats a far one in front", pickShadowCasters(lights, D3(0, 1.7, 0), 3, D3(0, 0, -1)), [1, 0, 3])
        let pts = [Probe(x: 5, y: 0, z: 0, room: 0), Probe(x: 1, y: 0, z: 0, room: 0), Probe(x: 3, y: 0, z: 0, room: 0), Probe(x: 2, y: 0, z: 0, room: 1)]
        equal("pickNearest", pickNearest(pts, D3(0, 0, 0), 2, keep: { p, _ in p.room == 0 }), [1, 2])

        let slots = [LightSlot(), LightSlot()]
        updateSlots(slots, [7, 9], 0.1, 0.5)
        equal("slots take both ids", slots.compactMap { $0.id }.sorted(), [7, 9])
        check("fades, does not pop", slots.allSatisfy { $0.w > 0 && $0.w < 1 })
        for _ in 0..<10 { updateSlots(slots, [7, 9], 0.1, 0.5) }
        check("fully faded in", slots.allSatisfy { $0.w == 1 })
        updateSlots(slots, [7, 4], 0.1, 0.5)
        let s9 = slots.first { $0.id == 9 }
        check("9 fades out first", s9 != nil && s9!.w < 1 && s9!.w > 0 && !slots.contains { $0.id == 4 })
        for _ in 0..<10 { updateSlots(slots, [7, 4], 0.1, 0.5) }
        equal("then 4 takes its slot", slots.compactMap { $0.id }.sorted(), [4, 7])
        let few = [LightSlot()]
        updateSlots(few, [3, 2, 1], 0.1, 0.5)
        equal("the nearer id wins", few[0].id, 3)
        updateSlots(slots, [7, 7, 4], 0.1, 0.5)
        equal("no duplicates", Set(slots.map { $0.id }).count, slots.count)
        let z = [LightSlot()]
        updateSlots(z, [1], 0, 0.5)
        check("dt = 0 assigns at weight 0", z[0].id == 1 && z[0].w == 0)

        equal("no flicker", flickerAt(nil, 3.2), 1)
        let fl = Flicker(rate: 0.4, depth: 0.8, phase: 0.37)
        var lo = 1.0, dips = 0, prev = 1.0, on = 0, sum = 0.0, bounded = true
        var t = 0.0
        while t < 120 {
            let v = flickerAt(fl, t)
            if v != flickerAt(fl, t) || !(v.isFinite && v >= 1 - fl.depth - 1e-9 && v <= 1 + 1e-9) { bounded = false }
            lo = min(lo, v)
            if prev >= 0.99 && v < 0.99 { dips += 1 }
            if v > 0.99 { on += 1 }
            prev = v; sum += v
            t += 1.0 / 60
        }
        check("flicker deterministic and in [1 - depth, 1]", bounded)
        check("flicker dips", lo < 0.5 && dips >= 5)
        check("mostly on", Double(on) / (120 * 60) > 0.6)
        equal("flicker sum over two minutes, as the JavaScript", r6(sum), 6791)

        let em = emergencyPoints(plan1)
        equal("emergency points", em.count, 25)
        equal("emergency points sum", r6(em.reduce(0.0) { $0 + $1.x + $1.y + $1.z }), 4157.129501)
        check("every emergency fixture", plan1.filter { $0.kind == "emergency" }.allSatisfy { f in em.contains { $0.x == f.x && $0.z == f.z && $0.source == "fixture" } })
        check("every lit room has red light", Set(plan1.filter { $0.kind != "emergency" }.map { $0.room }).allSatisfy { r in em.contains { $0.room == r } })
        let beacons = em.filter { $0.source == "beacon" }
        var apart = true
        for i in beacons.indices { for j in (i + 1)..<max(beacons.count, i + 1) where hypot(beacons[i].x - beacons[j].x, beacons[i].z - beacons[j].z) < 4 { apart = false } }
        check("beacons do not crowd each other", apart)
    }

    // MARK: - wetplan.test.mjs

    private static func wetChecks(_ level: Level) {
        section("wetplan")
        let fixtures = planLights(annotateFixtures(level), Rng(1).fork("lights"))
        let pp = planProbes(level)
        let rooms = lightRooms(level)
        equal("probes", pp.probes.count, 18)
        equal("probes sum", r6(pp.probes.reduce(0.0) { $0 + $1.x + $1.y + $1.z }), 2989.5)
        equal("probe of each sector", level.sectors.map { pp.bySector[$0.id] ?? -1 },
              [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 2, 2, 2, 2, 2, 2, 3, 4, 4, 5, 5, 5, 6, 7, 8, 9, 9, 9, 9, 9, 9, 9, 9, 9, 10, 10, 10, 10, 10, 11, 11, 11, 11, 11,
               12, 12, 13, 14, 13, 13, 13, 13, 11, 15, 15, 15, 15, 15, 16, 16, 16, 17])
        for p in pp.probes {
            let s = sectorAt(level, p.x, p.z)
            check("probe at \(p.x),\(p.z) stands in its room", s != nil && rooms[s!.id] == p.room && p.y > s!.floor + 0.5 && p.y < s!.ceil)
        }

        func sig(_ w: [WetPatch]) -> [Double] { w.flatMap { [$0.x, $0.y, $0.z, $0.r, $0.stretch, $0.rot, $0.roughness, Double($0.shape)] } }
        for (seed, n, sum, shape) in [(1, 61, 10073.165557, 1_282_349_492), (7, 50, 8475.390421, 941_178_748), (12345, 52, 8539.144176, 1_831_595_624)] {
            let w = planWetPatches(level, planLights(annotateFixtures(level), Rng(seed).fork("lights")), Rng(seed).fork("wet"))
            equal("seed \(seed) wet patches", w.count, n)
            equal("seed \(seed) wet sum", r6(w.reduce(0.0) { $0 + $1.x + $1.z + $1.r + $1.rot + $1.roughness }), sum)
            equal("seed \(seed) first shape", w.first?.shape ?? 0, shape)
            equal("seed \(seed) last sector", w.last?.sector ?? "", "exit-room")
        }
        let a = planWetPatches(level, fixtures, Rng(7).fork("wet"))
        check("wet patches seeded", sig(a) == sig(planWetPatches(level, fixtures, Rng(7).fork("wet"))))
        check("wet patches differ by seed", sig(a) != sig(planWetPatches(level, fixtures, Rng(8).fork("wet"))))
        var per: [Int: Int] = [:]
        for (i, p) in a.enumerated() {
            let s = level.byId[p.sector]!
            check("patch inside its sector", edgeDistance(s.poly, p.x, p.z) >= p.r * p.stretch && sectorAt(level, p.x, p.z)?.id == p.sector)
            check("patch on dry floor", !has(s, "slime") && !has(s, "walkway") && !has(s, "sky"))
            check("patch roughness", p.roughness >= 0.05 && p.roughness <= 0.15)
            per[rooms[p.sector]!, default: 0] += 1
            for (j, q) in a.enumerated() where j != i { check("patches apart", hypot(p.x - q.x, p.z - q.z) > p.r + q.r) }
        }
        check("at least 8 rooms have wet patches", per.count >= 8)
        check("2 to 5 per room", per.values.allSatisfy { $0 >= 2 && $0 <= 5 })

        let pts = slimeLightPoints(level)
        let under = slimeUnder(level)
        equal("slime lights", pts.count, 21)
        equal("slime lights sum", r6(pts.reduce(0.0) { $0 + $1.x + $1.y + $1.z + $1.clear + $1.power }), 3022.56851)
        equal("slime under the walkway", ["zz-landing", "zz-leg-1", "zz-leg-2", "zz-leg-3", "zz-leg-4"].map { r6(under[$0] ?? 0) }, [-1.59, -1.59, -1.59, -1.59, -1.59])
        equal("walkway sectors over slime", under.count, 5)
        let pool = level.sectors.filter { has($0, "slime") || under[$0.id] != nil }
        let area = pool.reduce(0.0) { $0 + polyArea($1.poly) }
        check("about one light per 6 m square of pool", Double(pts.count) >= area / 36 * 0.75 && Double(pts.count) <= area / 36 * 1.5)
        for s in level.sectors where has(s, "slime") {
            let y = s.floor - SLIME_DROP + SLIME_LIGHT_HEIGHT
            check("the pool at \(s.id) has a glow light", pts.contains { abs($0.y - y) < 1e-6 })
        }
        check("a glow light under the walkway", pts.contains { under[$0.sector] != nil })
        check("glow lights sit low under the deck", pts.filter { under[$0.sector] != nil }.allSatisfy { level.byId[$0.sector]!.floor - $0.y >= 0.8 })
        check("glow lights clear of the rim and in the pool", pts.allSatisfy { p in
            p.clear >= SLIME_LIGHT_MIN_CLEAR && pool.contains { $0.id == p.sector && insidePoly($0.poly, p.x, p.z) }
        })
        let sk = slimeSkirts(level)
        equal("skirts", sk.count, 49)
        equal("skirts sum", r6(sk.reduce(0.0) { $0 + $1.corners[0][0] + $1.corners[0][1] + $1.corners[2][2] + $1.uv[2][0] }), 6663.700069)

        var eligible: Int? = nil
        for seed in 1...100 {
            let f = planLights(annotateFixtures(level), Rng(seed).fork("lights"))
            var per: [Int: Int] = [:]
            for p in planWetPatches(level, f, Rng(seed).fork("wet")) { per[rooms[p.sector]!, default: 0] += 1 }
            if eligible == nil { eligible = per.count }
            check("seed \(seed): every dry room has a wet patch", per.count == eligible)
            check("seed \(seed): at least 2 per room", per.values.allSatisfy { $0 >= 2 })
        }
    }

    // MARK: - materialplan.test.mjs

    private static func materialChecks(_ level: Level) {
        section("materialplan")
        func plan(_ seed: Int) -> [String: SurfaceMaterials] { planMaterials(level, Rng(seed).fork("materials")) }
        func hash(_ m: [String: SurfaceMaterials]) -> Int {
            var h = 0
            for s in level.sectors { let p = m[s.id]!; for c in (p.floor + p.wall + p.ceil).utf16 { h = (h * 31 + Int(c)) % 1_000_000_007 } }
            return h
        }
        func uvSum(_ seed: Int) -> Double {
            let uv = planUvJitter(level, Rng(seed).fork("uvs"))
            var su = 0.0
            for s in level.sectors { let j = uv[s.id]!; su += Double(j.floor.rot) + j.floor.du + j.wall.dv + Double(j.ceil.rot) * 2 + j.ceil.du }
            return r6(su)
        }
        for (seed, h, uv) in [(1, 841_737_004, 389.580316), (7, 39_925_152, 381.876021), (12345, 649_443_174, 416.628303)] {
            equal("seed \(seed) plan as the JavaScript", hash(plan(seed)), h)
            equal("seed \(seed) uv jitter as the JavaScript", uvSum(seed), uv)
        }
        equal("seed 1, second sector", plan(1)[level.sectors[1].id], SurfaceMaterials(floor: "concrete", wall: "concrete-painted", ceil: "concrete-painted"))
        equal("seed 12345, seventh sector", plan(12345)[level.sectors[6].id], SurfaceMaterials(floor: "concrete-cracked", wall: "panel-brown", ceil: "panel-brown"))

        // Every planned variant has a manifest material (walkway floors are Grate.swift's geometry).
        let manifestURL = levelURL().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("assets/manifest.json")
        if let data = try? Data(contentsOf: manifestURL), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let materials = json["materials"] as? [String: Any] {
            for seed in 0..<50 {
                for (id, p) in plan(seed) {
                    for v in has(level.byId[id]!, "walkway") ? [p.wall, p.ceil] : [p.floor, p.wall, p.ceil] { check("\(id): mat:\(v) in the manifest", materials["mat:\(v)"] != nil) }
                }
            }
            for (name, fam) in VARIANTS {
                for (surface, list) in [("floor", fam.floor), ("wall", fam.wall), ("ceil", fam.ceil)] {
                    if name == "grate" && surface == "floor" { continue }
                    for (v, _) in list { check("mat:\(v) in the manifest", materials["mat:\(v)"] != nil) }
                }
            }
        } else {
            print("selftest: no manifest beside the level file; skipping the manifest checks")
        }
        check("deterministic per seed", plan(7) == plan(7))
        check("differs across seeds", Set((1...6).map { hash(plan($0)) }).count > 1)
        let rooms = sectorRooms(level)
        let tunnel = ["tun-step-1", "tun-step-2", "tun-step-3", "tun-step-4", "tunnel-diag", "tunnel-bend", "tunnel-sq"]
        equal("the tunnel is one room", Set(tunnel.map { rooms[$0]! }).count, 1)
        for seed in 0..<20 {
            let p = plan(seed)
            equal("seed \(seed): the tunnel steps share one floor", Set(tunnel.map { p[$0]!.floor }).count, 1)
            var uniform = true
            for s in level.sectors where !has(s, "door") {
                for t in level.sectors where rooms[s.id] == rooms[t.id] && !has(t, "door") && p[s.id] != p[t.id] { uniform = false }
            }
            check("seed \(seed): a room is uniform", uniform)
        }
        var famOfRoom: [Int: String] = [:]
        for s in level.sectors {
            let r = rooms[s.id]!
            if let f = famOfRoom[r] { check("rooms never join across families", f == familyOf(s)) } else { famOfRoom[r] = familyOf(s) }
        }
        let p3 = plan(3)
        for s in level.sectors {
            if familyOf(s) == "regolith" { check("regolith keeps its tag", p3[s.id] == SurfaceMaterials(floor: "regolith", wall: "regolith", ceil: "regolith")) }
            if familyOf(s) == "grate" { check("grate floor", p3[s.id]!.floor == "grate") }
        }
        var seen = Set<String>()
        for seed in 0..<40 { for p in plan(seed).values { seen.formUnion([p.floor, p.wall, p.ceil]) } }
        for v in ["concrete", "concrete-cracked", "concrete-stained", "concrete-painted", "steel", "steel-brushed"] { check("variant \(v) appears", seen.contains(v)) }

        let a = planUvJitter(level, Rng(5).fork("uvs"))
        check("uv jitter deterministic", a == planUvJitter(level, Rng(5).fork("uvs")))
        var rots = Set<Int>()
        for s in level.sectors {
            let j = a[s.id]!
            check("walls never rotated", j.wall.rot == 0)
            for k in [j.floor, j.wall, j.ceil] { check("jitter in range", k.du >= 0 && k.du < 1 && k.dv >= 0 && k.dv < 1 && (0...3).contains(k.rot)) }
            rots.insert(j.floor.rot)
            for t in level.sectors where rooms[t.id] == rooms[s.id] { check("one jitter per room", a[t.id] == j) }
        }
        check("floors at different quarter turns", rots.count > 1)
        equal("jitterUv quarter turn", jitterUv(1, 0, UvJitter(rot: 1, du: 0, dv: 0)), D2(0, 1))
        equal("jitterUv half turn", jitterUv(1, 2, UvJitter(rot: 2, du: 0.5, dv: 0.25)), D2(-0.5, -1.75))
        equal("jitterUv offset", jitterUv(1, 2, UvJitter(rot: 0, du: 0.5, dv: 0.25)), D2(1.5, 2.25))
    }

    // MARK: - hazeplan.test.mjs

    private static func hazeChecks(_ level: Level) {
        section("hazeplan")
        let map = planHaze(level)
        func at(_ x: Double, _ z: Double) -> (Float, Float) {
            let i = Int(((x - map.minX) / HAZE.cell).rounded(.down)), j = Int(((z - map.minZ) / HAZE.cell).rounded(.down))
            return (map.data[(j * map.w + i) * 2], map.data[(j * map.w + i) * 2 + 1])
        }
        func mk(_ floor: Double, _ ceil: Double, _ tags: [String] = []) -> Sector { Sector(id: "", poly: [], floor: floor, ceil: ceil, tags: tags, light: 160) }
        equal("tallness under 2.4 m", tallness(mk(0, 2.4)), 0)
        equal("tallness at 4 m", tallness(mk(0, 4)), 0)
        check("tallness at 5.5 m", tallness(mk(0, 5.5)) > 0 && tallness(mk(0, 5.5)) < 1)
        equal("tallness at 10 m", tallness(mk(0, 10)), 1)
        equal("tallness outside", tallness(mk(0, 12, ["sky", "courtyard"])), 0)
        equal("tallness of nothing", tallness(nil), 0)

        equal("haze map width", map.w, 234)
        equal("haze map height", map.h, 174)
        equal("haze map minX", r6(map.minX), -17.84)
        equal("haze map minZ", r6(map.minZ), 66.88)
        // The JavaScript sums its Float32Array in doubles.
        equal("haze map sum", r6(map.data.reduce(0.0) { $0 + Double($1) }), -2883.350868)

        var checked = 0, clear = true
        for j in stride(from: 0, to: map.h, by: 2) {
            for i in stride(from: 0, to: map.w, by: 2) {
                let x = map.minX + (Double(i) + 0.5) * HAZE.cell, z = map.minZ + (Double(j) + 0.5) * HAZE.cell
                guard let s = sectorAt(level, x, z), has(s, "corridor") else { continue }
                if at(x, z).0 != 0 { clear = false }
                checked += 1
            }
        }
        check("corridors are clear", clear && checked > 50)
        for id in ["zz-landing", "comp-main"] {
            let s = level.byId[id]!
            let n = Double(s.poly.count)
            let x = s.poly.reduce(0.0) { $0 + $1[0] } / n, z = s.poly.reduce(0.0) { $0 + $1[1] } / n
            check("\(id) holds haze", sectorAt(level, x, z)?.id == id && at(x, z).0 > 0.9 && abs(Double(at(x, z).1) - s.floor) < 1e-6)
        }
        check("covers the level", map.w > 100 && map.h > 100 && map.w * map.h * 2 == map.data.count)
        check("first row is margin", (0..<map.w).allSatisfy { map.data[$0 * 2] == 0 })
        check("all finite", map.data.allSatisfy { $0.isFinite })
    }

    // MARK: - grateplan.test.mjs (its last test, the walker keeping clear of the railings, is with the walker's checks)

    private static func grateChecks(_ level: Level) {
        section("grateplan")
        let plan = walkwayPlan(level)
        equal("walkway sectors", plan.sectors.count, 5)
        equal("rails", plan.rails.count, 2)
        equal("beams", plan.beams.count, 17)
        equal("supports", plan.supports.count, 19)
        equal("rail points", plan.rails.map { $0.points.count }, [6, 6])
        equal("rails sum", r6(plan.rails.reduce(0.0) { $0 + $1.points.reduce(0.0) { $0 + $1[0] + $1[1] } }), 2213.156176)
        equal("supports sum", r6(plan.supports.reduce(0.0) { $0 + $1.x + $1.z + $1.bottom }), 3452.992732)
        equal("bars per sector", plan.sectors.map { barSegments($0.poly, $0.dir, GRATE.pitch, 0.003).count }, [206, 87, 146, 131, 82])
        equal("edge kinds", plan.sectors.map { $0.edges.map { String($0.kind.prefix(1)) }.joined() }, ["odwod", "dodo", "dodo", "dodo", "dodo"])

        equal("every walkway sector", plan.sectors.count, level.sectors.filter { has($0, "walkway") }.count)
        for s in plan.sectors {
            close("\(s.id) unit dir", hypot(s.dir[0], s.dir[1]), 1)
            check("\(s.id) has a drop edge", s.edges.contains { $0.kind == "drop" })
            check("\(s.id) drops to slime", s.edges.filter { $0.kind == "drop" }.allSatisfy { $0.below != nil && has(level.byId[$0.below!]!, "slime") })
        }
        check("the landing has an opening", plan.sectors.first { $0.id == "zz-landing" }?.edges.contains { $0.kind == "open" } ?? false)
        for r in plan.rails {
            check("rail has at least 5 points", r.points.count >= 5)
            check("rail on the walkway", r.points.allSatisfy { sectorAt(level, $0[0], $0[1]).map { has($0, "walkway") } ?? false })
            let posts = postPoints(r.points)
            check("posts at most 1.5 m apart", zip(posts, posts.dropFirst()).allSatisfy { hypot($1[0] - $0[0], $1[1] - $0[1]) <= RAIL.spacing + 1e-9 })
        }
        check("at least 8 columns", plan.supports.count >= 8)
        check("columns reach below the slime and sit under the walkway", plan.supports.allSatisfy { $0.bottom < -1.44 - 0.15 - 0.2 && $0.top < -0.48 })
        let bars = barSegments([D2(0, 0), D2(2, 0), D2(2, 1), D2(0, 1)], D2(1, 0), 0.035, 0.003)
        equal("bars across a 1 m square", bars.count, Int((1 / 0.035).rounded()))
        check("bars inside the outline", bars.allSatisfy { b in
            b[0] > 0 && b[2] < 2 && b[1] > 0 && b[1] < 1 && abs(b[3] - b[1]) < 1e-9 && abs(b[2] - b[0] - (2 - 0.006)) < 1e-9
        })
        for s in plan.sectors {
            let b = barSegments(s.poly, s.dir, GRATE.pitch, 0.003)
            check("\(s.id) has more than 50 bars", b.count > 50)
            check("\(s.id) bars inside it", b.allSatisfy { sectorAt(level, ($0[0] + $0[2]) / 2, ($0[1] + $0[3]) / 2)?.id == s.id })
        }
        let o = offsetPolyline([D2(0, 0), D2(1, 0), D2(2, 0)], [D2(0, 1), D2(0, 1)], 0.05)
        check("a straight run moves by d", o.allSatisfy { abs($0[1] - 0.05) < 1e-9 })
        let c = offsetPolyline([D2(0, 0), D2(1, 0), D2(0, 0.05)], [D2(0, 1), D2(-0.05, -1)], 0.05)
        check("a sharp corner is capped", hypot(c[1][0] - 1, c[1][1]) <= 0.15 + 1e-9)
    }

    // MARK: - propplan.test.mjs

    private static func propChecks(_ level: Level) {
        section("propplan")
        let frames = doorFrames(level)
        equal("one frame per door", frames.count, level.doors.count)
        equal("frames as the JavaScript", frames.map { f in "\(f.sector):\(r6(f.width)):\(r6(f.depth)):\(f.sides.map { $0.room ?? "null" }.joined(separator: "|"))" }, [
            "door-yard:2.88:0.72:start-main|yard-west", "door-comp:3.0:1.2:cor-n2|comp-main", "door-tunnel:3.24:0.96:tun-step-1|cor-s",
            "door-dark:3.24:1.2:cor-s|dark-neck", "door-exit:3.48:1.2:exit-lift|exit-room",
        ])
        for f in frames {
            check("\(f.sector): headroom under the lintel", f.height - LINTEL >= 2.0)
            check("\(f.sector): between the jambs", f.width - 2 * JAMB >= 2.4)
            check("\(f.sector): centre in the door", sectorAt(level, f.c[0], f.c[1])?.id == f.sector)
            check("\(f.sector): a room each side", f.sides.allSatisfy { $0.room != nil })
        }
        let sw = planSwitches(level)
        equal("switches as the JavaScript", sw.map { "\($0.id)@\(r6($0.x)),\(r6($0.z)),\(r6($0.nx) + 0),\(r6($0.nz) + 0)" }, [
            "switch-start-main@39.36,102.99,-1.0,0.0", "switch-comp-main@45.06,78.24,0.0,1.0", "switch-exit-room@84.81,136.32,0.0,1.0",
        ])
        check("at least 3 switches", sw.count >= 3)
        check("the computer room has a switch", sw.contains { $0.room == "comp-main" })
        for s in sw {
            check("\(s.id) faces its room", sectorAt(level, s.x + s.nx * 0.05, s.z + s.nz * 0.05)?.id == s.room)
            check("\(s.id) is on a wall", sectorAt(level, s.x - s.nx * 0.05, s.z - s.nz * 0.05)?.id != s.room)
        }
        let co = planConsoles(level, sw)
        equal("consoles", co.count, 16)
        equal("consoles sum", r6(co.reduce(0.0) { $0 + $1.x + $1.z + $1.yaw }), 2145.529556)
        equal("first console's wall", co.first?.wall ?? "", "comp-main:46.0800,70.3200")
        equal("last console's wall", co.last?.wall ?? "", "comp-core:70.3200,79.6800")
        check("consoles shallower than the walker's clearance", CONSOLE_DEPTH < 0.35 - 0.05)
        for c in co {
            check("\(c.id) in a computer room", has(level.byId[c.sector]!, "computer") && sectorAt(level, c.x + c.nx * 0.12, c.z + c.nz * 0.12)?.id == c.sector)
        }
        var apart = true
        for i in co.indices { for j in (i + 1)..<max(co.count, i + 1) where !(hypot(co[i].x - co[j].x, co[i].z - co[j].z) > 0.9) { apart = false } }
        check("consoles do not overlap", apart)
    }
}
