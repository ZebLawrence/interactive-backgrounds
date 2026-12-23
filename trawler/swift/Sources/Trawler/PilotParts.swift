import Metal
import simd

// Trawler — The wheelhouse, part by part (pilot.js: the build methods of PilotHouse, in the order
// `build` calls them): the shell, the windscreen, the side windows, the aft bulkhead, the dash, the
// wheel, the overhead, the side desks, the seats and the small things.

/**
 * The sole: teak laid fore and aft with holly seams between the planks, which is what the deck of
 * a boat like this is. Drawn rather than scanned because the stripe is a 6 mm line in a 75 mm
 * plank and no tiling photograph keeps that crisp at arm's length.
 */
private func teakAndHollyTexture() -> Canvas {
    // The web draws the grain with Math.random, unseeded: it is different on every load there too.
    func random() -> Double { Double.random(in: 0..<1) }
    return Art.image(1024, 1024) { ctx, w, h in
        let plank = w / 12 // twelve 83 mm planks to the metre-square tile
        for i in 0..<12 {
            let x = Double(i) * plank
            let base = 118 + sin(Double(i) * 2.7) * 9
            ctx.fillStyle = "rgb(\(base + 20), \(base - 4), \(base - 46))"
            ctx.fillRect(x, 0, plank, h)
            for _ in 0..<90 {
                let gx = x + 2 + random() * (plank - 4)
                let a = 0.025 + random() * 0.05
                ctx.strokeStyle = random() < 0.5 ? "rgba(60,34,16,\(a))" : "rgba(226,186,138,\(a * 0.8))"
                ctx.lineWidth = 0.6 + random() * 1.6
                ctx.beginPath()
                var gy = -10.0
                ctx.moveTo(gx, gy)
                while gy < h { gy += 40 + random() * 90; ctx.lineTo(gx + (random() - 0.5) * 3.5, gy) }
                ctx.stroke()
            }
            ctx.fillStyle = "#efe9d6"
            ctx.fillRect(x, 0, plank * 0.075, h)
            ctx.fillStyle = "rgba(0,0,0,0.30)"
            ctx.fillRect(x + plank * 0.075, 0, plank * 0.02, h)
        }
    }
}

/// A computer keyboard's key field, drawn: the one on the starboard desk.
private func keyboardTexture() -> Canvas {
    Art.image(768, 256) { ctx, w, h in
        ctx.fillStyle = "#1a1c1f"
        ctx.fillRect(0, 0, w, h)
        let rows = [14, 14, 13, 12, 8]
        for (r, n) in rows.enumerated() {
            let kw = (w * 0.94) / 14, kh = h * 0.17, y = h * 0.06 + Double(r) * (kh + h * 0.02)
            var i = 0
            while i < n {
                let wide: Double = r == 4 && i == 3 ? 5 : 1
                let x = w * 0.03 + Double(r == 4 ? (i < 3 ? i : i + 4) : i) * kw
                ctx.fillStyle = "#2b2e33"
                ctx.fillRect(x + 2, y, kw * wide - 4, kh)
                ctx.fillStyle = "#3a3e44"
                ctx.fillRect(x + 4, y + 2, kw * wide - 8, kh * 0.6)
                if r == 4 && i == 3 { i += 4 }
                i += 1
            }
        }
    }
}

extension PilotHouse {
    // --- the room --------------------------------------------------------------------------------

    func buildShell() {
        let H = HOUSE.self
        let w = H.halfWidth * 2
        let d = H.back - H.front
        let midZ = (H.front + H.back) / 2

        // The sole: teak and holly, laid fore and aft. The tile is one metre square and the plane's
        // uvs are already in metres, so it repeats once a metre on its own.
        soleTex = Art.texture(teakAndHollyTexture())
        let soleMat = Material(color: V3(1, 1, 1), roughness: 0.34, metalness: 0)
        soleMat.map = soleTex
        soleMat.side = .double
        soleMat.fog = false // a plain MeshStandardMaterial in the web: not through the air
        let sole = add(Node(Geometry.plane(w, d).metreUvsPlane(w, d), soleMat))
        sole.rotationX = -.pi / 2
        sole.position = V3(0, H.sole, midZ)
        sole.receiveShadow = true

        // The headliner: cream vinyl with cherry trim strips, and recessed lights.
        let headMat = mat("mat:enamel", MaterialOptions(tint: hexLinear(0xfbf7ef), roughness: 0.84, side: .double, key: "deckhead"))
        let head = add(panel(w, d, headMat))
        head.rotationX = .pi / 2
        head.position = V3(0, H.deckhead, midZ)
        head.receiveShadow = true
        let batten = cherry
        var bz = H.front + 0.46
        while bz < H.back - 0.2 {
            add(box(w, 0.016, 0.055, batten, 0, H.deckhead - 0.010, bz))
            bz += 0.52
        }
        // The cornice where the headliner meets the walls, all round.
        for s: Float in [-1, 1] { add(box(0.06, 0.05, d, batten, s * (H.halfWidth - 0.03), H.deckhead - 0.025, midZ)) }
        add(box(w, 0.05, 0.06, batten, 0, H.deckhead - 0.025, H.back - 0.03))

        // The recessed lights: a cream trim ring let into the headliner with a frosted lens, four of
        // them, white by day in the house and red at night (updateLamps).
        // Each is a spot with a shadow map of its own: a downlight lights a cone, and the shadow under
        // the pod and the levers, or under a chair's arms, is most of what says the lamp is on. The
        // forward pair, over the dash, get the larger maps. The maps are refreshed in turn, one a
        // frame (update), because the lamps ride the house and only the wheel and the levers move.
        domeLamps = []
        spotLamps = []
        let trimMat = paint(0xeee8dc, 0.5, 0)
        for (x, z) in [(-0.95, -0.55), (0.95, -0.55), (-0.95, 0.95), (0.95, 0.95)] as [(Float, Float)] {
            let trim = lathe([[0.050, 0], [0.074, 0], [0.074, 0.006], [0.060, 0.013], [0.050, 0.013]], trimMat, 32)
            trim.rotationX = .pi
            trim.position = V3(x, H.deckhead - 0.001, z)
            add(trim)
            let lensMat = Material(hex: 0xf2efe6, roughness: 0.35)
            lensMat.setEmissive(hex: 0xffeedd, intensity: 0)
            lensMat.fog = false // a plain MeshStandardMaterial in the web
            let lens = Node(Geometry.circle(radius: 0.050, segments: 24), lensMat)
            lens.rotationX = .pi / 2
            lens.position = V3(x, H.deckhead - 0.005, z)
            add(lens)
            let forward = z < 0
            // A downlight's beam is wide and has an edge: the cone it draws on the walls is most of
            // what the eye reads a lamp by at night.
            // SpotLight(0xffe9cf, 0, 5.5, 1.1, 0.35, 2), its shadow camera near 0.15 (see HouseSpot).
            let light = HouseSpot(position: V3(x, H.deckhead - 0.10, z), target: V3(x, H.sole, z + (forward ? 0.3 : 0)), forward: forward)
            spotLamps.append(light)
            domeLamps.append((light, lens))
        }

        // The side walls, from the corner walls aft: cherry panelling below the side windows; the
        // cream house side above them is built with the windows (buildSideWindows), cut round their
        // frames. The posts at the corner walls' joints are built with the windscreen.
        let wallMat = cherryPanel
        let z1 = pilotCornerPlan().z1
        for s: Float in [-1, 1] {
            let lowerH = H.sideSill - 0.06 - H.sole
            let sideD = H.back - z1
            let lower = add(panel(sideD, lowerH, wallMat, s * H.halfWidth, H.sole + lowerH / 2, (z1 + H.back) / 2))
            lower.rotationY = s > 0 ? -.pi / 2 : .pi / 2
            // The aft corner posts, in solid cherry.
            add(box(0.11, H.deckhead - H.sole, 0.13, batten, s * (H.halfWidth - 0.055), (H.sole + H.deckhead) / 2, H.back - 0.065))
        }

        // The roof above, which is the deck the main mast and the radar stand on.
        let roofMat = mat("mat:steel-rust", MaterialOptions(tint: hexLinear(0xb8b2a4), desaturate: 0.8, key: "wheelroof"))
        let roof = add(panel(w + 0.14, d + 0.14, roofMat, 0, H.deckhead + 0.09, midZ))
        roof.rotationX = -.pi / 2
        roof.receiveShadow = true
        roof.castShadow = true
        roofMat.shadowSide = .double // a one-sided plane casts nothing (see cherryPanel)
        let coamMat = mat("mat:enamel", MaterialOptions(tint: hexLinear(0xe6e8e2), side: .double, key: "coaming"))
        for s: Float in [-1, 1] {
            let side = add(panel(d + 0.14, 0.12, coamMat, s * (H.halfWidth + 0.07), H.deckhead + 0.03, midZ))
            side.rotationY = s > 0 ? -.pi / 2 : .pi / 2
        }
        for (z, rot) in [(H.front - 0.07, Float.pi), (H.back + 0.07, 0)] as [(Float, Float)] {
            let end = add(panel(w + 0.14, 0.12, coamMat, 0, H.deckhead + 0.03, z))
            end.rotationY = rot
        }
    }

