import Foundation
import simd

// Diorama — the window projection (offaxis.js). Pure maths.
//
// The screen is treated as a real window into the box. It lies in the plane z = 0 of the world, centred on the
// origin, `halfW` x `halfH` metres either side of it, and the box is behind it (-z). The viewer's eye is a real
// point in front of it (+z), measured by the camera. The picture that is right for that eye is the one a
// pinhole at the eye would cast onto the window's rectangle, which is a perspective projection whose frustum
// is NOT symmetric about its axis: it leans, so that its four side planes pass through the window's four edges
// wherever the eye is. (Kooima, "Generalized Perspective Projection", 2008; the trick behind Johnny Lee's
// head-tracked Wii demo.) Turning an ordinary camera toward the box instead would look plausible and be wrong:
// the walls would stop meeting the edges of the screen as the head moved.
//
// The camera therefore never rotates. It sits at the eye, looks straight down -z, and only its frustum moves.

/// A point in metres (the pure modules work in doubles, as the web version's do).
struct P3: Equatable {
    var x: Double, y: Double, z: Double
    init(_ x: Double, _ y: Double, _ z: Double) { self.x = x; self.y = y; self.z = z }
    var v3: V3 { V3(Float(x), Float(y), Float(z)) }
}

/// The nearest the eye may come to the window, in metres: the frustum degenerates as z goes to 0.
let MIN_EYE_Z = 0.12

/// The bounds of a frustum's near plane.
struct Frustum {
    var left: Double, right: Double, bottom: Double, top: Double, near: Double, far: Double

    /// three.js's `Matrix4.makePerspective(left, right, top, bottom, near, far)`, for Metal's 0...1 clip depth.
    var matrix: simd_float4x4 {
        let x = Float(2 * near / (right - left)), y = Float(2 * near / (top - bottom))
        let a = Float((right + left) / (right - left)), b = Float((top + bottom) / (top - bottom))
        let c = Float(far / (near - far)), d = Float(far * near / (near - far))
        return simd_float4x4(columns: (V4(x, 0, 0, 0), V4(0, y, 0, 0), V4(a, b, c, -1), V4(0, 0, d, 0)))
    }
}

/// The frustum for an eye at (x, y, z) metres in front of a window `halfW` x `halfH` metres either side of the
/// origin. Things in front of the window (z > 0) are drawn too, down to `near` metres from the eye, so an
/// object can stand out of the screen.
func windowFrustum(_ eye: P3, _ halfW: Double, _ halfH: Double, near: Double = 0.02, far: Double = 50) -> Frustum {
    let z = max(eye.z, MIN_EYE_Z)
    let k = near / z // similar triangles: the window's edges, scaled back to the near plane
    return Frustum(left: (-halfW - eye.x) * k, right: (halfW - eye.x) * k, bottom: (-halfH - eye.y) * k, top: (halfH - eye.y) * k,
                   near: near, far: far)
}

/// Where a world point lands on the screen for that eye and frustum, in normalised device coordinates
/// (x and y from -1 at the left/bottom edge to +1 at the right/top). For tests and for hit-testing.
func projectToNdc(_ point: P3, _ eye: P3, _ f: Frustum) -> (x: Double, y: Double)? {
    let z = max(eye.z, MIN_EYE_Z)
    let dx = point.x - eye.x, dy = point.y - eye.y, depth = z - point.z // depth in front of the eye
    if !(depth > 0) { return nil }
    let xn = dx * f.near / depth, yn = dy * f.near / depth // onto the near plane
    return ((2 * xn - (f.right + f.left)) / (f.right - f.left), (2 * yn - (f.top + f.bottom)) / (f.top - f.bottom))
}
