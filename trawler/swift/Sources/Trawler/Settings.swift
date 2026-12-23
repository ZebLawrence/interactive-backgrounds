import Foundation

/// The menu's settings (app.js: Settings), saved in the user defaults; the command line overrides
/// them for testing each mode without changing what is saved, as the web version's URL flags do.
final class Settings {
    static let shared = Settings()
    private let defaults = UserDefaults.standard
    private let args = CommandLine.arguments

    static let seaModes = ["drift", "calm", "moderate", "rough", "storm"]
    static let timeModes = ["cycle", "dawn", "noon", "dusk", "night"]
    /// Where each pinned clock sits in the day (0 = midnight). Dawn and dusk are picked per date.
    static let timeAt: [String: Double] = ["dawn": 0.24, "noon": 0.5, "dusk": 0.80, "night": 0.02]
    /// Where each pinned sea state sits on the 0..1 scale.
    static let seaAt: [String: Double] = ["calm": 0.06, "moderate": 0.34, "rough": 0.62, "storm": 0.93]

    // Flags override the saved settings: `--calm`, `--moderate`, `--rough`, `--storm`; `--dawn`,
    // `--noon`, `--dusk`, `--night`; `--rain` / `--norain`; `--red`; `--low-power`.
    var seaOverride: String?
    var timeOverride: String?
    var rainOverride: Bool?
    var redOverride: Bool?
    var lowPowerOverride: Bool?
    /// Raw numeric pins, for stepping through the whole range in a test: `--sea 0..1`, `--time 0..1`.
    var seaValue: Double?
    var timeValue: Double?

    private init() {
        func number(_ flag: String) -> Double? {
            args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil }
        }
        seaOverride = Settings.seaModes.first { $0 != "drift" && args.contains("--" + $0) }
        timeOverride = Settings.timeModes.first { $0 != "cycle" && args.contains("--" + $0) }
        rainOverride = args.contains("--rain") ? true : (args.contains("--norain") ? false : nil)
        redOverride = args.contains("--red") ? true : nil
        lowPowerOverride = args.contains("--low-power") ? true : nil
        seaValue = number("--sea").map { min(max($0, 0), 1) }
        timeValue = number("--time").map { $0 - floor($0) }
    }

    var seaMode: String {
        get { seaOverride ?? defaults.string(forKey: "seaMode") ?? "drift" }
        set { seaOverride = nil; seaValue = nil; defaults.set(newValue, forKey: "seaMode") }
    }

    var timeMode: String {
        get { timeOverride ?? defaults.string(forKey: "timeMode") ?? "cycle" }
        set { timeOverride = nil; timeValue = nil; defaults.set(newValue, forKey: "timeMode") }
    }

    var rain: Bool {
        get { rainOverride ?? defaults.bool(forKey: "rain") }
        set { rainOverride = nil; defaults.set(newValue, forKey: "rain") }
    }

    /// Red night lighting in the wheelhouse.
    var redLight: Bool {
        get { redOverride ?? defaults.bool(forKey: "redLight") }
        set { redOverride = nil; defaults.set(newValue, forKey: "redLight") }
    }

    /// Render at 30 fps without multisampling or the contact shadows, to save battery.
    var lowPower: Bool {
        get { lowPowerOverride ?? defaults.bool(forKey: "lowPower") }
        set { lowPowerOverride = nil; defaults.set(newValue, forKey: "lowPower") }
    }

    /// Clicking on an empty part of the desktop works a control or alters course.
    var clickToSteer: Bool {
        get { defaults.object(forKey: "clickToSteer") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "clickToSteer") }
    }

    /// The clock the scene should start on: a pinned mode, a raw `--time`, or a point in the morning.
    var startTime: Double {
        if let t = timeValue { return t }
        let m = timeMode
        return m == "cycle" ? 0.28 : (Settings.timeAt[m] ?? 0.28)
    }

    /// The sea state the scene should start on, or nil to let the weather drift.
    var startSea: Double? {
        if let s = seaValue { return s }
        let m = seaMode
        return m == "drift" ? nil : Settings.seaAt[m]
    }

    /// Does the clock run (the "Full day and night" mode, with no raw pin)?
    var clockRuns: Bool { timeMode == "cycle" && timeValue == nil }

    var framesPerSecond: Int { lowPower ? 30 : 60 }
}
