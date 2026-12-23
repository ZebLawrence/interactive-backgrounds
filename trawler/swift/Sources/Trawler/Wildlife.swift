import Foundation
import Metal
import simd

// Trawler — What else is out there. A background that only has weather in it is a screensaver;
// what makes a sea feel like a sea is that things are living in it and getting on with their own
// business while you watch (guidelines section 1: "they just sit there" is a bug).
//
// **Porpoises** ride the pressure wave in front of a moving hull. They come up in twos and threes,
// blow, and go down again on a cycle of twenty seconds or so, and they will stay with a boat for
// half an hour. They come over when the cursor comes to rest — the owner's second cursor verb.
//
// **Rain** is the third thing here because it is the same kind of object: a few thousand streaks
// kept in a box round the camera, recycled as they fall out of it.
//
// **Channel marks** are not alive, but they belong with the rest: they are the things out there
// that are not the boat, the sea or the land, and they have to be put somewhere
// and kept there while she moves.
//
// The porpoises and the marks are standard materials on plain meshes (a `Node` tree each); the
// rain is the one thing with a shader of its own, drawn through its node's `customDraw`.

// =============================================================================================
// Porpoises
// =============================================================================================

/// A harbour porpoise: a blunt spindle with a small triangular fin and a tail.
private func porpoiseGeometry() -> (group: Node, tail: Node, materials: [Material]) {
    let skin = paint(0x2f3a40, 0.46, 0)
    let pale = paint(0xb9c0c2, 0.5, 0)
    let g = Node("porpoise")
    let body = Node(Geometry.sphere(radius: 0.21, widthSegments: 16, heightSegments: 12), skin)
    body.scale = V3(1, 1.0, 3.6)
    g.add(body)
    let belly = Node(Geometry.sphere(radius: 0.195, widthSegments: 16, heightSegments: 12), pale)
    belly.scale = V3(0.96, 0.6, 3.3)
    belly.position.y = -0.085
    g.add(belly)
    // A ConeGeometry: three's cylinder closing to a point, which has no cap at the point.
    let fin = Node(Geometry.cylinder(top: 0, bottom: 0.085, height: 0.17, radialSegments: 3, heightSegments: 1), skin)
    fin.rotationX = -0.25
    fin.position = V3(0, 0.2, 0.02)
    fin.scale = V3(1, 1, 0.42)
    g.add(fin)
    let tail = Node("tail")
    tail.position = V3(0, 0, 0.66)
    let fluke = Node(Geometry.box(0.44, 0.022, 0.16), skin)
    fluke.position = V3(0, 0, 0.1)
    tail.add(fluke)
    g.add(tail)
    return (g, tail, [skin, pale])
}

final class Porpoises {
    final class Pod {
        let obj: Node
        let tail: Node
        let lane: Double
        let along: Double
        var cycle: Double
        let period: Double
        let phase: Double

        init(obj: Node, tail: Node, lane: Double, along: Double, cycle: Double, period: Double, phase: Double) {
            self.obj = obj; self.tail = tail; self.lane = lane; self.along = along
            self.cycle = cycle; self.period = period; self.phase = phase
        }
    }

    let rng: Rng
    /// Every porpoise, in render coordinates: hand this to the renderer.
    let group = Node("porpoises")
    private(set) var pods: [Pod] = []
    private(set) var interest = 0.0
    private var want: Double?
    private(set) var materials: [Material]?

    /// scene.js: `new Porpoises(scene, rng.fork('porpoises'), 5)`.
    init(_ rng: Rng, _ count: Int = 5) {
        self.rng = rng
        for _ in 0..<count {
            let built = porpoiseGeometry()
            if materials == nil { materials = built.materials }
            built.group.visible = false
            built.group.traverse { $0.layers = [.default, .world] }
            group.add(built.group)
            // The same five draws, in the same order, as the web version's object literal.
            let lane = rng.range(-1, 1), along = rng.range(-4, 3)
            let cycle = rng.range(0, 1), period = rng.range(11, 22)
            let phase = rng.range(0, TAUd)
            pods.append(Pod(obj: built.group, tail: built.tail, lane: lane, along: along, cycle: cycle, period: period, phase: phase))
        }
    }

