import Foundation
import Metal
import simd

// Trawler — Everything on the wheelhouse panels: the VHF and its handset, the twin-lever engine
// control, the engine gauges, the breaker panels, the displays, the small switch panels, the chart
// lights, the handhelds in their cradle, the thruster joystick, the compass on the pod. All of it
// modelled and drawn here, to the owner's reference photograph of a real wheelhouse, because there
// is no CC0 scan of a marine instrument and a drawn one can be made exactly as sharp as it needs to
// be and exactly the shape the real one is.
//
// The rule that runs through every device in this file: what is *printed* is a texture, because
// printing is flat; everything that catches the light is geometry. A case is an extruded, bevelled
// rounded rectangle, not a box. A key is a raised cap you could press. A knob is turned on a lathe
// with the flat it really has. A gauge bezel is a ring standing proud of the face and the needle a
// blade standing proud of the dial, so the highlight travels across it when she rolls. A device
// drawn entirely into one texture reads as a sticker the moment the light moves, and the owner's
// first comparison - the real ICOM beside a flat box with two grey blobs - was exactly that.
//
// How sharp is "enough". Everything here is within two metres of the eye, so the rule is the
// project's 1024 pixels per metre and then some: a 260 mm radio fascia drawn on a 1536 px canvas is
// 5900 px/m, a 90 mm gauge face on 512 px is 5700. Both survive a 4K screen with the owner leaning
// in, which is the test (guidelines section 1).
//
// This file holds the helpers, the radio sets and the engine control; PanelParts.swift holds the
// gauges, the displays, the breaker panels and the oddments (panel.js is one file).

/// The typefaces the legends are set in (panel.js: FONT, CONDENSED, MONO).
enum PanelFont {
    static let font = "\"Helvetica Neue\", Helvetica, Arial, sans-serif"
    static let condensed = "\"Arial Narrow\", \"Helvetica Neue\", Helvetica, Arial, sans-serif"
    static let mono = "\"Consolas\", \"Lucida Console\", \"Courier New\", monospace"
}

/// JavaScript's `Math.round`: halves go up.
@inline(__always) func panelRound(_ x: Double) -> Int { Int((x + 0.5).rounded(.down)) }

/// JavaScript's `number.toFixed(digits)`.
@inline(__always) func panelFixed(_ x: Double, _ digits: Int) -> String { String(format: "%.\(digits)f", x) }

/**
 * Polished stainless.
 *
 * A mirror-finish metal is nothing but its reflections, so it is lit by a picture of the room: the
 * house renders a cube map of itself from a point by the wheel (pilot.js, one face a frame) and
 * every chrome in here looks its reflection up in that. The lookup is a small shader of its own
 * (the core's `chromeFragment`) rather than a standard material with an environment map, because a
 * mirror needs nothing a BRDF offers: the reflected radiance, a little Fresnel, and the slightly
 * warm, slightly dark tint that makes stainless read as stainless and not as glass. The cube map
 * is rendered in the scene's own linear radiance, so the chrome follows the exposure from noon to
 * a lamplit night with no scaling of its own.
 *
 * A polished-stainless material: `tone` darkens one that is less bright a metal. Natively this is
 * a `Material` with `chrome` set; its `color` is the web's `uTint` (plain linear numbers there, so
 * copied as they are) and the level of the cube map it reads (`uLod`, 1) is the core's.
 */
func chromeMaterial(_ tone: Float = 1) -> Material {
    let m = Material(color: V3(0.92 * tone, 0.92 * tone, 0.94 * tone))
    m.chrome = true
    m.name = "chrome"
    return m
}

/// Hands the room's cube map to every chrome in it. Kept for callers: natively the renderer gives
/// the cube map to every `chrome` material itself (`DrawContext.chromeEnv`, nil while one of its
/// own faces is being drawn), so there is nothing to hand over.
func setChromeEnv(_ texture: MTLTexture?) {}

/// Kept for callers: the cube map is radiance, so there is no level to set any more.
func setChromeLevel() {}

// The plastics and metals every device here is made of. Each is a function so that a device owns
// its materials; the colours are shared so that the room is one palette.
enum PLASTIC {
    /// The charcoal of a marine electronics case: a hard plastic with a slight sheen.
    static func `case`() -> Material { paint(0x24272b, 0.46, 0.12) }
    /// The matt black of a panel plate, which is what the legends are printed on.
    static func plate() -> Material { paint(0x121417, 0.58, 0.08) }
    /// The soft black of a handset or a rubber knob grip.
    static func rubber() -> Material { paint(0x17191b, 0.72, 0.02) }
    /// Polished stainless: a mirror of the room, see chromeMaterial.
    static func chrome() -> Material { chromeMaterial(1) }
    /// Black-anodised aluminium: the chart lights and the joystick.
    static func anodised() -> Material { paint(0x141618, 0.42, 0.3) }
}

/// Puts a device on the main camera's layer and the interior's (panel.js: interior).
@discardableResult func panelInterior(_ root: Node) -> Node {
    root.setLayers([.default, .interior])
    return root
}

/// A `MeshStandardMaterial({ map: canvasTexture, ... })`: white under the print. A canvas texture
/// is clamped at its edges on the web (three's default wrap), so it is here.
func panelPrinted(_ map: MTLTexture, roughness: Float = 1, metalness: Float = 0, emissiveMap: Bool = false) -> Material {
    let m = Material(color: V3(1, 1, 1), roughness: roughness, metalness: metalness)
    m.map = map
    m.clampMaps = true
    m.emissive = .zero
    if emissiveMap {
        // `emissiveMap: tex, emissive: 0xffffff, emissiveIntensity: 0`: a lit display, off until setLit.
        m.emissiveMap = map
        m.setEmissive(hex: 0xffffff, intensity: 0)
    }
    return m
}

// =============================================================================================
// Geometry helpers: the shapes a real device is made of
// =============================================================================================

