/// The level's own shader (scene.js's window glass) and the list of the modules' shader sources, each kept
/// beside the module that uses it (`extension Shaders` in Slime.swift, Grate.swift, ...).
extension Shaders {
    /// Every module's Metal source, appended after the core, the lighting and the post stack.
    static var modules: [String] { [propsShaders, slimeShaders, grateShaders, wetShaders, skyShaders] }

    static let level = """

    // Window glass: clean and nearly invisible, the view outside is the point. A faint cool tint head-on and a
    // Fresnel sheen at grazing angles, unlit. The old standard material took the room probe's blurred image
    // of the ceiling strips (rough 0.1 on a 128 px probe), which smeared soft bands across Mars and the sky.
    struct GlassOut { float4 position [[position]]; float3 world; float3 normal; };

    vertex GlassOut glassVertex(uint vid [[vertex_id]], device const float4* verts [[buffer(0)]],
                                constant Frame& F [[buffer(1)]], constant ItemParams& P [[buffer(2)]]) {
        float4 w = P.model * float4(verts[vid * 2].xyz, 1.0);
        GlassOut o;
        o.world = w.xyz;
        o.normal = float3x3(P.model[0].xyz, P.model[1].xyz, P.model[2].xyz) * verts[vid * 2 + 1].xyz;
        o.position = F.viewProj * w;
        return o;
    }

    fragment float4 glassFragment(GlassOut in [[stage_in]], constant Frame& F [[buffer(0)]]) {
        float3 V = F.camera.xyz - in.world;
        float vl = length(V), nl = length(in.normal);
        float c = (vl > 1e-6 && nl > 1e-6) ? abs(dot(in.normal / nl, V / vl)) : 1.0;
        float f = pow(clamp(1.0 - c, 0.0, 1.0), 5.0);
        return float4(mix(float3(0.02, 0.026, 0.03), float3(0.32, 0.36, 0.4), f), 0.05 + 0.3 * f);
    }

    """
}
