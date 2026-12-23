import AppKit
import Metal
import simd

// The scene (scene.js): the camera at the wheel, the subsystems, the frame step and the render.
//
// Trawler(width:height:pixelRatio:settings:seed:) builds everything; step(dt, pointer, settings)
// advances it and the view draws it (plan, encodeSimulation, draw). The scene knows nothing about
// the shell: it is given the cursor in screen points, a click point and the screen size.
//
// The camera is a person standing at the wheel. Its seat is the boat's rigid-body transform; on top
// of that the head keeps itself partly level (a helmsman's does), lags the motion on a spring, and
// is pointed by the cursor: left and right across the windscreen and out through the side windows,
// up and down between the deckhead and the foredeck.

// Where the eye sits in the pilot house, in the boat's own frame: the wheelhouse deck is 4 m above
// the waterline and a standing helmsman's eye is 1.6 m above that, a little abaft the windscreen.
let EYE = HULL.eye
let FOV = 62.0
// How far the cursor can swing the gaze. 115 degrees reaches the side windows and the aft bulkhead.
enum GAZE {
    static let yaw = 115 * DEGd
    static let pitch = 28 * DEGd
    static let tau = 0.42
    // Where the gaze sits with the cursor in the middle of the window: three degrees down, which
    // puts the horizon above centre and the bow in the lower third.
    static let rest = -3 * DEGd
}
// A helmsman does not ride the boat like a camera bolted to the deck. He keeps his head most of the
// way level and his legs take the rest, and what is left lags the hull by a fraction of a second.
// Without this the view is unwatchable in anything above a calm; with too much of it the boat stops
// feeling like a boat, so about a third of the roll and half the pitch are left in.
enum HEAD {
    static let keepRoll = 0.34, keepPitch = 0.52, lag = 0.14, swayLag = 0.22
}

// Adaptation. The scene is lit in physical units, so a correct twilight is about forty times
// dimmer than noon and a moonless night a thousand times: rendered at a fixed exposure the screen
// simply goes black, which is true and useless. The eye adapts, so the camera does too. The target
// follows the sky's own irradiance on a power law (a stop of light buys about two thirds of a stop
// of exposure, which is roughly how human adaptation behaves), and it eases over a few seconds so
// a cloud crossing the sun does not pump the picture.
// `key` is where the meter is pointed. This camera never leaves the wheelhouse, and a camera
// inside a room looking out does not expose for the view: it opens up for what is around it and
// lets the windows go bright. That is why the owner's reference photograph has honey-coloured
// joinery and water you cannot see into. Metering for the open sky instead - which is what this
// did - is also true, and gives a black cabin behind a perfect sea.
//
// So the key is lifted by the stop and a half that choice is worth. Measured at noon with it: the
// joinery reads 128 of 255 against the sea's 236, which is the reference's own relationship; the
// sea keeps its texture rather than going flat white, and nothing else in the scene changes shape
// because every emissive thing is divided by this same number.
enum EXPOSURE {
    static let key = 2.5, power = 0.62, min = 0.80, max = 1000.0, tau = 3.5
}

/// The exposure the current sky asks for. Pure, so the night test can assert on it.
func targetExposure(_ skyIrradianceY: Double, _ sunIrradianceY: Double) -> Double {
    let L = max(skyIrradianceY + 0.045 * sunIrradianceY, 1e-5)
    return clamp(pow(EXPOSURE.key / L, EXPOSURE.power), EXPOSURE.min, EXPOSURE.max)
}

/// The cursor as the shell reports it: screen points, origin bottom left.
struct Pointer {
    var x = -10000.0
    var y = -10000.0
    var inside = false
}

final class Trawler {
    private(set) var width: Double
    private(set) var height: Double
    private(set) var pixelRatio: Double
    let seed: UInt32
    let rng: Rng
    private(set) var time = 0.0

    let weather: Weather
    let sky: Sky
    let ocean: Ocean
    let terrain: Terrain
    let boat: Boat
    let autopilot: Autopilot
    let wake: WakeField
    let spray: Spray
    let porpoises: Porpoises
    let rain: Rain
    let marks: SeaMarks
    // The house she is seen from, the deck she is seen over, and the glass between.
    let glazing: Glazing
    let pilot: PilotHouse
    let deck: Deck
    let instruments: Instruments

