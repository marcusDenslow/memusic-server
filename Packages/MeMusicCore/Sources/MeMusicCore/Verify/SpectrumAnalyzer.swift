import Foundation

/// The FFT half of the check: a Welch-averaged power spectrum.
public protocol SpectrumAnalyzer: Sendable {
    /// Power per bin in dB, averaged over `size`-sample segments (Hann window, 50% overlap): `size / 2` values from
    /// 0 Hz up, or nil when `samples` is shorter than one segment. Any constant gain is fine (`Verifier.judge` only
    /// compares levels), but digital silence must come out as a very low number, not -inf.
    func spectrum(_ samples: [Float], size: Int) -> [Float]?
}

#if canImport(Accelerate)
import Accelerate

/// vDSP's real FFT, float precision.
public struct AccelerateSpectrum: SpectrumAnalyzer {
    public init() {}

    public func spectrum(_ mono: [Float], size n: Int) -> [Float]? {
        let half = n / 2, length = mono.count
        let log2n = vDSP_Length(log2(Double(n)))
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetup(setup) }

        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))

        var sum = [Float](repeating: 0, count: half)
        var real = [Float](repeating: 0, count: half), imag = [Float](repeating: 0, count: half)
        var segment = [Float](repeating: 0, count: n), power = [Float](repeating: 0, count: half)
        var segments = 0
        var start = 0
        while start + n <= length {
            mono.withUnsafeBufferPointer { m in
                vDSP_vmul(m.baseAddress! + start, 1, window, 1, &segment, 1, vDSP_Length(n))
            }
            real.withUnsafeMutableBufferPointer { r in
                imag.withUnsafeMutableBufferPointer { i in
                    var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                    segment.withUnsafeBytes { bytes in
                        vDSP_ctoz(bytes.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(half))
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(half))
                }
            }
            vDSP_vadd(sum, 1, power, 1, &sum, 1, vDSP_Length(half))
            segments += 1
            start += half
        }
        guard segments > 0 else { return nil }
        // Tiny offset so digital silence becomes a very low number rather than -inf.
        var offset: Float = 1e-20
        vDSP_vsadd(sum, 1, &offset, &sum, 1, vDSP_Length(half))
        var one: Float = 1
        var db = [Float](repeating: 0, count: half)
        vDSP_vdbcon(sum, 1, &one, &db, 1, vDSP_Length(half), 0)
        return db
    }
}
#endif
