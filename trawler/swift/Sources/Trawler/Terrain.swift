import Foundation
import Metal
import simd

// Trawler — The land: an archipelago of granite islands and the sounds between them, generated
// rather than modelled, and unbounded in every direction. (terrain.js)
//
// How it is put together, and why:
//
// The height is a function of position written once, in the shader. It is baked into two textures
// that follow the boat — a near field 4 km across at 4 m posts, and a far field 48 km across at
// 47 m — and the terrain, the water's depth, the trees and the navigation all read those. One source
// of truth, and no chance of the sea thinking there is water where the land says there is rock
// (which is exactly what a CPU mirror of the same function would eventually do).
//
// The shape: a domain-warped field decides where land is at all, ridged noise gives it mountains,
// and two narrow "cuts" carve the sounds. A sound is the zero set of a third field, widened a
// little: that is what produces long, branching, steep-sided channels rather than a scatter of
// round islands, and it is the closest thing to a glacier this can afford. Above the waterline the
// profile is steep — a fjord wall drops straight into deep water — and below it the ground falls
// away to about 200 m, with a shelf close in.
//
// The cover follows the land rather than being painted on it: bare rock on anything steep, scree
// under the cliffs, heather and moss on the gentle lower ground, and snow above a line that moves
// with the season and sits lower on the north face. Conifers stand on the lower slopes out to the
// treeline, thinning as they climb, thickest in the gullies.
//
// What differs from the web version, and why:
//
// - The scanned ground and the satellite tiles are local files, read when the land is built, so
//   there is no stand-in-then-swap: `setAsset` re-reads a slot from `Materials` and is called for
//   every slot once at start. The stand-in colours remain for a file that is missing.
// - The render origin: the web version never moves its bake frames when the scene shifts the
//   origin, which leaves them a step out until the next re-bake. `shiftOrigin` moves every
//   render-space thing held here (the three centres, the two frames, the camera the clipmap was
//   placed for), so nothing jumps and nothing is baked again for it. The clipmap's posts are also
//   snapped on a grid fixed in the world rather than in render coordinates, so the far rings (whose
//   posts are not a divisor of the origin's step) keep their posts through a shift, and the ground's
//   photographs and noise patterns are read at the world position (render position + origin) for
//   the same reason: in the web version the hills change colour when the origin steps. With the
//   origin at zero all of this is exactly the web version's numbers.

enum LAND {
    // The two baked fields: half-extent in metres and the texture size.
    enum near { static let half = 2048.0; static let size = 1024 }
    enum far { static let half = 24000.0; static let size = 1024 }
    enum nav { static let half = 16000.0; static let size = 256 }
    // How far the boat moves before each is re-baked.
    static let nearStep = 384.0
    static let farStep = 3000.0
    static let navStep = 2200.0
    // The clipmap the land is drawn on.
    static let grid = 192
    static let centreHalf = 256.0
    static let rings = 8
    // Where the water line sits in the height function's own units, and how high the land goes.
    static let treeline = 310.0
    static let snowline = 560.0
}

// =============================================================================================
// The shaders
// =============================================================================================

