import Foundation
import simd

// Trawler — Everything of the boat you can see from inside the pilot house: the foredeck she is
// looking over, the bulwarks, the mast, the working gear, and the stern when you turn round.
//
// This is the scene's framing (guidelines section 1: "the near corners and sides of the view are
// where the owner asks for more"). The composition is worked out from the real geometry: the eye
// is 5.5 m above the water, the bow rail 11 m forward at 3.7 m, so the rail sits nine degrees
// below the horizon and the sea beyond it is a band across the top of the deck. That is what the
// view from a wheelhouse looks like, and it is why the deck has to be worth looking at.
//
// Body coordinates: +x starboard, +y up, +z aft, y = 0 at the waterline.
//
//   1.80  the working deck aft
//   2.95  the forecastle deck forward
//   3.70  the top of the bow rail
//   4.00  the wheelhouse sole, on top of the deckhouse
//
// The paint is a west-coast scheme: a dark green hull, cream topsides, red lead inside the
// bulwarks (which is what the inside of a working bulwark is nearly always painted) and a deck
// left bare.
//
// Everything here is a standard material on a plain mesh, so the whole deck is one `Node` tree
// (`group`) that hangs off the boat; there is no shader of its own.

enum DECK {
    static let mainDeck: Float = 1.80
    static let foreDeck: Float = 2.62
    static let bowRail: Float = 3.30
    static let houseSole: Float = 4.00
    static let deckhouseFront: Float = -2.05
    static let deckhouseBack: Float = 2.05
    /// Of the deckhouse, a little wider than the wheelhouse above it.
    static let halfWidth: Float = 1.92
    // The mast stands well forward of the window. Any closer and it splits the view in two, which
    // no skipper would put up with and no screenshot survives.
    static let mastZ: Float = -8.90
    static let mastTop: Float = 9.6
    // The main mast is stepped on the wheelhouse roof, which is where a trawler's radar goes and
    // which keeps it out of the window altogether.
    static let mainMastZ: Float = -0.35
    static let mainMastTop: Float = 11.2
}

private enum PAINT {
    static let hull = 0x20413c
    static let topside = 0xe6e3d8
    static let bulwarkIn = 0x6a3a2c
    static let trim = 0x9c3028
    static let mast = 0xdfd9c6
    static let gear = 0x55564e
}

private func box(_ w: Float, _ h: Float, _ d: Float, _ material: Material, _ x: Float = 0, _ y: Float = 0, _ z: Float = 0) -> Node {
    let m = Node(Geometry.box(w, h, d).metreUvsBox(w, h, d), material)
    m.position = V3(x, y, z)
    return m
}

private func panel(_ w: Float, _ h: Float, _ material: Material, _ x: Float = 0, _ y: Float = 0, _ z: Float = 0) -> Node {
    let m = Node(Geometry.plane(w, h).metreUvsPlane(w, h), material)
    m.position = V3(x, y, z)
    return m
}

private func bar(_ a: V3, _ b: V3, _ radius: Float, _ material: Material, _ segments: Int = 10) -> Node {
    let dir = b - a
    let len = dir.length
    let m = Node(Geometry.cylinder(top: radius, bottom: radius, height: len, radialSegments: segments).scaleUvs(TAU * radius, len), material)
    m.position = (a + b) * 0.5
    m.quaternion = quatFromTo(V3(0, 1, 0), dir.normalized)
    return m
}

/// The sheer: how high the deck and the rail stand above the water along her length. A working
/// boat's sheer rises hard forward, which is what keeps the foredeck dry and what gives her the
/// profile you would recognise from a mile off.
func sheer(_ z: Float) -> Float {
    let t = clamp01((-z - 1.5) / 9.7) // 0 at midships, 1 at the stem
    return DECK.foreDeck - 0.88 * (1 - t) * (1 - t)
}

/// The half-beam of the deck at a station, which the bulwarks follow.
func deckHalfBeam(_ z: Float) -> Float {
    // Full amidships, fining to the stem, with a transom that keeps most of her beam.
    let bow = clamp01((-z - 5.6) / 5.6)
    return 3.32 * (1 - 0.92 * bow * bow * bow) * (1 - 0.1 * clamp01((z - 6) / 5.2))
}

final class Deck {
    /// What the position in a `Prop` means: the bottom of the prop, its middle, or (for a hanging thing) its top.
    enum Anchor { case base, centre, top }

