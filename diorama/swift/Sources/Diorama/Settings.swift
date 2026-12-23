import Foundation

/// The saved settings (the web version's `localStorage` keys), with the command line's overrides for testing.
final class Settings {
    static let shared = Settings()
    private let defaults = UserDefaults.standard
    private let args = CommandLine.arguments

    private func value(after flag: String) -> String? {
        args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    }

    // `--camera` / `--mouse`, `--hud`, `--low-power`, `--fullres`, `--skin`, `--mode` and `--diag 27` override the
    // saved settings for testing.

    /// "camera", "mouse", or "" while the viewer has not been asked yet (the first launch asks, by starting the
    /// camera: macOS puts up its own question). A preview window or a snapshot never starts the camera unless
    /// `--camera` says so, so that testing cannot put the permission question up.
    var tracking: String {
        get {
            if args.contains("--camera") { return "camera" }
            if args.contains("--mouse") || args.contains("--preview") || args.contains("--snapshot") || args.contains("--render") { return "mouse" }
            return trackingOverride ?? defaults.string(forKey: "tracking") ?? ""
        }
        set { trackingOverride = nil; defaults.set(newValue, forKey: "tracking") }
    }
    var trackingOverride: String?

    /// The readout in the menu: where the eye is and what is steering it.
    var hud: Bool {
        get { args.contains("--hud") || defaults.bool(forKey: "hud") }
        set { defaults.set(newValue, forKey: "hud") }
    }

    static let skins = ["theatre", "office", "computer", "box"]

    /// What lives behind the glass.
    var skin: String {
        get {
            if let q = skinOverride ?? value(after: "--skin"), Settings.skins.contains(q) { return q }
            let saved = defaults.string(forKey: "scene") ?? "theatre"
            return Settings.skins.contains(saved) ? saved : "theatre"
        }
        set { skinOverride = newValue; defaults.set(newValue, forKey: "scene") }
    }
    private var skinOverride: String?

    /// Each skin's own mood or chapter: the computer's lighting, the office's night, the theatre's scene.
    var ledMode: String {
        get {
            if !modeOverridden, let q = value(after: "--mode") { return q }
            return defaults.string(forKey: "mode.\(skin)") ?? ""
        }
        set { modeOverridden = true; defaults.set(newValue, forKey: "mode.\(skin)") }
    }
    private var modeOverridden = false

    /// Never draw fewer pixels to hold the frame rate.
    var fullRes: Bool {
        get { args.contains("--fullres") || defaults.bool(forKey: "fullRes") }
        set { defaults.set(newValue, forKey: "fullRes") }
    }

    /// 30 frames a second, no multisampling, no ambient occlusion, and the scenes' own savings.
    var lowPower: Bool {
        get { args.contains("--low-power") || defaults.bool(forKey: "lowPower") }
        set { defaults.set(newValue, forKey: "lowPower") }
    }

    /// A click on the empty desktop is a knock on the glass.
    var clickToKnock: Bool {
        get { defaults.object(forKey: "clickToKnock") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "clickToKnock") }
    }

    /// `--diag inches`: the display's diagonal, for a display that does not report its size (and for test renders).
    var diagonalOverride: Double? {
        guard let v = value(after: "--diag").flatMap(Double.init), v > 5, v < 120 else { return nil }
        return v
    }

    // Calibration: a correction to the camera's focal length, and to where the lens is taken to be.
    var focalScale: Double {
        get { (defaults.object(forKey: "focalScale") as? Double).flatMap { $0 > 0 ? $0 : nil } ?? 1 }
        set { defaults.set(newValue, forKey: "focalScale") }
    }
    var camFixX: Double {
        get { defaults.double(forKey: "camFixX") }
        set { defaults.set(newValue, forKey: "camFixX") }
    }
    var camFixY: Double {
        get { defaults.double(forKey: "camFixY") }
        set { defaults.set(newValue, forKey: "camFixY") }
    }

    var framesPerSecond: Int { lowPower ? 30 : 60 }
}
