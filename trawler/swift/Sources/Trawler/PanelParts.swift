import Foundation
import Metal
import simd

// Trawler — the second half of panel.js: the gauges, the displays, the breaker panels, and the
// small panels, lights and oddments. The helpers and the radio sets are in Panel.swift.

// =============================================================================================
// Gauges
// =============================================================================================

/**
 * A round instrument face. The sweep is the real one: a marine engine gauge runs its scale over
 * about 250 degrees with the zero at the bottom left, which is why a tachometer's needle points
 * straight up at roughly two thirds of its range rather than at half.
 */
func gaugeFace(label: String = "", unit: String = "", min: Double = 0, max: Double = 100, major: Double = 20, minor: Double = 5,
               redFrom: Double? = nil, dark: Bool = true, blue: Bool = false, size: Int = 512, maker: String = "FARIA",
               sub: String = "") -> Canvas {
    let A0 = 125 * DEGd, A1 = 415 * DEGd
    return Art.image(size, size) { ctx, w, _ in
        let c = w / 2, r = w * 0.5
        let ink = blue ? "#f2f4f8" : dark ? "#f2efe8" : "#1a1a18"
        let faceA = blue ? "#2457a6" : dark ? "#17181a" : "#e8e4d8"
        let faceB = blue ? "#0b2558" : dark ? "#05060a" : "#cfc9b8"
        let g = ctx.createRadialGradient(c, c * 0.86, r * 0.1, c, c, r)
        g.addColorStop(0, faceA)
        g.addColorStop(1, faceB)
        ctx.setFill(g)
        ctx.beginPath(); ctx.arc(c, c, r, 0, TAUd); ctx.fill()
        func at(_ v: Double) -> Double { A0 + (A1 - A0) * clamp01((v - min) / (max - min)) }
        func polar(_ ang: Double, _ rad: Double) -> (Double, Double) { (c + cos(ang) * rad, c + sin(ang) * rad) }
        if let redFrom {
            ctx.strokeStyle = "#d2302a"
            ctx.lineWidth = r * 0.055
            ctx.beginPath(); ctx.arc(c, c, r * 0.80, at(redFrom), at(max)); ctx.stroke()
        }
        ctx.lineCap = "butt"
        var v = min
        while v <= max + 1e-6 {
            defer { v += minor }
            let isMajor = abs(v / major - Double(panelRound(v / major))) < 1e-6
            let ang = at(v)
            ctx.strokeStyle = ink
            ctx.lineWidth = r * (isMajor ? 0.030 : 0.013)
            let p0 = polar(ang, r * (isMajor ? 0.665 : 0.715)), p1 = polar(ang, r * 0.755)
            ctx.beginPath(); ctx.moveTo(p0.0, p0.1); ctx.lineTo(p1.0, p1.1); ctx.stroke()
            if !isMajor { continue }
            let (tx, ty) = polar(ang, r * 0.545)
            ctx.fillStyle = ink
            ctx.font = "600 \(panelRound(r * 0.20))px \(PanelFont.font)"
            ctx.textAlign = "center"; ctx.textBaseline = "middle"
            ctx.fillText(String(panelRound(v)), tx, ty)
        }
        ctx.fillStyle = ink
        ctx.textAlign = "center"
        ctx.font = "500 \(panelRound(r * 0.105))px \(PanelFont.condensed)"
        ctx.globalAlpha = 0.72
        ctx.fillText(maker, c, c - r * 0.30)
        ctx.globalAlpha = 1
        ctx.font = "700 \(panelRound(r * 0.145))px \(PanelFont.condensed)"
        ctx.fillText(label, c, c + r * 0.34)
        if !unit.isEmpty {
            ctx.font = "400 \(panelRound(r * 0.115))px \(PanelFont.condensed)"
            ctx.globalAlpha = 0.8; ctx.fillText(unit, c, c + r * 0.50); ctx.globalAlpha = 1
        }
        if !sub.isEmpty {
            ctx.font = "500 \(panelRound(r * 0.09))px \(PanelFont.condensed)"; ctx.globalAlpha = 0.6
            ctx.fillText(sub, c, c + r * 0.64); ctx.globalAlpha = 1
        }
    }
}

/**
 * A round gauge: a bezel standing proud of the face, the printed dial, a needle a millimetre proud
 * of that, and its own glass. `bezel` is "black" (the engine gauges in the reference have a black
 * bezel with a thin bright ring at the glass) or "chrome" (the clock and barometer aft). The
 * needle is turned by `set(value)` on gaugeFace's sweep. Built facing +z.
 *
 * The web's one options object is the labeled arguments here: gaugeFace's, then the gauge's own
 * (`diameter`, `bezel`, `needle`, `start`).
 */
final class Gauge {
    let min: Double
    let max: Double
    let group = Node()
    let faceTex: MTLTexture
    let faceMat: Material
    let needle: Node

