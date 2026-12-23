import Foundation
import Metal
import simd

// Trawler — The console: the screens, and what they are reading.
//
// Every one of them is showing the real thing. The radar paints the islands that are actually
// there, found by walking out along two hundred and fifty-six bearings from the boat until the
// chart says rock; the chart beside it draws the same coast and the track she has really run; the
// fishfinder reads the water under her keel; the autopilot head shows the heading she is making;
// the stabiliser display reads the hull's own roll. That is the difference between an instrument
// and a picture of one, and it is what the owner will check first.
//
// They are drawn with Context2D into textures sized in world units - the 0.40 m nav display on a
// 1024 px canvas is 2560 pixels per metre, well past the project's rule - and repainted at a few
// hertz, because nothing on a console changes faster than that. The bezels, keys and glass round
// each one are Panel's Display; this module only paints what is behind the glass. Where each
// display hangs is the house's business: the pilot house publishes a mount for every screen and
// this module fills it.

private let GREEN = "#7dff9a"
private let MONO = "ui-monospace, Consolas, monospace"
private let SANS = "\"Helvetica Neue\", Helvetica, Arial, sans-serif"
private let CONDENSED = "\"Arial Narrow\", \"Helvetica Neue\", Helvetica, Arial, sans-serif"

/// JavaScript's `String(n).padStart(width, '0')`.
private func padStart(_ s: String, _ width: Int) -> String {
    s.count >= width ? s : String(repeating: "0", count: width - s.count) + s
}

/**
 * A screen: a canvas, its texture, and the material a Display puts behind its glass. `backlight`
 * is how much of the console's emissive gain this one takes: a colour TFT is a lamp, a grey
 * segment LCD is mostly a reflective surface with a faint glow behind it.
 * (instruments.js: class Screen.)
 */
final class InstrumentScreen {
    let width: Float
    let height: Float
    let backlight: Float
    let canvas: Canvas
    let ctx: Context2D
    let texture: MTLTexture
    let material: Material
    private var at = 0.0

    init(_ width: Float, _ height: Float, _ pixels: Int, emissive: Int = 0xffffff, backlight: Float = 1, roughness: Float = 0.28) {
        self.width = width
        self.height = height
        self.backlight = backlight
        canvas = Canvas(pixels, panelRound(Double(pixels) * Double(height) / Double(width)))
        ctx = Context2D(canvas)
        // three's CanvasTexture, sRGB, mipmapped; blank (as a new canvas is) until the first repaint.
        texture = GPU.shared.dynamicTexture(width: canvas.width, height: canvas.height, srgb: true)
        GPU.shared.update(texture, from: canvas)
        material = Material(color: V3(1, 1, 1), roughness: roughness, metalness: 0)
        material.map = texture
        material.emissiveMap = texture
        material.clampMaps = true
        material.setEmissive(hex: emissive, intensity: 1.0)
    }

    /// Repaints no more often than `every` seconds.
    @discardableResult func tick(_ time: Double, _ every: Double, _ draw: (Context2D, Double, Double) -> Void) -> Bool {
        if time - at < every { return false }
        at = time
        draw(ctx, Double(canvas.width), Double(canvas.height))
        GPU.shared.update(texture, from: canvas)
        return true
    }
}

/// A grey segment-LCD's ground: the glass's own colour, with its faint pixel grid.
private func lcdGround(_ ctx: Context2D, _ w: Double, _ h: Double, _ colour: String = "#a9b3a4") {
    ctx.fillStyle = colour
    ctx.fillRect(0, 0, w, h)
    ctx.globalAlpha = 0.07
    ctx.fillStyle = "#1a2416"
    for x in stride(from: 0.0, to: w, by: 3) { ctx.fillRect(x, 0, 1, h) }
    for y in stride(from: 0.0, to: h, by: 3) { ctx.fillRect(0, y, w, 1) }
    ctx.globalAlpha = 1
}

final class Instruments {
    /// The glow one of the big screens throws on what is in front of it (three's PointLight there).
    final class Glow {
        let parent: Node
        /// In the parent's frame.
        let position: V3
        /// Linear colour, and candela.
        let color: V3
        var intensity: Float = 0
        let distance: Float = 1.2
        let decay: Float = 2

