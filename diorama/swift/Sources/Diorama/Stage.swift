import Foundation
import simd

// Diorama — the paper theatre skin: a mechanical toy theatre at real size, playing "The Voyage of the Petrel"
// (stage.js).
//
// The screen is the front of a table-top theatre about 55 cm wide: a painted proscenium a couple of
// centimetres behind the glass, a red curtain, and behind that a stage 33 cm deep on which everything is a
// piece of painted card (StageArt.swift) worked from off stage. The sea is four rows of cut waves that slide
// and bob against one another; the ship rides between the second and third; the sun and the moon come up on
// rods; clouds, stars, rain and lightning are let down from the flies; the town slides in from the wings.
// The play (StagePlay.swift) runs five scenes and a curtain, for ever.
//
// It suits the window because a toy theatre is already a stack of flat things at different depths, each
// facing the audience: move your head and the rows of the sea shear past one another, and from the side you
// can see into the wings.
//
// How it is lit: as a stage is. Footlights (a spot from the front edge of the stage, throwing shadows up the
// scenery), a border light from above the proscenium whose colour is the time of day, and a little house
// light on the proscenium's front. All three have shadow maps, redrawn every frame because nothing here
// stands still. The sky cloth is lit from behind: a gradient laid into its emissive map. Bounce, reflections
// and contact shadows are the computer's (GI.swift, the renderer's post stack).

private let DESIGN = (h: Float(0.31), d: Float(0.36), minW: Float(0.47))
private enum LAYER { static let LAMPED = 1, DETAIL = 2 }
private let MM: Float = 0.001
private func smooth(_ x0: Float) -> Float { let x = min(1, max(0, x0)); return x * x * (3 - 2 * x) }
private func ramp(_ a: Float, _ b: Float, _ x: Float) -> Float { min(1, max(0, (x - a) / (b - a))) }
// See the office: three.js stops the inverse-square law at 10 cm, which a table-top scene cannot live with
// (`Material.nearLights`).

/// The sky and the light for each scene, as keys through it: (u, top of the cloth, foot of it, the border
/// light's colour, its level, the footlights' level).
private typealias SkyKey = (u: Float, top: Int, foot: Int, colour: Int, level: Float, foots: Float)
private let SKY: [[SkyKey]] = [
    [(0, 0x141c3c, 0x5a3550, 0x8fa0ff, 0.3, 0.5), (0.35, 0x4d7fc0, 0xf2b98a, 0xffd9b0, 0.8, 0.8), (1, 0x4f9be0, 0xcfe6f2, 0xfff6e6, 1, 1)],
    [(0, 0x3f8fe0, 0xbfe2f2, 0xfff6e6, 1.05, 1), (1, 0x3f8fe0, 0xbfe2f2, 0xfff6e6, 1.05, 1)],
    [(0, 0x3b5a78, 0x9fb0b0, 0xdfe6ea, 0.8, 0.9), (0.2, 0x10151c, 0x2c3a38, 0x8fa6b4, 0.34, 0.45), (0.8, 0x10151c, 0x2c3a38, 0x8fa6b4, 0.34, 0.45),
     (1, 0x2a3550, 0x5c6a78, 0xb0bccb, 0.5, 0.6)],
    [(0, 0x050a20, 0x18294e, 0x7f9aff, 0.3, 0.3), (1, 0x050a20, 0x18294e, 0x7f9aff, 0.3, 0.3)],
    [(0, 0x3a5fa8, 0xf4a860, 0xffcf9a, 0.9, 0.9), (0.5, 0x1c1f4a, 0xb0486a, 0xe69ab0, 0.5, 0.6), (1, 0x070a20, 0x2a2248, 0x8088e6, 0.3, 0.4)],
]

/// The pieces of card from StageArt.swift, painted once for the app.
private var artCache: [String: Any] = [:]
private func piece<T>(_ key: String, _ make: () -> T) -> T {
    if let c = artCache[key] as? T { return c }
    let c = make()
    artCache[key] = c
    return c
}

/// three.js's `Color.getStyle()`: a linear colour as the sRGB bytes of a CSS `rgb(...)` (which clamps them).
private func styleBytes(_ c: V3) -> SIMD3<Int> {
    func enc(_ v: Float) -> Int {
        let s = v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055
        return Int(min(255, max(0, (s * 255).rounded())))
    }
    return SIMD3(enc(c.x), enc(c.y), enc(c.z))
}

final class Theatre: Skin {
    let world = World()
    private(set) var look: Look?
    private var bounce: GI!
    var gi: GI? { bounce }
    var cameraLayers: UInt32 { 1 | (1 << UInt32(LAYER.LAMPED)) | (1 << UInt32(LAYER.DETAIL)) }

    private let ctx: SkinContext
    private let root = Group()
    private var scale: Float = 1
    private var L = (w: Float(0), h: Float(0), d: Float(0))
    private var G = (cx: Float(0), y0: Float(0), a: Float(0), y1: Float(0), zP: Float(0))
    private var rowsZ: [Float] = []

    /// Something worked from off stage: where it plays (home), and which way it leaves (away: dx, dy).
    private final class Player {
        let obj: Node, home: V3, away: V2, scenes: [Int]
        var k: Float = 0, show: Float = 0, off = V2.zero, rot: Float = 0
        init(_ obj: Node, _ home: V3, _ away: V2, _ scenes: [Int]) { self.obj = obj; self.home = home; self.away = away; self.scenes = scenes }
    }
    private var cast: [String: Player] = [:]
    private var castOrder: [Player] = []

    private var bulbMat: Material!
    private var skyCanvas: Canvas!
    private var skyTex: Tex!
    private var skyMat: Material!
    private var skyTop = SIMD3<Int>(-1, -1, -1), skyFoot = SIMD3<Int>(-1, -1, -1)
    private var rows: [Node] = []
    private var ship: Node!
    private var shipLamp: Node!
    private var shipX: Float = 0
    private var moon: Node!
    private var stars: Node!
    private var starMat: Material!
    private var bolt: Node!
    private var boltFor: Float = 0
    private var gulls: [Node] = []
    private var gullLift: Float = 0
    private var gullK: Float = 0
    private var windowMat: Material!
    private var litWindows: Node!
    private var beacon: Node!
    private var lanterns: Node!
    private var lanternMat: Material!
    private var pano: Node!

