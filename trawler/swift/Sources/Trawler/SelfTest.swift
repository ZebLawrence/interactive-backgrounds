import Foundation
import simd

/// `Trawler --selftest`: a handful of the web version's own checks (trawler/tests/*.test.mjs) run
/// against the Swift ports of the pure-maths modules, a few numbers the web version prints for
/// `?seed=7&noon&moderate` (the seeded streams have to agree digit for digit, or the two would not be
/// in the same waters), and the one check only the GPU can answer: is the sea it draws the sea the
/// hull rides?
enum SelfTest {
    private final class FlatSea: SeaSurface {
        var time = 0.0
        var seaLevel: Double? { nil }
        var windDirection: Double? { nil }
        func sample(_ x: Double, _ z: Double, _ t: Double) -> (h: Double, sx: Double, sz: Double) { (0, 0, 0) }
    }

    static func run() -> Bool {
        var failed = 0
        func check(_ ok: Bool, _ what: String) {
            print((ok ? "ok    " : "FAIL  ") + what)
            if !ok { failed += 1 }
        }
        func near(_ a: Double, _ b: Double, _ tol: Double) -> Bool { abs(a - b) <= tol }

        // fft.test.mjs
        check(Fft.bitReverse(0b0001, 4) == 0b1000 && Fft.bitReverse(0b1011, 4) == 0b1101 && Fft.bitReverse(255, 8) == 255, "bit reversal")
        for n in [4, 8, 16] {
            // A field with no symmetry at all, so nothing can cancel a mistake.
            var f = [Float](repeating: 0, count: n * n * 2)
            var seed: Int32 = 1
            for i in f.indices {
                seed = (seed &* 1103515245 &+ 12345) & 0x7fffffff
                f[i] = Float(Double(seed) / Double(0x7fffffff) - 0.5)
            }
            let fast = Fft.ifft2(f, n), slow = Fft.directIfft2(f, n)
            var worst = 0.0
            for i in fast.indices { worst = max(worst, abs(Double(fast[i]) - slow[i])) }
            check(worst < 1e-3, String(format: "the butterfly transform equals a direct one, n = %d (worst %.2g)", n, worst))
        }
        do {
            // An imaginary amplitude gives -sin, not +sin, if the exponent's sign is wrong.
            let n = 8
            var f = [Float](repeating: 0, count: n * n * 2)
            f[(0 * n + 1) * 2 + 1] = 1
            let out = Fft.ifft2(f, n)
            var worst = 0.0
            for m in 0..<n { worst = max(worst, abs(Double(out[m * 2]) + sin(2 * Double.pi * Double(m) / Double(n)))) }
            check(worst < 1e-5, "the transform uses the plus sign the ocean assumes")
        }

        // oceanspec.test.mjs
        let k100 = 2 * Double.pi / 100
        check(near(2 * Double.pi / OceanSpec.dispersion(k100), 8.0, 0.05) && near(OceanSpec.phaseSpeed(k100), 12.49, 0.05), "deep-water dispersion matches the textbook")
        check(near(OceanSpec.seaToWind(0), 2, 0.005) && near(OceanSpec.seaToWind(1), 20, 0.005), "the sea scale runs from 2 to 20 m/s")
        let hs0 = OceanSpec.significantHeight(OceanSpec.seaToWind(0), OceanSpec.seaToFetch(0))
        let hs1 = OceanSpec.significantHeight(OceanSpec.seaToWind(1), OceanSpec.seaToFetch(1))
        check(hs0 < 0.2 && hs1 > 4 && hs1 < 9, String(format: "significant height: calm %.2f m, storm %.2f m", hs0, hs1))
        check(OceanSpec.whitecapCoverage(4) == 0 && OceanSpec.whitecapCoverage(20) > 0.1, "whitecaps follow the wind")

        // boat.test.mjs
        let p = hullProperties()
        check(p.displacement > 170e3 && p.displacement < 240e3 && p.gm > 0.45 && p.gm < 1.1,
              String(format: "the station table describes a real 22 m trawler (%.0f t, GM %.2f m)", p.displacement / 1000, p.gm))
        let still = Boat(FlatSea(), Rng(1))
        for _ in 0..<3000 { still.integrate(1.0 / 120, true) }
        check(abs(still.position.y) < 0.06 && abs(still.roll) < 1e-3 && abs(still.pitch) < 1e-3,
              String(format: "she floats at her marks in still water (%.3f m)", still.position.y))
        let r = rollDecay(Boat(FlatSea(), Rng(1)), seconds: 90)
        check(r.period > 5 && r.period < 9.5 && r.decay > 0.25 && r.decay < 0.8, String(format: "roll period %.2f s, two cycles leave %.2f", r.period, r.decay))

        // scene.js
        check(near(targetExposure(1, 0), pow(2.5, 0.62), 1e-12) && targetExposure(0, 0) == 1000 && targetExposure(1e6, 1e6) == 0.8, "the exposure's power law and its limits")

        // Against the web version at ?seed=7&noon&moderate (read from window.trawler in a browser).
        Settings.shared.seaOverride = "moderate"
        Settings.shared.timeOverride = "noon"
        let scene = Trawler(width: 640, height: 400, pixelRatio: 1, settings: Settings.shared, seed: 7)
        check(scene.sky.dayOfYear == 284, "seed 7 sails on day \(Int(scene.sky.dayOfYear)) of the year (web: 284)")
        let sun = scene.sky.sunDir
        check(near(sun.x, 0, 1e-9) && near(sun.y, 0.35318105184230075, 1e-9) && near(sun.z, 0.9355549928355714, 1e-9),
              String(format: "the noon sun is at (%.6f, %.6f, %.6f) (web: 0, 0.353181, 0.935555)", sun.x, sun.y, sun.z))
        check(near(scene.ocean.hs, 1.3138177575343335, 1e-9) && scene.ocean.components.count == 460,
              String(format: "the sea: Hs %.10f m, %d components (web: 1.3138177575, 460)", scene.ocean.hs, scene.ocean.components.count))
        if let c = scene.ocean.components.first {
            check(near(c.kx, 0.039883500485026674, 1e-12) && near(c.amp, 0.05527858446000702, 1e-9) && near(c.phase, -3.06526725912571, 1e-6),
                  String(format: "her first wave: kx %.9f, amp %.9f, phase %.6f (web: 0.039883500, 0.055278584, -3.065267)", c.kx, c.amp, c.phase))
        }
        // The land: the baked field read back, against the web's depthAt at the same points (the two
        // GPUs do not round alike, so to a few centimetres).
        let points: [(Double, Double, Double)] = [(0, 0, 216.25755310058594), (500, 0, 21.682561069726944), (0, 500, 237.03335678577423),
                                                  (-1500, 800, 83.68798452615738), (3000, -2000, 76.40753952413797)]
        for (x, z, web) in points {
            let d = scene.terrain.depthAt(x, z)
            check(near(d, web, 0.5), String(format: "depth at (%.0f, %.0f): %.3f m (web: %.3f)", x, z, d, web))
        }

        // The sea on the GPU against the sum the hull rides (ocean.js: verify).
        if let cb = GPU.shared.queue.makeCommandBuffer() {
            scene.step(1.0 / 60, Pointer(), Settings.shared)
            scene.encodeSimulation(cb)
            cb.commit()
            cb.waitUntilCompleted()
            let v = scene.ocean.verify()
            check(v.worstError < 0.02 * max(v.rmsHeight, 0.05),
                  String(format: "the sea drawn is the sea she rides: worst %.4f m, mean %.4f m of an RMS height of %.3f m, %d components",
                         v.worstError, v.meanError, v.rmsHeight, v.components))
        }
        print(failed == 0 ? "all checks passed" : "\(failed) check(s) failed")
        return failed == 0
    }
}
