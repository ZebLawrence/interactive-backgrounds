import Foundation
import Metal
import simd

// Hangar — Scene: the traced level with its materials, lights, doors, props, slime and sky, the walker that
// tours it, and the order a frame is drawn in (scene.js).

// The cursor "comes to rest after moving": it travelled more than REST_MOVE px within the last
// second, then stayed within REST_STILL px for REST_HOLD s. A cursor that just sits does nothing.
private let REST_MOVE = 30.0, REST_STILL = 4.0, REST_HOLD = 0.8

// Greybox stand-ins, worn until each scanned material arrives (and kept if one never does).
private let GREYS: [(String, Int)] = [
    ("steel", 0x8d96a0), ("steel-brushed", 0x9aa2aa), ("concrete", 0x777777), ("concrete-cracked", 0x737373), ("concrete-stained", 0x6e6c68),
    ("concrete-painted", 0x8a8a86), ("computer", 0x5d7a8a), ("panel-brown", 0x8a6a4e), ("grate", 0x4a4a4a), ("regolith", 0xa0907a),
]

/// Window glass (see `Shaders.level`): unlit, blended, both faces.
private func glassMaterial() -> Material {
    let m = Material("glass")
    m.vertex = "glassVertex"
    m.fragment = "glassFragment"
    m.blend = .alpha
    m.depthWrite = false
    m.side = .double
    m.castShadow = false
    return m
}

/// The cursor in the view's points, y up from the bottom edge.
struct Pointer {
    var x = -10000.0
    var y = -10000.0
    var inside = false
}

final class Scene {
    let seed: UInt32
    private(set) var screenW: Double
    private(set) var screenH: Double
    private(set) var time = 0.0
    let world = World()
    var camera = Camera()
    let renderer: FrameRenderer

    private(set) var level: Level!
    private(set) var walker: Walker!
    private var plan: [String: SurfaceMaterials] = [:]
    private var edges = OpenEdges()
    private var shell = ShellPlan()
    private(set) var mesh: LevelMesh!
    private var slime: Slime!
    private var walkway: Walkway!
    private var hazePlan: HazeMap?
    private var lightPlan: [Fixture] = []
    private(set) var rig: LightRig!
    private var props = PropMaterials()
    private(set) var doors: Doors!
    private(set) var lift: Lift?
    private(set) var switches: Switches!
    private(set) var consoles: Consoles!
    private var interactive: [Item] = []
    private var obstacles: PropObstacles!
    private var graph: NavGraph!
    private var dressing: Dressing!
    private var pickables: [Item] = []
    private(set) var sky: PhobosSky!

    private var probes: ProbeMap?
    private var probeEmergency: Double? // the Emergency Power level the probes were last baked at
    private var probeRebakeAt: Double? // scene time at which to re-bake after materials arrived
    private var sunSectors = Set<String>()
    private var levelItems = Set<ObjectIdentifier>()
    private var sunDark: Set<ObjectIdentifier>?
    private var roomsSettle = false

    // Emergency Power eases over 1.5 s; a scene opened with it on starts there.
    private(set) var emergency: Double
    private var lowPower: Bool
    private var settings: SceneSettings
    private var debugLamp: (position: V3, range: Float, color: V3, decay: Float)?
    private var pendingClick: (x: Double, y: Double)?
    private var trail: [(t: Double, x: Double, y: Double)] = [] // recent pointer samples over the last second
    private var rest = (x: 0.0, y: 0.0, t: 0.0, armed: false)
    private var input = WalkerInput()
    /// `look()` holds the camera where it was put (the web version's debug API pauses the app).
    private(set) var held = false
    /// The level could not be loaded: nothing is drawn but black.
    private(set) var failed = false

    /// w, h in points (the cursor's units); the drawing buffer's size comes with each `render`.
    init(renderer: FrameRenderer, width w: Double, height h: Double, settings: SceneSettings, seed: UInt32) {
        self.renderer = renderer
        self.seed = seed
        self.settings = settings
        screenW = w
        screenH = h
        emergency = settings.emergency ? 1 : 0
        lowPower = settings.lowPower
        renderer.lowPower = lowPower
        renderer.probes = nil
        camera.aspect = Float(w / max(h, 1))
        guard let url = Assets.shared.dataURL("e1m1.json"), let level = loadLevel(url: url) else {
            NSLog("Hangar: could not load the level (e1m1.json)")
            failed = true
            return
        }
        build(level)
    }