    init(label: String = "", unit: String = "", min: Double = 0, max: Double = 100, major: Double = 20, minor: Double = 5,
         redFrom: Double? = nil, dark: Bool = true, blue: Bool = false, size: Int = 512, maker: String = "FARIA", sub: String = "",
         diameter: Float = 0.090, bezel: String = "black", needle needleColour: Int = 0xf2f0ea, start: Double? = nil) {
        let d = diameter
        let r = d / 2
        self.min = min
        self.max = max
        let ring = bezel == "chrome" ? PLASTIC.chrome() : paint(0x111317, 0.42, 0.25)
        let bezelNode = lathe([[r * 0.80, 0], [r * 1.02, 0], [r * 1.02, 0.004], [r * 0.98, 0.009], [r * 0.90, 0.011], [r * 0.86, 0.011]], ring, 44)
        bezelNode.rotationX = .pi / 2
        group.add(bezelNode)
        let lip = Node(Geometry.torus(radius: r * 0.88, tube: 0.0012, radialSegments: 8, tubularSegments: 48), PLASTIC.chrome())
        lip.position.z = 0.011
        group.add(lip)
        let can = Node(Geometry.cylinder(top: r * 0.86, bottom: r * 0.82, height: 0.055, radialSegments: 28, heightSegments: 1, openEnded: true),
                       paint(0x15171a, 0.62, 0.25, side: .double))
        can.rotationX = .pi / 2
        can.position.z = -0.0275
        group.add(can)

        // The dial, with its own map as an emissive map too: at night a marine gauge's dial is lit
        // from behind, and setLit turns that up as the panel lighting comes on.
        faceTex = Art.texture(gaugeFace(label: label, unit: unit, min: min, max: max, major: major, minor: minor, redFrom: redFrom, dark: dark,
                                        blue: blue, size: size, maker: maker, sub: sub))
        faceMat = panelPrinted(faceTex, roughness: 0.66, metalness: 0, emissiveMap: true)
        let face = Node(Geometry.circle(radius: r * 0.86, segments: 44), faceMat)
        face.position.z = 0.003
        group.add(face)

        let needle = Node()
        let blade = Node(Geometry.box(r * 0.66, r * 0.05, 0.0014), paint(needleColour, 0.42, 0.05))
        blade.position = V3(r * 0.31, 0, 0.0065)
        needle.add(blade)
        let tail = Node(Geometry.box(r * 0.18, r * 0.07, 0.0014), paint(needleColour, 0.42, 0.05))
        tail.position = V3(-r * 0.09, 0, 0.0065)
        needle.add(tail)
        let hub = Node(Geometry.cylinder(top: r * 0.08, bottom: r * 0.08, height: 0.005, radialSegments: 16), paint(0x0c0d0f, 0.4, 0.3))
        hub.rotationX = .pi / 2
        hub.position.z = 0.0075
        needle.add(hub)
        group.add(needle)
        self.needle = needle

        let glass = Node(Geometry.circle(radius: r * 0.87, segments: 44), panelGlassMaterial(0.06))
        glass.position.z = 0.0105
        glass.renderOrder = 6
        group.add(glass)
        set(start ?? min)
        panelInterior(group)
    }

    func set(_ value: Double) {
        let span = max - min
        let t = clamp01((value - min) / (span != 0 ? span : 1))
        needle.rotationZ = Float(-(125 * DEGd + t * 290 * DEGd))
    }

    /// The dial's backlight, a screen brightness like every other lit thing in the house.
    func setLit(_ level: Float, _ emissiveScale: Float = 1) { faceMat.emissiveIntensity = level * 0.6 * emissiveScale }
}

// =============================================================================================
// Displays
// =============================================================================================

/**
 * A bezelled display: the chartplotter, the fishfinder, the overhead repeaters. The bezel is a
 * bevelled charcoal case with a row of keys along its lower edge (or down its right side) and a
 * brand strip; the screen is whatever material the caller hands in (Instruments paints the live
 * ones), a hair behind the bezel's face under a glass. Built facing +z, centred on the screen.
 */
final class Display {
    static let defaultKeys = ["MENU", "PAGE", "MOB", "RANGE", "ENT"]
    static let defaultBrand = "FURUNO"

    let group = Node()
    /// The bezel: its size, and where its centre is from the screen's.
    let size: (w: Float, h: Float, x: Float, y: Float)
    let screen: Node

