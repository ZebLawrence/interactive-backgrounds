import Foundation

// Hangar — Frame-rate governor (Ruling R17): a steady 60, or a steady 30 when 60 can't hold. Pure.
// As the web version's governor.js.
//
// The owner chose sharpness over frame rate, so resolution never moves; only the frame rate does. Two signals:
// - intervals: the delivered time between rendered frames while trying for 60. A share of them well past the
//   frame budget means vsyncs are being missed (the real symptom, whatever the cause).
// - probes: about once a second while at 30 the app times one frame end to end (the GPU drained before and
//   after), which is the frame's full cost and the only way to see headroom for a climb. Never at 60: draining
//   the GPU there makes a near-budget frame miss its vsync, a periodic stutter on a machine that holds 60, and
//   late frames already show in the intervals (wantsProbe).
// It drops to 30 on either signal and climbs back only when the probes show clear headroom (under fastMs, well
// below slowMs) for a while, and after a cooldown that doubles each time a climb fails soon after, so it never
// flaps between the two.

struct GovernorOptions {
    var window = 60 // intervals looked at (one second at 60)
    var missFactor = 1.35 // an interval past 1.35x the 60 fps budget (22.5 ms) is a missed frame
    var missShare = 0.25 // a quarter of the window missed -> drop
    var gapMs = 250.0 // longer gaps are a hidden tab or a debugger pause, not slowness
    var probes = 5 // probes looked at (their median)
    var slowMs = 15.0 // probe median over this at 60 -> drop
    var fastMs = 11.0 // probe median under this at 30 -> may climb
    var cooldown = 8.0 // s at 30 before the first climb
    var maxCooldown = 240.0 // s
    var flapWindow = 30.0 // s: a drop this soon after a climb doubles the cooldown
    var probeEvery = 1.0 // s between probes at 30 (none at 60)
}

let GOVERNOR = GovernorOptions()

private func median(_ a: [Double]) -> Double {
    let s = a.sorted()
    let n = s.count
    return n % 2 == 1 ? s[(n - 1) / 2] : 0.5 * (s[n / 2 - 1] + s[n / 2])
}

final class FrameGovernor {
    let o: GovernorOptions
    private(set) var fps = 60
    private(set) var cooldown: Double
    private(set) var upAt = -Double.infinity // time of the last climb to 60
    private(set) var nextUp = 0.0 // earliest time a climb is allowed
    private(set) var reason = "start"
    private var intervals: [Double] = []
    private var probeMs: [Double] = []
    private var probeAt = 0.0 // earliest time (s) of the next probe

    init(_ opts: GovernorOptions = GOVERNOR) {
        o = opts
        cooldown = opts.cooldown
    }

    /// Whether the frame at time t (s) should be timed end to end (and then fed to probe). Only at 30: at 60 the
    /// GPU drain itself could make the frame miss vsync, and the intervals are the signal there. `synced` (the
    /// stats overlay drains the GPU every frame anyway, so it feeds no intervals) probes at either rate.
    func wantsProbe(_ t: Double, _ synced: Bool = false) -> Bool {
        if (fps != 30 && !synced) || t < probeAt { return false }
        probeAt = t + o.probeEvery
        return true
    }

    /// Forget the recent samples (after a sleep, a mode change or a pause); the current rate stays.
    func reset() { intervals.removeAll(keepingCapacity: true); probeMs.removeAll(keepingCapacity: true) }

    /// The delivered time (ms) between two rendered frames, at time t (s). Only counts while trying for 60.
    @discardableResult func interval(_ ms: Double, _ t: Double) -> Int {
        if fps != 60 || !ms.isFinite || ms <= 0 || ms > o.gapMs { return fps }
        intervals.append(ms)
        if intervals.count > o.window { intervals.removeFirst() }
        if intervals.count == o.window {
            let limit = o.missFactor * (1000.0 / 60)
            let missed = intervals.reduce(0) { $0 + ($1 > limit ? 1 : 0) }
            let n = intervals.count
            if Double(missed) >= o.missShare * Double(n) { drop(t, "\(missed)/\(n) frames late") }
        }
        return fps
    }

    /// One frame's full measured cost (ms) at time t (s).
    @discardableResult func probe(_ ms: Double, _ t: Double) -> Int {
        if !ms.isFinite || ms < 0 { return fps }
        probeMs.append(ms)
        if probeMs.count > o.probes { probeMs.removeFirst() }
        if probeMs.count < o.probes { return fps }
        let m = median(probeMs)
        if fps == 60 && m > o.slowMs { drop(t, String(format: "frame %.1f ms", m)) }
        else if fps == 30 && m < o.fastMs && t >= nextUp { climb(t, String(format: "frame %.1f ms", m)) }
        return fps
    }

    func drop(_ t: Double, _ why: String) {
        // A climb that failed soon after: wait twice as long before the next try.
        cooldown = t - upAt < o.flapWindow ? min(o.maxCooldown, cooldown * 2) : o.cooldown
        fps = 30
        nextUp = t + cooldown
        reason = why
        reset()
    }

    func climb(_ t: Double, _ why: String) {
        fps = 60
        upAt = t
        reason = why
        reset()
    }

    /// A one-line state for the `--stats` log.
    func describe(_ t: Double) -> String {
        if fps == 60 { return "60 (\(reason))" }
        let wait = max(0, nextUp - t)
        return "30 (\(reason)\(wait > 0 ? String(format: "; retry in %.0f s", wait) : ""))"
    }
}