    // The gaze: where the cursor is asking the head to look, and where it has got to.
    private var gazeYaw = 0.0, gazePitch = GAZE.rest, gazeTargetYaw = 0.0, gazeTargetPitch = GAZE.rest
    private var pointerHeld = (x: -10000.0, y: -10000.0, inside: false, still: 0.0, moved: false)
    // Base heading of the body (the boat's yaw).
    private var heading = 0.0
    private var headRoll = 0.0, headPitch = 0.0
    private var eyePos = D3(EYE.x, EYE.y, EYE.z)
    /// The render origin. The boat covers hundreds of kilometres in a day, which would eventually
    /// eat the precision of a 32-bit world position, so the whole scene is drawn about an origin
    /// that follows her in 2048 m steps. Every cascade size divides that, so the sea does not
    /// notice; the cloud field and the land add it back (Frame.origin).
    private(set) var origin = D3(0, 0, 0)
    /// The camera as placeCamera left it: its world matrix and its field of view in degrees.
    private var camera = (matrix: matrix_identity_float4x4, fov: Float(FOV))

    private(set) var exposure = 1.0
    private var rainOn = false
    private var rainAmount = 0.0
    private var redLight = false
    private var lampsOff = false
    private var lampMode = 0
    private var throttleNotch = 2
    private var throttleBias = 0.68
    private var wipersForced = false
    private(set) var hornAt: Double?
    private(set) var wheelOrder: Double?
    private(set) var lowPower = false
    /// What a white surface out there is actually reflecting (see step).
    private var lit = V3.zero

    private var reflectTick = 0
    private var reflectVP = matrix_identity_float4x4
    private var reflectOn = false
    private var cubeTick = 0
    private var cubeFace = 0