    /// The resting cursor brings them over; they lose interest again when it moves.
    func setInterest(_ x: Double) { want = clamp01(x) }

    func step(_ dt: Double, _ boat: Boat, _ weather: Derived) {
        // They ride the bow wave of a boat that is actually moving, and they go off when she stops.
        let moving = clamp01((boat.speedKnots - 2.2) / 3)
        interest = approach(interest, min(want ?? 0, moving), 6, dt)
        let show = interest > 0.03
        let time = boat.ocean.time
        for p in pods {
            p.obj.visible = show
            if !show { continue }
            p.cycle += dt / p.period
            let c = p.cycle.truncatingRemainder(dividingBy: 1)
            // The dive: up, blow, over and down, and a long while under.
            let surface = max(0, sin(Double.pi * clamp01(c / 0.28)))
            let side = p.lane * (2.4 + 1.1 * sin(p.phase + time * 0.3))
            let along = -9.5 + p.along + sin(p.phase * 1.7 + time * 0.21) * 1.4
            let world = boat.toWorld(side, 0, along)
            let sea = boat.ocean.sample(world.x, world.z, time)
            // The arc out of the water: at the top of it she is nearly clear.
            let rise = surface * 0.62 * interest
            p.obj.position = V3(Float(world.x), Float(sea.h - 0.30 + rise), Float(world.z))
            let heading = boat.heading
            let pitch = cos(Double.pi * clamp01(c / 0.28)) * surface * 0.55
            p.obj.setRotation(Float(pitch), Float(-heading), Float(side * -0.05), order: "YXZ")
            p.obj.scale = V3(repeating: Float(lerp(0.75, 1.05, clamp01(interest))))
            // The fluke drives her: up and down, faster when she is going up.
            p.tail.rotationX = Float(sin(time * 6.5 + p.phase) * (0.25 + 0.35 * surface))
        }
    }

    /// The render origin moved. A porpoise is put back beside the boat every step, so this only
    /// matters for a frame drawn between the move and the next step.
    func shiftOrigin(_ dx: Double, _ dz: Double) {
        for p in pods {
            p.obj.position.x -= Float(dx)
            p.obj.position.z -= Float(dz)
        }
    }
}

// =============================================================================================
// Rain
// =============================================================================================

