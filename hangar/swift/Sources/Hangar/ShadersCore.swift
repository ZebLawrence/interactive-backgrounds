/// Metal shaders, compiled at launch (`GPU`). Ported from the web version's GLSL, plus the parts of
/// three.js r170 the web version leans on: MeshPhysicalMaterial's lighting (spot, point, rectangular area
/// and directional lights with their shadow maps, an environment map per room, ambient occlusion), the
/// web version's own patches to it (parallax-occlusion relief, the anti-tiling grime), and the
/// post-processing (ground-truth ambient occlusion, haze, bloom, tone mapping; `ShadersPost`).
///
/// Texture orientation: the scanned maps (transcoded from the web version's KTX2 files) keep their row
/// order, and three.js does not flip compressed textures, so they are sampled at the mesh's `uv` directly
/// (uv (0, 0) is the first row of data). Images drawn on a `Canvas` are uploaded with row 0 at the top,
/// while a three.js CanvasTexture is flipped (v = 0 at the bottom), so those are sampled at `tv(uv)` =
/// (u, 1 - v). Data textures are uploaded in the web version's row order and sampled at `uv`.
///
/// Screen-space derivatives: Metal's framebuffer has y down, WebGL's has y up, so `dfdy` has the opposite
/// sign. Where three.js builds a tangent frame from derivatives without dividing by the determinant
/// (normal mapping), the sign matters: `F.camera.w` carries it (+1, or -1 in a pass whose view mirrors the
/// world: a cube face, the slime's mirror).
enum Shaders {
    static var source: String { core + pbr + post + level + modules.joined() }

