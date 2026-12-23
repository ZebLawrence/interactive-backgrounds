import CoreGraphics
import CoreText
import Foundation
import Metal
import simd

// Hangar — Consoles: banks of computer consoles with live screens in the computer rooms (screens.js).
//
// Each unit (propplan.planConsoles) stands against a wall: a base cabinet on the floor, a sloped key ledge
// with lit keys, an upper cabinet and a bezel holding a 0.9 x 0.45 m screen. Every screen is its own
// 1024 x 512 canvas (about 1140 px per metre) with abstract readouts (a trace, bar meters, a sweep, number
// columns) in amber, green or cyan, redrawn at SCREEN_HZ; uploads are spread over frames (at most
// MAX_UPLOADS a frame) and skipped for screens behind the camera or far away. Mipmaps are rebuilt with each
// upload (4 Hz, never per frame) and anisotropy is at max, so the text stays crisp at walking distance and
// calm further off. A click wakes a screen: it brightens and scrolls a burst of log text, then settles.
//
// Each screen keeps one texture for its life and writes its canvas into it (the web version's
// `tex.needsUpdate`), so an upload allocates nothing.

let SCREEN_W = 1024, SCREEN_H = 512
let SCREEN_HZ = 4.0
private let BURST_HZ = 15.0 // a woken screen scrolls at this rate during its burst
private let BURST_TIME = 6.0 // s
private let MAX_UPLOADS = 2 // per frame
private let FAR = 22.0 // m: screens further than this keep their last image
private let IDLE_GLOW = 1.15, WAKE_GLOW = 2.6
private let SCR_W = 0.9, SCR_H = 0.45
private let SCREEN_Y = 1.5, SCREEN_TILT = 0.14 // centre height above the floor, lean back (rad)

private struct Palette { let name: String; let fg: String, hi: String, dim: String, bg: String }
private let PALETTES = [
    Palette(name: "amber", fg: "#ffb43a", hi: "#ffe2a0", dim: "#5a3a0c", bg: "#0d0702"),
    Palette(name: "green", fg: "#46ff7a", hi: "#c6ffd6", dim: "#0f4a22", bg: "#020a04"),
    Palette(name: "cyan", fg: "#3fe4ff", hi: "#c8f6ff", dim: "#0c4250", bg: "#02080b"),
]
private let WORDS = ["RELAY", "COOLANT", "GRID", "HANGAR", "BAY", "LIFT", "DOOR", "SECTOR", "PUMP", "VENT", "SENSOR", "CORE", "LINK", "BUS", "NODE", "ARRAY", "TOXIN", "FILTER", "POWER", "BEACON"]
private let VERBS = ["OK", "SYNC", "NOMINAL", "CHECK", "ACK", "IDLE", "PURGE", "ROUTE", "HOLD", "READY", "CYCLE", "LOCK"]

private func v3(_ x: Double, _ y: Double, _ z: Double) -> V3 { V3(Float(x), Float(y), Float(z)) }
private func pad(_ n: Int, _ width: Int) -> String { String(format: "%0\(width)d", n) }
private func hex(_ n: Int, _ width: Int = 1) -> String { String(format: "%0\(width)X", n) }

/// Canvas 2D calls the screens draw with that `Canvas` lacks: text (Core Text; the web version asks for
/// Menlo first) with `textBaseline = 'middle'`, stroked rectangles, circles and polylines.
extension Canvas {
    /// `font = 'bold 30px Menlo'` / `'26px Menlo'`.
    static func menlo(_ size: Double, bold: Bool = false) -> CTFont {
        CTFontCreateWithName((bold ? "Menlo-Bold" : "Menlo-Regular") as CFString, CGFloat(size), nil)
    }