/// A rounded rectangle as a Shape, centred on (cx, cy). A Shape is a Path, so it also serves as a hole.
func roundedRectShape(_ w: Float, _ h: Float, _ r: Float, _ cx: Float = 0, _ cy: Float = 0) -> Shape2D {
    var s = Shape2D()
    let x = cx - w / 2, y = cy - h / 2
    let r = max(0.0005, min(r, w / 2, h / 2))
    s.moveTo(x + r, y)
    s.lineTo(x + w - r, y)
    s.quadraticCurveTo(x + w, y, x + w, y + r)
    s.lineTo(x + w, y + h - r)
    s.quadraticCurveTo(x + w, y + h, x + w - r, y + h)
    s.lineTo(x + r, y + h)
    s.quadraticCurveTo(x, y + h, x, y + h - r)
    s.lineTo(x, y + r)
    s.quadraticCurveTo(x, y, x + r, y)
    return s
}

/**
 * Remaps the uvs of every face that looks along +z onto 0..1 across the given width and height, so
 * a printed fascia lands on the front of an extruded case exactly. Everything else keeps the
 * extruder's own uvs, which for a plain material do not matter.
 */
func frontFaceUvs(_ geometry: MeshData, _ w: Float, _ h: Float) -> MeshData {
    var g = geometry
    for i in g.positions.indices where g.normals[i].z > 0.9 {
        g.uvs[i] = V2(g.positions[i].x / w + 0.5, g.positions[i].y / h + 0.5)
    }
    return g
}

/// The geometry of `plate`, for callers that want the mesh data rather than the node.
func plateGeometry(_ w: Float, _ h: Float, _ depth: Float, radius: Float = 0.006, bevel: Float = 0.0025, frontUv: Bool = false) -> MeshData {
    let bevel = min(bevel, depth * 0.45, w * 0.2, h * 0.2)
    let shape = roundedRectShape(w - bevel * 2, h - bevel * 2, max(radius - bevel, 0.0005))
    var g = Geometry.extrude(shape, depth: max(depth - bevel, 0.0005), bevelEnabled: true, bevelThickness: bevel, bevelSize: bevel,
                             bevelSegments: 3, curveSegments: 8)
    // Extrude runs 0..depth along +z with the bevel outside both ends; turn it round so the front
    // bevel is at z = 0 facing +z and the body runs back from there. (`rotateY(Math.PI)` written
    // out, so no rounding of pi leaks into x and z; then `translate(0, 0, -bevel)`.)
    g.positions = g.positions.map { V3(-$0.x, $0.y, -$0.z - bevel) }
    // three's computeVertexNormals on a geometry that is not indexed: face normals.
    g.computeFlatNormals()
    if frontUv { g = frontFaceUvs(g, w, h) }
    return g
}

/**
 * A case or a plate: a rounded rectangle extruded back from z = 0 with a bevel on its front edge.
 * The front face is at z = 0 facing +z and the body behind it, so a device is built with its
 * fascia at the origin and everything on the fascia at small positive z.
 */
func plate(_ w: Float, _ h: Float, _ depth: Float, radius: Float = 0.006, bevel: Float = 0.0025, material: Material? = nil,
           frontUv: Bool = false) -> Node {
    Node(plateGeometry(w, h, depth, radius: radius, bevel: bevel, frontUv: frontUv), material ?? PLASTIC.case())
}

/// A knob or a dome turned on a lathe: `profile` is [radius, y] pairs from the base up.
func lathe(_ profile: [V2], _ material: Material, _ segments: Int = 28) -> Node {
    var g = Geometry.lathe(profile, segments: segments)
    g.computeVertexNormals()
    return Node(g, material)
}

/// A length of round bar between two points (panel.js: bar). Named `panelBar` here because deck.js and
/// pilot.js each have a private `bar` of their own with the same arguments, and two of those in one
/// Swift module are a redeclaration; nothing outside panel.js imports this one.
func panelBar(_ a: V3, _ b: V3, _ radius: Float, _ material: Material, _ segments: Int = 10) -> Node {
    let dir = b - a
    let len = dir.length
    let g = Geometry.cylinder(top: radius, bottom: radius, height: len, radialSegments: segments).scaleUvs(TAU * radius, len)
    let m = Node(g, material)
    m.position = (a + b) * 0.5
    m.quaternion = quatFromTo(V3(0, 1, 0), dir.normalized)
    return m
}

/// A printed label on a thin plate: the white legend strips and black plaques every panel has.
func label(_ text: String, _ w: Float, _ h: Float, bg: String = "#e8e6df", ink: String = "#1a1a1a", size: Double = 0.55,
           bold: Bool = true) -> Node {
    let px = max(96, panelRound(Double(w) * 6000))
    let tex = Art.texture(Art.image(px, max(24, panelRound(Double(px) * Double(h) / Double(w)))) { ctx, cw, ch in
        ctx.fillStyle = bg
        ctx.fillRect(0, 0, cw, ch)
        ctx.fillStyle = ink
        ctx.font = "\(bold ? 700 : 500) \(panelRound(ch * size))px \(PanelFont.condensed)"
        ctx.textAlign = "center"
        ctx.textBaseline = "middle"
        ctx.fillText(text.uppercased(), cw / 2, ch / 2 + ch * 0.02)
    })
    let m = Node(Geometry.plane(w, h), panelPrinted(tex, roughness: 0.6))
    m.userData["tex"] = tex
    return m
}

/**
 * A key cap: a low rounded block with its legend printed on the top, standing proud of a fascia.
 * These are the things a finger goes to, and modelling them is most of what makes a radio read as
 * a radio rather than a photograph of one.
 */
func keyCap(_ legend: String, _ w: Float, _ h: Float, depth: Float = 0.004, colour: String = "#cfd3d7", face: String = "#3a3e43",
            size: Double = 0.5) -> Node {
    let px = 128
    let tex = Art.texture(Art.image(px, max(32, panelRound(Double(px) * Double(h) / Double(w)))) { ctx, cw, ch in
        let g = ctx.createLinearGradient(0, 0, 0, ch)
        g.addColorStop(0, "#4a4f55")
        g.addColorStop(1, face)
        ctx.setFill(g)
        ctx.fillRect(0, 0, cw, ch)
        ctx.fillStyle = colour
        ctx.font = "700 \(panelRound(ch * size))px \(PanelFont.condensed)"
        ctx.textAlign = "center"
        ctx.textBaseline = "middle"
        ctx.fillText(legend, cw / 2, ch / 2 + ch * 0.03)
    })
    let cap = plate(w, h, depth, radius: min(w, h) * 0.25, bevel: 0.0008, material: panelPrinted(tex, roughness: 0.5, metalness: 0.05),
                    frontUv: true)
    cap.userData["tex"] = tex
    return cap
}