    private func build(_ level: Level) {
        self.level = level
        let rng = Rng(seed)
        // Which variant each sector's floor, walls and ceiling wear this seed (rooms differ, a room is uniform).
        plan = planMaterials(level, rng.fork("materials"))
        var mats: [String: Material] = [:]
        for (name, color) in GREYS { mats[name] = Material(hex: color, roughness: 0.9, side: .front, name: name) }
        mats["window"] = glassMaterial()
        let plan = self.plan
        func keyOf(_ sector: String, _ mat: String, _ surface: String) -> String {
            guard let p = plan[sector] else { return mat }
            return surface == "floor" ? p.floor : surface == "ceil" ? p.ceil : p.wall
        }
        // The walkway is a bridge of open grating: the solid lower walls under it go, and every slime pool gets a
        // skirt below its rim (its floor is hidden: the slime surface sits SLIME_DROP lower).
        func walkway(_ id: String?) -> Bool { id.flatMap { level.byId[$0] }?.has("walkway") ?? false }
        func slime(_ id: String?) -> Bool { id.flatMap { level.byId[$0] }?.has("slime") ?? false }
        // Open sectors' edges of the world: exterior ones go (the terrain runs on), courtyard ones become parapets
        // (phobos.openEdges); their inner faces join the level mesh, the rest of the base's outside is the sky's.
        edges = openEdges(level)
        shell = planShell(level, edges)
        func fixed(_ v: Double) -> String { String(format: "%.3f", v == 0 ? 0 : v) }
        func wallKey(_ sector: String, _ a: D2, _ b: D2) -> String { "\(sector)|\(fixed(a[0])),\(fixed(a[1]))|\(fixed(b[0])),\(fixed(b[1]))" }
        let opened = Set(edges.gone.map { wallKey($0.front, $0.a, $0.b) })
        func family(_ id: String) -> String { String(level.byId[id]!.matTag!.dropFirst(4)) }
        mesh = buildLevelMesh(level, mats, keyOf: keyOf, skipWall: { q in
            (q.kind == "lower" && walkway(q.back) && slime(q.sector))
                || ((q.kind == "solid" || q.kind == "upper") && opened.contains(wallKey(q.sector, D2(q.corners[0][0], q.corners[0][2]), D2(q.corners[1][0], q.corners[1][2]))))
        }, extraQuads: slimeSkirts(level) + shell.inner.map { q in
            var o = q
            o.mat = family(q.sector)
            o.kind = "parapet"
            return o
        })
        // Anti-tiling, part 1: each room's floor, walls and ceiling start the scan at their own offset (and floors
        // and ceilings at their own quarter turn), so the repeat never lines up from surface to surface. Part 2,
        // a world-space grime field over albedo and roughness, is in the material's shader.
        let jitter = planUvJitter(level, rng.fork("uvs"))
        for m in mesh.items {
            guard m.mat != "window", let sector = m.sector, let js = jitter[sector], var g = m.geometry else { continue }
            let j = m.surface == "floor" ? js.floor : m.surface == "ceil" ? js.ceil : js.wall
            g.uvs = g.uvs.map { uv in let p = jitterUv(Double(uv.x), Double(uv.y), j); return V2(Float(p[0]), Float(p[1])) }
            m.geometry = g
            m.mesh = g.upload()
        }
        for m in mesh.items {
            m.receiveShadow = true
            m.castShadow = m.mat != "window"
            if m.mat == "window" { m.noProbe = true }
        }
        world.add(mesh.items)

        // Slime, the walkway's real grating and railings, wet floors.
        self.slime = Slime(level)
        world.add(self.slime.items)
        self.walkway = Walkway(level)
        world.add(self.walkway.items)
        let haze = planHaze(level)
        hazePlan = haze
        renderer.setHazeMap(haze)
        for m in mesh.items where m.surface == "floor" {
            guard let sid = m.sector else { continue }
            if slime(sid) { m.visible = false } // still a click collider
            // Exterior floors are the terrain itself (the sky's); the polygon stays as a click collider.
            if let s = level.byId[sid], sectorClass(s) == "exterior", !s.has("slime") { m.visible = false }
            if walkway(sid) {
                // The floor polygon becomes the far grating (grate.js); the scanned grate texture never lands here.
                self.walkway.wearFloor(m, sector: sid)
                m.walkway = true
                m.castShadow = false // the bars cast the real shadow
            }
        }
        lightPlan = planLights(annotateFixtures(level), rng.fork("lights"))
        let wetPlan = planWetPatches(level, lightPlan, rng.fork("wet"))
        world.add(buildWetPatches(wetPlan))
        let rooms = lightRooms(level)
        rig = LightRig(lightPlan, level: level, rooms: rooms)
        world.add(rig.items)
        // The base reacting: doors, the lift, wall switches and consoles (they wear the scanned steels as they arrive).
        props = PropMaterials()
        let sunlit = sunlitSectors(level)
        doors = Doors(level, mesh, props, sunlit: sunlit)
        lift = level.lifts.first.map { Lift(level, mesh, props, $0, sunlit: sunlit) }
        let lightPlan = self.lightPlan
        switches = Switches(level, doors.frames, props, rig) { id in
            guard let room = rooms[id] else { return false }
            return lightPlan.contains { $0.kind != "emergency" && $0.room == room }
        }
        consoles = Consoles(level, rng.fork("consoles"), assets: props, switches: switches.list)
        world.add(doors.items)
        if let lift { world.add(lift.items) }
        world.add(switches.items)
        world.add(consoles.items)
        interactive = doors.interactive + switches.interactive + consoles.interactive
        // Seeded dressing: props on the floors and walls (never on the walker's routes or the wet patches), pipe runs,
        // grime and leaks. The walker plans round the props as round walls, on a nav graph without the nodes they cover.
        let navGraph = buildNavGraph(level)
        let placements = scatterProps(level, navGraph, rng.fork("props"), CATALOGUE, avoid: wetPlan.map { (x: $0.x, z: $0.z, r: $0.r * $0.stretch + 0.1) })
        obstacles = propObstacles(placements)
        graph = blockNav(navGraph, obstacles)
        dressing = Dressing(level, placements: placements, pipes: planPipes(level, rng.fork("pipes")), decals: planDecals(level, rng.fork("decals")), props, sunlit: sunlit)
        world.add(dressing.drainNew())
        pickables = mesh.colliders + interactive
        // Phobos outside: Mars, the sun, stars, terrain, boulders, the base's outer walls.
        sky = PhobosSky(level: level, rng: rng.fork("sky"), edges: edges, shell: shell, data: loadSkyData())
        world.add(sky.items)
        // Scanned materials and models that arrived before this scene was built (a reseed, or the headless
        // renders, which load everything first).
        let assets = Assets.shared
        for (tag, _) in assets.manifest.materials where assets.material(tag) != nil { applyAsset("material", tag) }
        for (name, _) in assets.manifest.models where assets.model(name) != nil { applyAsset("model", name) }
        planSunReach()
        if dressing.sunChanged { sky.refreshShadow() } // the sun's shadow map is static: props are new casters
        let tour = makeTour(level.pois, rng.fork("tour"))
        let obstacles = self.obstacles!
        walker = Walker(level, graph, tour, rng.fork("walker"),
                        WalkerOptions(doors: doors.walkerDoors, lift: lift?.walkerLift, obstacles: { x, z in obstacles.distance(x, z) }))
        doors.setWalker(walker)
        applyPose(walker.step(0, input))
        updateLights(1, settings) // start with the nearest lights already faded in
    }

