import Foundation

/// What the scene reads each step (the web version's `settings.emergency` and `settings.lowPower`).
struct SceneSettings {
    var emergency = false
    var lowPower = false
}

final class Settings {
    static let shared = Settings()
    private let defaults = UserDefaults.standard

    /// Emergency Power: the main lights out, the red emergency lamps on.
    var emergency: Bool {
        get { emergencyOverride ?? defaults.bool(forKey: "emergency") }
        set { emergencyOverride = nil; defaults.set(newValue, forKey: "emergency") }
    }

    /// Low Power (Ruling R26): 30 frames a second, no ambient occlusion, two shadow-casting lamps instead of
    /// four, and no more than about 1920x1080 pixels in all. 4x MSAA stays, as in the web version: at that size
    /// it is cheap, and the far grating's alpha to coverage needs the samples.
    var lowPower: Bool {
        get { lowPowerOverride ?? defaults.bool(forKey: "lowPower") }
        set { lowPowerOverride = nil; defaults.set(newValue, forKey: "lowPower") }
    }

    /// Set from the command line (`--emergency` / `--noemergency`, `--low-power`), as the web version's
    /// `?emergency` / `?noemergency` and `?lowpower`, for testing without changing the saved settings.
    var emergencyOverride: Bool?
    var lowPowerOverride: Bool?

    var scene: SceneSettings { SceneSettings(emergency: emergency, lowPower: lowPower) }

    /// `--seed N` (the web version's `?seed=N`): the same tour, props and quirks every time.
    static let seedOverride: UInt32? = {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--seed"), i + 1 < args.count, let v = Double(args[i + 1]), v.isFinite else { return nil }
        return UInt32(truncatingIfNeeded: Int64(v))
    }()

    static func newSeed() -> UInt32 { UInt32.random(in: 0...UInt32.max) }

    /// Low Power's pixel ratio: native, but no more than about 1920x1080 pixels in all (app.js lowPowerRatio).
    static func lowPowerRatio(_ w: Double, _ h: Double, _ dpr: Double) -> Double {
        if !(w > 0 && h > 0 && dpr > 0) { return 1 }
        return min(1, ((1920.0 * 1080) / (w * h * dpr * dpr)).squareRoot()) * dpr
    }
}