    /// One place a scanned prop goes.
    struct Prop {
        var pos: V3
        var rot = V3.zero
        /// y is measured up from the deck at that station, sheer(z).
        var onDeck = false
        /// The prop is on the bulwark that side (-1 port, 1 starboard): x is measured in from deckHalfBeam(z). 0 = neither.
        var outboard: Float = 0
        var anchor = Anchor.base
    }

    /// The handles the frame needs.
    struct Parts {
        var mastBase: Float = 0
        var mainRoof: Float = 0
        var scanner: Node?
        var whistle: Node?
        var navLights: [Node] = []
        var deckFloods: [Node] = []
    }

    let materials: Materials
    let rng: Rng
    /// The whole deck, in the boat's own frame: `update` sets its matrix to hers.
    let group = Node("deck")
    private(set) var parts = Parts()
    /// The scanned props placed so far.
    private(set) var props: [(name: String, obj: Node)] = []
    private var scannerAngle = 0.0

    /// scene.js: `new Deck(scene, materials, rng.fork('deck'))`. There is no scene to add to here:
    /// the renderer is handed `group`.
    init(_ materials: Materials, _ rng: Rng) {
        self.materials = materials
        self.rng = rng
        group.matrix = matrix_identity_float4x4
        build()
        group.traverse { o in
            if o.mesh != nil { o.castShadow = true; o.receiveShadow = true }
            o.layers = [.default, .world]
        }
        // The web version drops each prop on deck as its file arrives; here the files are on disk,
        // so they are simply read now. The order is the table's.
        for name in Deck.propOrder { addProp(name, Gltf.load(name)) }
    }

    private func mat(_ tag: String, _ opts: MaterialOptions) -> Material { materials.get(tag, opts) }
    @discardableResult private func add(_ m: Node) -> Node { group.add(m); return m }

    private func build() {
        buildHull()
        buildDecks()
        buildBulwarks()
        buildDeckhouse()
        buildMast()
        buildForedeckGear()
        buildAftGear()
        buildLights()
    }

    // MARK: - the hull

    /// The hull as a lofted shell from the same stations the physics uses, so what you see is what
    /// she floats on. Only the topsides matter here (the rest is under water), but the whole shape is
    /// built so the bow wave has something to break against.
    private func buildHull() {
        var stations: [(z: Float, b: Float, top: Float, keel: Float)] = []
        for i in 0...40 {
            let z = lerp(Float(-11.2), 11.2, Float(i) / 40)
            stations.append((z, deckHalfBeam(z), sheer(z), keelAt(z)))
        }
        let RINGS = 14
        var pos: [V3] = [], uvs: [V2] = [], idx: [UInt32] = []
        for st in stations {
            for r in 0...RINGS {
                let t = Float(r) / Float(RINGS)
                // A section from the keel up to the sheer: round bilge, slab topsides, a little flare.
                let a = t * Float.pi * 0.5
                let flare = 1 + 0.06 * t * t
                let x = st.b * sin(a) * flare
                let y = lerp(st.keel, st.top, pow(t, 0.72))
                pos.append(V3(x, y, st.z))
                uvs.append(V2(x * 1.0, y))
            }
        }
        let row = UInt32(RINGS + 1)
        for s in 0..<UInt32(stations.count - 1) {
            for r in 0..<UInt32(RINGS) {
                let a = s * row + r, b = a + 1, c = a + row, d = c + 1
                idx += [a, c, b, b, c, d]
            }
        }
        func build(_ mirror: Bool) -> MeshData {
            var g = MeshData()
            g.positions = mirror ? pos.map { V3(-$0.x, $0.y, $0.z) } : pos
            g.uvs = uvs
            g.indices = mirror ? idx.reversed() : idx
            g.computeVertexNormals()
            return g
        }
        let hullMat = mat("mat:paint-worn", MaterialOptions(tint: hexLinear(PAINT.hull), roughness: 0.52, desaturate: 0.92, key: "hull"))
        for mirror in [false, true] {
            add(Node(build(mirror), hullMat))
        }
        // The boot top and the sheer strake: the two stripes that make a hull read as a hull.
        let stripe = paint(PAINT.trim, 0.5, 0.05)
        for s: Float in [-1, 1] {
            var pts: [V3] = []
            for i in 0...40 {
                let z = lerp(Float(-11.2), 11.2, Float(i) / 40)
                pts.append(V3(s * deckHalfBeam(z) * 1.002, sheer(z) - 0.17, z))
            }
            let curve = Curve3(pts)
            add(Node(Geometry.tube(curve, tubularSegments: 60, radius: 0.055, radialSegments: 6).scaleUvs(6, 24), stripe))
        }
    }

