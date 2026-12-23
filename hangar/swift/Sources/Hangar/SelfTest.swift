import Foundation

/// `Hangar --selftest [path/to/e1m1.json]`: the pure modules checked against the values the web version's tests
/// (`hangar/tests/*.test.mjs`) expect. Each group of modules adds its checks in an extension
/// (`SelfTest+Core.swift` and so on); `run` calls them all and exits non-zero if any failed.
enum SelfTest {
    nonisolated(unsafe) static var passed = 0
    nonisolated(unsafe) static var failed = 0
    nonisolated(unsafe) static var group = ""

    static func section(_ name: String) { group = name }

    static func check(_ what: String, _ ok: Bool) {
        if ok { passed += 1 } else { failed += 1; print("FAIL [\(group)] \(what)") }
    }

    static func close(_ what: String, _ a: Double, _ b: Double, _ eps: Double = 1e-9) {
        check("\(what): \(a) vs \(b)", abs(a - b) <= eps)
    }

    static func equal<T: Equatable>(_ what: String, _ a: T, _ b: T) {
        check("\(what): \(a) vs \(b)", a == b)
    }

    /// The level file: the argument after `--selftest`, the app bundle's copy, or the repository's.
    static func levelURL() -> URL {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--selftest"), i + 1 < args.count, !args[i + 1].hasPrefix("--") { return URL(fileURLWithPath: args[i + 1]) }
        if let u = Bundle.main.url(forResource: "e1m1", withExtension: "json") { return u }
        return URL(fileURLWithPath: "hangar/html/data/e1m1.json")
    }

    static func loadTestLevel() -> Level {
        guard let l = loadLevel(url: levelURL()) else { fatalError("Hangar: --selftest: can't read \(levelURL().path)") }
        return l
    }

    static func summary() -> Int32 {
        print("selftest: \(passed) passed, \(failed) failed")
        return failed == 0 ? 0 : 1
    }
}
