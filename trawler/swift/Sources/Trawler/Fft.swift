import Foundation

// The inverse Fourier transform the sea is drawn with, as a lookup table plus a butterfly step
// (fft.js). Ocean.swift runs exactly these passes on the GPU as compute kernels; the kernel is a
// line-for-line copy of `butterflyPass` below, which the self-test proves against a direct transform.
//
// The convention matters and is easy to get wrong, so it is written down here:
//
//   f[m, q] = sum over (p, r) of F[p, r] * exp( +2i*pi*(p*m + r*q) / N )
//
// No 1/N anywhere, a plus sign in the exponent, and the spectrum stored in the usual wrapped order
// (k = 0 at texel 0, negative wavenumbers in the upper half). That makes texel (m, q) the surface
// at world (m*L/N, q*L/N) with no shifting and no (-1)^(m+q) dance, and it is the same convention
// OceanSpec.longWaveComponents assumes, which is why the boat and the picture agree.
//
// The transform is decimation in time: the input is read in bit-reversed order at the first stage
// (the table carries the reversed indices), and the output comes out in natural order.

enum Fft {
    static func log2i(_ n: Int) -> Int { Int((log2(Double(n))).rounded()) }

    /// Reverses the low `bits` bits of `i`.
    static func bitReverse(_ i: Int, _ bits: Int) -> Int {
        var r = 0
        for b in 0..<bits { r |= ((i >> b) & 1) << (bits - 1 - b) }
        return r
    }

    /// The butterfly table as RGBA rows: `stages` wide, `n` tall, texel (stage, i) holding
    /// (twiddle.re, twiddle.im, topIndex, bottomIndex). The GPU reads it by exact texel, so the
    /// values are exact; nothing here is ever filtered.
    static func butterflyData(_ n: Int) -> [Float] {
        let stages = log2i(n)
        var out = [Float](repeating: 0, count: stages * n * 4)
        for s in 0..<stages {
            let span = 1 << s
            for i in 0..<n {
                // The twiddle for this index at this stage. Both wings of a butterfly use the same one:
                // the lower wing's "u - w*t" is "u + (-w)*t", and -W^a is W^(a + N/2), which for the lower
                // wing works out to exactly the same W^(j*N/m) as the upper wing's. Conjugating it for the
                // lower wing (an easy mistake, and one a symmetric test field hides) breaks the transform.
                let m = 1 << (s + 1)
                let j = i % m
                let k = Double(j * n) / Double(m)
                let angle = (2 * Double.pi * k) / Double(n) // plus: this is the inverse transform
                let topWing = j < span
                let top: Int, bottom: Int
                if s == 0 {
                    // The first stage reads the input in bit-reversed order.
                    top = topWing ? bitReverse(i, stages) : bitReverse(i - 1, stages)
                    bottom = topWing ? bitReverse(i + 1, stages) : bitReverse(i, stages)
                } else {
                    top = topWing ? i : i - span
                    bottom = topWing ? i + span : i
                }
                let o = (i * stages + s) * 4
                out[o] = Float(cos(angle))
                out[o + 1] = Float(sin(angle))
                out[o + 2] = Float(top)
                out[o + 3] = Float(bottom)
            }
        }
        return out
    }

    /// One butterfly pass over a complex field, exactly as the kernel does it. `dir` 0 works along x
    /// (within a row), 1 along y (within a column). `src`/`dst` are interleaved re, im arrays of n*n
    /// complex values, row-major with x fastest.
    static func butterflyPass(_ src: [Float], _ dst: inout [Float], _ n: Int, _ table: [Float], _ stage: Int, _ dir: Int) {
        let stages = log2i(n)
        for y in 0..<n {
            for x in 0..<n {
                let idx = dir == 0 ? x : y
                let t = (idx * stages + stage) * 4
                let wr = table[t], wi = table[t + 1]
                let top = Int(table[t + 2]), bot = Int(table[t + 3])
                let ti = dir == 0 ? (y * n + top) * 2 : (top * n + x) * 2
                let bi = dir == 0 ? (y * n + bot) * 2 : (bot * n + x) * 2
                let o = (y * n + x) * 2
                dst[o] = src[ti] + (wr * src[bi] - wi * src[bi + 1])
                dst[o + 1] = src[ti + 1] + (wr * src[bi + 1] + wi * src[bi])
            }
        }
    }

    /// The whole two-dimensional inverse transform: every stage along x, then every stage along y.
    static func ifft2(_ field: [Float], _ n: Int, table: [Float]? = nil) -> [Float] {
        let table = table ?? butterflyData(n)
        let stages = log2i(n)
        var a = field
        var b = [Float](repeating: 0, count: field.count)
        for s in 0..<stages { butterflyPass(a, &b, n, table, s, 0); swap(&a, &b) }
        for s in 0..<stages { butterflyPass(a, &b, n, table, s, 1); swap(&a, &b) }
        return a
    }

    /// A direct (slow) inverse transform, for the self-test to check the butterfly against.
    static func directIfft2(_ field: [Float], _ n: Int) -> [Double] {
        var out = [Double](repeating: 0, count: n * n * 2)
        for q in 0..<n {
            for m in 0..<n {
                var re = 0.0, im = 0.0
                for r in 0..<n {
                    for p in 0..<n {
                        let i = (r * n + p) * 2
                        let ang = (2 * Double.pi * Double(p * m + r * q)) / Double(n)
                        let c = cos(ang), s = sin(ang)
                        re += Double(field[i]) * c - Double(field[i + 1]) * s
                        im += Double(field[i]) * s + Double(field[i + 1]) * c
                    }
                }
                let o = (q * n + m) * 2
                out[o] = re
                out[o + 1] = im
            }
        }
        return out
    }
}
