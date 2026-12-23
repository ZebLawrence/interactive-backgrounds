import Foundation
import simd

// The hull: a body with six degrees of freedom floating on the wave field the GPU is drawing,
// steered by a rudder and a propeller (boat.js).
//
// She is a west-coast steel trawler: 22.4 m overall, 6.6 m beam, 2.8 m draught, about 95 tonnes.
// Nothing about her motion is animated. The hull is cut into nine stations, each three columns
// wide; every frame each column is asked how deep it is under the sea surface at that very point,
// and the pressure on it is integrated. Heave, pitch and roll fall out of that, and so does the
// difference between a long swell (she follows it) and a short sea (she punches through it).
//
// Body axes: +x to starboard, +y up, +z aft, origin at the waterline amidships.
//
// `heading` is a true compass bearing: zero is north, and it increases to starboard the way every
// chart and every compass does. The world has x to the east and z to the south, so a bearing B
// points along (sin B, 0, -cos B); the body-to-world rotation is therefore built from -heading,
// and a positive yaw *rate* about the body's up axis turns her to port and so takes the bearing
// down. Getting that backwards is invisible in open water and sends the autopilot round the wrong
// side of every island, which is exactly what it did the first time.
//
// The numbers to check it against:
//   roll period      about 6.5 s, from the metacentric height a loaded trawler carries
//   pitch period     about 4 s
//   service speed    8.5 knots, half that in a head sea
//   roll amplitude   2-3 degrees in a calm, 20-30 degrees beam-on in a gale

let RHO = 1025.0 // kg/m^3, seawater
let GRAVITY = 9.81

struct HullStation {
    var z: Double, halfBeam: Double, depth: Double, freeboard: Double
}

struct Hull {
    var length = 22.4
    var beam = 6.6
    var draught = 2.8
    /// kg loaded: a 22 m steel trawler displaces about 200 tonnes, not the 95 a deadweight figure
    /// might suggest.
    var mass = 200000.0
    /// Where the mass sits above the keel. Raising it lowers the metacentric height, which is what
    /// makes a trawler tender: she rolls slowly and far rather than snapping back.
    var kg = 2.84
    /// Radii of gyration as fractions of beam and length: the usual naval-architecture rules of thumb.
    var kxx = 0.37
    var kyy = 0.25
    var kzz = 0.26
    /// Nine stations from the bow (-11.2 m) to the transom (+11.2 m). `halfBeam` is the half width at
    /// the waterline; `depth` is the *effective* depth, the sectional area divided by the waterline
    /// beam, so a station is modelled as a rectangle of the same area as the real section. That is
    /// what makes the displacement, the centre of buoyancy and the righting moment come out right
    /// without carrying a hull offset table.
    ///
    /// `freeboard` is how far the sheer stands above the waterline there. It matters as much as the
    /// depth does: a hull pushed under keeps gaining buoyancy only while there is still topside to
    /// immerse, and without it the columns saturate the moment she is pressed down and she has no
    /// restoring left at all. A trawler's sheer rises sharply forward, which is what keeps her dry.
    var stations = [
        HullStation(z: -11.2, halfBeam: 0.35, depth: 0.55, freeboard: 3.0),
        HullStation(z: -8.4, halfBeam: 1.35, depth: 1.15, freeboard: 2.7),
        HullStation(z: -5.6, halfBeam: 2.35, depth: 1.60, freeboard: 2.3),
        HullStation(z: -2.8, halfBeam: 3.05, depth: 1.80, freeboard: 1.9),
        HullStation(z: 0.0, halfBeam: 3.30, depth: 1.86, freeboard: 1.7),
        HullStation(z: 2.8, halfBeam: 3.28, depth: 1.86, freeboard: 1.6),
        HullStation(z: 5.6, halfBeam: 3.10, depth: 1.80, freeboard: 1.55),
        HullStation(z: 8.4, halfBeam: 2.80, depth: 1.62, freeboard: 1.55),
        HullStation(z: 11.2, halfBeam: 2.45, depth: 1.30, freeboard: 1.6),
    ]
    /// Added mass and added inertia, as fractions of the real ones. A hull drags a slab of water with
    /// it; in heave that slab is about as heavy as the boat.
    var addedHeave = 1.0
    var addedSway = 0.9
    var addedSurge = 0.08
    var addedRoll = 0.28
    var addedPitch = 0.8
    var addedYaw = 0.7
    /// Damping. Roll is the interesting one: a bare hull would roll for a minute, bilge keels and the
    /// skeg bring it down to a few cycles.
    var heaveDamp = 0.30 // fraction of critical
    var pitchDamp = 0.30
    var rollDampLinear = 0.055
    var rollDampQuad = 0.42 // bilge keels: the term that grows with the square of the roll rate
    var yawDamp = 2.0e6 // N m per rad/s
    var swayDrag = 9000.0 // N per (m/s)^2
    var swayLinear = 9000.0 // N per m/s
    var surgeDrag = 3900.0 // N per (m/s)^2: 78 kN of thrust gives 8.7 knots
    /// Propulsion and steering.
    var maxThrust = 78000.0 // N
    var rudderArea = 2.1 // m^2
    var rudderLiftSlope = 2.1
    var rudderArm = 10.4 // m abaft the centre of gravity
    var maxRudder = 32 * DEGd
    var rudderRate = 3.4 * DEGd // per second: a hydraulic ram, not a gaming wheel
    /// How hard a following sea shoves the stern round. Tuned so that running before a gale she
    /// yaws a few degrees either side and needs the wheel, which is what broaching feels like.
    var broachTorque = 1.9e6
    /// The wheelhouse eye, in body coordinates. Worked out from the window rather than guessed: at
    /// 1.58 m back from the glass, with the sill 0.74 m below the eye and the head 0.50 m above it,
    /// a 62 degree lens pitched three degrees down puts the glass across the middle 63% of the frame,
    /// the console's forward edge exactly on the sill, and the brass rail along the bottom.
    var eye = D3(0, 5.52, 0.18)
}

