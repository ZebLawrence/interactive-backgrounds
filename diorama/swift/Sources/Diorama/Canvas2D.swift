import AppKit
import CoreGraphics
import CoreText

// The web version paints its card, its prints and its circuit board with the canvas 2D API. `Ctx2D` is that API
// over Core Graphics, close enough that the painting code ports line for line: the same state (styles, line
// widths, the transform, shadows, fonts), the same path that outlives a fill, the same gradients.

extension RGBA {
    /// A CSS colour: "#rgb", "#rrggbb", "#rrggbbaa", "rgb(r, g, b)", "rgba(r, g, b, a)", "hsl(h, s%, l%)",
    /// "hsla(...)", and a few names.
    init(css: String) {
        let s = css.trimmingCharacters(in: .whitespaces).lowercased()
        if s.hasPrefix("#") {
            let h = Array(s.dropFirst())
            func v(_ i: Int, _ n: Int) -> Double { Double(Int(String(h[i..<(i + n)]), radix: 16) ?? 0) }
            switch h.count {
            case 3: self.init(v(0, 1) * 17 / 255, v(1, 1) * 17 / 255, v(2, 1) * 17 / 255)
            case 4: self.init(v(0, 1) * 17 / 255, v(1, 1) * 17 / 255, v(2, 1) * 17 / 255, v(3, 1) * 17 / 255)
            case 8: self.init(v(0, 2) / 255, v(2, 2) / 255, v(4, 2) / 255, v(6, 2) / 255)
            default: self.init(v(0, 2) / 255, v(2, 2) / 255, v(4, 2) / 255)
            }
            return
        }
        if let open = s.firstIndex(of: "("), let close = s.lastIndex(of: ")") {
            let name = s[..<open]
            let parts = s[s.index(after: open)..<close].split(whereSeparator: { $0 == "," || $0 == " " || $0 == "/" })
                .map { p -> Double in
                    let t = p.trimmingCharacters(in: .whitespaces)
                    return t.hasSuffix("%") ? (Double(t.dropLast()) ?? 0) / 100 : (Double(t) ?? 0)
                }
            let a = parts.count > 3 ? parts[3] : 1
            if name.hasPrefix("hsl"), parts.count >= 3 {
                let h = (parts[0] / 360).truncatingRemainder(dividingBy: 1), sat = parts[1], l = parts[2]
                func hue(_ p: Double, _ q: Double, _ tt: Double) -> Double {
                    var t = tt
                    if t < 0 { t += 1 }
                    if t > 1 { t -= 1 }
                    if t < 1 / 6 { return p + (q - p) * 6 * t }
                    if t < 1 / 2 { return q }
                    if t < 2 / 3 { return p + (q - p) * 6 * (2 / 3 - t) }
                    return p
                }
                let hh = h < 0 ? h + 1 : h
                let q = l <= 0.5 ? l * (1 + sat) : l + sat - l * sat, p = 2 * l - q
                self.init(hue(p, q, hh + 1 / 3), hue(p, q, hh), hue(p, q, hh - 1 / 3), a)
            } else if parts.count >= 3 {
                self.init(clamp(parts[0], 0, 255) / 255, clamp(parts[1], 0, 255) / 255, clamp(parts[2], 0, 255) / 255, a)
            } else {
                self.init(0, 0, 0)
            }
            return
        }
        switch s {
        case "white": self.init(1, 1, 1)
        case "transparent": self.init(0, 0, 0, 0)
        case "red": self.init(1, 0, 0)
        case "gray", "grey": self.init(128 / 255.0, 128 / 255.0, 128 / 255.0)
        default: self.init(0, 0, 0)
        }
    }
}

/// `CanvasGradient`.
final class CanvasGradient {
    enum Kind { case linear(CGPoint, CGPoint), radial(CGPoint, CGFloat, CGPoint, CGFloat) }
    let kind: Kind
    private(set) var stops: [(Double, RGBA)] = []
    init(_ kind: Kind) { self.kind = kind }
    func addColorStop(_ offset: Double, _ colour: String) { stops.append((offset, RGBA(css: colour))) }
    func addColorStop(_ offset: Double, _ colour: RGBA) { stops.append((offset, colour)) }
}

