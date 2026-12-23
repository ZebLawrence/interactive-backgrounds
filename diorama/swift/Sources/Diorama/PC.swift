import Foundation
import simd

// Diorama — the computer skin: the inside of a desktop PC, seen through its glass side panel (pc.js).
//
// The screen is the glass. Behind it, at real size, is the main chamber of a tower case: the motherboard on
// the far wall, and the tower cooler, the memory and the graphics card standing out of it toward the viewer,
// which is what gives a moving head something to look round. (PCParts.swift builds it; PCBoard.swift paints the
// circuit board.)
//
// How it is lit, and why it is lit that way:
//
//   Real lamps   Everything that glows is a lamp. The case's white strip, the memory's light bars and the strip
//                under the graphics card are lights with shadow maps, placed where the glowing part is,
//                so they throw real shadows and real highlights that move as the head does. The scene is still
//                (only fan blades turn, and they cast nothing), so every shadow map is drawn once.
//   Bounce       GI.swift: an irradiance volume measured from the scene and redone continuously, so the
//                underside of the graphics card is lit by the floor it lights and the colours of the LEDs
//                spill onto everything near them. The fan rings, the logo and the board's accents have no
//                lamp of their own: the probes see them glowing, which is their light.
//   Reflections  GI.swift: a parallax-corrected cube of the chamber, so brushed aluminium and nickel show the
//                room they are in, and the reflection slides as the head moves.
//   The room     What is outside the glass: a dim room with a window in it, seen only by the probes and the
//                reflections. It is what lights the chamber when the LEDs are off, and what the polished
//                parts facing the viewer reflect.
//   The mood     Dark. The case's own strip is a failing tube that gives a little cold light and stutters; most
//                of what you see is lit by the LEDs' colour and its bounce, and the room outside is moonlit.
//                'Work Light' turns the strip up to see how the thing is made.
//   Contact      Ground-truth ambient occlusion in screen space (the renderer's post stack) darkens every crease
//                the lamps and the volume are too coarse to: a capacitor's foot, a fin against its neighbour.
//
// Surfaces are scans (ambientCG, CC0; see the README), tiled small because this is a small world.
// What moves in here, and what happens now and then, is PCLife.swift.

/// The chamber in design metres: its height and depth are a real mid-tower's; its width is the window's.
private let DESIGN = (h: Float(0.31), d: Float(0.2), minW: Float(0.47))
/// Layers: 0 everything the light probes should see; 1 glowing parts that have a lamp of their own (hidden
/// from the probes, or their light would be counted twice); 2 small detail the probes need not draw.
private enum LAYER { static let LAMPED = 1, DETAIL = 2, PRINT = 3 }

// Scanned material sets: key -> the metres one repeat covers (mirrors assets/manifest.json).
private let SCANS: [String: Float] = ["aluminium": 0.16, "paint": 0.3, "plastic": 0.14, "mesh": 0.06, "weave": 0.02, "rubber": 0.1]

/// A slow heartbeat, two beats to the bar, about forty a minute: 0.5 between beats, 1 on the beat.
private func heartbeat(_ t: Float, _ k: Float) -> Float {
    let p = (t * 0.68 - k * 0.035 + 1).truncatingRemainder(dividingBy: 1)
    let a = (p - 0.1) / 0.05, b = (p - 0.33) / 0.07
    return 0.5 + 0.5 * min(1, exp(-(a * a)) + 0.6 * exp(-(b * b)))
}
private func breath(_ t: Float, _ k: Float) -> Float { 0.8 + 0.2 * sin(t * 0.35 + k * 1.9) }
private let MOON = V3(0.17, 0.23, 0.38), COLD = V3(0.62, 0.78, 1)

