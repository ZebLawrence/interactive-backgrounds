import Metal
import simd

// Trawler — The wheelhouse: the room the whole background is seen from.
//
// Built to the owner's reference photograph of a trawler yacht's pilot house, region by region:
// varnished cherry joinery everywhere; windows with radiused corners in cherry frames with black
// gaskets, set in a cream-painted house side; a cherry pod across the dash carrying a wide nav
// display, a fishfinder, the autopilot stack and three engine gauges under a compass; a thin-rim
// five-spoke stainless wheel on a chrome column; a twin-lever chrome engine control; breaker panels
// in raised cherry frames either side of the wheel, each toggle lit by its own red tell-tale; an
// overhead fascia of gauges, repeaters, the VHF and its handset; side desks with fiddle rails cut
// with oval handholds, two rows of drawers with routed pulls and louvred doors under them; a monitor,
// keyboard, handhelds in their cradle and a thruster stick to starboard; two cream leather helm
// chairs with bolstered seats and winged backs; a teak-and-holly sole.
//
// Nothing in here is a downloaded model. The joinery, the leather and the enamel are scanned
// materials (CC0, see the README); every instrument and set is modelled in Panel.swift as the real one
// is shaped - a case is a bevelled extrusion, a key is a cap you could press, a knob is turned - with
// its printing drawn at better than 5000 pixels to the metre, because nobody publishes a CC0 scan of
// a marine instrument and a drawn one can be made exactly as sharp as it needs to be.
//
// Body coordinates: +x starboard, +y up, +z aft, y = 0 at the waterline.
//
//   4.00  the sole
//   4.80  the dash top, the side desks
//   4.90  the wheel's centre
//   4.98  the windscreen sill
//   5.52  the helmsman's eye
//   6.02  the windscreen head
//   6.14  the deckhead
//
// The composition, worked out from those numbers rather than by nudging a camera about: the eye is
// 1.58 m back from the windscreen, whose sill is 0.54 m below it and whose head is 0.50 m above it.
// Through a 62 degree lens pitched three degrees down the glass fills the middle of the frame, the
// pod on the dash takes the bottom sixth, and the deckhead and the overhead fascia take the top
// fifth. The two front window frames sit 24 degrees off the centreline, clear of where the bow and
// the horizon are. Those numbers are why every rebuild has kept the window openings where they were
// and changed everything inside them.
//
// This file: the constants, the helpers, the house's frame (lights, lamps, controls, update).
// PilotParts.swift: the room itself, build method by build method.

enum HOUSE {
    static let sole: Float = 4.00
    static let deckhead: Float = 6.14
    static let halfWidth: Float = 1.72
    static let front: Float = -1.40 // the windscreen's z: vertical, as the reference yacht's is
    static let back: Float = 1.75
    // The windscreen opening. The sill is 0.54 m below the eye, which leaves room under it for the
    // dash and its pod without either of them climbing into the view.
    static let sill: Float = 4.98
    static let head: Float = 6.02
    static let glassHalf: Float = 1.30
    static let frontHalf: Float = 1.40 // where the front wall ends and the angled corner walls begin
    static let cornerAngle: Float = 52 // the corner walls' angle to the front, in degrees
    static let mullion: Float = 0.70 // the two front window divisions, either side of the centreline
    static let mullionWidth: Float = 0.13
    static let frameInset: Float = 0.04 // how far each window's frame overlaps its glass
    // The side windows. Their sill is a hand above the desks, which is where the outlets live.
    static let sideSill: Float = 5.06
    static let sideHead: Float = 5.82
    // The dash: a counter at desk height across the front of the room, the pod standing on it.
    static let dashTop: Float = 4.80
    static let dashFront: Float = -1.34
    static let dashBack: Float = -0.72
    static let podZ: Float = -1.04 // the pod's face, at its foot
    static let podHeight: Float = 0.38
    static let podDepth: Float = 0.22
    static let podRake: Float = 12
    // The overhead fascia: a cherry panel hung under the deckhead above the window head, raked down
    // toward the helmsman, carrying the gauges and the sets.
    static let overheadY: Float = 6.00
    static let overheadZ: Float = -1.10
    static let overheadRake: Float = 34
    static let overheadHeight: Float = 0.30
    // The side desks: a chart table to port and a desk with a screen to starboard.
    static let deskTop: Float = 4.80
    static let deskInboard: Float = 1.14
    static let deskFront: Float = -0.72 // the dash's aft face: the desks and the dash are one counter
    static let deskBack: Float = 0.72
    // The wheel: hung on a column from the dash's face, its upper half rising in front of the pod.
    static let wheelZ: Float = -0.50
    static let wheelY: Float = 4.90
    static let wheelR: Float = 0.34
    static let wheelTilt: Float = 10
}

/// Where Instruments hangs one of the live screens: the house only says where and how big.
struct Mount {
    var parent: Node
    var position: V3
    var size: (Float, Float)?
    var keysRight: Bool?
    var brand: String?
    var keys: [String]?
}