    /// The windscreen's z: vertical, the same at the sill and the head.
    func frontZ() -> Float { HOUSE.front }

    /**
     * A pane of glass with its frame and gasket, placed and registered.
     *
     * The pane is a mesh with no material of its own: the glazing draws it (`Glazing.register`, which
     * the scene calls for every entry of `panes`). `rotation` is three's Euler (XYZ).
     */
    @discardableResult func glaze(_ kind: String, _ w: Float, _ h: Float, _ position: V3, _ rotation: V3,
                                  wall: (Float, Float)? = nil) -> Node {
        let mesh = Node("pane")
        mesh.mesh = Mesh(Geometry.plane(w, h).metreUvsPlane(w, h))
        mesh.position = position
        mesh.quaternion = simd_quatf(euler: rotation)
        mesh.renderOrder = 820
        group.add(mesh)
        panes.append((mesh, kind, w, h))
        let inset = HOUSE.frameInset
        let frame = windowFrame(w - 2 * inset, h - 2 * inset, cherry)
        frame.position = position
        frame.quaternion = simd_quatf(euler: rotation)
        group.add(frame)
        if let wall {
            // The painted house side round this window: a ring behind the glass's edge whose hole sits
            // just inside the frame's outer edge, so the frame hides the join.
            let p = wallRing(wall.0, wall.1, [(0, 0, w, h)])
            p.position = position
            p.quaternion = simd_quatf(euler: rotation)
            p.pilotTranslate(0, 0, -0.014)
            group.add(p)
        }
        return mesh
    }

    /**
     * A piece of the cream house side with window openings in it: `holes` are (x, y, paneW, paneH)
     * in the piece's own plane, each opening ending just inside where that pane's frame reaches.
     * Built from flat strips - the wall left of each opening, above it and below it, then the wall
     * to the right of the last - rather than one shape with holes: the frames hide the openings'
     * corners, so rectangular openings are all that is needed, and a triangulated shape with holes
     * left a sliver of wall standing across the middle of a window.
     */
    func wallRing(_ w: Float, _ h: Float, _ holes: [(Float, Float, Float, Float)]) -> Node {
        let g = Node()
        let inset = HOUSE.frameInset, t: Float = 0.055
        var rects: [(x: Float, y: Float, w: Float, h: Float)] = []
        for hole in holes {
            let rw: Float = hole.2 - 2 * inset + 2 * t - 0.02
            let rh: Float = hole.3 - 2 * inset + 2 * t - 0.02
            rects.append((x: hole.0, y: hole.1, w: rw, h: rh))
        }
        rects.sort { $0.x < $1.x }
        func addStrip(_ x0: Float, _ x1: Float, _ y0: Float, _ y1: Float) {
            if x1 - x0 < 1e-4 || y1 - y0 < 1e-4 { return }
            g.add(panel(x1 - x0, y1 - y0, cream, (x0 + x1) / 2, (y0 + y1) / 2, 0))
        }
        var x = -w / 2
        for r in rects {
            addStrip(x, r.x - r.w / 2, -h / 2, h / 2)
            addStrip(r.x - r.w / 2, r.x + r.w / 2, r.y + r.h / 2, h / 2)
            addStrip(r.x - r.w / 2, r.x + r.w / 2, -h / 2, r.y - r.h / 2)
            x = r.x + r.w / 2
        }
        addStrip(x, w / 2, -h / 2, h / 2)
        return g
    }