    /// Called as each asset finishes loading (and by build for those that came first): a material replaces the
    /// greybox on every surface planned to wear it. The tour keeps running throughout.
    func applyAsset(_ kind: String, _ name: String) {
        guard !failed, mesh != nil else { return }
        // The sky's own assets (Mars, the regolith and concrete for the outside); the probes then re-bake so
        // the courtyard and window rooms see them.
        if let sky, sky.setAsset(kind, name), probes != nil { assignProbes(); probeRebakeAt = time + 0.5 }
        // A prop model: its instances appear, cast into the sun's (static) shadow map if the sun reaches them, and
        // the probes see them after a short settle.
        if kind == "model", let dressing, dressing.setModel(name, Assets.shared.model(name)) {
            world.add(dressing.drainNew())
            if dressing.sunlitModel(name) { sky?.refreshShadow() }
            if probes != nil { assignProbes(); probeRebakeAt = time + 0.5 }
        }
        guard kind == "material", let maps = Assets.shared.material(name) else { return }
        let entry = Assets.shared.manifest.material(name)
        if name == "mat:steel-brushed" { walkway?.setMaps(maps, tile: entry?.tile ?? 2) }
        let key = name.hasPrefix("mat:") ? String(name.dropFirst(4)) : name
        let meshes = mesh.items.filter { $0.key == key && !$0.walkway }
        if !meshes.isEmpty {
            let material = Materials.makeMaterial(name, maps, entry) // cached per tag
            for m in meshes { m.material = material }
        }
        if props.has(name) { props.set(name, Materials.makeMaterial(name, maps, entry)) }
        // The probes see the new surfaces after a short settle (assets arrive in bursts).
        if probes != nil { assignProbes(); probeRebakeAt = time + 0.5 }
    }

