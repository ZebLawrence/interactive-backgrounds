/// Metal shaders, compiled at launch (`GPU`). Ported from the web version's GLSL (shaders.js), plus the
/// parts of three.js the web version leans on: MeshStandardMaterial's lighting (hemisphere, ambient,
/// directional, spot and point lights with their shadow maps, GGX highlights, normal and ORM maps),
/// the atmosphere read that replaces three's fog, and the post chain (guard, bloom, ACES).
///
/// Each module keeps its own shader source in its own file as a `static let` in an extension of
/// `Shaders`; `source` strings them together after `core`, so everything can call the helpers here.
///
/// Conventions every shader in the app follows:
///
/// - `Frame` (the web version's shared uniforms `G`, plus the camera and the lights) is bound at
///   vertex buffer 1 and fragment buffer 0 by `DrawContext.bindCommon()`.
/// - Fragment textures 8...12 are the shared ones: 8 the sky table, 9 the transmittance table, 10 the
///   sun's shadow map, 11 the house lights' shadow maps (an array), 12 the land's mirror image.
///   13 and 14 are the land's baked height fields, near and far (also bound to the vertex stage), and
///   15 is her foam trail.
///   A module's own textures use 0...7 (and 16 up).
/// - Samplers: 0 repeat (mipmapped, anisotropic), 1 clamp (the same), 2 the shadow compare,
///   3 linear clamp without mipmaps (the tables).
/// - Texture orientation: images loaded from files or drawn on a `Canvas` have row 0 at the top,
///   while the web version's UVs follow WebGL (v = 0 at the bottom, three's flipY), so those are
///   sampled at `tv(uv)` = (u, 1 - v). Render targets and data textures written by our own passes
///   are sampled as the pass wrote them (see each module).
/// - Everything is linear radiance in three's physical light units; the output pass applies the
///   camera's exposure and ACES.
enum Shaders {
    static var source: String {
        core + sky + terrain + wake + ocean + glass + wildlife + extra
    }