        init(parent: Node, position: V3, color: V3) {
            self.parent = parent
            self.position = position
            self.color = color
        }

        /// The light in render coordinates, as the renderer takes it.
        var light: PointLight {
            PointLight(position: parent.localToWorld(position), color: color * intensity, distance: distance, decay: decay)
        }
    }

    let parent: Node
    let pilot: PilotHouse?
    let house: HOUSE.Type
    let rng: Rng
    private(set) var time = 0.0
    private(set) var sweep = 0.0
    private(set) var track: [(x: Double, z: Double)] = []
    private var trackAt = 0.0
    let ranges: [Double] = [740, 1500, 3000, 6000]
    private(set) var rangeIndex = 1
    private(set) var screens: [InstrumentScreen] = []
    /// The built displays' groups (the Displays, then the autopilot head), in the order they were hung.
    private(set) var displays: [Node] = []
    private(set) var glows: [Glow] = []
    private var trace: [Double] = []
    private(set) var emissiveScale: Float = 1
    private(set) var lastDepth = 0.0
    /// The hour for the nav display's clock: the web reads the shared uniform `G.uDayTime` (the day
    /// as 0...1). The scene sets this before `step`.
    var dayTime = 0.0

    private(set) var nav: InstrumentScreen!
    private(set) var fish: InstrumentScreen!
    private(set) var pilotHead: InstrumentScreen!
    private(set) var ais: InstrumentScreen!
    private(set) var trac: InstrumentScreen!
    private(set) var navData: InstrumentScreen!
    private(set) var head: AutopilotHead!

    /**
     * - Parameters:
     *   - parent: the pilot house's group
     *   - house: the HOUSE constants
     *   - pilot: the house, for where its screens go
     */
    init(_ parent: Node, _ house: HOUSE.Type, _ rng: Rng, _ pilot: PilotHouse? = nil) {
        self.parent = parent
        self.pilot = pilot
        self.house = house
        self.rng = rng
        build()
    }

    /// Hangs a built display on the house's mount for it, or on the house itself if there is none.
    @discardableResult private func mount(_ key: String, _ object: Node, _ fallback: V3) -> Node {
        if let m = pilot?.mounts[key] {
            object.position = m.position
            m.parent.add(object)
        } else {
            object.position = fallback
            parent.add(object)
        }
        object.setLayers([.default, .interior])
        return object
    }

    /// A Display round a Screen, sized from the mount.
    private func display(_ key: String, _ screen: InstrumentScreen, _ fallback: V3) -> InstrumentScreen {
        let m = pilot?.mounts[key]
        let d = Display(screen.material, width: screen.width, height: screen.height, keys: m?.keys ?? Display.defaultKeys,
                        brand: m?.brand ?? Display.defaultBrand, keysRight: m?.keysRight ?? false)
        mount(key, d.group, fallback)
        displays.append(d.group)
        screens.append(screen)
        return screen
    }

    private func build() {
        func size(_ key: String, _ dflt: (Float, Float)) -> (Float, Float) { pilot?.mounts[key]?.size ?? dflt }
        // On the pod: the nav display - radar and chart side by side - the fishfinder, and the
        // autopilot head.
        var s = size("nav", (0.40, 0.20))
        nav = display("nav", InstrumentScreen(s.0, s.1, 1024), V3(-0.4, 5.1, -1.0))
        s = size("fish", (0.26, 0.20))
        fish = display("fish", InstrumentScreen(s.0, s.1, 768), V3(0.1, 5.1, -1.0))
        pilotHead = InstrumentScreen(0.125 * 0.62, 0.098 * 0.34, 320, emissive: 0xdfe8ef)
        head = AutopilotHead(pilotHead.material)
        mount("pilotHead", head.group, V3(0.5, 5.1, -1.0))
        displays.append(head.group)
        screens.append(pilotHead)
        // Overhead: the AIS, the stabiliser display and the nav data page, all reflective LCDs.
        s = size("ais", (0.13, 0.085))
        ais = display("ais", InstrumentScreen(s.0, s.1, 416, backlight: 0.3, roughness: 0.4), V3(-1.0, 5.9, -1.1))
        s = size("trac", (0.17, 0.11))
        trac = display("trac", InstrumentScreen(s.0, s.1, 512, backlight: 0.3, roughness: 0.4), V3(-0.7, 5.9, -1.1))
        s = size("navData", (0.19, 0.15))
        navData = display("navData", InstrumentScreen(s.0, s.1, 512, backlight: 0.3, roughness: 0.4), V3(1.2, 5.9, -1.1))
        // The two big screens light what is in front of them: a point light a hand in front of each,
        // in the screen's colour, as bright as the screen is (step). At night it is the glow on the
        // counter under the display; by day it is nothing against the window light, as it should be.
        for (key, colour) in [("nav", 0xbfd6c8), ("fish", 0x5c9bff)] {
            guard let m = pilot?.mounts[key] else { continue }
            glows.append(Glow(parent: m.parent, position: m.position + V3(0, 0, 0.12), color: hexLinear(colour)))
        }
    }

