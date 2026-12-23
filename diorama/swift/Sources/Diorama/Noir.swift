import Foundation
import Metal
import simd

// Diorama — the office skin: a private investigator's office in the rain, as a 1:10 miniature behind the glass (noir.js).
//
// The screen is the fourth wall of a room box, the kind a miniaturist builds: 3 m of ceiling height in the
// height of the window, 4 m deep. Nobody is ever in it. The story (NoirStory.swift) is told by what has changed
// on the pinboard and the desk since last night, by the shadows that come to the frosted door, and by what
// the light through the blinds is doing.
//
// How it is lit:
//   The street   One spot lamp outside the window, shining in through the blinds, with a shadow map: the
//                stripes across the floor and the desk are real shadows of the forty slats, near enough. Its colour is
//                the street lamp's blue-white plus whatever else is out there at the moment: the hotel sign's
//                red while it is lit, lightning, a patrol car. Between nights the same lamp is the sun, and
//                it is carried across the sky so the stripes sweep the room.
//   The lamp     The banker's lamp on the desk: a warm spot under a green glass shade. A click pulls its chain.
//   The door     The corridor's light through the frosted glass has no lamp of its own: the light probes see
//                the pane glowing, which is its light, as with the computer's fan rings.
//   Bounce, reflections and contact shadows are the computer's (GI.swift, the renderer's post stack).
//
// NoirParts.swift builds the room, NoirPrint.swift paints everything flat, and this file lights it and makes it move.

private enum LAYER { static let LAMPED = 1, DETAIL = 2, PRINT = 3 }
// Scanned sets: key -> the room metres one repeat covers (mirrors assets/manifest.json).
private let SCANS: [String: Float] = ["floor": 1.6, "wood": 0.9, "woodLight": 0.9, "plaster": 1.8, "leather": 0.5, "cloth": 0.35, "carpet": 1.2, "paper": 0.4, "paint": 1.2]
private func smooth(_ v: Float) -> Float { let x = min(1, max(0, v)); return x * x * (3 - 2 * x) }
private func ramp(_ a: Float, _ b: Float, _ x: Float) -> Float { min(1, max(0, (x - a) / (b - a))) }

// Painted once for the app: a rebuilt scene reuses them.
private var printCache: [String: Tex] = [:]
private func printed(_ key: String) -> Tex {
    if let t = printCache[key] { return t }
    let CH = NoirStory.CHAPTERS
    let t: Tex
    switch key {
    case "clock": t = NoirPrint.clockFace()
    case "nameplate": t = NoirPrint.nameplate()
    case "licence": t = NoirPrint.licence()
    case "paperA": t = NoirPrint.newspaper("JEWELLER\nVANISHES", "Harrow Sapphire gone from Finch & Son safe", "finch")
    case "paperB": t = NoirPrint.newspaper("FINCH FOUND\nALIVE", "Wife held in $40,000 sapphire plot", "client")
    case "dropit": t = NoirPrint.note(["DROP IT"], size: 0.5)
    case "closed": t = NoirPrint.folderStamp()
    case "facade": t = NoirPrint.facade()
    case "train": t = NoirPrint.trainWindows()
    default:
        if key.hasPrefix("board") { t = NoirPrint.pinboard(Int(key.dropFirst(5)) ?? 0) }
        else { let n = Int(key.dropFirst(3)) ?? 0; t = NoirPrint.calendar(CH[n].day, CH[n].date) }
    }
    printCache[key] = t
    return t
}

extension Shaders {
    static let noir = """

    struct NoirRainU {
        float4x4 model;
        float4 box;             // xyz = the box the rain falls in (room metres), w = a streak's width, world metres
        float4 origin;          // xyz = the box's corner, w = seconds, wrapped hourly
        float4 colour;
    };

    struct NoirRainOut { float4 position [[position]]; float a; };

    /// `seeds`: four random numbers per streak. The quad is two triangles made from the vertex number.
    vertex NoirRainOut noirRainVertex(uint vid [[vertex_id]], uint iid [[instance_id]], device const float4* seeds [[buffer(0)]],
                                      constant PassU& F [[buffer(1)]], constant NoirRainU& U [[buffer(2)]]) {
        const float2 corners[6] = { float2(-0.5, -0.5), float2(0.5, -0.5), float2(0.5, 0.5), float2(-0.5, -0.5), float2(0.5, 0.5), float2(-0.5, 0.5) };
        float2 position = corners[vid];
        float4 seed = seeds[iid];
        float cycles = floor(2800.0 + seed.w * 1400.0); // whole falls an hour, so the hourly wrap of time is not seen
        float3 p = U.origin.xyz + float3(seed.x, fract(seed.y - U.origin.w / 3600.0 * cycles), seed.z) * U.box.xyz;
        p.x += (p.y - U.origin.y) * 0.06; // a little wind
        p.y += position.y * (0.25 + 0.3 * seed.w);
        p.x += position.y * (0.25 + 0.3 * seed.w) * 0.06;
        float4 world = U.model * float4(p, 1.0);
        world.x += position.x * U.box.w; // the eye never turns, so across the view is across the world
        NoirRainOut o;
        o.position = F.viewProj * world;
        o.a = (0.35 + 0.65 * fract(seed.w * 5.7)) * (1.0 - abs(position.y) * 2.0);
        return o;
    }

    fragment float4 noirRainFragment(NoirRainOut in [[stage_in]], constant NoirRainU& U [[buffer(1)]]) {
        return float4(U.colour.rgb * in.a, 1.0);
    }

    struct NoirSmokeU {
        float4x4 model;
        float4 colour;          // rgb, w = seconds, wrapped hourly
    };

    struct NoirSmokeOut { float4 position [[position]]; float2 uv; };

    /// A plane 0.22 x 0.9 standing on the cigarette's end.
    vertex NoirSmokeOut noirSmokeVertex(uint vid [[vertex_id]], constant PassU& F [[buffer(1)]], constant NoirSmokeU& U [[buffer(2)]]) {
        const float2 corners[6] = { float2(0.0, 0.0), float2(1.0, 0.0), float2(1.0, 1.0), float2(0.0, 0.0), float2(1.0, 1.0), float2(0.0, 1.0) };
        float2 uv = corners[vid];
        NoirSmokeOut o;
        o.position = F.viewProj * (U.model * float4((uv.x - 0.5) * 0.22, uv.y * 0.9, 0.0, 1.0));
        o.uv = uv;
        return o;
    }

    fragment float4 noirSmokeFragment(NoirSmokeOut in [[stage_in]], constant NoirSmokeU& U [[buffer(1)]]) {
        float time = U.colour.w;
        float y = in.uv.y, x = in.uv.x - 0.5;
        float sway = 0.16 * sin(y * 9.0 - time * 1.30027) + 0.09 * sin(y * 17.0 + time * 0.90059) + 0.05 * sin(y * 31.0 - time * 2.0001);
        float w = 0.025 + 0.16 * y;
        float a = exp(-pow((x - sway * y) / w, 2.0)) * (1.0 - y) * (1.0 - y) * smoothstep(0.0, 0.06, y);
        return float4(U.colour.rgb * a, 1.0);
    }

    """
}