extension Shaders {
    static let terrain = """

    // MARK: - The land (terrain.js)
    //
    // The height function (LAND_GLSL). This is the only place the shape of the world is written down.

    /// fbm normalised to 0..1.
    float landFbm(float2 p, int octaves) {
        float v = 0.0, a = 0.5, n = 0.0;
        for (int i = 0; i < 7; i++) {
            if (i >= octaves) break;
            v += a * vnoise(p);
            n += a;
            p = p * 2.03 + 11.7;
            a *= 0.5;
        }
        return v / n;
    }

    /// Ridged noise: the creases are where mountain ridges go.
    float landRidge(float2 p, int octaves) {
        float v = 0.0, a = 0.5, n = 0.0;
        for (int i = 0; i < 7; i++) {
            if (i >= octaves) break;
            float r = 1.0 - abs(vnoise(p) * 2.0 - 1.0);
            v += a * r * r;
            n += a;
            p = p * 2.11 + 7.3;
            a *= 0.5;
        }
        return v / n;
    }

    /// How much land there is at a point, before the water line is subtracted. Around 0.52 is the
    /// shore; higher is hill, lower is sea.
    float landField(float2 p) {
        float2 q = p * 0.00017;                       // about 5.9 km to the unit
        float2 w = float2(landFbm(q * 0.5 + 3.1, 3), landFbm(q * 0.5 + 8.7, 3)) - 0.5;
        q += w * 1.3;                                 // the warp is what stops the islands looking round
        float broad = landFbm(q, 4);
        float ridges = landRidge(q * 2.1 + 11.0, 4);
        float f = broad * 0.62 + ridges * 0.38;
        // The sounds: narrow, deep cuts along the zero set of two more fields, one fine and one broad.
        // This is what makes long branching channels with steep sides instead of a scatter of islands.
        float c1 = landFbm(q * 1.45 + 23.0, 3);
        f -= (1.0 - smoothstep(0.0, 0.085, abs(c1 - 0.5))) * 0.46;
        float c2 = landFbm(q * 0.78 + 51.0, 3);
        f -= (1.0 - smoothstep(0.0, 0.055, abs(c2 - 0.5))) * 0.50;
        return f;
    }

    constant float LAND_SEA_FIELD = 0.52;

    /// The height of the land at a point in render coordinates (`origin` is uWorldOrigin), in metres
    /// above the waterline. Negative is sea bed.
    float landHeight(float2 world, float2 origin) {
        float2 p = world + origin;
        float f = landField(p);
        float d = f - LAND_SEA_FIELD;
        float height;
        if (d > 0.0) {
            // A fjord wall comes out of deep water steeply and then eases back into the hills behind it.
            // The exponent under one is what does that: the first fifty metres are nearly vertical.
            float t = d / (1.0 - LAND_SEA_FIELD);
            float h = pow(t, 0.72) * 1150.0;
            // Rock structure, fading in above the first few metres so the shore itself stays clean.
            h += (landRidge(p * 0.00115, 4) - 0.35) * 300.0 * smoothstep(2.0, 110.0, h);
            h += (landRidge(p * 0.0042, 3) - 0.4) * 70.0 * smoothstep(20.0, 160.0, h);
            h += (landFbm(p * 0.0075, 3) - 0.5) * 11.0;
            h += (landFbm(p * 0.034, 2) - 0.5) * 1.8;
            height = max(h, 0.15);
        } else {
            // Below the waterline: a shelf close in and then away to the deep. The exponent above one is
            // what gives the shelf: without it the bottom is at forty metres a few boat lengths off the
            // rock, there is nothing for a wave to feel, and the shore has no surf on it at all.
            float t = -d / LAND_SEA_FIELD;
            height = -(pow(t, 1.55) * 320.0 + 0.6) + (landFbm(p * 0.0032, 3) - 0.5) * 7.0;
        }
        return height;
    }

    struct LandBakeParams {
        float4 frame;       // uCentre x, z, uHalf, uSize
        float4 origin;      // xy = uWorldOrigin
    };

    /// Bakes height and the surface normal into one texture: R height, GB normal xz, A unused
    /// (BAKE_FRAG). The fragment position runs down the target from row 0, which is where the web
    /// version's v = 0 is stored too, so a read at the web's uv needs no flip.
    fragment float4 landBakeFragment(PostOut in [[stage_in]], constant LandBakeParams& P [[buffer(0)]]) {
        float uHalf = P.frame.z, uSize = P.frame.w;
        float2 uv = in.position.xy / uSize;
        float2 p = P.frame.xy + (uv * 2.0 - 1.0) * uHalf;
        float e = (2.0 * uHalf) / uSize;
        float h = landHeight(p, P.origin.xy);
        float hx = landHeight(p + float2(e, 0.0), P.origin.xy);
        float hz = landHeight(p + float2(0.0, e), P.origin.xy);
        // The normal of the heightfield, from the posts the map actually carries, so it never shows
        // detail the geometry does not have.
        float3 n = normalize(float3(-(hx - h) / e, 1.0, -(hz - h) / e));
        return float4(h, n.x, n.z, 1.0);
    }

    // Reading the baked fields (LAND_READ): shared by the terrain, the water and the trees.

    /// The baked land at a point (render coordinates): height in x, normal xz in yz. Near field
    /// where it reaches. `s` is a linear, clamped, non-mipmapped sampler (sampler 3).
    float3 landAt(constant Frame& F, texture2d<float> landNear, texture2d<float> landFar, sampler s, float2 world) {
        float2 dn = (world - F.landNear.xy) * F.landNear.w;
        float4 v = landFar.sample(s, (world - F.landFar.xy) * F.landFar.w * 0.5 + 0.5, level(0.0));
        float reach = max(abs(dn.x), abs(dn.y));
        float inside = step(reach, 0.985);
        if (inside > 0.5) {
            // Cross-fade at the edge of the near field so the join never shows as a step.
            float edge = smoothstep(0.90, 0.985, reach);
            v = mix(landNear.sample(s, dn * 0.5 + 0.5, level(0.0)), v, edge);
        }
        return v.xyz;
    }

    /// Just the height, which is all the water needs.
    float landHeightAt(constant Frame& F, texture2d<float> landNear, texture2d<float> landFar, sampler s, float2 world) {
        return landAt(F, landNear, landFar, s, world).x;
    }

    // The land's own shaders (TERRAIN_VERT, TERRAIN_FRAG).

    struct TerrainParams {
        float4 patch;       // xy = uPatchCentre, z = uPatchScale, w = uCell
        float4 camPos;      // xyz = uCamPos (the picture's camera, in every pass), w = uEarthR
        float4 season;      // x = uSnowline, y = uTreeline, z = uTreeDensity, w = uWet
        float4 tree;        // rgb = uTreeColor, w = uRockGain
        float4 grid;        // xy = the render origin's remainder on this level's coarse grid
    };

    struct TerrainOut {
        float4 position [[position]];
        float3 world;
        float3 normalW;
        float dist;
        float height;
    };

    /// `verts`: the grid's (x, z) over [-1, 1].
    vertex TerrainOut terrainVertex(uint vid [[vertex_id]], device const float2* verts [[buffer(0)]],
                                    constant Frame& F [[buffer(1)]], constant TerrainParams& P [[buffer(2)]],
                                    texture2d<float> landNear [[texture(13)]], texture2d<float> landFar [[texture(14)]],
                                    sampler ls [[sampler(3)]]) {
        float2 position = verts[vid];
        float uCell = P.patch.w;
        float2 p = P.patch.xy + position * P.patch.z;
        // Morph onto the next coarser grid at the outer edge, which closes the seam with the ring
        // outside it, exactly as the sea's clipmap does. (The grid is fixed in the world, so the
        // render origin's remainder goes in before the rounding and comes out after.)
        float edge = max(abs(position.x), abs(position.y));
        float morph = smoothstep(0.78, 0.97, edge);
        float2 coarse = floor((p + P.grid.xy) / (2.0 * uCell) + 0.5) * (2.0 * uCell) - P.grid.xy;
        p = mix(p, coarse, morph);

        float3 land = landAt(F, landNear, landFar, ls, p);
        TerrainOut o;
        o.height = land.x;
        o.normalW = normalize(float3(land.y, 1.0, land.z));
        // The land is carried down to eight metres under and no further. Flattening it there rather
        // than dropping the deep vertices to the sea bed matters: a triangle with one corner at the
        // shore and two at sixty metres down is a long thin sliver, and a sliver that crosses a clipmap
        // ring boundary shows through the water as a hard diagonal line. Flat is hidden; stretched is
        // not. The sea is opaque and drawn after, so none of this is ever seen.
        float y = max(land.x, -8.0);
        float3 world = float3(p.x, y, p.y);
        float horiz = length(world.xz - P.camPos.xz);
        world.y -= horiz * horiz / (2.0 * P.camPos.w);
        o.world = world;
        o.dist = length(world - P.camPos.xyz);
        o.position = F.viewProj * float4(world, 1.0);
        return o;
    }

    /// Triplanar sample: a cliff has no sensible flat UV, so it is blended from three projections.
    float3 terrainTriplanar(texture2d<float> tex, sampler s, float3 p, float3 n, float scale) {
        float3 w = pow(abs(n), float3(4.0));
        w /= (w.x + w.y + w.z);
        float3 a = tex.sample(s, tv(p.zy * scale)).rgb;
        float3 b = tex.sample(s, tv(p.xz * scale)).rgb;
        float3 c = tex.sample(s, tv(p.xy * scale)).rgb;
        return a * w.x + b * w.y + c * w.z;
    }

    /// A texture's mean colour: its top mip level, which the GPU has already averaged for us.
    float3 terrainMeanOf(texture2d<float> t, sampler s) { return max(t.sample(s, float2(0.5), level(12.0)).rgb, float3(0.02)); }

    float2 terrainTurn(float2 p) { return float2(p.x * 0.866 - p.y * 0.5, p.x * 0.5 + p.y * 0.866); }

    /// The land's colour, from a satellite. A tile is a Landsat window of about fifteen kilometres at
    /// fifteen metres a texel, laid over the ground at that scale: the big picture of a hillside, the
    /// lichen on its shoulders and the bog in its hollows, which no metre-scale scan can carry and
    /// which is what a hill looks like from a kilometre off. A second octave of the same tile, turned
    /// and seven times finer, is multiplied in as variation about the tile's mean, and a third, finer
    /// again, close to: a hill is roughly the same picture at every scale, and the eye accepts the
    /// small copy as the detail of the large.
    float3 terrainMacro(texture2d<float> t, sampler s, float2 p, float near) {
        float3 m = terrainMeanOf(t, s);
        float3 a = t.sample(s, tv(p * (1.0 / 15000.0))).rgb;
        float3 b = t.sample(s, tv(terrainTurn(p) * (1.0 / 2300.0))).rgb / m;
        // A third octave, fifty times finer than the first, for the first few hundred metres: at that
        // range a scan tile is mip-averaged to its mean and gives nothing, and this is what the ground
        // between two metres and fifteen is made of. It fades with distance like the scans do.
        float3 c = t.sample(s, tv(terrainTurn(terrainTurn(p)) * (1.0 / 330.0))).rgb / m;
        return a * mix(float3(1.0), b, 0.55) * mix(float3(1.0), c, 0.35 * near);
    }

    /// A scan as relief: divided by its own mean so it carries texture and no tone (the photograph
    /// sets the tone), and sampled at two scales whose ratio is irrational, blended by a slow noise,
    /// so the two periods never line up and there is no repeat to count - which there was, on a shore
    /// a hundred metres off, where a two-metre tile was twenty pixels wide.
    float3 terrainRelief(texture2d<float> t, sampler s, float2 p, float sc) {
        float3 m = terrainMeanOf(t, s);
        float3 a = t.sample(s, tv(p * sc)).rgb / m;
        float3 b = t.sample(s, tv(terrainTurn(p) * sc * 0.4142)).rgb / m;
        return mix(a, b, smoothstep(0.3, 0.7, vnoise(p * 0.045)));
    }
    float3 terrainReliefTri(texture2d<float> t, sampler s, float3 p, float3 n, float sc) {
        float3 m = terrainMeanOf(t, s);
        float3 a = terrainTriplanar(t, s, p, n, sc) / m;
        float3 b = terrainTriplanar(t, s, float3(terrainTurn(p.xz), p.y).xzy, n, sc * 0.4142) / m;
        return mix(a, b, smoothstep(0.3, 0.7, vnoise(p.xz * 0.045)));
    }

    fragment float4 terrainFragment(TerrainOut in [[stage_in]], constant Frame& F [[buffer(0)]], constant TerrainParams& P [[buffer(1)]],
                                    texture2d<float> uRock [[texture(0)]], texture2d<float> uCliff [[texture(1)]],
                                    texture2d<float> uScree [[texture(2)]], texture2d<float> uHeath [[texture(3)]],
                                    texture2d<float> uSnowTex [[texture(4)]], texture2d<float> uShore [[texture(5)]],
                                    texture2d<float> uSatHeath [[texture(6)]],   // the land's colour, from Landsat: see satellite.py and terrainMacro
                                    texture2d<float> uSatUpland [[texture(7)]], texture2d<float> uSatSnow [[texture(16)]],
                                    texture2d<float> skyLut [[texture(8)]], texture2d<float> transLut [[texture(9)]],
                                    sampler rs [[sampler(0)]], sampler ls [[sampler(3)]]) {
        float uSnowline = P.season.x, uTreeline = P.season.y, uTreeDensity = P.season.z, uWet = P.season.w;
        float3 uTreeColor = P.tree.rgb;
        float uRockGain = P.tree.w;
        float3 uSkyLight = F.skyLight.xyz, uSunDir = F.sunDir.xyz, uMoonDir = F.moonDir.xyz;
        float3 uSunColor = F.sunColor.xyz, uMoonColor = F.moonColor.xyz;
        float3 cameraPosition = F.camera.xyz;
        float3 vWorld = in.world;
        // The ground's pictures and patterns are laid on the world, not on the render frame: the
        // web version reads them at the render position, so its hills change colour when the origin
        // steps. With the origin at zero this is the same position.
        float3 vGround = float3(in.world.x + F.origin.x, in.world.y, in.world.z + F.origin.y);
        float vDistance = in.dist;

        float3 N = normalize(in.normalW);
        float slope = 1.0 - clamp(N.y, 0.0, 1.0);
        float h = in.height;

        // Two scales of ground at once. The satellite tiles are the land's colour at the land's own
        // scale, and nothing else sets the colour, so a hillside is the same colour at a kilometre as
        // at a hundred metres; the scans are the relief of the first few metres, multiplied in close
        // to and faded to flat with distance, where a metre is under a pixel and sampling it only makes
        // the hill crawl.
        float far = smoothstep(120.0, 1500.0, vDistance);
        float3 satHeath = terrainMacro(uSatHeath, rs, vGround.xz, 1.0 - far);
        float3 satUpland = terrainMacro(uSatUpland, rs, vGround.xz, 1.0 - far);
        // There is no photograph of a cliff face from above - a satellite sees a cliff as a line - so
        // the steep ground takes the plateau's picture, turned and offset so it is not the same picture
        // as the shoulder beside it, and darkened: a wall is wetter and barer than the top of it.
        float3 satRock = terrainMacro(uSatUpland, rs, terrainTurn(vGround.xz) + float2(3700.0, -2100.0), 1.0 - far) * 0.72;
        float3 satSnow = terrainMacro(uSatSnow, rs, vGround.xz, 1.0 - far);
        float3 rockD = terrainReliefTri(uRock, rs, vGround, N, 0.33);
        float3 cliffD = terrainReliefTri(uCliff, rs, vGround, N, 0.25);
        float3 heathD = terrainRelief(uHeath, rs, vGround.xz, 0.25);
        float3 screeD = terrainRelief(uScree, rs, vGround.xz, 0.25);
        float3 snowD = terrainRelief(uSnowTex, rs, vGround.xz, 0.25);
        float3 shore = terrainTriplanar(uShore, rs, vGround, N, 0.5);

        // Bare rock where it is steep, scree under the cliffs, heather on the gentle lower ground.
        float steep = sstep(0.35, 0.68, slope);
        // Heather and moss only get a hold where it is gentle enough to hold soil, and only in
        // patches. A fjord wall is mostly bare rock, which is the whole point of it.
        float gentle = sstep(0.30, 0.10, slope);
        float green = gentle * sstep(2.0, 40.0, h) * (1.0 - sstep(uTreeline * 1.3, uTreeline * 2.0, h));
        green *= sstep(0.30, 0.68, vnoise(vGround.xz * 0.003) * 0.65 + vnoise(vGround.xz * 0.014) * 0.35);
        float screeMask = sstep(0.58, 0.34, slope) * sstep(0.0, 1.0, vnoise(vGround.xz * 0.0016) * 1.4 - 0.2) * (1.0 - green) * 0.5;

        // The colour: the upland photograph everywhere as the ground, the bare-rock one where it is
        // steep, the heath one where it is gentle and low.
        float3 albedo = mix(satUpland, satRock, steep);
        albedo = mix(albedo, satHeath, green * 0.85);
        // The relief: the matching scans.
        float3 rel = mix(rockD, cliffD, steep);
        rel = mix(rel, heathD, green * 0.8);
        rel = mix(rel, screeD, screeMask);
        albedo *= mix(rel, float3(1.0), far);

        // The trees, as colour at this range: the instanced ones only stand near the boat.
        float treeBand = sstep(8.0, 45.0, h) * (1.0 - sstep(uTreeline * 0.75, uTreeline * 1.2, h));
        float treeMask = treeBand * sstep(0.46, 0.16, slope) * uTreeDensity;
        // Trees gather in the gullies and thin out on the shoulders, which is what gives a wooded
        // hillside its grain. Below the threshold there are none at all rather than a green wash.
        treeMask *= sstep(0.46, 0.78, vnoise(vGround.xz * 0.0024) * 0.55 + vnoise(vGround.xz * 0.0095) * 0.45);
        albedo = mix(albedo, uTreeColor * (0.7 + 0.6 * vnoise(vGround.xz * 0.07)), clamp(treeMask, 0.0, 0.88));

        // Snow: above a line that is lower on a north face, and never on anything near vertical. The
        // snow photograph is a snowfield with rock through it, and its own dark parts thin the cover,
        // so the snow lies in the hollows and the ridges stand out of it, as they do.
        float aspect = clamp(-N.z, -1.0, 1.0);           // north is -z
        float line = uSnowline - aspect * 70.0;
        float snowMask = sstep(line, line + 120.0, h) * sstep(0.72, 0.42, slope);
        snowMask *= 0.55 + 0.45 * vnoise(vGround.xz * 0.006);
        float snowLum = dot(satSnow, float3(0.3333));
        float snowCover = clamp(snowMask * (0.45 + 0.9 * sstep(0.25, 0.70, snowLum)), 0.0, 0.96);
        albedo = mix(albedo, satSnow * mix(snowD, float3(1.0), far), snowCover);

        // The shore: everything the sea reaches is dark, wet and bare, with a weed line above it. The
        // shore scan is dark (a scan of dark rock), hence the gain, which used to be on the whole hill.
        float tide = sstep(4.5, 0.2, h);
        albedo = mix(albedo, shore * 2.2, tide * 0.85);
        // Below the waterline the land is carried down as a flat shelf and the sea is drawn over it, so
        // none of this is meant to be seen. It is painted as dark sea bed anyway, because the sea is a
        // clipmap and a clipmap's ring edges are one place a hairline crack can open: a crack over a
        // sandy shore colour is a bright ribbon across the water, and a crack over this is nothing.
        albedo = mix(albedo, float3(0.012, 0.028, 0.030), sstep(0.0, -1.5, h));
        float wetBand = sstep(2.2, 0.0, h);
        albedo *= mix(1.0, 0.45, wetBand * (0.5 + 0.5 * uWet));

        // Light. A face standing up out of the sea sees half the sky and half the water, and the water
        // is a long way from black: without its share a backlit cliff three hundred metres off goes to
        // a flat silhouette, which is not what one looks like.
        float ndl = max(dot(N, uSunDir), 0.0);
        float ndlm = max(dot(N, uMoonDir), 0.0);
        float up = clamp(N.y, 0.0, 1.0);
        float3 seaRadiance = uSkyLight * 0.085 + uSunColor * 0.018 * max(uSunDir.y, 0.0);
        float3 light = uSunColor * ndl + uMoonColor * ndlm
            + uSkyLight * (0.5 + 0.5 * up)
            + seaRadiance * 3.14159265 * (0.5 - 0.5 * up);
        float3 color = albedo * uRockGain * light * 0.3183;
        // Wet rock at the waterline is shiny: a little specular off the sun and the sky.
        float3 V = normalize(cameraPosition - vWorld);
        float3 H = normalize(uSunDir + V);
        float spec = pow(max(dot(N, H), 0.0), 48.0) * wetBand * 0.25;
        color += uSunColor * spec;

        Atmos A = { skyLut, transLut, ls };
        color = applyAerial(F, A, color, normalize(vWorld - cameraPosition), vDistance);
        // (The web version's tone mapping and colour space chunks do nothing in a render target; the
        // output pass does both.)
        return float4(color, 1.0);
    }

    """
}