/// What `update` reads from the web's shared uniforms `G`.
struct HouseSky {
    /// G.uSkyLight: the sky's irradiance on a level surface (linear, the scene's light units). The
    /// fill and the window lights are scaled by its largest component.
    var skyLight = V3.zero
    /// G.uNight: 0 by day, 1 when the sun is well down. Turns the daylight fill off and the lamps on.
    var night: Float = 0
    /// G.uDayTime: the day as 0...1, for the brass clock on the aft bulkhead.
    var dayTime: Double = 0

    init(skyLight: V3 = .zero, night: Float = 0, dayTime: Double = 0) {
        self.skyLight = skyLight
        self.night = night
        self.dayTime = dayTime
    }

    /// The shape the scene's first wiring was written against: the house reads none of the sun's or
    /// the moon's numbers (pilot.js only passes them on to a prop's shader, which the core does itself).
    init(skyLight: V3, sunColor: V3, sunDir: V3, moonColor: V3, moonDir: V3, night: Float, seaBounce: V3, dayTime: Double = 0) {
        self.init(skyLight: skyLight, night: night, dayTime: dayTime)
    }
}

/**
 * Polished stainless: the wheel, the column, the pulls. A matcap of the room (Panel.swift), because
 * this renderer has no environment to reflect and a lit grey came out as pale plastic. It was
 * tried as a full metal (black: no diffuse and nothing to reflect) and as a part-metal (flat); the
 * wheel in the reference is bright where it faces the windows and dark where it faces the dash,
 * and only a reflection does that.
 */
func PILOT_CHROME() -> Material { chromeMaterial(1) }

/**
 * The plan of the forward end of the house, which everything up there is built to: the front wall
 * from -frontHalf to frontHalf, then a corner wall each side at `cornerAngle` to it running back
 * to the side walls. `L` is a corner wall's length, `z1` where the side walls begin, and `n` is a
 * corner wall's inboard normal (for the starboard side; mirror x for port).
 */
func pilotCornerPlan() -> (a: Float, L: Float, z1: Float, n: V3, along: V3) {
    let a = HOUSE.cornerAngle * DEG
    let L = (HOUSE.halfWidth - HOUSE.frontHalf) / cos(a)
    let z1 = HOUSE.front + L * sin(a)
    return (a, L, z1, V3(-sin(a), 0, cos(a)), V3(cos(a), 0, sin(a)))
}

/**
 * The counter's outline in plan, inset from the walls by `inset`, closed along the aft edge at
 * `zBack`: the front, the two corners and the sides, as a list of (x, z) going round clockwise.
 */
func pilotCounterOutline(_ inset: Float, _ zBack: Float) -> [V2] {
    let H = HOUSE.self
    let (a, _, z1, _, _) = pilotCornerPlan()
    // Each edge moved inboard by `inset`; where two meet is worked out from the angle between them.
    let zFront = H.front + inset
    let xFront = H.frontHalf - inset * tan(a / 2)
    let xSide = H.halfWidth - inset
    let zCorner = z1 + inset * (1 - sin(a)) / cos(a)
    return [
        V2(-xSide, zBack), V2(-xSide, zCorner), V2(-xFront, zFront), V2(xFront, zFront), V2(xSide, zCorner), V2(xSide, zBack),
    ]
}

/// A slab with that outline: a Shape in plan, extruded up by `thickness`, with its UVs in metres.
func pilotCounterSlab(_ outline: [V2], _ thickness: Float, _ material: Material, _ yBottom: Float) -> Node {
    var shape = Shape2D()
    for (i, p) in outline.enumerated() { if i == 0 { shape.moveTo(p.x, -p.y) } else { shape.lineTo(p.x, -p.y) } }
    shape.lineTo(outline[0].x, -outline[0].y) // closePath
    var g = Geometry.extrude(shape, depth: thickness, bevelEnabled: false)
        .rotatedX(-.pi / 2) // the shape's y was -z; the extrusion now runs up +y
    g.computeVertexNormals()
    let m = Node(g, material)
    m.position.y = yBottom
    return m
}

extension Node {
    /// three's `translateX/Y/Z`: along the node's own axes, as it is turned now.
    @discardableResult func pilotTranslate(_ x: Float, _ y: Float, _ z: Float) -> Node {
        position += quaternion.act(V3(x, y, z))
        return self
    }
}

/// One of the deckhead's downlights (three's SpotLight, with its shadow camera's numbers).
final class HouseSpot {
    /// In the house's frame.
    let position: V3
    let target: V3
    /// The forward pair, over the dash, are the brighter.
    let forward: Bool
    /// Linear colour (three's `light.color`), and candela.
    var color = hexLinear(0xffe9cf)
    var intensity: Float = 0
    let distance: Float = 5.5
    let angle: Float = 1.1
    let penumbra: Float = 0.35
    let decay: Float = 2
    /// The web's map sizes (the forward pair 1024, the aft pair 512); here each has a slice of the array.
    let shadowMapSize: Int
    let shadowBias: Float = -0.0004
    let shadowNormalBias: Float = 0.02
    let shadowNear: Float = 0.15
    /// `light.shadow.camera.far = 4.5` in the web, which three's SpotLightShadow overrides every frame
    /// with the light's own distance when it has one (`far = light.distance || camera.far`): 5.5.
    let shadowFar: Float = 5.5