final class Office: Skin {
    let world = World()
    let look: Look?
    private let bounce: GI
    var gi: GI? { bounce }
    var cameraLayers: UInt32 { 1 | (1 << UInt32(LAYER.LAMPED)) | (1 << UInt32(LAYER.DETAIL)) | (1 << UInt32(LAYER.PRINT)) }
    var modeLabel: String { "Chapter" }

    private struct Visit { var who: String; var act: String; var t: Float = 0 }
    private struct MouseRun { var pts: [(Float, Float)]; var i: Int; var x: Float; var z: Float; var pause: Float; var bolt: Bool }
    private struct NightSet { let group: Node; let night: NoirParts.Night }
    private struct RainU { var model = matrix_identity_float4x4; var box = V4.zero; var origin = V4.zero; var colour = V4.zero }
    private struct SmokeU { var model = matrix_identity_float4x4; var colour = V4.zero }

    private let ctx: SkinContext
    private let scale: Float
    private let R: NoirParts.Size
    private let root = Group()
    private let parts: NoirParts.Room
    private let P: NoirParts.Plan
    private var board: Node!, calendar: Node!
    private let shadeMat: Material, bulbMat: Material, emberMat: Material
    private let door = Group()
    private let doorGlass: NoirPrint.DoorGlass
    private let paneMat: Material
    private var nights: [NightSet] = []
    private var fan: Node!, hour: Node!, minute: Node!, handset: Node!
    private var handsetHome = V4.zero
    private var envelope: Node!
    private var envelopeAt: Float = 0
    private let gemMat: Material
    private var gem: Node!
    private var smoke: Node!
    private var smokeColour = V3.zero
    private var mouse: Node!
    private var mouseRun: MouseRun?
    private var mouseDue: Float
    private var moth: Node!
    private var mothFor: Float = 0
    private var mothDue: Float
    private let dust: PCDust
    private let facadeMat: Material, lightsMat: Material, skyMat: Material, trainMat: Material
    private let facadeLights: NoirPrint.FacadeLights
    private let train = Group()
    private var trainX: Float?
    private var rain: Float = 1
    private var rainTarget: Float?
    private var rainU = RainU()
    private let k: Float
    private var street: Light!, lamp: Light!, doorLight: Light!, boardLight: Light!, gemLight: Light!
    private var streetHome = V3.zero
    /// Levels, in candela at the room's own scale: tuned by eye against the screenshots.
    private let tune = (lamp: Float(2.6), street: Float(120), neon: Float(70), sun: Float(900), door: Float(9), sky: Float(16), board: Float(0.3))
    private var shadowFrames = 4

    private let story: NoirStory.Story
    private var lampOn = true
    private var lampLevel: Float = 1
    private var stutter: Float = 0
    private var sign = (on: true, left: Float(2.6), e: true, dirty: false)
    private var rings = 0
    private var ringT: Float = 0
    private var flash: Float = 0
    private var flashes: [Float] = []
    private var police: Float = 0, watcher: Float = 0
    private var visit: Visit?
    private var rattle: Float = 0
    private var passerDue: Float
    private var corridor: Float = 1
    private var paneDirty = true
    private var hadFigures = false
    private var time: Float = 0
    private var eyeSpeed: Float = 0
    private var lastEye: V3?
    private var sunMoving = false
    private var cycle = -1