    static let core = """
    #include <metal_stdlib>
    using namespace metal;

    #define DIR_LIGHTS 4
    #define SPOT_LIGHTS 6
    #define POINT_LIGHTS 4
    #define HOUSE_SHADOWS 8

    /// Everything shared by every draw in a pass (written by `FrameData`).
    struct Frame {
        float4x4 viewProj;      // in a shadow pass: the light's matrix
        float4x4 view;
        float4x4 proj;
        float4x4 invProj;
        float4x4 camWorld;      // the camera's world matrix (its rotation is the sky pass's uCamRot)
        float4x4 sunShadow;     // world to the sun's shadow clip space
        float4x4 houseShadow[HOUSE_SHADOWS];   // 0, 1 the window lights; 2...7 the lamps
        float4x4 reflectVP;     // uReflectVP: world to the land's mirror image
        float4 camera;          // xyz = camera position (render coordinates); w = exposure
        float4 clock;           // x = uTime (wraps hourly), y = uDayTime, z = uNight, w = 1 / exposure (emissive scale)
        float4 sunDir;          // uSunDir; w = 1 while the sun's shadow map is live
        float4 moonDir;         // uMoonDir
        float4 sunColor;        // uSunColor
        float4 moonColor;       // uMoonColor
        float4 keyDir;          // uKeyDir
        float4 keyColor;        // uKeyColor
        float4 skyLight;        // uSkyLight
        float4 seaBounce;       // uSeaBounce
        float4 haze;            // x = uHaze, y = uHazeFar, z = uRain, w = uSpray
        float4 weather;         // x = uSea, y = uWindSpeed, zw = uWind
        float4 cloud;           // uCloud: cover, base, thickness, darkness
        float4 origin;          // xy = uWorldOrigin, z = uCloudDrift, w = uReflectOn
        float4 boat;            // xyz = uBoatPos, w = uBoatYaw
        float4 wakeFrame;       // uWakeFrame
        float4 screen;          // xy = drawable size in pixels, z = pixel ratio, w = 1 with MSAA
        float4 hemiSky;         // sky.ambient + sky.fill on an upward face (colour x intensity)
        float4 hemiGround;      // the same on a downward face
        float4 fillSky;         // the wheelhouse's own hemisphere fill, from above
        float4 fillGround;      // and from below
        float4 dirDir[DIR_LIGHTS];      // toward each directional light: sun, moon, the two window lights
        float4 dirColor[DIR_LIGHTS];    // colour x intensity; w = shadow slot (-1 none, 0 the sun's map, 1 + n house slice n)
        float4 spotPos[SPOT_LIGHTS];    // xyz; w = distance (cutoff)
        float4 spotDir[SPOT_LIGHTS];    // from the lamp toward its target; w = decay
        float4 spotColor[SPOT_LIGHTS];  // colour x candela; w = house shadow slice, or -1
        float4 spotCone[SPOT_LIGHTS];   // x = cos(angle), y = cos(angle (1 - penumbra))
        float4 pointPos[POINT_LIGHTS];  // xyz; w = distance
        float4 pointColor[POINT_LIGHTS];// colour x candela; w = decay
        float4 shadowBias[HOUSE_SHADOWS + 1];   // 0 the sun, 1 + n house slice n: x = normal bias (m), y = depth bias
        float4 markLamps[4];    // uMarkLamps
        float4 markLampColor[4];// uMarkLampColor
        float4 landNear;        // uLandNearFrame: centre x, z, half extent, 1 / half
        float4 landFar;         // uLandFarFrame
        float4 wakeBoat;        // uWakeBoat: boat x, z, heading sin, heading cos
        float4 wakeDrive;       // xy = uWakeDrive: speed through the water (m/s), how hard she is driven 0..1
        float4 spare[4];        // for a module that needs a frame-wide number of its own
    };

    constant float QK = \(QK);
    /// Round an angular frequency to a whole number of cycles per hourly wrap.
    inline float q(float w) { return floor(w * QK + 0.5) / QK; }
    /// GLSL's smoothstep, which also works with e0 > e1.
    inline float sstep(float e0, float e1, float x) { float t = clamp((x - e0) / (e1 - e0), 0.0, 1.0); return t * t * (3.0 - 2.0 * t); }
    /// WebGL UV (v up) to Metal texture coordinates (row 0 at the top), for images and canvases.
    inline float2 tv(float2 uv) { return float2(uv.x, 1.0 - uv.y); }
    /// GLSL's mod (floored).
    inline float fmodGL(float x, float y) { return x - y * floor(x / y); }
    inline float2 fmodGL(float2 x, float y) { return x - y * floor(x / y); }
    inline float fwidthf(float x) { return abs(dfdx(x)) + abs(dfdy(x)); }
    /// GLSL's dFdy: Metal's window y runs down, WebGL's up.
    inline float dFdyGL(float x) { return -dfdy(x); }
    inline float2 dFdyGL(float2 x) { return -dfdy(x); }
    inline float3 dFdyGL(float3 x) { return -dfdy(x); }
    inline float3 safeNormalize(float3 v) { float l = length_squared(v); return l > 1e-20 ? v * rsqrt(l) : float3(0.0, 1.0, 0.0); }

    // MARK: - The atmosphere (shaders.js: ATMOS_COMMON, ATMOS_BAKE, ATMOS_READ)

    constant float R_GROUND = 6360000.0;
    constant float R_TOP = 6420000.0;
    constant float H_RAYLEIGH = 8000.0;
    constant float H_MIE = 1200.0;
    constant float3 BETA_R = float3(5.802e-6, 13.558e-6, 33.1e-6);
    constant float BETA_M_S = 3.996e-6;
    constant float BETA_M_E = 4.44e-6;
    constant float3 BETA_O = float3(0.650e-6, 1.881e-6, 0.085e-6);
    constant float MIE_G = 0.8;
    constant float LUT_MAX_ALT = 60000.0;

    /// Distance along a ray from 'o' (earth-centred) in direction 'd' to the sphere of radius 'r'; -1 if it misses.
    float atmosHit(float3 o, float3 d, float r) {
        float b = dot(o, d);
        float c = dot(o, o) - r * r;
        float disc = b * b - c;
        if (disc < 0.0) return -1.0;
        disc = sqrt(disc);
        float t0 = -b - disc, t1 = -b + disc;
        return t0 >= 0.0 ? t0 : t1;
    }

    /// Densities at altitude h: Rayleigh, Mie, ozone (a tent 25 km up, 30 km wide).
    float3 atmosDensity(float h) {
        return float3(exp(-h / H_RAYLEIGH), exp(-h / H_MIE), max(0.0, 1.0 - abs(h - 25000.0) / 15000.0));
    }

    float phaseRayleigh(float c) { return 0.05968310365 * (1.0 + c * c); } // 3/(16pi) (1+c^2)
    float phaseMie(float c) {
        float g = MIE_G, g2 = g * g;
        float d = 1.0 + g2 - 2.0 * g * c;
        return 0.1193662073 * (1.0 - g2) / ((2.0 + g2) * pow(max(d, 1e-4), 1.5)); // 3/(8pi) ...
    }

    /// The transmittance table's (u, v) for altitude h and cos(zenith) mu. The tables are render
    /// targets written with v = 0 at the web version's bottom row, which is row 0 here too (the bake
    /// passes compute their own uv from the fragment position the same way), so no flip.
    float2 transUv(float h, float mu) {
        return float2(0.5 + 0.5 * mu, sqrt(clamp(h / LUT_MAX_ALT, 0.0, 1.0)));
    }

    /// The sky table's (u, v) for a view direction and the sun's direction (y up, world axes).
    float2 skyUv(float3 dir, float3 sun) {
        float2 dh = dir.xz;
        float2 sh = sun.xz;
        float lh = length(dh), ls = length(sh);
        float cosAz = (lh > 1e-5 && ls > 1e-5) ? clamp(dot(dh, sh) / (lh * ls), -1.0, 1.0) : 1.0;
        float u = acos(cosAz) * 0.31830989; // /pi
        float v = sqrt(clamp((dir.y + 0.1) / 1.1, 0.0, 1.0));
        return float2(u, v);
    }

    /// The two tables and the sampler they are read with, passed to everything that reads the air.
    struct Atmos {
        texture2d<float> sky;
        texture2d<float> trans;
        sampler s;
    };

    /// Clear-sky radiance looking along 'dir' from sea level: the baked single scattering, plus the
    /// moon's own Rayleigh glow and an airglow floor so a moonless night is dark blue, never black.
    float3 skyRadiance(constant Frame& F, Atmos A, float3 dir) {
        float3 L = A.sky.sample(A.s, skyUv(dir, F.sunDir.xyz), level(0.0)).rgb;
        // The moon scatters the same way, 400,000 times fainter: one Rayleigh lobe is plenty.
        float cm = dot(dir, F.moonDir.xyz);
        float airMass = 1.0 / max(dir.y * 0.98 + 0.02, 0.02);
        L += F.moonColor.xyz * phaseRayleigh(cm) * (1.0 - exp(-airMass * 0.14)) * 9.0;
        // Airglow and starlight: the floor a moonless sky never goes below. The figure has to agree
        // with the one Sky adds to its irradiance (a radiance of about E/pi), or the camera's
        // adaptation, which can reach a thousand on a dark night, turns a "faint" glow into a white
        // screen. A few parts in a million of the daytime sky is what it really is.
        L += float3(0.0000030, 0.0000042, 0.0000060) * (1.0 - exp(-airMass * 0.1)) * 3.0;
        return L;
    }

    /// Sea-level transmittance toward 'dir' (the sun's or moon's colour at the boat).
    float3 skyTransmittance(Atmos A, float3 dir) {
        return A.trans.sample(A.s, transUv(0.0, dir.y), level(0.0)).rgb;
    }

    /// Aerial perspective: 'color' seen through 'dist' metres of air along 'dir'. The clear-air part is
    /// the sea-level extinction (no need for the altitude profile over a 30 km sight line at sea level);
    /// uHaze adds the sea haze and rain on top, and the in-scattered light is the sky in that very
    /// direction, which is why distant land goes exactly the colour of the sky behind it.
    float3 applyAerial(constant Frame& F, Atmos A, float3 color, float3 dir, float dist) {
        float3 beta = (BETA_R + float3(BETA_M_E)) * F.haze.x;
        // Haze is a surface layer: a sight line that climbs leaves it, so shorten the path with height.
        float climb = max(dir.y, 0.0);
        float path = dist / (1.0 + climb * dist / F.haze.y);
        float3 t = exp(-beta * path);
        float3 inscatter = skyRadiance(F, A, dir) * (1.0 - t);
        return color * t + inscatter;
    }

    // MARK: - Noise (shaders.js: NOISE_GLSL)

    float hash11(float p) { p = fract(p * 0.1031); p *= p + 33.33; p *= p + p; return fract(p); }
    float hash21(float2 p) { p = fract(p * float2(123.34, 456.21)); p += dot(p, p + 45.32); return fract(p.x * p.y); }
    float2 hash22(float2 p) { float3 q3 = fract(float3(p.xyx) * float3(0.1031, 0.1030, 0.0973)); q3 += dot(q3, q3.yzx + 33.33); return fract((q3.xx + q3.yz) * q3.zy); }
    float hash31(float3 p) { p = fract(p * 0.3183099 + 0.1); p *= 17.0; return fract(p.x * p.y * p.z * (p.x + p.y + p.z)); }

    float vnoise(float2 p) {
        float2 i = floor(p), f = fract(p);
        float2 u = f * f * (3.0 - 2.0 * f);
        return mix(mix(hash21(i), hash21(i + float2(1.0, 0.0)), u.x),
                   mix(hash21(i + float2(0.0, 1.0)), hash21(i + float2(1.0, 1.0)), u.x), u.y);
    }

    float vnoise3(float3 p) {
        float3 i = floor(p), f = fract(p);
        float3 u = f * f * (3.0 - 2.0 * f);
        float a = mix(mix(hash31(i + float3(0, 0, 0)), hash31(i + float3(1, 0, 0)), u.x),
                      mix(hash31(i + float3(0, 1, 0)), hash31(i + float3(1, 1, 0)), u.x), u.y);
        float b = mix(mix(hash31(i + float3(0, 0, 1)), hash31(i + float3(1, 0, 1)), u.x),
                      mix(hash31(i + float3(0, 1, 1)), hash31(i + float3(1, 1, 1)), u.x), u.y);
        return mix(a, b, u.z);
    }

    float fbm2d(float2 p, int octaves) {
        float v = 0.0, a = 0.5;
        for (int i = 0; i < 8; i++) {
            if (i >= octaves) break;
            v += a * vnoise(p);
            p = p * 2.03 + 11.7;
            a *= 0.5;
        }
        return v;
    }

    float fbm3d(float3 p, int octaves) {
        float v = 0.0, a = 0.5;
        for (int i = 0; i < 8; i++) {
            if (i >= octaves) break;
            v += a * vnoise3(p);
            p = p * 2.03 + 7.3;
            a *= 0.5;
        }
        return v;
    }

    /// Ridged noise: creases where the noise crosses its mean, which is what rock ridges look like.
    float ridged(float2 p) { float n = vnoise(p); n = 1.0 - abs(n * 2.0 - 1.0); return n * n; }

    // MARK: - Water BRDF helpers (shaders.js: BRDF_GLSL, VARIANCE_GLSL)

    float fresnelWater(float cosTheta) {
        float f = 0.0204; // (1.333-1)^2/(1.333+1)^2
        float m = clamp(1.0 - cosTheta, 0.0, 1.0);
        return f + (1.0 - f) * m * m * m * m * m;
    }

    /// GGX normal distribution for an anisotropic slope variance (sx, sy are RMS slopes).
    float ggxAniso(float3 h, float2 s) {
        float2 a = max(s, float2(1e-3));
        float hx = h.x / a.x, hz = h.z / a.y;
        float d = hx * hx + hz * hz + h.y * h.y;
        return 1.0 / (3.14159265 * a.x * a.y * d * d);
    }

    float smithG1(float ndv, float a) {
        float a2 = a * a;
        return 2.0 * ndv / max(ndv + sqrt(a2 + (1.0 - a2) * ndv * ndv), 1e-5);
    }

    /// RMS slope seen through a pixel: the surface's own slope variance plus what the footprint adds.
    float2 filteredSlope(float2 rms, float footprint, float cutoff) {
        float extra = clamp(footprint / max(cutoff, 1e-3), 0.0, 24.0);
        return sqrt(rms * rms + float2(0.0016) * extra);
    }

    // MARK: - Shadow maps

    /// The shadow of a light whose map is `map` (the sun: a 2D depth map), three's PCF over 3x3 texels:
    /// 1 in the light, 0 in shadow. `bias`: x = normal bias in metres, y = depth bias.
    float shadow2D(float4x4 m, depth2d<float> map, sampler cmp, float3 world, float3 normal, float4 bias) {
        float4 c = m * float4(world + normal * bias.x, 1.0);
        float3 p = c.xyz / c.w;
        float2 uv = float2(p.x * 0.5 + 0.5, 0.5 - p.y * 0.5);
        float z = p.z - bias.y;
        // Outside the shadow camera's box everything is lit.
        if (c.w <= 0.0 || uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0 || p.z > 1.0) return 1.0;
        float2 texel = 1.0 / float2(map.get_width(), map.get_height());
        float lit = 0.0;
        for (int y = -1; y <= 1; y++) {
            for (int x = -1; x <= 1; x++) lit += map.sample_compare(cmp, uv + float2(x, y) * texel, z);
        }
        return lit / 9.0;
    }

    /// The same for one of the house lights' maps (a slice of the array).
    float shadowSlice(float4x4 m, depth2d_array<float> maps, int slice, sampler cmp, float3 world, float3 normal, float4 bias) {
        float4 c = m * float4(world + normal * bias.x, 1.0);
        float3 p = c.xyz / c.w;
        float2 uv = float2(p.x * 0.5 + 0.5, 0.5 - p.y * 0.5);
        float z = p.z - bias.y;
        if (c.w <= 0.0 || uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0 || p.z > 1.0) return 1.0;
        float2 texel = 1.0 / float2(maps.get_width(), maps.get_height());
        float lit = 0.0;
        for (int y = -1; y <= 1; y++) {
            for (int x = -1; x <= 1; x++) lit += maps.sample_compare(cmp, uv + float2(x, y) * texel, slice, z);
        }
        return lit / 9.0;
    }

    /// The key light's shadow for the shaders that light themselves (shaders.js: SHADOW_GLSL): the
    /// sun's map, a 3x3 filter, no normal offset.
    float shadowAt(constant Frame& F, depth2d<float> map, sampler cmp, float3 world, float bias) {
        if (F.sunDir.w < 0.5) return 1.0;
        return shadow2D(F.sunShadow, map, cmp, world, float3(0.0), float4(0.0, bias, 0.0, 0.0));
    }

    // MARK: - MeshStandardMaterial's lighting (three.js r170, physically based, no environment)

    float3 brdfGGX(float3 l, float3 v, float3 n, float3 f0, float roughness) {
        float alpha = roughness * roughness;
        float3 h = safeNormalize(l + v);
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

    /// three's getDistanceAttenuation (physical): 1 / d^decay, windowed to nothing at `cutoff`.
    inline float distanceAttenuation(float dist, float cutoff, float decay) {
        float att = 1.0 / max(pow(dist, decay), 0.01);
        if (cutoff > 0.0) { float k = saturate(1.0 - pow(dist / cutoff, 4.0)); att *= k * k; }
        return att;
    }

    /// What a standard surface needs to be lit.
    struct Surface {
        float3 world;
        float3 n;           // shading normal (after the normal map)
        float3 gn;          // geometric normal (for the shadow offsets)
        float3 albedo;
        float roughness;
        float metalness;
        float ao;           // ambient occlusion on the indirect light
        bool shadows;       // receiveShadow
    };

    /// Every light in the scene on a surface, as three.js sums them: the sun (with its shadow), the
    /// moon, the two window lights and the lamps (each with a shadow map of its own), the screens'
    /// glows, and the hemisphere, ambient and wheelhouse fill. No emissive, no air.
    float3 standardLight(constant Frame& F, Surface S, depth2d<float> sunMap, depth2d_array<float> houseMaps, sampler cmp) {
        float3 v = safeNormalize(F.camera.xyz - S.world);
        float3 diffuse = S.albedo * (1.0 - S.metalness);
        float3 f0 = mix(float3(0.04), S.albedo, S.metalness);
        float r = min(max(S.roughness, 0.0525) + geometryRoughness(S.gn), 1.0);
        float3 brdf = diffuse * M_1_PI_F;
        float3 c = float3(0.0);
        for (int i = 0; i < DIR_LIGHTS; i++) {
            float3 col = F.dirColor[i].xyz;
            if (dot(col, col) < 1e-16) continue;
            float3 l = F.dirDir[i].xyz;
            float nl = saturate(dot(S.n, l));
            if (nl <= 0.0) continue;
            float lit = 1.0;
            int slot = int(F.dirColor[i].w);
            if (S.shadows && slot == 0) lit = shadow2D(F.sunShadow, sunMap, cmp, S.world, S.gn, F.shadowBias[0]);
            else if (S.shadows && slot > 0) lit = shadowSlice(F.houseShadow[slot - 1], houseMaps, slot - 1, cmp, S.world, S.gn, F.shadowBias[slot]);
            if (lit <= 0.0) continue;
            c += nl * col * lit * (brdf + brdfGGX(l, v, S.n, f0, r));
        }
        for (int i = 0; i < SPOT_LIGHTS; i++) {
            float3 col = F.spotColor[i].xyz;
            if (dot(col, col) < 1e-16) continue;
            float3 d = F.spotPos[i].xyz - S.world;
            float dist = length(d);
            float3 l = d / max(dist, 1e-5);
            float nl = saturate(dot(S.n, l));
            float angleCos = dot(l, -F.spotDir[i].xyz);
            float spot = smoothstep(F.spotCone[i].x, F.spotCone[i].y, angleCos);
            if (nl <= 0.0 || spot <= 0.0) continue;
            float att = spot * distanceAttenuation(dist, F.spotPos[i].w, F.spotDir[i].w);
            int slice = int(F.spotColor[i].w);
            if (S.shadows && slice >= 0 && att > 0.0) att *= shadowSlice(F.houseShadow[slice], houseMaps, slice, cmp, S.world, S.gn, F.shadowBias[slice + 1]);
            c += nl * col * att * (brdf + brdfGGX(l, v, S.n, f0, r));
        }
        for (int i = 0; i < POINT_LIGHTS; i++) {
            float3 col = F.pointColor[i].xyz;
            if (dot(col, col) < 1e-16) continue;
            float3 d = F.pointPos[i].xyz - S.world;
            float dist = length(d);
            float3 l = d / max(dist, 1e-5);
            float nl = saturate(dot(S.n, l));
            if (nl <= 0.0) continue;
            c += nl * col * distanceAttenuation(dist, F.pointPos[i].w, F.pointColor[i].w) * (brdf + brdfGGX(l, v, S.n, f0, r));
        }
        // The hemisphere lights and the ambient fill: indirect diffuse, which is all the ambient
        // occlusion map touches.
        float up = 0.5 * S.n.y + 0.5;
        // The wheelhouse's own fill (pilot.js: buildFill) is a hemisphere light too, but three takes a
        // hemisphere light's "above" from its world position, and that light sits in the house: on the
        // web its axis points from the render origin toward the boat, nearly level, on whatever bearing
        // she happens to lie, and jumps when the origin moves. What that gives the deckhead and the sole
        // is the even mix of its two colours (the web's neutral cream headliner), and the walls the same
        // on average; so the even mix is what every face gets here, steadily.
        float3 irradiance = mix(F.hemiGround.xyz, F.hemiSky.xyz, up) + 0.5 * (F.fillGround.xyz + F.fillSky.xyz);
        return c + irradiance * brdf * S.ao;
    }

    // MARK: - Standard parts

    struct StdParams {
        float4x4 model;
        float4 color;       // linear albedo (a tint when there is a map); a = opacity
        float4 emissive;    // linear emissive colour x intensity; w = alpha test (0 = none)
        float4 material;    // x = roughness, y = metalness, z = flags (StdFlags), w = desaturate
        float4 uv;          // xy = the maps' repeat, zw = offset
        float4 extra;       // x = normal scale, y = ao intensity, z = chrome tone (chrome parts), w = env lod
    };

    struct StdOut { float4 position [[position]]; float3 world; float3 normal; float2 uv; };

    /// A normal through `m`'s inverse transpose (its cofactor matrix, up to scale), so stretched
    /// parts shade correctly.
    inline float3 transformNormal(float4x4 m, float3 n) {
        float3 c0 = m[0].xyz, c1 = m[1].xyz, c2 = m[2].xyz;
        float3 t = float3x3(cross(c1, c2), cross(c2, c0), cross(c0, c1)) * n;
        // A degenerate vertex has no normal; normalising zero gives NaN, and one NaN pixel is enough
        // for the bloom to blacken a square of the screen.
        return length_squared(t) > 1e-30 ? normalize(t) : float3(0.0, 1.0, 0.0);
    }

    /// `verts`: (position xyz, u), (normal xyz, v) per vertex.
    vertex StdOut stdVertex(uint vid [[vertex_id]], device const float4* verts [[buffer(0)]],
                            constant Frame& F [[buffer(1)]], constant StdParams& P [[buffer(2)]]) {
        float4 a = verts[vid * 2], b = verts[vid * 2 + 1];
        float4 w = P.model * float4(a.xyz, 1.0);
        StdOut o;
        o.world = w.xyz;
        o.normal = transformNormal(P.model, b.xyz);
        o.uv = float2(a.w, b.w);
        o.position = F.viewProj * w;
        return o;
    }

    /// The tangent frame from screen-space derivatives, as three builds it when a mesh has no tangents.
    inline float3 perturbNormal(float3 world, float3 n, float2 uv, float3 mapN, float faceDirection) {
        float3 q0 = dfdx(world), q1 = dFdyGL(world);
        float2 st0 = dfdx(uv), st1 = dFdyGL(uv);
        float3 q1perp = cross(q1, n), q0perp = cross(n, q0);
        float3 T = q1perp * st0.x + q0perp * st1.x;
        float3 B = q1perp * st0.y + q0perp * st1.y;
        float det = max(dot(T, T), dot(B, B));
        float scale = det == 0.0 ? 0.0 : rsqrt(det);
        return safeNormalize(T * (scale * faceDirection * mapN.x) + B * (scale * faceDirection * mapN.y) + n * mapN.z);
    }

    // StdFlags
    #define STD_MAP 1
    #define STD_NORMAL_MAP 2
    #define STD_ORM_MAP 4
    #define STD_EMISSIVE_MAP 8
    #define STD_RECEIVE_SHADOW 16
    #define STD_DOUBLE_SIDED 32
    #define STD_UNLIT 64
    #define STD_NO_FOG 128
    #define STD_NO_FLIP 256
    #define STD_CLAMP 512

    fragment float4 stdFragment(StdOut in [[stage_in]], bool front [[front_facing]], constant Frame& F [[buffer(0)]],
                                constant StdParams& P [[buffer(1)]],
                                texture2d<float> map [[texture(0)]], texture2d<float> normalMap [[texture(1)]],
                                texture2d<float> ormMap [[texture(2)]], texture2d<float> emissiveMap [[texture(3)]],
                                texture2d<float> skyLut [[texture(8)]], texture2d<float> transLut [[texture(9)]],
                                depth2d<float> sunMap [[texture(10)]], depth2d_array<float> houseMaps [[texture(11)]],
                                sampler rs [[sampler(0)]], sampler cs [[sampler(1)]], sampler cmp [[sampler(2)]], sampler ls [[sampler(3)]]) {
        int flags = int(P.material.z + 0.5);
        float2 uvGL = in.uv * P.uv.xy + P.uv.zw;
        // Loaded images and canvases are flipped (three's flipY); a glTF's own textures are not.
        float2 uv = (flags & STD_NO_FLIP) ? uvGL : tv(uvGL);
        float4 albedo = P.color;
        if (flags & STD_MAP) {
            float4 t = (flags & STD_CLAMP) ? map.sample(cs, uv) : map.sample(rs, uv);
            // Takes the colour out of a scan before the tint goes on (materials.js: desaturateMap).
            t.rgb = mix(t.rgb, float3(dot(t.rgb, float3(0.2126, 0.7152, 0.0722))), P.material.w);
            albedo *= t;
        }
        if (P.emissive.w > 0.0 && albedo.a < P.emissive.w) discard_fragment();
        float3 c;
        if (flags & STD_UNLIT) {
            c = albedo.rgb;
        } else {
            float faceDirection = ((flags & STD_DOUBLE_SIDED) && !front) ? -1.0 : 1.0;
            float3 gn = safeNormalize(in.normal) * faceDirection;
            float3 n = gn;
            if (flags & STD_NORMAL_MAP) {
                float3 mapN = normalMap.sample(rs, uv).xyz * 2.0 - 1.0;
                mapN.xy *= P.extra.x;
                n = perturbNormal(in.world, gn, uvGL, mapN, faceDirection);
            }
            Surface S;
            S.world = in.world;
            S.n = n;
            S.gn = gn;
            S.albedo = albedo.rgb;
            S.roughness = P.material.x;
            S.metalness = P.material.y;
            S.ao = 1.0;
            if (flags & STD_ORM_MAP) {
                // Red is ambient occlusion, green roughness, blue metalness: one texture, three slots.
                float3 orm = ormMap.sample(rs, uv).rgb;
                S.ao = (orm.r - 1.0) * P.extra.y + 1.0;
                S.roughness *= orm.g;
                S.metalness *= orm.b;
            }
            S.shadows = (flags & STD_RECEIVE_SHADOW) != 0;
            c = standardLight(F, S, sunMap, houseMaps, cmp);
        }
        float3 e = P.emissive.rgb;
        if (flags & STD_EMISSIVE_MAP) e *= emissiveMap.sample(rs, uv).rgb;
        c += e;
        if (!(flags & STD_NO_FOG)) {
            Atmos A = { skyLut, transLut, ls };
            float3 d = in.world - F.camera.xyz;
            float dist = length(d);
            c = applyAerial(F, A, c, d / max(dist, 1e-5), dist);
        }
        return float4(c, albedo.a);
    }

    /// Polished stainless (panel.js: CHROME_FRAG): the room's cube map along the reflected ray, a
    /// little Fresnel, and the slightly warm, slightly dark tint that makes it read as stainless.
    /// `P.color.w` is 1 while the cube map can be read (not while a face of it is being drawn).
    fragment float4 chromeFragment(StdOut in [[stage_in]], constant Frame& F [[buffer(0)]], constant StdParams& P [[buffer(1)]],
                                   texturecube<float> env [[texture(0)]], sampler cs [[sampler(1)]]) {
        float3 N = safeNormalize(in.normal);
        float3 V = safeNormalize(F.camera.xyz - in.world);
        float3 R = reflect(-V, N);
        float ndv = max(dot(N, V), 0.0);
        // Stainless returns about sixty per cent at normal incidence and everything at grazing.
        float f = 0.60 + 0.40 * pow(1.0 - ndv, 5.0);
        // The web version reads its cube map with the bare reflected ray, and three's cube camera draws
        // each face (right-handed, into WebGL's bottom-up framebuffer) half a turn round from where a
        // bare read expects it: within a face, the two lesser components of the ray come back negated.
        // So its stainless shows the deckhead where a true mirror would show the sole, which is most of
        // why it reads as bright metal and not as brown wood. The map here is a true one; the read is
        // the web's.
        float3 a = abs(R);
        float3 major = a.x >= a.y && a.x >= a.z ? float3(R.x, 0.0, 0.0) : (a.y >= a.z ? float3(0.0, R.y, 0.0) : float3(0.0, 0.0, R.z));
        float3 e = P.color.w > 0.5 ? env.sample(cs, 2.0 * major - R, level(P.extra.w)).rgb : float3(0.0);
        return float4(e * P.color.rgb * f, 1.0);
    }

    // MARK: - Standard parts in the shadow passes

    struct ShadowOut { float4 position [[position]]; float2 uv; };

    /// In a shadow pass `F.viewProj` is the light's matrix (the pass writes its own `Frame`).
    vertex ShadowOut stdShadowVertex(uint vid [[vertex_id]], device const float4* verts [[buffer(0)]],
                                     constant Frame& F [[buffer(1)]], constant StdParams& P [[buffer(2)]]) {
        ShadowOut o;
        o.position = F.viewProj * (P.model * float4(verts[vid * 2].xyz, 1.0));
        o.uv = float2(verts[vid * 2].w, verts[vid * 2 + 1].w);
        return o;
    }

    // MARK: - Post-processing: the guard, three.js's UnrealBloomPass, then exposure, ACES and sRGB

    struct PostOut { float4 position [[position]]; float2 uv; };

    vertex PostOut postVertex(uint vid [[vertex_id]]) {
        float2 p = float2(float((vid << 1) & 2), float(vid & 2));
        PostOut o;
        o.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
        o.uv = float2(p.x, 1.0 - p.y);
        return o;
    }

    /// post.js's GuardShader: zero what is not finite, and ceiling the brightest channel (keeping the
    /// hue) at `P.x`, sixteen times the camera's white. `P.y` > 0 paints the invalid pixels magenta
    /// instead (`--show-nan`).
    fragment float4 guardFragment(PostOut in [[stage_in]], texture2d<float> src [[texture(0)]], sampler s [[sampler(0)]],
                                  constant float4& P [[buffer(0)]]) {
        float3 c = src.sample(s, in.uv).rgb;
        bool3 ok = abs(c) <= float3(3.0e38);
        if (P.y > 0.5 && !all(ok)) return float4(1.0e4, 0.0, 1.0e4, 1.0);
        c = float3(ok.x ? c.x : 0.0, ok.y ? c.y : 0.0, ok.z ? c.z : 0.0);
        float m = max(c.r, max(c.g, c.b));
        c *= m > P.x ? P.x / m : 1.0;
        return float4(max(c, float3(0.0)), 1.0);
    }

    /// Keep only what's brighter than the threshold (three's LuminosityHighPassShader).
    fragment float4 highPassFragment(PostOut in [[stage_in]], texture2d<float> src [[texture(0)]], sampler s [[sampler(0)]],
                                     constant float4& P [[buffer(0)]]) {
        float4 c = src.sample(s, in.uv);
        float v = dot(c.rgb, float3(0.299, 0.587, 0.114));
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

    /// The five blurred levels, weighted. Alpha carries the summed weight, as in three.js, where
    /// the composite is then added to the scene with source-alpha blending.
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

    /// three.js's ACESFilmicToneMapping (the exposure is applied first, as three's does).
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

    /// Scene (already guarded) + bloom, then the camera's exposure, ACES and sRGB: three's OutputPass.
    /// P.x = exposure.
    fragment float4 outputFragment(PostOut in [[stage_in]], sampler s [[sampler(0)]],
                                   texture2d<float> scene [[texture(0)]], texture2d<float> bloom [[texture(1)]],
                                   constant float4& P [[buffer(0)]]) {
        float3 c = scene.sample(s, in.uv).rgb;
        float4 b = bloom.sample(s, in.uv);
        c += b.rgb * b.a;
        c = max(c, 0.0) * P.x;
        return float4(linearToSRGB(acesFilmic(c)), 1.0);
    }

    """
}