    /// How deep the keel is at a station: full amidships, rising to the stem and to the transom.
    private func keelAt(_ z: Float) -> Float {
        let bow = clamp01((-z - 4.5) / 6.7)
        return -2.85 * (1 - 0.72 * bow * bow) * (1 - 0.18 * clamp01((z - 7) / 4.2))
    }

    // MARK: - decks and bulwarks

    private func buildDecks() {
        // A working deck is grey-brown with the colour walked out of it, not varnished mahogany.
        let deckMat = mat("mat:deck", MaterialOptions(tint: hexLinear(0xcac2b2), roughness: 0.95, desaturate: 0.9, aoIntensity: 0.7, key: "deck"))
        // The deck as a strip between the bulwarks, following the sheer.
        var g = MeshData()
        let N = 44
        for i in 0...N {
            let z = lerp(Float(-11.0), 11.0, Float(i) / Float(N))
            let b = deckHalfBeam(z) - 0.16
            let y = sheer(z) - 0.02
            g.positions += [V3(-b, y, z), V3(b, y, z)]
            // u along the boat, v across her: a deck is laid fore and aft, never athwartships.
            g.uvs += [V2(z, -b), V2(z, b)]
        }
        for i in 0..<UInt32(N) {
            let a = i * 2
            g.indices += [a, a + 2, a + 1, a + 1, a + 2, a + 3]
        }
        g.computeVertexNormals()
        let deck = add(Node(g, deckMat))
        deck.receiveShadow = true
    }

    private func buildBulwarks() {
        let outside = mat("mat:paint-worn", MaterialOptions(tint: hexLinear(PAINT.topside), roughness: 0.55, desaturate: 0.92, key: "topside"))
        let inside = mat("mat:paint-worn", MaterialOptions(tint: hexLinear(PAINT.bulwarkIn), roughness: 0.66, desaturate: 0.92, key: "bulwark"))
        let capMat = mat("mat:steel-rust", MaterialOptions(tint: hexLinear(0xb9b2a0), key: "cap"))
        // A bulwark 0.9 m high amidships, more forward: it follows the sheer and the half-beam.
        let N = 44
        for s: Float in [-1, 1] {
            let faces: [(Material, Float, Bool)] = [(outside, 0.02, false), (inside, -0.02, true)]
            for (material, off, flip) in faces {
                var g = MeshData()
                for i in 0...N {
                    let z = lerp(Float(-11.05), 10.9, Float(i) / Float(N))
                    let b = deckHalfBeam(z) + off * s
                    let y0 = sheer(z) - 0.05
                    let y1 = y0 + bulwarkHeight(z)
                    g.positions += [V3(s * b, y0, z), V3(s * b, y1, z)]
                    g.uvs += [V2(z, y0), V2(z, y1)]
                }
                for i in 0..<UInt32(N) {
                    let a = i * 2
                    let up = (s > 0) != flip
                    if up { g.indices += [a, a + 2, a + 1, a + 1, a + 2, a + 3] } else { g.indices += [a, a + 1, a + 2, a + 1, a + 3, a + 2] }
                }
                g.computeVertexNormals()
                add(Node(g, material))
            }
            // The capping rail along the top, which is what your eye follows forward.
            var pts: [V3] = []
            for i in 0...N {
                let z = lerp(Float(-11.05), 10.9, Float(i) / Float(N))
                pts.append(V3(s * (deckHalfBeam(z) + 0.01), sheer(z) - 0.05 + bulwarkHeight(z) + 0.03, z))
            }
            add(Node(Geometry.tube(Curve3(pts), tubularSegments: 70, radius: 0.055, radialSegments: 8).scaleUvs(8, 24), capMat))
            // Freeing ports: the slots that let a sea on deck get away again.
            let portMat = paint(0x0b0e0f, 0.9, 0)
            for i in 0..<5 {
                let z = 1.2 + Float(i) * 1.9
                let b = deckHalfBeam(z)
                add(box(0.06, 0.16, 0.42, portMat, s * (b + 0.01), sheer(z) + 0.05, z))
            }
        }
    }

    /// How high the bulwark stands above the deck. It rises forward, but not as far as it would on a
    /// real boat: from a 5.5 m eye a full-height bow bulwark stands only ten degrees under the
    /// horizon and walls off the bottom half of the window.
    private func bulwarkHeight(_ z: Float) -> Float {
        let t = clamp01((-z - 2) / 9)
        return 0.80 + 0.18 * t * t
    }

