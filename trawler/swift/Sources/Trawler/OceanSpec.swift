import Foundation

// The wave spectrum: the oceanography the sea is built from (oceanspec.js). Pure maths.
//
// One number drives the whole sea: the wind at ten metres, U10. From it come the peak frequency,
// the significant wave height, how short-crested the sea is, how steep the crests get and how much
// of it is breaking. The shape is JONSWAP (Hasselmann et al. 1973), the North Sea fit that is still
// the standard for a fetch-limited wind sea, with a Mitsuyasu-style directional spread that is
// narrow at the peak and wide either side of it — which is why a real sea looks like a confusion of
// crests rather than a corduroy of parallel rollers.
//
// A swell train from another quarter is always added. At sea there is nearly always one: it is what
// makes a flat calm still heave, and what makes a beam sea uncomfortable.
//
// The surface is built as the inverse Fourier transform of a field of complex amplitudes h0(k). For
// a grid cell of area dkx*dkz carrying a directional variance density Psi(k):
//
//     h0(k) = 0.5 * (xi_r + i*xi_i) * sqrt( Psi(k) * dkx * dkz ),   xi ~ N(0, 1)
//
// which makes the surface variance come out as the integral of Psi, i.e. (Hs/4)^2. The amplitudes
// are then scaled once so the three cascades together hit exactly that, which is the one number a
// reader can check against a weather forecast.

let G_ACCEL = 9.81
/// The wavenumber where surface tension starts to matter: 2*pi/1.7 cm.
let K_CAPILLARY = 370.0

/// The step the render origin moves in. Every cascade size divides it.
let ORIGIN_STEP = 2048.0
let FFT_N = 256

struct CascadeSpec {
    var size: Double
    var kLow: Double
    var kHigh: Double
}

struct Wind {
    var u10: Double
    var fetch: Double
    var dirRad: Double
}

/// A long train from elsewhere.
struct Swell {
    var height: Double
    var dirRad: Double
    var periodS: Double
    var spread: Double = 24
}

/// One travelling wave of the hull's sea: amp * cos(kx*x + kz*z + dir*omega*t + phase).
struct WaveComponent {
    var kx: Double, kz: Double, k: Double, omega: Double, amp: Double, phase: Double, dir: Double
}

struct BuiltCascade {
    /// (h0.re, h0.im, conj(h0(-k)).re, conj(h0(-k)).im) per texel.
    var data: [Float]
    var variance: Double
    var meanSquareSlope: Double
}

struct BuiltSea {
    var cascades: [BuiltCascade]
    var hs: Double
    var variance: Double
    var meanSquareSlope: Double
}

enum OceanSpec {
    /// Deep-water dispersion with the capillary term. Below about 2 cm, waves are ruled by surface
    /// tension rather than gravity and travel faster than gravity alone would have them; the smallest
    /// cascade is right in that range.
    static func dispersion(_ k: Double) -> Double { (G_ACCEL * k * (1 + pow(k / K_CAPILLARY, 2))).squareRoot() }

    /// Phase speed, for the wake and for how fast the foam drifts.
    static func phaseSpeed(_ k: Double) -> Double { dispersion(k) / max(k, 1e-6) }

    // MARK: - The sea state scale

    /// The scene's single 0..1 sea knob, as a wind speed at 10 m. 2 m/s is a glassy morning (Douglas 1)
    /// and 20 m/s is a strong gale (Douglas 7, Beaufort 8-9): the range a working boat would be out in.
    /// The curve is quadratic-ish so most of the slider is spent in the interesting middle.
    static func seaToWind(_ sea: Double) -> Double {
        let s = min(max(sea, 0), 1)
        return 2 + 18 * (0.35 * s + 0.65 * s * s)
    }

    /// Fetch in metres: in among islands the wind never has far to work, which keeps the sea short.
    static func seaToFetch(_ sea: Double) -> Double {
        let s = min(max(sea, 0), 1)
        return 12000 + 160000 * s
    }

    /// JONSWAP peak angular frequency for a wind speed and fetch.
    static func peakOmega(_ u10: Double, _ fetch: Double) -> Double {
        22 * pow(G_ACCEL * G_ACCEL / (max(u10, 0.5) * max(fetch, 100)), 1.0 / 3)
    }