extension Shaders {
    static let wildlife = """
    // MARK: - Rain (wildlife.js: RAIN_VERT, RAIN_FRAG)

    struct WildlifeRainParams {
        float4x4 houseInv;      // uHouseInv: world -> boat, so the house's own box can be tested
        float4 camPos;          // uCamPos
        float4 box;             // uBox
        float4 wind;            // xyz = uWind, w = uTime
        float4 color;           // rgb = uColor, a = uOpacity
        float4 houseMid;        // uHouseMid
        float4 houseHalf;       // uHouseHalf
        float4 shift;           // xyz = what the render origin has moved by, wrapped to the box
    };

    struct WildlifeRainOut { float4 position [[position]]; float bright; };

    /// `verts`: (position xyz, uv.y), (streak: fall speed, length, brightness; unused) per vertex.
    vertex WildlifeRainOut wildlifeRainVertex(uint vid [[vertex_id]], device const float4* verts [[buffer(0)]],
                                              constant Frame& F [[buffer(1)]], constant WildlifeRainParams& P [[buffer(2)]]) {
        float4 a = verts[vid * 2];
        float3 streak = verts[vid * 2 + 1].xyz;
        float time = P.wind.w;
        float3 box = P.box.xyz, cam = P.camPos.xyz, wind = P.wind.xyz;
        // Each drop lives in a box that follows the camera, and simply wraps when it falls out of it.
        // (The render origin's steps are carried along, so a step does not reshuffle the drops.)
        float3 p = a.xyz + P.shift.xyz;
        p.y -= time * streak.x;
        p += wind * time;
        float3 r = p - cam + box * 0.5;
        p = (r - box * floor(r / box)) + cam - box * 0.5;
        // The streak is drawn as a line segment: two vertices a drop-length apart along the fall.
        float3 fall = normalize(float3(wind.x, -streak.x, wind.z));
        p += fall * streak.y * a.w;
        WildlifeRainOut o;
        o.bright = streak.z;
        // The camera stands inside the house, and nothing in there writes depth in front of a drop:
        // without this the rain falls through the deckhead, across the console and past the helmsman's
        // own hands. So the drop is carried back into the boat's frame and any part of it that is inside
        // the wheelhouse is faded out over the last ten centimetres, which is about a pane's thickness.
        float3 h = abs((P.houseInv * float4(p, 1.0)).xyz - P.houseMid.xyz) - P.houseHalf.xyz;
        o.bright *= smoothstep(-0.10, 0.02, max(max(h.x, h.y), h.z));
        o.position = F.viewProj * float4(p, 1.0);
        return o;
    }

    /// Linear radiance out: the tone mapping and the colour space belong to the output pass.
    fragment float4 wildlifeRainFragment(WildlifeRainOut in [[stage_in]], constant WildlifeRainParams& P [[buffer(1)]]) {
        return float4(P.color.rgb, in.bright * P.color.a);
    }

    """
}

final class Rain {
    /// `WildlifeRainParams` in the shader, field for field.
    private struct Params {
        var houseInv = matrix_identity_float4x4
        var camPos = V4.zero
        var box = V4.zero
        var wind = V4.zero
        var color = V4.zero
        var houseMid = V4.zero
        var houseHalf = V4.zero
        var shift = V4.zero
    }

    let box = V3(70, 36, 70)
    /// The streaks, as a node for the render list: a custom draw of line segments, blended, in the
    /// main camera's layers at render order 830.
    let lines = Node("rain")
    /// The web version's `material.uniforms.uColor`, which the scene sets every frame: rain is
    /// water, and shows whatever light is falling on it.
    var color = V3(0.62, 0.70, 0.78)
    private(set) var opacity: Float = 0
    private(set) var time = 0.0
    private(set) var wind = V3.zero
    private var camPos = V3.zero
    private var houseInv = matrix_identity_float4x4
    private var houseMid = V3(0, 5.07, 0.18)
    private var houseHalf = V3(1.70, 1.07, 1.58)
    private weak var house: Node?
    private var originShift = V3.zero
    private let vertices: MTLBuffer
    private let vertexCount: Int

    /// scene.js: `new Rain(scene, rng.fork('rain'))`.
    init(_ rng: Rng, _ count: Int = 4200) {
        // Two vertices a drop: (position, uv.y) and (fall speed, length, brightness).
        var verts: [V4] = []
        verts.reserveCapacity(count * 4)
        for _ in 0..<count {
            let x = rng.range(0, Double(box.x)), y = rng.range(0, Double(box.y)), z = rng.range(0, Double(box.z))
            let fall = rng.range(7, 11)
            let len = rng.range(0.6, 1.9)
            let bright = rng.range(0.25, 0.8)
            for v in 0..<2 {
                verts.append(V4(Float(x), Float(y), Float(z), Float(v)))
                verts.append(V4(Float(fall), Float(len), Float(bright), 0))
            }
        }
        vertices = GPU.shared.buffer(verts)
        vertexCount = count * 2
        lines.renderOrder = 830
        lines.layers = [.default, .world]
        lines.visible = false
        lines.customDraw = { [unowned self] ctx, _ in self.draw(ctx) }
    }