    private final class SerpentParts { var tail: Node!, humps: [Node] = [], head: Node!; var k: Float = 0, show: Float = 0 }
    private let serpent = SerpentParts()
    private final class WhaleParts { var body: Node!, fluke: Node!, spout: Node!; var k: Float = 0, show: Float = 0, fk: Float = 0, flukeFor: Float = 0, blow: Float = 0 }
    private let whale = WhaleParts()
    private final class Dolphin { let m: Node; var t: Float = -1, x: Float = 0, dir: Float = 1, z: Float = 0, size: Float = 1; init(_ m: Node) { self.m = m } }
    private var dolphins: [Dolphin] = []
    private var fallStar: Node!
    private var fallT: Float = -1
    private final class Rocket {
        let m: Node, colour: V3
        var t: Float = -1, x: Float = 0, top: Float = 0
        init(_ m: Node, _ colour: V3) { self.m = m; self.colour = colour }
    }
    private var rockets: [Rocket] = []
    private var rocketLight: Light!
    private var curtain: [Node] = []
    private var placards: [StageCard] = []
    private var placard: Node!
    private var k: Float = 1
    private var foots: Light!
    private var borderLight: Light!
    private var house: Light!

    private var play: StagePlay!
    private var sea: Float = 1, flash: Float = 0, sailing = false, lamps: Float = 0, lampsOn = false, fishDue: Float = 0
    private var time: Float = 0, eyeSpeed: Float = 0
    private var lastEye: V3?
    private var cycle = -1