    /// Every mesh's reflection is its room's probe (by its sector, else the sector under it). Where the web
    /// version makes a material variant per probe (and per "the sun cannot reach it"), the port sets the
    /// probe's index and that flag on the item: they are per-draw uniforms here.
    private func assignProbes() {
        guard let probes else { return }
        for o in world.items where !o.noProbe {
            var sector = o.sector
            if sector == nil {
                let c = o.bounds.0
                sector = sectorAt(level, Double(c.x), Double(c.z))?.id
            }
            guard let sector, let index = probes.index(for: sector) else { continue }
            o.probe = index
            if let sunDark {
                let id = ObjectIdentifier(o)
                o.noSun = levelItems.contains(id) ? sunDark.contains(id) : !sunSectors.contains(sector)
            }
        }
    }

    /// Ruling R22: which surfaces the sun can reach. Level meshes outside sunlitSectors (corridors, tunnels, the
    /// dark room) never can. In the rooms with windows a mesh counts as sunlit if any point of a sun-facing
    /// triangle, on a grid of about 2 m, has a clear line to the sun through the level and the base's outer
    /// shell. Ceilings never face the sun. Other meshes (fixtures, props) go by their sector. assignProbes
    /// marks the rest, whose shading then skips the sun's light and shadow lookup.
    private func planSunReach() {
        let L = sky.sunDir
        sunSectors = sunlitSectors(level)
        levelItems = Set(mesh.items.map { ObjectIdentifier($0) })
        let occluders = mesh.items.filter { $0.mat != "window" } + sky.shellMeshes
        // 20 m up at the sun's 30°: above every roof
        let far: Float = 40
        func reaches(_ m: Item) -> Bool {
            guard let g = m.geometry else { return true }
            for t in stride(from: 0, to: g.indices.count, by: 3) {
                let ia = Int(g.indices[t]), ib = Int(g.indices[t + 1]), ic = Int(g.indices[t + 2])
                let N = m.model.direction(g.normals[ia])
                if simd_dot(N, L) <= 0.02 { continue }
                let A = m.model.point(g.positions[ia]), B = m.model.point(g.positions[ib]), C = m.model.point(g.positions[ic])
                let longest = max(simd_distance(A, B), simd_distance(B, C), simd_distance(C, A))
                let k = min(8, max(1, Int((longest / 2).rounded(.up))))
                for i in 0...k {
                    for j in 0...(k - i) {
                        let u = (Float(i) + 0.3) / Float(k + 1), v = (Float(j) + 0.3) / Float(k + 1)
                        let P = A * (1 - u - v) + B * u + C * v + N * 0.05
                        if world.raycast(origin: P, direction: L, far: far, among: occluders, anySide: true) == nil { return true }
                    }
                }
            }
            return false
        }
        var dark = Set<ObjectIdentifier>()
        for m in mesh.items {
            guard let sid = m.sector, let s = level.byId[sid], m.mat != "window" else { continue }
            if !sunSectors.contains(s.id) { dark.insert(ObjectIdentifier(m)); continue }
            if s.has("sky") || s.has("window") { continue }
            if !reaches(m) { dark.insert(ObjectIdentifier(m)) }
        }
        sunDark = dark
    }

