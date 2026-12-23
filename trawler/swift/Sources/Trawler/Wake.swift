import Foundation
import Metal
import simd

// Her wake, her bow wave and the spray she throws (wake.js).
//
// Two different things, because they behave differently:
//
// The **foam trail** is a texture in world coordinates that follows the boat. Every frame the hull
// stamps itself into it and the whole thing fades a little; when the frame has to move, the old
// contents are copied across at a whole-texel offset so nothing swims. That is what lets the trail
// bend round every turn she makes and still be there two minutes later, which no analytic pattern
// can do.
//
// The **wake waves** are analytic, in her own frame. Kelvin worked out in 1887 that a ship's wake
// is contained in a wedge of 19.47 degrees either side of the track whatever her speed, and that
// inside it are transverse crests a wavelength 2 pi V^2 / g apart with divergent crests running
// out to the edge. Both of those are written straight into the water's vertex shader; they only
// matter within a hundred metres or so of her, which is close enough to the present that a turn
// has not had time to distort them.
//
// The **bow wave** is the wedge of water she pushes up and the white that breaks off it, and the
// **spray** is what comes off that wedge in a sea, thrown up and blown aft by the wind.

enum WAKE {
    static let size = 1024
    static let extent = 900.0 // m across the whole texture: about three minutes of trail at six knots
    static let fade = 70.0 // s for the trail to die away
    static let maxSpray = 900
}

// MARK: - WakeField: the trail texture and the pass that keeps it

final class WakeField {
    // One channel is all the trail is (the web version's half-float RGBA target carries it in red).
    private let targets: [MTLTexture]
    private var index = 0
    /// The frame's centre in the true world (render position + origin): it only ever moves in whole
    /// texels of that world, so the trail survives the render origin's 2048 m steps, which are not a
    /// whole number of texels.
    private var centre = D2(0, 0)
    /// uWakeFrame: centre x, z (render coordinates), half extent, 1 / half extent.
    private(set) var frame = V4(0, 0, Float(WAKE.extent / 2), Float(2 / WAKE.extent))
    /// uWakeBoat: boat x, z, heading sin, heading cos.
    private(set) var boat = V4(0, 0, 0, 1)
    /// uWakeDrive: speed through the water (m/s), how hard she is driven 0..1.
    private(set) var drive = V2(0, 0)
    private var time: Float = 0

    // What the next pass will do: several steps between two frames fold into one pass.
    private var pendingShift = D2(0, 0)
    private var pendingFade = 1.0
    private var pending = false
    private var boatUv = V2(0.5, 0.5)
    private var heading = V2(0, 1)

    var texture: MTLTexture { targets[index] }

    init() {
        let gpu = GPU.shared
        targets = (0..<2).map { _ in gpu.target(.r16Float, width: WAKE.size, height: WAKE.size, write: true) }
        clear()
    }

    func clear() {
        guard let cb = GPU.shared.queue.makeCommandBuffer() else { return }
        for t in targets {
            let p = MTLRenderPassDescriptor()
            p.colorAttachments[0].texture = t
            p.colorAttachments[0].loadAction = .clear
            p.colorAttachments[0].storeAction = .store
            p.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            cb.makeRenderCommandEncoder(descriptor: p)?.endEncoding()
        }
        cb.commit()
    }

    /// `origin`: the render origin (scene.js: maintainOrigin), so the trail is kept in the true world.
    func step(_ dt: Double, _ b: Boat, origin: D3) {
        let texel = WAKE.extent / Double(WAKE.size)
        // The frame only ever moves in whole texels, so the old contents land exactly on the grid.
        let wantX = ((b.position.x + origin.x) / texel).rounded() * texel
        let wantZ = ((b.position.z + origin.z) / texel).rounded() * texel
        pendingShift += D2((wantX - centre.x) / WAKE.extent, (wantZ - centre.y) / WAKE.extent)
        centre = D2(wantX, wantZ)
        frame = V4(Float(wantX - origin.x), Float(wantZ - origin.z), Float(WAKE.extent / 2), Float(2 / WAKE.extent))

        let speed = (b.velocity.x * b.velocity.x + b.velocity.z * b.velocity.z).squareRoot()
        let d = clamp01(speed / 3.6) * clamp01(b.throttle * 1.6)
        drive = V2(Float(speed), Float(d))
        pendingFade *= exp(-dt / WAKE.fade)
        boatUv = V2(Float((b.position.x + origin.x - wantX) / WAKE.extent + 0.5), Float((b.position.z + origin.z - wantZ) / WAKE.extent + 0.5))
        // Her heading as a direction in the texture's uv (x east, y south, same as the world).
        heading = V2(Float(sin(b.heading)), Float(-cos(b.heading)))
        time = (time + Float(dt)).truncatingRemainder(dividingBy: 600)
        pending = true
        boat = V4(Float(b.position.x), Float(b.position.z), Float(sin(b.heading)), Float(cos(b.heading)))
    }