// =============================================================================================
// Terrain
// =============================================================================================

final class Terrain {
    let rng: Rng

    /// uWorldOrigin: set by the scene whenever the render origin moves, before anything else uses the land.
    var origin = D2(0, 0)

    private(set) var nearCentre = D2(1e9, 1e9)
    private(set) var farCentre = D2(1e9, 1e9)
    private(set) var navCentre = D2(1e9, 1e9)
    private var navData: [Float]?

    let nearTarget: MTLTexture
    let farTarget: MTLTexture
    let navTarget: MTLTexture
    /// The format of the two fields the shaders read (see `init`).
    let fieldFormat: MTLPixelFormat

    var nearTexture: MTLTexture { nearTarget }
    var farTexture: MTLTexture { farTarget }
    /// uLandNearFrame / uLandFarFrame: centre x, z, half extent, 1 / half. These go into `FrameData`.
    private(set) var nearFrame = V4(0, 0, Float(LAND.near.half), Float(1 / LAND.near.half))
    private(set) var farFrame = V4(0, 0, Float(LAND.far.half), Float(1 / LAND.far.half))

    /// The land is on DEFAULT + WORLD + REFLECT: the picture, the chrome's cube map and the mirror
    /// image the sea reads. It casts no shadow (the web's meshes never set castShadow).
    let layers: Layers = [.default, .world, .reflect]
    /// The web's `mesh.renderOrder`, for whoever orders the opaque draws.
    let renderOrder: Float = 5