    init(_ ctx: SkinContext) {
        self.ctx = ctx
        let width = ctx.width, height = ctx.height
        let s = min(height / DESIGN.h, width / DESIGN.minW)
        scale = s
        let L = (w: width / s, h: height / s, d: DESIGN.d)
        self.L = L
        root.scale = V3(repeating: s); root.position = V3(-width / 2, -height / 2, -L.d * s)
        look = Look(ao: Look.AO(radius: 0.014 * s, intensity: 0.9), bloom: Look.Bloom(strength: 0.3, radius: 0.6, threshold: 0.92), exposure: 1.1, vignette: 0.28)
        let lo = V3(-width / 2, -height / 2, -L.d * s), hi = V3(width / 2, height / 2, 0)
        let gi = GI(min: lo, max: hi, counts: (max(6, Int((L.w / 0.065).rounded())), 5, 5), reflectBoxMax: V3(width / 2, height / 2, 0.3 * s),
                    probeLayers: [0], envLayers: [0, LAYER.DETAIL])
        bounce = gi

        // --- Materials ---
        func std(_ m: Material) -> Material {
            m.nearLights = true
            return gi.patch(m)
        }
        func scanned(_ key: String, _ tile: Float, color: V3 = V3(1, 1, 1), roughness: Float = 1) -> (material: Material, tile: Float) {
            (std(Material(color: color, roughness: roughness, map: Tex.scan(key, "color"), normalMap: Tex.scan(key, "normal"), roughnessMap: Tex.scan(key, "roughness"))), tile)
        }
        let M: [String: (material: Material, tile: Float)] = [
            "boards": scanned("floor", 0.16, color: rgb(0x2c2723), roughness: 1) /* a stage floor is painted dark and flat */,
            "wood": scanned("wood", 0.12, color: rgb(0x6e4a32)), "pine": scanned("woodLight", 0.12, color: rgb(0xb9a078)),
            "brass": (std(Material(color: rgb(0xb08d4f), roughness: 0.32, metalness: 1)), 0.1), "gilt": (std(Material(color: rgb(0xc9a04a), roughness: 0.5, metalness: 0.25)), 0.1),
            "iron": (std(Material(color: rgb(0x1b1b1d), roughness: 0.5, metalness: 0.6)), 0.1), "void": (std(Material(color: rgb(0x050505), roughness: 0.95)), 0.1),
        ]
        func cardMat(_ map: Tex, roughness: Float = 0.93, metalness: Float = 0, emissive: V3 = .zero, emissiveMap: Tex? = nil, emissiveIntensity: Float = 1) -> Material {
            std(Material(roughness: roughness, metalness: metalness, map: map, emissive: emissive, emissiveMap: emissiveMap, emissiveIntensity: emissiveIntensity))
        }

        // --- The geometry of the house ---
        let cx = L.w / 2, D = L.d, y0: Float = 0.05, a = min(0.225, cx - 0.045), y1 = L.h - 0.045, zP = D - 0.025
        G = (cx, y0, a, y1, zP)
        let b = Batch()
        b.add("boards", at(box(L.w + 0.1, 0.012, zP), cx, y0 - 0.006, zP / 2)) // the stage stops at the proscenium; the table runs on to the glass
        b.add("pine", at(box(L.w + 0.1, 0.01, D), cx, 0.005, D / 2))                                 // the table it stands on
        b.add("pine", at(box(0.012, L.h + 0.1, D), cx - a - 0.075, L.h / 2, D / 2)); b.add("pine", at(box(0.012, L.h + 0.1, D), cx + a + 0.075, L.h / 2, D / 2))
        b.add("pine", at(box(L.w + 0.1, L.h + 0.1, 0.008), cx, L.h / 2, -0.004))
        b.add("pine", at(box(L.w + 0.1, 0.01, D * 0.45), cx, L.h + 0.035, D * 0.2))                  // the roof over the back half; the front is open to the grid
        // The grid: battens across the top that everything hung is tied off to, and the slots in the floor that
        // everything risen comes up through.
        let rowZ: [Float] = [0.085, 0.125, 0.185, 0.235]
        rowsZ = rowZ
        for z: Float in [0.03, 0.06, 0.1, 0.14, 0.2, 0.26, 0.31] { b.add("wood", at(rbox(L.w + 0.06, 0.008, 0.012, 0.002), cx, L.h + 0.012, z)) }
        for z in rowZ + [0.035, 0.105, 0.155, 0.21] { b.add("void", at(box(2 * a + 0.12, 0.0006, 0.004), cx, y0 + 0.0003, z)) }
        // The footlights: a brass trough along the front of the stage with nine lamps behind it.
        // They stand where footlights do: on a shelf in front of the proscenium, so they light the curtain as well as the stage.
        b.add("wood", at(box(2 * a - 0.01, 0.004, 0.022), cx, y0 - 0.002, zP + 0.011)); b.add("gilt", at(rbox(2 * a - 0.02, 0.013, 0.002, 0.0008), cx, y0 + 0.0065, zP + 0.02))
        for mesh in b.build(M) { root.add(mesh) }
        func basic(_ color: V3 = .zero) -> Material { Material.basic(color: color) }
        bulbMat = basic()
        let bulbs = Node(Geometry.sphere(radius: 0.0035, widthSegments: 10, heightSegments: 8), bulbMat)
        let bulbInst = Instances(count: 9)
        for i in 0..<9 { bulbInst.set(i, simd_float4x4(translation: V3(cx + Float(i - 4) * (2 * a - 0.06) / 8, y0 + 0.005, zP + 0.013))) }
        bulbInst.commit(); bulbs.instances = bulbInst
        bulbs.setLayer(LAYER.LAMPED); root.add(bulbs)

        // --- Card ---
        /// A card as a mesh. `c` is a StageCard from StageArt.swift.
        @discardableResult func mesh(_ c: StageCard, _ parent: Node? = nil, material: Material? = nil, emissive: V3? = nil, emissiveIntensity: Float = 1) -> Node {
            // a piece that glows, glows where it is painted
            let mat = material ?? (emissive.map { cardMat(c.map, emissive: $0, emissiveMap: c.map, emissiveIntensity: emissiveIntensity) } ?? cardMat(c.map))
            let m = Node(mesh: c.geo, material: mat)
            m.castShadow = true; m.receiveShadow = true; (parent ?? root).add(m)
            return m
        }
        /// Registers something worked from off stage: where it plays (home), and which way it leaves (away: dx, dy).
        @discardableResult func player(_ name: String, _ obj: Node, _ home: V3, _ away: V2, _ scenes: [Int] = []) -> Node {
            obj.position = home; root.add(obj)
            let p = Player(obj, home, away, scenes)
            cast[name] = p; castOrder.append(p)
            return obj
        }
        let threadGeo = Geometry.cylinder(top: 0.00012, bottom: 0.00012, height: 1, radialSegments: 4).translated(V3(0, 0.5, 0)).upload()
        let threadMat = std(Material(color: rgb(0xd8d2c4), roughness: 0.5))
        func threads(_ obj: Node, _ xs: [Float], _ y: Float, _ len: Float = 0.34) {
            for x in xs {
                let t = Node(mesh: threadGeo, material: threadMat)
                t.position = V3(x, y, 0); t.scale.y = len; t.setLayer(LAYER.DETAIL); obj.add(t)
            }
        }
        let rodGeo = Geometry.cylinder(top: 0.0012, bottom: 0.0012, height: 1, radialSegments: 6).translated(V3(0, -0.5, 0)).upload()
        func rod(_ obj: Node, _ x: Float, _ len: Float = 0.22) {
            let r = Node(mesh: rodGeo, material: M["iron"]!.material)
            r.position = V3(x, 0.004, -0.0012); r.scale.y = len; obj.add(r)
        }

        // The sky cloth, lit from behind.
        skyCanvas = Canvas(4, 128)
        skyTex = Tex(skyCanvas, srgb: true)
        skyMat = std(Material(color: rgb(0x3c3a36), roughness: 1, normalMap: Tex.scan("paper", "normal"), emissive: rgb(0xffffff), emissiveMap: skyTex))
        let sky = Node(Geometry.plane(2 * a + 0.16, y1 - y0 + 0.09), skyMat)
        sky.position = V3(cx, (y0 + y1) / 2 + 0.03, 0.012); sky.receiveShadow = true; root.add(sky)

        // The sea: four rows, paler and smaller toward the back.
        let seaRows: [(amp: Double, step: Double, body: Double, deep: String, top: String)] = [
            (8, 30, 22, "#3a7d92", "#8cc4c8"), (10, 37, 22, "#266a84", "#63adba"), (12, 45, 21, "#17536e", "#4494a8"), (15, 54, 20, "#0f3e58", "#2f7c94")]
        rows = seaRows.enumerated().map { i, o in
            let m = mesh(piece("waves\(i)") { StageArt.waves(w: 760, amp: o.amp, step: o.step, body: o.body, deep: o.deep, top: o.top, seed: i + 1) })
            m.position = V3(cx, y0 - 0.004, rowZ[i])
            return m
        }

        // The Petrel.
        let ship = Group()
        for p in piece("ship", { StageArt.ship() }) { mesh(p.card, ship).position.z = p.z * MM }
        ship.scale = V3(repeating: 0.92)
        shipLamp = Node(Geometry.sphere(radius: 0.0016, widthSegments: 8, heightSegments: 6), basic())
        shipLamp.position = V3(-0.061, 0.039, 0.002); shipLamp.setLayer(LAYER.LAMPED); ship.add(shipLamp)
        rod(ship, 0, 0.2)
        self.ship = ship; ship.position = V3(cx, y0 + 0.004, 0.155); root.add(ship)
        shipX = cx - 0.07

        // The sky's company.
        rod(player("sun", mesh(piece("sun", { StageArt.sun() })), V3(cx + 0.05, y0 + 0.1, 0.034), V2(0, -0.3)), 0, 0.3)
        moon = mesh(piece("moon", { StageArt.moon() }), root, emissive: rgb(0xfff3c8), emissiveIntensity: 0) // thin paper, with a lamp behind it
        rod(player("moon", moon, V3(cx - 0.11, y0 + 0.09, 0.036), V2(0, -0.3)), 0, 0.3)
        let cloudAt: [(Float, Float, Float, Float, Int)] = [(-0.13, 0.15, 0.06, 86, 0), (0.08, 0.162, 0.062, 110, 1), (0.0, 0.135, 0.11, 70, 2)]
        for (x, y, z, w, i) in cloudAt {
            let c = player("cloud\(i)", mesh(piece("cloud\(i)") { StageArt.cloud(Double(w), i + 3) }), V3(cx + x, y0 + y - 0.02, z), V2(0, 0.25), [0, 1, 4])
            threads(c, [-w * 0.3 * MM, w * 0.3 * MM], w * 0.3 * MM)
        }
        let stormAt: [(Float, Float, Float, Float, Int)] = [(-0.1, 0.165, 0.1, 190, 0), (0.11, 0.15, 0.142, 220, 1), (0.0, 0.18, 0.07, 170, 2)]
        for (x, y, z, w, i) in stormAt {
            let c = player("storm\(i)", mesh(piece("storm\(i)") { StageArt.cloud(Double(w), i + 11, true) }), V3(cx + x, y0 + y - 0.03, z), V2(0, 0.28), [2])
            threads(c, [-w * 0.3 * MM, w * 0.3 * MM], w * 0.28 * MM)
        }
        // Stars, each on its own thread and each turning a little.
        let starCard = piece("star") { StageArt.star() }
        stars = Group()
        starMat = cardMat(starCard.map, roughness: 0.4, metalness: 0.5, emissive: rgb(0xffe9a0), emissiveMap: starCard.map, emissiveIntensity: 0) // gilt foil
        for _ in 0..<26 {
            let st = mesh(starCard, stars, material: starMat)
            let sx = rnd(-a + 0.02, a - 0.02)
            let sy = rnd(0.095, y1 - y0 - 0.02)
            let sz = rnd(-0.012, 0.03)
            st.position = V3(sx, sy, sz)
            st.scale = V3(repeating: rnd(0.6, 1.25)); st.userData["w"] = rnd(0.6, 1.6); threads(st, [0], 0.012, 0.3 / st.scale.y)
        }
        player("stars", stars, V3(cx, y0, 0.045), V2(0, 0.3), [3])
        // Rain: threads let down on a slant, with a bead of glue every so often.
        let rain = Node(Geometry.cylinder(top: 0.00022, bottom: 0.00022, height: 0.26, radialSegments: 4), std(Material(color: rgb(0xcfe0e8), roughness: 0.3)))
        let rainInst = Instances(count: 90), q = simd_quatf(euler: V3(0, 0, 0.22))
        for i in 0..<90 {
            let rx = rnd(-a - 0.02, a + 0.02)
            let rz = rnd(-0.07, 0.07)
            rainInst.set(i, compose(V3(rx, 0.14, rz), q))
        }
        rainInst.commit(); rain.instances = rainInst
        rain.setLayer(LAYER.DETAIL)
        player("rain", rain, V3(cx, y0, 0.15), V2(0, 0.32), [2])
        bolt = mesh(piece("bolt") { StageArt.bolt() }, root, emissive: rgb(0xfff4c0), emissiveIntensity: 3)
        bolt.position = V3(cx, y0 + 0.05, 0.075); bolt.visible = false; bolt.castShadow = false
        // Gulls on their wires.
        gulls = (0..<3).map { i in
            let gm = mesh(piece("gull") { StageArt.gull() })
            let fi = Float(i)
            gm.position = V3(cx - 0.1 + fi * 0.09, y0 + 0.13 + Float(i % 2) * 0.03, 0.118 + fi * 0.012)
            gm.userData = ["x": gm.position.x, "y": gm.position.y, "ph": fi * 2.1]; threads(gm, [0], 0.004, 0.3)
            return gm
        }
        gullLift = 0

        // The harbour.
        let tw = piece("town") { StageArt.town() }, town = mesh(tw.card)
        windowMat = basic()
        let litMesh = Node(Geometry.plane(0.0046, 0.007), windowMat)
        let litInst = Instances(count: tw.windows.count)
        for (i, w) in tw.windows.enumerated() { litInst.set(i, simd_float4x4(translation: V3(Float(w.0) * MM, Float(w.1) * MM, 0.00075))) }
        litInst.commit(); litMesh.instances = litInst
        litMesh.setLayer(LAYER.LAMPED); town.add(litMesh); litWindows = litMesh
        player("town", town, V3(cx - 0.075, y0 + 0.014, 0.068), V2(-0.45, 0), [0, 4])
        let lh = player("lighthouse", mesh(piece("lighthouse") { StageArt.lighthouse() }), V3(cx + a - 0.062, y0 + 0.01, 0.1), V2(0.3, 0), [0, 4])
        beacon = Node(Geometry.plane(0.016, 0.015), basic()); beacon.position = V3(0, 0.1345, 0.0008); beacon.setLayer(LAYER.LAMPED); lh.add(beacon)
        let qy = player("quay", mesh(piece("quay") { StageArt.quay() }), V3(cx - 0.09, y0 + 0.002, 0.105), V2(0, -0.07), [0, 4])
        lanternMat = basic()
        lanterns = Node(Geometry.sphere(radius: 0.0022, widthSegments: 8, heightSegments: 6), lanternMat)
        let lanternInst = Instances(count: 9)
        for i in 0..<9 { lanternInst.set(i, simd_float4x4(translation: V3(-0.15 + Float(i) * 0.037, 0.05 - 0.008 * sin(Float(i) / 8 * .pi), 0.001))) }
        lanternInst.commit(); lanterns.instances = lanternInst
        lanterns.setLayer(LAYER.LAMPED); qy.add(lanterns)
        pano = player("panorama", mesh(piece("panorama") { StageArt.panorama() }), V3(cx, y0 + 0.016, 0.052), V2(0, -0.1), [1])

        // What comes up out of the sea.
        let sp = piece("serpent") { StageArt.serpent() }
        serpent.tail = mesh(sp.tail); serpent.humps = [mesh(sp.hump), mesh(sp.hump)]; serpent.head = mesh(sp.head)
        serpent.head.scale.x = -1
        for m in [serpent.tail!] + serpent.humps + [serpent.head!] { rod(m, 0, 0.2) }
        let wh = piece("whale") { StageArt.whale() }
        whale.body = mesh(wh.body); whale.fluke = mesh(wh.fluke); whale.spout = mesh(wh.spout)
        whale.spout.castShadow = false
        let dol = piece("dolphin") { StageArt.dolphin() }
        dolphins = (0..<3).map { _ in let m = mesh(dol); m.visible = false; return Dolphin(m) }
        fallStar = mesh(starCard, root, material: starMat); fallStar.visible = false; fallT = -1
        rockets = ["#ff5a4a", "#5ad0ff", "#ffd75a"].enumerated().map { i, c in
            let m = mesh(piece("burst\(i)") { StageArt.burst(c) }, root, emissive: rgb(c), emissiveIntensity: 0)
            m.visible = false; m.castShadow = false
            return Rocket(m, rgb(c))
        }
        rocketLight = Light.point(rgb(0xffffff), 0, distance: 0.4 * s, decay: 2); rocketLight.position = V3(cx - 0.05, y0 + 0.19, 0.09); root.add(rocketLight)

        // --- The house: wings, borders, the curtain, the proscenium, the placard ---
        for side in [-1, 1] {
            let wingAt: [(Float, Double)] = [(0.2, 60), (0.275, 70)]
            for (z, w) in wingAt {
                let h = Double((y1 - y0) * 1000 + 40)
                mesh(piece("wing\(side)\(Int(w))") { StageArt.wing(w, h, side) }).position = V3(cx + Float(side) * (a + 0.03 + (z > 0.25 ? 0.004 : 0.018)), y0, z)
            }
        }
        let borderAt: [(Float, Float)] = [(0.215, 34), (0.31, 40)]
        for (z, h) in borderAt {
            mesh(piece("border\(Int(h))") { StageArt.border(Double(2 * a * 1000 + 120), Double(h)) }).position = V3(cx, y1 - h * MM + 0.012, z)
        }
        let pc = piece("prosc\(Int((L.w * 1000).rounded()))x\(Int((L.h * 1000).rounded()))") {
            StageArt.proscenium(Double(L.w * 1000 + 30), Double(L.h * 1000 + 16), open: (w: Double(2 * a * 1000), y0: Double(y0 * 1000 + 8), y1: Double(y1 * 1000 + 8)))
        }
        mesh(pc).position = V3(cx, -0.008, zP)
        // The curtain: two halves of red cloth in deep folds, each drawn to its own side and gathered there.
        func fold(_ wd: Float, _ ht: Float) -> MeshData {
            var g = Geometry.plane(wd, ht, 64, 1).translated(V3(wd / 2, ht / 2, 0))
            for i in g.positions.indices {
                let x = g.positions[i].x
                g.positions[i].z = 0.0045 * sin(x / wd * .pi * 15) + 0.002 * sin(x / wd * .pi * 41)
            }
            g.computeVertexNormals()
            return g
        }
        let cloth = std(Material(color: rgb(0xb22a26), map: Tex.scan("cloth", "color"), normalMap: Tex.scan("cloth", "normal"), roughnessMap: Tex.scan("cloth", "roughness"),
                                 side: .double))
        curtain = [-1, 1].map { side in
            let g = Group()
            var geo = fold(a + 0.012, y1 - y0 + 0.02)
            for i in geo.uvs.indices { geo.uvs[i] = V2(geo.uvs[i].x * 4, geo.uvs[i].y * 3) }
            let half = Node(geo, cloth)
            half.castShadow = true; half.receiveShadow = true; g.add(half)
            let fringe = Node(Geometry.box(a + 0.012, 0.006, 0.011).translated(V3((a + 0.012) / 2, 0.003, 0)), M["brass"]!.material); g.add(fringe)
            g.position = V3(cx + Float(side) * (a + 0.012), y0, zP - 0.011); g.scale.x = Float(-side); root.add(g)
            return g
        }
        placards = STAGE_SCENES.map { sc in piece("placard\(sc.key)") { StageArt.placard(sc.numeral, sc.title) } }
        placard = mesh(placards[0]); placard.position = V3(cx - a + 0.03, 0.011, D - 0.011); placard.rotation.x = -0.12
        let easel = Node(Geometry.box(0.05, 0.003, 0.012), M["wood"]!.material); easel.position = V3(0, -0.0012, -0.004); placard.add(easel)

        // --- Lamps ---
        let k = s * s; self.k = k
        func spot(_ colour: Int, _ angle: Float, _ size: Int, _ pos: V3, _ target: V3, _ near: Float, _ far: Float) -> Light {
            let l = Light.spot(rgb(colour), 0, distance: 0, angle: angle, penumbra: 0.7, decay: 2)
            l.castShadow = true; l.shadowMapSize = size; l.shadowNear = near * s; l.shadowFar = far * s; l.shadowBias = -0.0012; l.shadowNormalBias = 0.0012 * s
            l.position = pos; l.target.position = target; root.add(l, l.target)
            return l
        }
        let big = ctx.lowPower ? 1024 : 2048
        foots = spot(0xffd9a0, 1.2, big, V3(cx, y0 + 0.011, zP + 0.012), V3(cx, y0 + 0.11, 0.02), 0.006, 0.6)
        // Just under the arch and in front of the borders: from above them, the borders shadowed everything hung high.
        borderLight = spot(0xffffff, 1.15, big, V3(cx, y1 - 0.03, zP - 0.04), V3(cx, y0 + 0.04, 0.03), 0.02, 0.7)
        house = spot(0xffe2b8, 0.5, 1024, V3(cx, L.h * 0.95, D + 1.1), V3(cx, L.h * 0.45, D), 0.3, 2.2) // the room's light, from where the audience sits

        world.add(root)

        // --- The play ---
        let mode = ctx.mode.lowercased()
        let start = max(0, STAGE_SCENES.firstIndex { $0.key == mode || $0.title.lowercased() == mode } ?? -1)
        play = StagePlay(start)
        set(start)
        sea = 1; flash = 0; sailing = false; lamps = 0; lampsOn = false; fishDue = rnd(8, 20)
        time = 0; eyeSpeed = 0; lastEye = nil
        for p in castOrder { p.k = p.show }
        animate(0)
    }