/// Seven-segment digits for the LCDs: the one typeface every marine set still uses.
@discardableResult
func panelSevenSegment(_ ctx: Context2D, _ text: String, _ x: Double, _ y: Double, _ digitH: Double, _ colour: String,
                       dim: String? = nil) -> Double {
    let dw = digitH * 0.56, t = digitH * 0.11, gap = digitH * 0.16
    let segs: [Character: [Int]] = [
        "0": [1, 1, 1, 1, 1, 1, 0], "1": [0, 1, 1, 0, 0, 0, 0], "2": [1, 1, 0, 1, 1, 0, 1], "3": [1, 1, 1, 1, 0, 0, 1], "4": [0, 1, 1, 0, 0, 1, 1],
        "5": [1, 0, 1, 1, 0, 1, 1], "6": [1, 0, 1, 1, 1, 1, 1], "7": [1, 1, 1, 0, 0, 0, 0], "8": [1, 1, 1, 1, 1, 1, 1], "9": [1, 1, 1, 1, 0, 1, 1],
        "-": [0, 0, 0, 0, 0, 0, 1], " ": [0, 0, 0, 0, 0, 0, 0],
    ]
    func draw(_ sx: Double, _ on: [Int]) {
        let h2 = digitH / 2
        let bars: [(Double, Double, Double, Double)] = [
            (sx + t, y, dw - 2 * t, t), (sx + dw - t, y + t, t, h2 - 1.5 * t), (sx + dw - t, y + h2 + t * 0.5, t, h2 - 1.5 * t),
            (sx + t, y + digitH - t, dw - 2 * t, t), (sx, y + h2 + t * 0.5, t, h2 - 1.5 * t), (sx, y + t, t, h2 - 1.5 * t),
            (sx + t, y + h2 - t / 2, dw - 2 * t, t),
        ]
        for (i, b) in bars.enumerated() {
            if on[i] != 0 { ctx.fillStyle = colour; ctx.fillRect(b.0, b.1, b.2, b.3) }
            else if let dim { ctx.fillStyle = dim; ctx.fillRect(b.0, b.1, b.2, b.3) }
        }
    }
    var sx = x
    for ch in text { draw(sx, segs[ch] ?? segs[" "]!); sx += dw + gap }
    return sx - gap
}

/// The faint stipple a moulded case has, drawn over a fascia. Seeded, so it is the same each load.
func panelStipple(_ ctx: Context2D, _ w: Double, _ h: Double, _ alpha: Double = 0.06, _ n: Int = 12000) {
    var s: UInt32 = 1234567
    // The web's `(s * 1664525 + 1013904223) >>> 0` stays under 2^53, so it is exactly this.
    func rnd() -> Double { s = s &* 1664525 &+ 1013904223; return Double(s) / 4294967296 }
    ctx.globalAlpha = alpha
    for _ in 0..<n {
        ctx.fillStyle = rnd() < 0.5 ? "#fff" : "#000"
        let x = rnd() * w
        let y = rnd() * h
        ctx.fillRect(x, y, 1.5, 1.5)
    }
    ctx.globalAlpha = 1
}

/// The brushed grain of an anodised plate.
func panelBrushed(_ ctx: Context2D, _ w: Double, _ h: Double, _ alpha: Double = 0.07) {
    ctx.globalAlpha = alpha
    var y = 0
    while Double(y) < h {
        ctx.fillStyle = y % 4 != 0 ? "#ffffff" : "#000000"
        ctx.fillRect(0, Double(y), w, 1)
        y += 2
    }
    ctx.globalAlpha = 1
}

/// A glass over a display or dial: black and additive, so it adds its reflection and takes nothing away.
/// (The web's is a MeshStandardMaterial with AdditiveBlending; this is the same standard material
/// with the same blend, source alpha into one. Neither has an environment map, so what it adds is
/// the lamps' and the sun's highlights.)
func panelGlassMaterial(_ roughness: Float = 0.05) -> Material {
    let m = Material(hex: 0x000000, roughness: roughness, metalness: 0)
    m.transparent = true
    m.blend = .additive
    m.depthWrite = false
    return m
}

// =============================================================================================
// The VHF set and its handset
// =============================================================================================

/**
 * A fixed-mount marine VHF in the pattern of the ICOM M506 the reference shows: a charcoal case
 * 260 mm across, a big amber LCD left of centre, a twelve-key pad to its right, a row of soft keys
 * under the display, the channel knob and the volume/squelch knob, the red DISTRESS button under
 * its flip cover at the lower left, and a speaker grille. The handset hangs on a clip to the right
 * of it and its coiled cord drops to the set's socket.
 */
final class VhfSet {
    typealias Lcd = (x: Float, y: Float, w: Float, h: Float)

    let w: Float
    let h: Float
    let group = Node()
    private(set) var lcd: Lcd?
    private(set) var faceTex: MTLTexture!
    private(set) var lcdTex: MTLTexture!
    private(set) var lcdMat: Material!
    private(set) var knob: Node!
    /// Where the handset's cord plugs in, in the set's frame.
    private(set) var socket = V3.zero

