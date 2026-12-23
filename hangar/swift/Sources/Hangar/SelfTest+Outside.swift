import Foundation

/// The checks of hangar/tests/phobos.test.mjs and scatter.test.mjs.
extension SelfTest {
    static func outside() {
        let level = loadTestLevel()
        phobosChecks(level)
        scatterChecks(level)
    }

    /// ground.bin / stars.bin: beside the level file (the repository's data folder, or the app's Resources).
    private static func dataFile(_ name: String) -> Data? {
        try? Data(contentsOf: levelURL().deletingLastPathComponent().appendingPathComponent(name))
    }

    private static func phobosChecks(_ level: Level) {
        section("phobos")
        let DEG = Double.pi / 180
        let edges = openEdges(level)
        let mars = marsDirection(level, edges)
        let terrain = makeTerrain(level, Rng(1).fork("terrain"), mars.flat)

        // Phobos numbers: Mars 42° across, horizon ~190 m from eye height, 183 m drop at 2 km
        check("Mars's diameter", abs(marsAngularDiameter() - 42.4) < 0.1)
        check("horizon distance", abs(horizonDistance(1.7) - 193) < 2)
        check("curvature drop at 2 km", abs(curvatureDrop(2000) - 183.3) < 0.5)
        equal("no drop at the centre", curvatureDrop(0), 0)

        // Mars hangs 25° up toward the courtyard side the windows look at (south here)
        do {
            let d = mars.dir
            close("Mars's direction is a unit vector", hypot3(d[0], d[1], d[2]), 1)
            close("Mars's elevation", asin(d[1]) / DEG, MARS_ELEVATION)
            check("Mars faces the courtyard's open (south, +z) side, got \(mars.flat)", d[2] > 0.9)
            // The computer-room window's poi looks within 15° of Mars's azimuth.
            let p = level.pois.first { $0.id == "comp-window" }!
            let look = atan2(p.look[2] - p.z, p.look[0] - p.x), az = atan2(mars.flat[1], mars.flat[0])
            check("comp-window looks at Mars", abs(look - az) < 15 * DEG)
        }

        // the sun is 30° up and 100° of azimuth from Mars, either side
        for side in [1.0, -1.0] {
            let s = sunDirection(mars.flat, side)
            close("the sun's elevation", asin(s[1]) / DEG, SUN_ELEVATION)
            let a = atan2(s[2], s[0]) - atan2(mars.flat[1], mars.flat[0])
            let d = abs((a / DEG + 540).truncatingRemainder(dividingBy: 360) - 180)
            close("the sun's azimuth from Mars", d, 100, 1e-6)
        }

        // exterior sectors lose their edge-of-the-world walls; courtyards get parapets; walls in front of buildings stay
        for w in edges.dropped { equal("dropped wall of \(w.front)", sectorClass(level.byId[w.front]!), "exterior") }
        for w in edges.parapets { equal("parapet of \(w.front)", sectorClass(level.byId[w.front]!), "courtyard") }
        check("the ground below the exit window opens up", edges.dropped.contains { $0.front == "exit-view" })
        check("the courtyard opens to the south", edges.parapets.contains { $0.front == "yard-west" })
        // The exit window's flanking walls stand in front of the exit room: they stay.
        check("exit-view's flanking walls stay", edges.backed.contains { $0.w.front == "exit-view" })
        for (w, b) in edges.backed { check("a backed wall's building is another sector", b.id != w.front) }

        // the shell: parapets PARAPET tall, façades face out, every interior sector roofed above its ceiling
        do {
            let shell = planShell(level, edges)
            for q in shell.inner { check("inner quad has height", q.corners[2][1] - q.corners[1][1] > 0) }
            for q in shell.inner where edges.parapets.contains(where: { $0.front == q.sector && $0.a[0] == q.corners[0][0] && $0.a[1] == q.corners[0][2] }) {
                close("parapet height", q.corners[2][1] - q.corners[1][1], PARAPET)
            }
            for r in shell.roofs { check("roof of \(r.sector) above its ceiling", r.y > level.byId[r.sector]!.ceil) }
            // A façade's normal points away from its sector: a point 0.5 m along it is outside the sector.
            for q in shell.quads {
                if q.normal[1] != 0 || q.corners[0][1] > -7 { continue } // façades and parapet outer faces start below ground
                let mx = (q.corners[0][0] + q.corners[1][0]) / 2, mz = (q.corners[0][2] + q.corners[1][2]) / 2
                check("\(q.sector) façade faces out", !insidePoly(level.byId[q.sector]!.poly, mx + q.normal[0] * 0.5, mz + q.normal[2] * 0.5))
            }
        }

        // terrain: exactly the floor inside an exterior sector, continuous at its edge, finite out to 2 km
        do {
            let ev = level.byId["exit-view"]!
            var cx = 0.0, cz = 0.0
            for p in ev.poly { cx += p[0] / Double(ev.poly.count); cz += p[1] / Double(ev.poly.count) }
            equal("exit-view's ground is its floor", terrain.height(cx, cz), ev.floor)
            // Step across the far edge in 5 cm steps: no jump bigger than a few cm.
            let south = ev.poly.filter { $0[1] > 150 }
            let a = south[0], b = south[1]
            let mx = (a[0] + b[0]) / 2, mz = a[1]
            var prev = terrain.height(mx, mz - 1)
            var z = mz - 1
            while z < mz + 1 { let h = terrain.height(mx, z); check("continuous across exit-view's edge", abs(h - prev) < 0.05); prev = h; z += 0.05 }
            for k in 0..<64 {
                let r = TERRAIN_REACH * Double(k + 1) / 64, t = Double(k) * 2.4
                check("finite terrain", terrain.height(terrain.center[0] + cos(t) * r, terrain.center[1] + sin(t) * r).isFinite)
            }
        }

        func ringAndEdge(_ T: Terrain, _ what: String) {
            let cx = T.center[0], cz = T.center[1]
            // Averaged round a ring, the far ground sits near the sphere (relief is zero-mean apart from craters).
            func ring(_ r: Double) -> Double { var s = 0.0; for k in 0..<360 { s += T.height(cx + cos(Double(k) * DEG) * r, cz + sin(Double(k) * DEG) * r) }; return s / 360 }
            check("\(what): ring at 1.99 km: \(ring(1990))", ring(1990) < -150 && ring(1990) > -215)
            if T.ground == nil { check("\(what): ring at 400 m: \(ring(400))", ring(400) < -2 && ring(400) > -20) }
            // Nothing at the mesh edge rises above the line of sight from a 2 m eye at the base (it would show a cut).
            for k in 0..<720 {
                let t = Double(k) * 0.5 * DEG, r = TERRAIN_REACH
                let h = T.height(cx + cos(t) * r, cz + sin(t) * r)
                let e = r - horizonDistance(2)
                let sight = 2 - e * e / (2 * 11000) - curvatureDrop(horizonDistance(2))
                check("\(what): edge pokes above the horizon at \(Double(k) / 2)°: \(h) vs \(sight)", h < sight + 1)
            }
        }
        // terrain: the ground drops away with the sphere, and far ridges taper to nothing before the edge
        ringAndEdge(terrain, "terrain")

        // boulders sit in the ground, off the base, and near ones are inside the shadow box
        do {
            let b = terrain.bounds
            let box = PlanBounds(x0: b.x0 - 15, z0: b.z0 - 15, x1: b.x1 + 15, z1: b.z1 + 15)
            let rocks = scatterBoulders(terrain, Rng(1).fork("boulders"), box)
            check("more than 200 boulders", rocks.count > 200)
            for r in rocks {
                check("sunk a fifth of its size", abs(r.y - (terrain.height(r.x, r.z) - r.size * 0.2)) < 1e-9)
                check("not on the base", !terrain.inFootprint(r.x, r.z))
                let inBox = r.x >= box.x0 && r.x <= box.x1 && r.z >= box.z0 && r.z <= box.z1
                equal("near means in the box", r.near, inBox)
                equal("far rocks are the stand-in", r.model == "lo", !r.near)
            }
        }

        // the plan is deterministic per seed
        do {
            let t2 = makeTerrain(level, Rng(1).fork("terrain"), mars.flat)
            for (x, z) in [(0.0, 300.0), (500, -200), (-800, 900)] { equal("same seed, same ground", t2.height(x, z), terrain.height(x, z)) }
            let t3 = makeTerrain(level, Rng(2).fork("terrain"), mars.flat)
            check("another seed, another ground", t3.height(500, -200) != terrain.height(500, -200))
        }

        // the courtyard views look up at Mars (Ruling R21)
        do {
            let az = atan2(mars.flat[1], mars.flat[0])
            for id in ["yard-sky", "yard-pool", "yard-platform"] {
                let p = level.pois.first { $0.id == id }!
                let a = atan2(p.look[2] - p.z, p.look[0] - p.x)
                let d = abs(((a - az) / DEG + 540).truncatingRemainder(dividingBy: 360) - 180)
                check("\(id) looks \(d)° off Mars's azimuth", d < 20)
                let eye = sectorAt(level, p.x, p.z)!.floor + 1.7
                let pitch = atan2(p.look[1] - eye, hypot(p.look[0] - p.x, p.look[2] - p.z)) / DEG
                check("\(id) pitch \(pitch)°", pitch > 10 && pitch < 35)
            }
        }

        // sunlit sectors: open sectors, sills and rooms with windows, never corridors or the tunnel (Ruling R22)
        do {
            let lit = sunlitSectors(level)
            for s in level.sectors where s.has("sky") || s.has("window") { check("\(s.id) is sunlit", lit.contains(s.id)) }
            for id in ["comp-main", "start-main", "armor-alcove", "exit-room"] { check("\(id) is sunlit", lit.contains(id)) }
            for id in ["cor-w", "hall-b", "tunnel-sq", "dark-room", "exit-lift"] { check("\(id) is not sunlit", !lit.contains(id)) }
        }

        // ---- the real ground (LROC NAC terrain model of the Apollo 16 site) ----
        if let buf = dataFile("ground.bin"), let ground = decodeGround(buf) {
            let real = makeTerrain(level, Rng(1).fork("terrain"), mars.flat, ground)
            // ground: decodes the 2 m height grid, 4096 m a side, in metres with the tilt removed
            equal("ground.n", ground.n, GROUND_N)
            equal("ground.size", ground.size, Double(GROUND_N) * GROUND_STEP)
            var s = 0.0, lo = Double.infinity, hi = -Double.infinity
            for v in ground.h { s += Double(v); lo = min(lo, Double(v)); hi = max(hi, Double(v)) }
            check("ground mean \(s / Double(ground.h.count))", abs(s / Double(ground.h.count)) < 1)
            check("ground range \(lo) .. \(hi)", hi - lo > 30 && hi - lo < 300)

            // ground: the terrain wears the real heights (no made-up craters), turned by the seed
            equal("no made-up craters", real.craters.count, 0)
            check("the ground is placed", real.ground != nil && real.ground!.angle.isFinite)
            let cx = real.center[0], cz = real.center[1]
            // 300 m out the ground is the scan's, plus only the grooves, the sphere and nothing else that varies on a
            // 2 m scale: neighbouring posts differ the way the scan's do.
            var rough = 0.0
            for k in 0..<200 {
                let a = Double(k) * 1.7, x = cx + cos(a) * 300, z = cz + sin(a) * 300
                rough += abs(real.height(x + 2, z) - real.height(x, z))
            }
            check("mean 2 m step \(rough / 200)", rough / 200 > 0.05)
            // The local frame: a point's scan coordinates rotate with the seed's angle.
            let (u, v) = real.ground!.uv(cx + 100, cz)
            close("the scan's frame", hypot(u - 0.5, v - 0.5) * ground.size, 100, 1e-6)
            let other = makeTerrain(level, Rng(5).fork("terrain"), mars.flat, ground)
            check("the seed turns the ground", other.ground!.angle != real.ground!.angle)

            // ground: flat pad by the walls, exterior floors exact, and the relief weight says where the scan shows
            for e in real.exteriors {
                var x = 0.0, z = 0.0
                for p in e.poly { x += p[0] / Double(e.poly.count); z += p[1] / Double(e.poly.count) }
                if !insidePoly(e.poly, x, z) { continue }
                equal("\(e.id)'s ground is its floor", real.height(x, z), e.floor)
                equal("\(e.id) wears no scan", real.reliefWeight(x, z), 0)
            }
            let far = (cx + real.halfDiag + 200, cz)
            check("full relief 200 m out", real.reliefWeight(far.0, far.1) > 0.99)
            // Where the weight is 1, the height is the base shape plus the scan's height exactly.
            let g = real.ground!.height(far.0, far.1)
            close("height = base + scan", real.height(far.0, far.1), real.baseHeight(far.0, far.1) + g)

            // ground: still drops away with the sphere and never pokes above the horizon at the edge
            ringAndEdge(real, "ground")
        } else {
            print("selftest: ground.bin not found beside the level file; the real-ground checks were skipped")
        }

        // ---- the real sky ----
        // sky orientation: a proper rotation that puts the galactic centre beside Mars, away from the sun
        for side in [1.0, -1.0] {
            let sun = sunDirection(mars.flat, side)
            let Q = skyOrientation(mars.dir, sun)
            func col(_ i: Int) -> D3 { D3(Q[i], Q[3 + i], Q[6 + i]) }
            func dot(_ a: D3, _ b: D3) -> Double { a[0] * b[0] + a[1] * b[1] + a[2] * b[2] }
            for i in 0..<3 { for j in 0..<3 { close("Q is orthonormal", dot(col(i), col(j)), i == j ? 1 : 0) } }
            let det = Q[0] * (Q[4] * Q[8] - Q[5] * Q[7]) - Q[1] * (Q[3] * Q[8] - Q[5] * Q[6]) + Q[2] * (Q[3] * Q[7] - Q[4] * Q[6])
            close("det Q", det, 1)
            let gc = applySky(Q, GALACTIC_CENTER)
            close("GC elevation", asin(gc[1]) / DEG, MILKY_WAY.elevation, 1e-6)
            func az(_ v: D3) -> Double { atan2(v[2], v[0]) }
            func wrap(_ a: Double) -> Double { atan2(sin(a), cos(a)) }
            let fromMars = wrap(az(gc) - az(mars.dir)) / DEG, sunFromMars = wrap(az(sun) - az(mars.dir)) / DEG
            close("GC from Mars", abs(fromMars), MILKY_WAY.fromMars, 1e-6)
            check("GC on the side away from the sun", (fromMars > 0) != (sunFromMars > 0))
            // Clear of Mars's disc (21° radius) and its glare.
            check("GC clear of Mars", acos(dot(gc, mars.dir)) / DEG > 30)
        }

        // stars: the catalogue decodes to unit directions, magnitudes brightest first, and colours
        if let buf = dataFile("stars.bin") {
            let s = decodeStars(buf)
            check("\(s.count) stars", s.count > 100_000)
            for i in stride(from: 0, to: s.count, by: 997) {
                let l = hypot3(Double(s.dir[i * 3]), Double(s.dir[i * 3 + 1]), Double(s.dir[i * 3 + 2]))
                check("star directions are unit vectors", abs(l - 1) < 1e-3)
            }
            check("Sirius \(s.mag[0])", s.mag[0] < -1 && s.mag[0] > -1.6) // Sirius, V -1.46
            for i in stride(from: 1, to: s.count, by: 101) { check("brightest first", s.mag[i] >= s.mag[i - 1]) }
            check("colours in 0..1", s.color.allSatisfy { $0 >= 0 && $0 <= 1 })
        } else {
            print("selftest: stars.bin not found beside the level file; the star checks were skipped")
        }
    }