/// Lighting modes. hue(t, group) 0..1 and sat: each LED group's colour. level: how bright the LEDs are, and
/// pulse(t, group) what it is multiplied by. lamp: how much the LEDs' lamps are turned up to carry the scene.
/// key and keyColour: the case's strip. room: the colour the room outside is multiplied by.
private struct PCMode {
    let name: String
    let hue: (Float, Float) -> Float
    let sat: Float, level: Float
    let pulse: (Float, Float) -> Float
    let lamp: Float, key: Float
    let keyColour: V3, room: V3
}

private let MODES: [PCMode] = [
    PCMode(name: "Dread", hue: { t, k in 0.995 + 0.012 * sin(t * 0.05 + k * 1.7) }, sat: 1, level: 1, pulse: heartbeat, lamp: 4.5, key: 0.11, keyColour: COLD, room: MOON),
    PCMode(name: "Abyss", hue: { t, k in 0.64 + 0.05 * sin(t * 0.04 + k * 1.3) }, sat: 0.95, level: 1, pulse: breath, lamp: 4.5, key: 0.1, keyColour: COLD, room: MOON),
    PCMode(name: "Toxic", hue: { t, k in 0.3 + 0.03 * sin(t * 0.05 + k * 1.1) }, sat: 0.9, level: 0.9, pulse: breath, lamp: 3, key: 0.09, keyColour: COLD, room: MOON),
    PCMode(name: "Spectrum", hue: { t, k in (t * 0.012 + k * 0.11).truncatingRemainder(dividingBy: 1) }, sat: 0.95, level: 1, pulse: breath, lamp: 3, key: 0.1, keyColour: COLD, room: MOON),
    PCMode(name: "Work Light", hue: { _, _ in 0.1 }, sat: 0.12, level: 0.9, pulse: { _, _ in 1 }, lamp: 1, key: 1, keyColour: V3(1, 0.94, 0.86), room: V3(1.6, 1.6, 1.6)),
    PCMode(name: "Off", hue: { _, _ in 0 }, sat: 0, level: 0, pulse: { _, _ in 1 }, lamp: 1, key: 0, keyColour: COLD, room: MOON),
]
private let GROUPS = ["ram", "fans", "gpu", "board"]

// Painted once for the app: a resize rebuilds the scene but not these.
private var labelCache: [String: Tex] = [:]

final class Computer: Skin {
    let world = World()
    let look: Look?
    private let bounce: GI
    var gi: GI? { bounce }
    var cameraLayers: UInt32 { 1 | (1 << UInt32(LAYER.LAMPED)) | (1 << UInt32(LAYER.DETAIL)) | (1 << UInt32(LAYER.PRINT)) }
    var modeLabel: String { "Lighting" }

    private final class Led {
        let material: Material
        var colour = V3.zero
        var lights: [Light] = []
        var legend: Material?
        init(_ material: Material) { self.material = material }
    }

    private let ctx: SkinContext
    private var modeIndex: Int
    private var level: Float, keyLevel: Float, lampGain: Float
    private let scale: Float
    private let layout: PCLayout
    private let root = Group()
    private var leds: [String: Led] = [:]
    private var rotors: [(rotor: Node, speed: Float)] = []
    private let room: Node
    private let life: PCLife
    private var dustLamps: [Light] = []
    private var view: PCLife.View
    private var lastEye: V3?
    /// The maps are drawn for the first few frames (textures and matrices settle), then never again.
    private var shadowFrames = 3
    private var time: Float = 0