    // MARK: - the deckhouse the wheelhouse stands on

    private func buildDeckhouse() {
        let skin = mat("mat:paint-worn", MaterialOptions(tint: hexLinear(PAINT.topside), roughness: 0.55, desaturate: 0.92, key: "topside"))
        let h = DECK.houseSole - DECK.mainDeck + 0.1
        let w = DECK.halfWidth * 2
        let d = DECK.deckhouseBack - DECK.deckhouseFront
        let midZ = (DECK.deckhouseBack + DECK.deckhouseFront) / 2
        add(box(w, h, d, skin, 0, DECK.mainDeck + h / 2 - 0.05, midZ))
        // Its roof, which is the little deck in front of the wheelhouse windows.
        let roof = add(panel(w + 0.2, d + 0.2, mat("mat:steel-rust", MaterialOptions(tint: hexLinear(0xa8a295), key: "roof")), 0, DECK.houseSole + 0.02, midZ))
        roof.rotationX = -Float.pi / 2
        roof.receiveShadow = true
        // A low rail round the roof so nobody goes over the side off it.
        let rail = paint(0xcfcabb, 0.5, 0.2)
        for s: Float in [-1, 1] {
            add(bar(V3(s * (DECK.halfWidth + 0.08), DECK.houseSole + 0.42, DECK.deckhouseFront - 0.08),
                    V3(s * (DECK.halfWidth + 0.08), DECK.houseSole + 0.42, DECK.deckhouseBack + 0.08), 0.018, rail))
            for z in [DECK.deckhouseFront - 0.06, midZ, DECK.deckhouseBack + 0.06] {
                add(bar(V3(s * (DECK.halfWidth + 0.08), DECK.houseSole + 0.04, z),
                        V3(s * (DECK.halfWidth + 0.08), DECK.houseSole + 0.42, z), 0.015, rail))
            }
        }
        // Scuttles along the deckhouse side: the crew's cabins.
        let brass = paint(0x8a6a2e, 0.3, 0.88)
        for s: Float in [-1, 1] {
            for i in 0..<3 {
                let z = -1.2 + Float(i) * 1.3
                let ring = Node(Geometry.torus(radius: 0.115, tube: 0.022, radialSegments: 8, tubularSegments: 20).scaleUvs(0.7, 0.14), brass)
                ring.position = V3(s * (DECK.halfWidth + 0.015), DECK.mainDeck + 1.35, z)
                ring.rotationY = Float.pi / 2
                add(ring)
                let glass = Node(Geometry.circle(radius: 0.105, segments: 20), paint(0x10171c, 0.12, 0.3))
                glass.position = V3(s * (DECK.halfWidth + 0.012), DECK.mainDeck + 1.35, z)
                glass.rotationY = s > 0 ? Float.pi / 2 : -Float.pi / 2
                add(glass)
            }
        }
    }

    // MARK: - the mast and its gear

