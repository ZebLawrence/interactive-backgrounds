import Foundation
import Metal
import simd

// Diorama — what goes on inside the computer when nobody is doing anything to it (pclife.js).
//
// Always there:
//   Dust         motes drifting on the fans' air from the front intake to the rear, lit by whichever lamps
//                they pass. They hang at every depth of the chamber, which is what a moving head reads best.
//   The display  the motherboard's two-digit debug display, showing the processor's temperature.
//   The light    the drive-activity light, flickering as a drive's does.
//
// Now and then (each on its own random timer; trigger() starts one by name):
//   crawl        a black widow comes out of the lower cable grommet, walks about the tray, and goes back in
//   descend      she lets herself down on a thread just behind the glass, hangs there, and climbs back up
//   eyes         something in the grommet opens its eyes and watches the viewer's head
//   sag          the power sags: the lights stutter and go out, the fans coast down, and it all comes back
//   code         the debug display stops showing a temperature and says something else
//   morse        the drive light stops flickering and starts spelling
//
// The head is the cursor here, so the three verbs are the head's: move fast and the spider freezes and the
// eyes shut; lean in close and the eyes will not open; click (a knock on the glass) and whatever is out bolts.
//
// Everything is in the chamber's design metres, under the skin's scaled root.

private let MM: Float = 0.001
private func smooth(_ v: Float) -> Float { let x = clamp(v, 0, 1); return x * x * (3 - 2 * x) }
/// JavaScript's Math.round (halves go up).
private func jsRound(_ x: Float) -> Float { (x + 0.5).rounded(.down) }

// ---------------------------------------------------------------------------------------------------------
// Dust
// ---------------------------------------------------------------------------------------------------------

extension Shaders {
    // Every rate is a whole number of cycles an hour, so the hourly wrap of `time` cannot be seen.
    static let pc = """

    struct PCDustU {
        float4x4 model;
        float4 box;             // xyz = the chamber, w = a mote's width, world metres
        float4 misc;            // x = seconds, wrapped hourly; y = eps, which softens the inverse square near a lamp
        float4 lampPos[4];      // world
        float4 lampCol[4];      // colour x candela
        float4 ambient;
    };

    struct PCDustOut { float4 position [[position]]; float2 q; float3 light; };

    /// `inst`: (seed, rate) per mote. The quad is two triangles made from the vertex number.
    vertex PCDustOut pcDustVertex(uint vid [[vertex_id]], uint iid [[instance_id]], device const float4* inst [[buffer(0)]],
                                  constant PassU& F [[buffer(1)]], constant PCDustU& U [[buffer(2)]]) {
        const float2 corners[6] = { float2(-0.5, -0.5), float2(0.5, -0.5), float2(0.5, 0.5), float2(-0.5, -0.5), float2(0.5, 0.5), float2(-0.5, 0.5) };
        float2 position = corners[vid];
        float4 seed = inst[iid * 2], rate = inst[iid * 2 + 1];
        float ph = U.misc.x / 3600.0;
        float3 p = seed.xyz;
        p.x = fract(p.x - ph * rate.x); // front intake to rear exhaust
        p.y = fract(p.y + ph * rate.y); // and slowly up, toward the top fans
        float3 w = float3(sin(6.2831853 * (ph * rate.z + seed.w)), sin(6.2831853 * (ph * rate.w + seed.w * 3.7)), cos(6.2831853 * (ph * rate.w + seed.w * 1.3)));
        float edge = sstep(0.0, 0.07, p.x) * sstep(1.0, 0.93, p.x) * sstep(0.0, 0.07, p.y) * sstep(1.0, 0.93, p.y);
        float4 world = U.model * float4(p * U.box.xyz + w * 0.007, 1.0);
        float3 light = U.ambient.rgb;
        for (int i = 0; i < 4; i++) { float3 d = U.lampPos[i].xyz - world.xyz; light += U.lampCol[i].rgb / (dot(d, d) + U.misc.y); }
        // The web moves the corner in view space; the view here is a rigid one, so its rows are the eye's
        // right and up in the world, and the same move is made there.
        float2 off = position * U.box.w * (0.5 + seed.w);
        float3 right = float3(F.view[0][0], F.view[1][0], F.view[2][0]), up = float3(F.view[0][1], F.view[1][1], F.view[2][1]);
        world.xyz += right * off.x + up * off.y;
        PCDustOut o;
        o.position = F.viewProj * world;
        o.q = position * 2.0;
        o.light = light * edge * (0.4 + 0.6 * fract(seed.w * 7.3));
        return o;
    }

    fragment float4 pcDustFragment(PCDustOut in [[stage_in]]) {
        float a = sstep(1.0, 0.15, length(in.q));
        return float4(in.light * a, 1.0);
    }

    """
}

/// The motes: instanced quads with a shader of their own, added to what is there (no depth written).
final class PCDust {
    private struct U {
        var model = matrix_identity_float4x4
        var box = V4.zero
        var misc = V4.zero
        var lampPos = (V4.zero, V4.zero, V4.zero, V4.zero)
        var lampCol = (V4.zero, V4.zero, V4.zero, V4.zero)
        var ambient = V4.zero
    }