    /// `fillText` with the baseline in the middle of the em box; `right`: textAlign = 'right'.
    func fillText(_ s: String, _ x: Double, _ y: Double, _ font: CTFont, _ color: RGBA, right: Bool = false) {
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cg,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attrs))
        let width = right ? CTLineGetTypographicBounds(line, nil, nil, nil) : 0
        let ascent = Double(CTFontGetAscent(font)), descent = Double(CTFontGetDescent(font))
        ctx.saveGState()
        // The canvas runs y down; glyphs are drawn y up, so they are turned back over.
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: x - width, y: y + (ascent - descent) / 2)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    func strokeRect(_ x: Double, _ y: Double, _ w: Double, _ h: Double, width: Double) {
        ctx.setLineWidth(width)
        ctx.stroke(CGRect(x: x, y: y, width: w, height: h))
    }

    func strokeCircle(_ x: Double, _ y: Double, _ r: Double, width: Double) {
        ctx.setLineWidth(width)
        ctx.strokeEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
    }

    func polyline(_ points: [CGPoint], width: Double) {
        guard let first = points.first else { return }
        ctx.setLineWidth(width)
        ctx.beginPath()
        ctx.move(to: first)
        for p in points.dropFirst() { ctx.addLine(to: p) }
        ctx.strokePath()
    }
}

/// Contact shade under a base cabinet: a soft dark gradient, darkest at the cabinet.
private func shadeTexture() -> MTLTexture {
    let c = Canvas(4, 64)
    c.linearGradient(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 0, y: 64),
                     [(0, RGBA(0, 0, 0, 0.85)), (0.35, RGBA(0, 0, 0, 0.35)), (1, RGBA(0, 0, 0, 0))])
    return GPU.shared.texture(c, srgb: true)
}

final class ConsoleScreen {
    let unit: ConsolePlan
    let canvas = Canvas(SCREEN_W, SCREEN_H)
    private let pal: Palette
    private let layout: Int
    private let rng: Rng
    private var trace: [Double]
    private var bars: [Double]
    private var nums: [Int]
    private var sweep: Double
    private let blips: [(Double, Double)]
    private let title: String
    private var ticks: Int
    fileprivate var next: Double // staggered
    fileprivate var glow = IDLE_GLOW
    fileprivate(set) var burst = 0.0 // s left
    private var lines: [String] = []
    let tex: MTLTexture
    let mat: Material
    fileprivate(set) var item: Item!
    fileprivate var world = V3.zero

    private let fontTitle = Canvas.menlo(30, bold: true)
    private let fontNums = Canvas.menlo(26)
    private let fontLog = Canvas.menlo(27)
    private let fg: RGBA, hi: RGBA, dim: RGBA, bg: RGBA