    /// One pass: the old trail, shifted to the new frame and faded, plus whatever the hull is laying down.
    func encode(_ cb: MTLCommandBuffer) {
        guard pending, let e = cb.makeComputeCommandEncoder() else { return }
        let gpu = GPU.shared
        let next = 1 - index
        let p = gpu.computePipeline("wakeStep")
        e.setComputePipelineState(p)
        e.setTexture(targets[index], index: 0)
        e.setTexture(targets[next], index: 1)
        e.setSamplerState(gpu.lutSampler, index: 0)
        var params = (V4(Float(pendingShift.x), Float(pendingShift.y), Float(pendingFade), 1 / Float(WAKE.size)),
                      V4(boatUv.x, boatUv.y, heading.x, heading.y),
                      V4(Float(11.2 / WAKE.extent), Float(3.3 / WAKE.extent), drive.y, time))
        e.setBytes(&params, length: MemoryLayout<(V4, V4, V4)>.stride, index: 0)
        let w = p.threadExecutionWidth, h = p.maxTotalThreadsPerThreadgroup / w
        e.dispatchThreads(MTLSize(width: WAKE.size, height: WAKE.size, depth: 1), threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
        e.endEncoding()
        index = next
        pendingShift = D2(0, 0)
        pendingFade = 1
        pending = false
    }

    /// Copies her wake into a frame's uniforms (ocean.js: useWake).
    func write(_ f: inout FrameData) {
        f.wakeFrame = frame
        f.wakeBoat = boat
        f.wakeDrive = V4(drive.x, drive.y, 0, 0)
    }
}

// MARK: - Spray: what comes off the bow when she is working in a sea

final class Spray {
    let rng: Rng
    let count = WAKE.maxSpray
    private var pos: [V3]
    private var vel: [V3]
    /// age, life, size
    private var data: [V3]
    private(set) var live = 0
    private var next = 0
    /// uColor: spray is water, and shows whatever light is falling on it (set by the scene).
    var color = V3(1.0, 1.05, 1.1)
    private var pixelRatio: Float = 1
    private let map: MTLTexture
    private let buffers: [MTLBuffer]
    let node = Node("spray")

    init(_ rng: Rng) {
        self.rng = rng
        pos = [V3](repeating: .zero, count: count)
        vel = [V3](repeating: .zero, count: count)
        data = [V3](repeating: V3(0, -1, 0), count: count)
        map = Art.texture(Art.blob(96, hardness: 0.1), srgb: false)
        buffers = (0..<FrameRing.count).map { _ in GPU.shared.buffer(length: WAKE.maxSpray * 2 * MemoryLayout<V4>.stride) }
        node.renderOrder = 820
        node.layers = [.default, .world]
        node.customDraw = { [unowned self] ctx, _ in self.draw(ctx) }
    }

    private func emit(_ x: Double, _ y: Double, _ z: Double, _ vx: Double, _ vy: Double, _ vz: Double, _ life: Double, _ size: Double) {
        let i = next
        next = (next + 1) % count
        pos[i] = V3(Float(x), Float(y), Float(z))
        vel[i] = V3(Float(vx), Float(vy), Float(vz))
        data[i] = V3(0, Float(life), Float(size))
    }