    let mesh = Node("dust")
    var time: Float = 0
    var lampPos = [V3](repeating: .zero, count: 4)
    var lampCol = [V3](repeating: .zero, count: 4)
    var ambient = V3.zero
    private let box: V3, size: Float, eps: Float
    private let instances: MTLBuffer
    private let count: Int

    init(_ L: PCLayout, _ count: Int, _ s: Float) {
        var data: [V4] = []
        data.reserveCapacity(count * 2)
        for _ in 0..<count {
            let seed = V4(Float(Rand.unit()), Float(Rand.unit()), Float(Rand.unit()), Float(Rand.unit()))
            let rate = V4(jsRound(rnd(18, 70)), jsRound(rnd(-6, 26)), jsRound(rnd(240, 800)), jsRound(rnd(240, 800)))
            data.append(seed); data.append(rate)
        }
        instances = GPU.shared.buffer(data)
        self.count = count
        box = V3(L.w, L.h, L.d); size = 0.00078 * s; eps = (0.035 * s) * (0.035 * s)
        mesh.draw = { [unowned self] ctx, model in self.draw(ctx, model) }
    }

    private func draw(_ ctx: DrawContext, _ model: simd_float4x4) {
        var u = U()
        u.model = model
        u.box = V4(box, size)
        u.misc = V4(time, eps, 0, 0)
        u.lampPos = (V4(lampPos[0], 0), V4(lampPos[1], 0), V4(lampPos[2], 0), V4(lampPos[3], 0))
        u.lampCol = (V4(lampCol[0], 0), V4(lampCol[1], 0), V4(lampCol[2], 0), V4(lampCol[3], 0))
        u.ambient = V4(ambient, 0)
        ctx.use("pcDustVertex", "pcDustFragment", blend: .additive, depthWrite: false)
        let e = ctx.encoder
        e.setVertexBuffer(instances, offset: 0, index: 0)
        e.setVertexBytes(&u, length: MemoryLayout<U>.stride, index: 2)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
    }
}

// ---------------------------------------------------------------------------------------------------------
// The spider
// ---------------------------------------------------------------------------------------------------------

// A female black widow, near enough: a globe of an abdomen about 8 mm across, a small head end, long thin
// legs with the first and last pairs the longest, and the red hourglass underneath, which is the side she
// shows when she hangs. Per side, front to back: where the leg joins, the angle it rests at from straight
// ahead, how far out the foot rests, and the two segments' lengths.
private let LEGS: [(hy: Float, ang: Float, reach: Float, a: Float, b: Float)] = [
    (1.4, 28, 15, 9, 11),
    (0.5, 64, 11.5, 7, 8.5),
    (-0.4, 110, 10.5, 6.5, 8),
    (-1.3, 152, 15, 9, 11),
]
private let CLEAR = 3.2 * MM    // how high she carries her body
private let STRIDE = 9 * MM
private let SINK = 15 * MM      // how far under the surface she is while still inside the grommet
private let UP = V3(0, 1, 0)

/// three.js's `Quaternion.setFromUnitVectors`.
private func quatFromUnitVectors(_ from: V3, _ to: V3) -> simd_quatf {
    var r = from.dot(to) + 1
    var v: V3
    if r < Float.ulpOfOne {
        r = 0
        v = abs(from.x) > abs(from.z) ? V3(-from.y, from.x, 0) : V3(0, -from.z, from.y)
    } else {
        v = from.cross(to)
    }
    return simd_normalize(simd_quatf(ix: v.x, iy: v.y, iz: v.z, r: r))
}

private final class PCSpider {
    final class Leg {
        let index: Int, side: Float, a: Float, b: Float, group: Int
        let hip: V3, rest: V2
        var foot = V3.zero
        var lift: Float = 0
        var swing: (t: Float, x: Float, y: Float, dur: Float)?
        let femur: Node, tibia: Node
        init(index: Int, side: Float, a: Float, b: Float, group: Int, hip: V3, rest: V2, femur: Node, tibia: Node) {
            self.index = index; self.side = side; self.a = a; self.b = b; self.group = group; self.hip = hip; self.rest = rest
            self.femur = femur; self.tibia = tibia
        }
    }

    let group = Group()
    private(set) var legs: [Leg] = []
    var u: Float = 0, v: Float = 0, theta: Float = 0, sink: Float = 0, tuck: Float = 1, base: Float = 0, travel: Float = 0

