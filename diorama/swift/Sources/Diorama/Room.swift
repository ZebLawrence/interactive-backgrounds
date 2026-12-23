import Foundation
import simd

// Diorama — the box. This is the proof of concept's "skin": the plainest thing that shows the effect (room.js).
//
// A skin is whatever lives behind the window. The shell (Diorama.swift) owns the eye and the window projection,
// and asks a skin for only what `Skin` lists: the window is `width` x `height` metres in the plane z = 0, centred
// on the origin, and the world is in metres, at real size, behind it (-z).
//
// Everything here is sized from the window, so the box's open face is exactly the screen: its four walls
// leave from the four edges of the glass, which is what makes the screen read as an opening and not a picture.
//
// What is in it is chosen to give the eye depth to measure: a ruled grid on every wall (its lines converge
// and slide against each other as the head moves), things hung at different depths that pass in front of one
// another, shadows that pin each thing to a wall, and one ball on a rod that comes out of the screen.

/// The source of every random number the scenes draw (the web version's `Math.random`): `--seed n` makes a run
/// come out the same twice.
enum Rand {
    static var seeded: Seeded?
    static func unit() -> Double { seeded?.next() ?? Double.random(in: 0..<1) }
}

/// What the shell hands a skin when it builds one.
struct SkinContext {
    /// The window, in metres.
    let width: Float, height: Float
    let lowPower: Bool
    /// The skin's saved mood or chapter (the computer's lighting, the office's night, the theatre's scene), or "".
    let mode: String
    /// A line for the viewer (a chapter's caption), shown for a few seconds.
    let say: (String) -> Void
}

/// What the shell asks of a skin.
protocol Skin: AnyObject {
    /// Everything behind the glass.
    var world: World { get }
    /// How it wants to be finished (contact shadows, bloom, exposure); nil asks for little.
    var look: Look? { get }
    /// Its bounced light, if it has any.
    var gi: GI? { get }
    /// The layers the viewer's camera draws (the probes and the reflection cube have their own).
    var cameraLayers: UInt32 { get }
    /// Advance by `dt` seconds; `eye` is the viewer's eye in the window frame.
    func step(_ dt: Float, _ time: Float, _ eye: V3)
    /// Just before a frame is drawn.
    func update()
    /// The name of the current mode and what the menu calls the choice; nil if the skin has none.
    var modeName: String? { get }
    var modeLabel: String { get }
    /// Moves to the next mode; returns its key (to be saved).
    func cycleMode() -> String?
    /// A click on the glass.
    func knock()
    /// Starts one of the things that happen by themselves, by name (nil: the next); returns what started.
    @discardableResult func trigger(_ name: String?) -> String?
    /// `--log`: say what is going on.
    func log()
}

extension Skin {
    var look: Look? { nil }
    var gi: GI? { nil }
    var cameraLayers: UInt32 { ~0 }
    func update() {}
    var modeName: String? { nil }
    var modeLabel: String { "Lighting" }
    func cycleMode() -> String? { nil }
    func knock() {}
    @discardableResult func trigger(_ name: String?) -> String? { nil }
    func log() {}
}

private let PALETTE = [0xe4572e, 0xf2a541, 0x4c9f70, 0x3d7ea6, 0x8e6bbf, 0xe8e4dc]

/// One cell of the wall ruling: a pale tile with a darker line round its edge. Tiled, mipmapped.
private func gridTexture() -> Tex {
    let n = 256, c = Canvas(n, n)
    let g = c.context2D
    g.fillStyle = "#c9ced2"; g.fillRect(0, 0, Double(n), Double(n))
    g.strokeStyle = "#59646d"; g.lineWidth = 5; g.strokeRect(0, 0, Double(n), Double(n)) // half of it falls on each neighbour
    return Tex(c, srgb: true, repeats: true)
}

final class Room: Skin {
    let world = World()
    private let group = Group()
    private struct Swinger { let pivot: Node, body: Node; let period: Float, amp: Float, phase: Float, spin: Float }
    private var swingers: [Swinger] = []
    let depth: Float