    /// The screens' glows as the renderer's point lights (the house adds them to `HouseLights.points`).
    var glowLights: [PointLight] { glows.map(\.light) }

    // --- the painters -------------------------------------------------------------------------------

    /**
     * Walks out along 256 bearings until the chart says rock: that is what a radar actually does,
     * and it is why an island's near shore paints and the ground behind it does not.
     */
    private func paintRadar(_ ctx: Context2D, _ w: Double, _ h: Double, _ boat: Boat, _ depthAt: (Double, Double) -> Double) {
        let range = ranges[rangeIndex]
        let cx = w / 2, cy = h / 2, R = min(w, h) / 2 - 6
        ctx.fillStyle = "#04150a"
        ctx.fillRect(0, 0, w, h)
        ctx.save()
        ctx.translate(cx, cy)
        let step = range / 96
        for i in 0..<256 {
            let bearing = Double(i) / 256 * TAUd
            let sx = sin(bearing), sz = -cos(bearing)
            var r = step
            while r < range {
                defer { r += step }
                let d = depthAt(boat.position.x + sx * r, boat.position.z + sz * r)
                if d > 1.5 { continue }
                let rel = bearing - boat.heading
                let px = sin(rel) * (r / range) * R
                let py = -cos(rel) * (r / range) * R
                let age = ((sweep - rel) / TAUd + 1).truncatingRemainder(dividingBy: 1)
                let bright = 0.35 + 0.65 * (1 - age)
                // `rgba(125, 255, 154, ${(0.22 + 0.7 * bright).toFixed(3)})`
                ctx.setFill(RGBA.bytes(125, 255, 154, ((0.22 + 0.7 * bright) * 1000).rounded() / 1000))
                let size = max(1.6, (R / 96) * 1.6)
                ctx.fillRect(px - size / 2, py - size / 2, size, size * 1.6)
                break
            }
        }
        ctx.strokeStyle = "rgba(125,255,154,0.26)"
        ctx.lineWidth = 1.4
        for k in 1...4 { ctx.beginPath(); ctx.arc(0, 0, (R * Double(k)) / 4, 0, TAUd); ctx.stroke() }
        ctx.strokeStyle = "rgba(125,255,154,0.55)"
        ctx.beginPath(); ctx.moveTo(0, 0); ctx.lineTo(0, -R); ctx.stroke()
        ctx.save()
        ctx.rotate(sweep)
        let grad = ctx.createLinearGradient(0, 0, 0, -R)
        grad.addColorStop(0, "rgba(125,255,154,0.55)")
        grad.addColorStop(1, "rgba(125,255,154,0.05)")
        ctx.setStroke(grad)
        ctx.lineWidth = 2.5
        ctx.beginPath(); ctx.moveTo(0, 0); ctx.lineTo(0, -R); ctx.stroke()
        ctx.restore()
        ctx.restore()
        ctx.fillStyle = GREEN
        ctx.textBaseline = "alphabetic"
        ctx.textAlign = "left"
        ctx.font = "\(panelRound(h * 0.065))px \(MONO)"
        ctx.fillText(range >= 1852 ? "\(panelFixed(range / 1852, 1)) NM" : "\(panelRound(range)) M", 8, h * 0.085)
        ctx.textAlign = "right"
        let hdg = panelRound((boat.heading * 180 / Double.pi + 360).truncatingRemainder(dividingBy: 360))
        ctx.fillText(padStart(String(hdg), 3), w - 8, h * 0.085)
        ctx.textAlign = "left"
    }