/// What a fill or a stroke is painted with: `g.fillStyle = "#fff"`, `= .gradient(gr)`, `= .pattern(canvas)`.
enum Paint: ExpressibleByStringInterpolation {
    case color(RGBA)
    case gradient(CanvasGradient)
    case pattern(Canvas)
    init(stringLiteral value: String) { self = .color(RGBA(css: value)) }
    static func css(_ s: String) -> Paint { .color(RGBA(css: s)) }
}

/// `ImageData`: straight (not premultiplied) RGBA bytes, top row first.
struct ImageData {
    let width: Int, height: Int
    var data: [UInt8]
    init(_ w: Int, _ h: Int) { width = w; height = h; data = [UInt8](repeating: 0, count: w * h * 4) }
}

extension Canvas {
    /// `canvas.getContext('2d')`.
    var context2D: Ctx2D { Ctx2D(self) }
}

final class Ctx2D {
    enum Cap { case butt, round, square }
    enum Join { case miter, round, bevel }
    enum Align { case left, center, right }
    enum Baseline { case alphabetic, middle, top, bottom, hanging }

    private struct State {
        var fillStyle = Paint.color(RGBA(0, 0, 0))
        var strokeStyle = Paint.color(RGBA(0, 0, 0))
        var lineWidth = 1.0
        var lineCap = Cap.butt
        var lineJoin = Join.miter
        var miterLimit = 10.0
        var lineDash: [Double] = []
        var globalAlpha = 1.0
        var composite = "source-over"
        var font = "10px sans-serif"
        var textAlign = Align.left
        var textBaseline = Baseline.alphabetic
        var letterSpacing = 0.0
        var shadowColor = RGBA(0, 0, 0, 0)
        var shadowBlur = 0.0
        var shadowOffsetX = 0.0
        var shadowOffsetY = 0.0
        var blur = 0.0
        var m = CGAffineTransform.identity
    }

    let canvas: Canvas
    private let cg: CGContext
    private let base: CGAffineTransform
    private var s = State()
    private var stack: [State] = []
    private var path = CGMutablePath()

    init(_ canvas: Canvas) {
        self.canvas = canvas
        cg = canvas.ctx
        base = cg.ctm
    }

    // MARK: State

    var fillStyle: Paint { get { s.fillStyle } set { s.fillStyle = newValue } }
    var strokeStyle: Paint { get { s.strokeStyle } set { s.strokeStyle = newValue } }
    var lineWidth: Double { get { s.lineWidth } set { s.lineWidth = newValue } }
    var lineCap: Cap { get { s.lineCap } set { s.lineCap = newValue } }
    var lineJoin: Join { get { s.lineJoin } set { s.lineJoin = newValue } }
    var miterLimit: Double { get { s.miterLimit } set { s.miterLimit = newValue } }
    var globalAlpha: Double { get { s.globalAlpha } set { s.globalAlpha = newValue } }
    /// "source-over", "source-atop", "destination-out", "lighter", "multiply", "screen", ...
    var globalCompositeOperation: String { get { s.composite } set { s.composite = newValue } }
    /// A CSS font: "italic 700 12px Georgia, serif".
    var font: String { get { s.font } set { s.font = newValue } }
    var textAlign: Align { get { s.textAlign } set { s.textAlign = newValue } }
    var textBaseline: Baseline { get { s.textBaseline } set { s.textBaseline = newValue } }
    /// In pixels (the web's `letterSpacing = '2px'`).
    var letterSpacing: Double { get { s.letterSpacing } set { s.letterSpacing = newValue } }
    var shadowColor: String { get { "" } set { s.shadowColor = RGBA(css: newValue) } }
    var shadowBlur: Double { get { s.shadowBlur } set { s.shadowBlur = newValue } }
    var shadowOffsetX: Double { get { s.shadowOffsetX } set { s.shadowOffsetX = newValue } }
    var shadowOffsetY: Double { get { s.shadowOffsetY } set { s.shadowOffsetY = newValue } }
    /// The web's `filter = 'blur(Npx)'`, as its radius in pixels (0: none). Solid colours only.
    var filterBlur: Double { get { s.blur } set { s.blur = newValue } }