    func buildWindscreen() {
        let H = HOUSE.self
        let frame = cherry
        let openH = H.head - H.sill
        let y = (H.sill + H.head) / 2
        let (a, L, z1, n, _) = pilotCornerPlan()
        let postH = H.deckhead - H.sole

        // Under the sill: the bulkhead the dash is built against, across the front and round the
        // corners.
        let sillH = H.sill - H.sole
        add(panel(H.frontHalf * 2, sillH, frame, 0, H.sole + sillH / 2, H.front - 0.012))

        // The sill capping with its bullnose, and the head rail - the valance - up to the deckhead,
        // both running across the front and turning the corners. These are the two horizontals that
        // frame the view and they are 1.5 m from the eye.
        let railH = H.deckhead - H.head - 0.015
        add(box(H.frontHalf * 2 + 0.10, 0.085, 0.10, frame, 0, H.sill - 0.062, H.front + 0.045))
        add(bar(V3(-H.frontHalf - 0.05, H.sill - 0.062, H.front + 0.095), V3(H.frontHalf + 0.05, H.sill - 0.062, H.front + 0.095), 0.0425, frame, 16))
        add(box(H.frontHalf * 2 + 0.10, railH, 0.10, frame, 0, H.head + 0.015 + railH / 2, H.front + 0.045))

        // Three windows: a wide one on the centreline and a narrower one each side. The two divisions
        // are what the composition is built round, so they are placed and not nudged.
        let spans: [(Float, Float)] = [
            (-H.glassHalf, -H.mullion - H.mullionWidth / 2),
            (-H.mullion + H.mullionWidth / 2, H.mullion - H.mullionWidth / 2),
            (H.mullion + H.mullionWidth / 2, H.glassHalf),
        ]
        let rot = V3(0, 0, 0)
        for (x0, x1) in spans {
            glaze("FRONT", x1 - x0, openH, V3((x0 + x1) / 2, y, H.front + 0.004), rot)
        }
        // The house side across the front, behind the glass, with the three openings cut in it: what
        // shows between the frames. It ends exactly where the corner walls begin.
        let frontWall = wallRing(H.frontHalf * 2, openH + 0.10, spans.map { (($0.0 + $0.1) / 2, 0, $0.1 - $0.0, openH) })
        frontWall.position = V3(0, y, H.front - 0.010)
        add(frontWall)

        // The angled corner walls, which are what make a wheelhouse of this kind look like one: a
        // light each side running from the front wall's end back to the side wall, in its own piece of
        // house side, with its own capping and valance, and a cherry post on each of the two joints.
        for s: Float in [-1, 1] {
            let cw: Float = 0.40
            let mid = V3(s * (H.frontHalf + H.halfWidth) / 2, y, H.front + (z1 - H.front) / 2)
            let nIn = V3(s * n.x, 0, n.z) // this side's inboard normal
            let yaw = V3(0, -s * a, 0)
            let yawQ = simd_quatf(euler: yaw)
            glaze("SIDE", cw, openH, mid + nIn * 0.004, yaw)
            let ring = wallRing(L, openH + 0.10, [(0, 0, cw, openH)])
            ring.position = mid + nIn * -0.010
            ring.quaternion = yawQ
            add(ring)
            // Below the sill, cherry, like the front.
            let under = panel(L, sillH, frame)
            under.position = V3(mid.x, H.sole + sillH / 2, mid.z) + nIn * -0.012
            under.quaternion = yawQ
            add(under)
            // The capping and the valance, inboard of the wall, running into the posts at each end.
            for (yy, hh) in [(H.sill - 0.062, 0.085), (H.head + 0.015 + railH / 2, railH)] as [(Float, Float)] {
                let cap = box(L + 0.10, hh, 0.10, frame)
                cap.position = V3(mid.x, yy, mid.z) + nIn * 0.045
                cap.quaternion = yawQ
                add(cap)
            }
            let nose = bar(V3(-L / 2 - 0.05, 0, 0), V3(L / 2 + 0.05, 0, 0), 0.0425, frame, 16)
            nose.position = V3(mid.x, H.sill - 0.062, mid.z) + nIn * 0.095
            let lying = nose.quaternion // the bar laid along x; the yaw goes on top of it
            nose.quaternion = yawQ * lying
            add(nose)
            // The posts, on the joints: one where the front meets the corner, one where the corner
            // meets the side, each turned to bisect its angle.
            let fwd = box(0.13, postH, 0.13, frame, s * H.frontHalf, (H.sole + H.deckhead) / 2, H.front)
            fwd.rotationY = -s * a / 2
            add(fwd)
            let aft = box(0.13, postH, 0.13, frame, s * H.halfWidth, (H.sole + H.deckhead) / 2, z1)
            aft.rotationY = -s * (a + .pi / 2) / 2
            add(aft)
        }
    }

    func buildSideWindows() {
        let H = HOUSE.self
        let frame = cherry
        let openH = H.sideHead - H.sideSill
        let y = (H.sideSill + H.sideHead) / 2
        let z1 = pilotCornerPlan().z1
        let zMid = (z1 + H.back) / 2, sideD = H.back - z1
        // Two lights each side, between the corner wall and the aft post, each in its own radiused
        // frame.
        let zs: [(Float, Float)] = [(z1 + 0.12, z1 + 1.11), (z1 + 1.21, H.back - 0.22)]
        for s: Float in [-1, 1] {
            let rot = V3(0, s > 0 ? -.pi / 2 : .pi / 2, 0)
            for (z0, zEnd) in zs {
                glaze("SIDE", zEnd - z0, openH, V3(s * (H.halfWidth - 0.012), y, (z0 + zEnd) / 2), rot)
            }
            // The cream house side above the cherry, with both lights cut out of it, from the corner
            // wall's end to the aft bulkhead. The wall is turned to face inboard, and a yaw of -90
            // degrees maps the wall's own +x onto world +z (the yaw of +90 for the port side onto -z),
            // so the openings sit at +s times their offset from the wall's centre. With the sign the
            // other way they came out mirrored: a strip of wall stood across the aft window and the
            // real gap between the windows had no wall in it at all.
            let upperH = H.deckhead - (H.sideSill - 0.06)
            let upper = wallRing(sideD, upperH, zs.map { (s * (($0.0 + $0.1) / 2 - zMid), y - (H.sideSill - 0.06 + upperH / 2), $0.1 - $0.0, openH) })
            upper.position = V3(s * (H.halfWidth - 0.002), H.sideSill - 0.06 + upperH / 2, zMid)
            upper.quaternion = simd_quatf(euler: rot)
            add(upper)
            // Cherry mullions between the lights, and between each light and its post, flush with the
            // frames: in the reference the joinery runs unbroken along the side.
            let edges: [Float] = [z1 + 0.065] + zs.flatMap { [$0.0 - 0.015, $0.1 + 0.015] } + [H.back - 0.13]
            for k in stride(from: 0, to: edges.count, by: 2) {
                let za = edges[k], zb = edges[k + 1]
                if zb - za < 0.02 { continue }
                add(box(0.045, openH + 0.07, zb - za + 0.04, frame, s * (H.halfWidth - 0.0345), y, (za + zb) / 2))
            }
            // The sill ledge below the windows and the capping above, between the posts.
            let len = sideD - 0.20
            add(box(0.10, 0.05, len, frame, s * (H.halfWidth - 0.045), H.sideSill - 0.045, zMid - 0.02))
            add(box(0.10, 0.08, len, frame, s * (H.halfWidth - 0.045), H.sideHead + 0.06, zMid - 0.02))
        }
    }