    init(_ ctx: SkinContext) {
        self.ctx = ctx
        let width = ctx.width, height = ctx.height
        let ROOM = NoirParts.ROOM

        let sc = min(height / ROOM.h, width / ROOM.minW)
        scale = sc
        let R = NoirParts.Size(w: width / sc, h: height / sc, d: ROOM.d)
        self.R = R
        let root = self.root
        root.scale = V3(sc, sc, sc)
        root.position = V3(-width / 2, -height / 2, -R.d * sc)
        look = Look(ao: Look.AO(radius: 0.22 * sc, intensity: 1), bloom: Look.Bloom(strength: 0.38, radius: 0.6, threshold: 0.9), exposure: 1.25, vignette: 0.36)

        let lo = V3(-width / 2, -height / 2, -R.d * sc), hi = V3(width / 2, height / 2, 0)
        let gi = GI(min: lo, max: hi, counts: (max(7, Int((R.w / 0.6).rounded())), 5, 6),
                    reflectBoxMax: V3(width / 2, height / 2, 0.3 * sc),
                    // The lamps' own glowing parts are left out of the reflection cube as well as the probes: each has a real
                    // lamp, whose highlight is shadowed properly, and the cube's copy of the green shade showed on walls the
                    // desk hides it from.
                    probeLayers: [0], envLayers: [0, LAYER.DETAIL, LAYER.PRINT])
        bounce = gi

        // --- Materials ---
        // three.js stops the inverse-square law at 10 cm (it clamps the squared distance at 0.01), which is right
        // for rooms in metres and wrong for a room 30 cm tall: every lamp nearer than a metre of the miniature
        // lit as if it were a metre away, and the desk lamp threw no pool. Here the clamp is at 3 mm.
        func std(_ m: Material) -> Material { m.nearLights = true; return gi.patch(m) }
        typealias Entry = (material: Material, tile: Float)
        func scanned(_ key: String, _ color: Int, normalScale: Float? = nil, metalness: Float = 0, side: Side = .front) -> Entry {
            let m = Material(color: rgb(color), metalness: metalness, map: Tex.scan(key, "color"), normalMap: Tex.scan(key, "normal"), roughnessMap: Tex.scan(key, "roughness"), side: side)
            if let normalScale { m.normalScale = V2(normalScale, normalScale) }
            return (std(m), SCANS[key]!)
        }
        func flat(_ color: Int, _ roughness: Float = 0.6, metalness: Float = 0) -> Entry { (std(Material(color: rgb(color), roughness: roughness, metalness: metalness)), 0.5) }
        // The cloth scan is red: the coat and the hats take its weave (normal and roughness) and a colour of their own.
        func cloth(_ color: Int) -> Entry {
            (std(Material(color: rgb(color), normalMap: Tex.scan("cloth", "normal"), roughnessMap: Tex.scan("cloth", "roughness"))), SCANS["cloth"]!)
        }
        let glassMat = std(Material(color: rgb(0xcfd8d8), roughness: 0.06, side: .double, transparent: true, opacity: 0.4))
        let M: [String: Entry] = [
            "floor": scanned("floor", 0x8a7462), "wall": scanned("plaster", 0x8f9483, normalScale: 0.35), "ceiling": scanned("plaster", 0xa9a696, normalScale: 0.35),
            "dado": scanned("plaster", 0x3a3f39, normalScale: 0.35), "wood": scanned("wood", 0x7a5236), "woodLight": scanned("woodLight", 0xa98c66),
            "frame": scanned("woodLight", 0x5d5a4c), "leather": scanned("leather", 0x6b2a20),
            "coat": cloth(0x8a7a5c), "coatBelt": cloth(0x6f6148), "hat": cloth(0x3a3632),
            "carpet": scanned("carpet", 0x7a2a26), "carpetEdge": scanned("carpet", 0x2c1a14),
            "paper": scanned("paper", 0xe6e0cf), "manila": scanned("paper", 0xc29a58), "money": scanned("paper", 0x6f8f62),
            "cabinet": scanned("paint", 0x5b6a56, metalness: 0.35), "bin": scanned("paint", 0x4a5548, metalness: 0.35, side: .double),
            "safe": scanned("paint", 0x1e2622, metalness: 0.5), "iron": scanned("paint", 0xb9b199, metalness: 0.1),
            "slat": scanned("paint", 0xc9c2a8, metalness: 0.05), "tape": flat(0x8b8468, 0.9), "cork": flat(0x7b5a38, 0.95), "felt": flat(0x1a2a22, 0.95),
            "steel": flat(0xb6babf, 0.35, metalness: 1), "brass": flat(0xb08d4f, 0.33, metalness: 1), "bakelite": flat(0x0c0c0d, 0.28), "void": flat(0x050505, 0.9),
            "china": flat(0xe9e6dd, 0.25), "amber": flat(0x5a2c0a, 0.08), "glass": (glassMat, 0.5),
            "bookRed": flat(0x5c1f1a, 0.7), "bookGreen": flat(0x23382a, 0.7), "bookBlue": flat(0x1f2c44, 0.7), "bookTan": flat(0x8a7350, 0.75),
        ]

        // --- The room ---
        let batch = Batch()
        let room = NoirParts.buildRoom(batch, R)
        parts = room; P = room.plan
        for mesh in batch.build(M) { root.add(mesh) }
        let P = room.plan

        // Flat printed things.
        @discardableResult func plane(_ key: String, _ w: Float, _ h: Float, _ pos: V3, _ rot: V3, round: Bool = false, metal: Bool = false, parent: Node? = nil) -> Node {
            let geo = round ? Geometry.circle(radius: w / 2, segments: 48) : Geometry.plane(w, h)
            let mesh = Node(geo, std(Material(roughness: metal ? 0.35 : 0.85, metalness: metal ? 0.9 : 0, map: printed(key))))
            mesh.position = pos; mesh.setRotation(rot.x, rot.y, rot.z, order: "YXZ")
            mesh.setLayer(LAYER.PRINT); mesh.receiveShadow = true
            (parent ?? root).add(mesh)
            return mesh
        }
        for p in room.prints { plane(p.key, p.w, p.h, p.pos, p.rot, round: p.round, metal: p.metal) }
        board = plane("board0", room.board.w, room.board.h, room.board.pos, .zero)
        calendar = plane("cal0", room.calendar.w, room.calendar.h, room.calendar.pos, room.calendar.rot)

        // Things that give light: the lamp's shade and bulb, the cigarette's end.
        let shade = std(Material(color: rgb(0x0f3a22), roughness: 0.15, emissive: .zero, side: .double))
        let bulb = Material.basic(color: .zero), ember = Material.basic(color: .zero)
        shadeMat = shade; bulbMat = bulb; emberMat = ember
        func glowMesh(_ list: [MeshData], _ group: String, _ parent: Node) {
            let mesh = Node(mesh: pcMerge(list).upload(), material: group == "shade" ? shade : group == "bulb" ? bulb : ember)
            mesh.setLayer(LAYER.LAMPED); mesh.castShadow = group == "shade" // none of them is drawn for the probes: each has a lamp that is its light
            parent.add(mesh)
        }
        var glowGroups: [String: [MeshData]] = [:], glowOrder: [String] = []
        for e in room.glow { if glowGroups[e.group] == nil { glowGroups[e.group] = []; glowOrder.append(e.group) }; glowGroups[e.group]!.append(e.geo) }
        for group in glowOrder { glowMesh(glowGroups[group]!, group, root) }

        // --- The door, on its hinge ---
        door.position = P.door.hinge; door.rotation.y = P.door.ry
        let doorBatch = Batch(), doorPane = NoirParts.buildDoor(doorBatch)
        for mesh in doorBatch.build(M) { door.add(mesh) }
        doorGlass = NoirPrint.DoorGlass()
        paneMat = Material.basic(color: V3(1.5, 1.5, 1.5), map: doorGlass.texture)
        let pane = Node(Geometry.plane(doorPane.w, doorPane.h), paneMat)
        pane.position = doorPane.pos
        door.add(pane)
        root.add(door)

        // --- The nights ---
        for n in NoirStory.CHAPTERS.indices {
            let group = Group(), b = Batch(), night = NoirParts.buildNight(b, R, n)
            for mesh in b.build(M) { group.add(mesh) }
            for p in night.prints { plane(p.key, p.w, p.h, p.pos, p.rot, round: p.round, metal: p.metal, parent: group) }
            let embers = night.glow.filter { $0.group == "ember" }
            if !embers.isEmpty { glowMesh(embers.map(\.geo), "ember", group) }
            group.visible = false
            root.add(group)
            nights.append(NightSet(group: group, night: night))
        }

        // --- What moves ---
        @discardableResult func detail(_ mesh: Node, _ parent: Node? = nil) -> Node { mesh.setLayer(LAYER.DETAIL); (parent ?? root).add(mesh); return mesh }
        // The ceiling fan.
        var blades: [MeshData] = []
        for i in 0..<4 { blades.append(Geometry.box(0.62, 0.012, 0.14).translated(V3(0.42, 0, 0)).rotatedX(0.2).rotatedY(Float(i) * .pi / 2)) }
        blades.append(Geometry.cylinder(top: 0.11, bottom: 0.11, height: 0.07, radialSegments: 24))
        fan = detail(Node(pcMerge(blades), M["wood"]!.material))
        fan.position = P.fan
        // The clock's hands.
        func hand(_ len: Float, _ w: Float) -> Node {
            let m = detail(Node(Geometry.box(w, len, 0.004).translated(V3(0, len * 0.4, 0)), M["bakelite"]!.material))
            m.position = room.clock
            return m
        }
        hour = hand(0.1, 0.016); minute = hand(0.15, 0.01); minute.position.z += 0.005
        // The telephone's handset.
        let hs = [Geometry.cylinder(top: 0.014, bottom: 0.014, height: 0.17, radialSegments: 10).rotatedZ(.pi / 2),
                  Geometry.cylinder(top: 0.032, bottom: 0.026, height: 0.035, radialSegments: 14).translated(V3(-0.095, -0.012, 0)),
                  Geometry.cylinder(top: 0.032, bottom: 0.026, height: 0.035, radialSegments: 14).translated(V3(0.095, -0.012, 0))]
        handset = detail(Node(pcMerge(hs), M["bakelite"]!.material))
        handsetHome = room.handset
        handset.position = V3(room.handset.x, room.handset.y, room.handset.z); handset.rotation.y = room.handset.w
        // Monday's envelope.
        envelope = detail(Node(Geometry.box(0.24, 0.004, 0.12), M["paper"]!.material))
        envelope.visible = false
        // Thursday's sapphire.
        gemMat = Material.basic(color: .zero)
        gem = detail(Node(Geometry.octahedron(radius: 0.035, detail: 0).scaled(1, 0.75, 1), gemMat))
        gem.visible = false
        // A mouse, and a moth for the lamp.
        var mouseParts = [Geometry.sphere(radius: 1, widthSegments: 12, heightSegments: 8).scaled(0.026, 0.024, 0.05),
                          Geometry.sphere(radius: 1, widthSegments: 8, heightSegments: 6).scaled(0.015, 0.014, 0.022).translated(V3(0, 0.004, 0.055)),
                          Geometry.cylinder(top: 0.0025, bottom: 0.001, height: 0.09, radialSegments: 5).rotatedX(.pi / 2).translated(V3(0, -0.008, -0.09))]
        for s in [Float(-1), 1] { mouseParts.append(Geometry.sphere(radius: 0.009, widthSegments: 6, heightSegments: 5).translated(V3(s * 0.012, 0.018, 0.045))) }
        mouse = detail(Node(pcMerge(mouseParts), std(Material(color: rgb(0x4a4540), roughness: 0.9))))
        mouse.visible = false; mouseDue = rnd(40, 100)
        var wing = MeshData()
        wing.positions = [V3(0, 0, 0), V3(0.022, 0.012, 0.008), V3(0.02, -0.01, -0.006), V3(0, 0, 0), V3(-0.022, 0.012, 0.008), V3(-0.02, -0.01, -0.006)]
        wing.normals = [V3](repeating: V3(0, 0, 1), count: 6); wing.uvs = [V2](repeating: .zero, count: 6); wing.indices = [0, 1, 2, 3, 4, 5]
        moth = detail(Node(wing, Material.basic(color: .zero, side: .double)))
        moth.visible = false; mothDue = rnd(30, 90)
        // Dust in the light.
        dust = PCDust(PCLayout(w: R.w, h: R.h, d: R.d), ctx.lowPower ? 160 : 320, 0.8)
        detail(dust.mesh)

        // --- Outside the window ---
        @discardableResult func outside(_ geo: MeshData, _ mat: Material, _ x: Float, _ y: Float, _ z: Float, _ layer: Int = 0) -> Node {
            let m = Node(geo, mat); m.position = V3(x, y, z); m.setLayer(layer); root.add(m); return m
        }
        let win = P.win, F = NoirPrint.FACADE
        facadeMat = Material.basic(map: printed("facade"))
        outside(Geometry.plane(Float(F.w), Float(F.h)), facadeMat, win.cx, 1.5, -9)
        facadeLights = NoirPrint.FacadeLights()
        lightsMat = Material.basic(map: facadeLights.texture, transparent: true, blending: .additive, depthWrite: false)
        outside(Geometry.plane(Float(F.w), Float(F.h)), lightsMat, win.cx, 1.5, -8.98)
        skyMat = Material.basic(color: .zero, side: .back)
        world.add(Node(Geometry.sphere(radius: 3.2, widthSegments: 24, heightSegments: 12), skyMat))
        // The elevated train: three dark cars and their lit windows.
        trainMat = Material.basic(color: .zero, map: printed("train"))
        for i in 0..<3 {
            let car = Node(Geometry.box(14.4, 2.7, 0.2), Material.basic(color: rgb(0x0b0c0e)))
            car.position = V3(Float(i) * 15, 1.75, 0); car.setLayer(LAYER.DETAIL); train.add(car)
            var geo = Geometry.plane(13.6, 0.8)
            geo.uvs = geo.uvs.map { V2($0.x * 2, $0.y) }
            let w = Node(geo, trainMat); w.position = V3(Float(i) * 15, 2.05, 0.11); w.setLayer(LAYER.DETAIL); train.add(w)
        }
        train.position = V3(0, 0, -4.6); train.visible = false
        root.add(train)
        passerDue = rnd(50, 110)
        k = sc * sc // candela in the room's own metres -> the miniature's

        // --- The story ---
        let mode = ctx.mode.lowercased()
        let start = max(0, NoirStory.CHAPTERS.firstIndex { $0.key == mode || $0.title.lowercased() == mode } ?? 0)
        story = NoirStory.Story(start)

        // Smoke off the cigarette.
        smoke = detail(Node("smoke"))
        smoke.visible = false
        smoke.draw = { [unowned self] c, model in
            var u = SmokeU(model: model, colour: V4(self.smokeColour, self.time.truncatingRemainder(dividingBy: 3600)))
            c.use("noirSmokeVertex", "noirSmokeFragment", blend: .additive, depthWrite: false)
            c.encoder.setVertexBytes(&u, length: MemoryLayout<SmokeU>.stride, index: 2)
            c.encoder.setFragmentBytes(&u, length: MemoryLayout<SmokeU>.stride, index: 1)
            c.encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }
        // Rain.
        let n = ctx.lowPower ? 500 : 1100
        let seeds = GPU.shared.buffer((0..<n).map { _ in V4(Float(Rand.unit()), Float(Rand.unit()), Float(Rand.unit()), Float(Rand.unit())) })
        rainU.box = V4(14, 9, 8, 0.012 * sc)
        rainU.origin = V4(win.cx - 7, -2.5, -8.6, 0)
        let rainNode = detail(Node("rain"))
        rainNode.draw = { [unowned self] c, model in
            var u = self.rainU
            u.model = model
            c.use("noirRainVertex", "noirRainFragment", blend: .additive, depthWrite: false)
            c.encoder.setVertexBuffer(seeds, offset: 0, index: 0)
            c.encoder.setVertexBytes(&u, length: MemoryLayout<RainU>.stride, index: 2)
            c.encoder.setFragmentBytes(&u, length: MemoryLayout<RainU>.stride, index: 1)
            c.encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: n)
        }
        // The window's glass: there to catch a reflection.
        let glass = detail(Node(Geometry.plane(room.glass.w, room.glass.h),
                                std(Material(color: rgb(0x0a1014), roughness: 0.04, metalness: 0, transparent: true, opacity: 0.16)).with { $0.depthWrite = false }))
        glass.position = room.glass.pos