let HULL = Hull()

struct HullProperties {
    var waterplaneArea: Double, iLong: Double, iTrans: Double, volume: Double, displacement: Double
    var bm: Double, yb: Double, yg: Double, lcb: Double, kb: Double, gm: Double
}

/// What the station table adds up to: the displacement, the waterplane's second moments, and the
/// heights the stability depends on. Every one of these is a number a reader can check against a
/// real boat, which is why they are computed rather than typed in.
func hullProperties(_ hull: Hull = HULL) -> HullProperties {
    let st = hull.stations
    var area = 0.0, iLong = 0.0, iTrans = 0.0, volume = 0.0, momentY = 0.0, momentZ = 0.0
    for i in st.indices {
        let dz = i == 0 || i == st.count - 1
            ? (st[1].z - st[0].z) * 0.5
            : (st[i + 1].z - st[i - 1].z) * 0.5
        let w = 2 * st[i].halfBeam
        let a = w * dz
        area += a
        iLong += a * st[i].z * st[i].z
        iTrans += (w * w * w / 12) * dz
        volume += a * st[i].depth
        // The centroid of a rectangular section sits half its depth under the waterline.
        momentY += a * st[i].depth * (-st[i].depth * 0.5)
        momentZ += a * st[i].depth * st[i].z
    }
    let bm = iTrans / max(volume, 1e-6)
    let yb = momentY / max(volume, 1e-6) // centre of buoyancy, metres above the waterline (negative)
    let yg = hull.kg - hull.draught // centre of gravity, metres above the waterline
    // Where the buoyancy acts along her length. The weight has to sit at the same place or she
    // floats down by the head; this is the trim condition, and it is read off the hull rather than
    // guessed, so changing a station cannot quietly put her out of trim.
    let lcb = momentZ / max(volume, 1e-6)
    return HullProperties(waterplaneArea: area, iLong: iLong, iTrans: iTrans, volume: volume, displacement: volume * RHO,
                          bm: bm, yb: yb, yg: yg, lcb: lcb, kb: hull.draught + yb, gm: bm + yb - yg)
}

struct HullColumn {
    var x: Double, z: Double, area: Double, depth: Double, top: Double, bow: Bool
}