    /// ocean.js: EARTH_R.
    static let earthR = 6371000.0

    private struct Level {
        let hollow: Bool
        let half: Double
        let cell: Double
        var patchCentre = D2(0, 0)
        var gridOffset = D2(0, 0)
    }

    private var levels: [Level] = []
    private var centreGeo: (vertices: MTLBuffer, indices: MTLBuffer, count: Int)!
    private var ringGeo: (vertices: MTLBuffer, indices: MTLBuffer, count: Int)!
    /// uCamPos: the camera the clipmap was last placed for.
    private var camPos = D3(0, 0, 0)

    // The material's own uniforms (one set: the web's nine materials always hold the same values).
    private(set) var snowline = LAND.snowline
    private(set) var treeline = LAND.treeline
    private(set) var treeDensity = 0.85
    private var treeColor = V3(0.045, 0.072, 0.045)
    // The colour is the satellite's now and needs no lifting; the gain stays as a knob.
    private var rockGain: Float = 1.0
    private(set) var wet = 0.4

    /// The texture slots, in the order the fragment shader binds them.
    private static let slots: [(uniform: String, index: Int)] = [
        ("uRock", 0), ("uCliff", 1), ("uScree", 2), ("uHeath", 3), ("uSnowTex", 4), ("uShore", 5),
        ("uSatHeath", 6), ("uSatUpland", 7), ("uSatSnow", 16),
    ]
    private static let slotOfTag: [String: String] = [
        "mat:rock": "uRock", "mat:rock-cliff": "uCliff", "mat:scree": "uScree",
        "mat:heath": "uHeath", "mat:snow": "uSnowTex", "mat:shore": "uShore",
        "sat:heath": "uSatHeath", "sat:upland": "uSatUpland", "sat:snow": "uSatSnow",
    ]
    private var textures: [String: MTLTexture] = [:]