    fileprivate init(_ unit: ConsolePlan, _ rng: Rng) {
        self.unit = unit
        pal = PALETTES[Int((rng.next() * Double(PALETTES.count)).rounded(.down)) % PALETTES.count]
        layout = Int((rng.next() * 3).rounded(.down)) % 3
        self.rng = rng
        trace = (0..<96).map { 0.5 + 0.3 * sin(Double($0) * 0.2) }
        bars = (0..<12).map { _ in rng.range(0.2, 0.9) }
        nums = (0..<9).map { _ in Int(rng.range(0, 65535).rounded(.down)) }
        sweep = rng.range(0, Double.pi * 2)
        blips = (0..<5).map { _ in let a = rng.range(0, Double.pi * 2); return (a, rng.range(0.2, 0.9)) }
        let word = WORDS[Int((rng.next() * Double(WORDS.count)).rounded(.down)) % WORDS.count]
        title = "\(word) \(pad(Int(rng.range(1, 99).rounded(.down)), 2))"
        ticks = Int(rng.range(0, 1e5).rounded(.down))
        next = rng.range(0, 1 / SCREEN_HZ)
        fg = RGBA(hex: pal.fg); hi = RGBA(hex: pal.hi); dim = RGBA(hex: pal.dim); bg = RGBA(hex: pal.bg)

        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm_srgb, width: SCREEN_W, height: SCREEN_H, mipmapped: true)
        d.usage = .shaderRead
        d.storageMode = .managed
        tex = GPU.shared.device.makeTexture(descriptor: d)!
        tex.label = "console-screen"
        // A three.js CanvasTexture is flipped (v = 0 at the bottom); the canvas's row 0 is its top.
        mat = Material.basic(V3(1, 1, 1))
        mat.map = tex
        mat.repeatUV = V2(1, -1)
        mat.offsetUV = V2(0, 1)
        mat.clampMaps = true
        draw()
        upload()
    }

    /// The canvas into the texture, and its mipmaps rebuilt (`tex.needsUpdate = true`). Every pixel of a
    /// screen is opaque, so the canvas's premultiplied bytes are the colours themselves.
    fileprivate func upload() {
        tex.replace(region: MTLRegionMake2D(0, 0, SCREEN_W, SCREEN_H), mipmapLevel: 0, withBytes: canvas.data, bytesPerRow: SCREEN_W * 4)
        guard let cb = GPU.shared.queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() else { return }
        blit.generateMipmaps(for: tex)
        blit.endEncoding()
        cb.commit()
    }

    private func logLine() -> String {
        let r = rng
        let w = WORDS[Int((r.next() * Double(WORDS.count)).rounded(.down)) % WORDS.count]
        let v = VERBS[Int((r.next() * Double(VERBS.count)).rounded(.down)) % VERBS.count]
        let h = hex(Int(r.range(0, Double(0xffffff)).rounded(.down)), 6)
        return "> \(w.padding(toLength: max(8, w.count), withPad: " ", startingAt: 0)) \(h)  \(v)"
    }

    fileprivate func wake() {
        burst = BURST_TIME
        lines = (0..<3).map { _ in logLine() }
        next = 0
    }

    fileprivate func tick(_ dt: Double) { if burst > 0 { burst = max(0, burst - dt) } }

    /// Advances the readouts one tick and redraws the canvas.
    fileprivate func draw() {
        let g = canvas, W = Double(SCREEN_W), H = Double(SCREEN_H), r = rng
        ticks += 1
        trace.removeFirst()
        let last = trace.last ?? 0.5
        trace.append(min(0.95, max(0.05, last + r.range(-0.08, 0.08) + (0.5 - last) * 0.08)))
        bars = bars.map { min(0.98, max(0.05, $0 + r.range(-0.07, 0.07))) }
        if r.next() < 0.3 { nums[Int((r.next() * Double(nums.count)).rounded(.down)) % nums.count] = Int(r.range(0, 65535).rounded(.down)) }
        sweep = (sweep + 0.35).truncatingRemainder(dividingBy: Double.pi * 2)

        g.ctx.setAlpha(1)
        g.fill(bg)
        g.fillRect(0, 0, W, H)
        g.stroke(dim)
        g.strokeRect(10, 10, W - 20, H - 20, width: 2)
        // Header.
        g.fill(dim)
        g.fillRect(10, 10, W - 20, 46)
        g.fillText(title, 26, 34, fontTitle, hi)
        let t = ticks
        g.fillText("T+\(pad(t / 14400, 2)):\(pad((t / 240) % 60, 2)):\(pad((t / 4) % 60, 2))", W - 26, 34, fontTitle, hi, right: true)

        if burst > 0 { drawBurst(); return }
        let L = layout
        // Left panel: a trace (layout 0, 2) or a sweep (layout 1).
        let lx = 26.0, ly = 74.0, lw = 600.0, lh = 410.0
        g.stroke(dim)
        g.strokeRect(lx, ly, lw, lh, width: 2)
        for i in 1..<6 { g.line(lx, ly + (lh * Double(i)) / 6, lx + lw, ly + (lh * Double(i)) / 6, width: 1) }
        for i in 1..<8 { g.line(lx + (lw * Double(i)) / 8, ly, lx + (lw * Double(i)) / 8, ly + lh, width: 1) }
        if L == 1 {
            let cx = lx + lw / 2, cy = ly + lh / 2, R = lh / 2 - 14
            g.stroke(fg)
            for k in [0.33, 0.66, 1] { g.strokeCircle(cx, cy, R * k, width: 2) }
            // The sweep's fading tail: a conic gradient from 0.9 rad behind the hand, clear, rising to the
            // colour at 40% just before it, then clear again (Canvas's createConicGradient; Core Graphics has
            // none, so it is drawn as thin wedges).
            let start = sweep - 0.9
            // Sectors are laid over one another, each adding a little, so no seams show between them.
            func sector(_ t0: Double, _ t1: Double, _ alpha: Double) {
                let a0 = start + t0 * Double.pi * 2, a1 = start + t1 * Double.pi * 2
                g.fill(fg.alpha(alpha))
                g.ctx.beginPath()
                g.ctx.move(to: CGPoint(x: cx, y: cy))
                g.ctx.addArc(center: CGPoint(x: cx, y: cy), radius: R, startAngle: a0, endAngle: a1, clockwise: false)
                g.ctx.closePath()
                g.ctx.fillPath()
            }
            let n = 40, peak = 0.4
            var laid = 0.0
            for i in 0..<n {
                // After this layer the sectors from here to the hand add up to peak x (i + 1) / n.
                let want = peak * Double(i + 1) / Double(n)
                sector(0.14 * Double(i) / Double(n), 0.14, (want - laid) / (1 - laid))
                laid = want
            }
            for i in 0..<3 { sector(0.14, 0.14 + 0.01 * Double(3 - i) / 3, 1 - pow(1 - peak, 1.0 / 3)) }
            g.stroke(fg)
            g.line(cx, cy, cx + cos(sweep) * R, cy + sin(sweep) * R, width: 2)
            g.fill(hi)
            for (a, d) in blips {
                let tau = Double.pi * 2
                let age = ((sweep - a).truncatingRemainder(dividingBy: tau) + tau).truncatingRemainder(dividingBy: tau)
                g.ctx.setAlpha(max(0.15, 1 - age / 4))
                g.dot(cx + cos(a) * R * d, cy + sin(a) * R * d, 7)
            }
            g.ctx.setAlpha(1)
        } else {
            g.stroke(fg)
            g.polyline(trace.enumerated().map { i, v in CGPoint(x: lx + (lw * Double(i)) / Double(trace.count - 1), y: ly + lh * (1 - v)) }, width: 3)
            if L == 2 {
                g.stroke(hi)
                let span = Double(trace.count - 1)
                let wave: [CGPoint] = trace.enumerated().map { i, v in
                    let swing: Double = sin(Double(i) * 0.31 + Double(t) * 0.4) * v
                    let px: Double = lx + (lw * Double(i)) / span
                    let py: Double = ly + lh * (0.5 + 0.35 * swing)
                    return CGPoint(x: px, y: py)
                }
                g.polyline(wave, width: 2)
            }
        }
        // Right panel: bar meters over a number column.
        let rx = 650.0, ry = 74.0, rw = 348.0
        g.stroke(dim)
        g.strokeRect(rx, ry, rw, 190, width: 2)
        let bw = (rw - 20) / Double(bars.count)
        for (i, b) in bars.enumerated() {
            g.fill(b > 0.85 ? hi : fg)
            g.fillRect(rx + 10 + Double(i) * bw + 3, ry + 180 - 170 * b, bw - 6, 170 * b)
        }
        for (i, v) in nums.enumerated() {
            let y = ry + 220 + Double(i) * 30
            if y > H - 30 { continue }
            g.fillText("\(hex(i + 1))  \(hex(v, 4))  \(pad(v % 1000, 3))", rx + 12, y, fontNums, i % 3 == 0 ? hi : fg)
        }
        // A blinking cursor block.
        if t % 2 == 0 { g.fill(fg); g.fillRect(lx + 6, H - 26, 16, 6) }
    }

    private func drawBurst() {
        let g = canvas, W = Double(SCREEN_W), H = Double(SCREEN_H)
        lines.append(logLine())
        let rows = 14
        while lines.count > rows { lines.removeFirst() }
        for (i, s) in lines.enumerated() {
            g.fillText(s, 28, 84 + Double(i) * 29, fontLog, i == lines.count - 1 ? hi : fg)
        }
        // Progress bar along the bottom.
        let k = 1 - burst / BURST_TIME
        g.stroke(fg)
        g.strokeRect(28, H - 34, W - 56, 14, width: 2)
        g.fill(fg)
        g.fillRect(30, H - 32, (W - 60) * k, 10)
    }
}