    /// `weather`: the derived weather; `wind`: the wind as a direction vector.
    func step(_ dt: Double, _ boat: Boat, _ weather: Derived, _ wind: D2, _ pixelRatio: Double = 1) {
        self.pixelRatio = Float(pixelRatio)
        let speed = (boat.velocity.x * boat.velocity.x + boat.velocity.z * boat.velocity.z).squareRoot()
        // She throws spray when the bow is working: that means driving hard, a sea running, or the
        // forefoot coming out and crashing back.
        let slam = clamp01(1 - (boat.ocean.time - boat.slamT) / 0.7) * boat.slamStrength
        let base = clamp01((speed - 1.6) / 3.0) * clamp01(weather.sea * 2.4)
        let rate = (base * 90 + slam * 700) * dt
        let fwdX = sin(boat.heading), fwdZ = -cos(boat.heading)
        var n = Int(floor(rate))
        if rng.next() < rate - Double(n) { n += 1 }
        for _ in 0..<n {
            // Off the shoulder of the bow, either side, where the wedge breaks.
            let side: Double = rng.coin() ? 1 : -1
            let px = side * rng.range(1.6, 3.2), py = rng.range(0.4, 1.8), pz = -rng.range(6.5, 10.5)
            let p = boat.toWorld(px, py, pz)
            let up = rng.range(2.0, 6.5) * (0.4 + base + slam * 1.6)
            let out = rng.range(1.2, 4.0) * side
            let vx = boat.velocity.x + fwdX * rng.range(0.5, 2.5) + out * -fwdZ
            let vz = boat.velocity.z + fwdZ * rng.range(0.5, 2.5) + out * fwdX
            let life = rng.range(0.9, 2.4), size = rng.range(0.10, 0.42)
            emit(p.x, p.y, p.z, vx, up, vz, life, size)
        }

        // Spindrift: in a real blow the crests themselves come off and blow downwind.
        if weather.spray > 0.02 {
            let drift = weather.spray * 60 * dt
            var m = Int(floor(drift))
            if rng.next() < drift - Double(m) { m += 1 }
            for _ in 0..<m {
                let a = rng.range(0, TAUd), r = rng.range(8, 70)
                let x = boat.position.x + cos(a) * r
                let z = boat.position.z + sin(a) * r
                let h = boat.ocean.sample(x, z, boat.ocean.time).h
                let vx = wind.x * weather.u10 * 0.45 + rng.gauss()
                let vy = rng.range(0.3, 2.2)
                let vz = wind.y * weather.u10 * 0.45 + rng.gauss()
                let life = rng.range(1.4, 3.4), size = rng.range(0.14, 0.52)
                emit(x, h + 0.3, z, vx, vy, vz, life, size)
            }
        }

        // Move what is in the air: gravity, and the wind getting hold of it.
        let windX = Float(wind.x * weather.u10 * 0.5), windZ = Float(wind.y * weather.u10 * 0.5)
        let fdt = Float(dt)
        var alive = 0
        let t = boat.ocean.time
        for i in 0..<count {
            if data[i].y <= 0 { continue }
            data[i].x += fdt
            if data[i].x >= data[i].y { data[i].y = -1; continue }
            // Small drops have little inertia: the wind takes them almost at once.
            let grip = 1 - exp(-fdt / (0.35 + data[i].z * 0.5))
            vel[i].x += (windX - vel[i].x) * grip
            vel[i].z += (windZ - vel[i].z) * grip
            vel[i].y -= 9.81 * fdt * 0.55
            pos[i] += vel[i] * fdt
            // Back into the sea it came from.
            if Double(pos[i].y) < boat.ocean.sample(Double(pos[i].x), Double(pos[i].z), t).h - 0.2 { data[i].y = -1 } else { alive += 1 }
        }
        live = alive
    }

    /// The render origin moved by a whole step: what is in the air moves with it.
    func shiftOrigin(_ dx: Double, _ dz: Double) {
        for i in 0..<count { pos[i].x -= Float(dx); pos[i].z -= Float(dz) }
    }