    /// scene.js: new Terrain(scene, renderer, materials, rng.fork('land')). The scene draws the land
    /// itself (`draw`), so there is no group to add; the renderer and the materials are the shared ones.
    init(_ rng: Rng) {
        self.rng = rng
        let gpu = GPU.shared
        // The web's targets are 32-bit float, filtered. Every Apple-silicon Mac filters those; on a
        // GPU that cannot, the two fields the shaders sample fall back to half floats (a centimetre
        // or better out to 16 m of depth or height, 0.5 m at the summits), and the chart, which is
        // only ever read back, stays at 32 bits either way.
        fieldFormat = gpu.device.supports32BitFloatFiltering ? .rgba32Float : .rgba16Float
        nearTarget = gpu.target(fieldFormat, width: LAND.near.size, height: LAND.near.size)
        farTarget = gpu.target(fieldFormat, width: LAND.far.size, height: LAND.far.size)
        navTarget = gpu.target(.rgba32Float, width: LAND.nav.size, height: LAND.nav.size, shared: true)
        nearTarget.label = "land.near"
        farTarget.label = "land.far"
        navTarget.label = "land.nav"
        buildMesh()
        makeMaterial()
        place(camPos)
    }

    // MARK: - Baking

    private func bake(_ target: MTLTexture, _ centre: D2, _ half: Double, _ size: Int, wait: Bool = false) {
        let gpu = GPU.shared
        guard let cb = gpu.queue.makeCommandBuffer() else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let e = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        e.setRenderPipelineState(gpu.pipeline("postVertex", "landBakeFragment", color: target.pixelFormat, depth: false))
        var p = (V4(Float(centre.x), Float(centre.y), Float(half), Float(size)), V4(Float(origin.x), Float(origin.y), 0, 0))
        e.setFragmentBytes(&p, length: MemoryLayout<(V4, V4)>.stride, index: 0)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        e.endEncoding()
        cb.commit()
        if wait { cb.waitUntilCompleted() }
    }