    /// The wheelhouse, so the rain can be kept out of it. The group is the boat's own frame; mid and
    /// half are the inside of the house measured in that frame, out to the glass but not past it.
    func useHouse(_ group: Node, _ mid: V3, _ half: V3) {
        house = group
        houseMid = mid
        houseHalf = half
    }

    /// scene.js: `rain.step(dt, camera, G.uRain.value, G.uWind.value, weather.derived.u10)`. All the
    /// camera is used for is where it is.
    func step(_ dt: Double, _ cameraPosition: V3, _ rain: Double, _ wind: V2, _ u10: Double) {
        time = (time + dt).truncatingRemainder(dividingBy: 600)
        camPos = cameraPosition
        if let house { houseInv = house.worldMatrix.inverse }
        // Rain goes nearly sideways in a gale, which is most of what makes a gale look like one.
        self.wind = V3(wind.x * Float(u10) * 0.45, 0, wind.y * Float(u10) * 0.45)
        opacity = Float(clamp01(rain) * 0.5)
        lines.visible = opacity > 0.004
    }

    /// The streaks into a colour pass (they cast no shadow). `lines.customDraw` calls this.
    func draw(_ ctx: DrawContext) {
        guard !ctx.isShadow, opacity > 0.004 else { return }
        ctx.use("wildlifeRainVertex", "wildlifeRainFragment", blend: .alpha, depthWrite: false)
        var p = Params(houseInv: houseInv, camPos: V4(camPos, 0), box: V4(box, 0), wind: V4(wind, Float(time)),
                       color: V4(color, opacity), houseMid: V4(houseMid, 0), houseHalf: V4(houseHalf, 0), shift: V4(originShift, 0))
        let e = ctx.encoder
        e.setCullMode(.none)
        e.setVertexBuffer(vertices, offset: 0, index: 0)
        e.setVertexBytes(&p, length: MemoryLayout<Params>.stride, index: 2)
        e.setFragmentBytes(&p, length: MemoryLayout<Params>.stride, index: 1)
        e.drawPrimitives(type: .line, vertexStart: 0, vertexCount: vertexCount)
    }

    /// The render origin moved. The drops live in a box that wraps round the camera, and the wrap is
    /// worked out in render coordinates, so a step of the origin that is not a whole number of boxes
    /// would put every drop somewhere else for a frame. The step is carried in the drops' own
    /// positions instead (wrapped to the box, to keep the numbers small), and they stay where they were.
    func shiftOrigin(_ dx: Double, _ dz: Double) {
        originShift.x = Float((Double(originShift.x) - dx).truncatingRemainder(dividingBy: Double(box.x)))
        originShift.z = Float((Double(originShift.z) - dz).truncatingRemainder(dividingBy: Double(box.z)))
        camPos.x -= Float(dx)
        camPos.z -= Float(dz)
    }
}

// =============================================================================================
// Channel marks
// =============================================================================================

/// The moored navigation marks on the edges of the shoals. These are the one thing in a fjord that
/// says somebody works these waters: without them the islands are scenery, and with them the water
/// between the islands is a channel that a boat is picking her way along.
///
/// Four of them follow her about. A mark that has fallen more than three kilometres astern is
/// re-sited on a shoal ahead of her, so there is nearly always one in sight without the scene
/// having to carry a chart of the whole archipelago. A site is a point where the chart says there
/// are between five and twenty-two metres — a shoal a boat would want warning of — with water over
/// thirty metres within a hundred and fifty metres of it, which is the deep side a mark is laid on.
///
/// A mark floats: its height comes from the same long-wave sea the hull rides, and it leans with
/// the local slope, damped, because a mark on a chain leans less than the water under it. At night
/// its light flashes — three seconds for the green starboard-hand marks, four for the red port-hand
/// ones, which is close enough to the real rhythm of a Norwegian lead to feel right.
final class SeaMarks {
    final class Mark {
        var obj: Node?
        let kind: String
        let side: Int
        var x = 0.0
        var z = 0.0
        var sited = false
        var lamp: Node?
        var lean = D2(0, 0)   // x, z
        let period: Double
        let phase: Double

