import Metal
import simd

// Trawler — The glazing: the windscreen and the side windows, and the weather on them.
//
// Hangar's lesson about glass was blunt: a pane that reflects the room draws blurred bands across
// the view out, and the view out is the point. So by day this glass is almost not there — a faint
// green edge-tint and a little sheen at grazing angles, nothing more. What it does carry is the
// weather:
//
//   rain      beads that sit, grow, and then run. On a boat making way they run *up* and
//             outboard, not down: the airflow over a wheelhouse screen beats gravity above about
//             five knots, which is why a working boat's screen clears itself from the bottom.
//   salt      a haze that builds while she is throwing spray and washes off in rain. It is what
//             makes a screen in a gale look like a screen in a gale rather than a clean pane.
//   wipers    two arms on the outer panes, parked until it rains.
//   clear view the spinning disc on the centre pane: a glass circle turned at 1500 rpm that throws
//             off everything that lands on it. Always clear, always there, and the one detail that
//             says "working boat" more than anything else in the house.
//   fogging   the inside misting up, which it does when it is cold out and warm in, and which the
//             demister clears from the bottom of the screen upward.
//
// At night the glass picks up a dim reflection of the instrument lights, which is the real look of
// a wheelhouse after dark; it is deliberately weak, for the reason above.
//
// One pipeline serves every pane. The web sets the handful of per-pane uniforms in each mesh's
// onBeforeRender; here each pane's `customDraw` hands its own parameters to its own draw.

/// glass.js: PANE.
enum PANE {
    static let frontCentre = 0, frontSide = 1, side = 2, door = 3
}

/// `GlassParams` in the shader: the pane's matrix and the glazing's uniforms (float4x4 and float4 only).
private struct GlassParams {
    var model: simd_float4x4
    /// xy = uPaneSize (metres), z = uPaneKind, w = uTime.
    var pane: V4
    /// uRain, uSalt, uFog, uWiper.
    var weather: V4
    /// uClearView, uFlow, 0, 0.
    var flow: V4
    /// uCabinLight.
    var cabin: V4
}

