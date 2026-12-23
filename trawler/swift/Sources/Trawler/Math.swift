import Foundation
import simd

// The toolbox: vectors, transforms, and the web version's mathutil.js (maths, seeded randomness,
// noise and the shader clock). The pure modules (Boat, Nav, OceanSpec, SeaState, Fft) work in
// Double, as JavaScript does, so their numbers match the web version's tests; everything that
// only feeds the GPU works in Float.

typealias V2 = SIMD2<Float>
typealias V3 = SIMD3<Float>
typealias V4 = SIMD4<Float>
typealias D2 = SIMD2<Double>
typealias D3 = SIMD3<Double>

let TAU = Float.pi * 2
let TAUd = Double.pi * 2
let DEG = Float.pi / 180
let DEGd = Double.pi / 180

extension SIMD3 where Scalar == Float {
    var length: Float { simd_length(self) }
    var lengthSquared: Float { simd_length_squared(self) }

    /// Normalised copy, or zero for (near) zero vectors.
    var normalized: V3 {
        let l = length
        return l > 1e-12 ? self / l : .zero
    }

    func distance(to o: V3) -> Float { simd_distance(self, o) }
    func dot(_ o: V3) -> Float { simd_dot(self, o) }
    func cross(_ o: V3) -> V3 { simd_cross(self, o) }
    init(_ d: D3) { self.init(Float(d.x), Float(d.y), Float(d.z)) }
}

extension SIMD3 where Scalar == Double {
    var length: Double { simd_length(self) }
    /// mathutil.js's `Vec3.lengthXZ`.
    var lengthXZ: Double { (x * x + z * z).squareRoot() }
    init(_ v: V3) { self.init(Double(v.x), Double(v.y), Double(v.z)) }
}

extension SIMD4 where Scalar == Float {
    var xyz: V3 { V3(x, y, z) }
}

extension SIMD2 where Scalar == Float {
    var length: Float { simd_length(self) }
}

@inline(__always) func clamp<T: Comparable>(_ x: T, _ lo: T, _ hi: T) -> T { min(max(x, lo), hi) }
@inline(__always) func clamp01(_ x: Float) -> Float { min(max(x, 0), 1) }
@inline(__always) func clamp01(_ x: Double) -> Double { min(max(x, 0), 1) }
@inline(__always) func lerp(_ a: Float, _ b: Float, _ t: Float) -> Float { a + (b - a) * t }
@inline(__always) func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
@inline(__always) func lerp(_ a: V3, _ b: V3, _ t: Float) -> V3 { a + (b - a) * t }

@inline(__always) func smoothstep(_ e0: Float, _ e1: Float, _ x: Float) -> Float {
    let d = e1 - e0
    let t = clamp((x - e0) / (d != 0 ? d : 1e-9), 0, 1)
    return t * t * (3 - 2 * t)
}

@inline(__always) func smoothstep(_ e0: Double, _ e1: Double, _ x: Double) -> Double {
    let d = e1 - e0
    let t = clamp((x - e0) / (d != 0 ? d : 1e-9), 0, 1)
    return t * t * (3 - 2 * t)
}

/// Maps x from [a0, a1] onto [b0, b1], clamped.
@inline(__always) func remap(_ x: Double, _ a0: Double, _ a1: Double, _ b0: Double, _ b1: Double) -> Double {
    let d = a1 - a0
    return b0 + (b1 - b0) * clamp((x - a0) / (d != 0 ? d : 1e-9), 0, 1)
}

/// Critically damped approach of `x` toward `target` with time constant `tau` seconds.
@inline(__always) func approach(_ x: Float, _ target: Float, _ tau: Float, _ dt: Float) -> Float {
    target + (x - target) * exp(-dt / max(tau, 1e-4))
}
@inline(__always) func approach(_ x: Double, _ target: Double, _ tau: Double, _ dt: Double) -> Double {
    target + (x - target) * exp(-dt / max(tau, 1e-4))
}

/// Shortest signed difference from angle `a` to angle `b`, in (-pi, pi] (the web version's `angleDiff`).
func angleDiff(_ a: Double, _ b: Double) -> Double {
    var d = (b - a).truncatingRemainder(dividingBy: TAUd)
    if d > .pi { d -= TAUd }
    if d <= -.pi { d += TAUd }
    return d
}
func angleDiff(_ a: Float, _ b: Float) -> Float { Float(angleDiff(Double(a), Double(b))) }