    /// JONSWAP's Phillips constant for a wind speed and fetch.
    static func jonswapAlpha(_ u10: Double, _ fetch: Double) -> Double {
        0.076 * pow((u10 * u10) / (max(fetch, 100) * G_ACCEL), 0.22)
    }

    /// The JONSWAP one-dimensional variance density S(omega), in m^2 s. gamma 3.3 is the North Sea mean:
    /// it sharpens the peak against a plain Pierson-Moskowitz sea, which is what a fetch-limited wind
    /// sea really does.
    static func jonswap(_ omega: Double, _ u10: Double, _ fetch: Double, gamma: Double = 3.3) -> Double {
        if !(omega > 0) { return 0 }
        let wp = peakOmega(u10, fetch)
        let alpha = jonswapAlpha(u10, fetch)
        let sigma = omega <= wp ? 0.07 : 0.09
        let r = exp(-pow(omega - wp, 2) / (2 * sigma * sigma * wp * wp))
        return (alpha * G_ACCEL * G_ACCEL / pow(omega, 5)) * exp(-1.25 * pow(wp / omega, 4)) * pow(gamma, r)
    }

    /// Significant wave height from the spectrum: Hs = 4 * sqrt(m0). Integrated numerically over the
    /// frequencies that matter, which is the honest way to get the number a forecast would quote.
    static func significantHeight(_ u10: Double, _ fetch: Double) -> Double {
        let wp = peakOmega(u10, fetch)
        var m0 = 0.0
        let lo = wp * 0.25, hi = wp * 8, n = 400
        for i in 0..<n {
            let w = lo + (hi - lo) * ((Double(i) + 0.5) / Double(n))
            m0 += jonswap(w, u10, fetch) * ((hi - lo) / Double(n))
        }
        return 4 * max(m0, 0).squareRoot()
    }

    /// Mitsuyasu's directional spreading exponent: narrow at the peak, broad away from it. A big `s`
    /// means long parallel crests; a small one means a short, confused sea.
    static func spreadExponent(_ omega: Double, _ wp: Double, _ u10: Double) -> Double {
        let sp = 11.5 * pow(G_ACCEL / (max(u10, 0.5) * wp), 2.5)
        return omega <= wp ? sp * pow(omega / wp, 5) : sp * pow(omega / wp, -2.5)
    }

    /// The natural logarithm of the gamma function (Lanczos, g = 7): good to about twelve digits.
    static func lgamma(_ x: Double) -> Double {
        let g = [
            0.99999999999980993, 676.5203681218851, -1259.1392167224028, 771.32342877765313,
            -176.61502916214059, 12.507343278686905, -0.13857109526572012, 9.9843695780195716e-6,
            1.5056327351493116e-7,
        ]
        if x < 0.5 { return log(Double.pi / sin(Double.pi * x)) - lgamma(1 - x) }
        let z = x - 1
        var a = g[0]
        let t = z + 7.5
        for i in 1..<9 { a += g[i] / (z + Double(i)) }
        return 0.5 * log(2 * Double.pi) + (z + 0.5) * log(t) - t + log(a)
    }

    /// The normalising constant of the cos^2s spreading: the integral of cos^2s(theta/2) over a full
    /// turn, which is 2 sqrt(pi) Gamma(s+1/2) / Gamma(s+1).
    ///
    /// This matters more than it looks. The exponent `s` runs from about 15 at the spectral peak down
    /// to under 1 in the tail, and the unnormalised integral runs from 0.9 to 3.1 over that range: the
    /// short waves come out three times too energetic, the whole spectrum is then scaled down to make
    /// the wave height right, and what is left is a sea with five times the slope variance Cox and Munk
    /// measured — which on screen is crumpled chrome foil rather than water.
    static func spreadNorm(_ s: Double) -> Double {
        let ss = min(max(s, 0.05), 40)
        return 2 * Double.pi.squareRoot() * exp(lgamma(ss + 0.5) - lgamma(ss + 1))
    }