    private static func scatterChecks(_ level: Level) {
        section("scatter")
        let graph = buildNavGraph(level)
        let SEEDS = Array(1...20)
        var runs: [Int: [PropPlacement]] = [:]
        for s in SEEDS { runs[s] = scatterProps(level, graph, Rng(s).fork("props"), CATALOGUE) }
        let NO_PROPS = ["slime", "walkway", "door", "lift", "window", "corridor"]

        // the geometry helpers measure rectangles and segments right
        do {
            let r = footprint(x: 0, z: 0, yaw: 0, w: 2, d: 1)
            close("point to rect", pointRectDistance(r, 2, 0), 1)
            close("negative inside", pointRectDistance(r, 0, 0), -0.5)
            close("segment to rect", segRectDistance(r, D2(-5, 1.5), D2(5, 1.5)), 1)
            equal("a segment through it", segRectDistance(r, D2(-5, 0), D2(5, 0)), 0)
            let q = footprint(x: 0, z: 0, yaw: Double.pi / 2, w: 2, d: 1) // turned: 1 along x, 2 along z
            close("turned rect", pointRectDistance(q, 1.5, 0), 1)
            close("gap", rectGap(footprint(x: 0, z: 0, yaw: 0, w: 1, d: 1), footprint(x: 1.5, z: 0, yaw: 0, w: 1, d: 1)), 0.5)
            check("overlap", rectGap(footprint(x: 0, z: 0, yaw: 0, w: 1, d: 1), footprint(x: 0.5, z: 0.2, yaw: 0.3, w: 1, d: 1)) < 0)
        }

        let used = usedEdges(level, graph)
        check("\(used.count) used edges", used.count > 100)
        let frames = doorFrames(level)
        let switches = planSwitches(level, frames)
        let consoles = planConsoles(level, switches)
        var mounted = 0
        for seed in SEEDS {
            let ps = runs[seed]!
            // seeds 1-20 place a good number of props, all the rules used
            check("seed \(seed): only \(ps.count) props", ps.count >= 40)
            let rules = Set(ps.map { $0.rule })
            for r in ["wall", "corner", "cluster", "free"] { check("seed \(seed): no \(r) props", rules.contains(r)) }
            for p in ps { check("seed \(seed): finite \(p.name)", [p.x, p.y, p.z, p.yaw, p.scale].allSatisfy { $0.isFinite }) }

            // no two footprints overlap
            let fs = ps.map { footprint($0) }
            for i in fs.indices { for j in (i + 1)..<max(i + 1, fs.count) {
                check("seed \(seed): \(ps[i].name) and \(ps[j].name) overlap", rectGap(fs[i], fs[j]) >= -1e-6)
            } }

            var groups: [Int: [PropPlacement]] = [:]
            for (n, p) in ps.enumerated() {
                let f = fs[n]
                // every prop stands on its sector floor (mounted ones at their height), never in slime, on the
                // walkway, in a door, corridor or the lift
                let s = level.byId[p.sector]!
                check("seed \(seed): \(p.name) not in its sector", sectorAt(level, p.x, p.z)?.id == s.id)
                equal("seed \(seed): \(p.name)'s floor", p.floor, s.floor)
                check("seed \(seed): \(p.name) at y \(p.y) on floor \(s.floor)", abs(p.y - (s.floor + (p.mount ?? 0))) < 1e-9)
                check("seed \(seed): \(p.name) in \(s.id)", !NO_PROPS.contains { s.has($0) })
                // The whole footprint is on that floor.
                for c in f.corners { check("seed \(seed): \(p.name) hangs over the edge of \(s.id)", sectorAt(level, c[0], c[1])?.id == s.id) }

                // wall items back onto a solid wall within 0.05 m, facing out; corner items onto two
                if p.rule == "wall" || p.rule == "corner" {
                    // The back edge's two ends (local -z) are both within WALL_GAP of a solid wall of the sector.
                    for k in [0, 1] {
                        let b = f.back[k]
                        check("seed \(seed): \(p.name) (\(p.rule)) back corner off the wall", wallDistance(level, p.sector, b[0], b[1]) <= WALL_GAP + 1e-9)
                    }
                    // Facing out: a step forward from the front centre is farther from the wall.
                    let fx = p.x + sin(p.yaw) * (f.hd + 0.2), fz = p.z + cos(p.yaw) * (f.hd + 0.2)
                    let b = f.at(0, -f.hd)
                    check("seed \(seed): \(p.name) faces the wall", wallDistance(level, p.sector, fx, fz) > wallDistance(level, p.sector, b[0], b[1]) + 0.1)
                    if p.rule == "corner" {
                        let sd = f.side!
                        check("seed \(seed): corner \(p.name) side off the second wall", wallDistance(level, p.sector, sd[0], sd[1]) <= WALL_GAP + 1e-9)
                    }
                }

                // nothing floats: wall-mounted boxes and leaning items sit within 2 mm of their wall
                let e = CATALOGUE.first { $0.name == p.name }!
                if p.mount != nil || e.flush {
                    mounted += 1
                    check("seed \(seed): \(p.name) planned \(String(describing: p.gap)) m off", (p.gap ?? 1) <= 0.002 && FLUSH_GAP <= 0.002)
                    for b in f.back { check("seed \(seed): \(p.name) back off the wall", wallDistance(level, p.sector, b[0], b[1]) <= 0.002 + 1e-9) }
                }

                if p.rule == "cluster", let g = p.group { groups[g, default: []].append(p) }

                // no placement within 0.6 m of a nav edge the walker uses
                var d = Double.infinity
                for (a, b) in used { d = min(d, segRectDistance(f, a, b)) }
                check("seed \(seed): \(p.name) in \(p.sector) \(d) m from a used edge", d >= NAV_CLEAR - 1e-9)

                // props keep off the door frames, switches and consoles
                for fr in frames { check("seed \(seed): \(p.name) at door \(fr.sector)", pointRectDistance(f, fr.c[0], fr.c[1]) >= fr.width / 2 + 0.4) }
                for s in switches { check("seed \(seed): \(p.name) at \(s.id)", pointRectDistance(f, s.x, s.z) >= 0.4) }
                for c in consoles {
                    let cf = footprint(x: c.x + c.nx * 0.12, z: c.z + c.nz * 0.12, yaw: c.yaw, w: 1.0, d: 0.24)
                    check("seed \(seed): \(p.name) against \(c.id)", rectGap(f, cf) >= 0.3)
                }
            }

            // clusters are groups of 2 to 5 that touch
            check("seed \(seed): \(groups.count) clusters", groups.count >= 2)
            for (g, list) in groups {
                check("seed \(seed): cluster \(g) has \(list.count)", list.count >= 2 && list.count <= 5)
                for p in list {
                    let near = list.filter { $0 !== p }.map { rectGap(footprint(p), footprint($0)) }.min() ?? .infinity
                    check("seed \(seed): \(p.name) in cluster \(g) is \(near) m from the rest", near <= 0.03)
                }
            }
        }
        check("only \(mounted) mounted or leaning items over 20 seeds", mounted >= 100)

        // the same seed gives the same props; seeds 1 and 2 differ
        do {
            func same(_ a: [PropPlacement], _ b: [PropPlacement]) -> Bool {
                a.count == b.count && zip(a, b).allSatisfy { p, q in
                    p.name == q.name && p.rule == q.rule && p.sector == q.sector && p.x == q.x && p.y == q.y && p.z == q.z && p.yaw == q.yaw
                        && p.scale == q.scale && p.spin == q.spin && p.side == q.side && p.gap == q.gap && p.group == q.group
                }
            }
            let again = scatterProps(level, graph, Rng(1).fork("props"), CATALOGUE)
            check("the same seed gives the same props", same(again, runs[1]!))
            check("seeds 1 and 2 differ", !same(runs[1]!, runs[2]!))
        }

        // the walker never brushes a prop: 10 simulated minutes, three seeds, camera >= 0.35 m from every footprint
        for seed in [1, 2, 3] {
            let obstacles = propObstacles(runs[seed]!)
            let g = blockNav(graph, obstacles)
            let rng = Rng(seed)
            var opts = WalkerOptions()
            opts.obstacles = obstacles.distance
            let w = Walker(level, g, makeTour(level.pois, rng.fork("tour")), rng.fork("walker"), opts)
            var minD = Double.infinity, at = D2(0, 0)
            var reached = Set<String>()
            for _ in 0..<(10 * 60 * 60) {
                let p = w.step(1.0 / 60)
                let d = obstacles.distance(p.x, p.z)
                if d < minD { minD = d; at = D2(p.x, p.z) }
                if w.state == "pausing", let t = w.target { reached.insert(t.id) }
            }
            check("seed \(seed): camera \(minD) m from a prop at \(at)", minD >= 0.35)
            check("seed \(seed): reached only \(reached.count) pois", reached.count >= 4)
        }

        // pipes run along walls above head height, with brackets, clear of doors
        for seed in [1, 2, 3] {
            let pipes = planPipes(level, Rng(seed).fork("pipes"))
            check("seed \(seed): \(pipes.count) pipe runs", pipes.count >= 8)
            for r in pipes {
                let s = level.byId[r.sector]!
                check("\(r.sector): pipe underside above the floor", r.y - r.r >= s.floor + 2.05)
                check("\(r.sector): pipe through the ceiling", r.y + r.r <= s.ceil - 0.02)
                check("brackets", r.brackets.count >= 2)
                for p in [r.a, r.b] {
                    for f in frames { check("\(r.sector): pipe end at door \(f.sector)", hypot(p[0] - f.c[0], p[1] - f.c[1]) >= f.width / 2 + 0.3) }
                    check("pipes hug their wall", wallDistance(level, r.sector, p[0], p[1]) <= r.off + r.r + 0.01)
                }
            }
            check("corridors carry pipes", pipes.contains { level.byId[$0.sector]!.has("corridor") })
        }

        // grime and leak decals sit on solid walls and floors-edges, differ by seed
        do {
            let a = planDecals(level, Rng(1).fork("decals"))
            let b = planDecals(level, Rng(2).fork("decals"))
            check("\(a.count) decals", a.count >= 30)
            check("decals differ by seed", a.count != b.count || zip(a, b).contains { $0.x != $1.x || $0.seed != $1.seed })
            for d in a {
                check("decal kind", ["grime", "leak", "corner"].contains(d.kind))
                check("decal size", d.w > 0 && d.h > 0 && d.x.isFinite && d.z.isFinite)
                let s = level.byId[d.sector]!
                check("\(d.kind) decal outside its wall's height", d.y0 >= s.floor - 1e-9 && d.y0 + d.h <= s.ceil + 1e-9)
                check("\(d.kind) decal off its wall", wallDistance(level, d.sector, d.x, d.z) < 0.01)
            }
        }
    }
}
