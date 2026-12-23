import Foundation

// Hangar — Haze plan: a top-down map of where the air may hold haze. Pure: no Metal. As the web version's
// hazeplan.js.
//
// Height fog only belongs in the tall spaces (the zigzag hall, the computer room, the courtyard-facing halls);
// corridors and low rooms stay clear. The post pass marches the view ray through this map, so a corridor that
// looks into a tall hall sees the hall's haze and none of its own. Each cell holds the interior sector's
// "tallness" (0 below a 4 m ceiling, rising to 1 at 7 m) and its floor height (the haze thickens with height
// above it). Outside is vacuum: sky sectors (Phobos, the courtyards) are 0.

enum HAZE {
    static let cell = 0.5, lowCeil = 4.0, fullCeil = 7.0, margin = 2.0
}

/// How much haze a sector's air holds, 0..1.
func tallness(_ s: Sector?) -> Double {
    guard let s, !s.tags.contains("sky") else { return 0 }
    return smoothstep(HAZE.lowCeil, HAZE.fullCeil, s.ceil - s.floor)
}

/// The map: `data` holds w*h (tallness, floor) pairs, row z, column x, cell centres at minX + (i + 0.5) * cell.
struct HazeMap {
    var w: Int, h: Int
    var minX: Double, minZ: Double, sizeX: Double, sizeZ: Double
    var data: [Float]
}

func planHaze(_ level: Level, _ cell: Double = HAZE.cell) -> HazeMap {
    var minX = Double.infinity, minZ = Double.infinity, maxX = -Double.infinity, maxZ = -Double.infinity
    for s in level.sectors {
        for p in s.poly {
            minX = min(minX, p[0]); maxX = max(maxX, p[0])
            minZ = min(minZ, p[1]); maxZ = max(maxZ, p[1])
        }
    }
    minX -= HAZE.margin; minZ -= HAZE.margin; maxX += HAZE.margin; maxZ += HAZE.margin
    let w = Int(((maxX - minX) / cell).rounded(.up)), h = Int(((maxZ - minZ) / cell).rounded(.up))
    var data = [Float](repeating: 0, count: w * h * 2)
    for j in 0..<h {
        let z = minZ + (Double(j) + 0.5) * cell
        for i in 0..<w {
            let s = sectorAt(level, minX + (Double(i) + 0.5) * cell, z)
            let k = (j * w + i) * 2
            data[k] = Float(tallness(s))
            data[k + 1] = Float(s?.floor ?? 0)
        }
    }
    return HazeMap(w: w, h: h, minX: minX, minZ: minZ, sizeX: Double(w) * cell, sizeZ: Double(h) * cell, data: data)
}