    /// Re-bakes whichever fields the boat has moved out of. Cheap: one pass each, rarely. The bakes
    /// are committed here, ahead of the frame's own command buffer, so everything drawn afterwards
    /// reads the new fields with the new frames. True when the chart changed.
    @discardableResult func follow(_ x: Double, _ z: Double) -> Bool {
        let p = D2(x, z)
        if simd_distance(p, nearCentre) > LAND.nearStep {
            nearCentre = p
            bake(nearTarget, p, LAND.near.half, LAND.near.size)
            nearFrame = V4(Float(p.x), Float(p.y), Float(LAND.near.half), Float(1 / LAND.near.half))
        }
        if simd_distance(p, farCentre) > LAND.farStep {
            farCentre = p
            bake(farTarget, p, LAND.far.half, LAND.far.size)
            farFrame = V4(Float(p.x), Float(p.y), Float(LAND.far.half), Float(1 / LAND.far.half))
        }
        if simd_distance(p, navCentre) > LAND.navStep {
            navCentre = p
            bake(navTarget, p, LAND.nav.half, LAND.nav.size, wait: true)
            readNav()
            return true // the chart changed: whoever is steering should look again
        }
        return false
    }

    /// Pulls the coarse field back off the GPU so the autopilot has a chart. 256 x 256 floats is a
    /// megabyte and it stalls the pipeline, so it happens only when the boat has run two kilometres,
    /// which is once every ten minutes or so.
    private func readNav() {
        let n = LAND.nav.size
        if navData == nil { navData = [Float](repeating: 0, count: n * n * 4) }
        navData!.withUnsafeMutableBytes {
            navTarget.getBytes($0.baseAddress!, bytesPerRow: n * 16, from: MTLRegionMake2D(0, 0, n, n), mipmapLevel: 0)
        }
    }