    init(_ screenMaterial: Material, width: Float = 0.30, height: Float = 0.22, keys: [String] = Display.defaultKeys,
         brand: String = Display.defaultBrand, keysRight: Bool = false, depth: Float = 0.030) {
        let bezW = width + (keysRight ? 0.078 : 0.046), bezH = height + (keysRight ? 0.046 : 0.082)
        let body = plate(bezW, bezH, depth, radius: 0.010, bevel: 0.004, material: PLASTIC.case())
        body.position = V3(keysRight ? 0.016 : 0, keysRight ? 0 : -0.018, 0)
        group.add(body)
        size = (w: bezW, h: bezH, x: body.position.x, y: body.position.y)
        let screen = Node(Geometry.plane(width, height), screenMaterial)
        screen.position.z = 0.0012
        group.add(screen)
        self.screen = screen
        let border = Node(Geometry.plane(width + 0.014, height + 0.014), paint(0x050607, 0.3, 0.1))
        border.position.z = 0.0006
        group.add(border)
        let glass = Node(Geometry.plane(width + 0.014, height + 0.014), panelGlassMaterial(0.04))
        glass.position.z = 0.0022
        glass.renderOrder = 6
        group.add(glass)
        let kw: Float = 0.020, kh: Float = 0.011
        for (i, legend) in keys.enumerated() {
            let cap = keyCap(legend, kw, kh, size: 0.42)
            if keysRight { cap.position = V3(width / 2 + 0.030, height / 2 - 0.012 - Float(i) * (kh + 0.006), 0.0015) }
            else { cap.position = V3(-width / 2 + 0.02 + Float(i) * (kw + 0.008), -height / 2 - 0.028, 0.0015) }
            group.add(cap)
        }
        let tag = label(brand, 0.05, 0.009, bg: "#1c1f23", ink: "#c9ced3", size: 0.7)
        if keysRight { tag.position = V3(width / 2 + 0.030, -height / 2 + 0.012, 0.0015) }
        else { tag.position = V3(width / 2 - 0.03, -height / 2 - 0.028, 0.0015) }
        group.add(tag)
        panelInterior(group)
    }
}

// =============================================================================================
// The breaker panels
// =============================================================================================

/**
 * A DC distribution panel of the kind on either side of the wheel: a black plate in a bevelled
 * frame, two digital meters along the top, a legend for each circuit, and two columns of breakers
 * - each a small black toggle standing proud of the plate with a red tell-tale beside it that
 * lights when the circuit is live. Built facing +z.
 */
final class BreakerPanel {
    /// One of the digital meters: a canvas redrawn when its reading changes.
    final class Meter {
        let canvas: Canvas
        let ctx: Context2D
        let tex: MTLTexture
        let mat: Material
        let mesh: Node
        let kind: String
        var shown: String?

        init(canvas: Canvas, tex: MTLTexture, mat: Material, mesh: Node, kind: String) {
            self.canvas = canvas
            ctx = Context2D(canvas)
            self.tex = tex
            self.mat = mat
            self.mesh = mesh
            self.kind = kind
        }
    }

    /// One breaker: its toggle, its tell-tale, and whether it is made.
    final class Breaker {
        let lever: Node
        let led: Node
        var on: Bool
        let name: String

        init(lever: Node, led: Node, on: Bool, name: String) {
            self.lever = lever
            self.led = led
            self.on = on
            self.name = name
        }
    }

    let group = Node()
    let w: Float
    let h: Float
    let plateTex: MTLTexture
    private(set) var meters: [Meter] = []
    private(set) var breakers: [Breaker] = []
    /// The meters' readings, for the house to keep with the panel (pilot.js hangs `values` on it and
    /// hands them back to `setLit`).
    var values: [Double] = []

