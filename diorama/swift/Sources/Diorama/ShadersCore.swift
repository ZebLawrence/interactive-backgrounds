/// Metal shaders, compiled at launch (`GPU`). The parts of three.js the web version leans on:
/// MeshStandardMaterial and MeshBasicMaterial (colour, normal, roughness, metalness and emissive maps; spot and
/// point lamps with their shadow maps; a hemisphere light), gi.js's irradiance volume and reflection cube, and
/// post.js's stack (normals from depth, ground-truth ambient occlusion and its denoise, the combine, bloom, ACES).
///
/// Texture orientation: canvases and image files are uploaded with row 0 at the top, while the web version's
/// UVs follow WebGL (v = 0 at the bottom), so they are sampled at `tv(uv)` = (u, 1 - v).
///
/// Cube maps: Metal's cube faces are laid out left-handed. The faces are drawn with ordinary cameras looking
/// down (-x, +x, +y, -y, +z, -z) and every lookup turns its direction's x over (`cubeDir`), which comes to the
/// same thing without mirroring any triangle.
enum Shaders {
    /// Each scene adds its own shaders (the dust, the smoke, the rain) in its own file.
    static var source: String { core + post + Shaders.noir + Shaders.pc }

    static let maxSpots = 6
    static let maxPoints = 4
    static let spotShadows = 4
    static let pointShadows = 3