    func buildAftBulkhead() {
        let H = HOUSE.self
        let w = H.halfWidth * 2
        let h = H.deckhead - H.sole
        let back = add(panel(w, h, cherryPanel, 0, H.sole + h / 2, H.back - 0.012))
        back.rotationY = .pi

        // The door down to the saloon, on the port quarter: a cherry door with a glazed light in it.
        let dw: Float = 0.78, dh: Float = 1.92
        let dx: Float = -0.86, dz = H.back - 0.035
        add(box(dw + 0.09, dh + 0.05, 0.06, cherry, dx, H.sole + dh / 2 + 0.02, dz - 0.005))
        add(box(dw, dh, 0.042, cherryPanel, dx, H.sole + dh / 2, dz - 0.03))
        let gw: Float = 0.52, gh: Float = 0.56
        let mesh = Node("pane")
        mesh.mesh = Mesh(Geometry.plane(gw, gh).metreUvsPlane(gw, gh))
        mesh.position = V3(dx, H.sole + 1.42, dz - 0.052)
        mesh.rotationY = .pi
        mesh.renderOrder = 820
        group.add(mesh)
        panes.append((mesh, "DOOR", gw, gh))
        let doorFrame = windowFrame(gw - 0.06, gh - 0.06, cherry, t: 0.04, rOuter: 0.06, rInner: 0.04)
        doorFrame.position = V3(dx, H.sole + 1.42, dz - 0.052)
        doorFrame.rotationY = .pi
        group.add(doorFrame)
        add(bar(V3(dx + 0.30, H.sole + 1.00, dz - 0.06), V3(dx + 0.30, H.sole + 1.18, dz - 0.06), 0.013, PILOT_CHROME(), 10))
    }

    // --- the dash --------------------------------------------------------------------------------

    func buildDash() {
        let H = HOUSE.self
        let cherry = self.cherry
        let chrome = PILOT_CHROME()

        // The counter: one slab across the front of the room, following the walls round the corners
        // (right up to them, under the sill capping) and meeting the side desks flush at its aft edge,
        // so the dash and the desks read as the one run of joinery they are in the reference. A
        // bullnose runs along its aft edge between the desks' fiddle rails, where a hand would rest.
        let top = add(pilotCounterSlab(pilotCounterOutline(0.02, H.dashBack), 0.042, cherry, H.dashTop - 0.021))
        top.receiveShadow = true
        parts["dashTop"] = top
        let noseHalf = H.deskInboard - 0.022
        add(bar(V3(-noseHalf, H.dashTop, H.dashBack), V3(noseHalf, H.dashTop, H.dashBack), 0.021, cherry, 16))
        // The cabinet below it, the whole way to the sole, with a kick along the bottom. Its aft face
        // is where the breaker panels are set, either side of the wheel's column.
        let faceTop = H.dashTop - 0.021, faceBottom = H.sole + 0.08
        add(pilotCounterSlab(pilotCounterOutline(0.03, H.dashBack), faceTop - faceBottom, cherry, faceBottom))
        add(pilotCounterSlab(pilotCounterOutline(0.10, H.dashBack - 0.04), 0.08, cherryPanel, H.sole))

        // The pod: a raked cherry case standing on the counter, its top edge bullnosed, carrying the
        // nav display, the fishfinder, the autopilot stack and the engine gauges. In the reference it
        // sits just under the window sill with its face square to the helmsman, which is the rake.
        let pod = Node("pod")
        pod.position = V3(0, H.dashTop + 0.016, H.podZ) // a hair into the counter: no seam at its foot
        pod.rotationX = -H.podRake * DEG
        let podW: Float = 1.72, podH = H.podHeight, podD = H.podDepth
        pod.add(box(podW, podH - 0.02, podD, cherry, 0, (podH - 0.02) / 2, -podD / 2))
        pod.add(box(podW, 0.02, podD - 0.02, cherry, 0, podH - 0.01, -podD / 2 - 0.01))
        pod.add(bar(V3(-podW / 2, podH - 0.02, -0.02), V3(podW / 2, podH - 0.02, -0.02), 0.02, cherry, 16))
        group.add(pod)
        parts["pod"] = pod
        parts["instrumentPanel"] = pod
        let face: Float = 0.004

        // Where Instruments hangs the live screens. Each is a bezelled display built there, so the
        // house only says where and how big.
        mounts["nav"] = Mount(parent: pod, position: V3(-0.50, 0.235, face), size: (0.40, 0.20), keysRight: true, brand: "FURUNO",
                              keys: ["MENU", "HOME", "RNG+", "RNG−", "MOB", "ENT"])
        mounts["fish"] = Mount(parent: pod, position: V3(0.07, 0.235, face), size: (0.26, 0.20), keysRight: true, brand: "GARMIN",
                               keys: ["MENU", "GAIN", "RNG+", "RNG−", "ENT"])
        mounts["pilotHead"] = Mount(parent: pod, position: V3(0.50, 0.305, face))

        // The loudhailer under the autopilot head, and its hand mic on a clip beside the stack.
        let hailer = Hailer()
        hailer.group.position = V3(0.50, 0.17, face)
        pod.add(hailer.group)
        hailers.append(hailer)
        let micAt = V3(0.675, 0.25, face + 0.040)
        let micSocket = V3(0.50 + 0.062, 0.17 - 0.036, face + 0.004)
        let mic = Handset(cordTo: micSocket - micAt)
        mic.group.position = micAt
        mic.group.rotationZ = 0.06
        pod.add(mic.group)
        handsets = [mic]
        pod.add(box(0.026, 0.010, 0.030, chrome, 0.675, 0.25 + 0.0336 + 0.005, face + 0.004 + 0.015))

        // The three engine gauges under the fishfinder: the tachometer a size up, as it always is.
        let tacho = Gauge(label: "TACH", unit: "rpm x100", min: 0, max: 30, major: 5, minor: 1, redFrom: 24, diameter: 0.098, start: 0)
        let temp = Gauge(label: "TEMP", unit: "deg C", min: 40, max: 120, major: 20, minor: 5, redFrom: 100, diameter: 0.085, start: 40)
        let oil = Gauge(label: "OIL", unit: "bar", min: 0, max: 8, major: 2, minor: 0.5, redFrom: 7, diameter: 0.085, start: 0)
        for (name, gauge, x) in [("tacho", tacho, -0.08), ("temp", temp, 0.05), ("oil", oil, 0.17)] as [(String, Gauge, Float)] {
            gauge.group.position = V3(x, 0.085, face)
            pod.add(gauge.group)
            gauges[name] = gauge
        }
        let tag = label("CAT C7  PORT MAIN", 0.12, 0.012)
        tag.position = V3(0.045, 0.025, face)
        pod.add(tag)

        // The steering compass in its binnacle on the pod's top, level in the room though the pod is
        // raked, which is what a compass has to be.
        let compass = compassDome()
        let topLocal = pod.quaternion.act(V3(0, podH, -podD * 0.45)) + pod.position
        compass.position = topLocal + V3(0, -0.004, 0)
        group.add(compass)
        parts["compass"] = compass

        // The engine control on the counter to starboard of the wheel, where a hand falls on it.
        let control = EngineControl()
        control.group.position = V3(0.60, H.dashTop + 0.021, H.dashBack - 0.17)
        group.add(control.group)
        self.control = control
        parts["quadrant"] = control.group
        levers = control.levers

        // The breaker panels, in raised cherry frames across the dash's face between the desks: AC
        // and DC to port of the wheel, electronics and pumps to starboard. The wipers' breaker is the
        // one a click works.
        let spec: [(Float, String, [String], [String], [Int])] = [
            (-0.78, "AC DISTRIBUTION", ["VOLTS AC", "HERTZ"], ["shore 1", "shore 2", "inverter", "water heater", "galley", "air con", "battery chgr", "outlets", "washer", "spare"], [0, 2, 3, 6, 7]),
            (-0.33, "DC DISTRIBUTION", ["VOLTS", "AMPS"], ["nav lights", "anchor light", "deck flood", "steaming", "wipers", "horn", "cabin lights", "spreaders", "bilge pump", "fresh water", "refrigeration", "windlass"], [0, 3, 4, 5, 6, 8, 9, 10]),
            (0.33, "ELECTRONICS", ["VOLTS", "AMPS"], ["radar", "chartplotter", "sounder", "VHF 1", "VHF 2", "autopilot", "AIS", "GPS", "stabiliser", "instruments", "panel lights", "spare"], [0, 1, 2, 3, 5, 6, 7, 8, 9, 10]),
            (0.78, "PUMPS & TANKS", ["FUEL %", "WATER %"], ["bilge fwd", "bilge aft", "shower sump", "grey tank", "black tank", "wash down", "fuel transfer", "gen start"], [0, 1, 2]),
        ]
        for (x, title, meters, circuits, on) in spec {
            let pw: Float = 0.30, ph: Float = 0.44
            let yC = H.sole + 0.46
            add(box(pw + 0.065, ph + 0.07, 0.03, cherry, x, yC, H.dashBack + 0.015))
            let p = BreakerPanel(circuits, width: pw, height: ph, title: title, meters: meters, on: on)
            p.group.position = V3(x, yC, H.dashBack + 0.031)
            group.add(p.group)
            breakerPanels.append(p)
            p.values = title.hasPrefix("AC") ? [118.0, 60.0] : (title.hasPrefix("PUMPS") ? [64.0, 48.0] : [13.8, 14.2])
            if title.hasPrefix("DC") {
                parts["wiperSwitch"] = p.group
                wiperPanel = p
                wiperBreaker = circuits.firstIndex(of: "wipers") ?? -1
            }
        }
    }