    init(_ circuits: [String], width: Float = 0.30, height: Float = 0.42, title: String = "DC DISTRIBUTION",
         meters meterNames: [String] = ["VOLTS", "AMPS"], on: [Int] = []) {
        w = width; h = height
        let perCol = Int((Double(circuits.count) / 2).rounded(.up))
        let topBand = height * 0.26
        let rowH = (height - topBand - 0.02) / Float(perCol)
        let heightD = Double(height), topBandD = heightD * 0.26
        let rowHD = (heightD - topBandD - 0.02) / Double(perCol)

        plateTex = Art.texture(Art.image(1024, panelRound(1024 * Double(height) / Double(width))) { ctx, w, h in
            ctx.fillStyle = "#0f1113"
            ctx.fillRect(0, 0, w, h)
            panelBrushed(ctx, w, h)
            ctx.fillStyle = "#d9dde1"
            ctx.textAlign = "center"; ctx.textBaseline = "middle"
            ctx.font = "700 \(panelRound(w * 0.045))px \(PanelFont.condensed)"
            ctx.fillText(title, w / 2, h * 0.035)
            for (i, m) in meterNames.enumerated() {
                let mx = w * (0.28 + Double(i) * 0.44)
                ctx.fillStyle = "#1e2226"
                ctx.fillRect(mx - w * 0.16, h * 0.07, w * 0.32, h * 0.085)
                ctx.fillStyle = "#9aa0a6"
                ctx.font = "600 \(panelRound(w * 0.034))px \(PanelFont.condensed)"
                ctx.fillText(m, mx, h * 0.175)
            }
            ctx.fillStyle = "rgba(200,210,220,0.3)"
            ctx.fillRect(w * 0.05, h * 0.215, w * 0.90, 2)
            ctx.textAlign = "left"
            for (i, name) in circuits.enumerated() {
                let col = i / perCol, k = i % perCol
                let cx = w * (0.05 + Double(col) * 0.50), cy = h * (topBandD / heightD) + (Double(k) + 0.5) * rowHD / heightD * h
                ctx.fillStyle = "#e4e8eb"
                ctx.font = "600 \(panelRound(w * 0.031))px \(PanelFont.condensed)"
                ctx.fillText(name.uppercased(), cx + w * 0.185, cy - h * 0.004)
                ctx.globalAlpha = 0.55
                ctx.font = "500 \(panelRound(w * 0.024))px \(PanelFont.condensed)"
                ctx.fillText("\([5, 10, 15, 20, 30][i % 5]) A", cx + w * 0.185, cy + h * 0.016)
                ctx.globalAlpha = 1
            }
        })
        let face = Node(Geometry.plane(width, height), panelPrinted(plateTex, roughness: 0.5, metalness: 0.3))
        group.add(face)
        let frame = plate(width + 0.016, height + 0.016, 0.012, radius: 0.004, bevel: 0.002, material: PLASTIC.plate())
        frame.position.z = -0.0005
        group.add(frame)

        meters = meterNames.enumerated().map { i, m in
            let canvas = Art.image(256, 96) { ctx, w, h in ctx.fillStyle = "#0d1a0f"; ctx.fillRect(0, 0, w, h) }
            let tex = GPU.shared.dynamicTexture(width: 256, height: 96)
            GPU.shared.update(tex, from: canvas)
            let mat = panelPrinted(tex, roughness: 0.3, emissiveMap: true)
            let mesh = Node(Geometry.plane(width * 0.30, height * 0.075), mat)
            mesh.position = V3(-width / 2 + width * (0.28 + Float(i) * 0.44), height / 2 - height * 0.1125, 0.0012)
            mesh.userData["tex"] = tex
            group.add(mesh)
            return Meter(canvas: canvas, tex: tex, mat: mat, mesh: mesh, kind: m)
        }

        let toggleMat = paint(0x1a1c1f, 0.45, 0.2)
        for (i, name) in circuits.enumerated() {
            let col = i / perCol, k = i % perCol
            let x = -width / 2 + width * (0.05 + Float(col) * 0.50) + width * 0.06
            let y = height / 2 - topBand - (Float(k) + 0.5) * rowH
            let boss = lathe([[0, 0], [0.0055, 0], [0.0055, 0.0025], [0.0040, 0.0035], [0, 0.0035]], PLASTIC.plate())
            boss.rotationX = .pi / 2
            boss.position = V3(x, y, 0)
            group.add(boss)
            let lever = Node()
            lever.position = V3(x, y, 0.0035)
            let stem = Node(Geometry.cylinder(top: 0.0018, bottom: 0.0022, height: 0.012, radialSegments: 10), toggleMat)
            stem.position.y = 0.006
            lever.add(stem)
            let tip = Node(Geometry.sphere(radius: 0.0028, widthSegments: 12, heightSegments: 8), toggleMat)
            tip.position.y = 0.0125
            lever.add(tip)
            group.add(lever)
            let ledMat = Material(hex: 0x3a0806, roughness: 0.35)
            ledMat.setEmissive(hex: 0xff2a1c, intensity: 0)
            let led = Node(Geometry.sphere(radius: 0.0022, widthSegments: 10, heightSegments: 8), ledMat)
            led.position = V3(x + width * 0.075, y, 0.0015)
            group.add(led)
            breakers.append(Breaker(lever: lever, led: led, on: on.contains(i), name: name))
        }
        apply()
        panelInterior(group)
    }

    /// Tilts each toggle to its state: up is on. The lever's rest is along +z, out of the panel.
    func apply() {
        for b in breakers { b.lever.rotationX = .pi / 2 + (b.on ? -0.55 : 0.55) }
    }

    @discardableResult func throwBreaker(_ i: Int) -> Bool {
        guard breakers.indices.contains(i) else { return false }
        let b = breakers[i]
        b.on.toggle(); apply(); return b.on
    }

    /**
     * The tell-tales and the meters, as screen brightnesses following the camera's exposure.
     * `values` is one number per meter, in the order the meters were named.
     */
    func setLit(_ level: Float, _ emissiveScale: Float = 1, _ values: [Double] = []) {
        for b in breakers { b.led.material?.emissiveIntensity = (b.on ? 0.6 : 0) * level * emissiveScale }
        for (i, m) in meters.enumerated() {
            let v = panelFixed(i < values.count ? values[i] : 0, 1)
            if v != m.shown {
                let ctx = m.ctx, w = Double(m.canvas.width), h = Double(m.canvas.height)
                ctx.fillStyle = "#0d1a0f"; ctx.fillRect(0, 0, w, h)
                ctx.fillStyle = "#8ff07a"
                ctx.font = "700 \(panelRound(h * 0.78))px \(PanelFont.mono)"
                ctx.textAlign = "right"; ctx.textBaseline = "middle"
                ctx.fillText(v, w * 0.92, h * 0.55)
                GPU.shared.update(m.tex, from: m.canvas)
                m.shown = v
            }
            m.mat.emissiveIntensity = 0.45 * level * emissiveScale
        }
    }
}

// =============================================================================================
// The small panels, lights and oddments
// =============================================================================================

/// A plain black plate with its four screws: the blanking panel at the left of the fascia.
func blankPanel(_ w: Float, _ h: Float) -> Node {
    let g = Node()
    g.add(plate(w, h, 0.004, radius: 0.004, bevel: 0.001, material: PLASTIC.plate()))
    let chrome = PLASTIC.chrome()
    for sx: Float in [-1, 1] {
        for sy: Float in [-1, 1] {
            let screw = lathe([[0, 0], [0.0035, 0], [0.0035, 0.0012], [0.0028, 0.002], [0, 0.002]], chrome, 16)
            screw.rotationX = .pi / 2
            screw.position = V3(sx * (w / 2 - 0.012), sy * (h / 2 - 0.012), 0.0005)
            g.add(screw)
        }
    }
    return panelInterior(g)
}