    init(width: Float = 0.262, height: Float = 0.142, depth: Float = 0.16) {
        w = width; h = height
        let W = width, H = height

        // The case, bevelled, with the fascia printed on its face.
        faceTex = Art.texture(drawFascia(1536, panelRound(1536 * Double(H) / Double(W))))
        let face = panelPrinted(faceTex, roughness: 0.5, metalness: 0.1)
        let body = plate(W, H, 0.02, radius: 0.012, bevel: 0.004, material: face, frontUv: true)
        group.add(body)
        // The case behind the fascia is plainer plastic.
        let back = Node(Geometry.box(W - 0.008, H - 0.008, depth - 0.02), PLASTIC.case())
        back.position.z = -(depth - 0.02) / 2 - 0.02
        group.add(back)

        // The LCD: a recess, glass over it, and the lit display behind the glass.
        let lcd: Lcd = (x: -W * 0.165, y: H * 0.14, w: W * 0.34, h: H * 0.40)
        self.lcd = lcd
        lcdTex = Art.texture(drawLcd(640, panelRound(640 * Double(lcd.h) / Double(lcd.w))))
        lcdMat = panelPrinted(lcdTex, roughness: 0.3, metalness: 0, emissiveMap: true)
        let screen = Node(Geometry.plane(lcd.w, lcd.h), lcdMat)
        screen.position = V3(lcd.x, lcd.y, 0.0012)
        group.add(screen)
        let glass = Node(Geometry.plane(lcd.w + 0.004, lcd.h + 0.004), panelGlassMaterial())
        glass.position = V3(lcd.x, lcd.y, 0.0026)
        glass.renderOrder = 6
        group.add(glass)

        // The keypad: four columns by three rows to the right of the display, as the M506 has.
        let keys = [["1", "2", "3", "CH/WX"], ["4", "5", "6", "HI/LO"], ["7", "8", "9", "SCAN"]]
        let kw = W * 0.062, kh = H * 0.095, kx0 = W * 0.085, ky0 = H * 0.30
        for (r, row) in keys.enumerated() {
            for (c, legend) in row.enumerated() {
                let cap = keyCap(legend, kw, kh, size: legend.count > 2 ? 0.34 : 0.55)
                cap.position = V3(kx0 + Float(c) * (kw + W * 0.012), ky0 - Float(r) * (kh + H * 0.035), 0.0015)
                group.add(cap)
            }
        }
        // The soft keys under the display.
        let soft = ["DUAL", "TRI", "MENU", "CLR", "ENT"]
        for (i, legend) in soft.enumerated() {
            let cap = keyCap(legend, W * 0.052, H * 0.085, size: 0.36)
            cap.position = V3(lcd.x - lcd.w / 2 + W * 0.03 + Float(i) * W * 0.064, lcd.y - lcd.h / 2 - H * 0.11, 0.0015)
            group.add(cap)
        }
        // The red-faced 16/9 key under the keypad.
        let k169 = keyCap("16/9", W * 0.062, H * 0.095, colour: "#f3e0d8", face: "#8a2a1e", size: 0.38)
        k169.position = V3(kx0 + 3 * (kw + W * 0.012), ky0 - 3 * (kh + H * 0.035) + H * 0.01, 0.0015)
        group.add(k169)

        // The channel knob: a chrome-ringed rubber-gripped knob at the right. The grip is a 24-sided
        // lathe rather than a round one, so the facets catch the light the way a knurl does.
        let chrome = PLASTIC.chrome(), rubber = PLASTIC.rubber()
        let pointerMat = paint(0xf0f0ea, 0.5, 0)
        let knob = Node()
        knob.add(lathe([[0.0, 0], [0.0165, 0], [0.0165, 0.004], [0.0150, 0.006]], chrome))
        knob.add(lathe([[0.0, 0.006], [0.0148, 0.006], [0.0148, 0.016], [0.0135, 0.019], [0.0, 0.019]], rubber, 24))
        let chPointer = Node(Geometry.box(0.0018, 0.0006, 0.009), pointerMat)
        chPointer.position = V3(0, 0.0192, 0.008)
        knob.add(chPointer)
        knob.rotationX = .pi / 2
        knob.position = V3(W * 0.42, -H * 0.19, 0.001)
        group.add(knob)
        self.knob = knob
        // The volume/squelch knob at the top left, smaller, with a pointer line.
        let vol = Node()
        vol.add(lathe([[0.0, 0], [0.011, 0], [0.011, 0.003], [0.0098, 0.0045]], chrome))
        vol.add(lathe([[0.0, 0.0045], [0.0096, 0.0045], [0.0096, 0.013], [0.0085, 0.015], [0.0, 0.015]], rubber, 24))
        let pointer = Node(Geometry.box(0.0016, 0.0005, 0.007), pointerMat)
        pointer.position = V3(0, 0.0152, 0.005)
        vol.add(pointer)
        vol.rotationX = .pi / 2
        vol.position = V3(-W * 0.38, H * 0.16, 0.001)
        group.add(vol)

        // DISTRESS: a red button in a well under a hinged translucent cover, propped a little open,
        // at the bottom left where the real set has it.
        let wellX = -W * 0.38, wellY = -H * 0.20
        let well = Node(Geometry.box(0.026, 0.026, 0.006), paint(0x0b0c0e, 0.6, 0.05))
        well.position = V3(wellX, wellY, -0.002)
        group.add(well)
        let red = plate(0.016, 0.016, 0.004, radius: 0.002, bevel: 0.001, material: paint(0xc8201a, 0.38, 0.05))
        red.position = V3(wellX, wellY, 0.0005)
        group.add(red)
        let coverGeo = Geometry.box(0.026, 0.026, 0.0015).translated(0, -0.013, 0)
        let coverMat = Material(hex: 0xb0b6bb, roughness: 0.25, metalness: 0.1)
        coverMat.transparent = true
        coverMat.opacity = 0.28
        coverMat.depthWrite = false
        let cover = Node(coverGeo, coverMat)
        cover.renderOrder = 7
        cover.position = V3(wellX, wellY + 0.013, 0.0045)
        cover.rotationX = -0.55
        group.add(cover)

        // The handset socket at the lower right of the case.
        let socket = lathe([[0, 0], [0.009, 0], [0.009, 0.004], [0.006, 0.004], [0.006, 0.001], [0, 0.001]], PLASTIC.plate())
        socket.rotationX = .pi / 2
        socket.position = V3(W * 0.17, -H * 0.42, 0.0005)
        group.add(socket)
        self.socket = socket.position + V3(0, 0, 0.004)

        panelInterior(group)
    }