/// The columns the pressure is integrated over: three across each station.
func hullColumns(_ hull: Hull = HULL) -> [HullColumn] {
    let st = hull.stations
    var cols: [HullColumn] = []
    for i in st.indices {
        let dz = i == 0 || i == st.count - 1
            ? (st[1].z - st[0].z) * 0.5
            : (st[i + 1].z - st[i - 1].z) * 0.5
        let b = st[i].halfBeam
        // Three columns per station, at 0 and +/- b/sqrt(2), each a third of the strip's area. That
        // placement reproduces the strip's second moment about the centreline exactly, which is what
        // sets the righting moment and so the roll period.
        let area = (2 * b * dz) / 3
        let off = b * 0.5.squareRoot()
        for x in [-off, 0, off] {
            cols.append(HullColumn(x: x, z: st[i].z, area: area, depth: st[i].depth, top: st[i].depth + st[i].freeboard, bow: st[i].z < -7))
        }
    }
    return cols
}

/// The sea as the hull feels it: anything with a height and a slope at a point.
protocol SeaSurface: AnyObject {
    var time: Double { get }
    /// The sea state (0...1) and the wind's direction, if there is weather.
    var seaLevel: Double? { get }
    var windDirection: Double? { get }
    func sample(_ x: Double, _ z: Double, _ t: Double) -> (h: Double, sx: Double, sz: Double)
}

final class Boat {
    let ocean: SeaSurface
    let rng: Rng
    let hull = HULL
    let props: HullProperties
    let columns: [HullColumn]

    /// The state. Position is in render space (the scene's floating origin); the scene carries
    /// however many origin steps have gone by, so navigation still knows where she really is.
    var position = D3(0, 0, 0)
    var velocity = D3(0, 0, 0)
    /// Yaw: 0 is north (-z), positive turns to starboard.
    var heading: Double
    var pitch = 0.0
    var roll = 0.0
    /// Roll, pitch, yaw rates (rad/s) about the body axes.
    var rate = D3(0, 0, 0)

    var rudder = 0.0
    var rudderOrder = 0.0
    var throttle = 0.62
    var throttleOrder = 0.62
    var headingOrder: Double?