/**
 * A small switch panel of the kind that sits between the instruments overhead: a black plate with
 * a rotary selector and a pair of knobs across the top, and a lower section of push buttons with
 * tell-tales. `legends` names the lower buttons. Built facing +z.
 */
final class SwitchPanel {
    let group = Node()
    let tex: MTLTexture
    private(set) var lamps: [Node] = []
    var lit: [Int]

    init(_ legends: [String] = ["NAV", "ANCHOR", "DECK", "SPOT"], width: Float = 0.15, height: Float = 0.24, title: String = "LIGHTING",
         lit: [Int] = [0]) {
        tex = Art.texture(Art.image(512, panelRound(512 * Double(height) / Double(width))) { ctx, w, h in
            ctx.fillStyle = "#121416"; ctx.fillRect(0, 0, w, h)
            panelBrushed(ctx, w, h, 0.06)
            ctx.fillStyle = "#d9dde1"; ctx.textAlign = "center"; ctx.textBaseline = "middle"
            ctx.font = "700 \(panelRound(w * 0.075))px \(PanelFont.condensed)"
            ctx.fillText(title, w / 2, h * 0.045)
            ctx.font = "600 \(panelRound(w * 0.055))px \(PanelFont.condensed)"
            for (i, t) in ["DIM", "PANEL", "WIPER"].enumerated() { ctx.fillText(t, w * (0.22 + Double(i) * 0.28), h * 0.30) }
            ctx.fillStyle = "rgba(200,210,220,0.3)"; ctx.fillRect(w * 0.06, h * 0.40, w * 0.88, 2)
            ctx.fillStyle = "#d9dde1"
            for (i, t) in legends.enumerated() {
                ctx.fillText(t.uppercased(), w * (0.27 + Double(i % 2) * 0.46), h * (0.52 + Double(i / 2) * 0.20))
            }
        })
        self.lit = lit
        let face = Node(Geometry.plane(width, height), panelPrinted(tex, roughness: 0.5, metalness: 0.3))
        group.add(face)
        let frame = plate(width + 0.012, height + 0.012, 0.010, radius: 0.004, bevel: 0.002, material: PLASTIC.plate())
        frame.position.z = -0.0005
        group.add(frame)
        let chrome = PLASTIC.chrome(), rubber = PLASTIC.rubber()
        let pointerMat = paint(0xf0f0ea, 0.5, 0)
        for (i, fx) in [Float(0.22), 0.50, 0.78].enumerated() {
            let k = Node()
            k.add(lathe([[0, 0], [0.011, 0], [0.011, 0.004], [0.0092, 0.006]], chrome))
            k.add(lathe([[0, 0.006], [0.0090, 0.006], [0.0090, 0.014], [0.0078, 0.016], [0, 0.016]], rubber))
            let ptr = Node(Geometry.box(0.0016, 0.0006, 0.007), pointerMat)
            ptr.position = V3(0, 0.0162, 0.0045)
            k.add(ptr)
            k.setRotation(.pi / 2, 0.3 + Float(i) * 0.8, 0)
            k.position = V3(-width / 2 + width * fx, height / 2 - height * 0.17, 0.001)
            group.add(k)
        }
        let btnMat = paint(0x2b2f34, 0.45, 0.1)
        for i in legends.indices {
            let x = -width / 2 + width * (0.27 + Float(i % 2) * 0.46), y = height / 2 - height * (0.52 + Float(i / 2) * 0.20) - 0.018
            let btn = lathe([[0, 0], [0.0075, 0], [0.0075, 0.004], [0.0062, 0.005], [0, 0.005]], btnMat, 20)
            btn.rotationX = .pi / 2; btn.position = V3(x - 0.012, y, 0.001)
            group.add(btn)
            let ledMat = Material(hex: 0x1a2a0a, roughness: 0.35)
            ledMat.setEmissive(hex: 0x6cff40, intensity: 0)
            let led = Node(Geometry.sphere(radius: 0.0025, widthSegments: 10, heightSegments: 8), ledMat)
            led.position = V3(x + 0.014, y, 0.0015)
            group.add(led)
            lamps.append(led)
        }
        panelInterior(group)
    }

    func setLit(_ level: Float, _ emissiveScale: Float = 1) {
        for (i, l) in lamps.enumerated() { l.material?.emissiveIntensity = (lit.contains(i) ? 0.6 : 0) * level * emissiveScale }
    }
}

/**
 * The light a chart light throws (three's SpotLight in the hood, panel.js: chartLight): a narrow
 * warm cone down onto the desk, with a shadow map of its own, so the binder and the keyboard sit in
 * its pool rather than float in it. The house sets `intensity` and `color` with the room's lamps
 * and asks for `light(shadowSlice:)` each frame, the lamp as the renderer takes it.
 */