    // --- the wheel -------------------------------------------------------------------------------

    func buildWheel() {
        let H = HOUSE.self
        let chrome = PILOT_CHROME()

        // The column: a chrome boss on the dash's face, a tube up to a knuckle behind the hub, and the
        // hub itself along the wheel's axis. A tilt helm's wheel is not square to its column, which
        // is what the knuckle is for.
        let base = V3(0, H.dashTop - 0.09, H.dashBack - 0.005)
        let hub = V3(0, H.wheelY, H.wheelZ)
        let axis = -V3(0, sin(H.wheelTilt * DEG), -cos(H.wheelTilt * DEG)) // out of the wheel's face, toward the helmsman
        let knuckle = hub + axis * -0.085
        let dir = (knuckle - base).normalized
        let boss = lathe([[0, 0], [0.060, 0], [0.064, 0.012], [0.064, 0.030], [0.050, 0.042], [0.034, 0.046], [0, 0.046]], chrome, 32)
        boss.position = base
        boss.quaternion = quatFromTo(V3(0, 1, 0), dir)
        add(boss)
        add(bar(base + dir * 0.04, knuckle, 0.027, chrome, 20))
        let ball = Node(Geometry.sphere(radius: 0.040, widthSegments: 20, heightSegments: 14), chrome)
        ball.position = knuckle
        add(ball)

        // The wheel itself: a thin-rimmed stainless destroyer wheel, five spokes, a domed hub with its
        // maker's badge. The rim is 22 mm, which is what makes it read as the reference's rather than
        // as a ship's wheel.
        let wheel = Node("wheel")
        wheel.position = hub
        wheel.rotationX = H.wheelTilt * DEG
        let R = H.wheelR
        wheel.add(Node(Geometry.torus(radius: R, tube: 0.011, radialSegments: 12, tubularSegments: 96).scaleUvs(TAU * R, TAU * 0.011), chrome))
        for i in 0..<5 {
            let a = (Float(i) / 5) * TAU + .pi / 2
            let d = V3(cos(a), sin(a), 0)
            wheel.add(bar(d * 0.040, d * (R - 0.006), 0.0055, chrome, 10))
        }
        let hubCan = Node(Geometry.cylinder(top: 0.046, bottom: 0.046, height: 0.060, radialSegments: 28).scaleUvs(0.29, 0.06), chrome)
        hubCan.rotationX = .pi / 2
        wheel.add(hubCan)
        let cap = Node(Geometry.sphere(radius: 0.046, widthSegments: 28, heightSegments: 16, phiStart: 0, phiLength: TAU, thetaStart: 0,
                                       thetaLength: .pi / 2), chrome)
        cap.rotationX = .pi / 2
        cap.position.z = 0.030
        cap.scale = V3(1, 1, 0.55)
        wheel.add(cap)
        let badge = Node(Geometry.circle(radius: 0.022, segments: 24), paint(0x9a7a34, 0.3, 0.6))
        badge.position.z = 0.0555
        wheel.add(badge)
        group.add(wheel)
        parts["wheel"] = wheel
    }

    // --- the overhead ----------------------------------------------------------------------------