    private func buildMast() {
        let mastMat = mat("mat:paint-worn", MaterialOptions(tint: hexLinear(PAINT.mast), roughness: 0.5, desaturate: 0.92, key: "mast"))
        let steel = mat("mat:steel-rust", MaterialOptions(tint: hexLinear(0x7d8486), key: "gear"))
        let wire = paint(0x2a2d2e, 0.45, 0.6)

        // The foremast: a short pole right forward, carrying the steaming light and the derrick. It is
        // on the centreline, as it must be, but nine metres away it is a pencil line across the view
        // rather than a post through the middle of it.
        let base = sheer(DECK.mastZ)
        let fore = Node(Geometry.cylinder(top: 0.075, bottom: 0.115, height: DECK.mastTop - base, radialSegments: 14).scaleUvs(0.6, 6.5), mastMat)
        fore.position = V3(0, (base + DECK.mastTop) / 2, DECK.mastZ)
        add(fore)
        parts.mastBase = base
        let crossY = base + 2.9
        add(box(2.0, 0.07, 0.09, mastMat, 0, crossY, DECK.mastZ))
        for s: Float in [-1, 1] {
            let z = DECK.mastZ + 1.9
            let b = deckHalfBeam(z) + 0.02
            add(bar(V3(s * 0.95, crossY, DECK.mastZ), V3(s * b, sheer(z) + bulwarkHeight(z), z), 0.009, wire, 6))
            add(bar(V3(s * 0.95, crossY - 0.03, DECK.mastZ), V3(0, DECK.mastTop - 0.4, DECK.mastZ), 0.008, wire, 6))
        }
        // The derrick boom, topped up and lashed, which is the shape that says "she works for a living".
        let boom = Node(Geometry.cylinder(top: 0.048, bottom: 0.065, height: 4.6, radialSegments: 12).scaleUvs(0.35, 4.6), mastMat)
        boom.position = V3(0.30, base + 1.9, DECK.mastZ + 1.7)
        boom.setRotation(-0.46, 0.06, 0.10)
        add(boom)

        // The main mast, stepped on the wheelhouse roof: the radar, the aerials and the whistle. From
        // inside the house it is overhead, so none of it crosses the windows.
        let roof = DECK.houseSole + 2.14
        let main = Node(Geometry.cylinder(top: 0.085, bottom: 0.12, height: DECK.mainMastTop - roof, radialSegments: 14).scaleUvs(0.6, 4.5), mastMat)
        main.position = V3(0, (roof + DECK.mainMastTop) / 2, DECK.mainMastZ)
        add(main)
        let mainCross = roof + 1.5
        add(box(2.4, 0.07, 0.09, mastMat, 0, mainCross, DECK.mainMastZ))
        for s: Float in [-1, 1] {
            add(bar(V3(s * 1.15, mainCross, DECK.mainMastZ), V3(s * 1.3, roof - 0.1, DECK.mainMastZ + 1.5), 0.008, wire, 6))
            // The whip aerials either end of the crosstree.
            add(bar(V3(s * 1.1, mainCross + 0.05, DECK.mainMastZ), V3(s * 1.18, mainCross + 1.7, DECK.mainMastZ), 0.008, wire, 6))
        }
        // The radar scanner, turning at about twenty-four revolutions a minute as a small set does.
        let scanner = Node("scanner")
        scanner.position = V3(0, roof + 2.35, DECK.mainMastZ)
        scanner.add(Node(Geometry.cylinder(top: 0.15, bottom: 0.15, height: 0.18, radialSegments: 16).scaleUvs(0.95, 0.18), steel))
        scanner.add(box(1.7, 0.12, 0.08, paint(0xd9d6cc, 0.5, 0.1), 0, 0.14, 0))
        add(scanner)
        parts.scanner = scanner
        parts.mainRoof = roof

        // The whistle, on the forward face of the main mast.
        let whistle = Node(Geometry.cylinder(top: 0.05, bottom: 0.06, height: 0.28, radialSegments: 14).scaleUvs(0.33, 0.28),
                           paint(0x9a7a34, 0.3, 0.9))
        whistle.position = V3(0, roof + 0.95, DECK.mainMastZ - 0.16)
        whistle.rotationX = 0.25
        add(whistle)
        parts.whistle = whistle
    }

    // MARK: - scanned props on deck

    /// Where the scanned deck props go. These are Poly Haven scans, modelled at their real size in
    /// metres, so none of them is scaled — see the same note on PilotHouse.PROPS.
    ///
    /// What can go where is decided by the sightline, not by taste. The eye is at y 5.52 and looks
    /// out over a sill 0.54 m below it and 1.58 m forward, so the lowest thing visible at a distance
    /// d forward of the eye is at y = 5.52 - 0.342 d. At the fish hatch, six metres out, that is
    /// y 3.6 and the deck is at 2.45: the whole midships deck is under the sill and anything stowed
    /// there would never be seen. Forward of about z = -8.5 the sheer has risen and the sightline has
    /// dropped far enough that the deck comes into view, which is why everything here is right
    /// forward, around the windlass and the foremast, or up on the bulwark capping.
    ///
    ///   onDeck   y is measured up from the deck at that station, sheer(z)
    ///   outboard the prop is on the bulwark that side: x is measured in from deckHalfBeam(z)
    ///   anchor   what the position means: 'base' (default), 'centre', or 'top' for a hanging thing
    static let PROPS: [String: [Prop]] = [
        // Fish crates stacked by the windlass, one askew on the other, as they always are.
        "crate": [
            Prop(pos: V3(1.38, 0.00, -9.74), rot: V3(0, 0.22, 0), onDeck: true),
            Prop(pos: V3(1.44, 0.254, -9.80), rot: V3(0, -0.18, 0), onDeck: true),
        ],
        // Two cans of diesel for the winch, lashed on the port side forward.
        "jerrycan": [
            Prop(pos: V3(-1.34, 0.00, -9.28), rot: V3(0, 0.38, 0), onDeck: true),
            Prop(pos: V3(-1.04, 0.00, -9.44), rot: V3(0, -0.52, 0), onDeck: true),
        ],
        // The lifebuoy on the inside of the port bulwark, where it is to hand and out of the view.
        "lifebuoy": [
            Prop(pos: V3(0.14, 3.02, -8.10), rot: V3(0, Float.pi / 2, 0), outboard: -1, anchor: .centre),
        ],
        // A jacket left hanging on the foremast.
        "lifejacket": [
            Prop(pos: V3(0.16, 3.00, -7.55), rot: V3(0, Float.pi / 2, 0.05), outboard: 1, anchor: .centre),
        ],
        // Tyre fenders over the side, which is where a boat that comes alongside keeps them.
        "fender": [
            Prop(pos: V3(-0.08, 3.02, -7.00), rot: V3(0, Float.pi / 2, 0), outboard: -1, anchor: .centre),
            Prop(pos: V3(-0.08, 3.14, -8.60), rot: V3(0, Float.pi / 2, 0.08), outboard: 1, anchor: .centre),
        ],
        // The deck working light, hung under the foremast crosstree on its own flex.
        "caged_light": [
            Prop(pos: V3(0.26, 5.47, -8.74), rot: V3(0, 0.22, 0), anchor: .top),
        ],
    ]