        // --- Lamps ---
        let street = Light.spot(rgb(0xffffff), 0, distance: 0, angle: 0.3, penumbra: 0.3, decay: 2)
        street.castShadow = true; street.shadowMapSize = ctx.lowPower ? 1024 : 2048
        street.shadowNear = 1.5 * sc; street.shadowFar = 16 * sc; street.shadowBias = -0.0002; street.shadowNormalBias = 0.008 * sc // a larger bias let the sun in along the top of the walls
        streetHome = V3(win.cx + 1.2, win.cy + 2.5, -4.6)
        street.position = streetHome; street.target.position = V3(win.cx - 0.3, 0.9, 1.6)
        root.add(street, street.target); self.street = street
        let lamp = Light.spot(rgb(0xffc98a), 0, distance: 6 * sc, angle: 1.2, penumbra: 0.8, decay: 2)
        lamp.castShadow = true; lamp.shadowMapSize = 1024
        lamp.shadowNear = 0.03 * sc; lamp.shadowFar = 6 * sc; lamp.shadowBias = -0.001; lamp.shadowNormalBias = 0.004 * sc
        lamp.position = room.lampLight; lamp.target.position = V3(room.lampLight.x, 0, room.lampLight.z + 0.12)
        root.add(lamp, lamp.target); self.lamp = lamp
        // The corridor's light through the frosted pane: wide and soft. It has a shadow map too: without one the
        // floor behind the filing cabinets and the coat stand shone as if nothing stood between it and the door.
        let glow = Light.spot(rgb(0xffc37a), 0, distance: 7 * sc, angle: 1.15, penumbra: 1, decay: 2)
        glow.castShadow = true; glow.shadowMapSize = 1024
        glow.shadowNear = 0.04 * sc; glow.shadowFar = 7 * sc; glow.shadowBias = -0.0015; glow.shadowNormalBias = 0.008 * sc
        glow.position = P.onChamfer(0, 1.55, 0.07); glow.target.position = P.onChamfer(0, 0.9, 2.5)
        root.add(glow, glow.target); doorLight = glow
        let pic = Light.spot(rgb(0xffd29a), 0, distance: 4 * sc, angle: 1.05, penumbra: 0.9, decay: 2)
        pic.position = room.boardLight; pic.target.position = V3(room.boardLight.x, room.board.pos.y - 0.25, 0.02)
        root.add(pic, pic.target); boardLight = pic
        // The sapphire's own light, on Thursday: a cone out through the safe's doorway and nowhere else. (As a
        // point lamp with no shadow map it shone through the safe's steel onto the floor behind it.)
        let gemLight = Light.spot(rgb(0x3f7dff), 0, distance: 1.8 * sc, angle: 0.68, penumbra: 0.6, decay: 2)
        gemLight.position = P.onSafe(0, 0.5, -0.03); gemLight.target.position = P.onSafe(0, 0.3, 1.5)
        root.add(gemLight, gemLight.target); self.gemLight = gemLight