final class ChartLightSpot {
    /// Where the lamp is, and what it points at: both in the hood, so they follow it.
    let node: Node
    let target: Node
    /// Linear colour (three's `light.color`), and candela.
    var color = hexLinear(0xffe2bc)
    var intensity: Float = 0
    let distance: Float = 2.2
    let angle: Float = 0.55
    let penumbra: Float = 0.5
    let decay: Float = 2
    // The shadow, as three has it.
    let castShadow = true
    let shadowMapSize = 512
    let shadowBias: Float = -0.0003
    let shadowNormalBias: Float = 0.01
    let shadowNear: Float = 0.05
    let shadowFar: Float = 2.5

    init(node: Node, target: Node) {
        self.node = node
        self.target = target
    }

    var worldPosition: V3 { node.worldPosition() }
    var worldDirection: V3 { (target.worldPosition() - node.worldPosition()).normalized }

    /// The lamp in render coordinates, reading shadow slice `shadowSlice` of the house's maps (-1: none).
    func light(shadowSlice: Int = -1) -> SpotLight {
        SpotLight(position: worldPosition, direction: worldDirection, color: color * intensity, distance: distance, decay: decay,
                  angle: angle, penumbra: penumbra, shadowSlice: shadowSlice)
    }

    /// The matrix its shadow map is drawn through (three's SpotLightShadow: a perspective camera
    /// at the lamp looking at its target, twice the cone's angle wide), with `up` the camera's up.
    func shadowMatrix(up: V3 = V3(0, 1, 0)) -> simd_float4x4 {
        let eye = worldPosition
        let proj = simd_float4x4(perspectiveFovY: 2 * angle, aspect: 1, near: shadowNear, far: shadowFar)
        return proj * simd_float4x4(lookAt: eye, target: target.worldPosition(), up: up)
    }
}

/// three's `Curve.getTangent(t)`: the direction of the curve at parameter t (not arc length).
private func panelCurveTangent(_ curve: Curve3, _ t: Float) -> V3 {
    let delta: Float = 0.0001
    let t1 = max(t - delta, 0), t2 = min(t + delta, 1)
    return (curve.point(t2) - curve.point(t1)).normalized
}

/**
 * A chart light: a black gooseneck from a base on the desk, curving up and over to a cylindrical
 * hood that points down at the chart. `reach` is signed: positive brings the hood toward +x.
 * Returns the group with `userData["bulb"]`, the lit disc inside the hood (a `Node`), and
 * `userData["spot"]`, the light it throws (a `ChartLightSpot`).
 */
func chartLight(_ height: Float = 0.30, _ reach: Float = 0.16) -> Node {
    let g = Node()
    let black = PLASTIC.anodised()
    g.add(lathe([[0, 0], [0.024, 0], [0.024, 0.008], [0.018, 0.012], [0.009, 0.012], [0.009, 0.03], [0, 0.03]], black, 24))
    let path = Curve3([
        V3(0, 0.03, 0), V3(0, height * 0.55, 0.0), V3(reach * 0.35, height * 0.95, 0.02),
        V3(reach * 0.8, height, 0.05), V3(reach, height * 0.92, 0.06),
    ])
    g.add(Node(Geometry.tube(path, tubularSegments: 24, radius: 0.0065, radialSegments: 9), black))
    let ringMesh = Mesh(Geometry.torus(radius: 0.0068, tube: 0.0012, radialSegments: 6, tubularSegments: 14))
    for i in 1..<22 {
        let t = Float(i) / 22
        let ring = Node(ringMesh, black)
        ring.position = path.point(t)
        ring.quaternion = quatFromTo(V3(0, 0, 1), panelCurveTangent(path, t))
        g.add(ring)
    }
    // The hood hangs from the end of the neck and points down and a little forward.
    let end = path.point(1)
    let hood = Node()
    hood.position = end
    hood.setRotation(0.25, 0, (reach > 0 ? 1 : (reach < 0 ? -1 : 0)) * -0.3)
    hood.add(lathe([[0.006, 0], [0.014, -0.010], [0.020, -0.022], [0.020, -0.060], [0.013, -0.060], [0.013, -0.024], [0.004, -0.004]], black, 24))
    let bulbMat = Material(hex: 0xf6efe0, roughness: 0.5)
    bulbMat.setEmissive(hex: 0xffd9a0, intensity: 0)
    let bulb = Node(Geometry.circle(radius: 0.0125, segments: 18), bulbMat)
    bulb.position.y = -0.058
    bulb.rotationX = .pi / 2
    hood.add(bulb)
    // And the light it throws: a narrow warm cone down onto the desk, with a shadow map of its own,
    // so the binder and the keyboard sit in its pool rather than float in it. The house sets its
    // strength with the room's lamps.
    let spotNode = Node("chartLightSpot")
    spotNode.position = V3(0, -0.050, 0)
    let spotTarget = Node("chartLightTarget")
    spotTarget.position = V3(0, -1.0, 0)
    hood.add(spotNode)
    hood.add(spotTarget)
    g.add(hood)
    g.userData["bulb"] = bulb
    g.userData["spot"] = ChartLightSpot(node: spotNode, target: spotTarget)
    return panelInterior(g)
}

