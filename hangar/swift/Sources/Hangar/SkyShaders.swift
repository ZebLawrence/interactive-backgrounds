/// The Phobos sky's shaders (sky.js): Mars, the stars, the Milky Way, the sun's disc, and the outdoor
/// surfaces (terrain and boulders).
///
/// Bindings beyond the standard ones (`DrawContext.bindCommon`, `Renderer.draw`): fragment buffer 3 the
/// module's own parameters; fragment textures 10 and up; fragment sampler 5 (wraps in u, clamps in v: the
/// equirectangular maps) and 6 (nearest, clamped: the footprint mask); vertex buffer 4 the per-vertex or
/// per-star extras, vertex buffer 5 the stars' parameters.
extension Shaders {
    static let skyShaders = """

    // Camera-relative: rotate by the view, never translate, and sit on the far plane. `k` is the depth it
    // lands on: the web version's 0.99999 for what is drawn without a depth test (Mars), and the last depth
    // short of 1 for what is depth-tested there (the stars, the sun's disc, the Milky Way): WebGL's 0.99999
    // is 2 km out with this camera, just at the terrain's edge; here the same number would be 1.7 km, in
    // front of the far ground.
    inline float4 skyPosition(constant Frame& F, float3 w, float k) {
        float3x3 rot = float3x3(F.view[0].xyz, F.view[1].xyz, F.view[2].xyz);
        float4 p = F.proj * float4(rot * w, 1.0);
        p.z = p.w * k;
        return p;
    }
    constant float SKY_FAR = 0.9999999;

    // MARK: Mars

    struct MarsOut { float4 position [[position]]; float3 n; float3 w; float2 uv; };

    struct MarsParams {
        float4 sun;     // xyz toward the sun, w = its intensity
        float4 pole;    // xyz; w = 1 once the mosaic is there
        float4 texel;   // xy = one texel of the mosaic
    };

    vertex MarsOut marsVertex(uint vid [[vertex_id]], device const float4* verts [[buffer(0)]],
                              constant Frame& F [[buffer(1)]], constant ItemParams& P [[buffer(2)]]) {
        float4 a = verts[vid * 2], b = verts[vid * 2 + 1];
        float3 w = (P.model * float4(a.xyz, 1.0)).xyz;
        MarsOut o;
        o.w = w;
        o.n = float3x3(P.model[0].xyz, P.model[1].xyz, P.model[2].xyz) * b.xyz;
        o.uv = float2(a.w, b.w);
        o.position = skyPosition(F, w, 0.99999);
        return o;
    }

    inline float marsLum(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

    fragment float4 marsFragment(MarsOut in [[stage_in]], constant MarsParams& U [[buffer(3)]],
                                 texture2d<float> marsMap [[texture(10)]], sampler ws [[sampler(5)]]) {
        float3 N = normalize(in.n);
        float3 V = normalize(-in.w);
        float3 albedo = float3(0.30, 0.12, 0.05);
        float3 Ns = N;
        if (U.pole.w > 0.5) {
            float3 c = marsMap.sample(ws, in.uv).rgb;
            // Gentle unsharp mask against the next mip up: the mosaic is magnified at narrow fields of view.
            float3 b = marsMap.sample(ws, in.uv, bias(1.0)).rgb;
            albedo = max(c + 0.45 * (c - b), float3(0.0));
            // Relief from the mosaic's luminance gradient along east (u) and north (v).
            float l0 = marsLum(c);
            float lu = marsLum(marsMap.sample(ws, in.uv + float2(U.texel.x, 0.0)).rgb) - l0;
            float lv = marsLum(marsMap.sample(ws, in.uv + float2(0.0, U.texel.y)).rgb) - l0;
            float3 E = cross(U.pole.xyz, N);
            float el = length(E);
            if (el > 1e-4) {
                E /= el;
                float3 Nn = cross(N, E);
                Ns = normalize(N - 1.2 * (lu * E + lv * Nn));
            }
        }
        float ndl = dot(Ns, U.sun.xyz);
        // Relief may tilt a slope into the light just past the terminator, not deep into the night side.
        float lit = max(ndl, 0.0) * smoothstep(-0.08, 0.04, dot(N, U.sun.xyz));
        // Lambert in three's units (radiance = albedo / pi x irradiance), as the ground gets it.
        float3 col = albedo * U.sun.w * lit * 0.31831;
        // A thin dusty limb on the day side.
        float rim = pow(1.0 - clamp(dot(N, V), 0.0, 1.0), 5.0);
        col += float3(0.9, 0.5, 0.3) * rim * smoothstep(-0.15, 0.35, dot(N, U.sun.xyz)) * 0.35;
        return float4(col, 1.0);
    }

    // MARK: Stars and the Milky Way

    // Washed out round Mars (its glare and its disc) and the sun: shared by the stars and the Milky Way.
    struct SkyWash {
        float4 mars;    // xyz toward Mars, w = cos of the washed-out cone
        float4 sun;     // xyz toward the sun, w = the stars' point scale (the pixel ratio)
        float4 gain;    // x = the stars' gain or the Milky Way's
    };

    inline float skyWash(constant SkyWash& S, float3 d) {
        float m = dot(d, S.mars.xyz);
        float s = dot(d, S.sun.xyz);
        return (1.0 - smoothstep(S.mars.w - 0.03, S.mars.w, m)) * (1.0 - smoothstep(0.55, 0.96, s));
    }

    // Stars: the Hipparcos catalogue (or a made-up stand-in), each at its V magnitude. Brightness steps 1.51x a
    // magnitude instead of the true 2.512x (flux to the 0.45), so the naked-eye stars stand out and
    // the faint ones down to V 12 still dust the sky, as in a long exposure; the brightest grow a little.
    // The web version draws GL points; here each star is an instance of one camera-facing square of the same
    // size in pixels (`stars`: (position, magnitude), (colour, 0) per star).
    struct StarOut { float4 position [[position]]; float3 color; float2 q; };

    vertex StarOut starVertex(uint vid [[vertex_id]], uint iid [[instance_id]], device const float4* verts [[buffer(0)]],
                              constant Frame& F [[buffer(1)]], constant ItemParams& P [[buffer(2)]],
                              device const float4* stars [[buffer(4)]], constant SkyWash& S [[buffer(5)]]) {
        float4 a = stars[iid * 2];
        float mag = a.w;
        float3 w = float3x3(P.model[0].xyz, P.model[1].xyz, P.model[2].xyz) * a.xyz;
        float b = S.gain.x * exp2(-0.6 * mag) * skyWash(S, normalize(w));
        float big = clamp((2.0 - mag) / 3.5, 0.0, 1.0);
        StarOut o;
        o.color = stars[iid * 2 + 1].rgb * min(b, 1.6);
        float2 corner = verts[vid * 2].xy;
        o.q = corner;
        float size = S.sun.w * (1.7 + 2.6 * big);
        if (b < 0.002) {
            o.position = float4(2.0, 2.0, 2.0, 1.0);
        } else {
            float4 p = skyPosition(F, w, SKY_FAR);
            p.xy += corner * size / F.screen.xy * p.w;
            o.position = p;
        }
        return o;
    }

    fragment float4 starFragment(StarOut in [[stage_in]]) {
        float a = exp(-3.0 * dot(in.q, in.q));
        return float4(in.color * a, 1.0);
    }

    // The Milky Way: NASA SVS's Deep Star Maps 2020 (Gaia DR2), without its Hipparcos and Tycho stars (those are
    // the points above), on a sphere turned by the same rotation as the stars.
    struct MwOut { float4 position [[position]]; float2 uv; float3 dir; };

    vertex MwOut milkyWayVertex(uint vid [[vertex_id]], device const float4* verts [[buffer(0)]],
                                constant Frame& F [[buffer(1)]], constant ItemParams& P [[buffer(2)]]) {
        float4 a = verts[vid * 2], b = verts[vid * 2 + 1];
        MwOut o;
        o.uv = float2(a.w, b.w);
        o.dir = (P.model * float4(a.xyz, 1.0)).xyz;
        o.position = skyPosition(F, o.dir, SKY_FAR);
        return o;
    }

    fragment float4 milkyWayFragment(MwOut in [[stage_in]], constant SkyWash& S [[buffer(3)]],
                                     texture2d<float> mwMap [[texture(10)]], sampler ws [[sampler(5)]]) {
        return float4(mwMap.sample(ws, in.uv).rgb * S.gain.x * skyWash(S, normalize(in.dir)), 1.0);
    }

    // MARK: The sun's disc

    struct SunOut { float4 position [[position]]; float2 q; };

    vertex SunOut sunDiscVertex(uint vid [[vertex_id]], device const float4* verts [[buffer(0)]],
                                constant Frame& F [[buffer(1)]], constant ItemParams& P [[buffer(2)]]) {
        float3 p = verts[vid * 2].xyz;
        SunOut o;
        o.q = p.xy;
        o.position = skyPosition(F, (P.model * float4(p, 1.0)).xyz, SKY_FAR);
        return o;
    }

    /// U: x = the disc's radius in the quad's units, y = the quad's half width: the glow is gone well before its edge.
    fragment float4 sunDiscFragment(SunOut in [[stage_in]], constant float4& U [[buffer(3)]]) {
        float sunDisc = U.x, sunHalf = U.y;
        float r = length(in.q);
        float disc = 1.0 - smoothstep(sunDisc * 0.9, sunDisc * 1.1, r);
        float glow = (exp(-r / (sunDisc * 3.0)) * 0.6 + exp(-r / (sunDisc * 12.0)) * 0.08) * (1.0 - smoothstep(0.4 * sunHalf, 0.95 * sunHalf, r));
        return float4(float3(1.0, 0.98, 0.94) * (disc * 60.0 + glow), 1.0);
    }

    // MARK: Outdoor surfaces

    // Outdoor surfaces (terrain and boulders) light themselves: the sun with its shadow map, a dim neutral fill
    // and Mars's warm light on whatever faces it. Under the standard material every fragment out there also paid
    // for the interior's area lights, lamps and red slots (3 ms of terrain alone at the computer-room window),
    // for light that never reaches it. Maps: albedo (sRGB) and a tangent-space normal map on screen-derivative
    // frames (three's perturbNormal2Arb), so any uv layout works.
    struct OutdoorOut {
        float4 position [[position]];
        float3 world;
        float3 normal;
        float2 uv;
        float col;      // the vertex colour (grey)
        float relief;   // the real ground's relief weight
    };

    constant int OUT_MASK = 1, OUT_GROUND = 2, OUT_ANTI_TILE = 4, OUT_TRIPLANAR = 8;

    struct OutdoorParams {
        float4 tint;        // rgb; w = triplanar repeats per metre
        float4 sunDir;      // xyz toward the sun; w = its intensity
        float4 fill;
        float4 marsDir;
        float4 marsFill;
        float4 maps;        // xy = normal scale, z = 1 with an albedo map, w = 1 with a normal map
        float4 mask;        // xy = the footprint mask's corner (x, z), zw = its size (m)
        float4 ground;      // xy = the real ground's centre, zw = cos and sin of its turn
        float4 ground2;     // x = its size (m), y = contrast, z = 1 with its albedo, w = 1 with its normals
        float4 flags;       // x = OUT_* bits
    };

    inline OutdoorOut outdoorOut(constant Frame& F, float4x4 model, float4 a, float4 b, float2 extra) {
        float4 w = model * float4(a.xyz, 1.0);
        float3 n = float3x3(model[0].xyz, model[1].xyz, model[2].xyz) * b.xyz;
        float nl = length(n);
        OutdoorOut o;
        o.world = w.xyz;
        o.normal = nl > 1e-8 ? n / nl : float3(0.0, 1.0, 0.0);
        o.uv = float2(a.w, b.w);
        o.col = extra.x;
        o.relief = extra.y;
        o.position = F.viewProj * w;
        return o;
    }

    /// `extra`: (vertex colour, relief weight) per vertex.
    vertex OutdoorOut outdoorVertex(uint vid [[vertex_id]], device const float4* verts [[buffer(0)]],
                                    constant Frame& F [[buffer(1)]], constant ItemParams& P [[buffer(2)]],
                                    device const float2* extra [[buffer(4)]]) {
        return outdoorOut(F, P.model, verts[vid * 2], verts[vid * 2 + 1], extra[vid]);
    }

    vertex OutdoorOut outdoorInstancedVertex(uint vid [[vertex_id]], uint iid [[instance_id]], device const float4* verts [[buffer(0)]],
                                             constant Frame& F [[buffer(1)]], constant ItemParams& P [[buffer(2)]],
                                             device const ItemInstance* inst [[buffer(3)]], device const float2* extra [[buffer(4)]]) {
        return outdoorOut(F, P.model * inst[iid].model, verts[vid * 2], verts[vid * 2 + 1], extra[vid]);
    }

    /// The sun's shadow is the renderer's own lookup (`sunShadowAt`: the receiver moved along its normal, a
    /// depth bias, 3x3 taps), with the same biases the web version's outdoor shader uses.
    fragment float4 outdoorFragment(OutdoorOut in [[stage_in]], bool front [[front_facing]], constant Frame& F [[buffer(0)]],
                                    constant Lights& L [[buffer(2)]], constant OutdoorParams& U [[buffer(3)]],
                                    depth2d<float> sunMap [[texture(4)]],
                                    texture2d<float> map [[texture(10)]], texture2d<float> normalMap [[texture(11)]],
                                    texture2d<float> terrainMask [[texture(12)]], texture2d<float> groundAlbedo [[texture(13)]],
                                    texture2d<float> groundNormal [[texture(14)]],
                                    sampler rs [[sampler(0)]], sampler cs [[sampler(1)]], sampler cmp [[sampler(2)]],
                                    sampler nearest [[sampler(6)]]) {
        int flags = int(U.flags.x + 0.5);
        // Screen derivatives first, before any branch, where they are defined.
        float3 q0 = dfdx(in.world), q1 = -dfdy(in.world);
        float2 st0 = dfdx(in.uv), st1 = -dfdy(in.uv);
        if (flags & OUT_MASK) {
            float2 mq = (in.world.xz - U.mask.xy) / U.mask.zw;
            if (all(mq > float2(0.0)) && all(mq < float2(1.0)) && terrainMask.sample(nearest, mq, level(0.0)).r > 0.5) discard_fragment();
        }
        float3 vn = normalize(in.normal);
        bool isFront = (F.camera.w > 0.0) ? front : !front;
        float3 Ng = vn * (isFront ? 1.0 : -1.0);
        float detail = 1.0;
        float2 gq = float2(0.0);
        if (flags & OUT_GROUND) {
            // The real ground: its scan coordinates (the seed's turn about the base centre), its 2 m normals tilting
            // the smooth base shape's (as far as the relief weight lets them), and the tiling scan kept for the fine
            // grain at the camera's feet, half strength from 60 m so its repeat never shows.
            float2 gd = in.world.xz - U.ground.xy;
            float2 groundRot = U.ground.zw;
            gq = float2(groundRot.x * gd.x + groundRot.y * gd.y, -groundRot.y * gd.x + groundRot.x * gd.y) / U.ground2.x + 0.5;
            if (U.ground2.w > 0.5 && in.relief > 0.0) {
                float3 t = groundNormal.sample(cs, gq).xyz * 2.0 - 1.0;
                float2 wxz = float2(groundRot.x * t.x - groundRot.y * t.y, groundRot.y * t.x + groundRot.x * t.y);
                Ng = normalize(Ng + in.relief * (float3(wxz.x, t.z, wxz.y) - float3(0.0, 1.0, 0.0)));
            }
            detail = mix(1.0, 0.5, smoothstep(8.0, 60.0, distance(in.world, F.camera.xyz)));
        }
        float3 N = Ng;
        float3 albedo = U.tint.rgb * in.col;
        float2 normalScale = U.maps.xy;
        if (flags & OUT_TRIPLANAR) {
            // The code-built rocks have no uvs: the maps are projected along the three world axes and blended by the
            // normal (the whiteout blend for the normal map), so there are no seams and no stretching.
            float3 tw = pow(abs(Ng), float3(4.0));
            tw /= tw.x + tw.y + tw.z;
            float3 tp = in.world * U.tint.w;
            if (U.maps.z > 0.5) albedo *= map.sample(rs, tp.zy).rgb * tw.x + map.sample(rs, tp.xz).rgb * tw.y + map.sample(rs, tp.xy).rgb * tw.z;
            if (U.maps.w > 0.5) {
                float3 nx = normalMap.sample(rs, tp.zy).xyz * 2.0 - 1.0;
                float3 ny = normalMap.sample(rs, tp.xz).xyz * 2.0 - 1.0;
                float3 nz = normalMap.sample(rs, tp.xy).xyz * 2.0 - 1.0;
                nx.xy *= normalScale; ny.xy *= normalScale; nz.xy *= normalScale;
                nx = float3(nx.xy + Ng.zy, abs(nx.z) * Ng.x);
                ny = float3(ny.xy + Ng.xz, abs(ny.z) * Ng.y);
                nz = float3(nz.xy + Ng.xy, abs(nz.z) * Ng.z);
                N = normalize(nx.zyx * tw.x + ny.xzy * tw.y + nz.xyz * tw.z);
            }
        } else {
            if (U.maps.z > 0.5) {
                float3 c = map.sample(rs, in.uv).rgb;
                if (flags & OUT_ANTI_TILE) {
                    // The scan's own large-scale luminance taken again at 13x the scale breaks its 2 m repeat.
                    float3 lw = float3(0.2126, 0.7152, 0.0722);
                    float mean = max(dot(map.sample(rs, float2(0.5), level(12.0)).rgb, lw), 0.01);
                    float2 q = float2x2(float2(0.8, 0.6), float2(-0.6, 0.8)) * in.world.xz / 26.0 + 0.37;
                    c *= clamp(mix(1.0, dot(map.sample(rs, q).rgb, lw) / mean, 0.7), 0.5, 1.6);
                }
                if (flags & OUT_GROUND) c = mix(map.sample(rs, float2(0.5), level(12.0)).rgb, c, detail);
                albedo *= c;
            }
            // The photograph: albedo x 2 stored (mean 1), its contrast raised a little (the highlands are even-toned).
            if ((flags & OUT_GROUND) && U.ground2.z > 0.5) albedo *= pow(groundAlbedo.sample(cs, gq).r * 2.0, U.ground2.y);
            if (U.maps.w > 0.5) {
                // The derivatives above are the web version's (y up); a view that mirrors the world (a probe's
                // cube face, the slime's mirror) turns the frame over, and F.camera.w turns it back.
                float3 q1perp = cross(q1, Ng), q0perp = cross(Ng, q0);
                float3 T = q1perp * st0.x + q0perp * st1.x;
                float3 B = q1perp * st0.y + q0perp * st1.y;
                float det = max(dot(T, T), dot(B, B));
                if (det > 0.0) {
                    float k = F.camera.w * rsqrt(det);
                    float3 mn = normalMap.sample(rs, in.uv).xyz * 2.0 - 1.0;
                    mn.xy *= normalScale * detail;
                    float3 Np = T * (mn.x * k) + B * (mn.y * k) + Ng * mn.z;
                    float l = length(Np);
                    if (l > 1e-6) N = Np / l;
                }
            }
        }
        // The geometric normal gates the mapped one, so relief never lights a face turned from the sun.
        float ndl = max(dot(N, U.sunDir.xyz), 0.0) * smoothstep(-0.05, 0.1, dot(Ng, U.sunDir.xyz));
        float shadow = ndl > 0.0 ? sunShadowAt(L, sunMap, cmp, in.world, vn) : 1.0;
        float3 irr = float3(U.sunDir.w * ndl * shadow) + U.fill.rgb + U.marsFill.rgb * max(dot(N, U.marsDir.xyz), 0.0);
        return float4(albedo * irr * 0.3183099, 1.0);
    }

    """
}
