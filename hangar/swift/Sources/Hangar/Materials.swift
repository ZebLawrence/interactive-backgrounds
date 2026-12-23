import Metal

// Hangar — Materials: the scanned PBR sets as physical materials with parallax-occlusion relief (materials.js).
//
// makeMaterial(tag, maps, entry) builds (or returns the cached) material for a manifest tag as its maps
// arrive. Maps: colour (sRGB) -> map, normal -> normalMap, orm (R AO, G roughness, B metalness) -> ormMap,
// height -> the parallax relief. Geometry UVs are metres / 2 (Ruling R3), so every map repeats 2 / tile.
//
// Parallax occlusion: the view ray is marched into the height field (surface at white, full depth at black)
// in 16 to 32 layers (more at grazing angles), then refined by 5 bisection steps between the last two layers;
// every map is then read at the displaced coordinate, so seams, rivets and grate bars occlude each other and
// slide against one another as the camera moves. The tangent frame comes from screen-space derivatives of the
// position and the map coordinate, which also gives the metres-per-uv scale exactly, so the height scale
// is in metres. The effect fades to nothing between 6 m and 10 m from the camera; beyond that the normal map
// carries the relief on its own. All texture reads use the un-displaced derivatives, so mip selection is the
// same as without POM and nothing shimmers at relief edges. The shader is `pbrFragment` (ShadersCore.swift).
//
// Where the web version makes a copy of a material per room probe and per "the sun cannot reach it"
// (envVariant), the port keeps one material per tag and puts the probe's index and that flag on each item:
// they are per-draw uniforms here, not shader variants.

// Relief depth in metres for a full black-to-white height range. Panels and concrete are the
// plan's values; the others are judged from their scans (brushed steel is grain, not relief).
let HEIGHT_SCALE: [String: Float] = [
    "mat:panel-brown": 0.012, "mat:steel": 0.012, "mat:computer": 0.012, "mat:diamond-plate": 0.012, "mat:hazard": 0.012,
    "mat:concrete": 0.006, "mat:concrete-cracked": 0.006, "mat:concrete-painted": 0.006, "mat:concrete-stained": 0.006,
    "mat:regolith": 0.01, "mat:rust": 0.008, "mat:rubber": 0.006, "mat:steel-brushed": 0.003,
]
private let DEFAULT_HEIGHT: Float = 0.006

// Metalness multipliers for scans whose metal map does not match their albedo. Metal Plate 02 (panel-brown)
// marks 91% of its area metallic (B channel mean 0.91, min 0.40) while its colour averages 0.07 linear: as
// metal F0 that is a near-black mirror, so the brown panels rendered black under any light. Its paint and
// rust are dielectric; the scaled map keeps a hint of metal where the scan is most metallic.
let METALNESS: [String: Float] = ["mat:panel-brown": 0.15]

/// The relief's and the grime's shared settings (the web version's pomUniforms), written into `Lights.pom`.
enum PomSettings {
    nonisolated(unsafe) static var fadeNear: Float = 6
    nonisolated(unsafe) static var fadeFar: Float = 10
    nonisolated(unsafe) static var enabled: Float = 1
    nonisolated(unsafe) static var macroAmount: Float = 1
}

enum Materials {
    /// One material per tag for the life of the app: a reseeded scene gets the same material back.
    nonisolated(unsafe) private static var cache: [String: (color: MTLTexture, material: Material)] = [:]
    nonisolated(unsafe) private static var macro: MTLTexture?