    /// cos^2s spreading about `theta0`, normalised so it integrates to one over all directions.
    static func spreadWeight(_ theta: Double, _ theta0: Double, _ s: Double) -> Double {
        // The difference has to be wrapped into (-pi, pi] first. Without that, a wind blowing at 170
        // degrees gives no energy at all to waves running at -175, which are ten degrees away from it.
        var dt = (theta - theta0).truncatingRemainder(dividingBy: 2 * Double.pi)
        if dt > Double.pi { dt -= 2 * Double.pi }
        if dt <= -Double.pi { dt += 2 * Double.pi }
        let d = cos(0.5 * dt)
        // A negative cosine means more than 180 degrees away: no energy travels backwards into the wind.
        if d <= 0 { return 0 }
        return pow(d, 2 * min(s, 40)) / spreadNorm(s)
    }

    /// How steep the crests are allowed to get. Choppiness displaces water horizontally toward the
    /// crests; at zero the surface is a sum of sines, and at one the crests are drawn into the sharp
    /// ridges of a gale. Pushed too far the surface folds through itself, so it is capped.
    static func choppiness(_ sea: Double) -> Double {
        let s = min(max(sea, 0), 1)
        // Past about one the horizontal displacement folds the surface through itself everywhere rather
        // than only at breaking crests, which reads as white ribbons painted along every wave.
        return 0.45 + 0.52 * s
    }

    /// The slope variance of a wind-roughened sea, as Cox and Munk measured it from sun glitter
    /// photographs in 1954: 0.003 + 0.00512 U, for a clean sea. The cascades resolve most of this; the
    /// water shader adds whatever is left as roughness, which is what keeps a distant sea a soft sheen
    /// instead of a field of crawling white dots.
    static func coxMunkSlopeVariance(_ u10: Double) -> Double { 0.003 + 0.00512 * max(u10, 0) }

    /// How much of the sea is whitecapping, from the wind: nothing under about 6 m/s, a lot by 18.
    static func whitecapCoverage(_ u10: Double) -> Double {
        if u10 <= 5.5 { return 0 }
        // Monahan's power law, tamed: coverage goes as roughly the cube of the friction velocity.
        return min(0.0003 * pow(u10 - 5.5, 2.6), 0.42)
    }

    // MARK: - The cascades

    /// The three patches the sea is built from. Each carries only the band of wavenumbers it can
    /// resolve without aliasing, so they never beat against each other:
    ///
    /// 2048 m: the swell and the big wind waves, 16 m and longer.
    /// 256 m: the chop, 2 m to 16 m.
    /// 32 m: the ripple and the cat's paws, 25 cm to 2 m. Anything finer is roughness, not geometry.
    ///
    /// The sizes are powers of two on purpose. The scene runs for days and the boat covers hundreds of
    /// kilometres, which would eventually eat the precision of a 32-bit world position; the render
    /// origin therefore jumps in 2048 m steps, and because every patch size divides that, the sea's
    /// pattern is bit-for-bit unchanged across the jump. Picking sizes with no common factor (the usual
    /// advice, to stop the three patterns repeating together) would buy nothing here anyway: what
    /// repeats visibly is the largest patch on its own, and 2048 m is four repeats to the horizon.
    static let cascades = [
        CascadeSpec(size: 2048, kLow: 0, kHigh: 0.39),
        CascadeSpec(size: 256, kLow: 0.39, kHigh: 3.14),
        CascadeSpec(size: 32, kLow: 3.14, kHigh: 1e9),
    ]