    // MARK: - The play's hooks

    var modeLabel: String { "Scene" }
    var modeName: String? { play.scene.title }
    func cycleMode() -> String? { play.skip(); return STAGE_SCENES[(play.index + 1) % STAGE_SCENES.count].title }

    /// Sets the stage for scene `n`: who is on, and where the ship starts.
    private func set(_ n: Int) {
        for p in castOrder { p.show = p.scenes.contains(n) ? 1 : 0 }
        cast["sun"]!.show = n == 0 || n == 1 || n == 4 ? 1 : 0
        cast["moon"]!.show = n == 3 ? 1 : 0
        let cx = G.cx, a = G.a
        shipX = [cx - 0.07, cx - a - 0.12, cx - 0.04, cx - 0.02, cx - a - 0.12][n]
        sailing = false; lampsOn = false; serpent.show = 0; whale.show = 0
        if placard.material?.map !== placards[n].map { placard.mesh = placards[n].geo; placard.material?.map = placards[n].map }
        bounce.rush(1)
    }

    private func handle(_ events: [StagePlay.Event]) {
        for e in events {
            switch e {
            case let .scene(index): ctx.say(STAGE_SCENES[index].caption)
            case let .set(index): set(index)
            case let .cue(what): cue(what)
            }
        }
    }