    /// The sea bed (or the hill) at a point (render coordinates), from the chart. Positive is land.
    func heightAt(_ x: Double, _ z: Double) -> Double {
        guard let navData else { return -100 }
        let n = LAND.nav.size, half = LAND.nav.half
        let u = ((x - navCentre.x) / half) * 0.5 + 0.5
        let v = ((z - navCentre.y) / half) * 0.5 + 0.5
        if u < 0 || u > 1 || v < 0 || v > 1 { return -100 }
        // Bilinear, because the autopilot steers on the gradient of this and a stepped chart makes
        // it hunt.
        let fx = u * Double(n - 1), fz = v * Double(n - 1)
        let x0 = Int(floor(fx)), z0 = Int(floor(fz))
        let x1 = min(x0 + 1, n - 1), z1 = min(z0 + 1, n - 1)
        let tx = fx - Double(x0), tz = fz - Double(z0)
        func at(_ xi: Int, _ zi: Int) -> Double { Double(navData[(zi * n + xi) * 4]) }
        return lerp(lerp(at(x0, z0), at(x1, z0), tx), lerp(at(x0, z1), at(x1, z1), tx), tz)
    }

    /// How deep the water is at a point, in metres; zero or less means aground.
    func depthAt(_ x: Double, _ z: Double) -> Double { -heightAt(x, z) }

    /// The scene moved the render origin by a whole step (it has already set `origin`): everything
    /// held here in render coordinates moves back by the same, so the baked fields still sit over
    /// the same ground and nothing is baked again.
    func shiftOrigin(_ dx: Double, _ dz: Double) {
        let d = D2(dx, dz)
        nearCentre -= d
        farCentre -= d
        navCentre -= d
        nearFrame = V4(Float(nearCentre.x), Float(nearCentre.y), nearFrame.z, nearFrame.w)
        farFrame = V4(Float(farCentre.x), Float(farCentre.y), farFrame.z, farFrame.w)
        camPos.x -= dx
        camPos.z -= dz
        place(camPos)
    }

    // MARK: - The mesh

    private func buildMesh() {
        centreGeo = Terrain.gridGeometry(LAND.grid, false)
        ringGeo = Terrain.gridGeometry(LAND.grid, true)
        func make(_ hollow: Bool, _ half: Double) {
            let cell = (2 * half) / Double(LAND.grid)
            levels.append(Level(hollow: hollow, half: half, cell: cell))
        }
        make(false, LAND.centreHalf)
        for i in 0..<LAND.rings { make(true, LAND.centreHalf * pow(2, Double(i + 1))) }
    }

    private func makeMaterial() {
        let gpu = GPU.shared
        // Without a scan a slot is a plain grey, and without its satellite tile the hills are the
        // mean colour of fjord country.
        let white = gpu.data([160, 160, 160, 255], width: 1, height: 1, mipmaps: false)
        let hill = gpu.data([118, 108, 86, 255], width: 1, height: 1, srgb: true, mipmaps: false)
        for (uniform, _) in Terrain.slots { textures[uniform] = uniform.hasPrefix("uSat") ? hill : white }
        for tag in Terrain.slotOfTag.keys { setAsset(tag) }
    }

    /// The scanned ground materials and the satellite tiles: (re)reads a slot's colour map. The files
    /// are local, so this is called for every slot when the land is built and never needs calling again.
    func setAsset(_ tag: String) {
        guard let slot = Terrain.slotOfTag[tag], let color = Materials.shared.texture(tag, "color") else { return }
        textures[slot] = color
    }

    // MARK: - The frame