    /// Builds the complex amplitudes h0(k) for one cascade as a flat RGBA array for a texture:
    /// (h0.re, h0.im, conj(h0(-k)).re, conj(h0(-k)).im) per texel. `normal` is a standard normal
    /// generator (seeded).
    static func buildCascade(_ cascade: CascadeSpec, _ n: Int, _ wind: Wind, _ swell: Swell, _ normal: () -> Double) -> BuiltCascade {
        var data = [Float](repeating: 0, count: n * n * 4)
        let L = cascade.size
        let dk = (2 * Double.pi) / L
        let wp = peakOmega(wind.u10, wind.fetch)
        let swellOmega = swell.periodS > 0 ? (2 * Double.pi) / swell.periodS : 0
        // The swell's variance, spread over a narrow band of wavenumbers round its own peak.
        let swellVar = pow(swell.height / 4, 2)
        var variance = 0.0
        var mss = 0.0

        // Every k must be decided before any texel is written, so that k and -k agree: the surface is
        // real only if h0(-k) is the conjugate partner of h0(k). Drawing both from one pass over the grid
        // and pairing them by index is what guarantees it.
        var re = [Float](repeating: 0, count: n * n), im = [Float](repeating: 0, count: n * n)
        var amp = [Float](repeating: 0, count: n * n)

        for z in 0..<n {
            // Indices run -n/2 .. n/2-1 so that k = 0 sits at texel (0, 0) after the usual wrap.
            let mz = z < n / 2 ? z : z - n
            for x in 0..<n {
                let mx = x < n / 2 ? x : x - n
                let i = z * n + x
                let kx = Double(mx) * dk, kz = Double(mz) * dk
                let k = (kx * kx + kz * kz).squareRoot()
                re[i] = Float(normal())
                im[i] = Float(normal())
                // The Nyquist row and column are their own conjugate partners, which makes them a special
                // case in every sum over the grid. They carry the least energy of anything here, so they are
                // simply left empty and every k then has a distinct partner.
                if x == n / 2 || z == n / 2 { amp[i] = 0; continue }
                if k < 1e-6 || k < cascade.kLow || k >= cascade.kHigh { amp[i] = 0; continue }
                let omega = dispersion(k)
                let theta = atan2(kz, kx)
                // The wind sea.
                let s = spreadExponent(omega, wp, wind.u10)
                let dirW = spreadWeight(theta, wind.dirRad, s)
                let dOmegaDk = (G_ACCEL * (1 + 3 * pow(k / K_CAPILLARY, 2))) / (2 * omega)
                var psi = (jonswap(omega, wind.u10, wind.fetch) * dirW * dOmegaDk) / k
                // The swell: a narrow Gaussian in frequency about its own period, from its own quarter.
                if swellOmega > 0 && swell.height > 0 {
                    let bw = swellOmega * 0.085
                    let gauss = exp(-pow(omega - swellOmega, 2) / (2 * bw * bw))
                    let dirS = spreadWeight(theta, swell.dirRad, swell.spread)
                    psi += (swellVar * gauss * dirS * dOmegaDk) / (k * bw * (2 * Double.pi).squareRoot()) * 0.5
                }
                if !(psi > 0) || !psi.isFinite { amp[i] = 0; continue }
                amp[i] = Float(0.5 * (psi * dk * dk).squareRoot())
            }
        }

        for z in 0..<n {
            for x in 0..<n {
                let i = z * n + x
                // The partner texel is -k, i.e. the index negated modulo n.
                let j = ((n - z) % n) * n + ((n - x) % n)
                let o = i * 4
                data[o] = Float(Double(amp[i]) * Double(re[i]))
                data[o + 1] = Float(Double(amp[i]) * Double(im[i]))
                // conj(h0(-k)): the same draw as the partner, with the imaginary part negated.
                data[o + 2] = Float(Double(amp[j]) * Double(re[j]))
                data[o + 3] = Float(-Double(amp[j]) * Double(im[j]))
                // The surface variance is the sum over every k of 2|h0(k)|^2, measured from what was really
                // drawn rather than from what the spectrum expected: with a narrow spectrum in a light wind
                // only a few cells carry anything, and the sampling error between the two is several per
                // cent. Scaling by the realised number is what makes the stated wave height true.
                let p2 = Double(data[o]) * Double(data[o]) + Double(data[o + 1]) * Double(data[o + 1])
                let mx2 = x < n / 2 ? x : x - n
                let mz2 = z < n / 2 ? z : z - n
                let k2 = Double(mx2 * mx2 + mz2 * mz2) * dk * dk
                variance += 2 * p2
                mss += 2 * p2 * k2
            }
        }
        return BuiltCascade(data: data, variance: variance, meanSquareSlope: mss)
    }