    /// Debug only (`--lamp x y z [candela range]`): a raking point lamp for close inspection.
    func setDebugLamp(_ x: Float, _ y: Float, _ z: Float, intensity: Float = 6, distance: Float = 8) {
        debugLamp = (V3(x, y, z), distance, linearColor(0xfff2e0) * intensity, 2)
    }

    /// Debug only (`--no-relief`): parallax relief on or off for every scanned material.
    func setRelief(_ on: Bool) { PomSettings.enabled = on ? 1 : 0 }

    private func applyPose(_ p: Pose) {
        if held { return }
        camera.position = V3(Float(p.x), Float(p.y), Float(p.z))
        camera.pitch = Float(p.pitch)
        camera.yaw = Float(p.yaw)
        camera.roll = Float(p.roll)
    }

    func step(_ dt: Double, _ pointer: Pointer, _ settings: SceneSettings) {
        self.settings = settings
        time += dt
        guard !failed, walker != nil else { return }
        input.gaze = nil; input.restedAt = nil; input.click = nil
        if pointer.inside && screenW > 0 && screenH > 0 {
            // Gaze: the cursor's direction from the screen centre, as angles relative to the view.
            let nx = (pointer.x / screenW) * 2 - 1, ny = (pointer.y / screenH) * 2 - 1
            let tv = tan(Double(camera.fov) * .pi / 360)
            input.gaze = WalkerGaze(yaw: -atan(nx * tv * Double(camera.aspect)), pitch: atan(ny * tv))
            if cursorRested(pointer) { input.restedAt = pick((pointer.x, pointer.y), far: true)?.point }
        } else {
            trail.removeAll(keepingCapacity: true)
            rest.armed = false
        }
        if let click = pendingClick {
            let hit = pick(click, far: false)
            pendingClick = nil
            // A door, switch or console operates; anything else is a hint of where to walk.
            if !operate(hit?.item), let hit, let t = resolveClickTarget(level, graph, hit.point) {
                input.click = D3(t[0], hit.point.y, t[1])
            }
        }
        let pose = walker.step(dt, input)
        applyPose(pose)
        // Doors and the lift; the sun's shadow map is static, so it re-renders while one it can see moves.
        var sunMoved = doors.update(dt, pose)
        if lift?.update(dt) ?? false { sunMoved = true }
        if sunMoved { sky.refreshShadow() }
        switches.update(dt)
        if rig.roomsMoving { roomsSettle = true }
        else if roomsSettle { roomsSettle = false; probeRebakeAt = time } // reflections see the room's new light
        updateLights(dt, settings)
        consoles.update(dt, camera)
        sky.update(dt, camera)
        // Re-bake the probes once Emergency Power has settled at a new level, or after materials arrived.
        if let probes {
            let settled = emergency == 0 || emergency == 1
            if (settled && probeEmergency != emergency) || (probeRebakeAt.map { time >= $0 } ?? false) {
                probeEmergency = emergency
                probeRebakeAt = nil
                probes.queue(near: (Double(camera.position.x), Double(camera.position.z)))
            }
        }
    }

    /// Emergency Power, eased (smoothstep-shaped).
    var emergencyEased: Double { emergency * emergency * (3 - 2 * emergency) }

    /// Eases Emergency Power toward the setting (1.5 s, smoothstep-shaped) and updates the light rig.
    func updateLights(_ dt: Double, _ settings: SceneSettings) {
        guard let rig else { return }
        let target = settings.emergency ? 1.0 : 0.0
        let k = dt / 1.5
        emergency = target > emergency ? min(target, emergency + k) : max(target, emergency - k)
        let p = camera.position, d = camera.direction
        rig.update(dt, D3(Double(p.x), Double(p.y), Double(p.z)), emergencyEased, settings.lowPower, D3(Double(d.x), Double(d.y), Double(d.z)))
        slime?.update(dt, camera) // the glow lights and the pool to mirror (glow unchanged by Emergency)
    }

    /// True once when the pointer has come to rest after a deliberate move.
    private func cursorRested(_ pt: Pointer) -> Bool {
        let now = time
        trail.append((now, pt.x, pt.y))
        while let first = trail.first, first.t < now - 1 { trail.removeFirst() }
        var travel = 0.0
        for i in 1..<max(1, trail.count) { travel += hypot(trail[i].x - trail[i - 1].x, trail[i].y - trail[i - 1].y) }
        if travel > REST_MOVE { rest.armed = true }
        if hypot(pt.x - rest.x, pt.y - rest.y) > REST_STILL { rest.x = pt.x; rest.y = pt.y; rest.t = now; return false }
        if rest.armed && now - rest.t >= REST_HOLD { rest.armed = false; return true }
        return false
    }