    init(position: V3, target: V3, forward: Bool) {
        self.position = position
        self.target = target
        self.forward = forward
        shadowMapSize = forward ? 1024 : 512
    }
}

/// One of the two lights through the glass (three's DirectionalLight and its shadow box).
struct HouseWindowLight {
    /// In the house's frame.
    var position: V3
    var target: V3
    var color = hexLinear(0xe4ecf6)
    var intensity: Float = 0
    let shadowBias: Float = -0.0004
    let shadowNormalBias: Float = 0.03
}

final class PilotHouse {
    let rng: Rng
    let glazing: Glazing
    var materials: Materials { Materials.shared }
    /// On the boat: `update` sets its matrix from the boat's, every frame.
    let group = Node("pilotHouse")

    var parts: [String: Node] = [:]
    /// `parts.domeLamps`, `parts.levers` and `parts.seats` in the web: the lists among the parts.
    var domeLamps: [(light: HouseSpot, lens: Node)] = []
    var levers: [Node] = []
    var seats: [Node] = []
    var mounts: [String: Mount] = [:]
    var gauges: [String: Gauge] = [:]
    var breakerPanels: [BreakerPanel] = []
    var switchPanels: [SwitchPanel] = []
    /// The sets with a display of their own to light (the hailer, the VHF).
    var hailers: [Hailer] = []
    var vhfSets: [VhfSet] = []
    var handsets: [Handset] = []
    var panes: [(mesh: Node, kind: String, width: Float, height: Float)] = []
    var lampMode = "white"
    var lowPower = false

    var control: EngineControl?
    var wiperPanel: BreakerPanel?
    var wiperBreaker = -1
    var chartBulbs: [Node] = []
    var deskSpots: [ChartLightSpot] = []
    var spotLamps: [HouseSpot] = []
    var soleTex: MTLTexture?
    var keyboardTex: MTLTexture?
    var shelfTop: Float = 0
    var mugX: Float = -0.30
    var mugV: Float = 0

    // The fill and the light through the glass (buildFill).
    private let fillSkyColor = hexLinear(0xfff1dc)
    private let fillGroundColor = hexLinear(0x8fb4c8)
    private(set) var fillIntensity: Float = 0
    private(set) var windowLights: [HouseWindowLight] = []
    private(set) var skyLevel: Float = 0
    private(set) var lampLevel: Float = 0
    private(set) var shadowWanted = true
    private(set) var frame = 0
    /// The slices of the shadow array to redraw this frame (update).
    private var refresh: [Int] = []
    // The boat's axes in the world, for the shadow cameras' up vectors (update).
    private var upAft = V3(0, 0, 1), upStbd = V3(1, 0, 0)

    private var controls: [(object: Node, what: String)]?

    /// - Parameters:
    ///   - rng: the scene's `rng.fork("house")` (the house draws nothing from it, as in the web)
    ///   - glazing: what draws the panes (the web hands the house its material)
    init(_ rng: Rng, glazing: Glazing) {
        self.rng = rng
        self.glazing = glazing

        buildFill()
        build()
        group.traverse { o in
            o.layers = [.default, .interior]
            if o.mesh != nil, let material = o.material, !material.transparent {
                o.receiveShadow = true
                // Only things of a size cast a shadow: a wheelhouse full of key caps and toggles would
                // double the shadow pass for shadows no one could see.
                let r = o.mesh!.radius * max(o.scale.x, o.scale.y, o.scale.z)
                o.castShadow = r > 0.04
            }
        }
        // The glass is not part of the room the occlusion pass sees: a pane in its depth buffer would
        // be a wall, and the view through it would darken round every frame.
        for p in panes { p.mesh.layers = [.default] }
    }

    /**
     * The room, as the chrome sees it: a cube map rendered from a point beside the wheel's hub, one
     * face every other frame, so a full refresh costs twelve frames and a frame costs at most one
     * small render of the scene at 128 pixels a side. The wheel, the column and the engine control are all within a
     * metre of the point, which is close enough for a reflection the eye reads as the room; it is
     * rendered in the scene's own radiance, so it carries the exposure with it.
     *
     * The cube map itself is the renderer's (`DrawContext.chromeEnv`); the house says where its camera
     * stands, in the group's frame, and when a face is due (`chromeFaceDue`).
     */
    var chromeEye: V3 { V3(0, HOUSE.wheelY + 0.12, HOUSE.wheelZ + 0.05) }
    /// The cube camera's planes (three's CubeCamera(0.05, 600, ...)).
    let chromeNear: Float = 0.05, chromeFar: Float = 600
    private var cubeTick = 0
    private var cubeFace = 0

    /// The next face of the chrome's cube map to render, if one is due this frame (pilot.js:
    /// renderChromeEnvironment). Called by the scene once a frame, before its own picture.
    func chromeFaceDue() -> Int? {
        // One face every other frame: a full refresh in twelve, a fifth of a second, which the eye
        // does not see in a reflection and which halves what this costs.
        cubeTick += 1
        if cubeTick % (lowPower ? 4 : 2) != 0 { return nil }
        let face = cubeFace
        cubeFace = (cubeFace + 1) % 6
        return face
    }