    static let core = """
    #include <metal_stdlib>
    using namespace metal;

    /// Everything shared by every draw in a pass.
    struct PassU {
        float4x4 viewProj;
        float4x4 view;
        float4 camera;          // xyz = the eye (or the probe) in the world
        float4 misc;            // x = time, y = pass (0 main, 1 probe, 2 reflection cube)
    };

    struct SpotL {
        float4 position;        // xyz, w = distance (0: no cutoff)
        float4 direction;       // xyz from what it points at toward the lamp, w = decay
        float4 color;           // rgb x intensity, w = shadow slot or -1
        float4 cone;            // x = cos(angle), y = cos(angle (1 - penumbra)), z = shadow bias, w = normal bias
        float4x4 shadow;        // world to the shadow camera's clip space
    };

    struct PointL {
        float4 position;        // xyz, w = distance
        float4 color;           // rgb x intensity, w = shadow slot or -1
        float4 params;          // x = decay, y = shadow bias, z = normal bias, w = shadow camera near
        float4 params2;         // x = shadow camera far, y = map size
    };

    struct LightsU {
        SpotL spots[\(maxSpots)];
        PointL points[\(maxPoints)];
        float4 hemiSky;         // the hemisphere light's sky colour x intensity
        float4 hemiGround;
        float4 counts;          // x = spot lamps, y = point lamps
        float4 giMin;
        float4 giInvSize;
        float4 giCounts;
        float4 giParams;        // x = bias, y = giOn, z = the reflection cube's roughest mip, w = giEnvOn
        float4 giEnvPos;
        float4 giBoxMin;
        float4 giBoxMax;
    };

    /// Per-draw parameters of a material.
    struct DrawU {
        float4x4 model;
        float4 color;           // linear albedo; a = opacity
        float4 emissive;        // linear emissive colour x intensity
        float4 material;        // x = roughness, y = metalness, z = flags, w = alpha test
        float4 uv;              // xy = repeat, zw = offset
        float4 extra;           // xy = normal scale
    };

    constant int F_MAP = 1, F_SHADOW = 2, F_DOUBLE = 4, F_CLAMP = 8, F_UNLIT = 16, F_NORMALMAP = 32, F_ROUGHMAP = 64,
                 F_METALMAP = 128, F_EMISSIVEMAP = 256, F_NEAR = 512, F_GI = 1024, F_ALPHA = 2048, F_A2C = 4096;

    /// GLSL-style smoothstep that also works with e0 > e1.
    inline float sstep(float e0, float e1, float x) { float t = clamp((x - e0) / (e1 - e0), 0.0, 1.0); return t * t * (3.0 - 2.0 * t); }
    /// WebGL UV (v up) to Metal texture coordinates (row 0 at the top).
    inline float2 tv(float2 uv) { return float2(uv.x, 1.0 - uv.y); }
    /// A world direction as a cube-map lookup (see the note at the top).
    inline float3 cubeDir(float3 d) { return float3(-d.x, d.y, d.z); }
    inline float pow2(float x) { return x * x; }
    inline float pow4(float x) { float x2 = x * x; return x2 * x2; }

    // MARK: - MeshStandardMaterial's lighting (three.js r170, physically based)

    float3 brdfGGX(float3 l, float3 v, float3 n, float3 f0, float roughness) {
        float alpha = roughness * roughness;
        float3 h = normalize(l + v);
        float dotNL = saturate(dot(n, l)), dotNV = saturate(dot(n, v));
        float dotNH = saturate(dot(n, h)), dotVH = saturate(dot(v, h));
        float fresnel = exp2((-5.55473 * dotVH - 6.98316) * dotVH);
        float3 Fr = f0 * (1.0 - fresnel) + fresnel;
        float a2 = alpha * alpha;
        float gv = dotNL * sqrt(a2 + (1.0 - a2) * dotNV * dotNV);
        float gl = dotNV * sqrt(a2 + (1.0 - a2) * dotNL * dotNL);
        float V = 0.5 / max(gv + gl, 1e-6);
        float denom = dotNH * dotNH * (a2 - 1.0) + 1.0;
        float D = M_1_PI_F * a2 / (denom * denom);
        return Fr * (V * D);
    }

    /// Roughness grows where the geometric normal changes fast across a pixel (three.js's geometryRoughness).
    inline float geometryRoughness(float3 n) {
        float3 dxy = max(abs(dfdx(n)), abs(dfdy(n)));
        return max(max(dxy.x, dxy.y), dxy.z);
    }

    /// three's getDistanceAttenuation. `nearClamp`: where the inverse-square law is stopped (three.js: 0.01,
    /// which is 10 cm; the table-top scenes: 0.00001, 3 mm).
    inline float distanceAttenuation(float d, float cutoff, float decay, float nearClamp) {
        float f = 1.0 / max(pow(d, decay), nearClamp);
        if (cutoff > 0.0) f *= pow2(saturate(1.0 - pow4(d / cutoff)));
        return f;
    }

    /// A spot lamp's shadow: three's PCF over 3 x 3 texels, each tap filtered by the hardware.
    float spotShadow(SpotL L, depth2d<float> map, sampler cmp, float3 world, float3 normal) {
        float4 c = L.shadow * float4(world + normal * L.cone.w, 1.0);
        float3 p = c.xyz / c.w;
        float2 uv = float2(p.x * 0.5 + 0.5, 0.5 - p.y * 0.5);
        float z = p.z + L.cone.z;
        if (c.w <= 0.0 || uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0 || z > 1.0) return 1.0;
        float2 texel = 1.0 / float2(map.get_width(), map.get_height());
        float lit = 0.0;
        for (int y = -1; y <= 1; y++) {
            for (int x = -1; x <= 1; x++) lit += map.sample_compare(cmp, uv + float2(x, y) * texel, z);
        }
        return lit / 9.0;
    }

    /// A point lamp's shadow from its depth cube: three's nine taps round the direction.
    float pointShadow(PointL L, depthcube<float> map, sampler cmp, float3 world, float3 normal) {
        float3 v = world + normal * L.params.z - L.position.xyz;
        float near = L.params.w, far = L.params2.x;
        float dist = length(v);
        if (dist - far > 0.0 || dist - near < 0.0) return 1.0;
        // three compares (distance - near) / (far - near) + bias; the cube here holds a perspective depth
        // along each face's axis, so the biased distance is turned into that.
        float biased = dist + L.params.y * (far - near);
        float3 bd = v / dist;
        float2 off = float2(-1.0, 1.0) / (L.params2.y * 2.0);
        float lit = 0.0;
        const float3 taps[9] = { float3(-1, -1, -1), float3(1, -1, -1), float3(-1, 1, -1), float3(1, 1, -1), float3(0, 0, 0),
                                 float3(-1, -1, 1), float3(1, -1, 1), float3(-1, 1, 1), float3(1, 1, 1) };
        for (int i = 0; i < 9; i++) {
            float3 d = normalize(bd + taps[i] * off.y);
            float3 a = abs(d);
            float zAxis = biased * max(a.x, max(a.y, a.z));
            float depth = far / (far - near) - far * near / ((far - near) * max(zAxis, 1e-6));
            lit += map.sample_compare(cmp, cubeDir(d), depth);
        }
        return lit / 9.0;
    }

    // MARK: - gi.js: bounced light from the irradiance volume, reflections from the corrected cube

    float3 giIrradiance(constant LightsU& G, texture3d<float> vol, sampler vs, float3 p, float3 n) {
        float3 q = clamp((p - G.giMin.xyz) * G.giInvSize.xyz, 0.0, 1.0);
        // Four blocks side by side along x, one per coefficient; keep each lookup inside its own block.
        float nx = G.giCounts.x;
        float x = clamp(q.x * nx, 0.5, nx - 0.5);
        float w = 1.0 / (4.0 * nx);
        float3 a = vol.sample(vs, float3(x * w, q.y, q.z)).rgb;
        float3 bx = vol.sample(vs, float3((x + nx) * w, q.y, q.z)).rgb;
        float3 by = vol.sample(vs, float3((x + 2.0 * nx) * w, q.y, q.z)).rgb;
        float3 bz = vol.sample(vs, float3((x + 3.0 * nx) * w, q.y, q.z)).rgb;
        // Order-1 harmonics can dip below zero behind a strong light; never let a surface be lit negatively, and
        // never let it fall to nothing while light is arriving at all.
        return max(a + bx * n.x + by * n.y + bz * n.z, a * 0.12);
    }

    float3 giReflection(constant LightsU& G, texturecube<float> env, sampler vs, float3 p, float3 r, float roughness) {
        // Follow the reflected ray to the wall of the box it hits, and look that point up from the cube's centre.
        float3 rr = r + float3(1e-5) * sign(r + float3(1e-6));
        float3 t = max((G.giBoxMax.xyz - p) / rr, (G.giBoxMin.xyz - p) / rr);
        float3 hit = p + rr * min(min(t.x, t.y), t.z);
        return env.sample(vs, cubeDir(hit - G.giEnvPos.xyz), level(G.giParams.z * sqrt(saturate(roughness)))).rgb;
    }

    /// three's DFGApprox (the environment BRDF, fitted).
    inline float2 dfgApprox(float dotNV, float roughness) {
        const float4 c0 = float4(-1.0, -0.0275, -0.572, 0.022);
        const float4 c1 = float4(1.0, 0.0425, 1.04, -0.04);
        float4 r = roughness * c0 + c1;
        float a004 = min(r.x * r.x, exp2(-9.28 * dotNV)) * r.x + r.y;
        return float2(-1.04, 1.04) * a004 + r.zw;
    }

    // MARK: - Standard materials

    struct StdOut { float4 position [[position]]; float3 world; float3 normal; float2 uv; };

    /// A normal through `m`'s inverse transpose (its cofactor matrix, up to scale), so stretched and mirrored
    /// parts shade correctly.
    inline float3 transformNormal(float4x4 m, float3 n) {
        float3 c0 = m[0].xyz, c1 = m[1].xyz, c2 = m[2].xyz;
        float3 t = float3x3(cross(c1, c2), cross(c2, c0), cross(c0, c1)) * n;
        // A mirrored transform (a negative scale) turns the cofactors round; turn them back.
        if (dot(c0, cross(c1, c2)) < 0.0) t = -t;
        // A degenerate vertex has no normal; normalising zero gives NaN, and one NaN pixel is enough for the
        // bloom to blacken a square of the screen.
        return length_squared(t) > 1e-30 ? normalize(t) : float3(0.0, 1.0, 0.0);
    }

    StdOut stdOut(constant PassU& F, float4x4 model, float3 p, float3 n, float2 uv) {
        float4 w = model * float4(p, 1.0);
        StdOut o;
        o.world = w.xyz;
        o.normal = transformNormal(model, n);
        o.uv = uv;
        o.position = F.viewProj * w;
        return o;
    }

    /// `verts`: (position xyz, u), (normal xyz, v) per vertex.
    vertex StdOut stdVertex(uint vid [[vertex_id]], device const float4* verts [[buffer(0)]],
                            constant PassU& F [[buffer(1)]], constant DrawU& P [[buffer(2)]]) {
        float4 a = verts[vid * 2], b = verts[vid * 2 + 1];
        return stdOut(F, P.model, a.xyz, b.xyz, float2(a.w, b.w));
    }

    vertex StdOut stdInstancedVertex(uint vid [[vertex_id]], uint iid [[instance_id]], device const float4* verts [[buffer(0)]],
                                     constant PassU& F [[buffer(1)]], constant DrawU& P [[buffer(2)]],
                                     device const float4x4* inst [[buffer(3)]]) {
        float4 a = verts[vid * 2], b = verts[vid * 2 + 1];
        return stdOut(F, P.model * inst[iid], a.xyz, b.xyz, float2(a.w, b.w));
    }

    fragment float4 stdFragment(StdOut in [[stage_in]], bool front [[front_facing]], constant PassU& F [[buffer(0)]],
                                constant DrawU& P [[buffer(1)]], constant LightsU& G [[buffer(2)]],
                                texture2d<float> map [[texture(0)]], texture2d<float> normalMap [[texture(1)]],
                                texture2d<float> roughnessMap [[texture(2)]], texture2d<float> metalnessMap [[texture(3)]],
                                texture2d<float> emissiveMap [[texture(4)]],
                                array<depth2d<float>, \(spotShadows)> spotMaps [[texture(5)]],
                                array<depthcube<float>, \(pointShadows)> pointMaps [[texture(9)]],
                                texture3d<float> giVolume [[texture(12)]], texturecube<float> giEnv [[texture(13)]],
                                sampler rs [[sampler(0)]], sampler cs [[sampler(1)]], sampler cmp [[sampler(2)]], sampler vs [[sampler(3)]]) {
        int flags = int(P.material.z + 0.5);
        float2 uv = tv(in.uv * P.uv.xy + P.uv.zw);
        bool clampUV = (flags & F_CLAMP) != 0;
        float4 albedo = P.color;
        if (flags & F_MAP) albedo *= clampUV ? map.sample(cs, uv) : map.sample(rs, uv);
        if (flags & F_A2C) {
            // three's alphaToCoverage with an alpha test: a pixel-wide edge at the threshold.
            albedo.a = smoothstep(P.material.w, P.material.w + fwidth(albedo.a), albedo.a);
            if (albedo.a == 0.0) discard_fragment();
        } else if (P.material.w > 0.0 && albedo.a < P.material.w) {
            discard_fragment();
        }
        float alpha = (flags & (F_ALPHA | F_A2C)) ? albedo.a : 1.0;
        if (flags & F_UNLIT) return float4(albedo.rgb, alpha);

        float3 gn = length_squared(in.normal) > 1e-12 ? normalize(in.normal) : float3(0.0, 1.0, 0.0);
        float face = ((flags & F_DOUBLE) && !front) ? -1.0 : 1.0;
        gn *= face;
        float3 n = gn;
        if (flags & F_NORMALMAP) {
            // three's getTangentFrame: a tangent frame from the screen-space derivatives of position and uv.
            // (Metal's dfdy runs down the screen, GL's up: both are turned over.)
            float3 q0 = dfdx(in.world), q1 = -dfdy(in.world);
            float2 st0 = dfdx(in.uv), st1 = -dfdy(in.uv);
            float3 q1perp = cross(q1, gn), q0perp = cross(gn, q0);
            float3 T = q1perp * st0.x + q0perp * st1.x;
            float3 B = q1perp * st0.y + q0perp * st1.y;
            float det = max(dot(T, T), dot(B, B));
            float sc = det == 0.0 ? 0.0 : rsqrt(det);
            float3 mapN = (clampUV ? normalMap.sample(cs, uv) : normalMap.sample(rs, uv)).xyz * 2.0 - 1.0;
            mapN.xy *= P.extra.xy;
            float3 t = T * sc * mapN.x * face + B * sc * mapN.y * face + gn * mapN.z;
            n = length_squared(t) > 1e-12 ? normalize(t) : gn;
        }
        float roughness = P.material.x, metalness = P.material.y;
        if (flags & F_ROUGHMAP) roughness *= (clampUV ? roughnessMap.sample(cs, uv) : roughnessMap.sample(rs, uv)).g;
        if (flags & F_METALMAP) metalness *= (clampUV ? metalnessMap.sample(cs, uv) : metalnessMap.sample(rs, uv)).b;

        float3 v = normalize(F.camera.xyz - in.world);
        float3 diffuse = albedo.rgb * (1.0 - metalness);
        float3 f0 = mix(float3(0.04), albedo.rgb, metalness);
        float r = min(max(roughness, 0.0525) + geometryRoughness(gn), 1.0);
        float3 brdf = diffuse * M_1_PI_F;
        float nearClamp = (flags & F_NEAR) ? 0.00001 : 0.01;
        bool shadowed = (flags & F_SHADOW) != 0;
        float3 c = float3(0.0);

        int nSpot = int(G.counts.x), nPoint = int(G.counts.y);
        for (int i = 0; i < nSpot; i++) {
            SpotL L = G.spots[i];
            float3 lv = L.position.xyz - in.world;
            float dist = length(lv);
            float3 l = lv / max(dist, 1e-6);
            float spot = smoothstep(L.cone.x, L.cone.y, dot(l, L.direction.xyz));
            if (spot <= 0.0) continue;
            float3 lc = L.color.rgb * spot * distanceAttenuation(dist, L.position.w, L.direction.w, nearClamp);
            float ndl = saturate(dot(n, l));
            if (ndl <= 0.0 || dot(lc, lc) <= 0.0) continue;
            int slot = int(L.color.w);
            if (shadowed && slot >= 0) lc *= spotShadow(L, spotMaps[slot], cmp, in.world, gn);
            c += ndl * lc * (brdf + brdfGGX(l, v, n, f0, r));
        }
        for (int i = 0; i < nPoint; i++) {
            PointL L = G.points[i];
            float3 lv = L.position.xyz - in.world;
            float dist = length(lv);
            float3 l = lv / max(dist, 1e-6);
            float3 lc = L.color.rgb * distanceAttenuation(dist, L.position.w, L.params.x, nearClamp);
            float ndl = saturate(dot(n, l));
            if (ndl <= 0.0 || dot(lc, lc) <= 0.0) continue;
            int slot = int(L.color.w);
            if (shadowed && slot >= 0) lc *= pointShadow(L, pointMaps[slot], cmp, in.world, gn);
            c += ndl * lc * (brdf + brdfGGX(l, v, n, f0, r));
        }
        // The hemisphere light.
        c += mix(G.hemiGround.rgb, G.hemiSky.rgb, 0.5 * n.y + 0.5) * brdf;

        if (flags & F_GI) {
            // GI_APPLY, through three's RE_IndirectSpecular_Physical (its multiple-scattering split).
            float3 giE = giIrradiance(G, giVolume, vs, in.world + n * G.giParams.x, n) * G.giParams.y;
            float3 radiance = float3(0.0);
            if (G.giParams.w > 0.0) {
                float3 giR = reflect(-v, n);
                float3 giL = giReflection(G, giEnv, vs, in.world, giR, r);
                // What the volume says arrives here, against what the cube says is out there: a crevice sees less.
                float3 giFar = giEnv.sample(vs, cubeDir(n), level(G.giParams.z)).rgb * 3.14159265;
                float giSeen = saturate(dot(giE, float3(0.333)) / max(dot(giFar, float3(0.333)), 1e-4));
                radiance = giL * G.giParams.w * mix(1.0, sqrt(giSeen), G.giParams.y);
            }
            float2 fab = dfgApprox(saturate(dot(n, v)), r);
            float3 FssEss = f0 * fab.x + fab.y;
            float Ess = fab.x + fab.y, Ems = 1.0 - Ess;
            float3 Favg = f0 + (1.0 - f0) * 0.047619;
            float3 Fms = FssEss * Favg / (1.0 - Ems * Favg);
            float3 multi = Fms * Ems;
            float3 total = FssEss + multi;
            float3 cosIrr = giE * M_1_PI_F;
            c += radiance * FssEss + multi * cosIrr + diffuse * (1.0 - max(max(total.r, total.g), total.b)) * cosIrr;
        }

        float3 e = P.emissive.rgb;
        if (flags & F_EMISSIVEMAP) e *= (clampUV ? emissiveMap.sample(cs, uv) : emissiveMap.sample(rs, uv)).rgb;
        return float4(c + e, alpha);
    }

    // MARK: - Standard parts in the lamps' shadow passes

    struct ShadowOut { float4 position [[position]]; };

    /// In a shadow pass `F.viewProj` is the lamp's matrix.
    vertex ShadowOut stdShadowVertex(uint vid [[vertex_id]], device const float4* verts [[buffer(0)]],
                                     constant PassU& F [[buffer(1)]], constant DrawU& P [[buffer(2)]]) {
        ShadowOut o;
        o.position = F.viewProj * (P.model * float4(verts[vid * 2].xyz, 1.0));
        return o;
    }

    vertex ShadowOut stdInstancedShadowVertex(uint vid [[vertex_id]], uint iid [[instance_id]], device const float4* verts [[buffer(0)]],
                                              constant PassU& F [[buffer(1)]], constant DrawU& P [[buffer(2)]],
                                              device const float4x4* inst [[buffer(3)]]) {
        ShadowOut o;
        o.position = F.viewProj * (P.model * inst[iid] * float4(verts[vid * 2].xyz, 1.0));
        return o;
    }

    """

