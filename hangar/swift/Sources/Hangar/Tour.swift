import Foundation

// Hangar — Tour: picks the next point of interest, as the web version's tour.js. Pure.
//
// Weighted random pick: never one of the last `memory` pois visited, nearer pois weighted higher
// (weight ∝ 1 / (1 + distance / 25 m)) and window / view pois weighted ×2, so the camera keeps
// returning to the big views without walking a visible loop.

private let TOUR_NEAR = 25.0 // metres: distance at which a poi's weight halves
private let TOUR_KIND: [String: Double] = ["window": 2, "view": 2]

/// `next(from)` returns the next poi. `from` is the poi the walker stands at (it then counts as
/// visited); `next(at:)` takes any (x, z) point to measure distances from; by default the last pick.
final class Tour {
    private let pois: [Poi]
    private let rng: Rng
    private var recentList: [Poi] = [] // most recent last
    private let keep: Int
    private var weights: [Double]

    init(_ pois: [Poi], _ rng: Rng, memory: Int = 4) {
        if pois.isEmpty { fatalError("Hangar: makeTour: no pois") }
        self.pois = pois
        self.rng = rng
        keep = min(memory, pois.count - 1)
        weights = [Double](repeating: 0, count: pois.count)
    }

    private func visit(_ p: Poi) {
        if recentList.last === p { return }
        if let i = recentList.firstIndex(where: { $0 === p }) { recentList.remove(at: i) }
        recentList.append(p)
        while recentList.count > keep { recentList.removeFirst() }
    }

    /// The next poi, measured from `from` (a poi of this tour: it counts as visited) or from the last pick.
    func next(_ from: Poi? = nil) -> Poi {
        if let from, pois.contains(where: { $0 === from }) { visit(from) }
        let at = from ?? recentList.last
        return pick(at.map { D2($0.x, $0.z) })
    }

    /// The next poi, measured from a plain point (x, z).
    func next(at point: D2) -> Poi { pick(point) }

    private func pick(_ at: D2?) -> Poi {
        var total = 0.0
        for (i, p) in pois.enumerated() {
            if recentList.contains(where: { $0 === p }) { weights[i] = 0; continue }
            let d = at.map { hypot(p.x - $0[0], p.z - $0[1]) } ?? 0
            weights[i] = (TOUR_KIND[p.kind] ?? 1) / (1 + d / TOUR_NEAR)
            total += weights[i]
        }
        var r = rng.next() * total
        var pick: Poi! = nil
        for i in pois.indices {
            if weights[i] <= 0 { continue }
            pick = pois[i]
            r -= weights[i]
            if r < 0 { break }
        }
        visit(pick)
        return pick
    }

    var recent: [Poi] { recentList }
}

func makeTour(_ pois: [Poi], _ rng: Rng, memory: Int = 4) -> Tour { Tour(pois, rng, memory: memory) }