    init(_ ctx: SkinContext) {
        self.ctx = ctx
        let width = ctx.width, height = ctx.height
        modeIndex = max(0, MODES.firstIndex { $0.name.lowercased() == ctx.mode.lowercased() } ?? 0)
        level = MODES[modeIndex].level; keyLevel = MODES[modeIndex].key; lampGain = MODES[modeIndex].lamp

        // Real size on a display about 31 cm tall (a 25-inch 16:9 panel); otherwise scaled to fill the window's
        // height, or its width if the window is narrower than a case is.
        let s = min(height / DESIGN.h, width / DESIGN.minW)
        scale = s
        let L = PCLayout(w: width / s, h: height / s, d: DESIGN.d)
        layout = L
        root.scale = V3(s, s, s)
        root.position = V3(-width / 2, -height / 2, -L.d * s)
        look = Look(ao: Look.AO(radius: 0.016 * s, intensity: 1), bloom: Look.Bloom(strength: 0.42, radius: 0.65, threshold: 0.85), exposure: 1.0, vignette: 0.45)

        // --- Global illumination ---
        let lo = V3(-width / 2, -height / 2, -L.d * s), hi = V3(width / 2, height / 2, 0)
        let gi = GI(min: lo, max: hi, counts: (max(6, Int((L.w / 0.052).rounded())), 6, 4),
                    reflectBoxMax: V3(width / 2 + 0.6, height / 2 + 0.5, 1.2),
                    probeLayers: [0], envLayers: [0, LAYER.LAMPED, LAYER.DETAIL, LAYER.PRINT])
        gi.bias *= 0.6
        bounce = gi

        // --- Materials ---
        func std(_ m: Material) -> Material { gi.patch(m) }
        func scanned(_ key: String, _ o: (Material) -> Void = { _ in }) -> Material {
            let m = Material(map: Tex.scan(key, "color"), normalMap: Tex.scan(key, "normal"), roughnessMap: Tex.scan(key, "roughness"))
            o(m)
            return std(m)
        }
        func tiled(_ key: String, _ o: @escaping (Material) -> Void = { _ in }) -> (material: Material, tile: Float) { (scanned(key, o), SCANS[key]!) }
        func plain(_ color: Int, roughness: Float, metalness: Float = 0) -> (material: Material, tile: Float) {
            (std(Material(color: rgb(color), roughness: roughness, metalness: metalness)), 0.1)
        }
        let M: [String: (material: Material, tile: Float)] = [
            "paint": tiled("paint") { $0.color = rgb(0xc8cacf); $0.metalness = 0.1 },
            "aluminium": tiled("aluminium") { $0.metalness = 1; $0.normalScale = V2(0.6, 0.6) },
            "aluDark": (scanned("aluminium") { $0.color = rgb(0x30333a); $0.metalness = 0.9; $0.normalScale = V2(0.6, 0.6) }, SCANS["aluminium"]!),
            "plastic": tiled("plastic") { $0.color = rgb(0xb9bcc2) },
            "mesh": tiled("mesh") { $0.metalness = 0.7; $0.color = rgb(0xa8abb0) },
            "weave": tiled("weave") { $0.color = rgb(0x9aa0a8); $0.metalness = 0 },
            "rubber": tiled("rubber") { $0.color = rgb(0x6a6c70) },
            "steel": plain(0xb6babf, roughness: 0.34, metalness: 1),
            "nickel": plain(0xcfc8bd, roughness: 0.2, metalness: 1),
            "gold": plain(0xd8a545, roughness: 0.3, metalness: 1),
            "brass": plain(0xb08d4f, roughness: 0.4, metalness: 1),
            "void": plain(0x060607, roughness: 0.85),
            "capBody": plain(0x121317, roughness: 0.42),
            "ferrite": plain(0x2a2c30, roughness: 0.8),
            "slot": plain(0x16181c, roughness: 0.48),
            "slotLight": plain(0x4b4f55, roughness: 0.55),
        ]
        let blade = scanned("plastic") { $0.color = rgb(0x70747c); $0.side = .double; $0.roughness = 0.75 }
        // Each LED group: a white diffuser whose glow is set every frame.
        for g in ["white"] + GROUPS {
            leds[g] = Led(std(Material(color: rgb(g == "white" ? 0xdfe3e8 : 0x3a3e44), roughness: 0.5, emissive: .zero)))
        }

        // --- Geometry ---
        let batch = Batch()
        var parts = pcBuildComputer(batch, L)
        var rotorGeos: [Float: GPUMesh] = [:]
        for fan in parts.fans {
            if !fan.bare {
                let f = pcFanFrame(fan.size)
                batch.add("plastic", at(f.frame, fan.pos.x, fan.pos.y, fan.pos.z, fan.rot.x, fan.rot.y, fan.rot.z))
                batch.add("plastic", at(f.struts, fan.pos.x, fan.pos.y, fan.pos.z, fan.rot.x, fan.rot.y, fan.rot.z))
                if fan.ring { parts.emitters.append(PCEmitter(group: "fans", layer: 0, geo: at(f.ring, fan.pos.x, fan.pos.y, fan.pos.z, fan.rot.x, fan.rot.y, fan.rot.z))) }
            }
            if rotorGeos[fan.size] == nil { rotorGeos[fan.size] = pcRotorGeometry(fan.size, fan.bare ? 11 : 9, fan.bare ? 0.011 : 0.016).upload() }
            let mount = Group()
            mount.position = fan.pos; mount.setRotation(fan.rot.x, fan.rot.y, fan.rot.z, order: "ZYX")
            let rotor = Node(mesh: rotorGeos[fan.size]!, material: blade)
            rotor.receiveShadow = true; rotor.setLayer(LAYER.DETAIL)
            rotor.rotation.z = rnd(0, 6.28)
            mount.add(rotor); root.add(mount)
            rotors.append((rotor, 5.2 * fan.speed))
        }
        for mesh in batch.build(M) { root.add(mesh) }

        // The circuit board, with its own painted maps.
        let boardMaps = PCBoard.maps(seed: 7)
        let pcb = std(Material(roughness: 1, metalness: 1, map: boardMaps.map, normalMap: boardMaps.normalMap, roughnessMap: boardMaps.roughnessMap,
                               metalnessMap: boardMaps.roughnessMap))
        pcb.normalScale = V2(1.4, 1.4)
        let board = Node(Geometry.plane(PCBoard.w, PCBoard.h), pcb)
        board.position = V3(parts.board.x + PCBoard.w / 2, parts.board.y + PCBoard.h / 2, parts.board.z + 0.00003)
        board.receiveShadow = true
        root.add(board)

        // Glowing parts, merged per group and layer.
        var glow: [String: [MeshData]] = [:]
        var glowKeys: [String] = []
        for e in parts.emitters {
            let k = "\(e.group)|\(e.layer)"
            if glow[k] == nil { glow[k] = []; glowKeys.append(k) }
            glow[k]!.append(e.geo)
        }
        for k in glowKeys {
            let bits = k.split(separator: "|")
            let mesh = Node(mesh: pcMerge(glow[k]!).upload(), material: leds[String(bits[0])]!.material)
            mesh.setLayer(Int(bits[1])!)
            root.add(mesh)
        }

        // Printed labels and lit legends.
        for l in parts.labels {
            if l.skip { continue }
            let tex = Computer.labelTexture(l.key)
            let mat: Material
            if let group = l.group {
                mat = std(Material(color: rgb(0x000000), map: tex, emissive: rgb(0xffffff), emissiveMap: tex))
                leds[group]!.legend = mat
            } else {
                mat = std(Material(roughness: 0.62, metalness: 0, map: tex))
            }
            mat.alphaToCoverage = true; mat.alphaTest = 0.02
            let mesh = Node(Geometry.plane(l.w, l.h), mat)
            mesh.position = l.pos; mesh.setRotation(l.rot.x, l.rot.y, l.rot.z, order: "YXZ")
            mesh.setLayer(LAYER.PRINT); mesh.receiveShadow = true
            root.add(mesh)
        }

        // --- Lamps ---
        // Intensities are candela at design scale; a scaled scene needs them scaled by the square, so that a
        // surface the same number of part-widths away is as bright.
        let k = s * s
        func shadowed(_ light: Light, _ size: Int) -> Light {
            light.castShadow = true
            light.shadowMapSize = size
            light.shadowNear = 0.004 * s; light.shadowFar = 1.2 * s
            light.shadowBias = -0.0012; light.shadowNormalBias = 0.0009 * s
            return light
        }
        for p in parts.lampsWhite {
            // 1024 a face: at this scale a shadow-map texel is a millimetre, and a 512 map's edge was visibly stepped.
            let lamp = shadowed(Light.point(rgb(0xffffff), 0, distance: 0, decay: 2), ctx.lowPower ? 512 : 1024)
            lamp.position = p; lamp.userData["base"] = 0.42 * k
            root.add(lamp); leds["white"]!.lights.append(lamp)
        }
        let ram = shadowed(Light.point(rgb(0xffffff), 0, distance: 0.5 * s, decay: 2), 512)
        ram.position = parts.lampRam; ram.userData["base"] = 0.02 * k
        root.add(ram); leds["ram"]!.lights.append(ram)
        let under = shadowed(Light.spot(rgb(0xffffff), 0, distance: 0.5 * s, angle: 1.25, penumbra: 1, decay: 2), 512)
        under.position = parts.lampGpu; under.userData["base"] = 0.05 * k
        under.target.position = V3(parts.lampGpu.x, 0, parts.lampGpu.z - 0.02)
        root.add(under, under.target); leds["gpu"]!.lights.append(under)

        // --- The room outside the glass ---
        room = Computer.makeRoom()
        room.position = V3(0, 0, 0.6)
        room.material!.color = MODES[modeIndex].room
        world.add(room)

        // --- What moves, and what happens now and then ---
        life = PCLife(root: root, L: L, s: s, parts: parts, std: std, layer: LAYER.DETAIL, lowPower: ctx.lowPower)
        dustLamps = leds["white"]!.lights + [ram, under]
        view = PCLife.View(eye: V3(L.w / 2, L.h / 2, L.d + 0.6), distance: 0.6, speed: 0)

        world.add(root)
        world.shadowAutoUpdate = false
        applyLighting(0)
    }