    init(_ skin: Material, _ mark: Material) {
        group.visible = false
        let ball = Geometry.sphere(radius: 1, widthSegments: 24, heightSegments: 16).upload()
        func part(_ geo: GPUMesh, _ mat: Material, _ sx: Float, _ sy: Float, _ sz: Float, _ x: Float, _ y: Float, _ z: Float) {
            let m = Node(mesh: geo, material: mat)
            m.scale = V3(sx, sy, sz); m.position = V3(x, y, z)
            group.add(m)
        }
        part(ball, skin, 1.9 * MM, 2.4 * MM, 1.4 * MM, 0, 0, CLEAR)
        part(ball, skin, 3.6 * MM, 4.3 * MM, 3.6 * MM, 0, -5.8 * MM, CLEAR + 1 * MM)
        let outline: [(Float, Float)] = [(-0.8, 1.15), (0.8, 1.15), (0.16, 0), (0.8, -1.15), (-0.8, -1.15), (-0.16, 0)]
        let glass = Shape2(points: outline.map { V2($0.0 * MM, $0.1 * MM) })
        part(Geometry.shape(glass).rotatedX(.pi).upload(), mark, 1, 1, 1, 0, -5.8 * MM, CLEAR + 1 * MM - 3.63 * MM)
        let femur = Geometry.cylinder(top: 0.2 * MM, bottom: 0.3 * MM, height: 1, radialSegments: 6).translated(V3(0, 0.5, 0)).upload()
        let tibia = Geometry.cylinder(top: 0.07 * MM, bottom: 0.2 * MM, height: 1, radialSegments: 6).translated(V3(0, 0.5, 0)).upload()
        for side: Float in [-1, 1] {
            for (i, l) in LEGS.enumerated() {
                let a = l.ang * .pi / 180
                let leg = Leg(index: i, side: side, a: l.a * MM, b: l.b * MM, group: (i + (side > 0 ? 1 : 0)) % 2,
                              hip: V3(side * 1.5 * MM, l.hy * MM, CLEAR),
                              rest: V2(side * sin(a) * l.reach * MM, cos(a) * l.reach * MM),
                              femur: Node(mesh: femur, material: skin), tibia: Node(mesh: tibia, material: skin))
                group.add(leg.femur, leg.tibia)
                legs.append(leg)
            }
        }
    }

    /// One leg from its hip to a foot, both in the body's frame: two bones, the knee uppermost.
    func placeLeg(_ leg: Leg, _ f: V3) {
        let h = leg.hip, dx = f.x - h.x, dy = f.y - h.y, dz = f.z - h.z
        var dh = hypot(dx, dy)
        if dh == 0 { dh = 1e-6 }
        let d = clamp(hypot(dh, dz), abs(leg.a - leg.b) + 1e-5, leg.a + leg.b - 1e-5)
        let lift = atan2(dz, dh) + acos(clamp((leg.a * leg.a + d * d - leg.b * leg.b) / (2 * leg.a * d), -1, 1))
        let c = cos(lift) * leg.a / dh
        let knee = V3(h.x + dx * c, h.y + dy * c, h.z + sin(lift) * leg.a)
        leg.femur.position = h
        leg.femur.quaternion = quatFromUnitVectors(UP, simd_normalize(knee - h))
        leg.femur.scale = V3(1, leg.a, 1)
        let dir = f - knee
        var len = dir.length
        if len == 0 { len = 1e-6 }
        leg.tibia.position = knee
        leg.tibia.quaternion = quatFromUnitVectors(UP, dir / len)
        leg.tibia.scale = V3(1, len, 1)
    }

    /// Where a leg's foot wants to be on the surface, `lead` ahead of its resting place.
    func restPoint(_ leg: Leg, _ lead: Float) -> V2 {
        let c = cos(theta), s = sin(theta), rx = leg.rest.x * tuck, ry = leg.rest.y * tuck + lead
        return V2(u + rx * s + ry * c, v - rx * c + ry * s)
    }

    /// Stand her at (u, v) on the surface, facing theta, every foot at rest.
    func plant(_ u: Float, _ v: Float, _ theta: Float, _ height: (Float, Float) -> Float) {
        self.u = u; self.v = v; self.theta = theta; travel = 0
        for leg in legs { let r = restPoint(leg, 0); leg.foot = V3(r.x, r.y, 0); leg.swing = nil; leg.lift = 0 }
        base = height(u, v)
        group.visible = true
    }

    func turnToward(_ u: Float, _ v: Float, _ dt: Float, _ rate: Float = 5) -> Float {
        var d = atan2(v - self.v, u - self.u) - theta
        d = atan2(sin(d), cos(d))
        theta += clamp(d, -rate * dt, rate * dt)
        return abs(d)
    }

    /// Walk forward at `speed` for dt. Feet stay where they are planted until they are left behind; then they step, four at a time.
    func walk(_ dt: Float, _ speed: Float, _ height: (Float, Float) -> Float) {
        let c = cos(theta), s = sin(theta)
        u += c * speed * dt; v += s * speed * dt; travel += speed * dt
        let turn = Int((travel / (STRIDE / 2)).rounded(.down)) % 2
        var sum: Float = 0
        for leg in legs {
            let r = restPoint(leg, speed > 0 ? STRIDE * 0.45 : 0)
            if var w = leg.swing {
                w.t += dt / w.dur
                let k = smooth(w.t)
                leg.foot.x = w.x + (r.x - w.x) * k; leg.foot.y = w.y + (r.y - w.y) * k
                leg.lift = sin(.pi * min(1, w.t)) * 2.5 * MM
                leg.swing = w
                if w.t >= 1 { leg.swing = nil; leg.lift = 0 }
            } else {
                let d = hypot(leg.foot.x - r.x, leg.foot.y - r.y)
                if (d > STRIDE * 0.8 && leg.group == turn) || d > STRIDE * 1.7 {
                    leg.swing = (0, leg.foot.x, leg.foot.y, clamp(STRIDE * 0.5 / max(speed, 0.01), 0.05, 0.18))
                }
            }
            let ground = height(leg.foot.x, leg.foot.y)
            leg.foot.z = ground + leg.lift - sink * SINK
            sum += ground
        }
        base += (sum / 8 - base) * min(1, dt * 12)
        let z = base - sink * SINK
        group.position = V3(u, v, z)
        group.rotation = V3(0, 0, theta - .pi / 2)
        for leg in legs {
            let dx = leg.foot.x - u, dy = leg.foot.y - v
            placeLeg(leg, V3(dx * s - dy * c, dx * c + dy * s, leg.foot.z - z))
        }
    }