    /**
     * The light inside the room, which is not the light outside it.
     *
     * Three's hemisphere light and its ambient fill are the whole sky, and they reach in here
     * unoccluded - but the sun does not, because the roof is over it. So on a bright day the cabin
     * sits four stops under the sea in the window and reads as a cave, where in life a wheelhouse
     * with six square metres of glass is a bright room: the sea throws light up through the windows
     * from below, the cream deckhead throws it back down, and the varnish bounces it round again.
     * None of that is in a single hemisphere term, and none of it can be, because three has no
     * global illumination.
     *
     * So the house carries its own fill: warm from above (the deckhead), cool from below (the water
     * through the glass), scaled by the real sky irradiance so it follows the day down to nothing at
     * night, and on the interior layer so that it reaches the room and not the sea.
     */
    private func buildFill() {
        // The fill: HemisphereLight(0xfff1dc, 0x8fb4c8, 0) at (0, deckhead, (front + back) / 2); see `lights`.
        fillIntensity = 0

        // The light through the glass. The fill above is the bounce; this is the direct part - the sky
        // coming in through six square metres of window, which in a real wheelhouse is what puts the
        // shadow under the pod and the wheel's shadow across the dash. Two directional lights from the
        // forward quarters, each with a shadow map fitted to the house, scaled by the sky's irradiance
        // so they go down with the day. Their maps are refreshed in turn (update), because
        // the house and its lights move together and only the wheel and the levers change between.
        windowLights = []
        for s: Float in [-1, 1] {
            windowLights.append(HouseWindowLight(position: V3(s * 1.6, 6.6, -3.0), target: V3(s * 0.3, 4.3, 0.8)))
        }
        shadowWanted = true
        frame = 0
    }

    /**
     * Sets that fill from the sky's own irradiance.
     *
     * A modest number, deliberately. An earlier pass had this at forty and used it to drag the whole
     * cabin up to the brightness of the reference photograph - which worked on the timber and blew
     * every white surface in the room to paper, because a flat fill of that size is thirteen times
     * the entire sky. What the photograph actually shows is a camera exposed for the inside of a
     * room, and that is a question for the meter (see EXPOSURE in Trawler.swift), not for the lamps. So
     * this is left at what it is for: several bounces of light round a varnished room with a cream
     * deckhead, about four times the sky's own term - less the share the window lights now carry
     * as direct light, so the room as a whole is where it was.
     */
    func setFill(_ skyIrradiance: V3, night: Float) {
        // Daylight only. The fill and the window lights stand in for the sky through the glass, and
        // their gains are a day's worth of bounce; the model's night sky is bright enough (it has to
        // be, to show on a display) that the same gains lit the cabin to white after dark - the "big
        // light behind the camera". At night the room is the lamps' and nothing else's.
        let day = 1 - night
        let m = max(skyIrradiance.x, skyIrradiance.y, skyIrradiance.z) * day
        fillIntensity = m * 4.8
        for i in windowLights.indices { windowLights[i].intensity = m * 3.2 }
        skyLevel = m
    }

    func mat(_ tag: String, _ opts: MaterialOptions) -> Material { materials.get(tag, opts) }
    @discardableResult func add(_ mesh: Node) -> Node { group.add(mesh); return mesh }

    /**
     * The lacquered cherry everything in here is made of, shared so it is one material.
     *
     * The scan is a dark cherry and the reference is a honey one: measured at noon the scan's dash
     * top read 73 of 255 in red against the photograph's 190, with the hue right. So the tint is a
     * gain rather than a colour - a colour with components past one, which goes into
     * the material as it is - and it is tuned to put the dash top where the photograph's is. The
     * grain's normal map is turned well down for the same reason: lacquer on cherry is satin, and at
     * full strength the scan's grain read as rough-sawn.
     */
    var cherry: Material {
        mat("mat:cherry", MaterialOptions(tint: V3(2.6, 2.35, 1.8), roughness: 0.18, normalScale: 0.35, key: "cherry"))
    }

    /// The same timber in a flatter veneer, for the big panels: the walls, the sill, the aft bulkhead.
    var cherryPanel: Material {
        let m = mat("mat:cherry-panel", MaterialOptions(tint: V3(1.05, 0.66, 0.36), roughness: 0.26, normalScale: 0.4, key: "cherry-panel"))
        // The walls and the aft bulkhead are single planes of this. The shadow pass draws back
        // faces, so a one-sided plane casts no shadow at all and the sun walked straight through the
        // house: at noon it put more light on the dash than the windows did. Both sides, for shadows.
        m.shadowSide = .double
        return m
    }

    /// The cream-painted house side round the windows, and the headliner.
    var cream: Material {
        mat("mat:enamel", MaterialOptions(tint: hexLinear(0xf3eee3), roughness: 0.62, side: .double, key: "cream"))
    }