    /// The fascia: everything printed on the set's face.
    func drawFascia(_ w: Int, _ h: Int) -> Canvas {
        // The web reads `this.lcd` here before it is set, so it is always these proportions.
        let lcd: (x: Double, y: Double, w: Double, h: Double) = self.lcd.map { (Double($0.x), Double($0.y), Double($0.w), Double($0.h)) }
            ?? (x: -0.165 * 0.262, y: 0.14 * 0.142, w: 0.34 * 0.262, h: 0.40 * 0.142)
        return Art.image(w, h) { ctx, w, h in
            let g = ctx.createLinearGradient(0, 0, 0, h)
            g.addColorStop(0, "#30343a")
            g.addColorStop(0.5, "#25282d")
            g.addColorStop(1, "#1b1e22")
            ctx.setFill(g)
            ctx.fillRect(0, 0, w, h)
            panelStipple(ctx, w, h)
            // The display's surround: a slightly raised darker frame round the LCD recess.
            let W = 0.262, H = 0.142
            let lcdX = w * (0.5 + lcd.x / W - lcd.w / W / 2), lcdY = h * (0.5 - lcd.y / H - lcd.h / H / 2)
            let lcdW = w * lcd.w / W, lcdH = h * lcd.h / H
            ctx.fillStyle = "#121416"
            ctx.fillRect(lcdX - w * 0.012, lcdY - h * 0.03, lcdW + w * 0.024, lcdH + h * 0.06)
            ctx.fillStyle = "#060708"
            ctx.fillRect(lcdX, lcdY, lcdW, lcdH)
            // The speaker: a column of slots down the left edge, between the knob and the distress
            // button, where the M506's is.
            ctx.fillStyle = "#0a0b0c"
            for r in 0..<11 {
                let yy = h * (0.17 + Double(r) * 0.062)
                ctx.fillRect(w * 0.015, yy, w * 0.038, h * 0.022)
            }
            // The lettering.
            ctx.fillStyle = "#d7dbdf"
            ctx.textBaseline = "middle"
            ctx.textAlign = "left"
            ctx.font = "800 \(panelRound(h * 0.085))px \(PanelFont.font)"
            ctx.fillText("ICOM", w * 0.17, h * 0.085)
            ctx.font = "600 \(panelRound(h * 0.050))px \(PanelFont.condensed)"
            ctx.globalAlpha = 0.85
            ctx.fillText("VHF MARINE TRANSCEIVER", w * 0.305, h * 0.088)
            ctx.textAlign = "right"
            ctx.fillText("IC-M506", w * 0.945, h * 0.088)
            ctx.textAlign = "center"
            ctx.font = "600 \(panelRound(h * 0.040))px \(PanelFont.condensed)"
            ctx.fillText("VOL / SQL", w * 0.12, h * 0.55)
            ctx.fillText("DISTRESS", w * 0.12, h * 0.95)
            ctx.fillText("CHANNEL  ·  PUSH SQL", w * 0.90, h * 0.955)
            ctx.globalAlpha = 1
            ctx.fillStyle = "#9b1c16"
            ctx.fillRect(w * 0.07, h * 0.585, w * 0.10, h * 0.012)
        }
    }

    /// The LCD's picture: channel 16 on an amber backlight, with the annunciators a set shows.
    func drawLcd(_ w: Int, _ h: Int) -> Canvas {
        Art.image(w, h) { ctx, w, h in
            let g = ctx.createLinearGradient(0, 0, 0, h)
            g.addColorStop(0, "#f6b24a")
            g.addColorStop(1, "#e9972c")
            ctx.setFill(g)
            ctx.fillRect(0, 0, w, h)
            // The LCD's dot structure: a very faint grid, which keeps it from reading as paint.
            ctx.globalAlpha = 0.08
            ctx.fillStyle = "#5a3a10"
            for x in stride(from: 0.0, to: w, by: 4) { ctx.fillRect(x, 0, 1, h) }
            for y in stride(from: 0.0, to: h, by: 4) { ctx.fillRect(0, y, w, 1) }
            ctx.globalAlpha = 1
            let ink = "#2a1d0c", ghost = "rgba(42,29,12,0.10)"
            // The annunciators along the top, the channel large, its name under it, the bars below.
            ctx.fillStyle = ink
            ctx.font = "700 \(panelRound(h * 0.12))px \(PanelFont.font)"
            ctx.textBaseline = "top"
            ctx.textAlign = "left"
            ctx.fillText("INT", w * 0.04, h * 0.05)
            ctx.fillText("DUP", w * 0.20, h * 0.05)
            ctx.fillText("HI", w * 0.36, h * 0.05)
            ctx.textAlign = "right"
            ctx.fillText("BUSY", w * 0.96, h * 0.05)
            ctx.fillStyle = ghost
            ctx.fillText("TX", w * 0.74, h * 0.05)
            panelSevenSegment(ctx, "16", w * 0.34, h * 0.21, h * 0.46, ink, dim: ghost)
            ctx.fillStyle = ink
            ctx.font = "700 \(panelRound(h * 0.105))px \(PanelFont.font)"
            ctx.textAlign = "center"
            ctx.fillText("DISTRESS  SAFETY  CALLING", w * 0.50, h * 0.69)
            ctx.font = "700 \(panelRound(h * 0.10))px \(PanelFont.font)"
            ctx.textAlign = "left"
            ctx.fillText("VOL", w * 0.04, h * 0.84)
            for i in 0..<10 {
                ctx.fillStyle = i < 6 ? ink : ghost
                ctx.fillRect(w * 0.16 + Double(i) * w * 0.03, h * 0.84, w * 0.02, h * 0.11)
            }
            ctx.fillStyle = ink
            ctx.fillText("SQL", w * 0.50, h * 0.84)
            for i in 0..<10 {
                ctx.fillStyle = i < 4 ? ink : ghost
                ctx.fillRect(w * 0.62 + Double(i) * w * 0.03, h * 0.84, w * 0.02, h * 0.11)
            }
        }
    }

    func setLit(_ level: Float, _ emissiveScale: Float = 1) {
        lcdMat.emissiveIntensity = level * 0.55 * emissiveScale
    }
}

/**
 * The handset: a hand-sized black body with a rounded back, the oval speaker grille and a small
 * keypad on its face, the press-to-talk bar down its left side, and the hook on its back that
 * hangs it on the clip. The handset's own frame has its face at +z and its top at +y; `cordTo`,
 * if given, is where its coiled cord goes - the set's socket - in that frame.
 */
