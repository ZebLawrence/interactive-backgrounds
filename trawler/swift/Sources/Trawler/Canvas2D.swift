import AppKit
import CoreGraphics
import CoreText
import Foundation
import Metal

// The browser's Canvas 2D context, as far as the web version uses it, over a Core Graphics bitmap:
// the instrument faces, the labels and the screens are drawn by the same calls in the same order,
// so they port line for line. Origin top-left, y down, pixels; colours and fonts as CSS strings.

/// A CSS colour string ("#rgb", "#rrggbb", "#rrggbbaa", "rgb(r, g, b)", "rgba(r, g, b, a)").
func cssColor(_ s: String) -> RGBA {
    let t = s.trimmingCharacters(in: .whitespaces).lowercased()
    if t.hasPrefix("#") {
        let h = String(t.dropFirst())
        func hex(_ str: Substring) -> Double { Double(Int(str, radix: 16) ?? 0) }
        switch h.count {
        case 3, 4:
            let c = Array(h).map { Double(Int(String($0), radix: 16) ?? 0) * 17 / 255 }
            return RGBA(c[0], c[1], c[2], c.count > 3 ? c[3] : 1)
        case 6, 8:
            let i = h.startIndex
            func part(_ n: Int) -> Double { hex(h[h.index(i, offsetBy: n * 2)..<h.index(i, offsetBy: n * 2 + 2)]) / 255 }
            return RGBA(part(0), part(1), part(2), h.count == 8 ? part(3) : 1)
        default:
            return RGBA(0, 0, 0)
        }
    }
    if t.hasPrefix("rgb"), let open = t.firstIndex(of: "("), let close = t.lastIndex(of: ")") {
        let parts = t[t.index(after: open)..<close].split(whereSeparator: { $0 == "," || $0 == " " || $0 == "/" }).map { Double($0) ?? 0 }
        if parts.count >= 3 { return RGBA(parts[0] / 255, parts[1] / 255, parts[2] / 255, parts.count > 3 ? parts[3] : 1) }
    }
    switch t {
    case "white": return RGBA(1, 1, 1)
    case "black": return RGBA(0, 0, 0)
    case "red": return RGBA(1, 0, 0)
    case "transparent": return RGBA(0, 0, 0, 0)
    default: return RGBA(0, 0, 0)
    }
}

/// `createLinearGradient` / `createRadialGradient`.
final class CanvasGradient {
    enum Kind {
        case linear(CGPoint, CGPoint)
        case radial(CGPoint, CGFloat, CGPoint, CGFloat)
    }

    let kind: Kind
    private(set) var stops: [(Double, RGBA)] = []

    init(_ kind: Kind) { self.kind = kind }

    func addColorStop(_ offset: Double, _ color: String) { stops.append((offset, cssColor(color))) }
    func addColorStop(_ offset: Double, _ color: RGBA) { stops.append((offset, color)) }

    fileprivate var cg: CGGradient? {
        let sorted = stops.sorted { $0.0 < $1.0 }
        return CGGradient(colorsSpace: Canvas.srgb, colors: sorted.map { $0.1.cg } as CFArray, locations: sorted.map { CGFloat($0.0) })
    }
}

/// A fill or stroke style: a colour or a gradient.
enum CanvasStyle {
    case color(RGBA)
    case gradient(CanvasGradient)
}

/// `CanvasRenderingContext2D`.
final class Context2D {
    let canvas: Canvas
    var width: Int { canvas.width }
    var height: Int { canvas.height }
    private var cg: CGContext { canvas.ctx }

    private struct State {
        var fill = CanvasStyle.color(RGBA(0, 0, 0))
        var stroke = CanvasStyle.color(RGBA(0, 0, 0))
        var font = "10px sans-serif"
        var textAlign = "start"
        var textBaseline = "alphabetic"
        var globalAlpha = 1.0
        var lineWidth = 1.0
    }