    func buildOverhead() {
        let H = HOUSE.self
        let cherry = self.cherry
        let w: Float = 2.90
        let fascia = Node("overhead")
        fascia.position = V3(0, H.overheadY, H.overheadZ)
        fascia.rotationX = H.overheadRake * DEG
        fascia.add(box(w, H.overheadHeight, 0.016, cherry, 0, 0, 0))
        fascia.add(box(w, H.overheadHeight - 0.02, 0.15, cherry, 0, 0, -0.08))
        // A cherry strip along its bottom edge, where it meets the headliner.
        fascia.add(bar(V3(-w / 2, -H.overheadHeight / 2, 0.006), V3(w / 2, -H.overheadHeight / 2, 0.006), 0.012, cherry, 12))
        group.add(fascia)
        parts["overhead"] = fascia
        let face: Float = 0.012

        // What is on it, left to right, as in the reference: a blanking panel; the AIS and the
        // stabiliser's display; a switch panel; a single gauge; the six-gauge cluster; another single
        // gauge; a second switch panel; the VHF with its handset on a clip; the heading repeater; and
        // the nav data display at the end.
        fascia.add(blankPanel(0.26, 0.19).pilotTranslate(-1.27, 0, 0).pilotTranslate(0, 0, face))
        mounts["ais"] = Mount(parent: fascia, position: V3(-1.015, 0.0, face), size: (0.13, 0.085), brand: "AIS", keys: ["MENU", "ENT", "ESC"])
        mounts["trac"] = Mount(parent: fascia, position: V3(-0.74, 0.0, face), size: (0.17, 0.11), brand: "TRAC", keys: ["ON", "OFF", "MODE", "SET"])

        let sp1 = SwitchPanel(["NAV", "ANCHOR", "DECK", "SPOT"], title: "LIGHTING", lit: [0])
        sp1.group.position = V3(-0.485, 0.0, face)
        fascia.add(sp1.group)
        switchPanels.append(sp1)

        let dials: [(String, Gauge, Float, Float)] = [
            // The singles.
            ("rudder", Gauge(label: "RUDDER", unit: "deg", min: -35, max: 35, major: 10, minor: 5, diameter: 0.085, start: -35), -0.3175, 0.0),
            ("clino", Gauge(label: "HEEL", unit: "deg", min: -30, max: 30, major: 10, minor: 5, diameter: 0.085, start: -30), 0.22, 0.0),
            // The cluster.
            ("tacho2", Gauge(label: "TACH", unit: "rpm x100", min: 0, max: 30, major: 5, minor: 1, redFrom: 24, diameter: 0.085, start: 0), -0.125, 0.06),
            ("temp2", Gauge(label: "TEMP", unit: "deg C", min: 40, max: 120, major: 20, minor: 5, redFrom: 100, diameter: 0.085, start: 40), -0.025, 0.06),
            ("oil2", Gauge(label: "OIL", unit: "bar", min: 0, max: 8, major: 2, minor: 0.5, redFrom: 7, diameter: 0.085, start: 0), 0.075, 0.06),
            ("volts", Gauge(label: "VOLTS", unit: "DC", min: 8, max: 16, major: 2, minor: 0.5, diameter: 0.085, start: 8), -0.125, -0.055),
            ("fuel", Gauge(label: "FUEL", unit: "%", min: 0, max: 100, major: 25, minor: 5, diameter: 0.085, start: 0), -0.025, -0.055),
            ("trans", Gauge(label: "TRANS", unit: "bar", min: 0, max: 30, major: 10, minor: 2, redFrom: 26, diameter: 0.085, start: 0), 0.075, -0.055),
        ]
        for (name, gauge, x, y) in dials {
            gauge.group.position = V3(x, y, face)
            fascia.add(gauge.group)
            gauges[name] = gauge
        }
        fascia.add(label("STBD MAIN  CAT C7", 0.14, 0.012).pilotTranslate(-0.025, 0, 0).pilotTranslate(0, -0.125, 0).pilotTranslate(0, 0, face))

        let sp2 = SwitchPanel(["HORN", "WIPERS", "WASH", "DEFROST"], title: "DECK", lit: [1])
        sp2.group.position = V3(0.39, 0.0, face)
        fascia.add(sp2.group)
        switchPanels.append(sp2)

        // The VHF, its handset on a clip to the right of it, and the cord between them.
        let vhf = VhfSet()
        vhf.group.position = V3(0.646, 0.0, face)
        fascia.add(vhf.group)
        vhfSets.append(vhf)
        parts["vhf"] = vhf.group
        let hsAt = V3(0.862, -0.02, face + 0.040)
        let socket = vhf.group.position + vhf.socket
        let hs = Handset(cordTo: socket - hsAt)
        hs.group.position = hsAt
        hs.group.rotationZ = 0.05
        fascia.add(hs.group)
        handsets.append(hs)
        parts["handset"] = hs.group
        fascia.add(box(0.026, 0.010, 0.030, PILOT_CHROME(), 0.862, -0.02 + 0.0336 + 0.005, face + 0.004 + 0.015))

        let hdg = Gauge(label: "HDG", unit: "deg", min: 0, max: 360, major: 90, minor: 30, blue: true, maker: "RITCHIE", diameter: 0.090, start: 0)
        hdg.group.position = V3(0.992, 0.0, face)
        fascia.add(hdg.group)
        gauges["hdg"] = hdg

        mounts["navData"] = Mount(parent: fascia, position: V3(1.217, 0.0, face), size: (0.19, 0.15), brand: "FURUNO",
                                  keys: ["PAGE", "MENU", "MOB", "ENT", "ESC"])
        fascia.add(label("NAV DATA", 0.08, 0.011).pilotTranslate(0.992, 0, 0).pilotTranslate(0, -0.085, 0).pilotTranslate(0, 0, face))
    }

    // --- the side desks --------------------------------------------------------------------------