    /// The chart: the same coast, north up, with the track she has run across it.
    private func paintChart(_ ctx: Context2D, _ w: Double, _ h: Double, _ boat: Boat, _ depthAt: (Double, Double) -> Double, _ origin: D2) {
        let span = 7400.0 // four miles across: enough for the fjord's sides to be on the chart
        ctx.fillStyle = "#dfe6ea"
        ctx.fillRect(0, 0, w, h)
        let sx = w / span
        let cx = w / 2, cy = h / 2
        // The land and the shallows, as a coarse raster: a plotter's chart is coarse too.
        let cells = 54
        let cell = span / Double(cells)
        let rows = panelRound(Double(cells) * (h / w))
        for j in 0..<rows {
            for i in 0..<cells {
                let x = boat.position.x + (Double(i) - Double(cells) / 2 + 0.5) * cell
                let z = boat.position.z + (Double(j) - Double(rows) / 2 + 0.5) * cell
                let d = depthAt(x, z)
                if d > 22 { continue }
                ctx.fillStyle = d <= 0 ? "#d9cf9c" : (d < 8 ? "#9ec9e8" : "#bcd9ee")
                ctx.fillRect(Double(i) * (w / Double(cells)), Double(j) * (w / Double(cells)), w / Double(cells) + 1, w / Double(cells) + 1)
            }
        }
        // A lat/long graticule, faint.
        ctx.strokeStyle = "rgba(60,80,100,0.18)"
        ctx.lineWidth = 1
        for k in 1..<6 {
            ctx.beginPath(); ctx.moveTo((w * Double(k)) / 6, 0); ctx.lineTo((w * Double(k)) / 6, h); ctx.stroke()
            ctx.beginPath(); ctx.moveTo(0, (h * Double(k)) / 4); ctx.lineTo(w, (h * Double(k)) / 4); ctx.stroke()
        }
        // Her track, and her.
        ctx.strokeStyle = "rgba(200,40,40,0.9)"
        ctx.lineWidth = 2
        ctx.beginPath()
        for (i, p) in track.enumerated() {
            let px = cx + (p.x - boat.position.x) * sx
            let py = cy + (p.z - boat.position.z) * sx
            if i == 0 { ctx.moveTo(px, py) } else { ctx.lineTo(px, py) }
        }
        ctx.stroke()
        ctx.save()
        ctx.translate(cx, cy)
        ctx.rotate(boat.heading)
        ctx.fillStyle = "#1a1a1a"
        ctx.beginPath(); ctx.moveTo(0, -10); ctx.lineTo(6, 8); ctx.lineTo(0, 4); ctx.lineTo(-6, 8); ctx.closePath(); ctx.fill()
        // The COG vector.
        ctx.strokeStyle = "#1a7a2a"; ctx.lineWidth = 2
        ctx.beginPath(); ctx.moveTo(0, -10); ctx.lineTo(0, -h * 0.3); ctx.stroke()
        ctx.restore()
        ctx.fillStyle = "#243040"
        ctx.textBaseline = "alphabetic"
        ctx.font = "\(panelRound(h * 0.075))px \(MONO)"
        ctx.textAlign = "left"
        ctx.fillText("\(panelFixed(span / 1852, 1)) NM", 6, h - 6)
        ctx.textAlign = "right"
        ctx.fillText("\(panelFixed(toKnots((boat.velocity.x * boat.velocity.x + boat.velocity.z * boat.velocity.z).squareRoot()), 1)) kn", w - 6, h - 6)
        ctx.textAlign = "left"
    }