    private func draw(_ ctx: DrawContext) {
        guard live > 0 else { return }
        let b = buffers[ctx.slot]
        let out = b.contents().bindMemory(to: V4.self, capacity: count * 2)
        for i in 0..<count {
            out[i * 2] = V4(pos[i], data[i].x)
            out[i * 2 + 1] = V4(data[i].y, data[i].z, 0, 0)
        }
        let e = ctx.encoder
        ctx.use("sprayVertex", "sprayFragment", blend: .alpha, depthWrite: false)
        e.setCullMode(.none)
        e.setVertexBuffer(b, offset: 0, index: 0)
        // A point's size is in pixels of whatever it is drawn into.
        let target: V2 = ctx.pass == .chrome ? V2(128, 128) : V2(ctx.data.screen.x, ctx.data.screen.y)
        var p = (V4(color, pixelRatio), V4(target.x, target.y, 0, 0))
        e.setVertexBytes(&p, length: MemoryLayout<(V4, V4)>.stride, index: 2)
        e.setFragmentBytes(&p, length: MemoryLayout<(V4, V4)>.stride, index: 1)
        e.setFragmentTexture(map, index: 0)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
    }
}

// MARK: - Shaders

extension Shaders {
    static let wake = """

    // MARK: - Wake (wake.js)

    struct WakeStep { float4 a; float4 b; float4 c; };

    /// WAKE_FRAG. a: xy = uShift (where the previous frame sits in this one, in uv), z = uFade,
    /// w = uTexel; b: xy = uBoat (in this frame's uv), zw = uHeading (a unit vector in uv space);
    /// c: x = uHalfLength, y = uHalfBeam, z = uStrength (how hard she is working: nothing at rest, a
    /// lot at full ahead), w = uTime.
    kernel void wakeStep(texture2d<float, access::sample> prevTex [[texture(0)]], texture2d<float, access::write> outTex [[texture(1)]],
                         sampler s [[sampler(0)]], constant WakeStep& P [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
        float2 uv = (float2(gid) + 0.5) * P.a.w;
        float2 prevUv = uv + P.a.xy;
        float prev = 0.0;
        if (prevUv.x > 0.0 && prevUv.x < 1.0 && prevUv.y > 0.0 && prevUv.y < 1.0) {
            prev = prevTex.sample(s, prevUv, level(0.0)).r * P.a.z;
        }

        // The hull's footprint, in her own frame.
        float halfLength = P.c.x, halfBeam = P.c.y, strength = P.c.z;
        float2 d = uv - P.b.xy;
        float2 fwd = P.b.zw;
        float2 side = float2(-fwd.y, fwd.x);
        float along = dot(d, fwd);      // positive ahead of her
        float across = dot(d, side);
        // From the bow back to a couple of lengths astern: the hull itself, then the prop race.
        float inHull = sstep(-halfLength * 2.6, -halfLength * 0.9, along) * step(along, halfLength);
        float width = halfBeam * mix(1.0, 2.1, clamp(-along / (halfLength * 2.6), 0.0, 1.0));
        float band = sstep(width, width * 0.35, abs(across));
        float lay = inHull * band * strength * 0.8;
        // The propeller's race is the white part: a narrow, hard boil right behind her.
        float race = sstep(-halfLength * 1.9, -halfLength * 0.95, along) * step(along, -halfLength * 0.8)
            * sstep(halfBeam * 0.8, 0.0, abs(across)) * strength;
        lay = max(lay, race * 1.2);
        // Broken up a little, or it reads as a painted stripe.
        lay *= 0.55 + 0.45 * vnoise(uv * 900.0 + P.c.w * 0.4);

        outTex.write(float4(clamp(max(prev, lay), 0.0, 1.0), 0.0, 0.0, 1.0), gid);
    }

    // What the water shader uses to read the trail and to add the Kelvin pattern (WAKE_GLSL).

    /// The foam she has laid down, at a world point. `s`: linear, clamped, no mipmaps.
    float wakeFoam(constant Frame& F, texture2d<float> wakeTex, sampler s, float2 world) {
        float2 uv = (world - F.wakeFrame.xy) * F.wakeFrame.w * 0.5 + 0.5;
        if (uv.x < 0.002 || uv.x > 0.998 || uv.y < 0.002 || uv.y > 0.998) return 0.0;
        return wakeTex.sample(s, uv, level(0.0)).r;
    }

    /// The Kelvin pattern: transverse crests across the track and divergent crests along the arms of
    /// the wedge, all inside 19.47 degrees of the track whatever her speed. Returns the height in
    /// metres; the foam that goes with it comes back in y.
    float2 kelvinWake(constant Frame& F, float2 world) {
        float speed = F.wakeDrive.x;
        if (speed < 0.4) return float2(0.0);
        float2 d = world - F.wakeBoat.xy;
        float2 fwd = float2(F.wakeBoat.z, -F.wakeBoat.w);     // her heading as a direction
        float2 side = float2(-fwd.y, fwd.x);
        float astern = -dot(d, fwd);
        float across = dot(d, side);
        if (astern < -14.0 || astern > 160.0) return float2(0.0);

        // The wedge. Its half width grows with distance astern at a fixed angle.
        float halfWidth = 0.3536 * max(astern, 0.0) + 3.2;
        float edge = abs(across) - halfWidth;
        float inside = sstep(5.0, -6.0, edge);
        // The transverse crests: wavelength 2 pi V^2 / g, which is why a fast boat's wake is long.
        float lambda = max(6.2831853 * speed * speed / 9.81, 2.5);
        float transverse = cos(6.2831853 * astern / lambda);
        // The divergent crests run out along the arms at about half that wavelength.
        float arm = abs(across) * 2.83 - astern;
        float divergent = cos(6.2831853 * arm / (lambda * 0.62)) * sstep(14.0, 1.0, abs(edge));
        float decay = exp(-astern / 52.0) * inside;
        float amp = 0.26 * F.wakeDrive.y * clamp(speed / 4.5, 0.0, 1.4);
        float h = (transverse * 0.55 + divergent * 0.45) * decay * amp;

        // The bow wave: a wedge of water she pushes up, highest right at the shoulder.
        float bowAlong = -astern;                 // positive ahead of her
        float bow = 0.0;
        if (bowAlong > -12.0 && bowAlong < 13.0) {
            float shoulder = sstep(13.0, 2.0, abs(bowAlong - 4.0));
            float lateral = sstep(7.5, 2.4, abs(across)) * sstep(1.4, 3.0, abs(across));
            bow = shoulder * lateral * 0.55 * F.wakeDrive.y * clamp(speed / 4.0, 0.0, 1.3);
        }
        // The white: along the arms, along the bow wave, and everywhere the hull has been.
        // The white along the arms is a soft band, not a painted stripe, and it is gone within a
        // couple of hundred metres: the trail that lasts is the texture, which bends with her turns.
        float foam = sstep(7.0, 1.0, abs(edge)) * decay * F.wakeDrive.y * 0.55;
        foam = max(foam, bow * 1.1);
        return float2(h + bow, clamp(foam, 0.0, 1.0));
    }

    // Spray. The web version draws points; a point here is capped at 511 pixels, and a drop a metre
    // from the eye is three times that, so each is a quad of the same size instead.

    struct SprayParams { float4 color; float4 target; };
    struct SprayOut { float4 position [[position]]; float2 uv; float age; };

    /// Two float4 a drop: position and age; life, size.
    vertex SprayOut sprayVertex(uint vid [[vertex_id]], uint iid [[instance_id]], device const float4* drops [[buffer(0)]],
                                constant Frame& F [[buffer(1)]], constant SprayParams& P [[buffer(2)]]) {
        const float2 corners[6] = { float2(-1, -1), float2(1, -1), float2(-1, 1), float2(-1, 1), float2(1, -1), float2(1, 1) };
        float4 d0 = drops[iid * 2], d1 = drops[iid * 2 + 1];
        SprayOut o;
        o.age = d0.w / max(d1.x, 0.001);
        o.uv = corners[vid] * 0.5 + 0.5;
        if (d1.x <= 0.0) { o.position = float4(2.0, 2.0, 2.0, 1.0); return o; }
        float4 mv = F.view * float4(d0.xyz, 1.0);
        // The size is a real one: a drop of spray is a few centimetres, and the size on the screen has
        // to come out of that and the distance rather than out of a number that happens to look right
        // at ten metres and like a beach ball at two.
        float size = d1.y * P.color.w * (540.0 / max(-mv.z, 0.5)) * (0.75 + 0.9 * o.age);
        float4 p = F.proj * mv;
        p.xy += corners[vid] * size / P.target.xy * p.w;
        o.position = p;
        return o;
    }

    fragment float4 sprayFragment(SprayOut in [[stage_in]], constant SprayParams& P [[buffer(1)]],
                                  texture2d<float> map [[texture(0)]], sampler s [[sampler(1)]]) {
        float a = map.sample(s, in.uv).a;
        // It breaks off bright and white, then thins into mist and goes.
        float fade = sstep(0.0, 0.08, in.age) * (1.0 - sstep(0.45, 1.0, in.age));
        float alpha = a * fade * 0.85;
        if (alpha < 0.004) discard_fragment();
        return float4(P.color.rgb, alpha);
    }
    """
}