/// Angle `a` eased toward `b` the short way round.
func approachAngle(_ a: Double, _ b: Double, _ tau: Double, _ dt: Double) -> Double {
    a + angleDiff(a, b) * (1 - exp(-dt / max(tau, 1e-4)))
}
func approachAngle(_ a: Float, _ b: Float, _ tau: Float, _ dt: Float) -> Float {
    a + angleDiff(a, b) * (1 - exp(-dt / max(tau, 1e-4)))
}

/// Knots to metres a second, and back.
@inline(__always) func knots(_ kn: Double) -> Double { kn * 0.514444 }
@inline(__always) func toKnots(_ ms: Double) -> Double { ms / 0.514444 }

// MARK: - Seeded randomness
//
// Every scene is rebuilt from one seed, and a reseed must change everything, so each part of the
// build takes a named fork rather than sharing one stream.

/// FNV-1a over a string, mixed with a seed: names a deterministic sub-stream.
func hashName(_ name: String, _ seed: UInt32 = 0) -> UInt32 {
    var h: UInt32 = 2166136261 ^ seed
    for c in name.utf16 {
        h ^= UInt32(c)
        h = h &* 16777619
    }
    return h
}

/// mulberry32, as the web version's `Rng`: the same seed gives the same numbers as in the browser.
final class Rng {
    let seed: UInt32
    private var a: UInt32

    init(_ seed: UInt32 = 1) { self.seed = seed; a = seed }

    /// A named child stream: the same name and seed always give the same numbers.
    func fork(_ name: String) -> Rng { Rng(hashName(name, seed)) }

    func next() -> Double {
        a = a &+ 0x6D2B_79F5
        var t = a
        t = (t ^ (t >> 15)) &* (t | 1)
        t ^= t &+ ((t ^ (t >> 7)) &* (t | 61))
        return Double(t ^ (t >> 14)) / 4_294_967_296
    }

    func range(_ lo: Double, _ hi: Double) -> Double { lo + next() * (hi - lo) }
    func rangeF(_ lo: Float, _ hi: Float) -> Float { Float(range(Double(lo), Double(hi))) }
    func int(_ lo: Int, _ hi: Int) -> Int { lo + Int(floor(next() * Double(hi - lo + 1))) }
    func coin(_ p: Double = 0.5) -> Bool { next() < p }
    func pick<T>(_ a: [T]) -> T { a[Int(floor(next() * Double(a.count)))] }
    /// Roughly bell-shaped, in (-1, 1).
    func gauss() -> Double { (next() + next() + next() - 1.5) / 1.5 }
    /// A proper normal deviate (Box–Muller), for noise processes.
    func normal() -> Double {
        var u = 0.0
        while u == 0 { u = next() }
        return (-2 * log(u)).squareRoot() * cos(TAUd * next())
    }
    /// Shuffles in place.
    func shuffle<T>(_ a: inout [T]) {
        var i = a.count - 1
        while i > 0 {
            let j = Int(floor(next() * Double(i + 1)))
            a.swapAt(i, j)
            i -= 1
        }
    }
}

// MARK: - Noise (mathutil.js: integer hashes, so the patterns match the web version's)

@inline(__always) private func imul(_ a: Int32, _ b: Int32) -> Int32 { a &* b }

/// JavaScript's `x | 0` for a number already integral or not.
@inline(__always) private func toInt32(_ x: Double) -> Int32 {
    guard x.isFinite else { return 0 }
    return Int32(truncatingIfNeeded: Int64(x.rounded(.towardZero)))
}

func hash2(_ x: Double, _ y: Double) -> Double {
    var h = imul(toInt32(x), 374761393) ^ imul(toInt32(y), 668265263)
    h = imul(h ^ Int32(bitPattern: UInt32(bitPattern: h) >> 13), 1274126177)
    return Double(UInt32(bitPattern: h) ^ (UInt32(bitPattern: h) >> 16)) / 4_294_967_296
}

func hash3(_ x: Double, _ y: Double, _ z: Double) -> Double {
    var h = imul(toInt32(x), 374761393) ^ imul(toInt32(y), 668265263) ^ imul(toInt32(z), Int32(bitPattern: 2246822519))
    h = imul(h ^ Int32(bitPattern: UInt32(bitPattern: h) >> 13), 1274126177)
    return Double(UInt32(bitPattern: h) ^ (UInt32(bitPattern: h) >> 16)) / 4_294_967_296
}