final class Handset {
    let group = Node()
    let size: (W: Float, H: Float, D: Float)
    let faceTex: MTLTexture

    init(cordTo: V3? = nil) {
        let rubber = PLASTIC.rubber()
        let W: Float = 0.058, H: Float = 0.112, D: Float = 0.034
        size = (W, H, D)
        let body = plate(W, H, D, radius: 0.014, bevel: 0.006, material: rubber)
        group.add(body)
        faceTex = Art.texture(Art.image(384, panelRound(384 * Double(H) / Double(W))) { ctx, w, h in
            ctx.fillStyle = "#1b1d20"
            ctx.fillRect(0, 0, w, h)
            // The oval grille: concentric rings of holes.
            ctx.fillStyle = "#070809"
            let cx = w / 2, cy = h * 0.27, rx = w * 0.33, ry = h * 0.15
            for ring in 1...4 {
                let n = ring * 7
                for i in 0..<n {
                    let a = Double(i) / Double(n) * TAUd
                    ctx.beginPath()
                    ctx.arc(cx + cos(a) * rx * Double(ring) / 4.4, cy + sin(a) * ry * Double(ring) / 4.4, w * 0.018, 0, TAUd)
                    ctx.fill()
                }
            }
            ctx.beginPath(); ctx.arc(cx, cy, w * 0.02, 0, TAUd); ctx.fill()
            ctx.fillStyle = "#c9cdd1"
            ctx.font = "800 \(panelRound(w * 0.11))px \(PanelFont.font)"
            ctx.textAlign = "center"
            ctx.textBaseline = "middle"
            ctx.fillText("ICOM", cx, h * 0.50)
        })
        let face = Node(Geometry.plane(W - 0.012, H - 0.012), panelPrinted(faceTex, roughness: 0.62, metalness: 0.02))
        face.position.z = 0.0008
        group.add(face)
        // The keys: channel up and down, 16/9, squelch.
        for (legend, s) in [("▲", Float(-1)), ("▼", Float(1))] {
            let cap = keyCap(legend, 0.011, 0.009, size: 0.6)
            cap.position = V3(s * 0.012, -H * 0.12, 0.0015)
            group.add(cap)
        }
        let k16 = keyCap("16/9", 0.020, 0.009, colour: "#f3e0d8", face: "#8a2a1e", size: 0.5)
        k16.position = V3(0, -H * 0.24, 0.0015)
        group.add(k16)
        let sql = keyCap("SQL", 0.020, 0.009, size: 0.5)
        sql.position = V3(0, -H * 0.35, 0.0015)
        group.add(sql)
        // The press-to-talk bar down the left flank.
        let ptt = plate(0.010, 0.046, 0.005, radius: 0.004, bevel: 0.0015, material: paint(0x0e0f11, 0.5, 0.08))
        ptt.rotationY = -.pi / 2
        ptt.position = V3(-W / 2 - 0.001, 0.004, -D / 2)
        group.add(ptt)
        // The hook on the back and the cord's exit at the bottom.
        let hook = Node(Geometry.box(0.014, 0.006, 0.010), rubber)
        hook.position = V3(0, H * 0.30, -D - 0.004)
        group.add(hook)
        let exit = lathe([[0, 0], [0.006, 0], [0.006, 0.012], [0.004, 0.012], [0.004, 0.0], [0, 0]], rubber)
        exit.rotationX = .pi // pointing down
        exit.position = V3(0.006, -H / 2 - 0.002, -D / 2)
        group.add(exit)
        if let cordTo { group.add(coiledCord(V3(0.006, -H / 2 - 0.016, -D / 2), cordTo, rubber)) }
        panelInterior(group)
    }
}

/**
 * A coiled cord from `a` to `b`: a helix wound round a path that sags between its ends under its
 * own weight. A real cord hangs in a catenary and the coils open where it is stretched; the sag
 * here is a sine and the pitch constant, which at two metres is the same thing.
 */
func coiledCord(_ a: V3, _ b: V3, _ material: Material, coilRadius: Float = 0.011, pitch: Float = 0.0085, wireRadius: Float = 0.0028,
                sag: Float = 0.22) -> Node {
    let span = b - a
    let len = span.length
    let turns = max(6, panelRound(Double(len / pitch)))
    let dir = span.normalized
    var side = dir.cross(V3(0, 0, 1))
    if side.lengthSquared < 0.1 { side = dir.cross(V3(1, 0, 0)) }
    side = side.normalized
    let up = side.cross(dir).normalized
    let steps = turns * 10
    var pts: [V3] = []
    for i in 0...steps {
        let t = Float(i) / Float(steps)
        var centre = a + span * t
        centre.y -= sin(t * .pi) * len * sag
        let ang = t * Float(turns) * TAU
        centre += side * (cos(ang) * coilRadius) + up * (sin(ang) * coilRadius)
        pts.append(centre)
    }
    let g = Geometry.tube(Curve3(pts), tubularSegments: steps, radius: wireRadius, radialSegments: 7)
    return Node(g, material)
}

/**
 * The loudhailer / intercom: the small set under the autopilot head on the pod, a charcoal case
 * with a green LCD at the left, four keys under it and a volume knob at the right. Built facing +z.
 */
final class Hailer {
    let group = Node()
    let faceTex: MTLTexture
    let lcdTex: MTLTexture
    let lcdMat: Material