/// A handheld VHF: the little black radio with its stub antenna, standing in its cradle.
func handheldVhf() -> Node {
    let g = Node()
    let rubber = PLASTIC.rubber()
    let body = plate(0.062, 0.125, 0.034, radius: 0.008, bevel: 0.004, material: rubber)
    body.position.y = 0.0625
    g.add(body)
    let tex = Art.texture(Art.image(192, 384) { ctx, w, h in
        ctx.fillStyle = "#1c1e21"; ctx.fillRect(0, 0, w, h)
        ctx.fillStyle = "#9fe36a"; ctx.fillRect(w * 0.15, h * 0.12, w * 0.70, h * 0.22)
        ctx.fillStyle = "#1c1e21"; ctx.font = "700 \(panelRound(h * 0.14))px \(PanelFont.mono)"; ctx.textAlign = "center"; ctx.textBaseline = "middle"
        ctx.fillText("16", w * 0.5, h * 0.23)
        ctx.fillStyle = "#3a3e43"
        for r in 0..<4 { for c in 0..<3 { ctx.fillRect(w * (0.15 + Double(c) * 0.25), h * (0.42 + Double(r) * 0.11), w * 0.20, h * 0.08) } }
        ctx.fillStyle = "#0a0b0c"
        for r in 0..<3 {
            for c in 0..<6 {
                ctx.beginPath(); ctx.arc(w * (0.2 + Double(c) * 0.12), h * (0.90 + Double(r) * 0.03), w * 0.02, 0, TAUd); ctx.fill()
            }
        }
    })
    let faceMat = panelPrinted(tex, roughness: 0.6)
    faceMat.emissiveMap = tex
    faceMat.setEmissive(hex: 0x202020, intensity: 0.3)
    let face = Node(Geometry.plane(0.050, 0.112), faceMat)
    face.position = V3(0, 0.0625, 0.0012)
    face.userData["tex"] = tex
    g.add(face)
    g.add(panelBar(V3(-0.018, 0.125, -0.012), V3(-0.018, 0.27, -0.012), 0.0045, rubber, 10))
    let tip = Node(Geometry.sphere(radius: 0.0048, widthSegments: 10, heightSegments: 8), rubber)
    tip.position = V3(-0.018, 0.27, -0.012)
    g.add(tip)
    return panelInterior(g)
}

/// The thruster joystick: a black base and a stick with a ball top, on the starboard desk.
func joystick() -> Node {
    let g = Node()
    let black = PLASTIC.anodised()
    let base = plate(0.075, 0.075, 0.016, radius: 0.006, bevel: 0.003, material: black)
    base.rotationX = -.pi / 2
    base.position.y = 0.016
    g.add(base)
    g.add(lathe([[0, 0.016], [0.018, 0.016], [0.012, 0.036], [0.006, 0.050], [0, 0.050]], PLASTIC.rubber(), 20))
    g.add(panelBar(V3(0, 0.045, 0), V3(0.012, 0.11, 0.0), 0.0045, black, 10))
    let ball = Node(Geometry.sphere(radius: 0.016, widthSegments: 18, heightSegments: 12), PLASTIC.rubber())
    ball.position = V3(0.014, 0.122, 0)
    g.add(ball)
    return panelInterior(g)
}

/**
 * A steering compass in a black binnacle with a chrome bezel and a glass dome, as on top of the pod.
 * `userData["card"]` is the card (a `Node`): the house turns it with `rotationZ = heading`. On the
 * web the card is one mesh with `rotation.x = -pi/2` and the house sets its `rotation.z`; a Node's
 * single-axis setters replace the whole rotation, so here the tilt is on a holder and the card
 * inside it takes the z turn alone (Euler XYZ is exactly that: x outside, z inside).
 */
func compassDome() -> Node {
    let g = Node()
    let black = paint(0x15171a, 0.5, 0.2)
    g.add(lathe([[0, 0], [0.052, 0], [0.056, 0.006], [0.056, 0.026], [0.050, 0.030], [0.046, 0.030]], black, 36))
    g.add(lathe([[0.044, 0.030], [0.052, 0.030], [0.052, 0.036], [0.048, 0.038], [0.044, 0.036]], PLASTIC.chrome(), 36))
    let card = Art.texture(Art.image(256, 256) { ctx, w, _ in
        ctx.fillStyle = "#f0ece2"; ctx.beginPath(); ctx.arc(w / 2, w / 2, w / 2, 0, TAUd); ctx.fill()
        ctx.strokeStyle = "#222"; ctx.lineWidth = 2
        for i in 0..<72 {
            let a = Double(i) * TAUd / 72; let r0 = i % 2 != 0 ? w * 0.42 : w * 0.38
            ctx.beginPath(); ctx.moveTo(w / 2 + cos(a) * r0, w / 2 + sin(a) * r0)
            ctx.lineTo(w / 2 + cos(a) * w * 0.46, w / 2 + sin(a) * w * 0.46); ctx.stroke()
        }
        ctx.fillStyle = "#222"; ctx.font = "700 \(panelRound(w * 0.14))px \(PanelFont.font)"; ctx.textAlign = "center"; ctx.textBaseline = "middle"
        for (t, d) in [("N", 0.0), ("E", 90.0), ("S", 180.0), ("W", 270.0)] {
            let a = (d - 90) * DEGd
            ctx.fillText(t, w / 2 + cos(a) * w * 0.28, w / 2 + sin(a) * w * 0.28)
        }
        ctx.strokeStyle = "#c0281e"; ctx.lineWidth = 3; ctx.beginPath(); ctx.moveTo(w / 2, w * 0.1); ctx.lineTo(w / 2, w * 0.9); ctx.stroke()
    })
    let holder = Node("compassCardHolder")
    holder.rotationX = -.pi / 2; holder.position.y = 0.030
    let face = Node(Geometry.circle(radius: 0.044, segments: 36), panelPrinted(card, roughness: 0.5))
    face.userData["tex"] = card
    holder.add(face)
    g.add(holder)
    g.userData["card"] = face
    let domeMat = Material(hex: 0xffffff, roughness: 0.05, metalness: 0)
    domeMat.transparent = true
    domeMat.opacity = 0.22
    domeMat.depthWrite = false
    let dome = Node(Geometry.sphere(radius: 0.046, widthSegments: 32, heightSegments: 16, phiStart: 0, phiLength: TAU, thetaStart: 0,
                                    thetaLength: .pi / 2), domeMat)
    dome.position.y = 0.032
    dome.renderOrder = 7
    g.add(dome)
    return panelInterior(g)
}

