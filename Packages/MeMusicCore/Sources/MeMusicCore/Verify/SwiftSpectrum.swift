import Foundation

/// The same Welch spectrum as `AccelerateSpectrum`, in plain Swift, for Linux: an iterative radix-2 FFT with
/// precomputed twiddles. A two-minute 44.1 kHz file is about 2,600 4096-point transforms, well under a second.
///
/// Levels come out a constant few dB away from Accelerate's (vDSP scales its real FFT by 2 and normalises its
/// window), which `Verifier.judge` doesn't see: it only compares levels with each other.
public struct SwiftSpectrum: SpectrumAnalyzer {
    public init() {}

    public func spectrum(_ samples: [Float], size n: Int) -> [Float]? {
        guard n >= 4, n & (n - 1) == 0, samples.count >= n else { return nil }
        let half = n / 2
        let fft = FFT(size: n)
        let window = (0 ..< n).map { Float(0.5 * (1 - cos(2 * Double.pi * Double($0) / Double(n)))) }

        var sum = [Double](repeating: 0, count: half)
        var re = [Float](repeating: 0, count: n), im = [Float](repeating: 0, count: n)
        var start = 0
        samples.withUnsafeBufferPointer { s in
            while start + n <= s.count {
                for i in 0 ..< n {
                    re[i] = s[start + i] * window[i]
                    im[i] = 0
                }
                fft.forward(&re, &im)
                for k in 0 ..< half { sum[k] += Double(re[k] * re[k] + im[k] * im[k]) }
                start += half
            }
        }
        // Tiny offset so digital silence becomes a very low number rather than -inf.
        return sum.map { Float(10 * log10($0 + 1e-20)) }
    }

    /// In-place complex FFT of a fixed power-of-two size.
    struct FFT {
        let n: Int
        let reversed: [Int]
        let cosines: [Float], sines: [Float]

        init(size n: Int) {
            self.n = n
            let bits = n.trailingZeroBitCount
            reversed = (0 ..< n).map { i in
                var r = 0
                for b in 0 ..< bits where i & (1 << b) != 0 { r |= 1 << (bits - 1 - b) }
                return r
            }
            cosines = (0 ..< n / 2).map { Float(cos(-2 * Double.pi * Double($0) / Double(n))) }
            sines = (0 ..< n / 2).map { Float(sin(-2 * Double.pi * Double($0) / Double(n))) }
        }

        func forward(_ re: inout [Float], _ im: inout [Float]) {
            for i in 0 ..< n where i < reversed[i] {
                re.swapAt(i, reversed[i])
                im.swapAt(i, reversed[i])
            }
            var length = 2
            while length <= n {
                let step = n / length, halfLength = length / 2
                var start = 0
                while start < n {
                    for k in 0 ..< halfLength {
                        let wr = cosines[k * step], wi = sines[k * step]
                        let a = start + k, b = a + halfLength
                        let tr = re[b] * wr - im[b] * wi
                        let ti = re[b] * wi + im[b] * wr
                        re[b] = re[a] - tr
                        im[b] = im[a] - ti
                        re[a] += tr
                        im[a] += ti
                    }
                    start += length
                }
                length *= 2
            }
        }
    }
}