    init(width: Float = 0.145, height: Float = 0.092) {
        let W = width, H = height
        faceTex = Art.texture(Art.image(768, panelRound(768 * Double(H) / Double(W))) { ctx, w, h in
            let g = ctx.createLinearGradient(0, 0, 0, h)
            g.addColorStop(0, "#30343a"); g.addColorStop(1, "#1b1e22")
            ctx.setFill(g); ctx.fillRect(0, 0, w, h)
            panelStipple(ctx, w, h, 0.06, 5000)
            ctx.fillStyle = "#0a0b0c"
            ctx.fillRect(w * 0.08, h * 0.16, w * 0.50, h * 0.40)
            ctx.fillStyle = "#d7dbdf"; ctx.textBaseline = "middle"
            ctx.textAlign = "left"; ctx.font = "800 \(panelRound(h * 0.11))px \(PanelFont.font)"
            ctx.fillText("STANDARD HORIZON", w * 0.08, h * 0.085)
            ctx.textAlign = "right"; ctx.font = "600 \(panelRound(h * 0.075))px \(PanelFont.condensed)"
            ctx.globalAlpha = 0.85; ctx.fillText("VLH-3000  LOUDHAILER", w * 0.94, h * 0.085)
            ctx.textAlign = "center"; ctx.font = "600 \(panelRound(h * 0.07))px \(PanelFont.condensed)"
            ctx.fillText("VOL", w * 0.80, h * 0.93)
            ctx.globalAlpha = 1
        })
        let face = panelPrinted(faceTex, roughness: 0.5, metalness: 0.1)
        group.add(plate(W, H, 0.018, radius: 0.008, bevel: 0.003, material: face, frontUv: true))
        let back = Node(Geometry.box(W - 0.006, H - 0.006, 0.09), PLASTIC.case())
        back.position.z = -0.063
        group.add(back)
        // The LCD.
        let lcd = (x: -W * 0.17, y: H * 0.14, w: W * 0.50, h: H * 0.40)
        lcdTex = Art.texture(Art.image(512, panelRound(512 * Double(lcd.h) / Double(lcd.w))) { ctx, w, h in
            ctx.fillStyle = "#b9d9a4"; ctx.fillRect(0, 0, w, h)
            ctx.globalAlpha = 0.08; ctx.fillStyle = "#1a2a10"
            for x in stride(from: 0.0, to: w, by: 4) { ctx.fillRect(x, 0, 1, h) }
            for y in stride(from: 0.0, to: h, by: 4) { ctx.fillRect(0, y, w, 1) }
            ctx.globalAlpha = 1
            let ink = "#1b2a14"
            ctx.fillStyle = ink; ctx.font = "700 \(panelRound(h * 0.26))px \(PanelFont.font)"; ctx.textBaseline = "top"; ctx.textAlign = "left"
            ctx.fillText("HAIL", w * 0.05, h * 0.08)
            ctx.fillText("FOG  OFF", w * 0.05, h * 0.40)
            ctx.textAlign = "right"
            ctx.fillText("INTERCOM", w * 0.95, h * 0.08)
            panelSevenSegment(ctx, "4", w * 0.80, h * 0.36, h * 0.55, ink, dim: "rgba(27,42,20,0.10)")
        })
        lcdMat = panelPrinted(lcdTex, roughness: 0.3, emissiveMap: true)
        let screen = Node(Geometry.plane(lcd.w, lcd.h), lcdMat)
        screen.position = V3(lcd.x, lcd.y, 0.0012)
        group.add(screen)
        let glass = Node(Geometry.plane(lcd.w + 0.003, lcd.h + 0.003), panelGlassMaterial())
        glass.position = V3(lcd.x, lcd.y, 0.0024); glass.renderOrder = 6
        group.add(glass)
        // The keys.
        for (i, legend) in ["HAIL", "FOG", "LISTEN", "I/C"].enumerated() {
            let cap = keyCap(legend, W * 0.11, H * 0.16, size: 0.42)
            cap.position = V3(-W * 0.37 + Float(i) * W * 0.125, -H * 0.30, 0.0015)
            group.add(cap)
        }
        // The volume knob, with a ring of ridges.
        let knob = Node()
        knob.add(lathe([[0, 0], [0.0135, 0], [0.0135, 0.004], [0.012, 0.006]], PLASTIC.chrome()))
        let rubber = PLASTIC.rubber()
        knob.add(lathe([[0, 0.006], [0.0118, 0.006], [0.0118, 0.016], [0.0105, 0.018], [0, 0.018]], rubber, 28))
        for i in 0..<18 {
            let a = Float(i) / 18 * TAU
            let ridge = Node(Geometry.box(0.002, 0.009, 0.0012), rubber)
            ridge.position = V3(cos(a) * 0.0119, 0.011, sin(a) * 0.0119)
            ridge.rotationY = -a
            knob.add(ridge)
        }
        knob.rotationX = .pi / 2
        knob.position = V3(W * 0.30, -H * 0.08, 0.001)
        group.add(knob)
        panelInterior(group)
    }

    func setLit(_ level: Float, _ emissiveScale: Float = 1) { lcdMat.emissiveIntensity = level * 0.35 * emissiveScale }
}

/**
 * The autopilot's control head: a compact black unit with a small display across its top, two
 * rows of keys under it - the mode keys coloured, as they are on the real thing - and the course
 * knob at the lower right. The display is the caller's (Instruments paints the heading).
 */
final class AutopilotHead {
    let group = Node()
    let faceTex: MTLTexture
    let screen: Node