    /**
     * The nav display: radar left, chart right, as the reference's split screen has it, with a status
     * bar across the top and the soft keys down the right.
     */
    private func paintNav(_ ctx: Context2D, _ w: Double, _ h: Double, _ boat: Boat, _ depthAt: (Double, Double) -> Double, _ origin: D2) {
        ctx.fillStyle = "#0a0f14"
        ctx.fillRect(0, 0, w, h)
        let bar = Double(panelRound(h * 0.10))
        let keyW = Double(panelRound(w * 0.11))
        let radarW = Double(panelRound((w - keyW) * 0.44))
        let chartW = w - keyW - radarW - 3
        // The two panes.
        ctx.save(); ctx.translate(0, bar); ctx.beginPath(); ctx.rect(0, 0, radarW, h - bar); ctx.clip()
        paintRadar(ctx, radarW, h - bar, boat, depthAt)
        ctx.restore()
        ctx.save(); ctx.translate(radarW + 3, bar); ctx.beginPath(); ctx.rect(0, 0, chartW, h - bar); ctx.clip()
        paintChart(ctx, chartW, h - bar, boat, depthAt, origin)
        ctx.restore()
        // The status bar.
        ctx.fillStyle = "#141b22"
        ctx.fillRect(0, 0, w, bar)
        ctx.fillStyle = "#cfd8e0"
        ctx.textBaseline = "middle"
        ctx.font = "600 \(panelRound(bar * 0.55))px \(CONDENSED)"
        ctx.textAlign = "left"
        let range = ranges[rangeIndex]
        ctx.fillText("RADAR  \(range >= 1852 ? "\(panelFixed(range / 1852, 1)) NM" : "\(Int(range)) M")  HEAD UP", 8, bar / 2)
        ctx.fillText("CHART  NORTH UP", radarW + 12, bar / 2)
        ctx.textAlign = "right"
        let hrs = Int(((dayTime * 24).truncatingRemainder(dividingBy: 24)).rounded(.down))
        let mins = Int(((dayTime * 24).truncatingRemainder(dividingBy: 1) * 60).rounded(.down))
        ctx.fillText("\(padStart(String(hrs), 2)):\(padStart(String(mins), 2))", w - keyW - 8, bar / 2)
        // The soft keys.
        ctx.fillStyle = "#10161c"
        ctx.fillRect(w - keyW, bar, keyW, h - bar)
        let labels = ["RANGE", "GAIN", "TARGETS", "ROUTE", "LAYERS"]
        let kh = (h - bar) / Double(labels.count)
        for (i, t) in labels.enumerated() {
            let y = bar + Double(i) * kh
            ctx.fillStyle = "#1c242c"
            ctx.fillRect(w - keyW + 4, y + 4, keyW - 8, kh - 8)
            ctx.fillStyle = "#d7dee5"
            ctx.font = "600 \(panelRound(kh * 0.22))px \(CONDENSED)"
            ctx.textAlign = "center"
            ctx.fillText(t, w - keyW / 2, y + kh / 2)
        }
        ctx.textAlign = "left"
    }

    /**
     * The fishfinder: the water under her in blue, the bottom as the hard red-and-yellow return a
     * colour sounder paints it, the last minute scrolling by, the depth large at the top left.
     */
    private func paintFish(_ ctx: Context2D, _ w: Double, _ h: Double, _ depth: Double) {
        let g = ctx.createLinearGradient(0, 0, 0, h)
        g.addColorStop(0, "#1d5fc0")
        g.addColorStop(1, "#0a2a66")
        ctx.setFill(g)
        ctx.fillRect(0, 0, w, h)
        trace.append(depth)
        if trace.count > 160 { trace.removeFirst() }
        let maxD = max(30, ((trace.max() ?? depth) / 25).rounded(.up) * 25)
        let n = 160, colW = w / Double(n)
        // The scatter in the water column: thermocline clutter, faint.
        ctx.fillStyle = "rgba(120,190,255,0.10)"
        for i in 0..<n {
            let x = w - Double(trace.count - i) * colW
            let d = i < trace.count ? trace[i] : depth
            let y = (clamp(d * 0.55, 0, maxD) / maxD) * h
            ctx.fillRect(x, y, colW + 1, 2)
        }
        // The bottom: a hard return in yellow over red, shading to brown below.
        for i in 0..<trace.count {
            let x = w - Double(trace.count - i) * colW
            let d = trace[i]
            let y = (clamp(d, 0, maxD) / maxD) * h
            let bg = ctx.createLinearGradient(0, y, 0, h)
            bg.addColorStop(0, "#fff26a")
            bg.addColorStop(0.08, "#ff7a1a")
            bg.addColorStop(0.3, "#b8321a")
            bg.addColorStop(1, "#4a1a0e")
            ctx.setFill(bg)
            ctx.fillRect(x, y, colW + 1, h - y)
        }
        // A few fish arches, where the sounder would put them.
        ctx.strokeStyle = "#ffd84a"
        ctx.lineWidth = 2
        for k in 0..<3 {
            let x = (time * 3 + Double(k) * 97).truncatingRemainder(dividingBy: 160) / 160 * w
            let y = h * (0.35 + 0.18 * sin(Double(k) * 2.1))
            ctx.beginPath(); ctx.arc(x, y + 6, 8, Double.pi * 1.15, Double.pi * 1.85); ctx.stroke()
        }
        // The range scale down the right, and the depth.
        ctx.fillStyle = "rgba(255,255,255,0.8)"
        ctx.font = "\(panelRound(h * 0.07))px \(MONO)"
        ctx.textAlign = "right"
        ctx.textBaseline = "middle"
        for k in 1...4 { ctx.fillText(String(panelRound((maxD * Double(k)) / 4)), w - 4, (h * Double(k)) / 4 - (k == 4 ? h * 0.05 : 0)) }
        ctx.textAlign = "left"
        ctx.textBaseline = "alphabetic"
        ctx.fillStyle = "#ffffff"
        ctx.font = "700 \(panelRound(h * 0.30))px \(SANS)"
        let txt = depth > 999 ? "---" : panelFixed(depth, 1)
        ctx.fillText(txt, 10, h * 0.30)
        ctx.font = "600 \(panelRound(h * 0.11))px \(SANS)"
        ctx.fillText("m", 14 + ctx.measureText(txt) * 2.7, h * 0.30)
        ctx.font = "600 \(panelRound(h * 0.075))px \(CONDENSED)"
        ctx.fillStyle = "rgba(255,255,255,0.75)"
        ctx.fillText("200 kHz  AUTO GAIN", 10, h * 0.40)
        ctx.textAlign = "right"
        ctx.fillText("0 - \(Int(maxD)) m", w - 6, h - 6)
        ctx.textAlign = "left"
    }