    /// The anti-tiling grime field: 256x256, tileable, two independent channels of smooth value-noise fBm
    /// (R albedo, G roughness) with 3 octaves of 4, 8 and 16 cells across the tile. Painted once, mipmapped.
    /// A fixed seed: the field is part of the surfaces, not of the tour.
    static func macroTexture() -> MTLTexture {
        if let m = macro { return m }
        let N = 256
        var seed: UInt32 = 0x9e37_79b9
        func rand() -> Double {
            seed = seed &+ 0x6D2B_79F5
            var t = (seed ^ (seed >> 15)) &* (seed | 1)
            t ^= t &+ ((t ^ (t >> 7)) &* (t | 61))
            return Double(t ^ (t >> 14)) / 4_294_967_296
        }
        func channel() -> [Double] {
            var out = [Double](repeating: 0, count: N * N)
            var amp = 1.0
            for cells in [4, 8, 16] {
                let g = (0..<(cells * cells)).map { _ in rand() }
                func at(_ i: Int, _ j: Int) -> Double { g[((j + cells) % cells) * cells + ((i + cells) % cells)] }
                for y in 0..<N {
                    for x in 0..<N {
                        let fx = Double(x) / Double(N) * Double(cells), fy = Double(y) / Double(N) * Double(cells)
                        let i = Int(fx.rounded(.down)), j = Int(fy.rounded(.down))
                        let sx = fx - Double(i), sy = fy - Double(j)
                        let ux = sx * sx * (3 - 2 * sx), uy = sy * sy * (3 - 2 * sy)
                        let v = (at(i, j) * (1 - ux) + at(i + 1, j) * ux) * (1 - uy) + (at(i, j + 1) * (1 - ux) + at(i + 1, j + 1) * ux) * uy
                        out[y * N + x] += v * amp
                    }
                }
                amp *= 0.5
            }
            // Stretch to the full 0..1 range so the strength in the shader means what it says.
            let lo = out.min()!, hi = out.max()!
            let span = hi - lo == 0 ? 1 : hi - lo
            return out.map { ($0 - lo) / span }
        }
        let r = channel(), gch = channel()
        var data = [UInt8](repeating: 0, count: N * N * 4)
        for k in 0..<(N * N) {
            data[k * 4] = UInt8(r[k] * 255)
            data[k * 4 + 1] = UInt8(gch[k] * 255)
            data[k * 4 + 3] = 255
        }
        let t = GPU.shared.data(data, width: N, height: N)
        t.label = "hangar-macro"
        macro = t
        return t
    }

    /// One material for a manifest tag from its four maps. Cached per tag: a reseeded scene gets the same
    /// material back. `entry` is the manifest entry (tile).
    static func makeMaterial(_ tag: String, _ maps: MaterialMaps, _ entry: ManifestMaterial?) -> Material {
        if let hit = cache[tag], hit.color === maps.color { return hit.material }
        let tile = (entry?.tile ?? 0) > 0 ? entry!.tile : 2
        let rep = Float(2 / tile) // geometry UVs are metres / 2
        let m = Material(tag)
        m.map = maps.color
        m.normalMap = maps.normal
        m.ormMap = maps.orm
        m.heightMap = maps.height
        m.roughness = 1
        m.metalness = METALNESS[tag] ?? 1
        m.side = .front
        m.repeatUV = V2(rep, rep)
        m.pomScale = HEIGHT_SCALE[tag] ?? DEFAULT_HEIGHT
        m.macro = true
        cache[tag] = (maps.color, m)
        return m
    }

    /// A plain physical material wearing a scanned set's colour, normal and ORM maps (no parallax: bars,
    /// tubes and channels are real geometry, so the relief is the mesh). Geometry UVs are metres / 2 like the
    /// level's, so the maps' own repeat applies unchanged. `setMaps` swaps the maps in when they arrive.
    static func partMaterial(_ fallbackHex: Int, side: Material.Side = .front) -> Material {
        Material(hex: fallbackHex, roughness: 0.55, metalness: 0.8, side: side)
    }

    /// partMaterial's `userData.setMaps`: the scanned maps replace the stand-in colour. `repeatUV` is the
    /// maps' own (2 / tile).
    static func setMaps(_ m: Material, _ maps: MaterialMaps?, tile: Double = 2) {
        guard let maps else { return }
        m.map = maps.color
        m.normalMap = maps.normal
        m.ormMap = maps.orm
        m.color = V3(1, 1, 1)
        m.roughness = 1
        m.metalness = 1
        let rep = Float(2 / (tile > 0 ? tile : 2))
        m.repeatUV = V2(rep, rep)
    }
}