    @discardableResult private func cue(_ what: String) -> String? {
        let cx = G.cx, a = G.a
        switch what {
        case "sail": sailing = true
        case "leap":
            if let d = dolphins.first(where: { $0.t < 0 }) {
                d.t = 0; d.x = shipX + rnd(-0.14, 0.16); d.dir = Rand.unit() < 0.7 ? 1 : -1; d.z = Rand.unit() < 0.5 ? 0.17 : 0.21; d.size = 1
            }
        case "fish":
            if let d = dolphins.first(where: { $0.t < 0 }) {
                d.t = 0; d.x = cx + rnd(-a + 0.05, a - 0.05); d.dir = Rand.unit() < 0.5 ? 1 : -1; d.z = 0.21; d.size = 0.5
            }
        case "bolt":
            flash = 1; boltFor = 0.28; bolt.position.x = cx + rnd(-a + 0.05, a - 0.05); bolt.scale.x = Rand.unit() < 0.5 ? 1 : -1
        case "serpent": serpent.show = 1
        case "dive": serpent.show = 0
        case "whale": whale.show = 1
        case "spout": whale.blow = 1
        case "sound": whale.show = 0; whale.flukeFor = 3.2
        case "fall": fallT = 0
        case "lamps": lampsOn = true
        case "rocket":
            if let r = rockets.first(where: { $0.t < 0 }) { r.t = 0; r.x = cx + rnd(-0.17, 0.05); r.top = rnd(0.13, 0.19) }
        default: return nil
        }
        return what
    }