extension Shaders {
    static let glass = """

    // MARK: - The glazing (glass.js: GLASS_VERT, GLASS_FRAG)

    struct GlassParams {
        float4x4 model;
        float4 pane;        // xy = uPaneSize: the pane in metres; z = uPaneKind; w = uTime
        float4 weather;     // x = uRain: 0..1 how hard it is raining; y = uSalt: 0..1 how much dried spray is on it;
                            // z = uFog: 0..1 how misted the inside is; w = uWiper: the wipers phase, 0..1 of a sweep; negative means parked
        float4 flow;        // x = uClearView: the clear-view screen rotation; y = uFlow: how hard the air is driving the drops up the screen (0..1)
        float4 cabin;       // uCabinLight: what the instruments throw back at the glass
    };

    struct GlassOut { float4 position [[position]]; float2 paneUv; float3 world; float3 normalW; };

    vertex GlassOut glassVertex(uint vid [[vertex_id]], device const float4* verts [[buffer(0)]],
                                constant Frame& F [[buffer(1)]], constant GlassParams& P [[buffer(2)]]) {
        float4 a = verts[vid * 2], b = verts[vid * 2 + 1];
        GlassOut o;
        o.paneUv = float2(a.w, b.w);
        float4 wp = P.model * float4(a.xyz, 1.0);
        o.world = wp.xyz;
        o.normalW = normalize(float3x3(P.model[0].xyz, P.model[1].xyz, P.model[2].xyz) * b.xyz);
        o.position = F.viewProj * wp;
        return o;
    }

    /// One layer of running drops. Each cell of the pane holds a drop that grows where it is, then
    /// breaks away and runs, leaving a thinning trail behind it. Returns the amount of water and the
    /// slope of the blob, which is what makes it act like a little lens.
    float2 glassDropLayer(float2 uv, float t, float scale, float speed) {
        float2 g = uv * scale;
        float2 id = floor(g);
        float2 f = fract(g);
        float2 r = hash22(id);
        float phase = fract(r.x + t * speed * (0.55 + 0.9 * r.y));
        // It sits for the first part of its cycle, then runs the length of the cell.
        float run = sstep(0.25, 1.0, phase);
        float cy = mix(0.18 + 0.3 * r.y, 1.25, run);
        float cx = 0.5 + (r.y - 0.5) * 0.5 + sin(phase * 9.0 + r.x * 6.0) * 0.03 * run;
        float size = (0.085 + 0.1 * r.x) * (1.0 - 0.45 * run);
        float2 d = (f - float2(cx, cy)) * float2(1.0, 0.85);
        float head = sstep(size, size * 0.25, length(d));
        float trailW = size * 0.42;
        float below = clamp((cy - f.y) / max(cy - 0.18, 0.001), 0.0, 1.0);
        float trail = sstep(trailW, 0.0, abs(f.x - cx)) * below * run * 0.5
            * (0.4 + 0.6 * hash21(id + floor(f.y * 7.0)));
        return float2(max(head, trail), -(d.x + d.y * 0.4) * head * 7.0);
    }

    /// The beads that never run: small, dense, and what a screen looks like in drizzle.
    float glassBeads(float2 uv, float scale, float t) {
        float2 g = uv * scale;
        float2 id = floor(g);
        float2 f = fract(g) - 0.5;
        float2 r = hash22(id) - 0.5;
        float on = step(0.35, fract(hash21(id + 3.1) + t * 0.04));
        return sstep(0.3, 0.08, length(f - r * 0.6)) * on;
    }

    fragment float4 glassFragment(GlassOut in [[stage_in]], constant Frame& F [[buffer(0)]], constant GlassParams& P [[buffer(1)]],
                                  texture2d<float> skyLut [[texture(8)]], texture2d<float> transLut [[texture(9)]],
                                  sampler ls [[sampler(3)]]) {
        Atmos A = { skyLut, transLut, ls };
        float2 uPaneSize = P.pane.xy;
        float uPaneKind = P.pane.z;
        float uTime = P.pane.w;
        float uRain = P.weather.x, uSalt = P.weather.y, uFog = P.weather.z, uWiper = P.weather.w;
        float uFlow = P.flow.y;
        float uNight = F.clock.z;
        float3 uCabinLight = P.cabin.xyz;
        float3 uSunColor = F.sunColor.xyz;

        float3 V = normalize(F.camera.xyz - in.world);
        float3 N = normalize(in.normalW);
        float ndv = abs(dot(N, V));
        float fres = 0.04 + 0.96 * pow(1.0 - ndv, 5.0);
        float2 uv = in.paneUv;              // in metres, so a drop is the same size on every window
        float2 m = max(uPaneSize, float2(0.05));

        // Above about five knots the airflow over the screen beats gravity and the drops climb.
        float2 flowUv = float2(uv.x, uv.y * mix(-1.0, 1.0, uFlow));
        float t = uTime;

        float wet = 0.0, lens = 0.0;
        if (uRain > 0.01) {
            float2 a = glassDropLayer(flowUv, t, 3.4, 0.10 + 0.22 * uRain);
            float2 b = glassDropLayer(flowUv + 0.37, t, 5.9, 0.14 + 0.30 * uRain);
            wet = max(a.x, b.x * 0.8) * uRain;
            lens = (a.y + b.y * 0.7) * uRain;
            wet = max(wet, glassBeads(uv, 26.0, t) * uRain * 0.45);
        }

        // Dried spray, washed off again by rain.
        float salt = uSalt * (0.45 + 0.55 * fbm2d(uv * 9.0, 3));
        salt *= 1.0 - 0.7 * sstep(0.1, 0.6, uRain);

        // Misting on the inside, cleared from the bottom upward by the demister.
        float fog = uFog * sstep(0.0, 0.45, uv.y / m.y) * (0.6 + 0.4 * fbm2d(uv * 4.0 + 11.0, 2));

        // The wipers, on the two outer front panes.
        float armMask = 0.0;
        if (uPaneKind > 0.5 && uPaneKind < 1.5 && uWiper >= 0.0) {
            float2 pivot = float2(m.x * 0.5, -0.12);
            float2 d = uv - pivot;
            float ang = atan2(d.x, d.y);
            float sweep = (uWiper < 0.5 ? uWiper : 1.0 - uWiper) * 2.0;
            float arm = mix(-0.62, 0.62, sweep);
            float near = abs(ang - arm);
            float reach = step(length(d), m.y * 1.3);
            float cleared = sstep(0.30, 0.0, near) * reach;
            wet *= 1.0 - cleared * 0.92;
            salt *= 1.0 - cleared * 0.5;
            fog *= 1.0 - cleared * 0.3;
            lens *= 1.0 - cleared;
            armMask = sstep(0.014, 0.005, near) * reach;
        }

        // The clear-view screen on the centre pane: a glass disc spun fast enough to throw off anything
        // that lands on it. Always clear, and the detail that says "working boat" more than any other.
        float rim = 0.0;
        if (uPaneKind < 0.5) {
            float2 c = float2(m.x * 0.5 + 0.08, m.y * 0.52);
            float r = length(uv - c);
            float disc = sstep(0.195, 0.175, r);
            wet *= 1.0 - disc;
            salt *= 1.0 - disc;
            fog *= 1.0 - disc;
            lens *= 1.0 - disc;
            rim = sstep(0.212, 0.196, r) * sstep(0.172, 0.19, r);
            // The drive motor behind the hub, a dark blur.
            rim = max(rim, sstep(0.040, 0.030, r));
        }

        // The sky straight up: the ambient on the glass's own fittings.
        float3 sky = skyRadiance(F, A, float3(0.0, 1.0, 0.0));
        // The wiper arm, dark against the light. It sits over everything else on its pane.
        if (armMask > 0.02) {
            float3 arm = float3(0.03, 0.033, 0.035) * (uSunColor * 0.12 + sky);
            return float4(arm, armMask * 0.92);
        }
        if (rim > 0.02) {
            float3 brass = float3(0.42, 0.30, 0.11) * (uSunColor * 0.22 + sky * 0.7);
            return float4(brass, rim * 0.95);
        }

        // What the glass itself adds, which by day is as close to nothing as it can be: a grazing sheen
        // and a green edge tint. The view out is the point (Hangar's lesson about reflective panes).
        // Where the pane is edge-on - the sliver of glass that runs behind a mullion, say - the Fresnel
        // term goes to one and the reflected ray points steeply down into the water. The sky table has
        // nothing below the horizon, so reading it there returns the bottom row and paints a saturated
        // green band down the whole edge of the window. A pane reflecting downward is showing the sea,
        // which is dark: the ray is clamped to the horizon and the sheen fades out under it.
        float3 R = normalize(reflect(-V, N));
        float above = sstep(-0.03, 0.05, R.y);
        float3 sheen = skyRadiance(F, A, float3(R.x, max(R.y, 0.0), R.z)) * fres * 0.45 * (0.12 + 0.88 * above);
        float3 cabin = uCabinLight * (0.10 + 0.5 * fres) * uNight;
        // A drop is bright against a dark sea and dark against a bright sky, because it is a lens.
        float3 lit = skyRadiance(F, A, normalize(float3(V.x, abs(V.y) + 0.25, V.z)));
        float3 wetColor = lit * clamp(0.55 + 0.9 * lens, 0.0, 2.5);
        float3 saltColor = lit * 0.5 + uSunColor * 0.02;
        float3 fogColor2 = lit * 0.45 + uCabinLight * 0.25;

        float alpha = clamp(wet * 0.72 + salt * 0.30 + fog * 0.5 + fres * 0.08 + 0.03, 0.0, 0.96);
        float3 color = sheen + cabin
            + wetColor * wet * 0.72
            + saltColor * salt * 0.30
            + fogColor2 * fog * 0.5;
        return float4(color, alpha);
    }

    """
}