    /// The table's own order (a dictionary has none), which is the order the props are read in.
    static let propOrder = ["crate", "jerrycan", "lifebuoy", "lifejacket", "fender", "caged_light"]

    /// Drops a loaded glTF prop onto the deck, once for each place the table gives it. The web
    /// version is called from scene.js as each file lands; here `init` calls it with each model
    /// straight from the loader, and a model that could not be read (nil) is simply left off.
    func addProp(_ name: String, _ model: Node?) {
        guard let places = Deck.PROPS[name], let model else { return }
        for spec in places { placeProp(name, model, spec) }
    }

    private func placeProp(_ name: String, _ model: Node, _ spec: Prop) {
        let obj = model.cloneTree()
        obj.traverse { o in
            guard o.mesh != nil else { return }
            o.castShadow = true
            o.receiveShadow = true
            // The web version clones the material here so it can bolt the atmosphere onto the copy
            // (pilot.js: patchPropShader). Every material has the atmosphere already, so the model's
            // own is used as it is.
        }
        obj.setRotation(spec.rot.x, spec.rot.y, spec.rot.z)
        let bounds = obj.box3()
        let centre = (bounds.min + bounds.max) / 2
        let z = spec.pos.z
        let x = spec.outboard != 0 ? spec.outboard * (deckHalfBeam(z) - spec.pos.x) : spec.pos.x
        let y = spec.onDeck ? sheer(z) + spec.pos.y : spec.pos.y
        let yRef = spec.anchor == .centre ? centre.y : (spec.anchor == .top ? bounds.max.y : bounds.min.y)
        obj.position = V3(x - centre.x, y - yRef, z - centre.z)
        obj.traverse { $0.layers = [.default, .world] }
        group.add(obj)
        props.append((name, obj))
    }