/// Smooth value noise in [0, 1].
func noise2(_ x: Double, _ y: Double) -> Double {
    let xi = floor(x), yi = floor(y)
    let fx = x - xi, fy = y - yi
    let ux = fx * fx * (3 - 2 * fx), uy = fy * fy * (3 - 2 * fy)
    let a = hash2(xi, yi), b = hash2(xi + 1, yi), c = hash2(xi, yi + 1), d = hash2(xi + 1, yi + 1)
    return lerp(lerp(a, b, ux), lerp(c, d, ux), uy)
}

func fbm2(_ x: Double, _ y: Double, _ octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2.03) -> Double {
    var v = 0.0, amp = 0.5, f = 1.0, sum = 0.0
    for i in 0..<octaves {
        v += noise2(x * f + Double(i) * 17.3, y * f + Double(i) * 9.1) * amp
        sum += amp
        amp *= gain
        f *= lacunarity
    }
    return v / sum
}

/// 1D value noise in [0, 1], for slow drifting quantities (wind, weather).
func noise1(_ x: Double) -> Double {
    let i = floor(x), f = x - i
    let u = f * f * (3 - 2 * f)
    return lerp(hash2(i, 0), hash2(i + 1, 0), u)
}

func fbm1(_ x: Double, _ octaves: Int = 4) -> Double {
    var v = 0.0, amp = 0.5, f = 1.0, sum = 0.0
    for i in 0..<octaves {
        v += noise1(x * f + Double(i) * 31.7) * amp
        sum += amp
        amp *= 0.5
        f *= 2.07
    }
    return v / sum
}

// MARK: - Shader clock

/// The shader clock wraps hourly so float precision holds however long the app runs; every
/// animation frequency is quantised to a whole number of cycles per wrap so the wrap is invisible.
let TIME_WRAP: Double = 3600
let QK = TIME_WRAP / TAUd
func quantize(_ w: Double) -> Double { (w * QK).rounded() / QK }

// MARK: - Transforms

func quat(_ angle: Float, _ axis: V3) -> simd_quatf { simd_quatf(angle: angle, axis: simd_normalize(axis)) }

/// `quatAxis(angle, x, y, z)`.
func quatAxis(_ angle: Float, _ x: Float, _ y: Float, _ z: Float) -> simd_quatf {
    simd_quatf(angle: angle, axis: simd_normalize(V3(x, y, z)))
}

/// The rotation taking unit vector `a` to unit vector `b` (three's `setFromUnitVectors`).
func quatFromTo(_ a: V3, _ b: V3) -> simd_quatf {
    let a = a.normalized, b = b.normalized
    var r = a.dot(b) + 1
    if r < 1e-6 {
        // Opposite: any perpendicular axis, as three picks it.
        r = 0
        if abs(a.x) > abs(a.z) { return simd_normalize(simd_quatf(ix: -a.y, iy: a.x, iz: 0, r: r)) }
        return simd_normalize(simd_quatf(ix: 0, iy: -a.z, iz: a.y, r: r))
    }
    let c = a.cross(b)
    return simd_normalize(simd_quatf(ix: c.x, iy: c.y, iz: c.z, r: r))
}

extension simd_quatf {
    static let identity = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)

    /// three.js's `Quaternion.setFromEuler` with the given order ("XYZ" by default, "YXZ" for cameras).
    init(euler e: V3, order: String = "XYZ") {
        let qx = simd_quatf(angle: e.x, axis: V3(1, 0, 0))
        let qy = simd_quatf(angle: e.y, axis: V3(0, 1, 0))
        let qz = simd_quatf(angle: e.z, axis: V3(0, 0, 1))
        switch order {
        case "YXZ": self = qy * qx * qz
        case "ZXY": self = qz * qx * qy
        case "ZYX": self = qz * qy * qx
        case "YZX": self = qy * qz * qx
        case "XZY": self = qx * qz * qy
        default: self = qx * qy * qz
        }
    }
}

/// A model matrix from a position, rotation and scale, as an Object3D composes them.
func compose(_ p: V3, _ q: simd_quatf, _ s: V3 = V3(1, 1, 1)) -> simd_float4x4 {
    simd_float4x4(translation: p) * simd_float4x4(q) * simd_float4x4(scale: s)
}

