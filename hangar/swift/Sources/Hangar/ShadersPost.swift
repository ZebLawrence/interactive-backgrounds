/// The post stack's shaders (post.js and the three.js passes it uses: GTAOPass with its Poisson denoiser,
/// UnrealBloomPass, OutputPass) and the room probes' filter (probes.js's PMREM).
///
///   scene ─► beauty (MSAA, depth resolved) ─► normals from depth ─► GTAO ─► denoise ─► haze + AO + NaN guard
///         ─► bloom ─► output (ACES, sRGB) ─► the window
///
/// The full-screen passes work in texture coordinates with y down (`PostOut.uv`); where three's shaders
/// reason in view space with y up, positions are rebuilt through the camera's own inverse projection, so
/// nothing depends on the convention.
extension Shaders {
    static let post = """

    struct PostOut { float4 position [[position]]; float2 uv; };

    vertex PostOut postVertex(uint vid [[vertex_id]]) {
        float2 p = float2(float((vid << 1) & 2), float(vid & 2));
        PostOut o;
        o.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
        o.uv = float2(p.x, 1.0 - p.y);
        return o;
    }

    /// What the depth-reading passes need (written by `PostUniforms`).
    struct PostParams {
        float4x4 proj;
        float4x4 projInv;
        float4x4 camWorld;      // view to world
        float4 camPos;
        float4 resolution;      // xy = pixels, zw = 1 / pixels
        float4 ao;              // x = radius (m), y = distance exponent, z = thickness, w = scale (the final power)
        float4 ao2;             // x = distance fall-off, y = intensity (in the haze pass), z = 1 if AO is on
        float4 denoise;         // x = luma phi, y = depth phi, z = normal phi, w = radius (px)
        float4 hazeRect;        // minX, minZ, 1/sizeX, 1/sizeZ
        float4 hazeColor;       // rgb; w = 1 if the haze map is set
        float4 haze;            // x = sigma (per m), y = reach (m)
    };

    /// View-space position (three's convention: x right, y up, looking down -z) of a pixel.
    inline float3 viewAt(constant PostParams& P, float2 uv, float depth) {
        float4 v = P.projInv * float4(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, depth, 1.0);
        return v.xyz / v.w;
    }

    inline float depthAt(depth2d<float> tDepth, int2 p) {
        int2 size = int2(tDepth.get_width(), tDepth.get_height());
        return tDepth.read(uint2(clamp(p, int2(0), size - 1)));
    }

    /// View-space normals from the resolved depth, once per pixel (the same estimate as GTAOShader's, which
    /// picks the smoother side of each neighbour pair so edges don't smear). Packed as three's packNormalToRGB.
    fragment float4 normalsFragment(PostOut in [[stage_in]], constant PostParams& P [[buffer(0)]], depth2d<float> tDepth [[texture(0)]]) {
        int2 p = int2(in.position.xy);
        float c0 = depthAt(tDepth, p);
        if (c0 >= 1.0) return float4(0.5, 0.5, 1.0, 1.0);
        // "t" is up the screen: one row less in Metal's texture.
        float l2 = depthAt(tDepth, p - int2(2, 0)), l1 = depthAt(tDepth, p - int2(1, 0));
        float r1 = depthAt(tDepth, p + int2(1, 0)), r2 = depthAt(tDepth, p + int2(2, 0));
        float b2 = depthAt(tDepth, p + int2(0, 2)), b1 = depthAt(tDepth, p + int2(0, 1));
        float t1 = depthAt(tDepth, p - int2(0, 1)), t2 = depthAt(tDepth, p - int2(0, 2));
        float2 px = P.resolution.zw;
        float3 ce = viewAt(P, in.uv, c0);
        float3 dx = abs(2.0 * l1 - l2 - c0) < abs(2.0 * r1 - r2 - c0) ? ce - viewAt(P, in.uv - float2(px.x, 0.0), l1) : viewAt(P, in.uv + float2(px.x, 0.0), r1) - ce;
        float3 dy = abs(2.0 * b1 - b2 - c0) < abs(2.0 * t1 - t2 - c0) ? ce - viewAt(P, in.uv + float2(0.0, px.y), b1) : viewAt(P, in.uv - float2(0.0, px.y), t1) - ce;
        float3 n = cross(dx, dy);
        float l = length(n);
        n = l > 1e-12 ? n / l : float3(0.0, 0.0, 1.0); // a degenerate cross product would be NaN (guidelines section 4)
        return float4(n * 0.5 + 0.5, 1.0);
    }

    /// The scene's depth where a view-space point projects, as a view-space position.
    inline float3 sceneViewAt(constant PostParams& P, depth2d<float> tDepth, sampler s, float3 viewPos) {
        float4 clip = P.proj * float4(viewPos, 1.0);
        float2 ndc = clip.xy / clip.w;
        float2 uv = float2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5);
        return viewAt(P, uv, tDepth.sample(s, uv, level(0.0)));
    }

    /// three's GTAOShader (ground-truth ambient occlusion: Jimenez et al. 2016), with 8 samples: 3 slice
    /// directions of 3 steps each way, turned per pixel by a 5x5 magic-square noise.
    fragment float4 gtaoFragment(PostOut in [[stage_in]], constant PostParams& P [[buffer(0)]], depth2d<float> tDepth [[texture(0)]],
                                 texture2d<float> tNormal [[texture(1)]], texture2d<float> tNoise [[texture(2)]],
                                 sampler s [[sampler(0)]], sampler rep [[sampler(1)]]) {
        float depth = tDepth.sample(s, in.uv, level(0.0));
        if (depth >= 1.0) return float4(1.0);
        float3 viewPos = viewAt(P, in.uv, depth);
        float3 viewNormal = tNormal.sample(s, in.uv, level(0.0)).xyz * 2.0 - 1.0;
        float radius = P.ao.x, thickness = P.ao.z, fallOff = P.ao2.x;
        float2 noiseUv = float2(in.uv.x, 1.0 - in.uv.y) * P.resolution.xy / float2(tNoise.get_width(), tNoise.get_height());
        float4 noiseTexel = tNoise.sample(rep, noiseUv, level(0.0));
        float3 randomVec = noiseTexel.xyz * 2.0 - 1.0;
        float3 tangent = normalize(float3(randomVec.xy, 0.0));
        float3 bitangent = float3(-tangent.y, tangent.x, 0.0);
        const int DIRECTIONS = 3, STEPS = 3;
        float ao = 0.0;
        float3 viewDir = normalize(-viewPos);
        for (int i = 0; i < DIRECTIONS; ++i) {
            float angle = float(i) / float(DIRECTIONS) * M_PI_F;
            float3 dir = normalize(tangent * cos(angle) + bitangent * sin(angle));
            float dirW = 0.5 + 0.5 * noiseTexel.w;
            float3 sliceBitangent = normalize(cross(dir, viewDir));
            float3 sliceTangent = cross(sliceBitangent, viewDir);
            float3 normalInSlice = safeNormalize(viewNormal - sliceBitangent * dot(viewNormal, sliceBitangent), viewDir);
            float3 tangentToNormalInSlice = cross(normalInSlice, sliceBitangent);
            float2 cosHorizons = float2(dot(viewDir, tangentToNormalInSlice), dot(viewDir, -tangentToNormalInSlice));
            for (int j = 0; j < STEPS; ++j) {
                float3 offset = dir * radius * dirW * pow(float(j + 1) / float(STEPS), P.ao.y);
                float3 viewDelta = sceneViewAt(P, tDepth, s, viewPos + offset) - viewPos;
                if (abs(viewDelta.z) < thickness) {
                    float c = dot(viewDir, safeNormalize(viewDelta, viewDir));
                    cosHorizons.x += max(0.0, (c - cosHorizons.x) * mix(1.0, 2.0 / float(j + 2), fallOff));
                }
                viewDelta = sceneViewAt(P, tDepth, s, viewPos - offset) - viewPos;
                if (abs(viewDelta.z) < thickness) {
                    float c = dot(viewDir, safeNormalize(viewDelta, viewDir));
                    cosHorizons.y += max(0.0, (c - cosHorizons.y) * mix(1.0, 2.0 / float(j + 2), fallOff));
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
        ao = pow(ao, P.ao.w);
        return float4(ao, ao, ao, 1.0);
    }

    /// three's PoissonDenoiseShader: 8 taps on a two-ring spiral turned per pixel, each weighted by how alike
    /// its AO, its depth along the normal and its normal are to the centre's.
    fragment float4 denoiseFragment(PostOut in [[stage_in]], constant PostParams& P [[buffer(0)]], depth2d<float> tDepth [[texture(0)]],
                                    texture2d<float> tNormal [[texture(1)]], texture2d<float> tNoise [[texture(2)]],
                                    texture2d<float> tDiffuse [[texture(3)]], constant float4* disk [[buffer(1)]],
                                    sampler s [[sampler(0)]], sampler rep [[sampler(1)]], sampler lin [[sampler(2)]]) {
        float depth = tDepth.sample(s, in.uv, level(0.0));
        float3 viewNormal = tNormal.sample(s, in.uv, level(0.0)).xyz * 2.0 - 1.0;
        float center = tDiffuse.sample(lin, in.uv, level(0.0)).r;
        if (depth >= 1.0 || dot(viewNormal, viewNormal) == 0.0) return float4(1.0);
        float3 viewPos = viewAt(P, in.uv, depth);
        float2 noiseUv = float2(in.uv.x, 1.0 - in.uv.y) * P.resolution.xy / float2(tNoise.get_width(), tNoise.get_height());
        float nz = tNoise.sample(rep, noiseUv, level(0.0)).r;
        float2 noiseVec = float2(sin(nz * 2.0 * M_PI_F), cos(nz * 2.0 * M_PI_F));
        // three's own matrix, as written there (columns (x, -y) and (x, y)).
        float2x2 rotation = float2x2(float2(noiseVec.x, -noiseVec.y), float2(noiseVec.x, noiseVec.y));
        float totalWeight = 1.0;
        float denoised = center;
        for (int i = 0; i < 8; i++) {
            float3 sd = disk[i].xyz;
            float2 offset = rotation * (sd.xy * (1.0 + sd.z * (P.denoise.w - 1.0)) * P.resolution.zw);
            float2 uv = in.uv + float2(offset.x, -offset.y);
            float sampleAo = tDiffuse.sample(lin, uv, level(0.0)).r;
            float3 sampleNormal = tNormal.sample(s, uv, level(0.0)).xyz * 2.0 - 1.0;
            float3 viewPosSample = viewAt(P, uv, tDepth.sample(s, uv, level(0.0)));
            float normalSimilarity = pow(max(dot(viewNormal, sampleNormal), 0.0), P.denoise.z);
            // The AO is grey, so its luminance is itself (x 0.2125 + 0.7154 + 0.0721 = 1).
            float lumaSimilarity = max(1.0 - abs(sampleAo - center) / P.denoise.x, 0.0);
            float depthSimilarity = max(1.0 - abs(dot(viewPos - viewPosSample, viewNormal)) / P.denoise.y, 0.0);
            float w = lumaSimilarity * depthSimilarity * normalSimilarity;
            denoised += w * sampleAo;
            totalWeight += w;
        }
        if (totalWeight > 0.0) denoised /= totalWeight;
        return float4(denoised, denoised, denoised, 1.0);
    }

    /// One full-screen pass: the beauty, darkened by AO, through the haze, with every non-finite value zeroed
    /// so a single NaN or Inf pixel can't spread through the bloom (guidelines section 4).
    fragment float4 hazeFragment(PostOut in [[stage_in]], constant PostParams& P [[buffer(0)]], depth2d<float> tDepth [[texture(0)]],
                                 texture2d<float> tColor [[texture(1)]], texture2d<float> tAO [[texture(2)]],
                                 texture2d<float> hazeMap [[texture(3)]], sampler s [[sampler(0)]]) {
        float3 c = tColor.sample(s, in.uv, level(0.0)).rgb;
        c = select(c, float3(0.0), !isfinite(c));
        c = clamp(c, 0.0, 32768.0);
        if (P.ao2.z > 0.5) {
            float ao = tAO.sample(s, in.uv, level(0.0)).r;
            ao = isfinite(ao) ? ao : 0.0;
            c *= mix(1.0, clamp(ao, 0.0, 1.0), P.ao2.y);
        }
        if (P.hazeColor.w > 0.5) {
            float d = tDepth.sample(s, in.uv, level(0.0));
            float3 v = viewAt(P, in.uv, d);
            float3 p = (P.camWorld * float4(v, 1.0)).xyz;
            float3 ray = p - P.camPos.xyz;
            float len = length(ray);
            if (len > 1e-4) {
                float3 dir = ray / len;
                float Lr = min(len, P.haze.y);
                // Interleaved gradient noise: each pixel starts its march at its own offset, so the steps don't band.
                float j = fract(52.9829189 * fract(dot(in.position.xy, float2(0.06711056, 0.00583715))));
                float acc = 0.0;
                const int HAZE_STEPS = 8;
                for (int i = 0; i < HAZE_STEPS; i++) {
                    float3 q = P.camPos.xyz + dir * ((float(i) + j) / float(HAZE_STEPS) * Lr);
                    float2 m = hazeMap.sample(s, (q.xz - P.hazeRect.xy) * P.hazeRect.zw, level(0.0)).rg;
                    // Thin near the floor, fuller up under the roof where the lamps catch it.
                    acc += m.r * mix(0.35, 1.0, smoothstep(1.0, 5.0, q.y - m.g));
                }
                float f = 1.0 - exp(-P.haze.x * acc * Lr / float(HAZE_STEPS));
                c = mix(c, P.hazeColor.rgb, clamp(f, 0.0, 1.0));
            }
        }
        return float4(c, 1.0);
    }

    /// Keep only what's brighter than the threshold (three's LuminosityHighPassShader).
    fragment float4 highPassFragment(PostOut in [[stage_in]], texture2d<float> src [[texture(0)]], sampler s [[sampler(0)]],
                                     constant float4& P [[buffer(0)]]) {
        float4 c = src.sample(s, in.uv);
        if (any(!isfinite(c))) return float4(0.0);
        float v = dot(c.rgb, float3(0.2126729, 0.7151522, 0.0721750));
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

    /// three.js's ACESFilmicToneMapping (exposure 1).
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

    /// Scene + bloom, then ACES and sRGB (three's OutputPass). `debug.x`: paint what is left of a NaN magenta;
    /// `debug.y` > 0: show a buffer instead (1 the AO, 2 the normals).
    fragment float4 outputFragment(PostOut in [[stage_in]], sampler s [[sampler(0)]],
                                   texture2d<float> scene [[texture(0)]], texture2d<float> bloom [[texture(1)]],
                                   texture2d<float> aux [[texture(2)]], constant float4& debug [[buffer(0)]]) {
        if (debug.y > 0.5) { float4 a = aux.sample(s, in.uv); return float4(debug.y > 1.5 ? a.rgb : a.rrr, 1.0); }
        float3 c = scene.sample(s, in.uv).rgb;
        if (any(!isfinite(c))) return debug.x > 0.5 ? float4(1.0, 0.0, 1.0, 1.0) : float4(0.0, 0.0, 0.0, 1.0);
        float4 b = bloom.sample(s, in.uv);
        c += b.rgb * b.a;
        c = max(c, 0.0);
        return float4(linearToSRGB(acesFilmic(c)), 1.0);
    }

    /// `--show-nan`: the beauty pass's non-finite pixels, before the haze pass zeroes them, in magenta.
    fragment float4 nanFragment(PostOut in [[stage_in]], sampler s [[sampler(0)]], texture2d<float> scene [[texture(0)]]) {
        float3 c = scene.sample(s, in.uv).rgb;
        return any(!isfinite(c)) ? float4(1.0, 0.0, 1.0, 1.0) : float4(0.0);
    }

    // MARK: - Room probes: the captured cube filtered for each roughness (probes.js's PMREMGenerator)

    /// The direction through a cube face's texel (Metal's and OpenGL's face layout: s right, t down).
    inline float3 cubeDirection(int face, float2 uv) {
        float s = uv.x * 2.0 - 1.0, t = uv.y * 2.0 - 1.0;
        switch (face) {
            case 0: return float3(1.0, -t, -s);
            case 1: return float3(-1.0, -t, s);
            case 2: return float3(s, 1.0, t);
            case 3: return float3(s, -1.0, -t);
            case 4: return float3(s, -t, 1.0);
            default: return float3(-s, -t, -1.0);
        }
    }

    inline float radicalInverse(uint bits) {
        bits = (bits << 16u) | (bits >> 16u);
        bits = ((bits & 0x55555555u) << 1u) | ((bits & 0xAAAAAAAAu) >> 1u);
        bits = ((bits & 0x33333333u) << 2u) | ((bits & 0xCCCCCCCCu) >> 2u);
        bits = ((bits & 0x0F0F0F0Fu) << 4u) | ((bits & 0xF0F0F0F0u) >> 4u);
        bits = ((bits & 0x00FF00FFu) << 8u) | ((bits & 0xFF00FF00u) >> 8u);
        return float(bits) * 2.3283064365386963e-10;
    }

    /// One face of one mip of a probe: the capture convolved with the GGX lobe of the level's roughness
    /// (importance sampled, each sample read from the capture's own mip that matches its solid angle, so
    /// a lamp does not turn into a spray of dots). P: x = face, y = roughness, z = capture face size.
    fragment float4 probeFilterFragment(PostOut in [[stage_in]], constant float4& P [[buffer(0)]],
                                        texturecube<float> capture [[texture(0)]], sampler cubeS [[sampler(0)]]) {
        float3 N = normalize(cubeDirection(int(P.x + 0.5), in.uv));
        float roughness = P.y;
        if (roughness < 0.01) {
            float3 c0 = capture.sample(cubeS, N, level(0.0)).rgb;
            return float4(select(c0, float3(0.0), !isfinite(c0)), 1.0);
        }
        float a = roughness * roughness;
        float3 up = abs(N.y) < 0.999 ? float3(0.0, 1.0, 0.0) : float3(1.0, 0.0, 0.0);
        float3 T = normalize(cross(up, N)), B = cross(N, T);
        const uint COUNT = 96u;
        float texelSolidAngle = 4.0 * M_PI_F / (6.0 * P.z * P.z);
        float3 sum = float3(0.0);
        float weight = 0.0;
        for (uint i = 0u; i < COUNT; i++) {
            float2 xi = float2((float(i) + 0.5) / float(COUNT), radicalInverse(i));
            float phi = 2.0 * M_PI_F * xi.x;
            float cosTheta = sqrt((1.0 - xi.y) / (1.0 + (a * a - 1.0) * xi.y));
            float sinTheta = sqrt(max(1.0 - cosTheta * cosTheta, 0.0));
            float3 H = T * (sinTheta * cos(phi)) + B * (sinTheta * sin(phi)) + N * cosTheta;
            float3 Lv = 2.0 * dot(N, H) * H - N;
            float NdotL = dot(N, Lv);
            if (NdotL <= 0.0) continue;
            float d = cosTheta * cosTheta * (a * a - 1.0) + 1.0;
            float D = a * a / (M_PI_F * d * d);
            float pdf = max(D / 4.0, 1e-5);
            float lod = max(0.5 * log2(1.0 / (float(COUNT) * pdf) / texelSolidAngle) + 1.0, 0.0);
            float3 c = capture.sample(cubeS, Lv, level(lod)).rgb;
            c = select(c, float3(0.0), !isfinite(c));
            sum += c * NdotL;
            weight += NdotL;
        }
        return float4(sum / max(weight, 1e-4), 1.0);
    }

    """
}