    /// Starts an effect by name (the E key and the console).
    @discardableResult func trigger(_ name: String?) -> String? {
        let names = ["leap", "bolt", "rocket", "spout", "fall", "fish"]
        if let name { return cue(name) }
        cycle = (cycle + 1) % names.count
        return cue(names[cycle])
    }

    /// A click: the effects man obliges. Lightning in the storm, a rocket over the harbour at night, otherwise a dolphin.
    func knock() {
        let n = play.index
        if play.phase != .scene { return }
        cue(n == 2 ? "bolt" : n == 4 && play.u > 0.45 ? "rocket" : n == 3 && whale.show != 0 ? "spout" : "leap")
    }

    func log() {
        let on = cast.filter { $0.value.show > 0 }.keys.sorted().joined(separator: " ")
        print(String(format: "theatre: scene %d (%@), phase %@, u %.3f, curtain %.2f, lights %.2f; ship x %.3f, sea %.2f, lamps %.2f, serpent %.2f, whale %.2f; on: %@",
                     play.index + 1, play.scene.title, play.phase.rawValue, play.u, play.curtain, play.lights, shipX, sea, lamps, serpent.k, whale.k, on))
    }

    // MARK: - Every frame

    func step(_ dt: Float, _ time: Float, _ eye: V3) {
        self.time = time
        if let last = lastEye, dt > 0 { eyeSpeed += (simd_distance(eye, last) / dt - eyeSpeed) * min(1, dt * 8) }
        lastEye = eye
        handle(play.step(Double(dt)))
        if play.phase == .scene && play.index != 2 { fishDue -= dt; if fishDue <= 0 { fishDue = rnd(14, 40); cue("fish") } }
        animate(dt)
    }