    /// Hanging head-down at (x, y, z), her underside to the glass, turned by `twist` about the thread. `curl` 0..1 draws the legs in.
    func hang(_ x: Float, _ y: Float, _ z: Float, _ twist: Float, _ t: Float, _ curl: Float) {
        group.visible = true
        group.position = V3(x, y, z)
        group.rotation = V3(.pi, 0, 0)
        group.quaternion = simd_quatf(angle: twist, axis: UP) * group.quaternion
        for leg in legs {
            if leg.index == 3 { placeLeg(leg, V3(leg.side * 0.5 * MM, -11.5 * MM, CLEAR + 1 * MM)); continue } // the last pair hold the thread
            let k = (0.66 + 0.09 * sin(t * 1.1 + Float(leg.index) * 1.7 + leg.side)) * (1 - 0.4 * curl)
            placeLeg(leg, V3(leg.rest.x * k, leg.rest.y * k + 1 * MM, CLEAR - (1 + 3 * curl) * MM))
        }
    }

    /// Where the thread leaves her, in the parent's frame.
    func spinneret() -> V3 { group.quaternion.act(V3(0, -10.1 * MM, CLEAR + 1 * MM)) + group.position }
}

// ---------------------------------------------------------------------------------------------------------
// The debug display and the drive light
// ---------------------------------------------------------------------------------------------------------

// Seven segments, a to g, for every character the display is asked for.
private let SEG: [Character: String] = [
    "0": "abcdef", "1": "bc", "2": "abdeg", "3": "abcdg", "4": "bcfg", "5": "acdfg", "6": "acdefg", "7": "abc", "8": "abcdefg", "9": "abcdfg",
    "A": "abcefg", "b": "cdefg", "C": "adef", "d": "bcdeg", "E": "adefg", "F": "aefg", "H": "bcefg", "L": "def", "P": "abefg", "U": "bcdef",
    "r": "eg", "n": "ceg", "o": "cdeg", "-": "g", " ": "",
]

private final class PCDisplay {
    let canvas: Canvas
    let texture: Tex
    let material: Material
    private(set) var text: String?

    init(_ w: Float, _ h: Float) {
        canvas = Canvas(264, Int((264 * h / w + 0.5).rounded(.down)))
        texture = Tex(canvas, srgb: true)
        // Brighter than white where a segment is lit, so it glows as an LED does.
        material = Material.basic(color: V3(2.4, 2.4, 2.4), map: texture)
        show("  ")
    }

    func show(_ text: String) {
        if text == self.text { return }
        self.text = text
        let g = canvas.context2D, W = Double(canvas.width), H = Double(canvas.height)
        g.fillStyle = "#060303"; g.fillRect(0, 0, W, H)
        let dw = W * 0.3, dh = H * 0.7, t = dw * 0.17, y0 = (H - dh) / 2
        let chars = Array(text.padding(toLength: 2, withPad: " ", startingAt: 0)).prefix(2)
        for (i, ch) in chars.enumerated() {
            let x0 = W * (i > 0 ? 0.56 : 0.14), lit = SEG[ch] ?? ""
            g.save()
            g.transform(1, 0, -0.08, 1, x0 + dh * 0.04, y0) // the lean every seven-segment digit has
            func bar(_ id: Character, _ x: Double, _ y: Double, _ w: Double, _ h: Double) {
                g.fillStyle = lit.contains(id) ? "#ff2a1c" : "#1c0606"; g.beginPath(); g.roundRect(x, y, w, h, t * 0.45); g.fill()
            }
            let v = dh / 2 - t * 1.25
            bar("a", t, 0, dw - 2 * t, t); bar("g", t, dh / 2 - t / 2, dw - 2 * t, t); bar("d", t, dh - t, dw - 2 * t, t)
            bar("f", 0, t * 0.8, t, v); bar("b", dw - t, t * 0.8, t, v)
            bar("e", 0, dh / 2 + t * 0.45, t, v); bar("c", dw - t, dh / 2 + t * 0.45, t, v)
            g.restore()
        }
        texture.update(canvas, srgb: true)
    }
}

private let MORSE: [Character: String] = ["A": ".-", "D": "-..", "E": ".", "H": "....", "I": "..", "L": ".-..", "O": "---", "P": ".--.", "S": "...",
                                          "U": "..-", "Y": "-.--"]