    private func buildForedeckGear() {
        let steel = mat("mat:steel-rust", MaterialOptions(tint: hexLinear(0x7a8285), key: "gear"))
        // Flat paint, not a scan: these are small castings, and a 1 m tiled scan on a 0.2 m box shows
        // one stripe of itself. The colour is a warm grey rather than a blue one, because under a
        // northern sky the only light a vertical face gets is blue and a blue-grey goes frankly blue.
        let dark = paint(PAINT.gear, 0.62, 0.22)
        // The anchor windlass right forward.
        let wz: Float = -9.4
        let wy = sheer(wz)
        add(box(1.25, 0.22, 0.62, dark, 0, wy + 0.11, wz))
        for s: Float in [-1, 1] {
            let gy = Node(Geometry.cylinder(top: 0.17, bottom: 0.17, height: 0.2, radialSegments: 16).scaleUvs(1.1, 0.2), steel)
            gy.rotationZ = Float.pi / 2
            gy.position = V3(s * 0.5, wy + 0.32, wz)
            add(gy)
            // The cable running aft into the chain locker.
            add(bar(V3(s * 0.5, wy + 0.3, wz), V3(s * 0.62, wy + 0.04, wz + 0.9), 0.028, steel, 6))
        }
        add(box(0.5, 0.42, 0.42, dark, 0, wy + 0.35, wz + 0.4))

        // The hatch to the fish hold, with its cleats.
        let hz: Float = -5.9
        let hy = sheer(hz)
        let hatchMat = mat("mat:steel-rust", MaterialOptions(tint: hexLinear(0x9aa39a), desaturate: 0.5, key: "hatch"))
        add(box(1.36, 0.19, 1.18, hatchMat, 0, hy + 0.10, hz))
        add(box(1.46, 0.06, 1.28, steel, 0, hy + 0.21, hz))
        // The coaming the hatch sits on, and the cleats round it.
        add(box(1.52, 0.12, 1.34, steel, 0, hy + 0.06, hz))
        for i in 0..<4 {
            let a = (Float(i) / 4) * TAU + 0.78
            add(box(0.1, 0.07, 0.1, steel, cos(a) * 0.8, hy + 0.2, hz + sin(a) * 0.72))
        }

        // Mooring bitts and a fairlead each side.
        for s: Float in [-1, 1] {
            for z: Float in [-10.2, -2.6] {
                let y = sheer(z)
                let b = deckHalfBeam(z) - 0.45
                add(box(0.26, 0.1, 0.26, steel, s * b, y + 0.05, z))
                for dx: Float in [-0.07, 0.07] {
                    let bitt = Node(Geometry.cylinder(top: 0.052, bottom: 0.058, height: 0.34, radialSegments: 12).scaleUvs(0.33, 0.34), steel)
                    bitt.position = V3(s * b + dx, y + 0.27, z)
                    add(bitt)
                }
            }
        }
        // A coil of warp on the deck, and the bight of it running to the bitts.
        let rope = paint(0x554c3a, 0.92, 0)
        let coil = Node("coil")
        coil.position = V3(-1.25, sheer(-7.4) + 0.03, -7.4)
        for i in 0..<10 {
            let ring = i % 5, tier = i / 5
            let r = 0.38 - Float(ring) * 0.064 - Float(tier) * 0.03
            let t = Node(Geometry.torus(radius: r, tube: 0.034, radialSegments: 8, tubularSegments: 30).scaleUvs(2.0, 0.21), rope)
            t.rotationX = Float.pi / 2
            t.position = V3(Float(i % 3 - 1) * 0.010, 0.034 + Float(tier) * 0.060, Float(i % 2) * 0.012)
            coil.add(t)
        }
        add(coil)
    }

    private func buildAftGear() {
        let steel = mat("mat:steel-rust", MaterialOptions(tint: hexLinear(0x7a8285), key: "gear"))
        // Flat paint, not a scan: these are small castings, and a 1 m tiled scan on a 0.2 m box shows
        // one stripe of itself. The colour is a warm grey rather than a blue one, because under a
        // northern sky the only light a vertical face gets is blue and a blue-grey goes frankly blue.
        let dark = paint(PAINT.gear, 0.62, 0.22)
        // The gantry over the stern, which is the silhouette that says "trawler".
        let gz: Float = 8.4
        let gy = sheer(gz)
        let top = gy + 3.3
        for s: Float in [-1, 1] {
            let b = deckHalfBeam(gz) - 0.25
            add(bar(V3(s * b, gy, gz), V3(s * (b - 0.35), top, gz), 0.075, dark, 10))
        }
        add(bar(V3(-deckHalfBeam(gz) + 0.6, top, gz), V3(deckHalfBeam(gz) - 0.6, top, gz), 0.075, dark, 10))
        // Two blocks hanging from it.
        for s: Float in [-1, 1] {
            add(bar(V3(s * 1.1, top, gz), V3(s * 1.1, top - 0.5, gz), 0.02, steel, 6))
            add(box(0.16, 0.26, 0.09, steel, s * 1.1, top - 0.62, gz))
        }
        // The net drum forward of the gantry.
        let drum = Node(Geometry.cylinder(top: 0.72, bottom: 0.72, height: 2.6, radialSegments: 24).scaleUvs(4.5, 2.6), steel)
        drum.rotationZ = Float.pi / 2
        drum.position = V3(0, sheer(6.0) + 0.95, 6.0)
        add(drum)
        // The net itself, wound on: a sleeve of dark mesh.
        let net = Node(Geometry.cylinder(top: 0.92, bottom: 0.92, height: 2.3, radialSegments: 24).scaleUvs(5.8, 2.3),
                       paint(0x2c3a2b, 0.95, 0))
        net.rotationZ = Float.pi / 2
        net.position = drum.position
        add(net)
        for s: Float in [-1, 1] {
            add(box(0.2, 1.1, 0.22, dark, s * 1.45, sheer(6.0) + 0.5, 6.0))
        }
        // The trawl doors stowed against the bulwark, and the winch.
        for s: Float in [-1, 1] {
            let z: Float = 3.4
            let door = box(0.1, 1.15, 1.9, mat("mat:steel-rust", MaterialOptions(tint: hexLinear(0x6f5a43), key: "door")),
                           s * (deckHalfBeam(z) - 0.2), sheer(z) + 0.62, z)
            door.rotationZ = s * 0.08
            add(door)
        }
        add(box(1.9, 0.75, 0.95, dark, 0, sheer(2.9) + 0.38, 2.9))
    }