    private func animate(_ dt: Float) {
        let n = play.index, u: Float = play.phase == .scene ? Float(play.u) : play.phase == .opening ? 0 : 1, t = time
        let cx = G.cx, y0 = G.y0, a = G.a, y1 = G.y1
        func ease(_ rate: Float) -> Float { min(1, dt * rate) }
        let playing = play.phase == .scene
        _ = a

        // The sea's temper: three times the swell in the storm.
        let storm: Float = n == 2 ? ramp(0.08, 0.25, u) * (1 - ramp(0.8, 1, u)) : 0
        sea += ((1 + 2.4 * storm) - sea) * ease(0.8)
        let sea = self.sea, w = 0.9 + 0.5 * (sea - 1)
        for (i, row) in rows.enumerated() {
            let dir: Float = i % 2 != 0 ? -1 : 1, ph = Float(i) * 1.7, fi = Float(i)
            row.position.x = cx + dir * 0.011 * sea * sin(t * w + ph)
            row.position.y = y0 - 0.004 + (0.0022 + 0.0006 * fi) * sea * sin(t * w * 2 + ph * 1.3) - 0.002 * (sea - 1)
            row.rotation.z = 0.006 * (sea - 1) * sin(t * w * 0.7 + ph)
        }

        // The ship's passage.
        let speeds: [Float] = [sailing ? 0.016 : 0, 0.0058, 0.0012 * sin(t * 0.3), 0.0012, 0.0062]
        let speed = speeds[n] * (playing ? 1 : 0.4)
        let stops: [Float] = [9, cx + 0.01, 9, 9, cx - 0.085]
        shipX = min(stops[n], shipX + speed * dt)
        let sp = ship!
        sp.position = V3(shipX, y0 + 0.017 + 0.003 * sea * sin(t * w * 2 + 1.1), 0.155)
        sp.rotation.z = (0.035 + 0.075 * (sea - 1)) * sin(t * w + 0.4) + 0.02 * sin(t * 2.3) * (sea - 1)

        // The cast: each eases between its place off stage and its place on.
        for p in castOrder {
            p.k += (p.show - p.k) * ease(1.1)
            let k = smooth(p.k)
            p.obj.position = V3(p.home.x + p.away.x * (1 - k) + p.off.x, p.home.y + p.away.y * (1 - k) + p.off.y, p.home.z)
            p.obj.rotation.z = p.rot
        }
        let C = cast
        // The sun's and the moon's travel.
        let sun = C["sun"]!, moonP = C["moon"]!
        if n == 0 { sun.off = V2(0, lerp(-0.085, 0.04, smooth(u))) }
        else if n == 1 { sun.off = V2(lerp(-0.2, 0.1, u), 0.005 + 0.03 * sin(u * .pi)) }
        else if n == 4 { sun.off = V2(0.02, lerp(0.0, -0.2, smooth(ramp(0, 0.55, u)))) }
        sun.rot = 0
        moonP.off = V2(0.02 * u, lerp(-0.1, 0.012, smooth(ramp(0, 0.3, u)))); moonP.rot = 0.04 * sin(t * 0.4)
        if n == 4 { C["stars"]!.show = playing && u > 0.55 ? 1 : 0 }
        for i in 0..<3 {
            let p = C["cloud\(i)"]!, fi = Float(i)
            let drift: Float = n == 1 ? (u - 0.5) * 0.06 * (fi + 1) * 0.5 : 0
            p.off = V2(0.018 * sin(t * 0.11 + fi * 2) + drift, 0.002 * sin(t * 0.5 + fi)); p.rot = 0.01 * sin(t * 0.4 + fi)
        }
        for i in 0..<3 {
            let p = C["storm\(i)"]!, fi = Float(i)
            p.off = V2(0.012 * sin(t * 0.5 + fi * 2), 0.004 * sin(t * 0.9 + fi)); p.rot = 0.015 * sin(t * 0.6 + fi); p.show = n == 2 && storm > 0.05 ? 1 : 0
        }
        let rain = C["rain"]!
        rain.show = n == 2 && storm > 0.5 ? 1 : 0; rain.off = V2(0.004 * sin(t * 9), 0.006 * sin(t * 13))
        let panorama = C["panorama"]!
        panorama.off = V2(n == 1 ? lerp(0.38, -0.38, u) : panorama.off.x, 0)
        for st in stars.children { st.rotation.y = 0.9 * sin(t * (st.userData["w"] ?? 1) + st.position.x * 40) }

        // Gulls: a slow figure on their wires; a start, and up they go.
        if eyeSpeed > 0.6 { gullLift = 1 }
        gullLift = max(0, gullLift - dt * 0.35)
        let gullsOn = (n == 0 || n == 1 || n == 4) && !(n == 4 && u > 0.6)
        gullK += ((gullsOn ? 1 : 0) - gullK) * ease(1)
        for gm in gulls {
            let dx = gm.userData["x"]!, dy = gm.userData["y"]!, ph = gm.userData["ph"]!
            let lift = smooth(gullLift) * 0.06 + (1 - smooth(gullK)) * 0.3
            gm.position = V3(dx + 0.03 * sin(t * 0.5 + ph), dy + 0.012 * sin(t * 1.0 + ph) + lift, gm.position.z)
            gm.rotation.z = 0.25 * cos(t * 0.5 + ph); gm.scale.y = 0.55 + 0.45 * sin(t * (5 + 6 * gullLift) + ph)
        }

        // The serpent: tail, two humps and the head, each on its own rod, coming up one after another.
        let S = serpent
        S.k += (S.show - S.k) * ease(0.7)
        let sx = shipX
        func rise(_ delay: Float) -> Float { smooth(ramp(delay, delay + 0.45, S.k)) }
        func sUp(_ m: Node, _ x: Float, _ z: Float, _ delay: Float, _ lift: Float) {
            let r = rise(delay)
            m.visible = r > 0.01; m.position = V3(x, y0 - 0.13 + (0.13 + lift) * r + 0.006 * sin(t * 2.2 - x * 30), z); m.rotation.z = 0.08 * sin(t * 1.6 - x * 25)
        }
        sUp(S.tail, sx - 0.2, 0.14, 0, -0.012); sUp(S.humps[0], sx - 0.125, 0.14, 0.12, -0.02); sUp(S.humps[1], sx + 0.19, 0.172, 0.24, -0.024); sUp(S.head, sx + 0.115, 0.172, 0.4, 0.0)
        S.head.rotation.z = 0.12 * sin(t * 1.3) - 0.1 * rise(0.4)

        // The whale.
        let W = whale, wx = cx - 0.12
        W.k += (W.show - W.k) * ease(0.6); W.flukeFor -= dt; W.fk += ((W.flukeFor > 0.8 ? 1 : 0) - W.fk) * ease(1.6); W.blow = max(0, W.blow - dt * 0.45)
        W.body.visible = W.k > 0.01; W.body.position = V3(wx, y0 - 0.075 + 0.07 * smooth(W.k) + 0.003 * sin(t * 0.8), 0.21); W.body.rotation.z = 0.03 * sin(t * 0.6)
        W.fluke.visible = W.fk > 0.01; W.fluke.position = V3(wx + 0.16, y0 - 0.08 + 0.085 * smooth(W.fk), 0.212); W.fluke.rotation.z = -0.3 + 0.5 * sin(min(1, W.fk) * .pi)
        // (In single precision the sine of pi is a hair below zero, and a negative number to the 0.6 is no number.)
        let blow = pow(max(0, sin(min(1, (1 - W.blow) * 2.4) * .pi)), 0.6)
        W.spout.visible = W.blow > 0.02 && W.k > 0.5; W.spout.position = V3(wx - 0.035, W.body.position.y + 0.058, 0.2105); W.spout.scale = V3(0.6 + 0.4 * blow, max(0.02, blow), 1)

        // Dolphins and fish: an arc out of one wave and into the next.
        for d in dolphins {
            if d.t < 0 { d.m.visible = false; continue }
            d.t += dt / 1.5
            let p = d.t, x = d.x + d.dir * 0.11 * (p - 0.5) * d.size, y = y0 - 0.012 + 0.058 * d.size * sin(.pi * p)
            d.m.visible = true; d.m.position = V3(x, y, d.z); d.m.scale = V3(d.dir * d.size, d.size, 1); d.m.rotation.z = d.dir * atan2(0.058 * .pi * cos(.pi * p), 0.11)
            if p >= 1 { d.t = -1 }
        }
        // A falling star, down its wire.
        if fallT >= 0 {
            fallT += dt / 1.4
            let p = fallT
            fallStar.visible = p < 1; fallStar.position = V3(cx + lerp(0.17, -0.08, p), lerp(y1 - 0.01, y0 + 0.11, p * p), 0.04); fallStar.rotation.z = p * 9
            fallStar.scale = V3(repeating: 1.5)
            if p >= 1 { fallT = -1 }
        } else { fallStar.visible = false }
        // Rockets: up on a rod, open, hang, and down.
        var glow: Float = 0, glowCol = V3.zero
        for r in rockets {
            if r.t < 0 { r.m.visible = false; continue }
            r.t += dt
            let up = smooth(r.t / 0.5), open = smooth((r.t - 0.45) / 0.25), fade = 1 - smooth((r.t - 1.5) / 0.7)
            r.m.visible = true; r.m.position = V3(r.x, y0 - 0.05 + (r.top + 0.05) * up - 0.046 * open - 0.05 * (1 - fade), 0.05)
            r.m.scale = V3(repeating: 0.12 + 0.88 * open); r.m.rotation.z = r.t * 0.4
            r.m.material?.emissiveIntensity = 2.4 * open * fade
            if open * fade > glow { glow = open * fade; glowCol = r.colour; rocketLight.position.x = r.x }
            if r.t > 2.3 { r.t = -1 }
        }
        rocketLight.color = glowCol; rocketLight.intensity = 0.006 * k * glow
        // Lightning.
        flash = max(0, flash - dt * 5); boltFor -= dt
        bolt.visible = boltFor > 0; bolt.position.y = y1 - 0.19 + 0.01 * sin(t * 90)

        // The curtain.
        let up = smooth(Float(play.curtain))
        for (i, half) in curtain.enumerated() { half.scale.x = (i != 0 ? -1 : 1) * lerp(1, 0.16, up) }

        // The lights.
        let keys = SKY[n]
        var j = 0
        while j < keys.count - 2 && u > keys[j + 1].u { j += 1 }
        let A = keys[j], B = keys[j + 1], f = ramp(A.u, B.u, u), Lt = Float(play.lights), fl = flash
        let top = styleBytes(lerp(rgb(A.top), rgb(B.top), f) * Lt + V3(repeating: fl * 0.9))
        let foot = styleBytes(lerp(rgb(A.foot), rgb(B.foot), f) * Lt + V3(repeating: fl * 0.9))
        if top != skyTop || foot != skyFoot {
            skyTop = top; skyFoot = foot
            let g = skyCanvas.context2D, gr = g.createLinearGradient(0, 0, 0, 128)
            let tc = RGBA.bytes(Double(top.x), Double(top.y), Double(top.z)), fc = RGBA.bytes(Double(foot.x), Double(foot.y), Double(foot.z))
            gr.addColorStop(0, tc); gr.addColorStop(0.72, fc); gr.addColorStop(1, fc); g.fillStyle = .gradient(gr); g.fillRect(0, 0, 4, 128); skyTex.update(skyCanvas, srgb: true)
        }
        let keyLevel = lerp(A.level, B.level, f), footLevel = lerp(A.foots, B.foots, f), k = self.k
        borderLight.color = lerp(lerp(rgb(A.colour), rgb(B.colour), f), V3(0.9, 0.95, 1), min(1, fl))
        borderLight.intensity = (0.11 * keyLevel * Lt + 0.5 * fl) * k
        foots.intensity = 0.03 * max(footLevel * Lt, 1.1 * (1 - up)) * k // up on the curtain while it is down
        bulbMat.color = V3(3, 2.3, 1.4) * (0.15 + 0.85 * max(footLevel * Lt, 1 - up))
        house.intensity = lerp(1.6, 0.5, up) * k
        // The small lamps: the town's windows, the lighthouse, the quay's lanterns, the ship's stern lamp.
        let dark = 1 - min(1, keyLevel / 0.6)
        let lampsTo: Float = n == 0 ? 1 - ramp(0.2, 0.4, u) : n == 4 && lampsOn ? 1 : 0
        lamps += (lampsTo - lamps) * ease(1.5)
        windowMat.color = V3(2.6, 1.9, 0.9) * (lamps * Lt)
        litWindows.visible = lamps * Lt > 0.02; lanterns.visible = n == 4 && lampsOn && lamps * Lt > 0.02 // unlit, they are not there
        lanternMat.color = V3(3, 1.6, 0.6) * ((n == 4 && lampsOn ? lamps : 0) * Lt)
        let wink = 0.55 + 0.45 * pow(sin(t * 1.6), 2)
        beacon.material?.color = V3(3.4, 3, 1.8) * ((n == 0 || n == 4 ? (0.25 + 0.75 * dark) * wink : 0) * Lt)
        shipLamp.material?.color = V3(3.4, 2.2, 0.8) * (dark * Lt)
        moon.material?.emissiveIntensity = 0.85 * Lt
        starMat.emissiveIntensity = 0.5 * Lt
    }

    func update() { bounce.update(ctx.lowPower ? 1 : 2) }
}