extension simd_float4x4 {
    init(translation t: V3) {
        self = matrix_identity_float4x4
        columns.3 = V4(t, 1)
    }

    init(scale s: V3) {
        self = simd_float4x4(diagonal: V4(s, 1))
    }

    /// A perspective projection for Metal's 0...1 clip depth. `fovY` in radians.
    init(perspectiveFovY fovY: Float, aspect: Float, near: Float, far: Float) {
        let ys = 1 / tan(fovY / 2), xs = ys / aspect, zs = far / (near - far)
        self.init(columns: (V4(xs, 0, 0, 0), V4(0, ys, 0, 0), V4(0, 0, zs, -1), V4(0, 0, zs * near, 0)))
    }

    /// A transform whose x, y, z axes are the given vectors, at `position`.
    init(basisX x: V3, y: V3, z: V3, position p: V3) {
        self.init(columns: (V4(x, 0), V4(y, 0), V4(z, 0), V4(p, 1)))
    }

    init(rotationX a: Float) {
        let c = cos(a), s = sin(a)
        self.init(columns: (V4(1, 0, 0, 0), V4(0, c, s, 0), V4(0, -s, c, 0), V4(0, 0, 0, 1)))
    }

    init(rotationY a: Float) {
        let c = cos(a), s = sin(a)
        self.init(columns: (V4(c, 0, -s, 0), V4(0, 1, 0, 0), V4(s, 0, c, 0), V4(0, 0, 0, 1)))
    }

    init(rotationZ a: Float) {
        let c = cos(a), s = sin(a)
        self.init(columns: (V4(c, s, 0, 0), V4(-s, c, 0, 0), V4(0, 0, 1, 0), V4(0, 0, 0, 1)))
    }

    /// three.js's `rotation.set(x, y, z)` with the default XYZ order.
    init(eulerXYZ e: V3) {
        self = simd_float4x4(rotationX: e.x) * simd_float4x4(rotationY: e.y) * simd_float4x4(rotationZ: e.z)
    }

    /// The view matrix of a camera at `eye` looking at `target` (as `Object3D.lookAt` turns a camera).
    init(lookAt eye: V3, target: V3, up: V3 = V3(0, 1, 0)) {
        var z = (eye - target).normalized
        if z.lengthSquared == 0 { z = V3(0, 0, 1) }
        var x = up.cross(z).normalized
        if x.lengthSquared == 0 {
            // up and z parallel: nudge, as three does.
            z = (z + V3(abs(up.z) == 1 ? 0.0001 : 0, 0, abs(up.z) == 1 ? 0 : 0.0001)).normalized
            x = up.cross(z).normalized
        }
        let y = z.cross(x)
        self = simd_float4x4(basisX: x, y: y, z: z, position: eye).inverse
    }

    /// An orthographic projection for Metal's 0...1 clip depth.
    init(orthoLeft l: Float, right r: Float, bottom b: Float, top t: Float, near n: Float, far f: Float) {
        self.init(columns: (V4(2 / (r - l), 0, 0, 0), V4(0, 2 / (t - b), 0, 0), V4(0, 0, -1 / (f - n), 0),
                            V4(-(r + l) / (r - l), -(t + b) / (t - b), -n / (f - n), 1)))
    }

    /// The upper-left 3x3.
    var upper3: simd_float3x3 {
        simd_float3x3(V3(columns.0.x, columns.0.y, columns.0.z), V3(columns.1.x, columns.1.y, columns.1.z),
                      V3(columns.2.x, columns.2.y, columns.2.z))
    }

    /// A point through this transform.
    func point(_ p: V3) -> V3 { let w = self * V4(p, 1); return V3(w.x, w.y, w.z) }
    /// A direction through this transform (no translation).
    func direction(_ d: V3) -> V3 { let w = self * V4(d, 0); return V3(w.x, w.y, w.z) }
    var translation: V3 { V3(columns.3.x, columns.3.y, columns.3.z) }
}

extension CGSize {
    static func * (s: CGSize, k: CGFloat) -> CGSize { CGSize(width: s.width * k, height: s.height * k) }
}

/// The element of `a` at index `i`, wrapping either way.
@inline(__always) func cyc<T>(_ a: [T], _ i: Int) -> T { a[((i % a.count) + a.count) % a.count] }