final class Consoles {
    let level: Level
    /// The three.js group: cabinets, ledges, bezels, screens, keys and contact shades.
    private(set) var items: [Item] = []
    let units: [ConsolePlan]
    private(set) var screens: [ConsoleScreen] = []
    private(set) var interactive: [Item] = []
    private var byId: [String: ConsoleScreen] = [:]
    private(set) var time = 0.0
    private var cursor = 0
    private(set) var uploads = 0 // total, for checks
    let bezelMat: Material
    let shadeMat: Material
    let keyMat: Material
    private(set) var keys: Item?

    /// `rng` is the seed's stream (screen content varies per seed), `assets` the PropMaterials, `switches` the
    /// planned switch spots to keep clear of.
    init(_ level: Level, _ rng: Rng, assets A: PropMaterials, switches: [SwitchPlan] = []) {
        self.level = level
        units = planConsoles(level, switches)
        bezelMat = Material(hex: 0x1a1c1f, roughness: 0.45, metalness: 0.5)
        // MeshBasicMaterial({ color: 0x000000, alphaMap, transparent, depthWrite: false, opacity: 0.55 }).
        shadeMat = Material.basic(V3.zero)
        shadeMat.map = shadeTexture()
        shadeMat.repeatUV = V2(1, -1)
        shadeMat.offsetUV = V2(0, 1)
        shadeMat.clampMaps = true
        shadeMat.blend = .alpha
        shadeMat.depthWrite = false
        shadeMat.opacity = 0.55
        keyMat = Material.basic(V3(1, 1, 1))
        var keyList: [ItemInstance] = []
        var keyLo = V3(repeating: .infinity), keyHi = V3(repeating: -.infinity)
        for u in units {
            let sr = rng.fork(u.id)
            // local +z points into the room
            let G = compose(v3(u.x, u.floor, u.z), quatAxis(Float(u.yaw), 0, 1, 0))
            let W = CONSOLE_W - 0.02
            func part(_ geo: MeshData, _ tag: String?, _ x: Double, _ y: Double, _ z: Double, _ rx: Double = 0) {
                let m = Item(geo, bezelMat, keep: true)
                if let tag { m.material = A.get(tag, m) }
                m.model = G * compose(v3(x, y, z), quatAxis(Float(rx), 1, 0, 0))
                m.castShadow = true
                m.receiveShadow = true
                m.sector = u.sector
                m.interactive = (kind: "console", id: u.id)
                items.append(m)
                interactive.append(m)
            }
            part(boxGeo(W, 0.86, 0.2), "mat:computer", 0, 0.43, 0.1)
            part(boxGeo(W, 0.035, 0.24), "mat:steel-brushed", 0, 0.9, 0.12, 0.2)
            part(boxGeo(W, 1.3, 0.11), "mat:computer", 0, 0.95 + 0.65, 0.055)
            part(boxGeo(0.96, 0.53, 0.04), nil, 0, SCREEN_Y, 0.13, -SCREEN_TILT)
            // Keys: little lit squares in rows on the ledge (one instanced mesh for every console).
            let ledge = G * compose(V3(0, 0.92, 0.12), quatAxis(0.2, 1, 0, 0))
            for row in 0..<2 {
                for k in 0..<10 {
                    if sr.next() < 0.3 { continue }
                    let o = ledge * simd_float4x4(translation: v3(-0.36 + Double(k) * 0.08, 0.02, -0.05 + Double(row) * 0.07))
                    let color = sr.next() < 0.5 ? PALETTES[Int((sr.next() * 3).rounded(.down)) % 3].fg : "#d8dde2"
                    let lit = sr.next() < 0.6
                    keyList.append(ItemInstance(model: o, color: V4(RGBA(hex: color).linear * (lit ? 1.4 : 0.12), 1)))
                    let p = o.point(.zero)
                    keyLo = simd_min(keyLo, p); keyHi = simd_max(keyHi, p)
                }
            }
            // The screen, just proud of the bezel.
            let scr = ConsoleScreen(u, sr)
            let sm = Item(Geometry.plane(Float(SCR_W), Float(SCR_H)), scr.mat, keep: true)
            let tilt = G * compose(v3(0, SCREEN_Y, 0.13), quatAxis(Float(-SCREEN_TILT), 1, 0, 0))
            sm.model = tilt * simd_float4x4(translation: V3(0, 0, 0.021))
            sm.interactive = (kind: "console", id: u.id)
            sm.sector = u.sector
            sm.noProbe = true
            items.append(sm)
            interactive.append(sm)
            // Contact shade on the floor in front of the base. In the web version this mesh draws nothing: its
            // alphaMap is read from the texture's green channel, and the gradient is black with the fade in its
            // alpha, so the alpha comes out 0 everywhere. Kept the same here (hidden); showing it would darken
            // the floor in front of every console, which the web version does not.
            let sh = Item(Geometry.plane(Float(W + 0.08), 0.16), shadeMat)
            sh.model = G * compose(V3(0, 0.003, 0.2 + 0.08), quatAxis(-.pi / 2, 1, 0, 0))
            sh.renderOrder = 1
            sh.noProbe = true
            sh.visible = false
            items.append(sh)
            scr.item = sm
            scr.world = sm.model.point(.zero)
            screens.append(scr)
            byId[u.id] = scr
        }
        // Instanced keys.
        if !keyList.isEmpty {
            let k = Item(Geometry.box(0.05, 0.012, 0.045), keyMat)
            k.setInstances(keyList, bounds: ((keyLo + keyHi) / 2, simd_length(keyHi - keyLo) / 2 + 0.05))
            k.castShadow = false
            k.noProbe = true
            items.append(k)
            keys = k
        }
    }