        init(kind: String, side: Int, period: Double, phase: Double) {
            self.kind = kind; self.side = side; self.period = period; self.phase = phase
        }
    }

    let rng: Rng
    /// Every mark, in render coordinates: hand this to the renderer.
    let group = Node("marks")
    private(set) var models: [String: Node] = [:]
    private(set) var marks: [Mark] = []
    /// The lights the sea glitters under: the web version's `G.uMarkLamps` (xyz the lamp in the
    /// world, w its strength) and `G.uMarkLampColor`, for `FrameData.markLamps` / `markLampColor`.
    private(set) var lamps = [V4](repeating: .zero, count: 4)
    private(set) var lampColors = [V3](repeating: .zero, count: 4)

    /// scene.js: `new SeaMarks(scene, rng.fork('marks'))`.
    init(_ rng: Rng, _ count: Int = 4) {
        self.rng = rng
        for i in 0..<count {
            let odd = i % 2 != 0
            marks.append(Mark(kind: odd ? "buoy" : "seamark", side: odd ? 1 : -1, period: odd ? 3.0 : 4.0, phase: rng.range(0, 1)))
        }
        // The web version is handed each model as its file arrives; here they are read now.
        for name in ["buoy", "seamark"] {
            if let model = Gltf.load(name) { setModel(name, model) }
        }
    }

    /// A loaded mark model; both of them are used, half the marks each.
    func setModel(_ name: String, _ model: Node) {
        if name != "buoy" && name != "seamark" { return }
        models[name] = model
        for m in marks where m.obj == nil && m.kind == name { build(m, model) }
    }

    private func build(_ mark: Mark, _ model: Node) {
        let obj = model.cloneTree()
        obj.traverse { o in
            guard o.mesh != nil else { return }
            // Nothing out here is close enough for its own shadow to be worth a shadow map pass.
            o.castShadow = false
            o.receiveShadow = false
            // (The web version clones the material here to bolt the atmosphere onto the copy; every
            // material has it already.)
        }
        let bounds = obj.box3()
        // The light on top: a lens drawn at a brightness on the screen, like the boat's own nav lights,
        // so it is divided by whatever exposure the camera has adapted to.
        let lens = Material(hex: 0x101010, roughness: 0.3, metalness: 0)
        lens.setEmissive(hex: mark.side > 0 ? 0x14ff5a : 0xff2a18, intensity: 0)
        // A bare MeshStandardMaterial in the web version: the one kind that never got the atmosphere.
        lens.fog = false
        let lamp = Node(Geometry.sphere(radius: 0.17, widthSegments: 12, heightSegments: 10), lens)
        lamp.position = V3(0, bounds.max.y + 0.12, 0)
        obj.add(lamp)
        mark.lamp = lamp
        mark.obj = obj
        obj.visible = false
        obj.traverse { $0.layers = [.default, .world] }
        group.add(obj)
    }

    /// The render origin moved: the marks are the only things out here that remember where they are.
    func shift(_ dx: Double, _ dz: Double) {
        for m in marks {
            m.x -= dx
            m.z -= dz
            // The drawn thing too, for a frame drawn before the next step puts it back.
            m.obj?.position.x -= Float(dx)
            m.obj?.position.z -= Float(dz)
        }
        for i in lamps.indices {
            lamps[i].x -= Float(dx)
            lamps[i].z -= Float(dz)
        }
    }

    /// The same, under the name everything else that keeps render positions answers to.
    func shiftOrigin(_ dx: Double, _ dz: Double) { shift(dx, dz) }