    var modeName: String? { MODES[modeIndex].name }

    /// The next lighting mode; returns its name.
    func cycleMode() -> String? {
        modeIndex = (modeIndex + 1) % MODES.count
        bounce.rush(2)
        return modeName
    }

    private static func labelTexture(_ key: String) -> Tex {
        if let t = labelCache[key] { return t }
        let grey = "#c9ced4"
        func hair(_ g: Ctx2D, _ w: Double, _ h: Double) {
            g.strokeStyle = "rgba(200,206,212,0.55)"; g.lineWidth = max(1, h * 0.012)
            for i in 0..<9 {
                let d = Double(i) * 0.012
                g.beginPath(); g.moveTo(w * (0.56 + d), h * 0.92); g.lineTo(w * (0.66 + d), h * 0.08); g.stroke()
            }
        }
        let mono = "ui-monospace, Menlo, monospace"
        let t: Tex
        switch key {
        case "backplate":
            t = pcLabel([
                PCLabelLine(text: "AURORA", size: 0.34, x: 0.04, y: 0.36, align: .left, weight: 800, spacing: 0.02),
                PCLabelLine(text: "RX 9000 · 24G", size: 0.1, x: 0.045, y: 0.68, align: .left, weight: 500, spacing: 0.03),
                PCLabelLine(text: "TRIPLE AXIAL · VAPOUR CHAMBER", size: 0.05, x: 0.96, y: 0.2, align: .right, weight: 500, spacing: 0.02),
                PCLabelLine(text: "DESIGNED FOR LIGHT", size: 0.05, x: 0.96, y: 0.3, align: .right, weight: 500, spacing: 0.02),
                PCLabelLine(text: "PCB REV 2.1   S/N 7F2A-0419-D10", size: 0.04, x: 0.96, y: 0.88, align: .right, weight: 400, font: mono),
            ], w: 2048, h: 860, colour: grey, draw: hair)
        case "gpuLogo":
            t = pcLabel([PCLabelLine(text: "AURORA", size: 0.78, x: 0.02, y: 0.54, align: .left, weight: 800, spacing: 0.22)], w: 1024, h: 144, colour: "#ffffff")
        case "cooler":
            t = pcLabel([
                PCLabelLine(text: "NORTHWIND", size: 0.24, y: 0.42, weight: 800, spacing: 0.04),
                PCLabelLine(text: "TOWER 120 · SIX HEAT PIPES", size: 0.075, y: 0.7, weight: 500, spacing: 0.03),
            ], w: 1024, h: 410, colour: grey)
        case "io":
            t = pcLabel([PCLabelLine(text: "DIORAMA  Z-SERIES", size: 0.5, weight: 700, spacing: 0.08)], w: 1232, h: 144, colour: grey)
        case "ram":
            t = pcLabel([PCLabelLine(text: "VELOCITY  DDR5 · 32GB · 6400", size: 0.5, weight: 700, spacing: 0.06)], w: 1024, h: 205, colour: grey)
        case "m2":
            t = pcLabel([PCLabelLine(text: "M.2  NVMe", size: 0.42, x: 0.06, align: .left, weight: 700, spacing: 0.08)], w: 1024, h: 205, colour: "#30343a", draw: hair)
        case "chipset":
            t = pcLabel([PCLabelLine(text: "Z", size: 0.5, y: 0.52, weight: 800)], w: 512, h: 548, colour: grey) { g, w, h in
                g.strokeStyle = .css(grey); g.lineWidth = w * 0.022; g.beginPath()
                for i in 0..<7 {
                    let a = Double(i) * Double.pi / 3 + Double.pi / 6
                    g.lineTo(w / 2 + cos(a) * w * 0.36, h / 2 + sin(a) * w * 0.36)
                }
                g.stroke()
            }
        default: // "ssd"
            t = pcLabel([
                PCLabelLine(text: "SOLID STATE DRIVE", size: 0.05, y: 0.14, weight: 700, spacing: 0.008, colour: "#aeb4ba"),
                PCLabelLine(text: "2TB", size: 0.2, y: 0.36, weight: 800, colour: "#d5d9dd"),
                PCLabelLine(text: "SATA 6Gb/s · 2.5 in", size: 0.045, y: 0.52, weight: 500, colour: "#8d9399"),
                PCLabelLine(text: "DC 5V 1.7A   MODEL D-2000S", size: 0.035, y: 0.86, weight: 400, colour: "#8d9399", font: mono),
            ], w: 704, h: 1024, bg: "#1d2024")
        }
        labelCache[key] = t
        return t
    }