    /// World point under a screen point (points, y up): the first hit among the colliders and the doors,
    /// switches and consoles, or (if `far`) a point 40 m out.
    private func pick(_ pt: (x: Double, y: Double), far: Bool) -> (point: D3, item: Item?)? {
        guard mesh != nil else { return nil }
        let ray = camera.ray(ndc: V2(Float((pt.x / screenW) * 2 - 1), Float((pt.y / screenH) * 2 - 1)))
        if let hit = world.raycast(origin: ray.origin, direction: ray.direction, among: pickables), hit.point.x.isFinite {
            return (D3(Double(hit.point.x), Double(hit.point.y), Double(hit.point.z)), hit.item)
        }
        if !far { return nil }
        let p = ray.origin + ray.direction * 40
        return (D3(Double(p.x), Double(p.y), Double(p.z)), nil)
    }

    /// A click at a point of the view (points, y up).
    func click(_ x: Double, _ y: Double) { pendingClick = (x, y) }

    /// Operates the door, switch or console `item` belongs to; false if it is none of those.
    @discardableResult private func operate(_ item: Item?) -> Bool {
        guard let it = item?.interactive else { return false }
        operate(kind: it.kind, id: it.id)
        return true
    }

    /// `--operate kind id` and clicks: work a door, a switch or a console by its id.
    func operate(kind: String, id: String) {
        guard !failed else { return }
        if kind == "door" { doors.operate(id) }
        else if kind == "switch" { switches.operate(id) }
        else if kind == "console" { consoles.operate(id) }
    }

    /// The frame's lights: the rig's pools, the sun, the slime's glows and the debug lamp.
    private func sceneLights() -> SceneLights {
        var L = SceneLights()
        L.ambient = rig.ambient
        L.rects = rig.rects
        L.spots = rig.spots
        L.sunDir = sky.sunDir
        L.sunColor = sky.sunColor
        L.sunOn = sky.sunOn
        L.sunMatrix = sky.sunShadowMatrix
        L.sunBias = sky.sunBias
        L.sunNormalBias = sky.sunNormalBias
        L.points = slime.glowLights.map { (position: $0.position, range: $0.range, color: $0.color, decay: $0.decay) }
        if let debugLamp { L.points.append(debugLamp) }
        return L
    }

    /// One frame into `output`: the lamps' shadow maps (and the sun's when something it sees has moved), a
    /// queued probe, the slime's mirror, then the main pass and the post stack. On the first frame every probe
    /// is baked, handed out, and baked again so metal sees metal (two bounces).
    func render(_ cb: MTLCommandBuffer, output: MTLTexture) {
        guard !failed, level != nil else {
            renderer.begin(lights: SceneLights(), time: time, emergency: 0)
            renderer.noMirror()
            renderer.renderMain(cb, world, camera, output: output)
            return
        }
        slime.drawableSize = (output.width, output.height)
        sky.pixelRatio = Float(Double(output.height) / max(screenH, 1))
        renderer.begin(lights: sceneLights(), time: time, emergency: Float(emergencyEased))
        renderer.renderSpotShadows(cb, world, rig.spots)
        if sky.shadowDirty {
            renderer.renderSunShadow(cb, world, matrix: sky.sunShadowMatrix, size: sky.sunShadowSize, position: camera.position + sky.sunDir * 100)
            sky.shadowDirty = false
        }
        if probes == nil {
            let map = ProbeMap(level)
            slime.setProbeMode(true)
            for i in map.probes.indices { renderer.bakeProbe(cb, world, map, i) }
            probes = map
            renderer.probes = map
            assignProbes()
            sky.syncShadow()
            for i in map.probes.indices { renderer.bakeProbe(cb, world, map, i) }
            slime.setProbeMode(false)
            probeEmergency = emergency
            // The pooled lamps are still fading in on the first frame (SLOT_FADE), so that bake has no lamp
            // light in it. The web version gets its lit probes from the re-bakes its arriving assets queue;
            // here the assets may all be loaded already, so one re-bake is queued for when the lamps are up.
            if probeRebakeAt == nil { probeRebakeAt = time + 1.0 }
        } else if let map = probes, let i = map.next() {
            slime.setProbeMode(true)
            renderer.bakeProbe(cb, world, map, i)
            slime.setProbeMode(false)
        }
        walkway.update(camera, bufferHeight: output.height)
        walkway.setMirrorPass(true)
        var cam = camera
        cam.aspect = Float(output.width) / Float(output.height)
        if let mv = slime.mirrorView(cam) {
            renderer.renderMirror(cb, world, PassView(view: mv.view, proj: mv.proj, position: mv.position), width: mv.width, height: mv.height, scissor: mv.scissor)
        }
        walkway.setMirrorPass(false)
        sky.syncShadow()
        renderer.renderMain(cb, world, camera, output: output) // the main pass, then AO, haze, bloom and tone mapping
    }