    private func build() {
        buildShell()
        buildWindscreen()
        buildSideWindows()
        buildAftBulkhead()
        buildDash()
        buildWheel()
        buildOverhead()
        buildSideDesks()
        buildSeats()
        buildFittings()
    }

    // --- the helpers (pilot.js's module functions; methods here so their plain names stay the house's own) ---

    /// A box with its UVs in metres, so every material tiles at the size the manifest says.
    func box(_ w: Float, _ h: Float, _ d: Float, _ material: Material, _ x: Float = 0, _ y: Float = 0, _ z: Float = 0) -> Node {
        let m = Node(Geometry.box(w, h, d).metreUvsBox(w, h, d), material)
        m.position = V3(x, y, z)
        return m
    }

    /// A flat panel in the xy plane (facing +z), UVs in metres.
    func panel(_ w: Float, _ h: Float, _ material: Material, _ x: Float = 0, _ y: Float = 0, _ z: Float = 0) -> Node {
        let m = Node(Geometry.plane(w, h).metreUvsPlane(w, h), material)
        m.position = V3(x, y, z)
        return m
    }

    /// A length of round bar between two points: handrails, the wheel's spokes, a bullnose edge.
    func bar(_ a: V3, _ b: V3, _ radius: Float, _ material: Material, _ segments: Int = 12) -> Node {
        let dir = b - a
        let len = dir.length
        let g = Geometry.cylinder(top: radius, bottom: radius, height: len, radialSegments: segments).scaleUvs(TAU * radius, len)
        let m = Node(g, material)
        m.position = (a + b) * 0.5
        m.quaternion = quatFromTo(V3(0, 1, 0), dir.normalized)
        return m
    }

    /// A capsule - a rounded cushion or a bolster - along x, y or z, UVs in metres.
    func capsule(_ r: Float, _ len: Float, _ axis: String, _ material: Material, _ x: Float = 0, _ y: Float = 0, _ z: Float = 0) -> Node {
        let m = Node(Geometry.capsule(radius: r, length: len, capSegments: 6, radialSegments: 18).scaleUvs(TAU * r, len + 2 * r), material)
        if axis == "x" { m.rotationZ = .pi / 2 } else if axis == "z" { m.rotationX = .pi / 2 }
        m.position = V3(x, y, z)
        return m
    }

    /**
     * A window frame as this wheelhouse has them: cherry, with the inside corners radiused, a bevel on
     * its room-side edge, and a black rubber gasket between it and the glass. Built in the plane of the
     * glass with +z toward the room; `w` and `h` are the opening the frame surrounds.
     */
    func windowFrame(_ w: Float, _ h: Float, _ material: Material, t: Float = 0.055, depth: Float = 0.030, gasket: Float = 0.014,
                     rOuter: Float = 0.10, rInner: Float = 0.07) -> Node {
        let g = Node()
        var outer = roundedRectShape(w + 2 * t, h + 2 * t, rOuter)
        outer.holes.append(roundedRectShape(w, h, rInner))
        var fg = Geometry.extrude(outer, depth: depth - 0.008, bevelEnabled: true, bevelThickness: 0.004, bevelSize: 0.004, bevelSegments: 2,
                                  curveSegments: 10)
        fg.computeVertexNormals()
        let frame = Node(fg, material)
        frame.position.z = 0.006
        g.add(frame)
        var ring = roundedRectShape(w + 0.004, h + 0.004, rInner)
        ring.holes.append(roundedRectShape(w - 2 * gasket, h - 2 * gasket, max(rInner - gasket, 0.01)))
        let rubber = Node(Geometry.extrude(ring, depth: 0.010, bevelEnabled: false, curveSegments: 10), PLASTIC.rubber())
        rubber.position.z = 0.002
        g.add(rubber)
        return g
    }

    /**
     * A fiddle rail: the raised lip round a desk that stops things sliding off in a sea, cut with the
     * oval handholds the reference has along every edge. Built lying along x, standing in y, with its
     * thickness along z; the caller turns it.
     */
    func fiddle(_ length: Float, _ height: Float, _ thickness: Float, _ material: Material, slot: Float = 0.16, slotH: Float = 0.026,
                pitch: Float = 0.36) -> Node {
        var s = roundedRectShape(length, height, 0.004)
        let n = max(1, Int(floor((length - 0.16) / pitch)))
        let x0 = -(Float(n - 1) * pitch) / 2
        for i in 0..<n { s.holes.append(roundedRectShape(slot, slotH, slotH / 2, x0 + Float(i) * pitch, height * 0.08)) }
        var g = Geometry.extrude(s, depth: thickness - 0.006, bevelEnabled: true, bevelThickness: 0.003, bevelSize: 0.003, bevelSegments: 2,
                                 curveSegments: 8)
        g.computeVertexNormals()
        g = g.translated(0, 0, 0.003)
        return Node(g, material)
    }