    /// A click on a console: its screen wakes, brightens and scrolls a burst of text.
    @discardableResult func operate(_ id: String) -> Bool {
        guard let s = byId[id] else { return false }
        s.wake()
        return true
    }

    /// Steps the readouts; redraws and uploads at most MAX_UPLOADS due screens in front of `camera`.
    func update(_ dt: Double, _ camera: Camera?) {
        let dt = dt.isFinite ? min(max(dt, 0), 0.25) : 0
        time += dt
        let n = screens.count
        if n == 0 { return }
        let camDir = camera?.direction ?? V3(0, 0, -1)
        var done = 0
        for k in 0..<n {
            let s = screens[(cursor + k) % n]
            s.tick(dt)
            // Brightness: up fast on a wake, back down slowly after the burst.
            let want = s.burst > 0 ? WAKE_GLOW : IDLE_GLOW
            s.glow += (want - s.glow) * min(1, dt / (want > s.glow ? 0.25 : 2.5))
            if !s.glow.isFinite { s.glow = IDLE_GLOW }
            s.mat.color = V3(repeating: Float(s.glow))
            if time < s.next || done >= MAX_UPLOADS { continue }
            s.next = max(s.next + 1 / (s.burst > 0 ? BURST_HZ : SCREEN_HZ), time)
            if let camera {
                let d = s.world - camera.position
                let dist = simd_length(d)
                if Double(dist) > FAR || (dist > 1.5 && simd_dot(d, camDir) < -0.2 * dist) { continue } // far or behind
            }
            s.draw()
            s.upload()
            done += 1
            uploads += 1
        }
        cursor = (cursor + 1) % n
    }
}