    /// Looks for somewhere to lay a mark: a shoal ahead of her with deep water beside it. Returns
    /// false if nothing within two kilometres will do, which happens out in open water and simply
    /// means no mark that side.
    ///
    /// The arc is walked outward rather than sampled at random, so the first site that will do is the
    /// nearest one — a mark two kilometres off is four pixels across, and the whole point of them is
    /// that she passes close by. Only about one point in forty along this coast is shoal, so it takes
    /// a couple of hundred tries; each one is a lookup in the chart that is already in memory.
    @discardableResult
    private func site(_ mark: Mark, _ boat: Boat, _ depthAt: (Double, Double) -> Double) -> Bool {
        let heading = boat.heading
        let tries = 240
        for i in 0..<tries {
            let bearing = heading + rng.range(-1.4, 1.4)
            let range = 280 + (Double(i) / Double(tries)) * 1900 + rng.range(-50, 50)
            let x = boat.position.x + sin(bearing) * range
            let z = boat.position.z - cos(bearing) * range
            let d = depthAt(x, z)
            if !(d > 4 && d < 30) { continue }
            // The deep side: a mark is laid where a boat can pass it, not on top of the shoal. Four
            // bearings round it, and one of them has to have water a boat could pass in.
            var deep = false
            var k = 0
            while k < 4 && !deep {
                let a = Double(k) * (TAUd / 4) + 0.4
                deep = depthAt(x + cos(a) * 170, z + sin(a) * 170) > 35
                k += 1
            }
            if !deep { continue }
            mark.x = x
            mark.z = z
            mark.sited = true
            return true
        }
        return false
    }

    /// scene.js: `marks.step(dt, boat, depthAt, G.uNight.value, emissiveScale, ocean.time)`.
    func step(_ dt: Double, _ boat: Boat, _ depthAt: (Double, Double) -> Double, _ night: Double, _ emissiveScale: Double = 1, _ time: Double = 0) {
        for m in marks {
            guard let obj = m.obj else { continue }
            let dx = m.x - boat.position.x, dz = m.z - boat.position.z
            if !m.sited || dx * dx + dz * dz > 3000 * 3000 {
                m.sited = false
                site(m, boat, depthAt)
            }
            obj.visible = m.sited
            if !m.sited { continue }
            let sea = boat.ocean.sample(m.x, m.z, boat.ocean.time)
            obj.position = V3(Float(m.x), Float(sea.h), Float(m.z))
            // A mark on a chain leans, but less than the water does and a beat behind it.
            m.lean.x = lerp(m.lean.x, atan(sea.sz) * 0.55, 1 - exp(-dt / 0.9))
            m.lean.y = lerp(m.lean.y, -atan(sea.sx) * 0.55, 1 - exp(-dt / 0.9))
            obj.setRotation(Float(m.lean.x), 0, Float(m.lean.y))
            // The flash: a short light and a long dark, the rhythm a lead is marked with. The lit value
            // is a brightness on the screen and it stays under white: a mark two kilometres off covers
            // about a pixel, and a pixel over white is what the bloom turns into a square.
            let t = ((time / m.period) + m.phase).truncatingRemainder(dividingBy: 1)
            let on: Double = t < 0.16 ? 1 : 0
            m.lamp?.material?.emissiveIntensity = Float(night * on * 0.8 * emissiveScale)
        }
        // Hand the lights to the sea, which glitters under them (ocean.js). The strength is a screen
        // brightness scaled by distance squared in the shader; 800 puts a mark's streak at a few
        // hundred metres where the eye expects it, well short of white.
        for (i, m) in marks.enumerated() {
            if i >= 4 { break }
            guard let obj = m.obj, m.sited, obj.visible, let lamp = m.lamp, let material = lamp.material else { lamps[i].w = 0; continue }
            let p = lamp.worldPosition()
            lamps[i] = V4(p.x, p.y, p.z, material.emissiveIntensity * 800 / 0.8)
            lampColors[i] = material.emissive
        }
    }
}