final class Glazing {
    // The web's material uniforms (the shared ones - the tables of the air, the sun, uNight - are in `Frame`).
    private(set) var time: Float = 0
    private(set) var rain: Float = 0
    private(set) var flow: Float = 0.5
    private(set) var clearView: Float = 0
    private(set) var cabinLight = V3(0.1, 0.08, 0.05)
    private(set) var wiperPhase: Float = -1
    private(set) var wipersOn = false
    private(set) var salt: Float = 0
    private(set) var fog: Float = 0

    init() {}

    private struct Pane {
        weak var mesh: Node?
        var kind: Int
        var width: Float
        var height: Float
    }
    private var registered: [Pane] = []

    /**
     * Whether each pane is drawn with its own size and kind, as glass.js means it to be (false: as
     * the web version really draws them).
     *
     * glass.js sets uPaneSize and uPaneKind in each mesh's onBeforeRender, on the one material every
     * pane shares. three uploads a material's uniforms when it changes material, not per object, so
     * of a run of panes only the first one's values ever reach the program: on the web every pane in
     * a pass is drawn with the size and kind of the first pane drawn, which is the farthest one in
     * view (three sorts transparent things back to front). Looking ahead that is a front side pane:
     * the wipers sweep all the glass when it rains and the clear-view screen's brass ring is never
     * seen; it shows only when the centre pane is the farthest pane in the frustum. That is the
     * picture the web version has, so it is the default here. Set this to draw what the shader was
     * written for: a wiper on each outer front pane and the clear-view screen on the centre one.
     */
    var perPaneUniforms = false