    /// A new view size (points): the camera follows; the post targets follow the drawable by themselves.
    func resize(_ w: Double, _ h: Double) {
        guard w > 0 && h > 0 else { return }
        screenW = w
        screenH = h
        camera.aspect = Float(w / h)
    }

    /// Low Power on or off: the post stack drops (or regains) its ambient occlusion; the walk stays.
    func setLowPower(_ on: Bool) {
        lowPower = on
        renderer.lowPower = on
    }

    /// GPU texture memory in bytes: the scanned maps and models, the render targets, shadow maps, probes and mirror.
    func textureBytes() -> Int { Assets.shared.gpuBytes + renderer.targetBytes }

    // MARK: - Test renders

    /// The web version's `hangar.look`: the camera at a point with a heading (degrees; yaw 0 looks north, -z)
    /// and a field of view, held there; the pooled lights settle on the new spot (2 s of light time; the walk
    /// itself does not move).
    func look(_ x: Float, _ y: Float, _ z: Float, yawDeg: Float = 0, pitchDeg: Float = 0, fov: Float = 70) {
        held = true
        camera.position = V3(x, y, z)
        camera.pitch = pitchDeg * .pi / 180
        camera.yaw = yawDeg * .pi / 180
        camera.roll = 0
        camera.fov = fov
        for _ in 0..<120 { updateLights(1.0 / 60, settings) }
    }

    /// `--poi id`: the walker at a tour stop at once, facing what it shows.
    @discardableResult func teleport(toPoi id: String) -> Bool {
        guard !failed, walker.teleport(toPoi: id) else { return false }
        applyPose(walker.step(0, WalkerInput()))
        for _ in 0..<120 { updateLights(1.0 / 60, settings) }
        return true
    }

    var poiIds: [String] { failed ? [] : level.pois.map { $0.id } }

    /// Probes still waiting to be re-baked (one a frame).
    var probesQueued: Int { probes?.dirty.count ?? 0 }

    /// `--log`: where the walker is and what it is doing, the lights, the doors, the probes.
    func log() {
        guard !failed else { print("level failed to load"); return }
        let p = camera.position
        print(String(format: "t %.2f  camera (%.2f, %.2f, %.2f) yaw %.1f pitch %.1f fov %.0f", time, p.x, p.y, p.z, camera.yaw * 180 / .pi, camera.pitch * 180 / .pi, camera.fov))
        print("walker: \(walker.describe())")
        print(String(format: "emergency %.2f  low power %@  items %d  probes %d (%d bakes, %d queued)", emergency, lowPower ? "on" : "off",
                     world.items.count, probes?.probes.count ?? 0, probes?.bakes ?? 0, probes?.dirty.count ?? 0))
        print("lamps: " + rig.spots.prefix(LAMP_SLOTS).map { $0.fixture.map { "#\($0)\($0 >= 0 ? "" : "")" } ?? "-" }.joined(separator: " "))
        print("doors: " + doors.state.sorted { $0.key < $1.key }.map { String(format: "%@ %.2f", $0.key, $0.value) }.joined(separator: ", "))
        print(String(format: "textures: %.0f MB assets, %.0f MB targets", Double(Assets.shared.gpuBytes) / 1_048_576, Double(renderer.targetBytes) / 1_048_576))
    }
}