/// A message as (on, seconds) steps: a dot is one unit, a dash three, with the standard gaps.
private func morse(_ message: String, _ unit: Float = 0.13) -> [(Bool, Float)] {
    var out: [(Bool, Float)] = [(false, unit * 10)]
    for word in message.split(separator: " ") {
        for ch in word {
            for mark in MORSE[ch] ?? "" { out.append((true, unit * (mark == "-" ? 3 : 1))); out.append((false, unit)) }
            out[out.count - 1].1 = unit * 3
        }
        out[out.count - 1].1 = unit * 7
    }
    out[out.count - 1].1 = unit * 12
    return out
}

// ---------------------------------------------------------------------------------------------------------
// All of it together
// ---------------------------------------------------------------------------------------------------------

// name: first appearance (s), then every (s)
private let EVENTS: [(name: String, first: (Float, Float), every: (Float, Float))] = [
    ("crawl", (25, 70), (100, 260)),
    ("eyes", (50, 120), (110, 280)),
    ("descend", (80, 170), (160, 420)),
    ("code", (40, 100), (130, 320)),
    ("morse", (30, 90), (100, 220)),
    ("sag", (130, 280), (260, 560)),
]
private let CREATURES = ["crawl", "eyes", "descend"]
private let CODES = [["HE", "LP"], ["HE", "LP"], ["dE", "Ad"], ["rU", "n "], ["bE", "EF"]]
private let MESSAGES = ["SOS", "I SEE YOU", "HELP"]
private let BOOT = ["15", "19", "2b", "34", "4F", "55", "62", "99", "A2", "b4", "AA"]

final class PCLife {
    /// The viewer: the eye in the chamber's design metres, its distance from the glass in metres, and how fast
    /// the head is moving, m/s.
    struct View { var eye: V3; var distance: Float; var speed: Float }

    private final class Crawl {
        var pts: [(Float, Float)]
        var i = 0
        var pause: Float = 0, burst: Float, freeze: Float = 0
        var bolt = false
        init(pts: [(Float, Float)], burst: Float) { self.pts = pts; self.burst = burst }
    }

    private final class Descend {
        enum Phase { case down, hang, up }
        let x: Float, z: Float
        var y: Float
        let stop: Float
        var phase = Phase.down
        var pause: Float = 0, burst: Float, stay: Float, t: Float, curl: Float = 0, freeze: Float = 0
        var bolt = false
        init(x: Float, z: Float, y: Float, stop: Float, burst: Float, stay: Float, t: Float) {
            self.x = x; self.z = z; self.y = y; self.stop = stop; self.burst = burst; self.stay = stay; self.t = t
        }
    }

    private final class Eyes {
        var left: Float, blink: Float, shut: Float = 0.4
        init(left: Float, blink: Float) { self.left = left; self.blink = blink }
    }

    private enum Act { case crawl(Crawl), descend(Descend), eyes(Eyes) }

    private final class Sag {
        var t: Float = 0
        let eyes: Bool
        var hold: Float = 0, level: Float = 1
        init(eyes: Bool) { self.eyes = eyes }
    }

    private let root: Node, L: PCLayout, parts: PCParts
    private let dust: PCDust
    private let spider: PCSpider
    private let thread: Node
    private let hole: (x: Float, y: Float, mouth: Float)
    private let eyes = Group()
    private var eyeNodes: [Node] = []
    private var pupils: [Node] = []
    private let eyeGlow: Material
    private var open: Float = 0
    private let display: PCDisplay
    private let lamp: Material
    private var temp: Float = 41
    private var queue: [(String, Float)] = []
    private var showFor: Float = 0
    private var blink = (on: false, left: Float(1), queue: [(Bool, Float)](), busy: false)

    // What the skin reads back each frame.
    private(set) var power: Float = 1   // every light's level, 0..1
    private(set) var key: Float = 1     // the case strip's own stutter, on top of that
    private(set) var fan: Float = 1     // the fans' speed
    private(set) var rush = false       // set when the light has changed enough that the bounce should be remeasured at once
    private var sag: Sag?
    private var flicker = (left: Float(0), hold: Float(0), level: Float(1), next: Float(0))
    private var act: Act?
    private var due: [String: Float] = [:]
    private var cycle = 0