    /// Sets every LED's colour and its lamp's, for the mode and the moment.
    private func applyLighting(_ dt: Float) {
        let mode = MODES[modeIndex], t = time
        let ease: Float = dt > 0 ? min(1, dt * 1.5) : 1 // modes ease into one another
        level += (mode.level - level) * ease
        keyLevel += (mode.key - keyLevel) * ease
        lampGain += (mode.lamp - lampGain) * ease
        let power = life.power
        var sum = V3.zero
        for (i, name) in GROUPS.enumerated() {
            let led = leds[name]!
            let h = mode.hue(t, Float(i)).truncatingRemainder(dividingBy: 1)
            let c = hsl((h + 1).truncatingRemainder(dividingBy: 1), mode.sat, 0.5)
            led.colour = lerp(led.colour, c, ease)
            let e = level * mode.pulse(t, Float(i)) * power
            // Bright enough to bloom, not so bright that the tone curve bleaches the colour out of it.
            led.material.emissive = led.colour * (1.0 * e)
            led.legend?.emissive = led.colour * (1.5 * e)
            for l in led.lights { l.color = led.colour; l.intensity = (l.userData["base"] ?? 0) * lampGain * e }
            sum += led.colour * e
        }
        let w = leds["white"]!, key = keyLevel * power * life.key
        w.colour = lerp(w.colour, mode.keyColour, ease)
        w.material.emissive = w.colour * (2.2 * min(1, key * 2)) // the tube itself looks brighter than the light it gives
        for l in w.lights { l.color = w.colour; l.intensity = (l.userData["base"] ?? 0) * key }
        room.material!.color = lerp(room.material!.color, mode.room, ease)
        // The dust shows in the lamps' light, and faintly in everything else's.
        let faint = 0.02 * key + 0.004
        life.lightDust(dustLamps, sum * 0.05 + V3(faint, faint, faint))
    }