    func setLineDash(_ d: [Double]) { s.lineDash = d }

    func save() { stack.append(s); cg.saveGState() }
    func restore() {
        guard let last = stack.popLast() else { return }
        s = last
        cg.restoreGState()
    }

    // MARK: Transform

    func translate(_ x: Double, _ y: Double) { cg.translateBy(x: x, y: y); s.m = s.m.translatedBy(x: x, y: y) }
    func scale(_ x: Double, _ y: Double) { cg.scaleBy(x: x, y: y); s.m = s.m.scaledBy(x: x, y: y) }
    func rotate(_ a: Double) { cg.rotate(by: a); s.m = s.m.rotated(by: a) }

    func transform(_ a: Double, _ b: Double, _ c: Double, _ d: Double, _ e: Double, _ f: Double) {
        let t = CGAffineTransform(a: a, b: b, c: c, d: d, tx: e, ty: f)
        cg.concatenate(t)
        s.m = t.concatenating(s.m)
    }

    func setTransform(_ a: Double, _ b: Double, _ c: Double, _ d: Double, _ e: Double, _ f: Double) {
        cg.concatenate(cg.ctm.inverted())
        cg.concatenate(base)
        s.m = .identity
        transform(a, b, c, d, e, f)
    }

    func resetTransform() { setTransform(1, 0, 0, 1, 0, 0) }

    // MARK: Paths (kept in the canvas's own pixels, as the web keeps them, so a later transform does not move them)

    func beginPath() { path = CGMutablePath() }
    func closePath() { if !path.isEmpty { path.closeSubpath() } }
    func moveTo(_ x: Double, _ y: Double) { path.move(to: CGPoint(x: x, y: y), transform: s.m) }

    func lineTo(_ x: Double, _ y: Double) {
        if path.isEmpty { moveTo(x, y) } else { path.addLine(to: CGPoint(x: x, y: y), transform: s.m) }
    }

    func quadraticCurveTo(_ cx: Double, _ cy: Double, _ x: Double, _ y: Double) {
        if path.isEmpty { moveTo(cx, cy) }
        path.addQuadCurve(to: CGPoint(x: x, y: y), control: CGPoint(x: cx, y: cy), transform: s.m)
    }

    func bezierCurveTo(_ c1x: Double, _ c1y: Double, _ c2x: Double, _ c2y: Double, _ x: Double, _ y: Double) {
        if path.isEmpty { moveTo(c1x, c1y) }
        path.addCurve(to: CGPoint(x: x, y: y), control1: CGPoint(x: c1x, y: c1y), control2: CGPoint(x: c2x, y: c2y), transform: s.m)
    }

    /// `arc(x, y, r, start, end, anticlockwise)`: angles as the canvas has them (clockwise on screen, y down).
    func arc(_ x: Double, _ y: Double, _ r: Double, _ start: Double, _ end: Double, _ anticlockwise: Bool = false) {
        ellipse(x, y, r, r, 0, start, end, anticlockwise)
    }

    func ellipse(_ x: Double, _ y: Double, _ rx: Double, _ ry: Double, _ rotation: Double, _ start: Double, _ end: Double, _ anticlockwise: Bool = false) {
        // As the canvas does it: a full turn if the sweep is a whole circle or more, else the sweep, in steps.
        var sweep = end - start
        let full = 2 * Double.pi
        if !anticlockwise { if sweep >= full { sweep = full } else { sweep = sweep.truncatingRemainder(dividingBy: full); if sweep < 0 { sweep += full } } }
        else { if sweep <= -full { sweep = -full } else { sweep = sweep.truncatingRemainder(dividingBy: full); if sweep > 0 { sweep -= full } } }
        let n = max(2, Int(ceil(abs(sweep) / (Double.pi / 16))))
        let cr = cos(rotation), sr = sin(rotation)
        func pt(_ a: Double) -> CGPoint {
            let px = rx * cos(a), py = ry * sin(a)
            return CGPoint(x: x + px * cr - py * sr, y: y + px * sr + py * cr)
        }
        // Each step as a cubic, exact enough at this size of step.
        let da = sweep / Double(n), k = 4.0 / 3.0 * tan(da / 4)
        var a = start
        let p0 = pt(a)
        if path.isEmpty { path.move(to: p0, transform: s.m) } else { path.addLine(to: p0, transform: s.m) }
        for _ in 0..<n {
            let b = a + da
            func d(_ t: Double) -> (Double, Double) {
                let dx = -rx * sin(t), dy = ry * cos(t)
                return (dx * cr - dy * sr, dx * sr + dy * cr)
            }
            let pa = pt(a), pb = pt(b), ta = d(a), tb = d(b)
            path.addCurve(to: pb, control1: CGPoint(x: pa.x + k * ta.0, y: pa.y + k * ta.1),
                          control2: CGPoint(x: pb.x - k * tb.0, y: pb.y - k * tb.1), transform: s.m)
            a = b
        }
    }