    /// `root` is the skin's scaled group, `L` the chamber, `parts` what pcBuildComputer returned, `std` the skin's
    /// material maker (so these are lit like everything else), `layer` the layer the light probes do not draw.
    init(root: Node, L: PCLayout, s: Float, parts: PCParts, std: (Material) -> Material, layer: Int, lowPower: Bool = false) {
        self.root = root; self.L = L; self.parts = parts
        @discardableResult func add(_ mesh: Node, _ on: Int? = nil) -> Node { mesh.setLayer(on ?? layer); root.add(mesh); return mesh }

        dust = PCDust(L, lowPower ? 250 : 520, s)
        add(dust.mesh)

        let chitin = std(Material(color: rgb(0x0a0909), roughness: 0.3))
        spider = PCSpider(chitin, std(Material(color: rgb(0xc2160f), roughness: 0.4)))
        spider.group.traverseAll { $0.setLayer(layer) }
        root.add(spider.group)
        let threadGeo = Geometry.cylinder(top: 0.05 * MM, bottom: 0.05 * MM, height: 1, radialSegments: 5).translated(V3(0, 0.5, 0))
        thread = add(Node(threadGeo, std(Material(color: rgb(0xd4d8dc), roughness: 0.25))))
        thread.visible = false

        // The hole things come out of: the lower grommet, which no cable uses.
        let (gx, gy) = parts.grommets[1]
        hole = (gx, gy, gy + 0.012)

        // Eyes: two discs with slit pupils, in the mouth of the grommet.
        let disc = Geometry.circle(radius: 1.15 * MM, segments: 24).upload(), slit = Geometry.plane(0.3 * MM, 1.9 * MM).upload()
        eyeGlow = Material.basic(color: V3(1.7, 0.95, 0.1))
        let dark = Material.basic(color: rgb(0x000000))
        for side: Float in [-1, 1] {
            let eye = Node(mesh: disc, material: eyeGlow), pupil = Node(mesh: slit, material: dark)
            eye.position.x = side * 3.3 * MM; pupil.position.z = 0.02 * MM
            eye.add(pupil); eyes.add(eye); eyeNodes.append(eye); pupils.append(pupil)
        }
        eyes.position = V3(gx, gy + 0.02, 0.0041)
        eyes.traverseAll { $0.setLayer(layer) }
        eyes.visible = false
        root.add(eyes)

        // The debug display and the drive light.
        display = PCDisplay(parts.display.w, parts.display.h)
        add(Node(Geometry.plane(parts.display.w, parts.display.h), display.material)).position = parts.display.pos
        lamp = Material.basic(color: rgb(0x000000))
        add(Node(Geometry.box(0.0018, 0.0009, 0.0008), lamp)).position = parts.activity

        flicker.next = rnd(15, 40)
        for e in EVENTS { due[e.name] = rnd(e.first.0, e.first.1) }
    }

    /// The height of the tray, and of what lies on it, under a point.
    private func height(_ x: Float, _ y: Float) -> Float {
        for d in parts.ssds where abs(x - d.x) < d.w / 2 && abs(y - d.y) < d.h / 2 { return d.top }
        for (hx, hy) in parts.grommets where abs(x - hx) < 0.012 && abs(y - hy) < 0.039 { return 0.0037 }
        return 0
    }

    // MARK: - Starting things

    /// Starts an event by name, or the next one in turn; returns the name of what started, or nil if it could not.
    @discardableResult func trigger(_ name: String?) -> String? {
        let names = EVENTS.map(\.name)
        var chosen = name
        if chosen == nil { chosen = names[cycle % names.count]; cycle += 1 }
        guard let name = chosen, let event = EVENTS.first(where: { $0.name == name }) else { return nil }
        if CREATURES.contains(name) {
            endAct()
            if name == "eyes" { eyesOpen() } else if name == "crawl" { crawl() } else { descend() }
        } else if name == "sag" {
            sag = Sag(eyes: act == nil && Rand.unit() < 0.4)
        } else if name == "code" {
            let words = pick(CODES)
            queue = [("  ", 0.5)]
            for _ in 0..<2 { queue += [(words[0], 0.9), (words[1], 0.9), ("  ", 0.35)] }
            showFor = 0
        } else if name == "morse" {
            blink.queue = morse(pick(MESSAGES))
        }
        due[name] = rnd(event.every.0, event.every.1)
        return name
    }

    private func crawl() {
        let (x, y, mouth) = hole, sp = spider
        sp.sink = 1; sp.tuck = 0.45
        sp.plant(x, mouth, .pi / 2, height)
        var pts: [(Float, Float)] = [(x, y + 0.05)]
        var i = Int(jsRound(rnd(2, 4)))
        while i > 0 { pts.append((x + rnd(-0.014, 0.02), y + rnd(0.052, 0.086))); i -= 1 }
        // She is black and so is the tray: a walk over a drive's pale label is where she shows best.
        if !parts.ssds.isEmpty {
            let drive = pick(parts.ssds)
            pts.append((x + 0.024, y + 0.082))
            pts.append((drive.x - rnd(0.004, 0.02), drive.y + rnd(-0.01, 0.03)))
            pts.append((x + 0.024, y + rnd(0.06, 0.082)))
        }
        pts.append((x, y + 0.05)); pts.append((x, mouth))
        act = .crawl(Crawl(pts: pts, burst: rnd(0.6, 1.4)))
    }

    private func descend() {
        // In front of something bright, or she is a black thing in the dark: the memory's light bars, mostly.
        let x: Float
        if let drive = parts.ssds.first, Rand.unit() < 0.3 { x = drive.x + rnd(-0.02, 0.02) } else { x = parts.lampRam.x + rnd(-0.016, 0.022) }
        let stop = rnd(0.15, 0.215), burst = rnd(0.6, 1.4), stay = rnd(8, 14), t = rnd(0, 20)
        act = .descend(Descend(x: x, z: L.d - 0.025, y: L.h + 0.02, stop: stop, burst: burst, stay: stay, t: t))
    }

    private func eyesOpen(_ seconds: Float? = nil) {
        let left = seconds ?? rnd(14, 26)
        act = .eyes(Eyes(left: left, blink: rnd(1.5, 4)))
    }