    func buildSideDesks() {
        let H = HOUSE.self
        let cherry = self.cherry
        let d = H.deskBack - H.deskFront
        let zMid = (H.deskFront + H.deskBack) / 2
        let chrome = PILOT_CHROME()
        for s: Float in [-1, 1] {
            let w = H.halfWidth - H.deskInboard
            let cx = s * (H.deskInboard + w / 2)
            // The top, and the fiddle rails along its inboard and aft edges, cut with handholds.
            let top = add(box(w, 0.042, d, cherry, cx, H.deskTop, zMid))
            top.receiveShadow = true
            let inboardRail = fiddle(d, 0.05, 0.022, cherry)
            inboardRail.rotationY = s > 0 ? -.pi / 2 : .pi / 2
            inboardRail.position = V3(s * (H.deskInboard - 0.011), H.deskTop + 0.021 + 0.025, zMid)
            add(inboardRail)
            let aftRail = fiddle(w - 0.022, 0.05, 0.022, cherry, pitch: 0.30)
            aftRail.rotationY = .pi
            aftRail.position = V3(cx + s * 0.011, H.deskTop + 0.021 + 0.025, H.deskBack - 0.011)
            add(aftRail)
            add(bar(V3(s * H.deskInboard, H.deskTop + 0.021 + 0.05, H.deskFront), V3(s * H.deskInboard, H.deskTop + 0.021 + 0.05, H.deskBack), 0.011, cherry, 12))

            // The carcass below, and on its inboard face two rows of drawers over louvred doors, every
            // drawer with a routed pull. The third bay is drawers all the way down.
            let lockH = H.deskTop - 0.021 - (H.sole + 0.10)
            add(box(w - 0.02, lockH, d - 0.02, cherry, cx + s * 0.01, H.sole + 0.10 + lockH / 2, zMid))
            add(box(w - 0.06, 0.10, d - 0.08, cherryPanel, cx, H.sole + 0.05, zMid))
            let bays = 3
            let gap: Float = 0.018
            let bayW = (d - gap * Float(bays + 1)) / Float(bays)
            let rowH: Float = 0.16
            let faceX = s * (H.deskInboard - 0.001)
            let rotY: Float = s > 0 ? .pi / 2 : -.pi / 2
            for b in 0..<bays {
                let z = H.deskFront + gap + bayW / 2 + Float(b) * (bayW + gap)
                let rows = b == 2 ? 4 : 2
                for r in 0..<rows {
                    let y = H.deskTop - 0.021 - gap - rowH / 2 - Float(r) * (rowH + gap)
                    let front = add(panel(bayW, rowH, cherry, faceX, y, z))
                    front.rotationY = rotY
                    let pull = routedPull(cherry)
                    pull.position = V3(faceX, y, z)
                    pull.rotationY = rotY
                    pull.pilotTranslate(0, 0, 0.0005)
                    group.add(pull)
                }
                if rows == 2 {
                    let doorTop = H.deskTop - 0.021 - gap - 2 * (rowH + gap)
                    let doorH = doorTop - (H.sole + 0.10) - gap
                    let dw = (bayW - gap) / 2
                    for k: Float in [-1, 1] {
                        let door = louvreDoor(dw, doorH, cherry, slat: 0.024, frame: 0.045, hinge: -k)
                        door.position = V3(faceX - s * 0.011, doorTop - gap / 2 - doorH / 2, z + k * (dw + gap) / 2)
                        door.rotationY = rotY
                        group.add(door)
                    }
                }
            }
            // A chart light at the outboard aft corner of each desk.
            let lamp = chartLight(0.30, -s * 0.16)
            lamp.position = V3(s * (H.halfWidth - 0.14), H.deskTop + 0.021, H.deskBack - 0.14)
            add(lamp)
            if let bulb = lamp.userData["bulb"] as? Node { chartBulbs.append(bulb) }
            if let spot = lamp.userData["spot"] as? ChartLightSpot { deskSpots.append(spot) }
        }

        // To starboard: the monitor on its stand, the keyboard and mouse, the two handhelds standing
        // in their cherry cradle under the window, and the thruster stick at the inboard corner.
        let black = paint(0x1a1d20, 0.42, 0.5)
        let mon = Node("monitor")
        mon.position = V3(1.42, H.deskTop + 0.021, -0.30)
        mon.rotationY = -0.45
        mon.add(lathe([[0, 0], [0.10, 0], [0.11, 0.008], [0.09, 0.014], [0.02, 0.016], [0, 0.016]], black, 28))
        mon.add(bar(V3(0, 0.016, 0.0), V3(0, 0.20, 0.0), 0.018, black, 12))
        let bezel = Node(Geometry.box(0.44, 0.27, 0.014), paint(0x15171a, 0.48, 0.2))
        bezel.position = V3(0, 0.33, 0.012)
        bezel.rotationX = -0.10
        mon.add(bezel)
        let screen = Node(Geometry.plane(0.415, 0.235), paint(0x0b0d10, 0.08, 0.1))
        screen.position = V3(0, 0.33 + 0.0007, 0.0192)
        screen.rotationX = -0.10
        mon.add(screen)
        group.add(mon)
        parts["monitor"] = bezel
        keyboardTex = Art.texture(keyboardTexture())
        // A box with a material per face in the web (black, black, the keys on +y, black, black, black):
        // here the box less its top, and the top as a mesh of its own under it.
        let keysMat = Material(color: V3(1, 1, 1), roughness: 0.55)
        keysMat.map = keyboardTex
        keysMat.clampMaps = true
        keysMat.fog = false // a plain MeshStandardMaterial in the web
        let kbBox = Geometry.box(0.36, 0.012, 0.13)
        // three's BoxGeometry lays the faces out +x, -x, +y, -y, +z, -z: four vertices and six indices each.
        var kbBody = kbBox, kbTop = kbBox
        kbBody.indices = Array(kbBox.indices[0..<12]) + Array(kbBox.indices[18..<36])
        kbTop.indices = Array(kbBox.indices[12..<18])
        let kb = add(Node(kbBody, black))
        kb.add(Node(kbTop, keysMat))
        kb.position = V3(1.38, H.deskTop + 0.027, -0.05)
        kb.setRotation(0.04, -0.45, 0)
        let mouse = Node(Geometry.sphere(radius: 0.032, widthSegments: 18, heightSegments: 12), black)
        mouse.scale = V3(1, 0.55, 1.6)
        mouse.position = V3(1.22, H.deskTop + 0.021 + 0.017, 0.12)
        add(mouse)
        add(box(0.17, 0.045, 0.075, cherry, 1.56, H.deskTop + 0.021 + 0.0225, 0.38)) // the cradle
        for x: Float in [1.52, 1.60] {
            let hh = handheldVhf()
            hh.position = V3(x, H.deskTop + 0.021 + 0.03, 0.38)
            hh.rotationY = -.pi / 2 + 0.2
            add(hh)
        }
        let stick = joystick()
        stick.position = V3(1.25, H.deskTop + 0.021, -0.56)
        add(stick)
        parts["joystick"] = stick
        // The outlets on the starboard side, on the strip of wall between the desk and the window sill.
        for z: Float in [0.08, 0.40] {
            let plate = wallPlate("outlet")
            plate.position = V3(H.halfWidth - 0.003, H.deskTop + 0.11, z)
            plate.rotationY = -.pi / 2
            add(plate)
        }

        // To port: the chart table's binder and a pair of dividers, and the wall switch by the door.
        let binder = add(box(0.30, 0.035, 0.22, paint(0x24303a, 0.72, 0.02), -1.40, H.deskTop + 0.021 + 0.0175, 0.18))
        binder.rotationY = 0.18
        add(bar(V3(-1.30, H.deskTop + 0.025, -0.30), V3(-1.16, H.deskTop + 0.025, -0.20), 0.003, chrome, 8))
        add(bar(V3(-1.30, H.deskTop + 0.025, -0.30), V3(-1.20, H.deskTop + 0.025, -0.38), 0.003, chrome, 8))
        // And the wall switch beside the saloon door, on the aft bulkhead.
        let sw = wallPlate("switch")
        sw.position = V3(-0.32, 5.15, H.back - 0.014)
        sw.rotationY = .pi
        add(sw)
    }