/// A cream wall outlet or switch plate, printed.
func wallPlate(_ kind: String = "outlet") -> Node {
    let w: Float = 0.072, h: Float = 0.115
    let tex = Art.texture(Art.image(192, panelRound(192 * 0.115 / 0.072)) { ctx, cw, ch in
        ctx.fillStyle = "#ebe6da"; ctx.fillRect(0, 0, cw, ch)
        ctx.fillStyle = "#d8d2c4"; ctx.fillRect(cw * 0.06, ch * 0.04, cw * 0.88, ch * 0.92)
        if kind == "outlet" {
            for y in [0.30, 0.70] {
                ctx.fillStyle = "#ebe6da"; ctx.beginPath(); ctx.arc(cw * 0.5, ch * y, cw * 0.17, 0, TAUd); ctx.fill()
                ctx.fillStyle = "#2a2a28"; ctx.fillRect(cw * 0.40, ch * (y - 0.07), cw * 0.05, ch * 0.08)
                ctx.fillRect(cw * 0.55, ch * (y - 0.07), cw * 0.05, ch * 0.08)
                ctx.beginPath(); ctx.arc(cw * 0.5, ch * (y + 0.07), cw * 0.035, 0, TAUd); ctx.fill()
            }
        } else {
            ctx.fillStyle = "#ebe6da"; ctx.fillRect(cw * 0.33, ch * 0.22, cw * 0.34, ch * 0.56)
            ctx.fillStyle = "#d0cabd"; ctx.fillRect(cw * 0.36, ch * 0.25, cw * 0.28, ch * 0.25)
        }
        ctx.fillStyle = "#b9b3a6"
        for y in [0.09, 0.91] { ctx.beginPath(); ctx.arc(cw * 0.5, ch * y, cw * 0.035, 0, TAUd); ctx.fill() }
    })
    let m = Node(Geometry.plane(w, h), panelPrinted(tex, roughness: 0.55))
    m.userData["tex"] = tex
    return m
}

/**
 * A louvred cabinet door with its knob. The slats are geometry rather than a normal map, because
 * they are 30 mm apart at arm's length and a map of them goes flat the moment the light moves.
 */
func louvreDoor(_ w: Float, _ h: Float, _ material: Material, slat: Float = 0.026, frame: Float = 0.055, knob: Bool = true,
                hinge: Float = 1) -> Node {
    let g = Node()
    let inner = (w: w - frame * 2, h: h - frame * 2)
    for (pw, ph, px, py) in [
        (frame, h, -w / 2 + frame / 2, Float(0)), (frame, h, w / 2 - frame / 2, 0),
        (inner.w, frame, 0, h / 2 - frame / 2), (inner.w, frame, 0, -h / 2 + frame / 2),
    ] {
        let m = Node(Geometry.box(pw, ph, 0.020).scaleUvs(pw, ph), material)
        m.position = V3(px, py, 0)
        g.add(m)
    }
    let n = max(3, Int((inner.h / slat).rounded(.down)))
    for i in 0..<n {
        let y = -inner.h / 2 + (Float(i) + 0.5) * (inner.h / Float(n))
        let s = Node(Geometry.box(inner.w, slat * 0.92, 0.009).scaleUvs(inner.w, slat), material)
        s.position = V3(0, y, -0.004)
        s.rotationX = 28 * DEG
        g.add(s)
    }
    if knob {
        let k = lathe([[0, 0], [0.007, 0], [0.007, 0.010], [0.014, 0.016], [0.014, 0.024], [0.009, 0.028], [0, 0.028]], material, 18)
        k.rotationX = .pi / 2
        k.position = V3(-hinge * (w / 2 - frame * 0.5 - 0.012), 0, 0.010)
        g.add(k)
    }
    return g
}