    /// A debug `--look x y z yaw pitch fov` holds the camera (app.js: trawler.look).
    var freeCamera: (position: V3, yaw: Float, pitch: Float, fov: Float)?
    /// `--hide sky,sea,land,house,deck,glass,marks,porpoises,rain,spray,ao,chrome,reflection,shadows`:
    /// leave parts out, to measure what a frame costs.
    static let hidden: Set<String> = {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: "--hide"), i + 1 < a.count else { return [] }
        return Set(a[i + 1].split(separator: ",").map(String.init))
    }()

    // What the renderer binds for every draw.
    var landNear: MTLTexture { terrain.nearTexture }
    var landFar: MTLTexture { terrain.farTexture }
    var wakeTrail: MTLTexture { wake.texture }

    private let list = RenderList()
    private let root = Node("scene")

    init(width: Double, height: Double, pixelRatio: Double, settings: Settings, seed: UInt32) {
        self.width = width
        self.height = height
        self.pixelRatio = pixelRatio
        self.seed = seed
        rng = Rng(seed)
        let hidden = Trawler.hidden

        weather = Weather(rng.fork("weather"), pinned: settings.startSea)
        sky = Sky(rng.fork("sky"), dayTime: settings.startTime)
        ocean = Ocean(rng.fork("ocean"), weather)
        terrain = Terrain(rng.fork("land"))
        boat = Boat(ocean, rng.fork("boat"))
        autopilot = Autopilot(rng.fork("pilot"))
        wake = WakeField()
        spray = Spray(rng.fork("spray"))
        porpoises = Porpoises(rng.fork("porpoises"), 5)
        rain = Rain(rng.fork("rain"))
        marks = SeaMarks(rng.fork("marks"))
        glazing = Glazing()
        // Each pane is drawn as the pane it is. (On the web the panes share one material, three uploads
        // a shared material's uniforms once per run of objects, and every pane is drawn with the size
        // and kind of whichever was drawn first: the clear-view screen is all but never seen and in
        // rain a wiper sweeps the centre pane too.)
        glazing.perPaneUniforms = true
        pilot = PilotHouse(rng.fork("house"), glazing: glazing)
        deck = Deck(Materials.shared, rng.fork("deck"))
        instruments = Instruments(pilot.group, HOUSE.self, rng.fork("instruments"), pilot)

        pushWeather()
        findSeaRoom()
        refreshChart()
        registerPanes()
        // The rain is told where the wheelhouse is so it does not fall through the deckhead. The box
        // reaches out to the glass on every face and no further, so a drop a hand's breadth outside
        // the side window still streaks past.
        rain.useHouse(pilot.group,
                      V3(0, (HOUSE.sole + HOUSE.deckhead) / 2, (HOUSE.front + HOUSE.back) / 2),
                      V3(HOUSE.halfWidth - 0.02, (HOUSE.deckhead - HOUSE.sole) / 2, (HOUSE.back - HOUSE.front) / 2))

        if !hidden.contains("sky") { root.add(sky.node) }
        if !hidden.contains("house") { root.add(pilot.group) }
        if !hidden.contains("deck") { root.add(deck.group) }
        if !hidden.contains("porpoises") { root.add(porpoises.group) }
        if !hidden.contains("rain") { root.add(rain.lines) }
        if !hidden.contains("marks") { root.add(marks.group) }
        if !hidden.contains("spray") { root.add(spray.node) }

        lowPower = settings.lowPower
        pilot.lowPower = lowPower
        exposure = targetExposure(Double(sky.skyLight.y), Double(sky.sunColor.y))
        applyExposure()
        applyModes(settings)
        // The first frame is drawn before the first step: put the head and the house where she is.
        heading = boat.heading
        stepHead(0)
        placeCamera()
        updateHouse(0)
    }

    /// Pushes the current menu settings into the scene (app.js: applyModes).
    func applyModes(_ s: Settings) {
        sky.setTime(s.clockRuns ? nil : s.startTime)
        setSeaTarget(s.startSea)
        setRain(s.rain)
        setRedLight(s.redLight)
        stepExposure(0, snap: true) // a pinned clock is a jump, not a sunset: adapt at once
    }

    /// Pushes the current exposure into the things drawn at a fixed brightness.
    private func applyExposure() {
        // The stars and the moon's disc are drawn at a chosen screen brightness rather than their true
        // radiance (a real magnitude-6 star against a real night sky is a handful of photons), so they
        // have to be divided back out of the adaptation or they would bloom into discs at night.
        sky.setExposure(exposure)
    }

    /// Eases the exposure toward what the sky asks for. `snap` jumps straight there (a mode change).
    func stepExposure(_ dt: Double, snap: Bool = false) {
        let want = targetExposure(Double(sky.skyLight.y), Double(sky.sunColor.y))
        exposure = snap ? want : approach(exposure, want, EXPOSURE.tau, dt)
        applyExposure()
    }

    /// Tells the glazing the size and kind of every pane the house built, so the rain and the wipers
    /// land in the right place on each one.
    private func registerPanes() {
        // The house says what each pane is and how big it is, rather than this end counting them: the
        // wheelhouse was rebuilt once already and a hard-coded pane order does not survive that.
        for (i, p) in pilot.panes.enumerated() {
            let k = p.kind == "DOOR" ? PANE.door : p.kind == "SIDE" ? PANE.side : (i == 1 ? PANE.frontCentre : PANE.frontSide)
            glazing.register(p.mesh, k, p.width, p.height)
        }
    }

    // MARK: - Input

    /// Turns the cursor's screen position into the gaze target. Screen points, origin bottom left, as
    /// the shell reports them. A cursor outside the window lets the gaze drift back to dead ahead.
    private func aimFromPointer(_ pointer: Pointer, _ dt: Double) {
        let moved = pointer.inside && (abs(pointer.x - pointerHeld.x) > 1.5 || abs(pointer.y - pointerHeld.y) > 1.5)
        if moved { pointerHeld.still = 0; pointerHeld.moved = true } else { pointerHeld.still += dt }
        pointerHeld.x = pointer.x; pointerHeld.y = pointer.y; pointerHeld.inside = pointer.inside

        if pointer.inside {
            // Centre of the window is dead ahead; the edges are the full swing. The response eases out of
            // the middle so small movements near the centre are gentle.
            let nx = clamp((pointer.x / width) * 2 - 1, -1, 1)
            let ny = clamp((pointer.y / height) * 2 - 1, -1, 1)
            func ease(_ v: Double) -> Double { (v < 0 ? -1 : (v > 0 ? 1 : 0)) * pow(abs(v), 1.45) }
            // Cursor to the right looks to starboard, which is a rising bearing.
            gazeTargetYaw = ease(nx) * GAZE.yaw
            gazeTargetPitch = GAZE.rest + ease(ny) * GAZE.pitch
        } else {
            gazeTargetYaw *= exp(-dt / 2.5)
            gazeTargetPitch = approach(gazeTargetPitch, GAZE.rest, 2.5, dt)
        }
        gazeYaw = approachAngle(gazeYaw, gazeTargetYaw, GAZE.tau, dt)
        gazePitch = approach(gazePitch, gazeTargetPitch, GAZE.tau, dt)
    }

    /// True when the cursor travelled and then held still: the "resting cursor" verb.
    var resting: Bool { pointerHeld.inside && pointerHeld.moved && pointerHeld.still > 0.8 }

    /// A click, in screen points (origin bottom left). First it asks the pilot house whether anything
    /// in it was hit - a lever, a switch, a screen - and works that; if nothing was, the click goes out
    /// through the window and she alters course for whatever was pointed at. The ray is built through
    /// the camera's real rotation, so the hit stays under the cursor however far the gaze has swung.
    func click(x: Double, y: Double) {
        let ndc = V2(Float((x / width) * 2 - 1), Float((y / height) * 2 - 1))
        let proj = simd_float4x4(perspectiveFovY: camera.fov * DEG, aspect: Float(width / height), near: 0.06, far: 42000)
        let v = proj.inverse * V4(ndc.x, ndc.y, 0.5, 1)
        let d = camera.matrix.direction((v.xyz / v.w).normalized).normalized
        let o = camera.matrix.columns.3.xyz
        if let hit = pilot.pick(origin: o, direction: d) { workControl(hit); return }
        // Out through the glass: the bearing of whatever she was pointed at.
        let bearing = Double(atan2(d.x, -d.z))
        autopilot.steerCourse(bearing, seconds: 110)
        wheelOrder = bearing
    }

    /// What each thing in the house does when it is worked.
    private func workControl(_ hit: String) {
        switch hit {
        case "throttle":
            throttleNotch = (throttleNotch + 1) % 4
            throttleBias = [0.12, 0.42, 0.68, 0.95][throttleNotch]
            boat.orderThrottle(throttleBias)
        case "lamp":
            lampMode = (lampMode + 1) % 3
            redLight = lampMode == 2
            lampsOff = lampMode == 0
        case "horn":
            hornAt = time
        case "radar":
            instruments.nextRange()
        case "wheel":
            // She has the wheel again: whatever course she was handed is let go now.
            autopilot.releaseCourse()
            wheelOrder = nil
        case "wipers":
            wipersForced.toggle()
        default:
            break
        }
    }

    // MARK: - The frame

    func step(_ dt: Double, _ pointer: Pointer, _ settings: Settings) {
        time += dt
        aimFromPointer(pointer, dt)
        placeCamera()
        weather.step(dt)
        pushWeather()
        // She steers herself unless the cursor has just told her otherwise.
        autopilot.step(dt, boat, sea: weather.derived.sea, windDir: weather.windDir, depthAt)
        boat.step(dt)
        maintainOrigin()
        if terrain.step(dt, camera: camera.matrix.columns.3.xyz, lowPower: lowPower) { refreshChart() }
        heading = boat.heading
        stepHead(dt)
        let d = weather.derived
        // Everything that glows is specified as a brightness on the screen rather than a radiance,
        // so it is divided by the exposure the camera has adapted to.
        let emissiveScale = Float(1 / max(exposure, 1e-3))
        updateHouse(dt)
        // What a white surface out there is actually reflecting. Anything drawn with a fixed colour
        // rather than a reflectance - the spray, the rain, the glow of the instruments on the glass -
        // has to be multiplied by this, or it stays at its daytime brightness while the camera opens
        // up a thousandfold for the night and goes white.
        lit = (sky.skyLight + sky.sunColor * Float(max(sky.sunDir.y, 0)) + sky.moonColor * Float(max(sky.moonDir.y, 0))) * 0.3183
        let cabinLight = V3(0.040, 0.031, 0.018) * emissiveScale
        glazing.update(dt, rain: Float(rainAmount), spray: Float(d.spray + (boat.bowDry ? 0.1 : 0)), speedKnots: Float(boat.speedKnots),
                       night: sky.night, cabin: cabinLight, wipers: wipersForced)
        // Spray and rain are water: they show whatever light is falling on them and nothing else.
        spray.color = V3(lit.x * 1.5, lit.y * 1.55, lit.z * 1.6)
        rain.color = V3(lit.x * 1.1, lit.y * 1.2, lit.z * 1.35)
        wake.step(dt, boat, origin: origin)
        let wind = D2(cos(weather.windDir), sin(weather.windDir))
        spray.step(dt, boat, d, wind, pixelRatio)
        // The second cursor verb: a cursor that travelled and then came to rest brings them over.
        porpoises.setInterest(resting ? 1 : 0)
        porpoises.step(dt, boat, d)
        let camPos = camera.matrix.columns.3.xyz
        rain.step(dt, camPos, rainAmount, V2(Float(wind.x), Float(wind.y)), d.u10)
        marks.step(dt, boat, depthAt, Double(sky.night), Double(emissiveScale), ocean.time)
        sky.step(dt, windSpeed: d.u10, pixelRatio: Float(pixelRatio))
        ocean.step(dt, camera: camPos, fov: Double(camera.fov), pixelHeight: height * pixelRatio)
        stepExposure(dt)
    }

    /// The house, the instruments and the deck, moved with the hull and lit for this frame.
    private func updateHouse(_ dt: Double) {
        let emissiveScale = Float(1 / max(exposure, 1e-3))
        let houseSky = HouseSky(skyLight: sky.skyLight, night: sky.night, dayTime: sky.dayTime)
        pilot.update(dt, boat, redLight: redLight, lampsOff: lampsOff, emissiveScale: emissiveScale, wipers: wipersForced, sky: houseSky)
        instruments.dayTime = sky.dayTime
        instruments.step(dt, boat, depthAt, D2(origin.x, origin.z), sky.night, emissiveScale)
        deck.update(dt, boat, emissiveScale: emissiveScale, night: sky.night)
    }

    /// Keeps the render origin within one step of the boat, so nothing the shaders see is ever far
    /// from zero. Everything in the scene is drawn in this frame; `worldPosition` is the real one.
    ///
    /// The web version moves the boat and the sea marks and nothing else, which leaves the autopilot's
    /// chart and route, the land's baked frames, her trail, the camera already placed for this frame
    /// and everything in the air a step behind until each next refreshes itself. Here every holder of
    /// a render-space position is moved with her.
    private func maintainOrigin() {
        let p = boat.position
        let dx = abs(p.x) > ORIGIN_STEP ? (p.x / ORIGIN_STEP).rounded() * ORIGIN_STEP : 0
        let dz = abs(p.z) > ORIGIN_STEP ? (p.z / ORIGIN_STEP).rounded() * ORIGIN_STEP : 0
        if dx == 0 && dz == 0 { return }
        boat.position.x -= dx
        boat.position.z -= dz
        origin.x += dx
        origin.z += dz
        marks.shift(dx, dz)
        autopilot.shiftOrigin(dx, dz)
        terrain.origin = D2(origin.x, origin.z)
        terrain.shiftOrigin(dx, dz)
        spray.shiftOrigin(dx, dz)
        rain.shiftOrigin(dx, dz)
        porpoises.shiftOrigin(dx, dz)
        instruments.shiftOrigin(dx, dz)
        eyePos.x -= dx
        eyePos.z -= dz
        camera.matrix.columns.3.x -= Float(dx)
        camera.matrix.columns.3.z -= Float(dz)
    }

    /// Puts her somewhere with water under her. The archipelago is generated, so wherever the seed
    /// lands her she might be on a hilltop; this bakes the chart, then walks outward from the
    /// starting point until it finds somewhere with thirty metres under the keel and sea room all
    /// round, which is what a boat picking her way out of a sound would have.
    private func findSeaRoom() {
        terrain.follow(0, 0)
        let rng = self.rng.fork("start")
        func clear(_ x: Double, _ z: Double) -> Bool {
            if terrain.depthAt(x, z) < 30 { return false }
            for a in 0..<8 {
                let th = (Double(a) / 8) * TAUd
                for r in [250.0, 600, 1100] {
                    if terrain.depthAt(x + cos(th) * r, z + sin(th) * r) < 12 { return false }
                }
            }
            return true
        }
        for i in 0..<400 {
            let r = 200 + Double(i) * 28
            let a = rng.range(0, TAUd)
            let x = cos(a) * r, z = sin(a) * r
            if clear(x, z) {
                boat.position.x = x
                boat.position.z = z
                terrain.follow(boat.position.x, boat.position.z)
                return
            }
        }
        // Nothing found: stay where she is rather than putting her ashore somewhere definite.
    }

    /// The sea bed under a point, as the autopilot and the hull see it.
    private func depthAt(_ x: Double, _ z: Double) -> Double { terrain.depthAt(x, z) }

    /// Hands the autopilot a fresh chart centred on the boat. A few milliseconds, done rarely.
    private func refreshChart() {
        autopilot.setChart(buildChart(depthAt, boat.position.x, boat.position.z))
    }

    /// Where she really is, in the world the land is generated in.
    var worldPosition: D3 { D3(boat.position.x + origin.x, boat.position.y, boat.position.z + origin.z) }

    /// Eases the head's share of the hull's roll and pitch.
    private func stepHead(_ dt: Double) {
        headRoll = approach(headRoll, boat.roll * HEAD.keepRoll, HEAD.lag, dt)
        headPitch = approach(headPitch, boat.pitch * HEAD.keepPitch, HEAD.lag, dt)
        // The eye rides the hull: full translation, because a helmsman's feet are on the deck.
        eyePos = boat.toWorld(EYE.x, EYE.y, EYE.z)
    }

    /// Puts the camera where the head is: the boat's seat, plus the gaze.
    private func placeCamera() {
        if let f = freeCamera { // a debug look() is holding the camera
            camera = (compose(f.position, simd_quatf(euler: V3(f.pitch, f.yaw, 0), order: "YXZ")), f.fov)
            return
        }
        // three's camera looks down its own -z, so a yaw of -B points it along the bearing B.
        let q = simd_quatf(euler: V3(Float(headPitch + gazePitch), Float(-(boat.heading + gazeYaw)), Float(headRoll)), order: "YXZ")
        camera = (compose(V3(eyePos), q), Float(FOV))
    }

    /// Copies what the weather decided into the sky, once a frame (the uniforms are written in `plan`).
    private func pushWeather() {
        let d = weather.derived
        rainAmount = rainOn ? max(d.rainChance, 0.55) : d.rainChance * 0.6
        sky.setCloud(Float(d.cloudCover), Float(d.cloudBase), Float(d.cloudThick), Float(d.cloudDark))
    }

    /// Pins the sea state (eased), or lets the weather drift again with nil.
    func setSeaTarget(_ value: Double?, snap: Bool = false) {
        weather.pin(value)
        if snap, let value { weather.set(value) }
        pushWeather()
        ocean.rebuildSpectrum()
    }

    func setRain(_ on: Bool) { rainOn = on; pushWeather() }

    func setRedLight(_ on: Bool) { redLight = on }

    func setLowPower(_ on: Bool) {
        lowPower = on
        pilot.lowPower = on
    }

    func resize(width w: Double, height h: Double, pixelRatio r: Double) {
        width = w
        height = h
        pixelRatio = r
    }

    /// A few lines for `--log`.
    func describe() -> String {
        String(format: "time %.1f s · clock %.3f · exposure %.2f · night %.2f · origin %.0f, %.0f\n", time, sky.dayTime, exposure, sky.night, origin.x, origin.z)
            + ocean.describe() + "\n" + boat.describe() + "\n" + autopilot.describe()
            + String(format: "\nboat at %.3f, %.3f, %.3f · eye at %.3f, %.3f, %.3f", boat.position.x, boat.position.y, boat.position.z, eyePos.x, eyePos.y, eyePos.z)
    }

    // MARK: - Drawing

    /// A frame's shared uniforms for a camera.
    private func frameData(_ base: FrameData, world: simd_float4x4, proj: simd_float4x4) -> FrameData {
        var f = base
        let view = world.inverse
        f.view = view
        f.proj = proj
        f.viewProj = proj * view
        f.invProj = proj.inverse
        f.camWorld = world
        f.camera = V4(world.columns.3.xyz, base.camera.w)
        return f
    }

    /// Everything the renderer needs for this frame: the cameras and the shared uniforms.
    func plan(width w: Int, height h: Int, msaa: Bool) -> FramePlan {
        let hidden = Trawler.hidden
        if freeCamera != nil { placeCamera() }
        var f = FrameData()
        let d = weather.derived
        f.camera.w = Float(exposure)
        f.clock = V4(Float(time.truncatingRemainder(dividingBy: TIME_WRAP)), 0, 0, Float(1 / max(exposure, 1e-3)))
        f.haze = V4(Float(d.haze), Float(d.hazeFar), Float(rainAmount), Float(d.spray))
        f.weather = V4(Float(d.sea), Float(d.u10), Float(cos(weather.windDir)), Float(sin(weather.windDir)))
        f.origin = V4(Float(origin.x), Float(origin.z), 0, reflectOn ? 1 : 0)
        f.boat = V4(V3(boat.position), Float(boat.heading))
        f.screen = V4(Float(w), Float(h), Float(pixelRatio), msaa ? 1 : 0)
        f.landNear = terrain.nearFrame
        f.landFar = terrain.farFrame
        wake.write(&f)
        let eye = camera.matrix.columns.3
        sky.updateCloudField(camera: D2(Double(eye.x) + origin.x, Double(eye.z) + origin.z), wind: D2(cos(weather.windDir), sin(weather.windDir)))
        sky.write(&f)
        for i in 0..<min(4, marks.lamps.count) {
            setElement(&f.markLamps, i, marks.lamps[i])
            setElement(&f.markLampColor, i, V4(marks.lampColors[i], 0))
        }

        // The sun's shadow box, kept on the boat (scene.js: followShadow). Everything that casts a
        // shadow here is on her, so the box only has to be as big as she is; the map is drawn once a
        // frame rather than for every pass.
        let sunShadowOn = sky.sunLight.visible && !hidden.contains("shadows")
        f.sunShadow = sky.sunShadowMatrix(boat: V3(boat.position))
        f.sunDir.w = sunShadowOn ? 1 : 0
        if !sunShadowOn { setElement(&f.dirColor, 0, V4(sky.sunLight.irradiance, -1)) }
        setElement(&f.shadowBias, 0, Sky.sunShadowBias)

        // The wheelhouse's own lights.
        var lights = pilot.lights
        lights.points += instruments.glowLights
        f.fillSky = V4(lights.fillSky, 0)
        f.fillGround = V4(lights.fillGround, 0)
        for (i, l) in lights.window.prefix(2).enumerated() {
            setElement(&f.dirDir, 2 + i, V4(l.dir, 0))
            setElement(&f.dirColor, 2 + i, V4(l.color, Float(hidden.contains("shadows") ? -1 : l.shadowSlot)))
        }
        for (i, l) in lights.spots.prefix(6).enumerated() {
            setElement(&f.spotPos, i, V4(l.position, l.distance))
            setElement(&f.spotDir, i, V4(l.direction, l.decay))
            setElement(&f.spotColor, i, V4(l.color, Float(hidden.contains("shadows") ? -1 : l.shadowSlice)))
            setElement(&f.spotCone, i, V4(cos(l.angle), cos(l.angle * (1 - l.penumbra)), 0, 0))
        }
        for (i, l) in lights.points.prefix(4).enumerated() {
            setElement(&f.pointPos, i, V4(l.position, l.distance))
            setElement(&f.pointColor, i, V4(l.color, l.decay))
        }
        for (i, s) in lights.shadows.prefix(8).enumerated() {
            setElement(&f.houseShadow, i, s.matrix)
            setElement(&f.shadowBias, 1 + i, V4(s.normalBias, s.bias, 0, 0))
        }

        // The land in the water (scene.js: renderReflection). The terrain is drawn from the camera's
        // mirror image below the sea surface into a texture the sea looks its reflection up in. Only
        // the land goes in - the sea already has the sky per reflected ray from the table, which is a
        // better sky than a mirror could give it - and the mirror camera's near plane is laid onto the
        // water surface (the oblique-projection trick three's Reflector uses), because the terrain
        // carries the sea bed too and from below the surface the sea bed would otherwise come up as
        // land in the sky.
        let proj = simd_float4x4(perspectiveFovY: camera.fov * DEG, aspect: Float(w) / Float(h), near: 0.06, far: 42000)
        var mirror: (world: simd_float4x4, proj: simd_float4x4)?
        // The land is a million triangles and a mirror of it costs what it costs: every other frame
        // (every fourth in Low Power), which a reflection of a shoreline kilometres off never shows.
        reflectTick += 1
        if reflectTick % (lowPower ? 4 : 2) == 0 && !hidden.contains("reflection") {
            let p = camera.matrix.columns.3.xyz
            if p.y < 0.05 {
                reflectOn = false
            } else {
                let eye = V3(p.x, -p.y, p.z)
                var fwd = camera.matrix.direction(V3(0, 0, -1))
                fwd.y = -fwd.y
                var up = camera.matrix.direction(V3(0, 1, 0))
                up.y = -up.y
                let view = simd_float4x4(lookAt: eye, target: eye + fwd, up: up)
                let world = view.inverse
                // The oblique near plane: the water surface, in the mirror camera's own space. With a
                // 0...1 clip depth the near plane is the projection's third row itself, scaled so the
                // far corner on the plane's side still lands on the far plane (Lengyel).
                let clip = world.transpose * V4(0, 1, 0, 0)
                var pm = proj
                func sgn(_ v: Float) -> Float { v > 0 ? 1 : (v < 0 ? -1 : 0) }
                let q = proj.inverse * V4(sgn(clip.x), sgn(clip.y), 1, 1)
                let rows = pm.transpose
                let c = clip * (simd_dot(rows.columns.3, q) / simd_dot(clip, q))
                pm.columns.0.z = c.x; pm.columns.1.z = c.y; pm.columns.2.z = c.z; pm.columns.3.z = c.w
                reflectVP = pm * view
                reflectOn = true
                mirror = (world, pm)
            }
        }
        f.reflectVP = reflectVP
        f.origin.w = reflectOn ? 1 : 0

        let main = frameData(f, world: camera.matrix, proj: proj)
        list.rebuild([root])

        var plan = FramePlan(main: main)
        plan.exposure = Float(exposure)
        plan.night = sky.night
        plan.occlusion = !lowPower && !hidden.contains("ao")
        if sunShadowOn {
            var s = main
            s.viewProj = f.sunShadow
            plan.sunShadow = s
        }
        if !hidden.contains("shadows") {
            for slice in lights.refresh where slice < lights.shadows.count {
                var s = main
                s.viewProj = lights.shadows[slice].matrix
                plan.houseSlices.append((slice, s))
            }
        }
        if let mirror { plan.reflection = frameData(f, world: mirror.world, proj: mirror.proj) }

        // One face of the chrome's cube map (pilot.js: renderChromeEnvironment): one face every other
        // frame, a full refresh in twelve, a fifth of a second, which the eye does not see in a
        // reflection and which halves what this costs.
        cubeTick += 1
        if cubeTick % (lowPower ? 4 : 2) == 0 && !hidden.contains("chrome") && !hidden.contains("house") {
            let eye = pilot.group.worldMatrix.point(pilot.chromeEye)
            // Metal's cube faces (+X, -X, +Y, -Y, +Z, -Z) are left-handed: right, up, forward.
            let faces: [(V3, V3, V3)] = [
                (V3(0, 0, -1), V3(0, 1, 0), V3(1, 0, 0)), (V3(0, 0, 1), V3(0, 1, 0), V3(-1, 0, 0)),
                (V3(1, 0, 0), V3(0, 0, -1), V3(0, 1, 0)), (V3(1, 0, 0), V3(0, 0, 1), V3(0, -1, 0)),
                (V3(1, 0, 0), V3(0, 1, 0), V3(0, 0, 1)), (V3(-1, 0, 0), V3(0, 1, 0), V3(0, 0, -1)),
            ]
            let (right, up, fwd) = faces[cubeFace]
            let world = simd_float4x4(basisX: right, y: up, z: -fwd, position: eye)
            let cubeProj = simd_float4x4(perspectiveFovY: .pi / 2, aspect: 1, near: 0.05, far: 600)
            plan.chrome = (cubeFace, frameData(f, world: world, proj: cubeProj))
            cubeFace = (cubeFace + 1) % 6
        }
        return plan
    }

    /// The scene's own passes, before any camera's: the land's bakes, the sea's spectrum, her trail.
    func encodeSimulation(_ cb: MTLCommandBuffer) {
        terrain.encode(cb)
        ocean.encode(cb)
        wake.encode(cb)
    }

    /// Draws the scene into a pass: the opaque parts, the land, the sea (render order 10), the sky's
    /// dome behind them, then everything transparent in its render order.
    func draw(_ ctx: DrawContext) {
        let hidden = Trawler.hidden
        list.drawOpaque(ctx)
        if ctx.isShadow { return }
        if !hidden.contains("land") { terrain.draw(ctx) }
        if !hidden.contains("sea") { ocean.draw(ctx, sky: sky) }
        if !hidden.contains("sky") { sky.drawDome(ctx) }
        list.drawTransparent(ctx)
    }
}
