import Foundation

// Hangar — Seeded random streams (mulberry32), as the web version's rng.js. Pure.

private func hashString(_ s: String) -> UInt32 {
    var h: UInt32 = 2_166_136_261 // FNV-1a
    for c in s.utf16 { h ^= UInt32(c); h = h &* 16_777_619 }
    return h
}

/// A deterministic stream. `fork(label)` derives an independent stream from the original seed and the label,
/// so props, lamps and the tour never shift each other, whatever has been drawn from the parent.
final class Rng {
    let origin: UInt32
    private var a: UInt32

    init(_ seed: UInt32) { origin = seed; a = seed }
    convenience init(_ seed: Int) { self.init(UInt32(truncatingIfNeeded: seed)) }

    /// Uniform in [0, 1).
    @discardableResult func next() -> Double {
        a = a &+ 0x6D2B_79F5
        var t = a
        t = (t ^ (t >> 15)) &* (t | 1)
        t ^= t &+ ((t ^ (t >> 7)) &* (t | 61))
        return Double(t ^ (t >> 14)) / 4_294_967_296
    }

    func range(_ lo: Double, _ hi: Double) -> Double { lo + (hi - lo) * next() }
    func int(_ lo: Int, _ hi: Int) -> Int { lo + Int((next() * Double(hi - lo + 1)).rounded(.down)) }
    func pick<T>(_ arr: [T]) -> T { arr[Int((next() * Double(arr.count)).rounded(.down))] }
    func fork(_ label: String) -> Rng { Rng(origin ^ hashString(label)) }
}