    /// Places the clipmap for a camera: each level's centre snaps to twice its cell, on a grid that
    /// is fixed in the world (the same numbers as the web's while the render origin is zero).
    private func place(_ cam: D3) {
        camPos = cam
        for i in levels.indices {
            let snap = 2 * levels[i].cell
            let ox = origin.x.truncatingRemainder(dividingBy: snap), oz = origin.y.truncatingRemainder(dividingBy: snap)
            levels[i].gridOffset = D2(ox, oz)
            // floor(x + 0.5) is JavaScript's Math.round.
            levels[i].patchCentre = D2(floor((cam.x + ox) / snap + 0.5) * snap - ox, floor((cam.z + oz) / snap + 0.5) * snap - oz)
        }
    }

    /// Follows the camera (render coordinates). True when the nav field was refreshed: the scene
    /// then rebuilds the chart.
    func step(_ dt: Double, camera: V3, lowPower: Bool) -> Bool {
        let chartMoved = follow(Double(camera.x), Double(camera.z))
        place(D3(Double(camera.x), Double(camera.y), Double(camera.z)))
        return chartMoved
    }

    /// The snow line and how wet the rock is follow the weather.
    func setSeason(_ snowline: Double, _ wet: Double, _ treeDensity: Double) {
        self.snowline = snowline
        self.wet = wet
        self.treeDensity = treeDensity
    }

    /// The bakes are made in `follow`, on their own command buffers, so there is nothing deferred.
    func encode(_ cb: MTLCommandBuffer) {}

    private struct Params {
        var patch: V4
        var camPos: V4
        var season: V4
        var tree: V4
        var grid: V4
    }

    /// The land, opaque: in the picture, the chrome's cube map and the mirror image, never in a
    /// shadow pass. `ctx`'s frame carries the pass's camera (the mirror's oblique projection included);
    /// the curve of the earth and the distance are from the picture's camera in every pass, as the
    /// web's uCamPos is.
    func draw(_ ctx: DrawContext) {
        guard !ctx.isShadow, ctx.shows(layers) else { return }
        let e = ctx.encoder, gpu = GPU.shared
        ctx.use("terrainVertex", "terrainFragment")
        e.setVertexSamplerState(gpu.lutSampler, index: 3)
        e.setFrontFacing(ctx.frontFacing)
        e.setCullMode(.none) // THREE.DoubleSide
        for (uniform, index) in Terrain.slots { e.setFragmentTexture(textures[uniform], index: index) }
        for lvl in levels {
            var p = Params(patch: V4(Float(lvl.patchCentre.x), Float(lvl.patchCentre.y), Float(lvl.half), Float(lvl.cell)),
                           camPos: V4(Float(camPos.x), Float(camPos.y), Float(camPos.z), Float(Terrain.earthR)),
                           season: V4(Float(snowline), Float(treeline), Float(treeDensity), Float(wet)),
                           tree: V4(treeColor, rockGain),
                           grid: V4(Float(lvl.gridOffset.x), Float(lvl.gridOffset.y), 0, 0))
            e.setVertexBytes(&p, length: MemoryLayout<Params>.stride, index: 2)
            e.setFragmentBytes(&p, length: MemoryLayout<Params>.stride, index: 1)
            let geo = lvl.hollow ? ringGeo! : centreGeo!
            e.setVertexBuffer(geo.vertices, offset: 0, index: 0)
            e.drawIndexedPrimitives(type: .triangle, indexCount: geo.count, indexType: .uint32, indexBuffer: geo.indices, indexBufferOffset: 0)
        }
    }

    /// One line for `--log`.
    func describe() -> String {
        String(format: "land near %.0f, %.0f · far %.0f, %.0f · chart %.0f, %.0f · snowline %.0f",
               nearCentre.x, nearCentre.y, farCentre.x, farCentre.y, navCentre.x, navCentre.y, snowline)
    }

    /// The same grid the sea uses: a square of cells over [-1, 1], hollow for the rings
    /// (terrain.js: gridGeometry; only x and z are stored, y is always zero).
    static func gridGeometry(_ n: Int, _ hollow: Bool) -> (vertices: MTLBuffer, indices: MTLBuffer, count: Int) {
        var pos = [V2](repeating: .zero, count: (n + 1) * (n + 1))
        for z in 0...n {
            for x in 0...n {
                pos[z * (n + 1) + x] = V2(Float(x) / Float(n) * 2 - 1, Float(z) / Float(n) * 2 - 1)
            }
        }
        let lo = n / 4, hi = (3 * n) / 4
        var idx: [UInt32] = []
        idx.reserveCapacity(n * n * 6)
        for z in 0..<n {
            for x in 0..<n {
                if hollow && x >= lo && x < hi && z >= lo && z < hi { continue }
                let a = UInt32(z * (n + 1) + x), row = UInt32(n + 1)
                idx.append(contentsOf: [a, a + row, a + 1, a + 1, a + row, a + row + 1])
            }
        }
        return (GPU.shared.buffer(pos), GPU.shared.buffer(idx), idx.count)
    }
}