    /**
     * A routed finger pull of the kind on every drawer in the reference: an oval scoop with a bevelled
     * lip that catches the light. The scoop is a dark disc flush with the front and the lip is proud
     * of it, which is the opposite of how it is cut and the same in every way the eye can tell.
     */
    func routedPull(_ material: Material, _ w: Float = 0.10, _ h: Float = 0.034) -> Node {
        let g = Node()
        let inner = roundedRectShape(w - 0.012, h - 0.012, (h - 0.012) / 2)
        var lip = roundedRectShape(w, h, h / 2)
        lip.holes.append(roundedRectShape(w - 0.012, h - 0.012, (h - 0.012) / 2))
        var lg = Geometry.extrude(lip, depth: 0.001, bevelEnabled: true, bevelThickness: 0.002, bevelSize: 0.002, bevelSegments: 2,
                                  curveSegments: 8)
        lg.computeVertexNormals()
        let lipMesh = Node(lg, material)
        lipMesh.position.z = 0.002
        g.add(lipMesh)
        let scoop = Node(Geometry.shape(inner, curveSegments: 8), paint(0x3b2512, 0.6, 0))
        scoop.position.z = 0.0006
        g.add(scoop)
        return g
    }

    // --- what can be worked -------------------------------------------------------------------------

    /**
     * Registers the things in the house a click can reach. Each is a mesh (or a group) and the name
     * of what working it does; the scene does the rest.
     */
    func registerControls() {
        var list: [(object: Node, what: String)] = []
        func add(_ object: Node?, _ what: String) { if let object { list.append((object, what)) } }
        add(parts["quadrant"], "throttle")
        add(parts["wheel"], "wheel")
        for l in domeLamps { add(l.lens, "lamp") }
        add(parts["overhead"], "horn")
        add(parts["pod"], "radar")
        add(parts["wiperSwitch"], "wipers")
        controls = list
    }

    /**
     * What a ray hits in the house, or nil. Returns the *name* of the control rather than the mesh,
     * because that is all the caller wants and it keeps the house's insides to itself.
     *
     * The ray is in world (render) coordinates; `direction` need not be unit, but the nearest is
     * judged along it.
     */
    func pick(origin: V3, direction: V3) -> String? {
        if controls == nil { registerControls() }
        let d = direction.normalized
        var best: (distance: Float, what: String)?
        for c in controls ?? [] {
            if let hit = c.object.raycast(origin: origin, direction: d), best == nil || hit < best!.distance {
                best = (hit, c.what)
            }
        }
        return best?.what
    }

    /// Throws the wipers' breaker to match the state the scene keeps.
    func setWipers(_ on: Bool) {
        guard let panel = wiperPanel, wiperBreaker >= 0, panel.breakers.indices.contains(wiperBreaker) else { return }
        if panel.breakers[wiperBreaker].on != on { panel.throwBreaker(wiperBreaker) }
    }

    // --- the frame -----------------------------------------------------------------------------------