    private func endAct() {
        act = nil
        spider.group.visible = false; thread.visible = false
        spider.sink = 0; spider.tuck = 1
    }

    /// A knock on the glass: whatever is out goes back where it came from, and the case's strip stutters.
    func knock() {
        switch act {
        case let .crawl(a)? where !a.bolt:
            a.bolt = true
            a.pts = [(hole.x, hole.y + 0.05), (hole.x, hole.mouth)]
            a.i = spider.v < hole.y + 0.05 && abs(spider.u - hole.x) < 0.01 ? 1 : 0
        case let .descend(a)?:
            a.phase = .up; a.bolt = true
        case let .eyes(a)?:
            a.left = 0
        default: break
        }
        flicker.left = 0.45
    }

    // MARK: - Every frame

    func step(_ dt: Float, _ time: Float, _ view: View) {
        rush = false
        let fast = view.speed > 0.6

        for e in EVENTS {
            let name = e.name
            due[name]! -= dt
            if due[name]! > 0 { continue }
            if (CREATURES.contains(name) && act != nil) || sag != nil { due[name] = 12; continue } // busy; try again shortly
            trigger(name)
        }

        stepPower(dt)
        stepPanel(dt)
        var watching: Eyes?
        switch act {
        case let .crawl(a)?: stepCrawl(a, dt, fast)
        case let .descend(a)?: stepDescend(a, dt, fast)
        case let .eyes(a)?: watching = a
        case nil: break
        }
        stepEyes(watching, dt, fast, view)
        dust.time = time.truncatingRemainder(dividingBy: 3600)
    }

    private func stepCrawl(_ a: Crawl, _ dt: Float, _ fast: Bool) {
        let sp = spider, x = hole.x, mouth = hole.mouth
        let (tu, tv) = a.pts[a.i]
        // Inside the grommet she is under the surface with her legs drawn in; she rises as she leaves it.
        let out = abs(sp.u - x) < 0.009 ? smooth((sp.v - mouth) / 0.03) : 1
        sp.sink = 1 - out; sp.tuck = 0.45 + 0.55 * out
        if fast && !a.bolt { a.freeze = 1.4 }
        var speed: Float = a.bolt ? 0.12 : out < 1 ? 0.02 : 0.032
        if !a.bolt {
            if a.freeze > 0 { a.freeze -= dt; speed = 0 }
            else if a.pause > 0 { a.pause -= dt; speed = 0 }
            else if out >= 1 { a.burst -= dt; if a.burst <= 0 { a.pause = rnd(0.3, 1.5); a.burst = rnd(0.5, 1.5) } }
        }
        if speed > 0 && sp.turnToward(tu, tv, dt, a.bolt ? 12 : 5) > 0.7 { speed *= 0.15 } // turn on the spot before setting off
        sp.walk(dt, speed, height)
        if hypot(tu - sp.u, tv - sp.v) < 0.003 {
            a.i += 1
            if a.i >= a.pts.count { endAct() }
            else if !a.bolt && a.i > 1 && a.i < a.pts.count - 1 { a.pause = rnd(0.6, 2.6) }
        }
    }

    private func stepDescend(_ a: Descend, _ dt: Float, _ fast: Bool) {
        let sp = spider, top = L.h
        if fast && !a.bolt { a.freeze = 1.6 }
        a.freeze -= dt
        let still = a.freeze > 0 && !a.bolt
        a.curl += ((still ? 1 : 0) - a.curl) * min(1, dt * (still ? 14 : 2))
        if !still {
            a.t += dt
            switch a.phase {
            case .down:
                if a.pause > 0 { a.pause -= dt }
                else { a.y -= 0.035 * dt; a.burst -= dt; if a.burst <= 0 { a.pause = rnd(0.6, 1.8); a.burst = rnd(0.5, 1.3) } }
                if a.y <= a.stop { a.phase = .hang }
            case .hang:
                a.stay -= dt
                if a.stay <= 0 { a.phase = .up }
            case .up:
                a.y += (a.bolt ? 0.2 : 0.022) * dt
                if a.y > top + 0.02 { endAct(); return }
            }
        }
        let twist = 0.7 * sin(a.t * 0.45) + 0.2 * sin(a.t * 1.3)
        sp.hang(a.x + 0.0015 * sin(a.t * 1.7), a.y, a.z + 0.001 * sin(a.t * 1.3), twist, a.t, a.curl)
        let p = sp.spinneret()
        thread.visible = p.y < top
        thread.position = p
        thread.scale = V3(1, max(1e-4, top - p.y), 1)
    }