    // --- the seats -------------------------------------------------------------------------------

    /**
     * Two helm chairs in cream leather on chrome pedestals, abaft the wheel: bolstered seats, high
     * winged backs with a roll at the top, padded arms on chrome brackets. They are behind the eye
     * and so are only seen when the cursor swings the gaze aft, but the room is wrong without them.
     */
    func buildSeats() {
        let H = HOUSE.self
        let hide = mat("mat:leather-cream", MaterialOptions(tint: hexLinear(0xcbbda3), roughness: 0.55, key: "hide"))
        let chrome = PILOT_CHROME()
        let frame = paint(0x15171a, 0.5, 0.3)
        seats = []
        for s: Float in [-1, 1] {
            let seat = Node("seat")
            seat.position = V3(s * 0.60, H.sole, 0.92)
            seat.add(lathe([[0, 0], [0.21, 0], [0.22, 0.012], [0.20, 0.03], [0.06, 0.035], [0.06, 0.045], [0, 0.045]], chrome, 32))
            let pedestal = Node(Geometry.cylinder(top: 0.045, bottom: 0.045, height: 0.42, radialSegments: 20).scaleUvs(0.28, 0.42), chrome)
            pedestal.position.y = 0.25
            seat.add(pedestal)
            seat.add(box(0.44, 0.03, 0.40, frame, 0, 0.475, 0))
            // The squab, its front edge rolled, with a bolster down each side.
            seat.add(box(0.46, 0.09, 0.44, hide, 0, 0.535, 0))
            seat.add(capsule(0.045, 0.40, "x", hide, 0, 0.535, -0.22))
            seat.add(capsule(0.05, 0.34, "z", hide, -0.235, 0.585, 0.02))
            seat.add(capsule(0.05, 0.34, "z", hide, 0.235, 0.585, 0.02))
            // The back, raked, winged, with the headrest roll across its top.
            let back = Node()
            back.position = V3(0, 0.58, 0.20)
            back.rotationX = -0.14
            back.add(box(0.44, 0.56, 0.09, hide, 0, 0.28, 0))
            back.add(capsule(0.05, 0.48, "y", hide, -0.235, 0.27, -0.03))
            back.add(capsule(0.05, 0.48, "y", hide, 0.235, 0.27, -0.03))
            back.add(capsule(0.055, 0.30, "x", hide, 0, 0.60, -0.02))
            seat.add(back)
            // The arms.
            for a: Float in [-1, 1] {
                seat.add(capsule(0.035, 0.26, "z", hide, a * 0.315, 0.76, 0.0))
                seat.add(bar(V3(a * 0.30, 0.555, 0.10), V3(a * 0.315, 0.73, 0.06), 0.012, chrome, 10))
            }
            group.add(seat)
            seats.append(seat)
        }
    }

    // --- the small things ------------------------------------------------------------------------

    func buildFittings() {
        let H = HOUSE.self
        let cherry = self.cherry
        let brass = paint(0x9a7a34, 0.3, 0.6)

        // A grab rail under the overhead fascia, which is what you hold standing up into a sea.
        add(bar(V3(-1.30, H.deckhead - 0.14, -0.74), V3(1.30, H.deckhead - 0.14, -0.74), 0.016, PILOT_CHROME(), 14))
        for x: Float in [-1.28, 0, 1.28] {
            add(bar(V3(x, H.deckhead - 0.14, -0.74), V3(x, H.deckhead - 0.02, -0.80), 0.012, PILOT_CHROME(), 10))
        }

        // A brass clock and a barometer on the aft bulkhead, the pair every wheelhouse has.
        let pair: [(Float, String, String, Double, Double, Double, Double)] = [
            (0.62, "CLOCK", "", 0, 12, 3, 1),
            (0.92, "BAROMETER", "mb", 960, 1050, 30, 10),
        ]
        for (x, lbl, unit, min, max, major, minor) in pair {
            let g = Gauge(label: lbl, unit: unit, min: min, max: max, major: major, minor: minor, dark: false, maker: "WEMPE", diameter: 0.145,
                          bezel: "chrome", start: (min + max) / 2)
            g.group.position = V3(x, 5.58, H.back - 0.045)
            g.group.rotationY = .pi
            group.add(g.group)
            let ring = Node(Geometry.torus(radius: 0.082, tube: 0.012, radialSegments: 10, tubularSegments: 32), brass)
            ring.position = V3(x, 5.58, H.back - 0.050)
            ring.rotationY = .pi
            add(ring)
            gauges[lbl.lowercased()] = g
        }

        // A teak shelf on the port wall aft, with a fiddle: the one flat place in the room. It sits
        // under the side window's sill (at 5.44 it ran straight across the glass).
        let shelfY = H.sideSill - 0.17
        let shelf = add(box(0.24, 0.035, 0.80, cherry, -H.halfWidth + 0.12, shelfY, 1.20))
        parts["shelf"] = shelf
        shelfTop = shelfY + 0.0175
        add(box(0.022, 0.05, 0.80, cherry, -H.halfWidth + 0.23, shelfY + 0.0325, 1.20))
        add(box(0.26, 0.05, 0.05, cherry, -H.halfWidth + 0.13, shelfY - 0.025, 0.82))

        // A mug on the dash: it slides when she rolls (update), and fetches up against the pod.
        let mug = Node("mug")
        let body = Node(Geometry.cylinder(top: 0.042, bottom: 0.037, height: 0.095, radialSegments: 20, heightSegments: 1, openEnded: true)
            .scaleUvs(0.26, 0.095), paint(0xeae5dc, 0.5, 0, side: .double))
        body.position.y = 0.047
        mug.add(body)
        let bottom = Node(Geometry.circle(radius: 0.037, segments: 20), paint(0xeae5dc, 0.5, 0))
        bottom.rotationX = -.pi / 2
        mug.add(bottom)
        let coffee = Node(Geometry.circle(radius: 0.038, segments: 20), paint(0x2a1a0e, 0.18, 0))
        coffee.rotationX = -.pi / 2
        coffee.position.y = 0.072
        mug.add(coffee)
        // Its handle: a C of a torus standing off the side, its ends run into the wall.
        let handle = Node(Geometry.torus(radius: 0.022, tube: 0.0055, radialSegments: 8, tubularSegments: 24, arc: .pi * 1.2), paint(0xeae5dc, 0.5, 0))
        handle.position = V3(0.051, 0.050, 0)
        handle.rotationZ = -.pi * 0.6
        mug.add(handle)
        mug.position = V3(-0.34, H.dashTop + 0.021, H.dashBack - 0.17)
        group.add(mug)
        parts["mug"] = mug
        mugX = -0.30
        mugV = 0
    }
}