    /// The body-to-world rotation, row major.
    private(set) var R: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]
    var slamT = -99.0
    var slamStrength = 0.0
    private var lastHeaveAccel = 0.0
    var accel = D3(0, 0, 0)
    private var sinceStep = 0.0
    private(set) var bowDry = false

    private let inertiaRoll: Double, inertiaPitch: Double, inertiaYaw: Double

    init(_ ocean: SeaSurface, _ rng: Rng) {
        self.ocean = ocean
        self.rng = rng
        props = hullProperties(HULL)
        columns = hullColumns(HULL)
        heading = rng.range(0, TAUd)
        let m = HULL.mass
        inertiaRoll = m * pow(HULL.kxx * HULL.beam, 2)
        inertiaPitch = m * pow(HULL.kyy * HULL.length, 2)
        inertiaYaw = m * pow(HULL.kzz * HULL.length, 2)
        settle()
    }

    /// Puts her at rest in the water she is floating on, so the first frame is not a splash.
    func settle() {
        for _ in 0..<240 { integrate(1.0 / 60, true) }
        velocity = D3(0, 0, 0)
        rate = D3(0, 0, 0)
    }

    // MARK: - orders

    /// Orders a heading (radians).
    func steerTo(_ heading: Double) { headingOrder = heading }
    /// Orders a rudder angle directly, for a hand steer.
    func orderRudder(_ a: Double) { rudderOrder = clamp(a, -hull.maxRudder, hull.maxRudder) }
    func orderThrottle(_ t: Double) { throttleOrder = clamp01(t) }

    /// Speed through the water, in knots.
    var speedKnots: Double { toKnots((velocity.x * velocity.x + velocity.z * velocity.z).squareRoot()) }
    /// The direction she is actually making good, which is not her heading in a cross sea.
    var course: Double { atan2(velocity.x, -velocity.z) }

    // MARK: - the simulation

    /// Advances her. The physics runs at a fixed 1/120 s however long the frame was: a buoyancy
    /// integrator stepped with a frame's dt goes unstable the first time a frame stalls
    /// (guidelines section 3).
    func step(_ dt: Double) {
        let h = 1.0 / 120
        sinceStep += dt
        var steps = Int((sinceStep / h).rounded(.down))
        sinceStep -= Double(steps) * h
        steps = min(steps, 8) // after a long stall, catch up a little and let the rest go
        for _ in 0..<max(steps, 0) { integrate(h, false) }
        updateMatrix()
    }

    func integrate(_ h: Double, _ settling: Bool) {
        let P = props
        let cy = cos(-heading), sy = sin(-heading)
        let cr = cos(roll), sr = sin(roll)
        let cp = cos(pitch), sp = sin(pitch)

        // Body to world, R = Ry(-heading) Rx(pitch) Rz(roll), written out so the hot loop over
        // twenty-seven columns does not go through a matrix class. Forward is -z, starboard +x, up +y.
        let m00 = cy * cr + sy * sp * sr, m02 = sy * cp
        let m10 = cp * sr, m11 = cp * cr, m12 = -sp
        let m20 = -sy * cr + cy * sp * sr, m22 = cy * cp

        // A world-vertical unit force, expressed in the body frame: the middle row of R.
        let uyx = m10, uyy = m11, uyz = m12

        var fy = 0.0, tRoll = 0.0, tPitch = 0.0, tYaw = 0.0
        var wetArea = 0.0, slopeX = 0.0, slopeZ = 0.0, bowSub = 99.0
        let t = ocean.time
        for c in columns {
            // The column's top (the design waterline at that station), in world space.
            let wx = position.x + m00 * c.x + m02 * c.z
            let wy = position.y + m10 * c.x + m12 * c.z
            let wz = position.z + m20 * c.x + m22 * c.z
            let s = ocean.sample(wx, wz, t)
            // How much of the column is under water. Its foot is `depth` below its top, so a column
            // sitting exactly at its design waterline is fully immersed: that is what makes her float at
            // her marks rather than settling until the deck is awash.
            let sub = clamp(s.h - wy + c.depth, 0, c.top)
            if c.bow { bowSub = min(bowSub, sub) }
            if sub <= 1e-5 { continue }
            let f = RHO * GRAVITY * c.area * sub
            fy += f
            // The force acts at the centroid of the immersed part of the column, which is below the
            // waterline. That depth is not a detail: it is the whole of the KB term in the metacentric
            // height, and leaving it out makes her a great deal stiffer than she should be.
            let ry = -c.depth + sub * 0.5
            // torque = r x (f * uy), in the body frame.
            tRoll += f * (c.x * uyy - ry * uyx)
            tPitch += f * (ry * uyz - c.z * uyy)
            tYaw += f * (c.z * uyx - c.x * uyz)
            wetArea += c.area
            slopeX += s.sx * c.area
            slopeZ += s.sz * c.area
        }
        if wetArea > 1e-6 { slopeX /= wetArea; slopeZ /= wetArea }

        // Gravity at the centre of mass: above the waterline (the moment that makes her tender) and
        // over the centre of buoyancy along her length (so she floats on her marks, not by the head).
        let weight = hull.mass * GRAVITY
        tRoll -= weight * (0 * uyy - P.yg * uyx)
        tPitch -= weight * (P.yg * uyz - P.lcb * uyy)
        tYaw -= weight * (P.lcb * uyx - 0 * uyz)

        // --- heave ---
        let mEff = hull.mass * (1 + hull.addedHeave)
        let kHeave = RHO * GRAVITY * P.waterplaneArea
        let cHeave = 2 * hull.heaveDamp * (kHeave * mEff).squareRoot()
        let ay = (fy - weight - cHeave * velocity.y) / mEff
        velocity.y += ay * h
        position.y += velocity.y * h
        accel.y = ay

        // --- roll ---
        let iRoll = inertiaRoll * (1 + hull.addedRoll)
        let kRoll = RHO * GRAVITY * P.volume * max(P.gm, 0.12)
        let cRoll = 2 * hull.rollDampLinear * (kRoll * iRoll).squareRoot()
        let rollDamp = -cRoll * rate.x
            - hull.rollDampQuad * (kRoll * iRoll).squareRoot() * rate.x * abs(rate.x)
        rate.x += ((tRoll + rollDamp + rudderHeelMoment()) / iRoll) * h
        roll = clamp(roll + rate.x * h, -1.2, 1.2)

        // --- pitch ---
        let iPitch = inertiaPitch * (1 + hull.addedPitch)
        let kPitch = RHO * GRAVITY * P.iLong
        let cPitch = 2 * hull.pitchDamp * (kPitch * iPitch).squareRoot()
        rate.y += ((tPitch - cPitch * rate.y) / iPitch) * h
        pitch = clamp(pitch + rate.y * h, -0.5, 0.5)

        if settling { updateMatrix(); return }

        // --- the engine, the rudder and the way she goes ---
        throttle = approach(throttle, throttleOrder, 4.5, h)
        let want = clamp(rudderOrder, -hull.maxRudder, hull.maxRudder)
        rudder += clamp(want - rudder, -hull.rudderRate * h, hull.rudderRate * h)

        let fwdX = -m02, fwdZ = -m22 // the way she is pointing
        let sideX = m00, sideZ = m20 // to starboard
        let along = velocity.x * fwdX + velocity.z * fwdZ
        let sideways = velocity.x * sideX + velocity.z * sideZ
        // Resistance rises steeply punching into a sea, which is why she slows down in a gale.
        let seaDrag = 1 + 2.2 * clamp01(ocean.seaLevel ?? 0) * headSeaFactor(fwdX, fwdZ)
        let alongAccel = (throttle * hull.maxThrust - hull.surgeDrag * seaDrag * along * abs(along))
            / (hull.mass * (1 + hull.addedSurge))
        let sideAccel = -(hull.swayDrag * sideways * abs(sideways) + hull.swayLinear * sideways)
            / (hull.mass * (1 + hull.addedSway))
        velocity.x += (alongAccel * fwdX + sideAccel * sideX) * h
        velocity.z += (alongAccel * fwdZ + sideAccel * sideZ) * h
        // The slope of the water she is sitting on gives her a shove downhill: that is what makes her
        // surge on the back of a swell and get thrown about in a steep sea.
        velocity.x -= GRAVITY * slopeX * 0.16 * h
        velocity.z -= GRAVITY * slopeZ * 0.16 * h
        position.x += velocity.x * h
        position.z += velocity.z * h

        // --- yaw ---
        let iYaw = inertiaYaw * (1 + hull.addedYaw)
        // A rudder only bites when there is water going past it; the propeller's race keeps a little
        // of that even at dead slow, which is how a boat can be steered while barely moving.
        let flow = abs(along) + 1.1 * throttle
        let lift = 0.5 * RHO * hull.rudderArea * flow * flow * hull.rudderLiftSlope * sin(rudder)
        var yawTorque = -lift * hull.rudderArm * (along >= 0 ? 1 : -1)
        // The sea's own slope under her pushes the stern round: broaching, running before a gale.
        yawTorque += (slopeX * fwdZ - slopeZ * fwdX) * hull.broachTorque
        yawTorque += tYaw
        yawTorque -= hull.yawDamp * rate.z
        rate.z += (yawTorque / iYaw) * h
        // A positive yaw rate about the body's up axis turns her to port, so the bearing comes down.
        heading -= rate.z * h
        if heading > Double.pi { heading -= TAUd }
        if heading < -Double.pi { heading += TAUd }

        // --- slamming ---
        // The forefoot comes out of the water and crashes back in: a big upward acceleration the moment
        // it re-enters. The threshold is in g, so it is a figure that can be checked against the real
        // thing (a working boat slams at about 1 g).
        if ay > 9.0 && lastHeaveAccel <= 9.0 && bowDry {
            slamT = ocean.time
            slamStrength = clamp01((ay - 9) / 20)
        }
        lastHeaveAccel = ay
        bowDry = bowSub < 0.18
        updateMatrix()
    }

    /// A rudder hard over heels her outward; it is small, but it is there and you feel it.
    func rudderHeelMoment() -> Double {
        let speed2 = velocity.x * velocity.x + velocity.z * velocity.z
        return -sin(rudder) * speed2 * 9000
    }

    /// 1 when the sea is on the nose, 0 when it is astern: how much harder she has to push.
    func headSeaFactor(_ fwdX: Double, _ fwdZ: Double) -> Double {
        guard ocean.seaLevel != nil else { return 0.5 }
        // A missing wind direction would be NaN here and NaN everywhere a step later.
        let d = ocean.windDirection ?? 0
        let dir = d.isFinite ? d : 0
        let wx = cos(dir), wz = sin(dir)
        return clamp01(0.5 - 0.5 * (fwdX * wx + fwdZ * wz))
    }

    /// Rebuilds the body-to-world rotation: R = Ry(-heading) Rx(pitch) Rz(roll).
    func updateMatrix() {
        let cy = cos(-heading), sy = sin(-heading)
        let cr = cos(roll), sr = sin(roll)
        let cp = cos(pitch), sp = sin(pitch)
        R[0] = cy * cr + sy * sp * sr; R[1] = -cy * sr + sy * sp * cr; R[2] = sy * cp
        R[3] = cp * sr; R[4] = cp * cr; R[5] = -sp
        R[6] = -sy * cr + cy * sp * sr; R[7] = sy * sr + cy * sp * cr; R[8] = cy * cp
    }

    /// A body point in world (render) space.
    func toWorld(_ x: Double, _ y: Double, _ z: Double) -> D3 {
        D3(position.x + R[0] * x + R[1] * y + R[2] * z,
           position.y + R[3] * x + R[4] * y + R[5] * z,
           position.z + R[6] * x + R[7] * y + R[8] * z)
    }

    /// A body direction in world space (no translation).
    func toWorldDir(_ x: Double, _ y: Double, _ z: Double) -> D3 {
        D3(R[0] * x + R[1] * y + R[2] * z, R[3] * x + R[4] * y + R[5] * z, R[6] * x + R[7] * y + R[8] * z)
    }

    /// The body-to-world transform as a matrix (scene.js: boatMatrix).
    var matrix: simd_float4x4 {
        simd_float4x4(columns: (
            V4(Float(R[0]), Float(R[3]), Float(R[6]), 0),
            V4(Float(R[1]), Float(R[4]), Float(R[7]), 0),
            V4(Float(R[2]), Float(R[5]), Float(R[8]), 0),
            V4(Float(position.x), Float(position.y), Float(position.z), 1)))
    }

    /// Seconds since the last slam.
    func slamAge(_ now: Double) -> Double { now - slamT }

    /// A line for the --stats overlay.
    func describe() -> String {
        let deg = 180 / Double.pi
        let hdg = (heading * deg + 360).truncatingRemainder(dividingBy: 360)
        return String(format: "%.1f kn · heading %.0f deg · roll %.1f deg · pitch %.1f deg · rudder %.0f deg · GM %.2f m",
                      speedKnots, hdg, roll * deg, pitch * deg, rudder * deg, props.gm)
    }
}

