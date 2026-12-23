import Foundation

// Diorama — the frame governor (governor.js). Pure.
//
// Hangar's rule was that the frame rate gives way before the resolution does, because its camera strolls. Here
// the picture is steered by the viewer's own head, and a head-tracked picture that lags or stutters stops
// reading as a window at all. So the order is the other way round: hold 60 frames a second by drawing fewer
// pixels (the picture still fills the screen, scaled up, and keeps its anti-aliasing), in steps down to half
// the native size each way; only if that is not enough, settle for a steady 30. With "Full Resolution" on,
// the resolution is left alone and the only step is from 60 to 30.
//
// It only ever steps down. A scene's cost does not change while it runs, so a step up would be a guess that
// costs a stutter to test; a resize or a new scene starts again from the top.

final class Governor {
    /// Fractions of the native pixel size, best first.
    static let tiers: [Double] = [1, 0.8, 0.65, 0.5]
    private static let window = 90 // frames judged at a time: a second and a half at 60

    enum Step { case scale, fps }

    let allowScale: Bool
    private(set) var fps: Int
    private(set) var tier = 0
    private var samples: [Double] = []

    init(allowScale: Bool = true, fps: Int = 60) {
        self.allowScale = allowScale
        self.fps = fps
    }

    var scale: Double { Governor.tiers[tier] }

    /// Forget what has been measured: something changed (a rebuild, a resize) and the next frames do not count yet.
    func settle() { samples.removeAll(keepingCapacity: true) }

    /// Feed the time between two delivered frames, in milliseconds. Returns `.scale` or `.fps` when it has just
    /// stepped down (the caller applies it and should let things settle), otherwise nil.
    func frame(_ ms: Double) -> Step? {
        if !(ms > 0) || ms > 250 { return nil } // a sleeping display or a hitch, not a frame rate
        samples.append(ms)
        if samples.count < Governor.window { return nil }
        let sorted = samples.sorted(), target = 1000 / Double(fps)
        let median = sorted[Governor.window >> 1]
        let late = Double(samples.filter { $0 > target * 1.5 }.count) / Double(Governor.window)
        samples.removeAll(keepingCapacity: true)
        if median <= target * 1.15 && late <= 0.25 { return nil } // holding
        if allowScale && tier < Governor.tiers.count - 1 { tier += 1; return .scale }
        if fps > 30 { fps = 30; return .fps }
        return nil
    }
}