    /// The pane three would draw first in this pass: among those in the camera's frustum, the one
    /// whose origin is farthest in clip depth (WebGLRenderList's reversePainterSortStable: z descending,
    /// then the order they were made in). A point behind the camera sorts beyond the far plane there.
    private func firstDrawn(_ ctx: DrawContext) -> Pane? {
        var best: Pane?
        var bestKey = -Float.infinity
        for pane in registered {
            guard let node = pane.mesh, let mesh = node.mesh, ctx.shows(node.layers) else { continue }
            var visible = true
            var n: Node? = node
            while let m = n { if !m.visible { visible = false }; n = m.parent }
            if !visible { continue }
            let world = node.worldMatrix
            let u = world.upper3
            let radius = mesh.radius * max(u.columns.0.length, max(u.columns.1.length, u.columns.2.length))
            guard ctx.frustum.intersects(center: world.point(mesh.center), radius: radius) else { continue }
            // three's key is the origin's NDC depth, c0 + c1 / z in view space (c1 > 0): 1 / z orders the same.
            let z = (ctx.data.view * V4(world.translation, 1)).z
            let key = abs(z) < 1e-9 ? Float.infinity : 1 / z
            if key > bestKey { bestKey = key; best = pane }
        }
        return best
    }

    /**
     * Tells a pane mesh what shape and kind it is; its uniforms are set as it is drawn.
     *
     * The pane is a `Node` with a mesh and no material: its `customDraw` draws it with the glazing's
     * own pipeline (three's ShaderMaterial: transparent, no depth write, both sides, normal blending)
     * among the transparent things, at this render order, in every colour pass whose camera has the
     * default layer (the picture and the chrome's cube map; not the land's mirror image).
     */
    func register(_ mesh: Node, _ kind: Int, _ width: Float, _ height: Float) {
        mesh.userData["pane"] = (kind: kind, width: width, height: height)
        mesh.material = nil
        registered.append(Pane(mesh: mesh, kind: kind, width: width, height: height))
        mesh.customDraw = { [weak self, weak mesh] ctx, world in
            guard let self, let mesh, let gpu = mesh.mesh?.gpu, !ctx.isShadow else { return }
            var kind = kind, width = width, height = height
            if !self.perPaneUniforms, let first = self.firstDrawn(ctx) { kind = first.kind; width = first.width; height = first.height }
            var p = GlassParams(model: world, pane: V4(width, height, Float(kind), self.time),
                                weather: V4(self.rain, self.salt, self.fog, self.wiperPhase),
                                flow: V4(self.clearView, self.flow, 0, 0), cabin: V4(self.cabinLight, 0))
            let e = ctx.encoder
            ctx.use("glassVertex", "glassFragment", blend: .alpha, depthWrite: false)
            e.setCullMode(.none)
            e.setVertexBytes(&p, length: MemoryLayout<GlassParams>.stride, index: 2)
            e.setFragmentBytes(&p, length: MemoryLayout<GlassParams>.stride, index: 1)
            e.setVertexBuffer(gpu.vertices, offset: 0, index: 0)
            e.drawIndexedPrimitives(type: .triangle, indexCount: gpu.count, indexType: .uint32, indexBuffer: gpu.indices, indexBufferOffset: 0)
        }
        mesh.renderOrder = 800
        // The default layer only: the glass is not part of the room the occlusion pass measures, and
        // nothing else keys on the interior layer.
        mesh.layers = [.default]
    }

    /**
     * - Parameters:
     *   - rain: uRain
     *   - spray: how much spray she is throwing
     *   - speedKnots: her speed through the water
     *   - night: uNight
     *   - cabin: what the instruments throw back at the glass (already divided by the exposure)
     *   - wipers: the switch on the panel
     */
    func update(_ dt: Double, rain rainIn: Float, spray: Float, speedKnots: Float, night: Float, cabin: V3, wipers: Bool) {
        let dt = Float(dt)
        time = (time + dt).truncatingRemainder(dividingBy: 3600)
        let rain = clamp01(rainIn)
        self.rain = rain
        // Spray dries to salt; rain washes it off. A working screen is never quite clean.
        let dep = spray * 0.06 + 0.004
        salt = clamp01(salt + (dep - salt * (0.02 + rain * 0.55)) * dt)
        // Misting: warm wheelhouse, cold night, and the demister only just keeping up.
        let want = clamp01(night * 0.5 + rain * 0.35) * 0.5
        fog = approach(fog, want, 14, dt)
        // The airflow beats gravity above about five knots, and the drops start climbing.
        flow = clamp01((speedKnots - 2.5) / 5)
        cabinLight = cabin

        // The wipers run while it rains, and park when it stops: one more sweep, then still. The
        // switch on the overhead panel starts them whatever the weather, the way you do when the
        // screen has gone salty and you want a look at what is ahead.
        let wantWipers = rain > 0.12 || wipers
        if wantWipers { wipersOn = true }
        if wipersOn {
            wiperPhase = (wiperPhase < 0 ? 0 : wiperPhase) + dt / 2.4
            if wiperPhase >= 1 {
                wiperPhase -= 1
                if !wantWipers { wipersOn = false; wiperPhase = -1 }
            }
        }
        clearView = (clearView + dt * 25).truncatingRemainder(dividingBy: TAU)
    }
}