    init(_ ctx: SkinContext) {
        let W = ctx.width, H = ctx.height, D = max(W, H) * 0.85
        depth = D
        let cell = H / 8

        // --- The five walls ---
        let base = gridTexture()
        func wall(_ w: Float, _ h: Float, _ pos: V3, _ rot: V3) {
            let mat = Material(roughness: 0.92, metalness: 0, map: base)
            mat.uvRepeat = V2(max(1, (w / cell).rounded()), max(1, (h / cell).rounded()))
            let m = Node(Geometry.plane(w, h), mat)
            m.position = pos; m.rotation = rot
            m.receiveShadow = true
            group.add(m)
        }
        let q = Float.pi / 2
        wall(W, H, V3(0, 0, -D), V3(0, 0, 0))               // back
        wall(W, D, V3(0, -H / 2, -D / 2), V3(-q, 0, 0))     // floor
        wall(W, D, V3(0, H / 2, -D / 2), V3(q, 0, 0))       // ceiling
        wall(D, H, V3(-W / 2, 0, -D / 2), V3(0, q, 0))      // left
        wall(D, H, V3(W / 2, 0, -D / 2), V3(0, -q, 0))      // right

        // --- Light: one lamp inside the box, up near the front, so everything throws a shadow back and down ---
        let hemi = Light.hemisphere(rgb(0xdfe8f2), rgb(0x9a958a), 1.9)
        let lamp = Light.point(rgb(0xfff1dc), 3.0 * H * H, distance: 0, decay: 2)
        lamp.position = V3(-W * 0.12, H * 0.2, -D * 0.2)
        lamp.castShadow = true
        lamp.shadowMapSize = 1024
        lamp.shadowNear = H * 0.02
        lamp.shadowFar = (W + H + D) * 1.2
        lamp.shadowBias = -0.003
        group.add(hemi, lamp)

        // --- The things in it ---
        func mat(_ i: Int, _ rough: Float = 0.45) -> Material {
            Material(color: rgb(PALETTE[i % PALETTE.count]), roughness: rough, metalness: 0.05)
        }
        let threadMat = Material(color: rgb(0x30343a), roughness: 0.8)
        @discardableResult func add(_ geo: MeshData, _ material: Material, _ parent: Node? = nil) -> Node {
            let m = Node(geo, material)
            m.castShadow = true; m.receiveShadow = true
            (parent ?? group).add(m)
            return m
        }
        let s = H // every size below is a fraction of the window's height

        // Hung from the ceiling on threads, at depths from just behind the glass to nearly the back wall.
        let shapes: [() -> MeshData] = [
            { Geometry.sphere(radius: 0.055 * s, widthSegments: 48, heightSegments: 32) },
            { Geometry.box(0.09 * s, 0.09 * s, 0.09 * s) },
            { Geometry.octahedron(radius: 0.07 * s) },
            { Geometry.torus(radius: 0.05 * s, tube: 0.02 * s, radialSegments: 24, tubularSegments: 64) },
            { Geometry.icosahedronFlat(radius: 0.06 * s) },
            { Geometry.cone(radius: 0.05 * s, height: 0.11 * s, radialSegments: 40) },
        ]
        //                      x (of W)  drop (of H)  z (of D)
        let hung: [(Float, Float, Float)] = [(-0.34, 0.30, -0.14), (0.30, 0.52, -0.26), (-0.12, 0.62, -0.44), (0.38, 0.28, -0.58),
                                             (-0.30, 0.48, -0.72), (0.08, 0.34, -0.86)]
        for (i, (x, drop, z)) in hung.enumerated() {
            let pivot = Group()
            pivot.position = V3(x * W, H / 2, z * D)
            group.add(pivot)
            let len = drop * H
            let thread = add(Geometry.cylinder(top: 0.0022 * s, bottom: 0.0022 * s, height: len, radialSegments: 6), threadMat, pivot)
            thread.position.y = -len / 2
            let body = add(shapes[i % shapes.count](), mat(i), pivot)
            body.position.y = -len
            // A real pendulum of this length swings in 2 pi sqrt(L / g) seconds; a few degrees of it is plenty.
            let period = 2 * Float.pi * (len / 9.81).squareRoot()
            swingers.append(Swinger(pivot: pivot, body: body, period: period * 3, amp: 0.035 + 0.02 * Float((i * 7) % 3), phase: Float(i) * 1.7,
                                    spin: 0.12 + 0.05 * Float(i % 3)))
        }

        // Standing on the floor: blocks at three depths, one stack, so the floor has things on it.
        func block(_ x: Float, _ z: Float, _ w: Float, _ h: Float, _ d: Float, _ i: Int, _ yaw: Float = 0, _ y0: Float = 0) {
            let b = add(Geometry.box(w * s, h * s, d * s), mat(i, 0.7))
            b.position = V3(x * W, -H / 2 + y0 * s + h * s / 2, z * D)
            b.rotation.y = yaw
        }
        block(-0.24, -0.30, 0.16, 0.10, 0.16, 3, 0.3)
        block(-0.24, -0.30, 0.10, 0.08, 0.10, 0, -0.4, 0.10)
        block(0.20, -0.52, 0.12, 0.22, 0.12, 4, 0.7)
        block(-0.02, -0.78, 0.26, 0.07, 0.14, 1, -0.15)
        let ball = add(Geometry.sphere(radius: 0.06 * s, widthSegments: 48, heightSegments: 32), mat(5, 0.3))
        ball.position = V3(0.34 * W, -H / 2 + 0.06 * s, -0.22 * D)

        // A ball on a rod from the back wall that ends in FRONT of the glass: the one thing that leaves the box.
        let out = 0.22 * H // how far it stands out of the screen
        let rodLen = D + out - 0.04 * s
        let rod = add(Geometry.cylinder(top: 0.006 * s, bottom: 0.006 * s, height: rodLen, radialSegments: 12), threadMat)
        rod.rotation.x = q
        rod.position = V3(0.10 * W, -0.06 * H, -D + rodLen / 2)
        let tip = add(Geometry.sphere(radius: 0.04 * s, widthSegments: 48, heightSegments: 32), mat(0, 0.35))
        tip.position = V3(0.10 * W, -0.06 * H, out)

        world.add(group)
    }

    func step(_ dt: Float, _ time: Float, _ eye: V3) {
        for o in swingers {
            let w = 2 * Float.pi / o.period
            o.pivot.rotation = V3(o.amp * 0.6 * sin(time * w * 0.83 + o.phase * 2.1), 0, o.amp * sin(time * w + o.phase))
            o.body.rotation.y = time * o.spin + o.phase
        }
    }
}