    init(_ screenMaterial: Material, width: Float = 0.125, height: Float = 0.098) {
        let W = width, H = height
        faceTex = Art.texture(Art.image(640, panelRound(640 * Double(H) / Double(W))) { ctx, w, h in
            let g = ctx.createLinearGradient(0, 0, 0, h)
            g.addColorStop(0, "#2b2e33"); g.addColorStop(1, "#191c20")
            ctx.setFill(g); ctx.fillRect(0, 0, w, h)
            panelStipple(ctx, w, h, 0.06, 4000)
            ctx.fillStyle = "#060708"
            ctx.fillRect(w * 0.08, h * 0.10, w * 0.64, h * 0.36)
            ctx.fillStyle = "#d7dbdf"; ctx.textBaseline = "middle"
            ctx.textAlign = "left"; ctx.font = "800 \(panelRound(h * 0.085))px \(PanelFont.font)"
            ctx.fillText("SIMRAD", w * 0.76, h * 0.16)
            ctx.font = "600 \(panelRound(h * 0.065))px \(PanelFont.condensed)"; ctx.globalAlpha = 0.8
            ctx.fillText("AP44", w * 0.76, h * 0.27)
            ctx.textAlign = "center"
            ctx.fillText("COURSE", w * 0.80, h * 0.95)
            ctx.globalAlpha = 1
        })
        let face = panelPrinted(faceTex, roughness: 0.5, metalness: 0.1)
        group.add(plate(W, H, 0.016, radius: 0.008, bevel: 0.003, material: face, frontUv: true))
        let back = Node(Geometry.box(W - 0.006, H - 0.006, 0.06), PLASTIC.case())
        back.position.z = -0.046
        group.add(back)
        let sw = W * 0.62, sh = H * 0.34
        let screen = Node(Geometry.plane(sw, sh), screenMaterial)
        screen.position = V3(-W * 0.10, H * 0.22, 0.0012)
        group.add(screen)
        self.screen = screen
        let glass = Node(Geometry.plane(sw + 0.003, sh + 0.003), panelGlassMaterial())
        glass.position = V3(-W * 0.10, H * 0.22, 0.0024); glass.renderOrder = 6
        group.add(glass)
        let keys = [
            ("STBY", "#5a5e63", "#f0f2f4"), ("AUTO", "#2a7a3a", "#eafbea"), ("NAV", "#9a7a1a", "#fff6d8"),
            ("◀", "#3a3e43", "#cfd3d7"), ("▶", "#3a3e43", "#cfd3d7"), ("MENU", "#3a3e43", "#cfd3d7"),
        ]
        for (i, (legend, bg, ink)) in keys.enumerated() {
            let cap = keyCap(legend, W * 0.17, H * 0.14, colour: ink, face: bg, size: 0.42)
            cap.position = V3(-W * 0.36 + Float(i % 3) * W * 0.20, -H * 0.10 - Float(i / 3) * H * 0.20, 0.0015)
            group.add(cap)
        }
        let knob = Node()
        knob.add(lathe([[0, 0], [0.012, 0], [0.012, 0.004], [0.0105, 0.006]], PLASTIC.chrome()))
        let rubber = PLASTIC.rubber()
        knob.add(lathe([[0, 0.006], [0.0103, 0.006], [0.0103, 0.015], [0.009, 0.017], [0, 0.017]], rubber, 28))
        for i in 0..<16 {
            let a = Float(i) / 16 * TAU
            let ridge = Node(Geometry.box(0.002, 0.008, 0.0012), rubber)
            ridge.position = V3(cos(a) * 0.0104, 0.0105, sin(a) * 0.0104)
            ridge.rotationY = -a
            knob.add(ridge)
        }
        knob.rotationX = .pi / 2
        knob.position = V3(W * 0.30, -H * 0.18, 0.001)
        group.add(knob)
        panelInterior(group)
    }
}

// =============================================================================================
// The engine control
// =============================================================================================

/**
 * A twin-lever single-station engine control in polished stainless, in the pattern of the chrome
 * Kobelt head the reference shows: a bevelled block of a housing on a base plate, two levers rising
 * from pivots in its top and curving aft, each ending in the flat paddle of a handle, with the
 * red neutral mark on the housing between them. Built with +y up and the levers swinging about x,
 * so the handles come aft toward +z when pulled back. The port lever (−x) is the throttle and the
 * starboard the gear: `set(throttle, gear)`.
 */
final class EngineControl {
    let group = Node()
    let lamp: Node
    private(set) var levers: [Node] = []

    init() {
        let chrome = chromeMaterial(1)
        let base = plate(0.150, 0.125, 0.006, radius: 0.010, bevel: 0.002, material: chrome)
        base.rotationX = -.pi / 2
        base.position.y = 0.006
        group.add(base)
        let housing = plate(0.122, 0.098, 0.092, radius: 0.012, bevel: 0.007, material: chrome)
        housing.rotationX = -.pi / 2
        housing.position.y = 0.098
        group.add(housing)
        for s: Float in [-1, 1] {
            let slot = Node(Geometry.box(0.010, 0.0015, 0.064), paint(0x0a0b0c, 0.6, 0.1))
            slot.position = V3(s * 0.028, 0.0985, 0.0)
            group.add(slot)
        }
        let mark = Node(Geometry.box(0.030, 0.0012, 0.004), paint(0xd0221a, 0.4, 0.05))
        mark.position = V3(0, 0.0988, 0.008)
        group.add(mark)
        let lampMat = Material(hex: 0x4a0d08, roughness: 0.35)
        lampMat.setEmissive(hex: 0xff3a22, intensity: 0)
        let lamp = Node(Geometry.sphere(radius: 0.0045, widthSegments: 12, heightSegments: 8), lampMat)
        lamp.position = V3(0, 0.062, 0.050)
        group.add(lamp)
        self.lamp = lamp

        for s: Float in [-1, 1] {
            let lever = Node()
            lever.position = V3(s * 0.028, 0.080, 0.0)
            let path = Curve3([V3(0, 0, 0), V3(0, 0.070, -0.004), V3(0, 0.130, -0.016), V3(0, 0.172, -0.034)])
            lever.add(Node(Geometry.tube(path, tubularSegments: 18, radius: 0.0058, radialSegments: 10), chrome))
            // The handle: a flattened, rounded paddle lying across the lever's end, the way you cup it.
            let paddle = Node(Geometry.sphere(radius: 1, widthSegments: 20, heightSegments: 12), chrome)
            paddle.scale = V3(0.034, 0.013, 0.021)
            paddle.position = V3(0, 0.178, -0.040)
            paddle.rotationX = -0.35
            lever.add(paddle)
            let neck = Node(Geometry.cylinder(top: 0.0062, bottom: 0.0058, height: 0.012, radialSegments: 12), chrome)
            neck.position = V3(0, 0.170, -0.033)
            neck.rotationX = -0.4
            lever.add(neck)
            group.add(lever)
            levers.append(lever)
        }
        set(0.5, 1)
        panelInterior(group)
    }

    /// Throttle 0..1 (idle to full) and gear -1, 0, 1 (astern, neutral, ahead).
    func set(_ throttle: Float, _ gear: Float) {
        levers[0].rotationX = lerp(0.45, -0.55, clamp01(throttle))
        levers[1].rotationX = -0.48 * (gear > 0 ? 1 : (gear < 0 ? -1 : 0))
    }

    func setLit(_ level: Float, _ emissiveScale: Float = 1) { lamp.material?.emissiveIntensity = level * 0.6 * emissiveScale }
}