        world.add(root)
        world.shadowAutoUpdate = false

        showNight(start)
        light(0)
    }

    // MARK: - The story's hooks

    var modeName: String? { story.chapter.title }

    /// On to the next night; returns the title of the one that is coming.
    func cycleMode() -> String? {
        handle(story.skip())
        let CH = NoirStory.CHAPTERS
        return CH[(story.index + (story.phase == .lapse && !story.swapped ? 1 : 0)) % CH.count].title
    }

    /// Puts the room in the state night `n` finds it in.
    private func showNight(_ n: Int) {
        for (i, night) in nights.enumerated() { night.group.visible = i == n }
        let night = nights[n].night
        board.material!.map = printed("board\(n)")
        calendar.material!.map = printed("cal\(n)")
        gem.visible = night.gem != nil; if let g = night.gem { gem.position = g }
        smoke.visible = night.smoke != nil; if let s = night.smoke { smoke.position = s }
        envelope.visible = false; envelopeAt = 0
        doorGlass.damage = n == 2 ? 1 : n == 3 ? 2 : 0
        paneDirty = true
        visit = nil; rings = 0; police = 0; watcher = 0; rain = n == 0 ? 1 : rain
        if n == 0 { rainTarget = 1 }
        lampOn = true
        shadowFrames = 4
        bounce.rush(2)
    }

    private func handle(_ events: [NoirStory.Event]) {
        for e in events {
            switch e {
            case let .night(index): ctx.say(NoirStory.CHAPTERS[index].caption)
            case let .chapter(index): showNight(index)
            case .lapse: visit = nil; rings = 0; police = 0
            case let .beat(what, rings, who, act): beat(what, rings: rings, who: who, act: act)
            }
        }
    }

    private func beat(_ what: String, rings: Int = 0, who: String = "", act: String = "") {
        switch what {
        case "ring": self.rings = rings; ringT = 0
        case "train": trainX = -52
        case "visitor": visit = Visit(who: who, act: act)
        case "lightning": flashes = [0, 0.16, 0.26 + Float(Rand.unit()) * 0.4]
        case "watcher": watcher = 24
        case "flicker": stutter = 2.2
        case "police": police = 46
        case "dry": rainTarget = 0
        default: break
        }
    }

    /// Starts something by name (for the test flag): a beat's name, or a visitor's.
    @discardableResult func trigger(_ nameIn: String?) -> String? {
        let names = ["train", "passer", "lightning", "ring", "client", "heavy", "watcher", "police", "mouse", "moth"]
        var name = nameIn ?? ""
        if nameIn == nil { cycle = (cycle + 1) % names.count; name = names[cycle] }
        switch name {
        case "ring": beat("ring", rings: 3)
        case "client": visit = Visit(who: "client", act: "envelope")
        case "heavy": visit = Visit(who: "heavy", act: "handle")
        case "passer": visit = Visit(who: "passer", act: "pass")
        case "escort": visit = Visit(who: "escort", act: "pass")
        case "mouse": mouseDue = 0
        case "moth": mothDue = 0
        default:
            if names.contains(name) { beat(name) } else { return nil }
        }
        return name
    }

    /// A click: the lights' switch (the desk lamp and the picture light over the board).
    func knock() { lampOn.toggle(); bounce.rush(1) }

    // MARK: - Every frame

    func step(_ dt: Float, _ time: Float, _ eye: V3) {
        self.time = time
        if let last = lastEye, dt > 0 { eyeSpeed += (simd_distance(eye, last) / dt - eyeSpeed) * min(1, dt * 8) }
        lastEye = eye
        handle(story.step(Double(dt)))
        let night = story.phase == .night

        // The fan, the clock.
        fan.rotation.y += 1.1 * dt
        let clock = story.clock
        hour.rotation.z = -Float(clock.truncatingRemainder(dividingBy: 12) / 12) * .pi * 2
        minute.rotation.z = -Float(clock.truncatingRemainder(dividingBy: 1)) * .pi * 2

        // The telephone.
        var jump: Float = 0
        if rings > 0 { ringT += dt; if ringT > 3 { ringT = 0; rings -= 1 }; jump = ringT < 1.3 ? 1 : 0 }
        let h = handsetHome
        handset.position = V3(h.x + jump * 0.004 * sin(time * 71), h.y + jump * 0.006 * abs(sin(time * 53)), h.z)
        handset.rotation = V3(0, h.w + jump * 0.03 * sin(time * 61), jump * 0.05 * sin(time * 47))

        // The hotel's sign: on for a while, off for a moment, and its E is on its way out.
        sign.left -= dt
        if sign.left <= 0 { sign.on.toggle(); sign.left = sign.on ? rnd(2.2, 3.4) : rnd(0.7, 1.3); sign.dirty = true }
        if Float(Rand.unit()) < dt * 1.2 { sign.e = !sign.e || Rand.unit() < 0.7; sign.dirty = true }
        let watching = watcher > 0
        watcher -= dt
        if sign.dirty || watching != facadeLights.watcher {
            sign.dirty = false
            facadeLights.draw(watching, sign.on ? [true, true, true, sign.e, true] : [false, false, false, false, false])
        }

        // Lightning, the patrol car, the train.
        flash = max(0, flash - dt * 7)
        flashes = flashes.map { $0 - dt }.filter { t in if t <= 0 { flash = 1; return false }; return true }
        police = max(0, police - dt)
        if let x = trainX {
            let nx = x + 15 * dt
            trainX = nx
            train.visible = true; train.position.x = nx
            if nx > R.w + 30 { trainX = nil; train.visible = false }
        }
        rain += ((rainTarget ?? 1) - rain) * min(1, dt * 0.25)

        stepDoor(dt, night)
        stepCreatures(dt, night)
        light(dt)
    }

    /// Whoever is in the corridor, and what the door does about it.
    private func stepDoor(_ dt: Float, _ night: Bool) {
        if night && visit == nil { passerDue -= dt; if passerDue <= 0 { passerDue = rnd(70, 160); visit = Visit(who: "passer", act: "pass") } }
        typealias Figure = NoirPrint.Figure
        var figures: [Figure] = []
        rattle = max(0, rattle - dt * 5)
        if var v = visit {
            v.t += dt
            visit = v
            let t = v.t, bob = 0.012 * sin(t * 6)
            func arrive(_ f: inout Figure, _ T: Float) { f.x = Double(-1.15 * (1 - smooth(t / T))); f.near = Double(0.3 + 0.62 * smooth(t / T)) }
            func leave(_ f: inout Figure, _ t0: Float, _ T: Float) { let u = smooth((t - t0) / T); f.x = Double(1.25 * u); f.near = Double(0.92 - 0.6 * u) }
            if v.act == "pass" {
                let x = -1.3 + t * 0.42 + bob
                if v.who == "escort" {
                    figures += [Figure(kind: "cop", x: Double(x - 0.42), near: 0.5), Figure(kind: "client", x: Double(x), near: 0.56), Figure(kind: "cop", x: Double(x + 0.42), near: 0.5)]
                } else { figures.append(Figure(kind: v.who, x: Double(x), near: 0.5)) }
                if x > 1.9 { visit = nil }
            } else if v.act == "envelope" {
                var f = Figure(kind: v.who, x: Double(bob * (t < 3 || t > 12 ? 1 : 0)), near: 0.92, bend: 0, fist: 0)
                if t < 3 { arrive(&f, 3) }
                else if t < 5.4 {
                    let p = ((t - 3.4) * 2.2).truncatingRemainder(dividingBy: 1)
                    f.fist = t > 3.4 && p < 0.5 ? 1 : 0.3
                    if t > 3.4 && p < 0.08 && rattle < 0.2 { rattle = 1 }
                } else if t > 8.5 && t < 11.5 {
                    f.bend = Double(smooth((t - 8.5) / 1) * (1 - smooth((t - 10.6) / 0.9)))
                    envelopeAt = max(envelopeAt, smooth((t - 9.4) / 1.1))
                } else if t > 12 { leave(&f, 12, 3.2) }
                figures.append(f)
                if t > 15.2 { visit = nil }
            } else if v.act == "handle" {
                var f = Figure(kind: v.who, x: 0.05, near: 0.95)
                if t < 3.2 { arrive(&f, 3.2) }
                else if t < 7 { if (t > 3.8 && t < 4.5) || (t > 5.1 && t < 5.6) || (t > 6.2 && t < 6.9) { rattle = 1 } }
                else if t > 9.5 { leave(&f, 9.5, 3) }
                figures.append(f)
                if t > 12.5 { visit = nil }
            } else if v.act == "loiter" {
                var f = Figure(kind: v.who, x: Double(0.03 * sin(t * 0.7)), near: 0.8)
                if t < 4.5 { arrive(&f, 4.5); f.near *= 0.87 } else if t > 14 { leave(&f, 14, 3.5) }
                figures.append(f)
                if t > 17.5 { visit = nil }
            }
        }
        door.rotation.y = P.door.ry + rattle * 0.012 * sin(time * 55)
        // Monday's envelope, coming under the door.
        envelope.visible = story.index == 0 && envelopeAt > 0.01
        if envelope.visible, let env = nights[0].night.envelope {
            let a = envelopeAt
            envelope.position = V3(env.from.x + (env.to.x - env.from.x) * a, env.from.y, env.from.z + (env.to.z - env.from.z) * a)
            envelope.rotation.y = env.ry
        }
        if !figures.isEmpty || hadFigures || paneDirty || abs(Double(corridor) - doorGlass.light) > 0.02 {
            doorGlass.draw(figures, doorGlass.damage, Double(corridor))
            hadFigures = !figures.isEmpty; paneDirty = false
        }
    }

    /// The mouse along the skirting, the moth round the lamp.
    private func stepCreatures(_ dt: Float, _ night: Bool) {
        let hole = parts.hole
        mouseDue -= dt
        if night && mouseRun == nil && mouseDue <= 0 {
            mouseDue = rnd(90, 240)
            let far = (P.desk.x + 1.15, P.desk.z + 0.62)
            mouseRun = MouseRun(pts: [(hole.x, 0.05), (hole.x - 0.1, 0.5), (P.desk.x + 1.2, P.desk.z - 0.3), far, (P.desk.x + 1.2, P.desk.z - 0.3), (hole.x - 0.1, 0.5), (hole.x, 0.03)],
                                i: 1, x: hole.x, z: 0.05, pause: 0, bolt: false)
        }
        mouse.visible = mouseRun != nil
        if var m = mouseRun {
            if eyeSpeed > 0.6 && !m.bolt { m.bolt = true; m.i = max(m.i, 4); m.pause = 0 }
            let (tx, tz) = m.pts[m.i], d = hypot(tx - m.x, tz - m.z)
            var done = false
            if m.pause > 0 { m.pause -= dt } else {
                let stepLen = min(d, (m.bolt ? 2.6 : 1.1) * dt)
                if d > 1e-4 { m.x += (tx - m.x) / d * stepLen; m.z += (tz - m.z) / d * stepLen; mouse.rotation.y = atan2(tx - m.x, tz - m.z) }
                if d < 0.01 {
                    m.i += 1
                    if m.i == 4 && !m.bolt { m.pause = rnd(2, 5) } else if !m.bolt { m.pause = rnd(0.1, 0.7) }
                    if m.i >= m.pts.count { done = true }
                }
            }
            mouse.position = V3(m.x, 0.024, m.z)
            mouseRun = done ? nil : m
        }
        mothDue -= dt
        if night && lampLevel > 0.5 && mothFor <= 0 && mothDue <= 0 { mothDue = rnd(80, 200); mothFor = rnd(14, 30) }
        mothFor -= dt
        moth.visible = mothFor > 0 && lampLevel > 0.3
        if moth.visible {
            let t = time, L = parts.lampLight, r = 0.16 + 0.07 * sin(t * 1.7)
            moth.position = V3(L.x + cos(t * 3.1) * r, L.y - 0.08 + 0.08 * sin(t * 4.3), L.z + sin(t * 3.1) * r * 0.8)
            moth.rotation = V3(0.5 * sin(t * 5), -t * 3.1, 0)
            moth.scale = V3(1, 0.25 + 0.75 * abs(sin(t * 38)), 1)
            moth.material!.color = V3(0.9, 0.7, 0.45) * lampLevel
        }
    }

    /// Every lamp's level and colour for the moment.
    private func light(_ dt: Float) {
        let dl = story.phase == .lapse ? NoirStory.daylight(story.lapse) : (night: 1.0, sun: 0.0, arc: 0.0)
        let d = (night: Float(dl.night), sun: Float(dl.sun), arc: Float(dl.arc))
        let win = P.win, t = time
        // The desk lamp.
        stutter = max(0, stutter - dt)
        let flick: Float = stutter > 0 ? (sin(t * 43) * sin(t * 17) > 0.1 ? 1 : 0.12) : 1
        let want = (lampOn ? 1 : 0) * d.night * flick
        lampLevel += (want - lampLevel) * (dt > 0 ? min(1, dt * 14) : 1)
        let L = lampLevel
        lamp.intensity = tune.lamp * k * L
        boardLight.intensity = tune.board * k * L // on the same switch as the desk lamp: its tube goes dark with it, so its light must too
        shadeMat.emissive = V3(0.05, 0.75, 0.3) * (0.95 * L)
        bulbMat.color = V3(3.2, 2.5, 1.5) * L
        emberMat.color = V3(3.5, 0.9, 0.15) * (0.6 + 0.4 * sin(t * 0.7))
        // The corridor.
        corridor = 0.2 + 0.8 * max(d.night, d.sun)
        doorLight.intensity = tune.door * k * corridor
        // The street: its lamp, the sign, lightning, the patrol car; or the sun.
        let neon: Float = sign.on ? d.night : 0
        var sum = V3.zero
        func add(_ r: Float, _ g: Float, _ b: Float, _ level: Float) { sum += V3(r, g, b) * level }
        add(0.5, 0.68, 1.0, tune.street * d.night)
        add(1.0, 0.1, 0.16, tune.neon * neon)
        add(1.0, 0.82, 0.62, tune.sun * d.sun)
        add(0.8, 0.88, 1.0, 900 * flash)
        if police > 0 {
            let p = sin(t * 8.5), fade = ramp(0, 2, police) * d.night
            add(1, 0.04, 0.04, 90 * max(0, p) * fade); add(0.08, 0.16, 1, 110 * max(0, -p) * fade)
        }
        if let x = trainX {
            let q = (x + 22 - win.cx) / 24
            let near = exp(-(q * q))
            add(1.0, 0.8, 0.5, 50 * near * (0.6 + 0.4 * sin(x * 2.2)) * d.night)
        }
        let level = max(sum.x, sum.y, sum.z, 1e-6)
        street.color = sum / level
        street.intensity = level * k
        if d.sun > 0.001 {
            let az = d.arc * 0.95, el = 0.42 + 0.3 * cos(d.arc * .pi / 2)
            street.position = V3(win.cx + sin(az) * cos(el) * 7, win.cy + sin(el) * 7, -cos(az) * cos(el) * 7)
            street.target.position = V3(win.cx - sin(az) * 1.6, 0.9, 1.6)
            sunMoving = true
        } else if sunMoving {
            sunMoving = false
            street.position = streetHome; street.target.position = V3(win.cx - 0.3, 0.9, 1.6)
            shadowFrames = 3
        }
        // What is seen out there.
        let dayTint = 0.95 * d.sun, f = flash
        facadeMat.color = V3(0.045 + dayTint + 0.5 * f + 0.05 * neon, 0.05 + dayTint * 0.95 + 0.52 * f, 0.07 + dayTint * 0.9 + 0.6 * f)
        let lit = 2.2 * d.night
        lightsMat.color = V3(lit, lit, lit)
        skyMat.color = V3(0.008 * tune.sky + 0.55 * d.sun + 1.2 * f, 0.012 * tune.sky + 0.7 * d.sun + 1.3 * f, 0.024 * tune.sky + 0.95 * d.sun + 1.6 * f)
        trainMat.color = V3(2.2, 2.2, 2.2)
        rainU.origin.w = t.truncatingRemainder(dividingBy: 3600)
        let rc = V3(0.05 + 0.12 * neon + 0.5 * d.sun + 0.8 * f, 0.07 + 0.01 * neon + 0.5 * d.sun + 0.85 * f, 0.1 + 0.02 * neon + 0.55 * d.sun + 1.0 * f) * (rain * 0.55)
        rainU.colour = V4(rc, 0)
        paneMat.color = V3(1.5, 1.5, 1.5)
        gemMat.color = V3(0.15, 0.5, 3.4) * (0.75 + 0.25 * sin(t * 2.3) + (sin(t * 7.1) > 0.96 ? 1.5 : 0))
        gem.rotation.y = t * 0.4
        gemLight.intensity = gem.visible ? 0.1 * k * (0.8 + 0.2 * sin(t * 2.3)) : 0
        smokeColour = V3(0.5, 0.42, 0.3) * (0.5 * L + 0.02 * level / 40)
        // Dust: in the lamp's pool, and in the light from the window.
        dust.time = t.truncatingRemainder(dividingBy: 3600)
        dust.lampPos[0] = lamp.worldPosition(); dust.lampCol[0] = V3(1, 0.78, 0.5) * (lamp.intensity * 0.012)
        dust.lampPos[1] = V3(win.cx, win.cy - 0.5, 0.9) * scale + root.position
        dust.lampCol[1] = street.color * (level * k * 0.0005)
        dust.ambient = V3(0.0001, 0.0001, 0.0001)
    }

    func update() {
        if shadowFrames > 0 || sunMoving { world.shadowNeedsUpdate = true; shadowFrames -= 1 }
        bounce.update(ctx.lowPower ? 1 : story.phase == .lapse ? 6 : 2)
    }

    func log() {
        let v = visit.map { "\($0.who) at the door (\($0.act), \(String(format: "%.1f", $0.t)) s)" } ?? "nobody at the door"
        print(String(format: "office: %@, %@ %.1f s, clock %.2f; lamp %.2f; sign %@; rain %.2f; %@%@%@%@", story.chapter.title, story.phase == .night ? "night" : "day",
                     story.t, story.clock.truncatingRemainder(dividingBy: 24), lampLevel, sign.on ? "on" : "off", rain, v, trainX != nil ? "; train passing" : "",
                     mouseRun != nil ? "; mouse out" : "", moth.visible ? "; moth" : ""))
    }
}