    /// `eye` is the viewer's eye in the window's frame (metres, as the app draws it).
    func step(_ dt: Float, _ time: Float, _ eye: V3) {
        self.time = time
        if let last = lastEye, dt > 0 { view.speed += (simd_distance(eye, last) / dt - view.speed) * min(1, dt * 8) }
        lastEye = eye
        view.eye = (eye - root.position) / scale
        view.distance = eye.z
        life.step(dt, time, view)
        if life.rush { bounce.rush(1) }
        for r in rotors { r.rotor.rotation.z += r.speed * life.fan * dt }
        applyLighting(dt)
    }

    /// A knock on the glass.
    func knock() { life.knock() }
    /// Starts one of the things that happen by themselves (see PCLife.swift), or the next in turn; returns its name.
    @discardableResult func trigger(_ name: String?) -> String? { life.trigger(name) }

    /// Before each frame is drawn: the probes' and the reflection cube's share of work, and the shadow maps while they settle.
    func update() {
        if shadowFrames > 0 { world.shadowNeedsUpdate = true; shadowFrames -= 1 }
        bounce.update(ctx.lowPower ? 1 : 2)
    }

    func log() { print("computer: \(MODES[modeIndex].name); \(life.status)") }

    /// The room beyond the glass, as a sphere painted from inside: dim walls, a tall window to one side, and a
    /// small warm light on the other. Each lighting mode multiplies it by a colour: moonlight, mostly. Only the
    /// light probes and the reflection cube ever look at it.
    private static func makeRoom() -> Node {
        let w = 1024.0, h = 512.0, c = Canvas(1024, 512)
        let g = c.context2D
        let wall = g.createLinearGradient(0, 0, 0, h)
        wall.addColorStop(0, "#3a3c40"); wall.addColorStop(0.5, "#2c2d30"); wall.addColorStop(1, "#17181a")
        g.fillStyle = .gradient(wall); g.fillRect(0, 0, w, h)
        func soft(_ x: Double, _ y: Double, _ rx: Double, _ ry: Double, _ colour: String) {
            let r = g.createRadialGradient(x, y, 0, x, y, 1)
            r.addColorStop(0, colour); r.addColorStop(0.55, colour); r.addColorStop(1, "rgba(0,0,0,0)")
            g.save(); g.translate(x, y); g.scale(rx, ry); g.translate(-x, -y); g.fillStyle = .gradient(r); g.fillRect(x - 1, y - 1, 2, 2); g.restore()
        }
        soft(w * 0.2, h * 0.36, w * 0.07, h * 0.2, "rgba(235,242,255,1)")   // a window, up and to the viewer's left
        soft(w * 0.78, h * 0.3, w * 0.02, h * 0.04, "rgba(255,214,160,0.5)") // a standby light somewhere to the right
        let mat = Material.basic(color: V3(1.6, 1.6, 1.6), map: Tex(c, srgb: true), side: .back)
        let room = Node(Geometry.sphere(radius: 4, widthSegments: 32, heightSegments: 16), mat)
        room.rotation.y = Float.pi * 0.5
        return room
    }
}