    static let post = """

    // MARK: - Full-screen passes

    struct PostOut { float4 position [[position]]; float2 uv; };

    vertex PostOut postVertex(uint vid [[vertex_id]]) {
        float2 p = float2(float((vid << 1) & 2), float(vid & 2));
        PostOut o;
        o.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
        o.uv = float2(p.x, 1.0 - p.y);
        return o;
    }

    // gi.js's SH_FRAG: one probe's cube map to four texels, the irradiance's constant term, then its x, y and z
    // gradients.
    //   E(n) = a + b . n,  a = (1/4) * integral of L,  b = (1/2) * integral of L * direction
    // (the order-0 and order-1 spherical harmonics of L, each scaled by the cosine lobe's own coefficient).
    fragment float4 giSHFragment(PostOut in [[stage_in]], texturecube<float> probe [[texture(0)]], sampler vs [[sampler(0)]],
                                 constant float4& P [[buffer(0)]]) {
        int k = int(P.x + 0.5);
        const int SAMPLES = 384;
        const float GOLDEN = 2.39996323;
        float3 sum = float3(0.0);
        for (int i = 0; i < SAMPLES; i++) {
            float z = 1.0 - (2.0 * float(i) + 1.0) / float(SAMPLES);
            float r = sqrt(max(0.0, 1.0 - z * z)), a = GOLDEN * float(i);
            float3 d = float3(r * cos(a), r * sin(a), z);
            // The probe is read at mip 2 (8 x 8 a face): no small bright LED falls between samples.
            float3 L = min(probe.sample(vs, cubeDir(d), level(2.0)).rgb, float3(64.0));
            if (any(!isfinite(L))) L = float3(0.0);
            sum += L * (k == 0 ? 0.25 : 0.5 * d[k - 1]);
        }
        return float4(sum * (12.566370614 / float(SAMPLES)), 1.0);
    }

    struct PostU {
        float4x4 proj;
        float4x4 projInv;
        float4 size;        // xy = this pass's size in pixels, zw = the depth texture's
        float4 ao;          // x = radius, y = distance exponent, z = thickness, w = scale
        float4 pd;          // x = luma phi, y = depth phi, z = normal phi, w = radius
        float4 look;        // x = AO intensity (0: none), y = vignette, z = exposure, w = 1 to paint NaN magenta
    };

    inline float3 viewAt(constant PostU& U, float2 uv, float d) {
        float4 v = U.projInv * float4(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, d, 1.0);
        return v.xyz / v.w;
    }

    // post.js's NORMAL_FRAG: view-space normals from the resolved depth, once per pixel, picking the smoother
    // side of each neighbour pair so edges do not smear.
    fragment float4 normalFragment(PostOut in [[stage_in]], depth2d<float> tDepth [[texture(0)]], constant PostU& U [[buffer(0)]]) {
        int2 size = int2(tDepth.get_width(), tDepth.get_height());
        int2 p = int2(in.position.xy);
        float2 px = 1.0 / float2(size);
        #define FETCH(o) tDepth.read(uint2(clamp(p + o, int2(0), size - 1)))
        float c0 = FETCH(int2(0, 0));
        if (c0 >= 1.0) return float4(0.5, 0.5, 1.0, 1.0);
        float l2 = FETCH(int2(-2, 0)), l1 = FETCH(int2(-1, 0)), r1 = FETCH(int2(1, 0)), r2 = FETCH(int2(2, 0));
        // "b" is below on the screen and "t" above, as in the web version (whose rows run upward).
        float b2 = FETCH(int2(0, 2)), b1 = FETCH(int2(0, 1)), t1 = FETCH(int2(0, -1)), t2 = FETCH(int2(0, -2));
        #undef FETCH
        float3 ce = viewAt(U, in.uv, c0);
        float3 dx = abs(2.0 * l1 - l2 - c0) < abs(2.0 * r1 - r2 - c0) ? ce - viewAt(U, in.uv - float2(px.x, 0.0), l1) : viewAt(U, in.uv + float2(px.x, 0.0), r1) - ce;
        float3 dy = abs(2.0 * b1 - b2 - c0) < abs(2.0 * t1 - t2 - c0) ? ce - viewAt(U, in.uv + float2(0.0, px.y), b1) : viewAt(U, in.uv - float2(0.0, px.y), t1) - ce;
        float3 n = cross(dx, dy);
        float l = length(n);
        n = l > 1e-14 ? n / l : float3(0.0, 0.0, 1.0); // a degenerate cross product would be NaN
        return float4(n * 0.5 + 0.5, 1.0);
    }

    // three.js's GTAOShader (ground-truth ambient occlusion), 8 samples: 3 slices of 3 steps each way.
    fragment float4 gtaoFragment(PostOut in [[stage_in]], depth2d<float> tDepth [[texture(0)]], texture2d<float> tNormal [[texture(1)]],
                                 texture2d<float> tNoise [[texture(2)]], sampler ns [[sampler(0)]], sampler cs [[sampler(1)]],
                                 constant PostU& U [[buffer(0)]]) {
        float depth = tDepth.sample(cs, in.uv);
        if (depth >= 1.0) return float4(1.0);
        float3 viewPos = viewAt(U, in.uv, depth);
        float3 viewNormal = tNormal.sample(cs, in.uv).xyz * 2.0 - 1.0;
        float radius = U.ao.x, thickness = U.ao.z;
        float2 noiseUv = in.uv * U.size.xy / float2(tNoise.get_width(), tNoise.get_height());
        float4 noiseTexel = tNoise.sample(ns, noiseUv);
        float3 randomVec = noiseTexel.xyz * 2.0 - 1.0;
        float3 tangent = normalize(float3(randomVec.xy, 0.0));
        float3 bitangent = float3(-tangent.y, tangent.x, 0.0);
        float3x3 kernelMatrix = float3x3(tangent, bitangent, float3(0.0, 0.0, 1.0));
        const int DIRECTIONS = 3, STEPS = 3;
        float ao = 0.0;
        for (int i = 0; i < DIRECTIONS; i++) {
            float angle = float(i) / float(DIRECTIONS) * M_PI_F;
            float4 sampleDir = float4(cos(angle), sin(angle), 0.0, 0.5 + 0.5 * noiseTexel.w);
            sampleDir.xyz = normalize(kernelMatrix * sampleDir.xyz);
            float3 viewDir = normalize(-viewPos);
            float3 sliceBitangent = normalize(cross(sampleDir.xyz, viewDir));
            float3 sliceTangent = cross(sliceBitangent, viewDir);
            float3 normalInSlice = normalize(viewNormal - sliceBitangent * dot(viewNormal, sliceBitangent));
            float3 tangentToNormalInSlice = cross(normalInSlice, sliceBitangent);
            float2 cosHorizons = float2(dot(viewDir, tangentToNormalInSlice), dot(viewDir, -tangentToNormalInSlice));
            for (int j = 0; j < STEPS; j++) {
                float3 offset = sampleDir.xyz * radius * sampleDir.w * pow(float(j + 1) / float(STEPS), U.ao.y);
                for (int side = 0; side < 2; side++) {
                    float3 sp = viewPos + (side == 0 ? offset : -offset);
                    float4 clip = U.proj * float4(sp, 1.0);
                    float2 suv = float2(clip.x / clip.w * 0.5 + 0.5, 0.5 - clip.y / clip.w * 0.5);
                    float3 scenePos = viewAt(U, suv, tDepth.sample(cs, suv));
                    float3 delta = scenePos - viewPos;
                    if (abs(delta.z) < thickness) {
                        float cosH = dot(viewDir, normalize(delta));
                        float fall = mix(1.0, 2.0 / float(j + 2), 1.0); // distanceFallOff = 1
                        if (side == 0) cosHorizons.x += max(0.0, (cosH - cosHorizons.x) * fall);
                        else cosHorizons.y += max(0.0, (cosH - cosHorizons.y) * fall);
                    }
                }
            }
            cosHorizons = clamp(cosHorizons, -1.0, 1.0);
            float2 sinHorizons = sqrt(1.0 - cosHorizons * cosHorizons);
            float nx = dot(normalInSlice, sliceTangent);
            float ny = dot(normalInSlice, viewDir);
            float nxb = 0.5 * (acos(cosHorizons.y) - acos(cosHorizons.x) + sinHorizons.x * cosHorizons.x - sinHorizons.y * cosHorizons.y);
            float nyb = 0.5 * (2.0 - cosHorizons.x * cosHorizons.x - cosHorizons.y * cosHorizons.y);
            ao += nx * nxb + ny * nyb;
        }
        ao = clamp(ao / float(DIRECTIONS), 0.0, 1.0);
        ao = pow(ao, U.ao.w);
        if (!isfinite(ao)) ao = 1.0;
        return float4(float3(ao), 1.0);
    }

    // three.js's PoissonDenoiseShader, 8 samples on 2 rings: the occlusion smoothed along surfaces, not across edges.
    fragment float4 denoiseFragment(PostOut in [[stage_in]], texture2d<float> tDiffuse [[texture(0)]], depth2d<float> tDepth [[texture(1)]],
                                    texture2d<float> tNormal [[texture(2)]], texture2d<float> tNoise [[texture(3)]],
                                    sampler ns [[sampler(0)]], sampler cs [[sampler(1)]], constant PostU& U [[buffer(0)]]) {
        float depth = tDepth.sample(cs, in.uv);
        float3 viewNormal = tNormal.sample(cs, in.uv).xyz * 2.0 - 1.0;
        if (depth >= 1.0 || dot(viewNormal, viewNormal) == 0.0) return float4(1.0);
        float3 center = tDiffuse.sample(cs, in.uv).rgb;
        float3 viewPos = viewAt(U, in.uv, depth);
        float2 noiseUv = in.uv * U.size.xy / float2(tNoise.get_width(), tNoise.get_height());
        float4 noiseTexel = tNoise.sample(ns, noiseUv);
        float2 noiseVec = float2(sin(noiseTexel.x * 2.0 * M_PI_F), cos(noiseTexel.x * 2.0 * M_PI_F));
        // As three has it (columns (x, -y) and (x, y)).
        float2x2 rotation = float2x2(float2(noiseVec.x, -noiseVec.y), float2(noiseVec.x, noiseVec.y));
        float totalWeight = 1.0;
        float3 denoised = center;
        const int SAMPLES = 8;
        for (int i = 0; i < SAMPLES; i++) {
            // generateDenoiseSamples(8, 2 rings, radius exponent 2).
            float a = 2.0 * M_PI_F * 2.0 * float(i) / float(SAMPLES);
            float rr = pow(float(i) / float(SAMPLES - 1), 2.0);
            float2 offset = rotation * (float2(cos(a), sin(a)) * (1.0 + rr * (U.pd.w - 1.0)) / U.size.xy);
            float2 suv = in.uv + offset;
            float3 sampleColor = tDiffuse.sample(cs, suv).rgb;
            float3 sampleNormal = tNormal.sample(cs, suv).xyz * 2.0 - 1.0;
            float3 samplePos = viewAt(U, suv, tDepth.sample(cs, suv));
            float normalSimilarity = pow(max(dot(viewNormal, sampleNormal), 0.0), U.pd.z);
            float lumaDiff = abs(dot(float3(0.2125, 0.7154, 0.0721), sampleColor) - dot(float3(0.2125, 0.7154, 0.0721), center));
            float lumaSimilarity = max(1.0 - lumaDiff / U.pd.x, 0.0);
            float depthDiff = abs(dot(viewPos - samplePos, viewNormal));
            float depthSimilarity = max(1.0 - depthDiff / U.pd.y, 0.0);
            float w = lumaSimilarity * depthSimilarity * normalSimilarity;
            denoised += w * sampleColor;
            totalWeight += w;
        }
        if (totalWeight > 0.0) denoised /= totalWeight;
        return float4(denoised, 1.0);
    }

    // post.js's COMBINE_FRAG: beauty x AO. Every non-finite value is zeroed so one NaN pixel cannot spread
    // through the bloom (or, with `--show-nan`, is painted magenta further on).
    fragment float4 combineFragment(PostOut in [[stage_in]], texture2d<float> tColor [[texture(0)]], texture2d<float> tAO [[texture(1)]],
                                    sampler s [[sampler(0)]], constant PostU& U [[buffer(0)]]) {
        float3 c = tColor.sample(s, in.uv).rgb;
        if (any(!isfinite(c))) return U.look.w > 0.5 ? float4(1e4, 0.0, 1e4, 1.0) : float4(0.0, 0.0, 0.0, 1.0);
        if (U.look.x > 0.0) c *= mix(1.0, tAO.sample(s, in.uv).r, U.look.x);
        c *= 1.0 - U.look.y * smoothstep(0.3, 0.78, length(in.uv - 0.5)); // the corners fall away into the dark
        return float4(min(c, float3(64.0)), 1.0);
    }

    // three.js's UnrealBloomPass.

    /// Keep only what's brighter than the threshold.
    fragment float4 highPassFragment(PostOut in [[stage_in]], texture2d<float> src [[texture(0)]], sampler s [[sampler(0)]],
                                     constant float4& P [[buffer(0)]]) {
        float4 c = src.sample(s, in.uv);
        if (any(!isfinite(c))) return float4(0.0);
        float v = dot(c.rgb, float3(0.2126, 0.7152, 0.0722));
        float a = smoothstep(P.x, P.x + 0.01, v);
        return mix(float4(0.0), c, a);
    }

    /// One direction of a separable Gaussian. P: xy = direction x texel size, z = kernel radius.
    fragment float4 blurFragment(PostOut in [[stage_in]], texture2d<float> src [[texture(0)]], sampler s [[sampler(0)]],
                                 constant float4& P [[buffer(0)]], constant float* weights [[buffer(1)]]) {
        float weightSum = weights[0];
        float3 sum = src.sample(s, in.uv).rgb * weightSum;
        int radius = int(P.z);
        for (int i = 1; i < radius; i++) {
            float w = weights[i];
            float2 off = P.xy * float(i);
            sum += (src.sample(s, in.uv + off).rgb + src.sample(s, in.uv - off).rgb) * w;
            weightSum += 2.0 * w;
        }
        return float4(sum / weightSum, 1.0);
    }

    /// The five blurred levels, weighted.
    fragment float4 bloomCompositeFragment(PostOut in [[stage_in]], sampler s [[sampler(0)]],
                                           texture2d<float> b0 [[texture(0)]], texture2d<float> b1 [[texture(1)]],
                                           texture2d<float> b2 [[texture(2)]], texture2d<float> b3 [[texture(3)]],
                                           texture2d<float> b4 [[texture(4)]],
                                           constant float4& f0 [[buffer(0)]], constant float4& f1 [[buffer(1)]]) {
        float strength = f1.y;
        return strength * (f0.x * b0.sample(s, in.uv) + f0.y * b1.sample(s, in.uv) + f0.z * b2.sample(s, in.uv)
                         + f0.w * b3.sample(s, in.uv) + f1.x * b4.sample(s, in.uv));
    }

    float3 rrtAndOdtFit(float3 v) {
        float3 a = v * (v + 0.0245786) - 0.000090537;
        float3 b = v * (0.983729 * v + 0.4329510) + 0.238081;
        return a / b;
    }

    /// three.js's ACESFilmicToneMapping.
    float3 acesFilmic(float3 color) {
        const float3x3 inputMat = float3x3(float3(0.59719, 0.07600, 0.02840), float3(0.35458, 0.90834, 0.13383), float3(0.04823, 0.01566, 0.83777));
        const float3x3 outputMat = float3x3(float3(1.60475, -0.10208, -0.00327), float3(-0.53108, 1.10813, -0.07276), float3(-0.07367, -0.00605, 1.07602));
        color *= 1.0 / 0.6;
        color = inputMat * color;
        color = rrtAndOdtFit(color);
        color = outputMat * color;
        return saturate(color);
    }

    float3 linearToSRGB(float3 c) {
        return select(pow(c, float3(0.41666)) * 1.055 - 0.055, c * 12.92, c <= 0.0031308);
    }

    /// Scene + bloom, the exposure, ACES and sRGB, into the window (scaled up, if the governor has stepped down).
    fragment float4 outputFragment(PostOut in [[stage_in]], sampler s [[sampler(0)]],
                                   texture2d<float> scene [[texture(0)]], texture2d<float> bloom [[texture(1)]],
                                   constant PostU& U [[buffer(0)]]) {
        float3 c = scene.sample(s, in.uv).rgb;
        if (U.look.w > 0.5 && c.r > 5e3 && c.g == 0.0) return float4(1.0, 0.0, 1.0, 1.0);
        float4 b = bloom.sample(s, in.uv);
        c += b.rgb;
        c = max(c * U.look.z, 0.0);
        return float4(linearToSRGB(acesFilmic(c)), 1.0);
    }

    """
}