    func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) {
        moveTo(x, y); lineTo(x + w, y); lineTo(x + w, y + h); lineTo(x, y + h); closePath()
    }

    func roundRect(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ r: Double) {
        let r = min(r, abs(w) / 2, abs(h) / 2)
        path.move(to: CGPoint(x: x + r, y: y), transform: s.m)
        lineTo(x + w - r, y); quadraticCurveToArc(x + w, y, x + w, y + r, r)
        lineTo(x + w, y + h - r); quadraticCurveToArc(x + w, y + h, x + w - r, y + h, r)
        lineTo(x + r, y + h); quadraticCurveToArc(x, y + h, x, y + h - r, r)
        lineTo(x, y + r); quadraticCurveToArc(x, y, x + r, y, r)
        closePath()
    }

    private func quadraticCurveToArc(_ cx: Double, _ cy: Double, _ x: Double, _ y: Double, _ r: Double) {
        path.addArc(tangent1End: CGPoint(x: cx, y: cy), tangent2End: CGPoint(x: x, y: y), radius: r, transform: s.m)
    }

    /// The path as it stands, in the current user space (so that painting under the current transform puts it
    /// back where it was built).
    private var userPath: CGPath? {
        let det = s.m.a * s.m.d - s.m.b * s.m.c
        if abs(det) < 1e-12 { return nil }
        var inv = s.m.inverted()
        return path.copy(using: &inv)
    }

    // MARK: Painting

    private var blendMode: CGBlendMode {
        switch s.composite {
        case "source-atop": return .sourceAtop
        case "source-in": return .sourceIn
        case "source-out": return .sourceOut
        case "destination-over": return .destinationOver
        case "destination-in": return .destinationIn
        case "destination-out": return .destinationOut
        case "destination-atop": return .destinationAtop
        case "lighter": return .plusLighter
        case "copy": return .copy
        case "xor": return .xor
        case "multiply": return .multiply
        case "screen": return .screen
        case "overlay": return .overlay
        case "darken": return .darken
        case "lighten": return .lighten
        case "soft-light": return .softLight
        case "hard-light": return .hardLight
        case "color-dodge": return .colorDodge
        case "color-burn": return .colorBurn
        case "difference": return .difference
        default: return .normal
        }
    }

    /// Set up alpha, blending and the shadow, run `body`, and put things back.
    private func painting(_ solid: RGBA?, _ body: () -> Void) {
        cg.saveGState()
        cg.setAlpha(s.globalAlpha)
        cg.setBlendMode(blendMode)
        if s.blur > 0, let solid {
            // A blurred fill: the shape is drawn off the canvas, and only its shadow (the blur) falls on it.
            let far = CGFloat(canvas.width * 2 + 64)
            cg.setShadow(offset: CGSize(width: -far, height: 0), blur: s.blur * 2, color: solid.cg)
            var shift = cg.ctm.inverted()
            shift = CGAffineTransform(translationX: far, y: 0).concatenating(shift)
            // Move by `far` device pixels to the right, whatever the transform.
            let t = cg.ctm.concatenating(CGAffineTransform(translationX: far, y: 0)).concatenating(cg.ctm.inverted())
            cg.concatenate(t)
            _ = shift
        } else if s.shadowColor.a > 0 && (s.shadowBlur > 0 || s.shadowOffsetX != 0 || s.shadowOffsetY != 0) {
            cg.setShadow(offset: CGSize(width: s.shadowOffsetX, height: -s.shadowOffsetY), blur: s.shadowBlur, color: s.shadowColor.cg)
        }
        body()
        cg.restoreGState()
    }

    private func solid(_ p: Paint) -> RGBA? { if case let .color(c) = p { return c }; return nil }

    /// Fill the current clip with a paint (a gradient or a pattern), in the current user space.
    private func flood(_ p: Paint) {
        switch p {
        case let .color(c):
            cg.setFillColor(c.cg)
            cg.fill(cg.boundingBoxOfClipPath)
        case let .gradient(g):
            guard g.stops.count > 0 else { return }
            let sorted = g.stops.sorted { $0.0 < $1.0 }
            let grad = CGGradient(colorsSpace: Canvas.srgb, colors: sorted.map(\.1.cg) as CFArray, locations: sorted.map { CGFloat($0.0) })!
            let opts: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            switch g.kind {
            case let .linear(a, b): cg.drawLinearGradient(grad, start: a, end: b, options: opts)
            case let .radial(a, ra, b, rb): cg.drawRadialGradient(grad, startCenter: a, startRadius: ra, endCenter: b, endRadius: rb, options: opts)
            }
        case let .pattern(c):
            guard let img = c.ctx.makeImage() else { return }
            let box = cg.boundingBoxOfClipPath, w = CGFloat(c.width), h = CGFloat(c.height)
            var y = floor(box.minY / h) * h
            while y < box.maxY {
                var x = floor(box.minX / w) * w
                while x < box.maxX {
                    cg.saveGState()
                    cg.translateBy(x: x, y: y + h)
                    cg.scaleBy(x: 1, y: -1)
                    cg.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
                    cg.restoreGState()
                    x += w
                }
                y += h
            }
        }
    }

    private func applyStroke() {
        cg.setLineWidth(s.lineWidth)
        cg.setLineCap(s.lineCap == .round ? .round : s.lineCap == .square ? .square : .butt)
        cg.setLineJoin(s.lineJoin == .round ? .round : s.lineJoin == .bevel ? .bevel : .miter)
        cg.setMiterLimit(s.miterLimit)
        if s.lineDash.isEmpty { cg.setLineDash(phase: 0, lengths: []) } else { cg.setLineDash(phase: 0, lengths: s.lineDash.map { CGFloat($0) }) }
    }

    private func fill(_ p: CGPath, evenOdd: Bool = false) {
        painting(solid(s.fillStyle)) {
            cg.addPath(p)
            if case let .color(c) = s.fillStyle {
                cg.setFillColor(c.cg)
                cg.fillPath(using: evenOdd ? .evenOdd : .winding)
            } else {
                cg.clip(using: evenOdd ? .evenOdd : .winding)
                flood(s.fillStyle)
            }
        }
    }

    private func stroke(_ p: CGPath) {
        painting(solid(s.strokeStyle)) {
            applyStroke()
            cg.addPath(p)
            if case let .color(c) = s.strokeStyle {
                cg.setStrokeColor(c.cg)
                cg.strokePath()
            } else {
                cg.replacePathWithStrokedPath()
                cg.clip()
                flood(s.strokeStyle)
            }
        }
    }

    func fill(evenOdd: Bool = false) { if let p = userPath { fill(p, evenOdd: evenOdd) } }
    func stroke() { if let p = userPath { stroke(p) } }

    /// Clips to the path, until the matching `restore()`.
    func clip(evenOdd: Bool = false) {
        guard let p = userPath else { return }
        cg.addPath(p)
        cg.clip(using: evenOdd ? .evenOdd : .winding)
    }

    func fillRect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) { fill(CGPath(rect: CGRect(x: x, y: y, width: w, height: h), transform: nil)) }
    func strokeRect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) { stroke(CGPath(rect: CGRect(x: x, y: y, width: w, height: h), transform: nil)) }
    func clearRect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) { cg.clear(CGRect(x: x, y: y, width: w, height: h)) }

    func createLinearGradient(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) -> CanvasGradient {
        CanvasGradient(.linear(CGPoint(x: x0, y: y0), CGPoint(x: x1, y: y1)))
    }

    func createRadialGradient(_ x0: Double, _ y0: Double, _ r0: Double, _ x1: Double, _ y1: Double, _ r1: Double) -> CanvasGradient {
        CanvasGradient(.radial(CGPoint(x: x0, y: y0), r0, CGPoint(x: x1, y: y1), r1))
    }

    // MARK: Images

    /// `drawImage(canvas, dx, dy)` / `drawImage(canvas, dx, dy, dw, dh)`.
    func drawImage(_ src: Canvas, _ dx: Double, _ dy: Double, _ dw: Double? = nil, _ dh: Double? = nil) {
        guard let img = src.ctx.makeImage() else { return }
        let w = dw ?? Double(src.width), h = dh ?? Double(src.height)
        painting(nil) {
            cg.translateBy(x: dx, y: dy + h)
            cg.scaleBy(x: 1, y: -1)
            cg.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
    }

    /// `drawImage(canvas, sx, sy, sw, sh, dx, dy, dw, dh)`.
    func drawImage(_ src: Canvas, _ sx: Double, _ sy: Double, _ sw: Double, _ sh: Double, _ dx: Double, _ dy: Double, _ dw: Double, _ dh: Double) {
        guard let img = src.ctx.makeImage()?.cropping(to: CGRect(x: sx, y: sy, width: sw, height: sh)) else { return }
        painting(nil) {
            cg.translateBy(x: dx, y: dy + dh)
            cg.scaleBy(x: 1, y: -1)
            cg.draw(img, in: CGRect(x: 0, y: 0, width: dw, height: dh))
        }
    }

    func createImageData(_ w: Int, _ h: Int) -> ImageData { ImageData(w, h) }

    func getImageData(_ x: Int, _ y: Int, _ w: Int, _ h: Int) -> ImageData {
        var out = ImageData(w, h)
        let src = canvas.data, cw = canvas.width, ch = canvas.height
        for row in 0..<h {
            let sy = y + row
            if sy < 0 || sy >= ch { continue }
            for col in 0..<w {
                let sx = x + col
                if sx < 0 || sx >= cw { continue }
                let i = (sy * cw + sx) * 4, o = (row * w + col) * 4
                let a = src[i + 3]
                if a == 255 || a == 0 {
                    out.data[o] = src[i]; out.data[o + 1] = src[i + 1]; out.data[o + 2] = src[i + 2]
                } else {
                    let k = 255.0 / Double(a)
                    out.data[o] = UInt8(min(255, Double(src[i]) * k + 0.5)); out.data[o + 1] = UInt8(min(255, Double(src[i + 1]) * k + 0.5))
                    out.data[o + 2] = UInt8(min(255, Double(src[i + 2]) * k + 0.5))
                }
                out.data[o + 3] = a
            }
        }
        return out
    }

    /// Writes the pixels as they are (no blending), as the web does.
    func putImageData(_ img: ImageData, _ x: Int, _ y: Int) {
        let dst = canvas.data, cw = canvas.width, ch = canvas.height
        for row in 0..<img.height {
            let dy = y + row
            if dy < 0 || dy >= ch { continue }
            for col in 0..<img.width {
                let dx = x + col
                if dx < 0 || dx >= cw { continue }
                let i = (row * img.width + col) * 4, o = (dy * cw + dx) * 4
                let a = Int(img.data[i + 3])
                dst[o] = UInt8((Int(img.data[i]) * a + 127) / 255)
                dst[o + 1] = UInt8((Int(img.data[i + 1]) * a + 127) / 255)
                dst[o + 2] = UInt8((Int(img.data[i + 2]) * a + 127) / 255)
                dst[o + 3] = UInt8(a)
            }
        }
    }

    // MARK: Text

    private static var fontCache: [String: CTFont] = [:]

    /// A CSS font shorthand to a Core Text font: the first family of the list that is installed.
    private func ctFont() -> CTFont {
        if let f = Ctx2D.fontCache[s.font] { return f }
        var size = 10.0, weight = 400.0, italic = false
        var families: [String] = []
        // Everything up to and including the "NNpx" token is style; the rest is the family list.
        let tokens = s.font.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        var rest = ""
        for (i, t) in tokens.enumerated() {
            if t.hasSuffix("px"), let v = Double(t.dropLast(2)) { size = v; rest = tokens[(i + 1)...].joined(separator: " "); break }
            if t == "italic" || t == "oblique" { italic = true } else if t == "bold" { weight = 700 } else if let v = Double(t) { weight = v }
        }
        families = rest.split(separator: ",").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"'")) }
        let generic = ["serif": "Times New Roman", "sans-serif": "Helvetica", "monospace": "Menlo", "ui-monospace": "SF Mono",
                       "cursive": "Apple Chancery", "system-ui": "Helvetica Neue"]
        var font: CTFont?
        for fam in families {
            let name = generic[fam] ?? fam
            var traits: [CFString: Any] = [kCTFontWeightTrait: weight >= 800 ? 0.56 : weight >= 700 ? 0.4 : weight >= 600 ? 0.3 : weight >= 500 ? 0.23 : weight <= 300 ? -0.4 : 0.0]
            if italic { traits[kCTFontSymbolicTrait] = CTFontSymbolicTraits.traitItalic.rawValue }
            let desc = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: name, kCTFontTraitsAttribute: traits] as CFDictionary)
            let f = CTFontCreateWithFontDescriptor(desc, size, nil)
            let got = CTFontCopyFamilyName(f) as String
            if got.caseInsensitiveCompare(name) == .orderedSame { font = f; break }
        }
        let f = font ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        Ctx2D.fontCache[s.font] = f
        return f
    }

    private func line(_ text: String, _ colour: CGColor?, strokeWidth: Double? = nil) -> CTLine {
        var attrs: [NSAttributedString.Key: Any] = [.font: ctFont()]
        if let colour { attrs[.foregroundColor] = colour }
        if s.letterSpacing != 0 { attrs[.kern] = s.letterSpacing }
        if let strokeWidth, let colour {
            // Core Text's stroke width is a percentage of the font size.
            attrs[.strokeWidth] = strokeWidth / Double(CTFontGetSize(ctFont())) * 100
            attrs[.strokeColor] = colour
        }
        attrs[kCTForegroundColorFromContextAttributeName as NSAttributedString.Key] = false
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
    }

    func measureText(_ text: String) -> (width: Double, ascent: Double, descent: Double) {
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let w = CTLineGetTypographicBounds(line(text, nil), &ascent, &descent, &leading)
        // The trailing letter space is not part of the measure, as on the web... which does count it: keep it.
        return (w, ascent, descent)
    }

    private func drawText(_ text: String, _ x: Double, _ y: Double, _ colour: RGBA, strokeWidth: Double?) {
        let l = line(text, colour.cg, strokeWidth: strokeWidth)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let w = CTLineGetTypographicBounds(l, &ascent, &descent, &leading)
        var ox = 0.0
        switch s.textAlign {
        case .left: ox = 0
        case .center: ox = -w / 2
        case .right: ox = -w
        }
        var oy = 0.0 // how far below `y` the baseline sits (canvas y, down)
        switch s.textBaseline {
        case .alphabetic: oy = 0
        case .middle: oy = (ascent - descent) / 2
        case .top, .hanging: oy = ascent
        case .bottom: oy = -descent
        }
        painting(nil) {
            cg.translateBy(x: x + ox, y: y + oy)
            cg.scaleBy(x: 1, y: -1)
            cg.textMatrix = .identity
            cg.textPosition = .zero
            CTLineDraw(l, cg)
        }
    }

    func fillText(_ text: String, _ x: Double, _ y: Double) {
        drawText(text, x, y, solid(s.fillStyle) ?? RGBA(0, 0, 0), strokeWidth: nil)
    }

    func strokeText(_ text: String, _ x: Double, _ y: Double) {
        drawText(text, x, y, solid(s.strokeStyle) ?? RGBA(0, 0, 0), strokeWidth: s.lineWidth)
    }
}