    static let core = """
    #include <metal_stdlib>
    using namespace metal;

    /// A pass's camera (written by `FrameUniforms`).
    struct Frame {
        float4x4 viewProj;
        float4x4 view;
        float4x4 proj;
        float4x4 invViewProj;
        float4 camera;          // xyz = camera position, w = handedness of the view (+1, or -1 if it mirrors)
        float4 misc;            // x = shader time (wraps hourly), y = pass (0 main, 1 probe, 2 mirror, 3 shadow), z = Emergency Power (0..1, eased), w = scene time (s, unwrapped low precision)
        float4 screen;          // xy = target size in pixels, z = pixels per unit of tan(angle) (height / 2 x proj[1][1]), w = 1 with MSAA
        float4 clip;            // a world-space clip plane (xyz normal, w offset): fragments behind it are discarded when w2 flag set (the mirror)
    };

    constant int RECT_SLOTS = 6;
    constant int SPOT_SLOTS = 10;      // 6 lamps, then 4 red emergency lamps
    constant int SPOT_SHADOWS = 4;
    constant int POINT_SLOTS = 4;      // 3 slime glows and the debug lamp

    /// Every live light (written by `LightUniforms`): the same for every pass of a frame.
    struct Lights {
        float4 ambient;                     // AmbientLight colour x intensity
        float4 sunDir;                      // toward the sun; w = 1 if it is on
        float4 sunColor;                    // colour x intensity
        float4x4 sunShadow;                 // world to the sun's shadow camera (clip space)
        float4 sunParams;                   // x = normal bias (m), y = depth bias, z = 1 if the map is live
        float4 rectColor[RECT_SLOTS];       // colour x luminance (nits)
        float4 rectPos[RECT_SLOTS];
        float4 rectHalfW[RECT_SLOTS];
        float4 rectHalfH[RECT_SLOTS];
        float4 spotPos[SPOT_SLOTS];         // xyz, w = range (m)
        float4 spotDir[SPOT_SLOTS];         // from the target toward the light; w = cos(cone)
        float4 spotColor[SPOT_SLOTS];       // colour x candela; w = cos(penumbra)
        float4 spotShadow[SPOT_SLOTS];      // x = slice of the shadow array (-1: none), y = depth bias, z = normal bias (m)
        float4x4 spotMatrix[SPOT_SHADOWS];
        float4 pointPos[POINT_SLOTS];       // xyz, w = range
        float4 pointColor[POINT_SLOTS];     // colour x candela; w = decay
        float4 pom;                         // x = fade near, y = fade far, z = relief on, w = grime amount
        float4 misc;                        // x = probe mip count - 1, y = 1 if probes exist
    };

    constant float QK = \(timeWrap / (2 * Double.pi));
    /// Round an angular frequency to a whole number of cycles per hourly wrap.
    inline float q(float w) { return floor(w * QK + 0.5) / QK; }
    /// GLSL-style smoothstep that also works with e0 > e1.
    inline float sstep(float e0, float e1, float x) { float t = clamp((x - e0) / (e1 - e0), 0.0, 1.0); return t * t * (3.0 - 2.0 * t); }
    /// WebGL UV (v up) to Metal texture coordinates (row 0 at the top), for canvas images.
    inline float2 tv(float2 uv) { return float2(uv.x, 1.0 - uv.y); }
    /// GLSL's mod (floored).
    inline float fmodGL(float x, float y) { return x - y * floor(x / y); }
    inline float2 fmodGL2(float2 x, float y) { return x - y * floor(x / y); }
    inline float fwidthf(float x) { return abs(dfdx(x)) + abs(dfdy(x)); }
    inline float2 fwidth2(float2 x) { return abs(dfdx(x)) + abs(dfdy(x)); }
    inline float pow2f(float x) { return x * x; }
    inline float max3(float3 v) { return max(max(v.x, v.y), v.z); }
    /// A normalised copy, or `fallback` for a (near) zero vector: normalising zero is NaN, and one NaN pixel
    /// is enough for the bloom to blacken a square of the screen.
    inline float3 safeNormalize(float3 v, float3 fallback) { float l2 = dot(v, v); return l2 > 1e-20 ? v * rsqrt(l2) : fallback; }

    // The web version's hashes and value noise.
    float hash21(float2 p) { p = fract(p * float2(123.34, 456.21)); p += dot(p, p + 45.32); return fract(p.x * p.y); }
    float hash11(float p) { p = fract(p * 0.1031); p *= p + 33.33; p *= p + p; return fract(p); }
    float vnoise(float2 p) {
        float2 i = floor(p), f = fract(p); float2 u = f * f * (3.0 - 2.0 * f);
        return mix(mix(hash21(i), hash21(i + float2(1.0, 0.0)), u.x), mix(hash21(i + float2(0.0, 1.0)), hash21(i + float2(1.0, 1.0)), u.x), u.y);
    }

    /// A world position from a pixel's uv (y down) and depth, through the inverse view-projection.
    inline float3 worldFromDepth(constant Frame& F, float2 uv, float depth) {
        float4 w = F.invViewProj * float4(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, depth, 1.0);
        return w.xyz / w.w;
    }

    // MARK: - Per-draw parameters and the standard vertex stage

    struct ItemParams {
        float4x4 model;
        float4 color;       // linear albedo; a = opacity
        float4 emissive;    // rgb; w = envMapIntensity
        float4 material;    // x = roughness, y = metalness, z = flags, w = relief depth (m)
        float4 uv;          // xy = repeat, zw = offset
        float4 extra;       // x = probe index (-1 none), y = normal scale, zw = the module's own
    };

    constant int F_MAP = 1, F_NORMAL = 2, F_ORM = 4, F_POM = 8, F_HOLES = 16, F_DOUBLE = 32, F_UNLIT = 64, F_NOSUN = 128,
                 F_SHADOW = 256, F_MACRO = 512, F_CLAMP = 1024, F_NOAO = 2048, F_NFLIP = 4096;

    struct ItemInstance { float4x4 model; float4 color; };

    struct PbrOut {
        float4 position [[position]];
        float3 world;
        float3 normal;
        float2 uv;          // the map coordinate (repeat and offset applied), three's vMapUv
        float2 uv0;         // the mesh's own
        float4 color;       // the instance's colour multiplier
    };

    /// A normal through `m`'s inverse transpose (its cofactor matrix, up to scale), so stretched
    /// parts shade correctly.
    inline float3 transformNormal(float4x4 m, float3 n) {
        float3 c0 = m[0].xyz, c1 = m[1].xyz, c2 = m[2].xyz;
        float3 t = float3x3(cross(c1, c2), cross(c2, c0), cross(c0, c1)) * n;
        return safeNormalize(t, float3(0.0, 1.0, 0.0));
    }

    PbrOut pbrOut(constant Frame& F, constant ItemParams& P, float4x4 model, float3 p, float3 n, float2 uv, float4 color) {
        float4 w = model * float4(p, 1.0);
        PbrOut o;
        o.world = w.xyz;
        o.normal = transformNormal(model, n);
        o.uv0 = uv;
        o.uv = uv * P.uv.xy + P.uv.zw;
        o.color = color;
        o.position = F.viewProj * w;
        return o;
    }

    /// `verts`: (position xyz, u), (normal xyz, v) per vertex.
    vertex PbrOut pbrVertex(uint vid [[vertex_id]], device const float4* verts [[buffer(0)]],
                            constant Frame& F [[buffer(1)]], constant ItemParams& P [[buffer(2)]]) {
        float4 a = verts[vid * 2], b = verts[vid * 2 + 1];
        return pbrOut(F, P, P.model, a.xyz, b.xyz, float2(a.w, b.w), float4(1.0));
    }

    vertex PbrOut pbrInstancedVertex(uint vid [[vertex_id]], uint iid [[instance_id]], device const float4* verts [[buffer(0)]],
                                     constant Frame& F [[buffer(1)]], constant ItemParams& P [[buffer(2)]],
                                     device const ItemInstance* inst [[buffer(3)]]) {
        float4 a = verts[vid * 2], b = verts[vid * 2 + 1];
        return pbrOut(F, P, P.model * inst[iid].model, a.xyz, b.xyz, float2(a.w, b.w), inst[iid].color);
    }

    struct ShadowOut { float4 position [[position]]; };

    /// In a shadow pass `F.viewProj` is the light's matrix (the pass writes its own `Frame`).
    vertex ShadowOut pbrShadowVertex(uint vid [[vertex_id]], device const float4* verts [[buffer(0)]],
                                     constant Frame& F [[buffer(1)]], constant ItemParams& P [[buffer(2)]]) {
        ShadowOut o;
        o.position = F.viewProj * (P.model * float4(verts[vid * 2].xyz, 1.0));
        return o;
    }

    vertex ShadowOut pbrInstancedShadowVertex(uint vid [[vertex_id]], uint iid [[instance_id]], device const float4* verts [[buffer(0)]],
                                              constant Frame& F [[buffer(1)]], constant ItemParams& P [[buffer(2)]],
                                              device const ItemInstance* inst [[buffer(3)]]) {
        ShadowOut o;
        o.position = F.viewProj * (P.model * inst[iid].model * float4(verts[vid * 2].xyz, 1.0));
        return o;
    }

    """