    /// Hangs the whole house off the boat, and moves the few things in it that move.
    func update(_ dt: Double, _ boat: Boat, redLight: Bool, lampsOff: Bool, emissiveScale: Float, wipers: Bool, sky: HouseSky) {
        let R = boat.R
        group.matrix = boat.matrix
        let dtF = Float(dt)

        // The wheel follows the rudder, geared about four turns lock to lock.
        if let wheel = parts["wheel"] {
            // The wheel keeps its tilt (rotation.x) under the turn (rotation.z): Euler XYZ, as three composes it.
            wheel.setRotation(HOUSE.wheelTilt * DEG, 0, Float(-boat.rudder * 4.2))
        }
        // The engine control: the throttle lever follows the order, the gear lever sits in ahead.
        control?.set(Float(boat.throttle), boat.throttle > 0.02 ? 1 : 0)

        // The gauges read the boat. A needle that does not move is a sticker.
        let g = gauges
        // (The web reads `boat.rpm` if the boat has one; it does not, so this is the throttle's.)
        let rpm = boat.throttle * 22 + 5
        g["tacho"]?.set(rpm)
        g["tacho2"]?.set(rpm * 0.985)
        g["temp"]?.set(62 + boat.throttle * 24)
        g["temp2"]?.set(63 + boat.throttle * 23)
        g["oil"]?.set(2.4 + boat.throttle * 2.2)
        g["oil2"]?.set(2.5 + boat.throttle * 2.1)
        g["volts"]?.set(13.8 + sin(Double(lampLevel)) * 0.1)
        g["fuel"]?.set(64)
        g["trans"]?.set(16 + boat.throttle * 6)
        g["rudder"]?.set(-boat.rudder * 35)
        g["clino"]?.set(boat.roll * 57.2957795)
        let headingDeg = ((boat.heading * 57.2957795).truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        g["hdg"]?.set(headingDeg)
        g["clock"]?.set((sky.dayTime * 24).truncatingRemainder(dividingBy: 12))
        if let card = parts["compass"]?.userData["card"] as? Node { card.rotationZ = Float(boat.heading) }

        // The mug slides on the dash when she rolls, and fetches up against the pod or the control.
        // Downhill: the boat's rotation is Rz(roll) about the fore-and-aft axis, so a positive roll
        // lifts the starboard side, and the dash then slopes down to port, which is -x. (It slid the
        // other way for a while: the sign was written for the opposite convention.)
        if let mug = parts["mug"] {
            let a = Float(-sin(boat.roll) * 9.81)
            let stick: Float = 0.9
            if abs(a) > stick || abs(mugV) > 1e-3 {
                let s = mugV != 0 ? mugV : a // Math.sign(this.mugV || a)
                mugV += (a - (s > 0 ? 1 : (s < 0 ? -1 : 0)) * stick) * dtF
                mugV *= exp(-dtF / 0.9)
                mugX += mugV * dtF
                if mugX < -0.80 { mugX = -0.80; mugV = abs(mugV) * 0.2 }
                if mugX > 0.40 { mugX = 0.40; mugV = -abs(mugV) * 0.2 }
            }
            mug.position.x = mugX
        }

        setWipers(wipers)
        setFill(sky.skyLight, night: sky.night)
        updateLamps(dtF, night: sky.night, redLight: redLight, lampsOff: lampsOff, emissiveScale: emissiveScale)

        // The house's own shadow maps. The window lights' matter while there is sky; the lamps' while
        // they are lit.
        frame += 1
        let daylight = skyLevel > 1e-4
        let lamplight = lampLevel > 0.02
        shadowWanted = daylight || lamplight
        // One map a frame, in turn, among the lights that are lit: two by day, six by night, eight
        // through the dusk. Nothing in these maps moves but the wheel and the levers.
        // (The slices of the renderer's array: 0, 1 the window lights; 2...5 the deckhead lamps; 6, 7 the desk lamps.)
        var active: [Int] = []
        if daylight { active += Array(0..<windowLights.count) }
        if lamplight { active += Array(2..<(2 + spotLamps.count)) + Array(6..<(6 + deskSpots.count)) }
        refresh = active.isEmpty ? [] : [active[frame % active.count]]
        // The maps keep, but the matrices must not. Between refreshes the boat rolls on, and a lamp's
        // shadow read through the matrix of the frame its map was drawn in stays projected from where
        // the lamp had been: the shadows slid across the room for five
        // frames and snapped back on the sixth, a sawtooth the eye read as the whole cabin flashing.
        // The depth in a map is in the lamp's own space and the lamp and the room move together, so
        // the map stays right; only the matrix has to follow the lamp, every frame (`lights` builds
        // them from the group's matrix as it is when asked).
        //
        // And the matrix has to be the *same* frame the map was drawn in. A shadow camera is aimed
        // with lookAt and an up vector, and a downlight looks straight along world up, so
        // its roll was undefined and settled differently as the boat rolled a fraction of a degree:
        // the map was drawn with one roll and read back with another, and the aft lamps' shadows
        // jumped about the bulkhead. So every house shadow camera takes its up from the boat's own
        // axes - aft for the lamps (which look down), starboard for the window lights (which look in
        // and down) - and the camera's frame is rigid with the room, whatever she does.
        upAft = V3(Float(R[2]), Float(R[5]), Float(R[8])) // R is the boat's rotation, from the top of update()
        upStbd = V3(Float(R[0]), Float(R[3]), Float(R[6]))
    }

    /**
     * The deckhead lamps: white by day in the house, red at night, out when it is bright outside.
     *
     * Two different kinds of number here, and mixing them up is what makes a night scene blow out.
     * The *light* is physical: a wheelhouse lamp puts about five lux on a surface two metres away
     * against the sun's hundred thousand, so against this scene's sun of 6.4 it is a few
     * ten-thousandths, and the lights take candela, which is that times the distance
     * squared. The *lens*, like the stars and the moon, is drawn at a chosen screen brightness and
     * so has to be divided by whatever exposure the camera has adapted to.
     */
    private func updateLamps(_ dt: Float, night: Float, redLight: Bool, lampsOff: Bool, emissiveScale: Float) {
        let red = redLight
        let off: Float = lampsOff ? 0 : 1
        let want = max(night, redLight ? 1 : 0) * off
        lampLevel = lerp(lampLevel, want, 1 - exp(-dt / 1.1))
        let screen = emissiveScale
        for (light, lens) in domeLamps {
            // The forward pair light the dash and cast its shadows; the aft pair are softer, so the
            // room has a direction at night rather than an even wash.
            let cd: Float = light.forward ? (red ? 0.0017 : 0.0040) : (red ? 0.0008 : 0.0019)
            light.intensity = lampLevel * cd
            light.color = V3(1, red ? 0.12 : 0.88, red ? 0.07 : 0.68)
            lens.material?.emissive = V3(1, red ? 0.14 : 0.94, red ? 0.08 : 0.82)
            lens.material?.emissiveIntensity = lampLevel * (red ? 0.45 : 0.75) * screen
        }
        for bulb in chartBulbs { bulb.material?.emissiveIntensity = lampLevel * 0.7 * screen }
        // The desk lamps: a small warm pool on each desk, red with the rest at night.
        for sp in deskSpots {
            sp.intensity = lampLevel * (red ? 0.0004 : 0.0010)
            sp.color = V3(1, red ? 0.12 : 0.84, red ? 0.07 : 0.62)
        }
        // The tell-tales, the meters and the sets' displays, all screen brightnesses.
        let panelLit = max(0.15, lampLevel)
        for p in breakerPanels { p.setLit(panelLit, screen, p.values) }
        for p in switchPanels { p.setLit(panelLit, screen) }
        for s in hailers { s.setLit(max(0.35, lampLevel), screen) }
        for s in vhfSets { s.setLit(max(0.35, lampLevel), screen) }
        for g in gauges.values { g.setLit(lampLevel, screen) }
        control?.setLit(max(0.3, lampLevel), screen)
    }

    // --- the lights, as the renderer takes them -------------------------------------------------------

    /**
     * The wheelhouse's lights for this frame, in render (world) coordinates, through the group's
     * matrix as it stands: the hemisphere fill, the two window lights (shadow slices 0 and 1), the
     * four deckhead lamps (slices 2...5) and the two desk lamps (6, 7) as spots,
     * every shadow matrix, and the slice whose map is to be redrawn this frame.
     *
     * In the web these are three's lights on the house's group. three sums every light in the scene
     * on every standard material a camera draws, so they also fall on the deck outside, as they do
     * here; what keeps the lamps in the room is their size (a few thousandths of a candela) and the
     * spots' 5.5 m cutoff, and what keeps the window lights and the fill honest is that they follow
     * the sky. A camera without the house's layers (the land's mirror image) does not have them.
     */
    /**
     * The fill's "up", in render coordinates: which way its sky colour comes from.
     *
     * three takes a hemisphere light's direction from the light's own position in the world, as if
     * the light were a point on a sphere round the origin (WebGLLights: `direction.setFromMatrixPosition(
     * light.matrixWorld)`, normalised). pilot.js puts the fill at the deckhead, in the house, and the
     * house is wherever the boat is in the render frame - a couple of hundred metres from the origin
     * at the start and up to a couple of thousand before the origin is moved under her - so on the web
     * the fill's "above" is not up at all: it points from the render origin toward the boat, nearly
     * level. A downward face like the deckhead then gets the even mix of the two colours (which is why
     * the web's headliner is a neutral cream and not the blue of the fill's ground colour), and the
     * warm and cool sides lie across the room on whatever bearing the boat is from the origin.
     * This is that direction, for the renderer to shade the fill with (`Frame.spare[0]`); a renderer
     * that wants the fill the comment on buildFill describes uses (0, 1, 0) instead.
     */
    var fillDirection: V3 {
        let p = group.worldMatrix.point(V3(0, HOUSE.deckhead, (HOUSE.front + HOUSE.back) / 2))
        return p.lengthSquared > 0 ? p.normalized : V3(0, 1, 0)
    }

    var lights: HouseLights {
        var out = HouseLights()
        let m = group.worldMatrix
        // HemisphereLight(sky, ground, intensity): colour x intensity on an upward and a downward face.
        out.fillSky = fillSkyColor * fillIntensity
        out.fillGround = fillGroundColor * fillIntensity
        var shadows = [HouseShadow](repeating: HouseShadow(), count: 8)
        // The sky through the windows: a directional light is its position less its target's, and its
        // shadow camera a box (left -2.3, right 2.3, top 2.1, bottom -2.1, near 0.5, far 9) at the
        // light looking at the target.
        for (i, l) in windowLights.enumerated() {
            let eye = m.point(l.position), target = m.point(l.target)
            out.window.append(DirLight(dir: (eye - target).normalized, color: l.color * l.intensity, shadowSlot: 1 + i))
            let proj = simd_float4x4(orthoLeft: -2.3, right: 2.3, bottom: -2.1, top: 2.1, near: 0.5, far: 9)
            shadows[i] = HouseShadow(matrix: proj * simd_float4x4(lookAt: eye, target: target, up: upStbd),
                                     normalBias: l.shadowNormalBias, bias: -l.shadowBias)
        }
        // The deckhead lamps: a spot's shadow camera is a perspective one at the lamp, twice the
        // cone's angle wide, looking at its target.
        for (i, l) in spotLamps.enumerated() {
            let slice = 2 + i
            let eye = m.point(l.position), target = m.point(l.target)
            out.spots.append(SpotLight(position: eye, direction: (target - eye).normalized, color: l.color * l.intensity, distance: l.distance,
                                       decay: l.decay, angle: l.angle, penumbra: l.penumbra, shadowSlice: slice))
            let proj = simd_float4x4(perspectiveFovY: 2 * l.angle, aspect: 1, near: l.shadowNear, far: l.shadowFar)
            shadows[slice] = HouseShadow(matrix: proj * simd_float4x4(lookAt: eye, target: target, up: upAft),
                                         normalBias: l.shadowNormalBias, bias: -l.shadowBias)
        }
        for (i, sp) in deskSpots.enumerated() where i < 2 {
            let slice = 6 + i
            out.spots.append(sp.light(shadowSlice: slice))
            shadows[slice] = HouseShadow(matrix: sp.shadowMatrix(up: upAft), normalBias: sp.shadowNormalBias, bias: -sp.shadowBias)
        }
        out.shadows = shadows
        out.refresh = refresh
        // (pilot.js has no point lights of its own: the scene appends the screens' glows, `instruments.glowLights`.)
        return out
    }
}