    /**
     * The autopilot head: the course it is steering, the course she is making, and which of the two
     * it is in. A real one shows exactly this and nothing else.
     */
    private func paintPilotHead(_ ctx: Context2D, _ w: Double, _ h: Double, _ boat: Boat) {
        ctx.fillStyle = "#0a0d10"
        ctx.fillRect(0, 0, w, h)
        func deg(_ r: Double) -> Double {
            ((r * 57.2957795).truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        }
        ctx.fillStyle = "#dfe8ef"
        ctx.textBaseline = "middle"
        ctx.font = "700 \(panelRound(h * 0.62))px \(CONDENSED)"
        ctx.textAlign = "left"
        ctx.fillText(padStart(panelFixed(deg(boat.heading), 0), 3) + "°", w * 0.04, h * 0.48)
        ctx.font = "600 \(panelRound(h * 0.22))px \(CONDENSED)"
        ctx.globalAlpha = 0.75
        ctx.fillText("HDG", w * 0.05, h * 0.86)
        ctx.globalAlpha = 1
        ctx.textAlign = "right"
        ctx.fillStyle = "#6cff40"
        ctx.font = "700 \(panelRound(h * 0.30))px \(CONDENSED)"
        ctx.fillText("AUTO", w * 0.96, h * 0.30)
        ctx.fillStyle = "#dfe8ef"
        ctx.font = "600 \(panelRound(h * 0.26))px \(CONDENSED)"
        ctx.fillText("\(panelFixed(boat.speedKnots, 1)) kn", w * 0.96, h * 0.72)
        ctx.textAlign = "left"
    }

    /// The AIS: the three nearest targets, as a small set lists them.
    private func paintAis(_ ctx: Context2D, _ w: Double, _ h: Double, _ boat: Boat) {
        lcdGround(ctx, w, h, "#a9b3a4")
        let ink = "#1c2418"
        ctx.fillStyle = ink
        ctx.textBaseline = "middle"
        ctx.textAlign = "left"
        ctx.font = "700 \(panelRound(h * 0.13))px \(CONDENSED)"
        ctx.fillText("AIS   TARGETS 3", w * 0.05, h * 0.12)
        ctx.fillRect(w * 0.05, h * 0.21, w * 0.90, 2)
        ctx.font = "600 \(panelRound(h * 0.115))px \(MONO)"
        let t = time
        let rows = [
            ("NORDLYS", panelFixed(1.2 + 0.05 * sin(t * 0.05), 1), "14"),
            ("FJORDBUSS 2", panelFixed(2.8 - 0.01 * t.truncatingRemainder(dividingBy: 60), 1), "31"),
            ("STAVNES", "4.1", "--"),
        ]
        for (i, (name, cpa, tcpa)) in rows.enumerated() {
            let y = h * (0.34 + Double(i) * 0.19)
            ctx.fillText(name, w * 0.05, y)
            ctx.textAlign = "right"
            ctx.fillText("CPA \(cpa)  T \(tcpa)", w * 0.95, y)
            ctx.textAlign = "left"
        }
        ctx.font = "600 \(panelRound(h * 0.10))px \(CONDENSED)"
        ctx.globalAlpha = 0.7
        ctx.fillText("RX  CLASS A", w * 0.05, h * 0.92)
        ctx.textAlign = "right"
        let hdg = panelRound(((boat.heading * 57.2957795).truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360))
        ctx.fillText("\(padStart(String(hdg), 3))°", w * 0.95, h * 0.92)
        ctx.globalAlpha = 1
        ctx.textAlign = "left"
    }

    /// The stabiliser display: the roll she is making, and what the fins are doing about it.
    private func paintTrac(_ ctx: Context2D, _ w: Double, _ h: Double, _ boat: Boat) {
        lcdGround(ctx, w, h, "#a3ad9c")
        let ink = "#18221a"
        ctx.fillStyle = ink
        ctx.textBaseline = "middle"
        ctx.textAlign = "left"
        ctx.font = "700 \(panelRound(h * 0.11))px \(CONDENSED)"
        ctx.fillText("TRAC  STABILIZERS", w * 0.05, h * 0.10)
        ctx.textAlign = "right"
        ctx.fillText("ACTIVE", w * 0.95, h * 0.10)
        ctx.textAlign = "left"
        ctx.fillRect(w * 0.05, h * 0.18, w * 0.90, 2)
        // The roll bar: zero in the middle, the hull's roll as a bar either side.
        let roll = boat.roll * 57.2957795
        ctx.font = "600 \(panelRound(h * 0.10))px \(CONDENSED)"
        ctx.fillText("ROLL", w * 0.05, h * 0.30)
        ctx.textAlign = "right"
        ctx.font = "700 \(panelRound(h * 0.13))px \(MONO)"
        ctx.fillText("\(roll >= 0 ? "+" : "")\(panelFixed(roll, 1))°", w * 0.95, h * 0.30)
        ctx.textAlign = "left"
        let bx = w * 0.05, by = h * 0.40, bw = w * 0.90, bh = h * 0.12
        ctx.strokeStyle = ink; ctx.lineWidth = 2
        ctx.strokeRect(bx, by, bw, bh)
        ctx.fillRect(bx + bw / 2 - 1, by - 4, 2, bh + 8)
        let frac = clamp(roll / 15, -1, 1)
        ctx.fillRect(bx + bw / 2, by + 3, (bw / 2) * frac, bh - 6)
        // The fins.
        let port = 50 + clamp(-roll * 4, -45, 45), stbd = 50 + clamp(roll * 4, -45, 45)
        ctx.font = "600 \(panelRound(h * 0.10))px \(CONDENSED)"
        ctx.fillText("FIN PORT  \(panelFixed(port, 0))%", w * 0.05, h * 0.66)
        ctx.textAlign = "right"
        ctx.fillText("FIN STBD  \(panelFixed(stbd, 0))%", w * 0.95, h * 0.66)
        ctx.textAlign = "left"
        ctx.globalAlpha = 0.7
        ctx.fillText("UNDERWAY   \(panelFixed(boat.speedKnots, 1)) KN", w * 0.05, h * 0.86)
        ctx.textAlign = "right"
        ctx.fillText("GAIN AUTO", w * 0.95, h * 0.86)
        ctx.globalAlpha = 1
        ctx.textAlign = "left"
    }

    /// The nav data page: the six numbers a helmsman glances up at.
    private func paintNavData(_ ctx: Context2D, _ w: Double, _ h: Double, _ boat: Boat) {
        lcdGround(ctx, w, h, "#aab3a8")
        let ink = "#1a2420"
        let deg = ((boat.heading * 57.2957795).truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        let sog = boat.speedKnots
        let xte = 0.02 * sin(time * 0.07)
        let cells = [
            ("COG", "\(padStart(panelFixed(deg, 0), 3))°"), ("SOG", "\(panelFixed(sog, 1)) kn"),
            ("XTE", "\(xte >= 0 ? "R" : "L") \(panelFixed(abs(xte), 2)) nm"),
            ("BRG", "\(padStart(panelFixed((deg + 4).truncatingRemainder(dividingBy: 360), 0), 3))°"),
            ("DST", "\(panelFixed(3.4 - ((time * sog) / 3600).truncatingRemainder(dividingBy: 3.4), 2)) nm"),
            ("TTG", "\(max(1, panelRound((3.4 / max(sog, 0.5)) * 60))) min"),
        ]
        let cw = w / 2, ch = h / 3
        for (i, (k, v)) in cells.enumerated() {
            let x = Double(i % 2) * cw, y = Double(i / 2) * ch
            ctx.strokeStyle = "rgba(26,36,32,0.5)"; ctx.lineWidth = 1.5
            ctx.strokeRect(x + 3, y + 3, cw - 6, ch - 6)
            ctx.fillStyle = ink
            ctx.textBaseline = "middle"
            ctx.textAlign = "left"
            ctx.font = "600 \(panelRound(ch * 0.22))px \(CONDENSED)"
            ctx.fillText(k, x + 10, y + ch * 0.25)
            ctx.textAlign = "right"
            ctx.font = "700 \(panelRound(ch * 0.40))px \(MONO)"
            ctx.fillText(v, x + cw - 10, y + ch * 0.64)
        }
        ctx.textAlign = "left"
    }

    /// Cycles the radar's range: what a click on the pod does.
    func nextRange() { rangeIndex = (rangeIndex + 1) % ranges.count }

    /// The render origin moved by a whole step. Nothing here is kept in render coordinates that the
    /// scene does not hand in again each step, except the track: the web leaves it (its chart draws
    /// the track against the boat's position in the same frame), so it has to follow the boat's.
    func shiftOrigin(_ dx: Double, _ dz: Double) {
        for i in track.indices { track[i].x -= dx; track[i].z -= dz }
    }

    /**
     * - Parameters:
     *   - depthAt: the charted depth at a render-space (x, z), metres, positive down
     *   - origin: the render origin, so the chart can show real places
     *   - night: the shared uniform `uNight`, 0...1
     *   - emissiveScale: 1 / exposure
     */
    func step(_ dt: Double, _ boat: Boat, _ depthAt: (Double, Double) -> Double, _ origin: D2, _ night: Float, _ emissiveScale: Float = 1) {
        self.emissiveScale = emissiveScale
        time += dt
        sweep = (sweep + dt * 2.5).truncatingRemainder(dividingBy: TAUd)
        if time - trackAt > 6 {
            trackAt = time
            track.append((x: boat.position.x, z: boat.position.z))
            if track.count > 600 { track.removeFirst() }
        }
        let depth = max(depthAt(boat.position.x, boat.position.z) - boat.hull.draught, 0)

        nav.tick(time, 0.12) { c, w, h in paintNav(c, w, h, boat, depthAt, origin) }
        fish.tick(time, 0.5) { c, w, h in paintFish(c, w, h, depth) }
        pilotHead.tick(time, 0.4) { c, w, h in paintPilotHead(c, w, h, boat) }
        ais.tick(time, 2.0) { c, w, h in paintAis(c, w, h, boat) }
        trac.tick(time, 0.3) { c, w, h in paintTrac(c, w, h, boat) }
        navData.tick(time, 0.5) { c, w, h in paintNavData(c, w, h, boat) }

        // A screen is drawn at a chosen brightness on the glass, not at a radiance, so it is divided
        // by the camera's exposure: a set that is readable in daylight and comfortable at night, and
        // never the one thing in the frame that is blown out. The grey LCDs are mostly lit by the
        // room and take only a little of this as their backlight.
        let gain = lerp(0.16, 0.42, night) * emissiveScale
        for s in screens { s.material.emissiveIntensity = gain * s.backlight }
        // A screen of a twelfth of a square metre radiating at `gain` is a source of about gain/30 cd.
        for l in glows { l.intensity = gain * 0.035 }
        lastDepth = depth
    }
}