    private var state = State()
    private var stack: [State] = []
    private var fontCache: [String: CTFont] = [:]

    init(_ canvas: Canvas) { self.canvas = canvas }

    convenience init(_ w: Int, _ h: Int) { self.init(Canvas(w, h)) }

    // MARK: Styles

    /// `ctx.fillStyle = '#123456'`.
    var fillStyle: String {
        get { "" }
        set { state.fill = .color(cssColor(newValue)) }
    }

    var strokeStyle: String {
        get { "" }
        set { state.stroke = .color(cssColor(newValue)) }
    }

    func setFill(_ c: RGBA) { state.fill = .color(c) }
    func setFill(_ g: CanvasGradient) { state.fill = .gradient(g) }
    func setStroke(_ c: RGBA) { state.stroke = .color(c) }
    func setStroke(_ g: CanvasGradient) { state.stroke = .gradient(g) }

    var globalAlpha: Double {
        get { state.globalAlpha }
        set { state.globalAlpha = newValue; cg.setAlpha(newValue) }
    }

    var lineWidth: Double {
        get { state.lineWidth }
        set { state.lineWidth = newValue; cg.setLineWidth(newValue) }
    }

    /// "butt", "round" or "square".
    var lineCap: String {
        get { "" }
        set { cg.setLineCap(newValue == "round" ? .round : newValue == "square" ? .square : .butt) }
    }

    /// "miter", "round" or "bevel".
    var lineJoin: String {
        get { "" }
        set { cg.setLineJoin(newValue == "round" ? .round : newValue == "bevel" ? .bevel : .miter) }
    }

    /// A CSS font shorthand: "700 24px "Helvetica Neue", Helvetica, Arial, sans-serif".
    var font: String {
        get { state.font }
        set { state.font = newValue }
    }

    /// "left", "right", "center", "start" or "end".
    var textAlign: String {
        get { state.textAlign }
        set { state.textAlign = newValue }
    }

    /// "alphabetic", "top", "middle", "bottom" or "hanging".
    var textBaseline: String {
        get { state.textBaseline }
        set { state.textBaseline = newValue }
    }

    func createLinearGradient(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) -> CanvasGradient {
        CanvasGradient(.linear(CGPoint(x: x0, y: y0), CGPoint(x: x1, y: y1)))
    }

    func createRadialGradient(_ x0: Double, _ y0: Double, _ r0: Double, _ x1: Double, _ y1: Double, _ r1: Double) -> CanvasGradient {
        CanvasGradient(.radial(CGPoint(x: x0, y: y0), r0, CGPoint(x: x1, y: y1), r1))
    }

    // MARK: State and transform

    func save() {
        stack.append(state)
        cg.saveGState()
    }

    func restore() {
        guard let s = stack.popLast() else { return }
        state = s
        cg.restoreGState()
    }

    func translate(_ x: Double, _ y: Double) { cg.translateBy(x: x, y: y) }
    func rotate(_ a: Double) { cg.rotate(by: a) }
    func scale(_ x: Double, _ y: Double) { cg.scaleBy(x: x, y: y) }

    // MARK: Paths

