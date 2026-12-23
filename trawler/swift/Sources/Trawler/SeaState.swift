import Foundation

// The weather (seastate.js). One number, `sea` in 0..1, and everything that follows from it.
//
// Left alone the weather is a slow random walk with a memory (an Ornstein-Uhlenbeck process) about
// a background level that itself wanders, plus the occasional front: a front is a shove toward a
// new level over a quarter of an hour or so, with the wind backing or veering as it passes. That
// is roughly how a day at sea actually goes — long stretches of not much, then a change that you
// can see coming — and it means the scene really does run from calm to stormy and back while you
// watch, without ever jumping.
//
// Pinning a sea state from the menu eases to it over half a minute rather than snapping, so a
// change of mode still looks like weather.

enum WEATHER {
    /// Seconds of scene time for the random walk to forget where it was. A quarter of an hour of
    /// wall time: long enough that the sea has a mood, short enough that a sitting sees it change.
    static let memory = 540.0
    /// How far the walk wanders either side of the background, as a share of the 0..1 scale.
    static let spread = 0.26
    /// Seconds between fronts, on average, and how long one takes to pass.
    static let frontEvery = 900.0
    static let frontLength = 420.0
    /// How fast a pinned sea state is reached.
    static let pinTau = 26.0
    /// The wind turns slowly; a front turns it faster. rad/s of ordinary wandering.
    static let windTurn = 0.0022
}

/// Everything the rest of the scene reads off the weather.
struct Derived {
    var sea: Double
    var u10: Double
    var fetch: Double
    var hs: Double
    var peakPeriod: Double
    var choppiness: Double
    var whitecap: Double
    var cloudCover: Double
    var cloudBase: Double
    var cloudThick: Double
    var cloudDark: Double
    var haze: Double
    var hazeFar: Double
    var spray: Double
    var rainChance: Double
}

func derive(_ sea: Double) -> Derived {
    let s = clamp01(sea)
    let u10 = OceanSpec.seaToWind(s)
    let fetch = OceanSpec.seaToFetch(s)
    let hs = OceanSpec.significantHeight(u10, fetch)
    return Derived(
        sea: s,
        u10: u10,
        fetch: fetch,
        hs: hs,
        peakPeriod: TAUd / OceanSpec.peakOmega(u10, fetch),
        choppiness: OceanSpec.choppiness(s),
        whitecap: OceanSpec.whitecapCoverage(u10),
        // Cloud: a fine day is a few fair-weather cumulus with a high base; a gale is a low, dark,
        // nearly unbroken deck with scud under it.
        cloudCover: lerp(0.14, 0.97, pow(s, 0.72)),
        cloudBase: lerp(1150, 260, smoothstep(0.1, 0.95, s)),
        cloudThick: lerp(520, 2200, pow(s, 0.8)),
        cloudDark: smoothstep(0.25, 0.9, s),
        // Haze: spray and spindrift fill the air as it blows, so the islands close in.
        haze: lerp(1.0, 4.2, pow(s, 1.4)),
        hazeFar: lerp(26000, 5200, pow(s, 0.9)),
        // Spray off the crests starts at about force 6 and is continuous by force 9.
        spray: smoothstep(0.42, 0.95, s),
        // Rain comes with the worst of it, but not always.
        rainChance: smoothstep(0.55, 1.0, s))
}

final class Weather {
    private struct Front { var from: Double, to: Double, t: Double, length: Double, veer: Double }

    let rng: Rng
    var background: Double
    var walk = 0.0
    private(set) var sea: Double
    private(set) var pinned: Double?
    var time = 0.0
    private var nextFront: Double
    private var front: Front?
    /// The wind blows from somewhere and keeps roughly to it; the swell is older and comes from
    /// wherever the last blow was, which is usually not the same quarter.
    var windDir: Double
    var windTarget: Double
    var swell: Swell
    private(set) var derived: Derived

    /// `pinned`: a sea state to hold, or nil to let it drift.
    init(_ rng: Rng, pinned: Double? = nil) {
        self.rng = rng
        background = pinned ?? rng.range(0.1, 0.5)
        sea = pinned ?? background
        self.pinned = pinned
        nextFront = rng.range(0.3, 1.2) * WEATHER.frontEvery
        windDir = rng.range(0, TAUd)
        windTarget = windDir
        // (Argument order as the web version draws them: height, the direction's two draws, the coin, period, spread.)
        let height = rng.range(0.3, 1.1)
        let off = rng.range(-1.4, 1.4)
        let side = rng.coin() ? Double.pi * 0.55 : -Double.pi * 0.55
        let period = rng.range(8.5, 13.5)
        let spread = rng.range(16, 34)
        swell = Swell(height: height, dirRad: windDir + off + side, periodS: period, spread: spread)
        derived = derive(sea)
    }

    /// Pins the sea state (it eases there), or lets the weather drift again with nil.
    func pin(_ value: Double?) {
        pinned = value.map(clamp01)
        if let p = pinned {
            front = nil
            background = p
        }
    }

    /// Jumps straight to a sea state, for a reseed or a test.
    func set(_ value: Double) {
        sea = clamp01(value)
        walk = 0
        background = sea
        derived = derive(sea)
    }

    @discardableResult func step(_ dt: Double) -> Derived {
        time += dt
        if let p = pinned {
            sea = approach(sea, p, WEATHER.pinTau, dt)
        } else {
            // The background drifts very slowly indeed; the walk hangs off it with a memory.
            background = clamp(background + rng.normal() * dt * 0.0016, 0.05, 0.85)
            let decay = exp(-dt / WEATHER.memory)
            let sigma = WEATHER.spread * max(1 - decay * decay, 0).squareRoot()
            walk = walk * decay + rng.normal() * sigma
            var target = background + walk

            // Fronts.
            if front == nil && time > nextFront {
                let to = clamp01(rng.coin(0.55)
                    ? background + rng.range(0.2, 0.5)
                    : background - rng.range(0.15, 0.35))
                let length = WEATHER.frontLength * rng.range(0.7, 1.5)
                let veer = rng.range(-1, 1) * 1.1
                front = Front(from: background, to: to, t: 0, length: length, veer: veer)
            }
            if var f = front {
                f.t += dt
                let p = clamp01(f.t / f.length)
                let ease = p * p * (3 - 2 * p)
                target = lerp(f.from, f.to, ease) + walk * (1 - ease * 0.5)
                windTarget += f.veer * dt / f.length
                front = f
                if p >= 1 {
                    background = f.to
                    front = nil
                    nextFront = time + WEATHER.frontEvery * rng.range(0.6, 1.8)
                }
            }
            sea = clamp01(approach(sea, clamp01(target), 40, dt))
        }

        // The wind wanders, and a dying sea leaves its swell behind.
        windTarget += (rng.next() - 0.5) * WEATHER.windTurn * dt * 60
        windDir += angleDiff(windDir, windTarget) * (1 - exp(-dt / 90))
        derived = derive(sea)
        // The swell remembers the biggest sea of the last while, and decays slowly after it.
        let seaSwell = derived.hs * 0.33
        swell.height = seaSwell > swell.height
            ? approach(swell.height, seaSwell, 220, dt)
            : approach(swell.height, seaSwell, 1800, dt)
        swell.periodS = approach(swell.periodS, clamp(derived.peakPeriod * 1.45, 8, 15), 900, dt)
        return derived
    }

    /// How much the sea has changed since the spectrum was last built, as a fraction.
    func driftSince(_ sea: Double, _ swellHeight: Double) -> Double {
        abs(self.sea - sea) + abs(swell.height - swellHeight) * 0.3
    }
}