/// Lets go of her in still water with a 20 degree list and measures what she does: the roll period
/// and how fast it dies away.
func rollDecay(_ boat: Boat, seconds: Double = 60, dt: Double = 1.0 / 120) -> (period: Double, decay: Double, peaks: Int) {
    var samples: [(t: Double, roll: Double)] = []
    boat.roll = 20 * DEGd
    boat.rate = D3(0, 0, 0)
    boat.velocity = D3(0, 0, 0)
    let n = Int(seconds / dt)
    for i in 0..<n {
        boat.integrate(dt, true)
        samples.append((Double(i) * dt, boat.roll))
    }
    // Successive peaks give the period and the decay.
    var peaks: [(t: Double, roll: Double)] = []
    if samples.count > 2 {
        for i in 1..<(samples.count - 1) {
            let a = samples[i - 1].roll, b = samples[i].roll, c = samples[i + 1].roll
            if abs(b) > abs(a) && abs(b) > abs(c) { peaks.append(samples[i]) }
        }
    }
    let period = peaks.count > 2 ? (peaks[peaks.count - 1].t - peaks[0].t) / Double(peaks.count - 1) * 2 : Double.nan
    let decay = peaks.count > 2 ? abs(peaks[2].roll / peaks[0].roll) : Double.nan
    return (period, decay, peaks.count)
}