    static let pbr = """

    // MARK: - Shadow maps (three.js's PCFSoftShadowMap: a 3x3 block of taps, here each a hardware 2x2 comparison)

    // The textures and samplers every lit fragment function takes, and how to pass them on.
    #define LIGHT_TEX_DECL depth2d<float> sunMap [[texture(4)]], depth2d_array<float> spotMaps [[texture(5)]], \\
        texturecube_array<float> probes [[texture(6)]], texture2d<float> ltc1 [[texture(7)]], texture2d<float> ltc2 [[texture(8)]], \\
        sampler cmp [[sampler(2)]], sampler lin [[sampler(3)]], sampler cubeS [[sampler(4)]]
    #define LIGHT_TEX_PARAMS depth2d<float> sunMap, depth2d_array<float> spotMaps, texturecube_array<float> probes, \\
        texture2d<float> ltc1, texture2d<float> ltc2, sampler cmp, sampler lin, sampler cubeS
    #define LIGHT_TEX_ARGS sunMap, spotMaps, probes, ltc1, ltc2, cmp, lin, cubeS

    /// GL's and Metal's 0..1 depths of a perspective or orthographic projection are the same number, so
    /// three's biases apply unchanged: the receiver moves `normalBias` along its normal, and `bias` is added
    /// to its depth.
    float sunShadowAt(constant Lights& L, depth2d<float> map, sampler cmp, float3 world, float3 n) {
        if (L.sunParams.z < 0.5) return 1.0;
        float4 c = L.sunShadow * float4(world + n * L.sunParams.x, 1.0);
        float3 p = c.xyz / c.w;
        float2 uv = float2(p.x * 0.5 + 0.5, 0.5 - p.y * 0.5);
        float z = p.z + L.sunParams.y;
        if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0 || z > 1.0) return 1.0;
        float2 texel = 1.0 / float2(map.get_width(), map.get_height());
        float lit = 0.0;
        for (int y = -1; y <= 1; y++) {
            for (int x = -1; x <= 1; x++) lit += map.sample_compare(cmp, uv + float2(x, y) * texel, z);
        }
        return lit / 9.0;
    }

    float spotShadowAt(constant Lights& L, int i, depth2d_array<float> maps, sampler cmp, float3 world, float3 n) {
        int slice = int(L.spotShadow[i].x);
        if (slice < 0) return 1.0;
        float4 c = L.spotMatrix[slice] * float4(world + n * L.spotShadow[i].z, 1.0);
        if (c.w <= 0.0) return 1.0;
        float3 p = c.xyz / c.w;
        float2 uv = float2(p.x * 0.5 + 0.5, 0.5 - p.y * 0.5);
        float z = p.z + L.spotShadow[i].y;
        if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0 || z > 1.0) return 1.0;
        float2 texel = 1.0 / float2(maps.get_width(), maps.get_height());
        float lit = 0.0;
        for (int y = -1; y <= 1; y++) {
            for (int x = -1; x <= 1; x++) lit += maps.sample_compare(cmp, uv + float2(x, y) * texel, slice, z);
        }
        return lit / 9.0;
    }

    // MARK: - MeshPhysicalMaterial's lighting (three.js r170)

    /// What the lights fall on: three's `PhysicalMaterial` and geometry, in world space.
    struct Surface {
        float3 p;           // world position
        float3 n;           // shading normal
        float3 ng;          // geometric normal (for the shadow maps' normal offset)
        float3 v;           // toward the eye
        float3 diffuse;     // albedo x (1 - metalness)
        float3 f0;          // specular colour
        float roughness;    // clamped, with the geometric roughness added
        float ao;           // ambient occlusion (1 = none)
        float probe;        // the room probe's index, or -1
        float envIntensity;
        int flags;
    };

    inline float3 fSchlick(float3 f0, float dotVH) {
        float fresnel = exp2((-5.55473 * dotVH - 6.98316) * dotVH);
        return f0 * (1.0 - fresnel) + fresnel;
    }

    float3 brdfGGX(float3 l, float3 v, float3 n, float3 f0, float roughness) {
        float alpha = roughness * roughness;
        float3 h = safeNormalize(l + v, n);
        float dotNL = saturate(dot(n, l)), dotNV = saturate(dot(n, v));
        float dotNH = saturate(dot(n, h)), dotVH = saturate(dot(v, h));
        float3 Fr = fSchlick(f0, dotVH);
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

    /// three's getDistanceAttenuation.
    inline float distanceAttenuation(float dist, float cutoff, float decay) {
        float falloff = 1.0 / max(pow(dist, decay), 0.01);
        if (cutoff > 0.0) { float k = saturate(1.0 - pow2f(pow2f(dist / cutoff))); falloff *= k * k; }
        return falloff;
    }

    /// RE_Direct_Physical: one punctual light's diffuse and specular.
    inline float3 directLight(Surface s, float3 l, float3 radiance) {
        float dotNL = saturate(dot(s.n, l));
        return dotNL * radiance * (s.diffuse * M_1_PI_F + brdfGGX(l, s.v, s.n, s.f0, s.roughness));
    }

    // Rectangular area lights by linearly transformed cosines (three.js's LTC_* functions; Heitz et al. 2016).
    inline float2 ltcUv(float3 N, float3 V, float roughness) {
        const float LUT_SIZE = 64.0;
        const float LUT_SCALE = (LUT_SIZE - 1.0) / LUT_SIZE;
        const float LUT_BIAS = 0.5 / LUT_SIZE;
        float dotNV = saturate(dot(N, V));
        return float2(roughness, sqrt(1.0 - dotNV)) * LUT_SCALE + LUT_BIAS;
    }
    inline float ltcClippedSphereFormFactor(float3 f) { float l = length(f); return max((l * l + f.z) / (l + 1.0), 0.0); }
    inline float3 ltcEdgeVectorFormFactor(float3 v1, float3 v2) {
        float x = dot(v1, v2);
        float y = abs(x);
        float a = 0.8543985 + (0.4965155 + 0.0145206 * y) * y;
        float b = 3.4175940 + (4.1616724 + y) * y;
        float v = a / b;
        float theta_sintheta = (x > 0.0) ? v : 0.5 * rsqrt(max(1.0 - x * x, 1e-7)) - v;
        return cross(v1, v2) * theta_sintheta;
    }
    float ltcEvaluate(float3 N, float3 V, float3 P, float3x3 mInv, float3 r0, float3 r1, float3 r2, float3 r3) {
        float3 v1 = r1 - r0, v2 = r3 - r0;
        float3 lightNormal = cross(v1, v2);
        if (dot(lightNormal, P - r0) < 0.0) return 0.0;
        float3 T1 = safeNormalize(V - N * dot(V, N), float3(1.0, 0.0, 0.0));
        float3 T2 = -cross(N, T1);
        float3x3 m = mInv * transpose(float3x3(T1, T2, N));
        float3 c0 = normalize(m * (r0 - P)), c1 = normalize(m * (r1 - P)), c2 = normalize(m * (r2 - P)), c3 = normalize(m * (r3 - P));
        float3 f = ltcEdgeVectorFormFactor(c0, c1) + ltcEdgeVectorFormFactor(c1, c2) + ltcEdgeVectorFormFactor(c2, c3) + ltcEdgeVectorFormFactor(c3, c0);
        return ltcClippedSphereFormFactor(f);
    }

    // The environment (three's envmap_physical_pars_fragment and EnvironmentBRDF).
    inline float2 dfgApprox(float3 n, float3 v, float roughness) {
        float dotNV = saturate(dot(n, v));
        const float4 c0 = float4(-1.0, -0.0275, -0.572, 0.022);
        const float4 c1 = float4(1.0, 0.0425, 1.04, -0.04);
        float4 r = roughness * c0 + c1;
        float a004 = min(r.x * r.x, exp2(-9.28 * dotNV)) * r.x + r.y;
        return float2(-1.04, 1.04) * a004 + r.zw;
    }
    inline float specularOcclusion(float dotNV, float ao, float roughness) {
        return saturate(pow(dotNV + ao, exp2(-16.0 * roughness - 1.0)) - 1.0 + ao);
    }
    /// The room probe along `dir`, blurred for `roughness` (each mip of a probe is filtered for a roughness
    /// rising linearly with the level, as three's PMREM is by its own table).
    inline float3 probeSample(constant Lights& L, texturecube_array<float> probes, sampler cubeS, float probe, float3 dir, float roughness) {
        return probes.sample(cubeS, dir, uint(probe), level(roughness * L.misc.x)).rgb;
    }

    /// Every light on a surface, direct and indirect, as three's lights_fragment_begin / _maps / _end and
    /// aomap_fragment add them up. No emissive.
    float3 shadeSurface(Surface s, constant Lights& L, LIGHT_TEX_PARAMS) {
        float3 direct = float3(0.0);
        bool shadowed = (s.flags & F_SHADOW) != 0;

        // The lamps and the red emergency lamps (SpotLights, decay 2).
        for (int i = 0; i < SPOT_SLOTS; i++) {
            float3 color = L.spotColor[i].rgb;
            if (dot(color, color) < 1e-10) continue;
            float3 lv = L.spotPos[i].xyz - s.p;
            float dist = length(lv);
            if (dist > L.spotPos[i].w) continue;
            float3 l = lv / max(dist, 1e-5);
            float spot = smoothstep(L.spotDir[i].w, L.spotColor[i].w, dot(l, L.spotDir[i].xyz));
            if (spot <= 0.0) continue;
            float3 radiance = color * spot * distanceAttenuation(dist, L.spotPos[i].w, 2.0);
            if (shadowed && L.spotShadow[i].x >= 0.0 && dot(s.n, l) > 0.0) radiance *= spotShadowAt(L, i, spotMaps, cmp, s.p, s.ng);
            direct += directLight(s, l, radiance);
        }

        // The slime's glow and the debug lamp (PointLights).
        for (int i = 0; i < POINT_SLOTS; i++) {
            float3 color = L.pointColor[i].rgb;
            if (dot(color, color) < 1e-10) continue;
            float3 lv = L.pointPos[i].xyz - s.p;
            float dist = length(lv);
            if (L.pointPos[i].w > 0.0 && dist > L.pointPos[i].w) continue;
            direct += directLight(s, lv / max(dist, 1e-5), color * distanceAttenuation(dist, L.pointPos[i].w, L.pointColor[i].w));
        }

        // The sun (the only DirectionalLight), unless it can never reach this surface (Ruling R22).
        if (L.sunDir.w > 0.5 && !(s.flags & F_NOSUN)) {
            float3 l = L.sunDir.xyz;
            if (dot(s.n, l) > 0.0) {
                float lit = shadowed ? sunShadowAt(L, sunMap, cmp, s.p, s.ng) : 1.0;
                if (lit > 0.0) direct += directLight(s, l, L.sunColor.rgb * lit);
            }
        }

        // The fluorescent strips (RectAreaLights, unshadowed).
        float2 luv = ltcUv(s.n, s.v, s.roughness);
        float4 t1 = float4(0.0), t2 = float4(0.0);
        bool haveLtc = false;
        for (int i = 0; i < RECT_SLOTS; i++) {
            float3 color = L.rectColor[i].rgb;
            if (dot(color, color) < 1e-10) continue;
            if (!haveLtc) { t1 = ltc1.sample(lin, luv, level(0.0)); t2 = ltc2.sample(lin, luv, level(0.0)); haveLtc = true; }
            float3 pos = L.rectPos[i].xyz, hw = L.rectHalfW[i].xyz, hh = L.rectHalfH[i].xyz;
            float3 r0 = pos + hw - hh, r1 = pos - hw - hh, r2 = pos - hw + hh, r3 = pos + hw + hh;
            float3x3 mInv = float3x3(float3(t1.x, 0.0, t1.y), float3(0.0, 1.0, 0.0), float3(t1.z, 0.0, t1.w));
            float3 fresnel = s.f0 * t2.x + (float3(1.0) - s.f0) * t2.y;
            direct += color * fresnel * ltcEvaluate(s.n, s.v, s.p, mInv, r0, r1, r2, r3);
            direct += color * s.diffuse * ltcEvaluate(s.n, s.v, s.p, float3x3(1.0), r0, r1, r2, r3);
        }

        // Indirect: the ambient light, and the room probe as both irradiance and reflection.
        float3 indirectDiffuse = L.ambient.rgb * s.diffuse * M_1_PI_F;
        float3 indirectSpecular = float3(0.0);
        if (s.probe >= 0.0 && L.misc.y > 0.5) {
            // getIBLIrradiance: the probe at roughness 1 along the normal (x PI, divided out again below).
            float3 irradiance = probeSample(L, probes, cubeS, s.probe, s.n, 1.0) * s.envIntensity;
            // getIBLRadiance: the reflection vector leans toward the normal as the surface roughens.
            float3 r = reflect(-s.v, s.n);
            r = safeNormalize(mix(r, s.n, s.roughness * s.roughness), s.n);
            float3 radiance = probeSample(L, probes, cubeS, s.probe, r, s.roughness) * s.envIntensity;
            // computeMultiscattering (Fdez-Aguera 2019).
            float2 fab = dfgApprox(s.n, s.v, s.roughness);
            float3 FssEss = s.f0 * fab.x + fab.y;
            float Ess = fab.x + fab.y;
            float Ems = 1.0 - Ess;
            float3 Favg = s.f0 + (1.0 - s.f0) * 0.047619;
            float3 Fms = FssEss * Favg / (1.0 - Ems * Favg);
            float3 single = FssEss, multi = Fms * Ems;
            float3 total = single + multi;
            indirectSpecular = radiance * single + multi * irradiance;
            indirectDiffuse += s.diffuse * (1.0 - max3(total)) * irradiance;
        }
        indirectDiffuse *= s.ao;
        indirectSpecular *= specularOcclusion(saturate(dot(s.n, s.v)), s.ao, s.roughness);
        return direct + indirectDiffuse + indirectSpecular;
    }

    // MARK: - The scanned materials: parallax-occlusion relief and the anti-tiling grime (materials.js)

    struct Pom {
        float2 dx, dy;      // the map coordinate's screen derivatives, before displacement
        float3 q0, q1;      // the world position's
        float hit;          // depth (0 surface, 1 floor of the height field) where the view ray met the relief
        float steep;        // height change across the hit along the ray: large where the ray met a side wall
    };

    inline float pomDepthAt(texture2d<float> heightMap, sampler rs, float2 uv, Pom pom) {
        return 1.0 - heightMap.sample(rs, uv, gradient2d(pom.dx, pom.dy)).r;
    }

    /// Displace uv along the view ray. V is the unit vector from the surface to the eye, N the geometric
    /// normal. Returns uv unchanged when the effect is faded out or the frame is degenerate. The web version
    /// works in view space; world space gives the same tangents (the 2x2 inverse carries its own sign).
    float2 pomDisplace(texture2d<float> heightMap, sampler rs, constant Lights& L, float pomScale, float2 uv, float3 V, float3 N, float dist, thread Pom& pom) {
        float fade = L.pom.z * (1.0 - smoothstep(L.pom.x, L.pom.y, dist));
        pom.hit = 0.0;
        pom.steep = 0.0;
        if (fade <= 0.0 || pomScale <= 0.0) return uv;
        // Surface tangents in metres per uv unit, from the 2x2 inverse of the uv derivatives.
        float3 q0 = pom.q0, q1 = pom.q1;
        float det = pom.dx.x * pom.dy.y - pom.dy.x * pom.dx.y;
        if (abs(det) < 1e-12) return uv;
        float3 T = (q0 * pom.dy.y - q1 * pom.dx.y) / det;
        float3 B = (q1 * pom.dx.x - q0 * pom.dy.x) / det;
        float tt = dot(T, T), bb = dot(B, B);
        if (tt < 1e-12 || bb < 1e-12) return uv;
        float vz = dot(V, N);
        if (vz <= 0.0) return uv;
        // uv shift for a ray reaching full depth, in uv units (view ray component along T and B, over its depth).
        float2 vt = float2(dot(V, T) / tt, dot(V, B) / bb);
        float2 shift = -vt / max(vz, 0.08) * pomScale * fade;
        float layers = mix(32.0, 16.0, vz);
        float layerStep = 1.0 / layers;
        float2 dUv = shift * layerStep;
        float layer = 0.0;
        float2 cur = uv;
        float d = pomDepthAt(heightMap, rs, cur, pom);
        for (int i = 0; i < 32; i++) {
            if (float(i) >= layers || layer >= d) break;
            cur += dUv;
            layer += layerStep;
            d = pomDepthAt(heightMap, rs, cur, pom);
        }
        // Bisect between the last layer above the surface and the first below it.
        float2 lo = cur - dUv, hi = cur;
        float llo = layer - layerStep, lhi = layer;
        for (int i = 0; i < 5; i++) {
            float2 mid = 0.5 * (lo + hi);
            float lmid = 0.5 * (llo + lhi);
            if (lmid >= pomDepthAt(heightMap, rs, mid, pom)) { hi = mid; lhi = lmid; } else { lo = mid; llo = lmid; }
        }
        pom.hit = 0.5 * (llo + lhi) * fade;
        float2 hitUv = 0.5 * (lo + hi);
        // Side-wall test: the height either side of the hit, 1.5 texels along the ray direction.
        float sl = length(shift);
        if (sl > 1e-9) {
            float2 e = shift / sl * (1.5 / float(heightMap.get_width()));
            pom.steep = abs(pomDepthAt(heightMap, rs, hitUv + e, pom) - pomDepthAt(heightMap, rs, hitUv - e, pom)) * fade;
        }
        return hitUv;
    }

    /// Grime field at world position p with geometric world normal n: floors and ceilings use x/z, walls use
    /// (distance along the wall, height), so it runs on continuously across sectors in the same plane.
    float2 pomMacro(texture2d<float> macroMap, sampler rs, float3 p, float3 n) {
        float2 q = abs(n.y) > 0.5 ? p.xz : float2(dot(p.xz, normalize(float2(-n.z, n.x) + 1e-6)), p.y);
        float4 a = macroMap.sample(rs, q / 9.7);
        float4 b = macroMap.sample(rs, float2x2(float2(0.8, 0.6), float2(-0.6, 0.8)) * q / 3.3 + 0.37);
        return float2(0.62 * a.r + 0.38 * b.r, 0.5 * (a.g + b.g));
    }

    /// three's getTangentFrame + normal map: the shading normal from a tangent-space normal `mapN` (-1..1),
    /// with the tangents taken from the screen derivatives of the position and the map coordinate. `handed`
    /// is `F.camera.w` (see the note at the top about dfdy).
    inline float3 perturbNormal(float3 p, float3 N, float2 dUvX, float2 dUvY, float3 dPx, float3 dPy, float3 mapN, float handed) {
        float3 q0 = dPx, q1 = -dPy;
        float2 st0 = dUvX, st1 = -dUvY;
        float3 q1perp = cross(q1, N);
        float3 q0perp = cross(N, q0);
        float3 T = q1perp * st0.x + q0perp * st1.x;
        float3 B = q1perp * st0.y + q0perp * st1.y;
        float det = max(dot(T, T), dot(B, B));
        // three assumes a front face in a right-handed view and multiplies by faceDirection; the sign of the
        // frame's own determinant says the same and also covers the mirrored views (cube faces, the mirror).
        float sgn = dot(cross(q0, q1), N) < 0.0 ? -1.0 : 1.0;
        float scale = (det == 0.0) ? 0.0 : sgn * rsqrt(det);
        return safeNormalize(T * (mapN.x * scale) + B * (mapN.y * scale) + N * mapN.z, N);
    }

    /// The standard material: MeshPhysicalMaterial with the web version's patches (see `Material`).
    fragment float4 pbrFragment(PbrOut in [[stage_in]], bool front [[front_facing]], constant Frame& F [[buffer(0)]],
                                constant ItemParams& P [[buffer(1)]], constant Lights& L [[buffer(2)]],
                                texture2d<float> map [[texture(0)]], texture2d<float> normalMap [[texture(1)]],
                                texture2d<float> ormMap [[texture(2)]], texture2d<float> heightMap [[texture(3)]],
                                texture2d<float> macroMap [[texture(9)]], LIGHT_TEX_DECL,
                                sampler rs [[sampler(0)]], sampler cs [[sampler(1)]]) {
        int flags = int(P.material.z + 0.5);
        float4 diffuseColor = P.color * in.color;
        if (flags & F_UNLIT) {
            if (flags & F_MAP) diffuseColor *= (flags & F_CLAMP) ? map.sample(cs, in.uv) : map.sample(rs, in.uv);
            return float4(diffuseColor.rgb + P.emissive.rgb, diffuseColor.a);
        }

        // Screen derivatives first, before any branch, where they are defined.
        Pom pom;
        pom.dx = dfdx(in.uv);
        pom.dy = dfdy(in.uv);
        pom.q0 = dfdx(in.world);
        pom.q1 = dfdy(in.world);
        pom.hit = 0.0;
        pom.steep = 0.0;
        float3 toEye = F.camera.xyz - in.world;
        float dist = length(toEye);
        float3 V = toEye / max(dist, 1e-6);
        float3 ng = safeNormalize(in.normal, float3(0.0, 1.0, 0.0));
        // A mirrored view (cube faces, the slime's mirror) winds front faces the other way round.
        bool isFront = (F.camera.w > 0.0) ? front : !front;
        if ((flags & F_DOUBLE) && !isFront) ng = -ng;
        float geoRough = geometryRoughness(ng);

        float2 uv = in.uv;
        if (flags & F_POM) uv = pomDisplace(heightMap, rs, L, P.material.w, in.uv, V, ng, dist, pom);
        gradient2d grad = gradient2d(pom.dx, pom.dy);

        // map_fragment, read at the displaced coordinate with the un-displaced gradients.
        if (flags & F_MAP) diffuseColor *= (flags & F_CLAMP) ? map.sample(cs, uv, grad) : map.sample(rs, uv, grad);

        float pomSolid = 1.0, pomSide = 0.0;
        if (flags & F_HOLES) {
            // Grating: the colour alpha is the open area, drawn as a dark, rough, deep void.
            pomSolid = smoothstep(0.35, 0.65, diffuseColor.a);
            pomSide = smoothstep(0.02, 0.08, pom.steep);
            float4 pomMean = map.sample(rs, uv, level(6.0));
            float3 pomSideCol = pomMean.rgb / max(pomMean.a, 0.25) * 0.4;
            diffuseColor.rgb = mix(diffuseColor.rgb, pomSideCol, pomSide);
            pomSolid = max(pomSolid, pomSide);
            diffuseColor.rgb *= mix(0.025, 1.0, pomSolid);
            diffuseColor.a = 1.0;
        }
        float2 grime = float2(0.5);
        if (flags & F_MACRO) {
            // Anti-tiling, part 2: divide out the scan's own low frequencies, put back the same scan's taken at
            // 2.7x the scale, and add the world-space grime field. Only luminance changes, only low frequencies.
            grime = pomMacro(macroMap, rs, in.world, ng);
            float amount = L.pom.w;
            if (!(flags & F_HOLES) && (flags & F_MAP)) {
                float texels = float(map.get_width());
                float autoLod = log2(max(max(length(pom.dx), length(pom.dy)) * texels, 1e-6));
                float lodA = max(6.5, autoLod);
                float lodB = max(7.0, autoLod - 1.43);
                float3 lw = float3(0.2126, 0.7152, 0.0722);
                float lowHere = dot(map.sample(rs, uv, level(lodA)).rgb, lw);
                float lowElse = dot(map.sample(rs, uv * 0.37 + float2(0.21, 0.63), level(lodB)).rgb, lw);
                float detrend = clamp(lowElse / max(lowHere, 0.004), 0.45, 2.2);
                diffuseColor.rgb *= mix(1.0, detrend, 0.85 * amount);
            }
            diffuseColor.rgb *= mix(1.0, mix(0.8, 1.12, grime.x), amount);
        }

        // roughnessmap_fragment, metalnessmap_fragment, aomap_fragment.
        float roughnessFactor = P.material.x, metalnessFactor = P.material.y, ao = 1.0;
        if (flags & F_ORM) {
            float4 orm = ormMap.sample(rs, uv, grad);
            roughnessFactor *= orm.g;
            metalnessFactor *= orm.b;
            if (!(flags & F_NOAO)) ao = orm.r;
        }
        if (flags & F_HOLES) {
            roughnessFactor = mix(1.0, roughnessFactor, pomSolid);
            roughnessFactor = mix(roughnessFactor, 0.85, pomSide);
            metalnessFactor = mix(metalnessFactor * pomSolid, 0.6, pomSide);
            ao = mix(ao, 0.6, pomSide) * mix(0.05, 1.0, pomSolid);
        }
        if (flags & F_MACRO) roughnessFactor = clamp(roughnessFactor + (grime.y - 0.5) * 0.3 * L.pom.w, 0.04, 1.0);

        // normal_fragment_maps.
        float3 n = ng;
        if (flags & F_NORMAL) {
            float3 mapN = normalMap.sample(rs, uv, grad).xyz * 2.0 - 1.0;
            mapN.xy *= P.extra.y;
            if (flags & F_NFLIP) mapN.y = -mapN.y;
            n = perturbNormal(in.world, ng, pom.dx, pom.dy, pom.q0, pom.q1, mapN, F.camera.w);
            // Bar sides take the flat geometric normal: the stretched edge texels of the normal map would streak.
            if (flags & F_HOLES) n = safeNormalize(mix(n, ng, pomSide), ng);
        }

        Surface s;
        s.p = in.world;
        s.n = n;
        s.ng = ng;
        s.v = V;
        s.diffuse = diffuseColor.rgb * (1.0 - metalnessFactor);
        s.f0 = mix(float3(0.04), diffuseColor.rgb, metalnessFactor);
        s.roughness = min(max(roughnessFactor, 0.0525) + geoRough, 1.0);
        s.ao = ao;
        s.probe = P.extra.x;
        s.envIntensity = P.emissive.w;
        s.flags = flags;
        float3 c = shadeSurface(s, L, LIGHT_TEX_ARGS) + P.emissive.rgb;
        return float4(c, diffuseColor.a);
    }

    """
}