    private func stepEyes(_ a: Eyes?, _ dt: Float, _ fast: Bool, _ view: View) {
        var want: Float = 0
        if let a {
            a.left -= dt; a.shut -= dt; a.blink -= dt
            if a.blink <= 0 { a.blink = rnd(1.8, 5.5); a.shut = 0.13 }
            if fast { a.shut = 1.3 }
            if view.distance < 0.42 { a.shut = 0.8 } // too close: they will not open
            want = a.left > 0.3 && a.shut <= 0 ? 1 : 0
            if a.left <= 0 && open < 0.03 { act = nil }
        }
        open += (want - open) * min(1, dt * 16)
        eyes.visible = open > 0.03
        if !eyes.visible { return }
        // They follow the head: the eyes a little, the pupils more.
        let e = eyes.position, dx = view.eye.x - e.x, dy = view.eye.y - e.y
        var d = (dx * dx + dy * dy + view.eye.z * view.eye.z).squareRoot()
        if d == 0 { d = 1 }
        let lx = dx / d, ly = dy / d
        for (i, eye) in eyeNodes.enumerated() {
            eye.position = V3((i > 0 ? 1 : -1) * 3.3 * MM + lx * 0.5 * MM, ly * 0.5 * MM, 0)
            eye.scale = V3(1, max(0.03, open), 1)
            pupils[i].position.x = lx * 0.6 * MM
        }
        eyeGlow.color = V3(1.7, 0.95, 0.1) * (0.55 + 0.45 * open)
    }

    /// The power sag, and the case strip's occasional stutter.
    private func stepPower(_ dt: Float) {
        flicker.next -= dt
        if flicker.next <= 0 { flicker.next = rnd(18, 55); flicker.left = rnd(0.25, 0.9) }
        if flicker.left > 0 {
            flicker.left -= dt; flicker.hold -= dt
            if flicker.hold <= 0 { flicker.hold = rnd(0.03, 0.11); flicker.level = pick([0.15, 0.5, 1, 1, 1.5]) }
            key = flicker.level
        } else { key = 1 }

        var fan: Float = 1
        if let g = sag {
            let before = g.t
            g.t += dt
            func crossed(_ at: Float) -> Bool { before < at && g.t >= at }
            if g.t < 1.5 || (g.t >= 3.9 && g.t < 4.5) {
                g.hold -= dt
                if g.hold <= 0 { g.hold = rnd(0.04, 0.13); g.level = pick(g.t < 1.5 ? [1, 0.6, 0.2, 0.05, 1] : [0.3, 1, 0.6, 1]) }
                power = g.level
            } else { power = g.t < 3.9 ? 0 : 1 }
            fan = g.t < 3.9 ? 0.1 : g.t < 6.5 ? 1.7 : 1
            if crossed(1.5) { rush = true; queue = [("  ", 2.4)] + BOOT.map { ($0, Float(0.17)) }; showFor = 0 }
            if crossed(1.9) && g.eyes && act == nil { eyesOpen(2.0) }
            if crossed(4.5) { rush = true }
            if g.t > 9 { sag = nil }
        } else { power = 1 }
        self.fan += (fan - self.fan) * min(1, dt / (fan < self.fan ? 1.1 : 0.8))
    }

    /// The debug display's reading and the drive light.
    private func stepPanel(_ dt: Float) {
        showFor -= dt
        if showFor <= 0 {
            if !queue.isEmpty { let (text, seconds) = queue.removeFirst(); display.show(text); showFor = seconds }
            else {
                temp = clamp(temp + jsRound(rnd(-1.6, 1.6)), 37, 47)
                display.show(String(Int(temp))); showFor = rnd(2.5, 6)
            }
        }
        let on: Float = 2.4 * (power > 0.5 ? 1 : 0.02)
        display.material.color = V3(on, on, on)

        blink.left -= dt
        if blink.left <= 0 {
            if !blink.queue.isEmpty { (blink.on, blink.left) = blink.queue.removeFirst() }
            else {
                blink.on = !blink.on
                blink.busy = blink.on ? blink.busy : Rand.unit() < 0.8
                blink.left = blink.on ? rnd(0.03, 0.12) : blink.busy ? rnd(0.03, 0.12) : rnd(0.6, 3.5)
            }
        }
        let lit: Float = blink.on && power > 0.5 ? 1 : 0
        lamp.color = V3(3.2 * lit + 0.05, 0.25 * lit, 0.1 * lit)
    }

    /// Lights the dust: up to four of the skin's lamps, and a little of everything else.
    func lightDust(_ lights: [Light], _ ambient: V3) {
        for i in 0..<4 {
            guard i < lights.count else { dust.lampCol[i] = .zero; continue }
            let l = lights[i]
            dust.lampPos[i] = l.worldPosition()
            dust.lampCol[i] = l.color * (l.intensity * 0.1)
        }
        dust.ambient = ambient
    }

    /// `--log`: what is going on.
    var status: String {
        let what: String
        switch act {
        case let .crawl(a)?: what = String(format: "crawl leg %d of %d at (%.3f, %.3f)%@", a.i, a.pts.count, spider.u, spider.v, a.bolt ? " bolting" : "")
        case let .descend(a)?: what = String(format: "descend %@ y %.3f curl %.2f", "\(a.phase)", a.y, a.curl)
        case let .eyes(a)?: what = String(format: "eyes left %.1f open %.2f", a.left, open)
        case nil: what = "nothing out"
        }
        return String(format: "%@; power %.2f key %.2f fan %.2f%@; display \"%@\"; drive light %@", what, power, key, fan,
                      sag != nil ? String(format: " (sag %.1f s)", sag!.t) : "", display.text ?? "", blink.on ? "on" : "off")
    }
}