    // MARK: - lights

    /// A lamp's lens: the web version's bare `MeshStandardMaterial({ color, emissive, ... })`, which
    /// is the one kind of material there that never had the atmosphere bolted on.
    private func lensMaterial(_ hex: Int) -> Material {
        let m = Material(hex: hex, roughness: 0.4, metalness: 0)
        m.setEmissive(hex: hex, intensity: 2.2)
        m.fog = false
        return m
    }

    private func buildLights() {
        let base = parts.mastBase
        // Side lights: red to port, green to starboard, in their screens on the deckhouse corners.
        let housing = paint(0x3a3f42, 0.6, 0.2)
        parts.navLights = []
        let sides: [(Float, Int)] = [(-1, 0xff2a1a), (1, 0x1aff46)]
        for (s, hex) in sides {
            let box1 = box(0.17, 0.26, 0.2, housing, s * (DECK.halfWidth + 0.08), DECK.houseSole - 0.35, DECK.deckhouseFront + 0.15)
            add(box1)
            let lens = Node(Geometry.sphere(radius: 0.065, widthSegments: 14, heightSegments: 10), lensMaterial(hex))
            lens.position = V3(s * (DECK.halfWidth + 0.13), DECK.houseSole - 0.33, DECK.deckhouseFront + 0.08)
            add(lens)
            parts.navLights.append(lens)
        }
        // The masthead light forward and the stern light aft.
        let ends: [(Float, Float, Int)] = [(base + 3.0, DECK.mastZ - 0.1, 0xfff3d8), (sheer(10.6) + 1.3, 10.6, 0xfff3d8)]
        for (y, z, hex) in ends {
            let lens = Node(Geometry.sphere(radius: 0.07, widthSegments: 14, heightSegments: 10), lensMaterial(hex))
            lens.position = V3(0, y, z)
            add(lens)
            parts.navLights.append(lens)
        }
        // Two working floods on the crosstree: the fittings only. They were lights once - half a
        // candela each, five hundred times a cabin lamp - but they pointed down across the wheelhouse
        // and lit the cabin through its walls, and what they lit on deck is behind the viewer and
        // never in frame. The fixtures stay because a crosstree has them.
        parts.deckFloods = []
        let roof = parts.mainRoof
        for s: Float in [-1, 1] {
            let shell = Node(Geometry.cylinder(top: 0.1, bottom: 0.13, height: 0.17, radialSegments: 14).scaleUvs(0.8, 0.17), housing)
            shell.position = V3(s * 1.0, roof + 1.38, DECK.mainMastZ + 0.12)
            shell.rotationX = 1.15
            add(shell)
        }
    }

    // MARK: - the frame

    /// scene.js: `deck.update(dt, boat, { emissiveScale })`. `night` is the web version's shared
    /// `G.uNight` (0 by day, 1 when the sun is well down), which there is no global for here.
    func update(_ dt: Double, _ boat: Boat, emissiveScale: Float = 1, night: Float) {
        group.matrix = boat.matrix
        // The radar turns at about 24 revolutions a minute, as a small-boat set does.
        if let scanner = parts.scanner {
            scannerAngle = (scannerAngle + dt * 2.5).truncatingRemainder(dividingBy: TAUd)
            scanner.rotationY = Float(scannerAngle)
        }
        // A navigation light is drawn at a brightness, not at a radiance: it is divided by whatever
        // exposure the camera has settled on, the same as the stars are, or it goes white at night.
        let screen = emissiveScale
        for lens in parts.navLights {
            lens.material?.emissiveIntensity = (0.1 + 0.9 * night) * 0.9 * screen
        }
        // The deck floods are real lights, so they are in physical units: a few hundred lux on the
        // deck against the sun's hundred thousand.
    }
}
