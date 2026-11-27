import Accelerate
import Foundation

/// Removes the CS74Q's horizontal line noise from a single picture: Swift port of enhance.suppress_line_noise().
/// The stripes drift over time (periods of ~2.9 and ~6.4 rows) and average out over many frames, but a single
/// frame keeps them and AI upscaling would sharpen them. Per column, in the vertical frequency domain:
///   - low-pass above `hi` cycles/row (the CS74Q repeats every field: real vertical detail stops at 0.25);
///   - adaptive notches at any sharp peak of the vertical spectrum between `notchMin` and `hi`.
/// Not thread-safe (reuses its buffers): use one per queue.
final class LineNoiseFilter {
    let lo: Float = 0.22, hi: Float = 0.28, notchMin: Float = 0.05, notchStrength: Float = 2.5
    private let pad = 16
    private var n = 0
    private var fwd: vDSP.DiscreteFourierTransform<Float>?, inv: vDSP.DiscreteFourierTransform<Float>?
    private var re = [Float](), im = [Float](), ore = [Float](), oim = [Float](), zeros = [Float](), hann = [Float]()

    private func prepare(height h: Int) {
        // DFT lengths must be 2^k x {1, 3, 5, 15}: pick the smallest >= h + 2*pad
        let need = h + 2 * pad
        var best = Int.max
        for f in [1, 3, 5, 15] {
            var v = f
            while v < need { v *= 2 }
            if v >= 16 { best = min(best, v) }
        }
        guard best != n else { return }
        n = best
        fwd = try? vDSP.DiscreteFourierTransform(count: n, direction: .forward, transformType: .complexComplex,
                                                 ofType: Float.self)
        inv = try? vDSP.DiscreteFourierTransform(count: n, direction: .inverse, transformType: .complexComplex,
                                                 ofType: Float.self)
        re = [Float](repeating: 0, count: n); im = re; ore = re; oim = re; zeros = re
        hann = (0..<n).map { 0.5 - 0.5 * cos(2 * Float.pi * Float($0) / Float(n - 1)) }
    }

    /// numpy "reflect" padding index (the edge row is not repeated).
    @inline(__always) private func src(_ i: Int, _ h: Int) -> Int {
        var r = i - pad
        if r < 0 { r = -r }
        if r >= h { r = 2 * (h - 1) - r }
        return max(0, min(h - 1, r))
    }

    func apply(_ img: RGBAImage) -> RGBAImage {
        let w = img.width, h = img.height
        prepare(height: h)
        guard let fwd, let inv else { return img }
        let half = n / 2
        let freqs = (0...half).map { Float($0) / Float(n) }

        // gain: raised-cosine low-pass hi -> lo
        var gain = freqs.map { f -> Float in
            let t = min(1, max(0, (hi - f) / (hi - lo)))
            return 0.5 - 0.5 * cos(Float.pi * t)
        }

        // spectrum of the gray picture (column means removed, Hann window), averaged over columns
        var spec = [Float](repeating: 0, count: half + 1)
        img.data.withUnsafeBufferPointer { d in
            for x in 0..<w {
                var mean: Float = 0
                for i in 0..<n {
                    let p = (src(i, h) * w + x) * 4
                    re[i] = (Float(d[p]) + Float(d[p + 1]) + Float(d[p + 2])) / 3
                    mean += re[i]
                }
                mean /= Float(n)
                for i in 0..<n { re[i] = (re[i] - mean) * hann[i] }
                fwd.transform(inputReal: re, inputImaginary: zeros, outputReal: &ore, outputImaginary: &oim)
                for k in 0...half { spec[k] += (ore[k] * ore[k] + oim[k] * oim[k]).squareRoot() }
            }
        }
        let sigma = 1.5 / Float(n)
        for k in 0...half where freqs[k] >= notchMin && freqs[k] < hi {
            let window = Array(spec[max(0, k - 8)...min(half, k + 8)]).sorted()
            let local = window[window.count / 2]
            let peak = spec[max(0, k - 2)...min(half, k + 2)].max() ?? 0
            if spec[k] > notchStrength * local && spec[k] == peak {
                for j in 0...half {
                    let z = (freqs[j] - freqs[k]) / sigma
                    gain[j] *= 1 - exp(-0.5 * z * z)
                }
            }
        }

        // filter every channel of every column
        var out = img.data
        let scale = 1 / Float(n)
        img.data.withUnsafeBufferPointer { d in
            out.withUnsafeMutableBufferPointer { o in
                for c in 0..<3 {
                    for x in 0..<w {
                        for i in 0..<n { re[i] = Float(d[(src(i, h) * w + x) * 4 + c]) }
                        fwd.transform(inputReal: re, inputImaginary: zeros, outputReal: &ore, outputImaginary: &oim)
                        for j in 0..<n {
                            let g = gain[min(j, n - j)]
                            ore[j] *= g; oim[j] *= g
                        }
                        inv.transform(inputReal: ore, inputImaginary: oim, outputReal: &re, outputImaginary: &im)
                        for row in 0..<h {
                            o[(row * w + x) * 4 + c] = UInt8(clamping: Int((re[row + pad] * scale).rounded()))
                        }
                    }
                }
            }
        }
        return RGBAImage(width: w, height: h, data: out)
    }
}