    /// Builds all three cascades and scales them together so the surface really has the significant
    /// height the wind implies. Returns the per-cascade texture data and the numbers the rest of the
    /// scene needs: the variance (for the boat) and the mean square slope (for the sun's glitter).
    static func buildSea(_ wind: Wind, _ swell: Swell, _ normal: () -> Double, n: Int = FFT_N, cascades: [CascadeSpec] = OceanSpec.cascades) -> BuiltSea {
        var built = cascades.map { buildCascade($0, n, wind, swell, normal) }
        let totalVariance = built.reduce(0) { $0 + $1.variance }
        let h = significantHeight(wind.u10, wind.fetch)
        let wantHs = (h * h + swell.height * swell.height).squareRoot()
        let wantVariance = pow(wantHs / 4, 2)
        let scale = totalVariance > 1e-12 ? (wantVariance / totalVariance).squareRoot() : 0
        for b in built.indices {
            for i in built[b].data.indices { built[b].data[i] = Float(Double(built[b].data[i]) * scale) }
            built[b].variance *= scale * scale
            built[b].meanSquareSlope *= scale * scale
        }
        return BuiltSea(cascades: built, hs: wantHs, variance: wantVariance,
                        meanSquareSlope: built.reduce(0) { $0 + $1.meanSquareSlope })
    }

    /// The long waves that actually move a 22 m boat, pulled out of the same realisation the GPU draws,
    /// so the hull rides the waves you can *see* rather than a second sea of its own.
    ///
    /// The surface is the sum over every k of [ h0(k) e^{i w t} + conj(h0(-k)) e^{-i w t} ] e^{i k.r}.
    /// Pairing k with -k turns that into two real travelling waves per pair, one running each way along
    /// the k axis:
    ///
    ///     2 |h0(k)|      cos( k.r + w t + arg h0(k) )          going against k
    ///     2 |h0(-k)|     cos( k.r - w t + arg conj(h0(-k)) )   going with k
    ///
    /// Both are returned, with `dir` the sign of w in the phase, so a caller only has to evaluate
    /// amp * cos(kx*x + kz*z + dir*w*t + phase). Taking only the half plane counts each pair once.
    /// `minWavelength`: shorter waves than this cannot move a 22 m hull; the strongest `maxCount` are kept.
    static func longWaveComponents(_ cascadeData: [Float], size: Double, n: Int, minWavelength: Double = 14, maxCount: Int = 220,
                                   keepVariance: Double = 0.92) -> [WaveComponent] {
        let dk = (2 * Double.pi) / size
        let kMax = (2 * Double.pi) / minWavelength
        var out: [WaveComponent] = []
        for z in 0..<n {
            let mz = z < n / 2 ? z : z - n
            for x in 0..<n {
                let mx = x < n / 2 ? x : x - n
                // Only the half plane: the other half is the same waves counted a second time.
                if mx < 0 || (mx == 0 && mz <= 0) { continue }
                let kx = Double(mx) * dk, kz = Double(mz) * dk
                let k = (kx * kx + kz * kz).squareRoot()
                if k < 1e-6 || k > kMax { continue }
                let o = (z * n + x) * 4
                let omega = dispersion(k)
                let ar = Double(cascadeData[o]), ai = Double(cascadeData[o + 1])
                let br = Double(cascadeData[o + 2]), bi = Double(cascadeData[o + 3])
                let ampA = 2 * (ar * ar + ai * ai).squareRoot()
                if ampA > 1e-5 { out.append(WaveComponent(kx: kx, kz: kz, k: k, omega: omega, amp: ampA, phase: atan2(ai, ar), dir: 1)) }
                let ampB = 2 * (br * br + bi * bi).squareRoot()
                if ampB > 1e-5 { out.append(WaveComponent(kx: kx, kz: kz, k: k, omega: omega, amp: ampB, phase: atan2(bi, br), dir: -1)) }
            }
        }
        // (JavaScript's sort is stable; so must this be, for equal amplitudes.)
        out = out.enumerated().sorted { $0.element.amp != $1.element.amp ? $0.element.amp > $1.element.amp : $0.offset < $1.offset }.map(\.element)
        // Keep the strongest until they carry `keepVariance` of the band's energy. A flat cap would
        // throw away most of a storm (a gale's energy is spread over hundreds of components) and leave
        // the hull riding a smaller sea than the one on the screen.
        let total = out.reduce(0) { $0 + $1.amp * $1.amp }
        var kept = 0.0
        for i in out.indices {
            kept += out[i].amp * out[i].amp
            if kept >= total * keepVariance || i + 1 >= maxCount { return Array(out[0...i]) }
        }
        return out
    }
}