    func beginPath() { cg.beginPath() }
    func closePath() { cg.closePath() }
    func moveTo(_ x: Double, _ y: Double) { cg.move(to: CGPoint(x: x, y: y)) }
    func lineTo(_ x: Double, _ y: Double) { cg.addLine(to: CGPoint(x: x, y: y)) }
    func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) { cg.addRect(CGRect(x: x, y: y, width: w, height: h)) }

    func quadraticCurveTo(_ cx: Double, _ cy: Double, _ x: Double, _ y: Double) {
        cg.addQuadCurve(to: CGPoint(x: x, y: y), control: CGPoint(x: cx, y: cy))
    }

    func bezierCurveTo(_ c1x: Double, _ c1y: Double, _ c2x: Double, _ c2y: Double, _ x: Double, _ y: Double) {
        cg.addCurve(to: CGPoint(x: x, y: y), control1: CGPoint(x: c1x, y: c1y), control2: CGPoint(x: c2x, y: c2y))
    }

    /// `arc(x, y, r, start, end, anticlockwise)`: angles as the canvas has them (clockwise on screen
    /// from +x, y down). The context is flipped, so Core Graphics' own sense is reversed.
    func arc(_ x: Double, _ y: Double, _ r: Double, _ start: Double, _ end: Double, _ anticlockwise: Bool = false) {
        var e = end
        // A full circle asked for as 0...2 pi must not collapse to nothing.
        if !anticlockwise && e - start >= 2 * Double.pi { e = start + 2 * Double.pi - 1e-9 }
        if anticlockwise && start - e >= 2 * Double.pi { e = start - 2 * Double.pi + 1e-9 }
        // In the flipped context "clockwise: false" traces what the screen sees as clockwise.
        cg.addArc(center: CGPoint(x: x, y: y), radius: r, startAngle: start, endAngle: e, clockwise: anticlockwise)
    }

    func ellipse(_ x: Double, _ y: Double, _ rx: Double, _ ry: Double, _ rotation: Double, _ start: Double, _ end: Double) {
        let t = CGAffineTransform(translationX: x, y: y).rotated(by: rotation).scaledBy(x: rx, y: ry)
        let p = CGMutablePath()
        p.addArc(center: .zero, radius: 1, startAngle: start, endAngle: end - (end - start >= 2 * Double.pi ? 1e-9 : 0), clockwise: false, transform: t)
        cg.addPath(p)
    }

    func clip() { cg.clip() }

    func fill() {
        switch state.fill {
        case let .color(c):
            cg.setFillColor(c.cg)
            cg.fillPath()
        case let .gradient(g):
            guard let path = cg.path else { return }
            cg.beginPath()
            cg.saveGState()
            cg.addPath(path)
            cg.clip()
            draw(g)
            cg.restoreGState()
        }
    }

    func stroke() {
        switch state.stroke {
        case let .color(c):
            cg.setStrokeColor(c.cg)
            cg.strokePath()
        case let .gradient(g):
            guard let path = cg.path else { return }
            cg.beginPath()
            cg.saveGState()
            cg.addPath(path)
            cg.replacePathWithStrokedPath()
            cg.clip()
            draw(g)
            cg.restoreGState()
        }
    }

    private func draw(_ g: CanvasGradient) {
        guard let gradient = g.cg else { return }
        let options: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        switch g.kind {
        case let .linear(a, b):
            cg.drawLinearGradient(gradient, start: a, end: b, options: options)
        case let .radial(c0, r0, c1, r1):
            cg.drawRadialGradient(gradient, startCenter: c0, startRadius: r0, endCenter: c1, endRadius: r1, options: options)
        }
    }

    // MARK: Rectangles

    func fillRect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) {
        let r = CGRect(x: x, y: y, width: w, height: h)
        switch state.fill {
        case let .color(c):
            cg.setFillColor(c.cg)
            cg.fill(r)
        case let .gradient(g):
            cg.saveGState()
            cg.clip(to: r)
            draw(g)
            cg.restoreGState()
        }
    }

    func strokeRect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) {
        cg.beginPath()
        cg.addRect(CGRect(x: x, y: y, width: w, height: h))
        stroke()
    }

    func clearRect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) {
        cg.clear(CGRect(x: x, y: y, width: w, height: h))
    }

    // MARK: Text

    /// The font a CSS shorthand names: weight, size in px, and the first family this Mac has.
    private func ctFont() -> CTFont {
        if let f = fontCache[state.font] { return f }
        var weight = 400.0, size = 10.0, italic = false
        var families = "sans-serif"
        let s = state.font
        if let px = s.range(of: "px") {
            let head = s[s.startIndex..<px.lowerBound].split(separator: " ")
            for (i, token) in head.enumerated() {
                if i == head.count - 1 { size = Double(token) ?? size }
                else if token == "bold" { weight = 700 }
                else if token == "italic" { italic = true }
                else if let w = Double(token) { weight = w }
            }
            families = String(s[px.upperBound...])
        }
        var font: CTFont?
        for raw in families.split(separator: ",") {
            let name = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            var base: NSFont?
            switch name.lowercased() {
            case "sans-serif": base = NSFont(name: "Helvetica Neue", size: size)
            case "monospace", "ui-monospace": base = NSFont(name: "Menlo", size: size)
            case "serif": base = NSFont(name: "Times New Roman", size: size)
            default: base = NSFontManager.shared.availableFontFamilies.contains(name) ? NSFont(name: name, size: size) ?? NSFontManager.shared.font(withFamily: name, traits: [], weight: 5, size: size) : nil
            }
            guard let base else { continue }
            // The browser's weight (100...900) on NSFontManager's scale (0...15: 5 regular, 9 bold).
            let w = weight >= 800 ? 11 : weight >= 700 ? 9 : weight >= 600 ? 8 : weight >= 500 ? 6 : weight >= 400 ? 5 : 3
            let family = base.familyName ?? name
            let traits: NSFontTraitMask = italic ? .italicFontMask : []
            let picked = NSFontManager.shared.font(withFamily: family, traits: traits, weight: w, size: size) ?? base
            font = picked as CTFont
            break
        }
        let f = font ?? CTFontCreateWithName("Helvetica Neue" as CFString, size, nil)
        fontCache[state.font] = f
        return f
    }

    private func line(_ text: String, _ color: RGBA) -> CTLine {
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): ctFont(),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cg,
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
    }

    /// `measureText(text).width`.
    func measureText(_ text: String) -> Double {
        Double(CTLineGetTypographicBounds(line(text, RGBA(0, 0, 0)), nil, nil, nil))
    }

    func fillText(_ text: String, _ x: Double, _ y: Double) {
        let color: RGBA
        if case let .color(c) = state.fill { color = c } else { color = RGBA(1, 1, 1) }
        let l = line(text, color)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let w = Double(CTLineGetTypographicBounds(l, &ascent, &descent, &leading))
        var px = x
        switch state.textAlign {
        case "center": px -= w / 2
        case "right", "end": px -= w
        default: break
        }
        // Baselines as browsers place them: "middle" is the middle of the em box.
        var py = y
        switch state.textBaseline {
        case "top", "hanging": py += Double(ascent)
        case "middle": py += Double(ascent - descent) / 2
        case "bottom", "ideographic": py -= Double(descent)
        default: break
        }
        cg.saveGState()
        // The context is flipped (y down), so text is drawn through a matrix that flips it back.
        cg.translateBy(x: px, y: py)
        cg.scaleBy(x: 1, y: -1)
        cg.textPosition = .zero
        CTLineDraw(l, cg)
        cg.restoreGState()
    }
}

extension Canvas {
    /// The web version's `Art.image(w, h, draw)`: a canvas drawn once by `draw(ctx, w, h)`.
    static func image(_ w: Int, _ h: Int, _ draw: (Context2D, Double, Double) -> Void) -> Canvas {
        let c = Canvas(w, h)
        draw(Context2D(c), Double(w), Double(h))
        return c
    }
}

extension Art {
    /// `Art.image`.
    static func image(_ w: Int, _ h: Int, _ draw: (Context2D, Double, Double) -> Void) -> Canvas { Canvas.image(w, h, draw) }

    /// `Art.texture(canvas, { repeat, srgb })`: the canvas as a mipmapped texture (sample it at
    /// `tv(uv)`; a `Material` does that itself unless `flipY` is off).
    static func texture(_ canvas: Canvas, srgb: Bool = true) -> MTLTexture { GPU.shared.texture(canvas, srgb: srgb) }
}
