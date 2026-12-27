import Foundation

/// Checks a downloaded file two ways: will Apple's decoder (the same one meMusic uses on the iPhone) play it, and is a
/// "lossless" file really lossless.
///
/// The second works on the averaged spectrum (FFT, float precision). MP3 and similar encoders throw away everything
/// above a cutoff, and converting the result to FLAC can't bring it back, so a transcode has a *cliff*: tens of dB
/// lost within a few hundred Hz, then a flat floor. Real recordings roll off gradually, even quiet old analog ones.
/// Calibrated against a real CD rip and transcodes of it (dB relative to 10–12 kHz):
///
///                 16.5k   17k  …  20k  20.5k   21k
///     real FLAC     -11   -13     -19    -21   -24     gentle slope
///     1972 analog   -19   -21     -33    -36   -44     steeper, still gradual
///     MP3 320       -11   -13     -24    -74   -75     cliff at 20–20.5 kHz
///     MP3 128       -16   -67     -68    -68   -68     cliff at 16.5–17 kHz
///
/// How far down the floor is depends on the song: 60–80 dB in a loud one, 33–45 dB in a quiet one, where noise covers
/// the rest. So the cliff's shape decides, not its depth (see `cliff`).
///
/// MP3 V0, AAC 256 and Ogg keep nearly all of the treble and mostly leave no cliff. A file without one is searched for
/// the blocks an encoder works in instead: see `BlockGrid`.
///
/// Neither catches everything (Opus without a cliff, anything resampled after the encoder), and a release that was
/// itself made from a lossy file looks like a fake in every copy.
///
/// Decoding and the FFT are behind `AudioDecoder` and `SpectrumAnalyzer`. `check(_:lossless:)` uses AVFoundation and
/// Accelerate on Apple platforms, ffmpeg (plus the FLAC block-size rule) and `SwiftSpectrum` on Linux.
public enum Verifier {
    public enum Result: Equatable, Sendable {
        case lossless
        case cutoff(Double) // kHz where the cliff is, or `noCliff`
        case upsampled // hi-res file with nothing above ~25 kHz: a CD master at a bigger rate
        case unplayable // the decoder refuses it, so meMusic can't play it
    }

    /// The first two minutes is plenty.
    public static let seconds: Double = 120
    public static let fftSize = 4096

    #if canImport(AVFoundation) && canImport(Accelerate)
    public static func check(_ url: URL, lossless: Bool) async -> Result {
        await check(url, lossless: lossless, decoder: AVFoundationDecoder(), analyzer: AccelerateSpectrum())
    }
    #elseif os(Linux)
    public static func check(_ url: URL, lossless: Bool) async -> Result {
        await check(url, lossless: lossless, decoder: FFmpegDecoder(), analyzer: SwiftSpectrum())
    }
    #endif

    public static func check(_ url: URL, lossless: Bool, decoder: some AudioDecoder, analyzer: some SpectrumAnalyzer) async -> Result {
        await Task.detached(priority: .utility) { analyse(url, lossless: lossless, decoder: decoder, analyzer: analyzer) }.value
    }

    static func analyse(_ url: URL, lossless: Bool, decoder: some AudioDecoder, analyzer: some SpectrumAnalyzer) -> Result {
        report(url, lossless: lossless, decoder: decoder, analyzer: analyzer).result
    }

    /// The verdict plus what it was decided from, for showing the check as it happens.
    public struct Report: Sendable {
        public var result: Result
        /// dB relative to the 10–12 kHz reference, every `curveStep` Hz from `curveStep` up (to 48 kHz at most).
        /// nil when the spectrum wasn't looked at (a lossy file, or one that won't decode).
        public var levels: [Float]?
        public var sampleRate: Double
        /// The encoder's blocks, when they're what gave a fake away.
        public var grid: BlockGrid.Match?
    }

    /// What `cutoff` and `Verdict.transcode` hold for a fake known by its blocks, not by a cliff: 22.05 kHz, the top of
    /// a CD, so nothing is missing. A number, because apps from before this only know a fake by its kHz.
    public static let noCliff = 22.05
    public static func hasCliff(_ khz: Double) -> Bool { khz < 21.5 }

    public static let curveStep: Double = 500

    #if canImport(AVFoundation) && canImport(Accelerate)
    public static func inspect(_ url: URL, lossless: Bool) async -> Report {
        await inspect(url, lossless: lossless, decoder: AVFoundationDecoder(), analyzer: AccelerateSpectrum())
    }
    #elseif os(Linux)
    public static func inspect(_ url: URL, lossless: Bool) async -> Report {
        await inspect(url, lossless: lossless, decoder: FFmpegDecoder(), analyzer: SwiftSpectrum())
    }
    #endif

    public static func inspect(_ url: URL, lossless: Bool, decoder: some AudioDecoder, analyzer: some SpectrumAnalyzer) async -> Report {
        await Task.detached(priority: .utility) { report(url, lossless: lossless, decoder: decoder, analyzer: analyzer) }.value
    }

    static func report(_ url: URL, lossless: Bool, decoder: some AudioDecoder, analyzer: some SpectrumAnalyzer) -> Report {
        guard let audio = decoder.decode(url, seconds: seconds), audio.samples.count > 8192 else {
            return Report(result: .unplayable, levels: nil, sampleRate: 0)
        }
        guard lossless, let db = analyzer.spectrum(audio.samples, size: fftSize) else {
            return Report(result: .lossless, levels: nil, sampleRate: audio.sampleRate)
        }
        var report = Report(result: judge(db, sampleRate: audio.sampleRate), levels: curve(db, sampleRate: audio.sampleRate),
                            sampleRate: audio.sampleRate)
        if report.result == .lossless, let grid = BlockGrid.find(audio.channels) {
            report.result = .cutoff(noCliff)
            report.grid = grid
        }
        return report
    }

    /// Where the sound of an MP3 or AAC stops, in kHz, from `Report.levels`; nil when it doesn't stop short. Not a verdict on
    /// whether it's a fake: an MP3 at 320 made from one at 128 has the first one's cliff, but what's above it slopes (the second
    /// encoder's own noise), where `cliff` wants a flat floor. So here the fall alone counts: 30 dB in 500 Hz, to 45 dB down.
    public static func end(of levels: [Float]?) -> Double? {
        guard let levels else { return nil }
        for n in levels.indices.dropFirst() where Double(n) * curveStep >= 15000 {
            if levels[n - 1] - levels[n] >= 30, levels[n...].allSatisfy({ $0 <= -45 }) { return (Double(n) + 0.5) * curveStep / 1000 }
        }
        return nil
    }

    /// The spectrum as the verdict sees it: 250 Hz-wide averages relative to the 10–12 kHz reference.
    public static func curve(_ db: [Float], sampleRate rate: Double) -> [Float] {
        let binHz = rate / Double(fftSize)
        let reference = (level(db, 10000, binHz: binHz) + level(db, 11000, binHz: binHz) + level(db, 12000, binHz: binHz)) / 3
        let top = min(rate / 2 - 500, 48000)
        return stride(from: curveStep, through: top, by: curveStep).map { level(db, $0, binHz: binHz) - reference }
    }

    /// 250 Hz-wide average around a frequency, in dB.
    static func level(_ db: [Float], _ hz: Double, binHz: Double) -> Float {
        let center = Int(hz / binHz), half = max(1, Int(125 / binHz))
        let lo = max(0, center - half), hi = min(db.count - 1, center + half)
        return db[lo ... hi].reduce(0, +) / Float(hi - lo + 1)
    }

    /// The verdict from an averaged spectrum in dB per bin (`fftSize / 2` bins from 0 Hz up to half `sampleRate`).
    /// Only differences between levels matter, so whatever constant scale an analyzer's FFT has cancels out.
    public static func judge(_ db: [Float], sampleRate rate: Double) -> Result {
        let binHz = rate / Double(fftSize)
        func level(_ hz: Double) -> Float { Self.level(db, hz, binHz: binHz) }
        let reference = (level(10000) + level(11000) + level(12000)) / 3
        func rel(_ hz: Double) -> Float { level(hz) - reference }

        if let edge = cliff(rel, top: min(rate / 2 - 500, 21500)) { return .cutoff(edge / 1000) }

        // Hi-res: a CD master resampled up leaves essentially nothing above ~25 kHz.
        if rate >= 88200 {
            let ultrasonic = stride(from: 26000.0, through: min(rate / 2 - 2000, 40000), by: 1000).map(rel)
            if !ultrasonic.isEmpty, ultrasonic.reduce(0, +) / Float(ultrasonic.count) <= -90 { return .upsampled }
        }
        return .lossless
    }

    /// Where the sound drops off a cliff into a flat floor, in Hz. `rel` is the level at a frequency, `top` the highest
    /// one worth looking at. Either of two shapes counts:
    ///
    /// - Sharp and deep: ≥30 dB lost across 500 Hz, landing ≥45 dB below the reference, and flat (±3 dB) from there up.
    /// - Any depth: everything from 500 Hz above the edge up is ≥15 dB below the level 500 Hz under it, and dead flat
    ///   (±1.5 dB). In a quiet song the noise floor is only 33–45 dB down, so how deep the cliff goes says little; that
    ///   the fall stops dead does. Music fading out keeps falling, a few dB per kHz. A fall of ≥40 dB may land on a
    ///   rougher floor (±6 dB): that far down, digital silence and the last of the slope wobble.
    static func cliff(_ rel: (Double) -> Float, top: Double) -> Double? {
        func floor(from hz: Double) -> (high: Float, spread: Float)? {
            let levels = stride(from: hz, through: top, by: 250).map(rel)
            guard let low = levels.min(), let high = levels.max() else { return nil }
            return (high, high - low)
        }
        for edge in stride(from: 15000.0, through: top - 500, by: 250) {
            let after = rel(edge + 250)
            if rel(edge - 250) - after >= 30, after <= -45, let floor = floor(from: edge + 250), floor.spread <= 6 { return edge }

            // At least 1 kHz of floor, so a slope's last step at the very top isn't taken for one.
            guard edge + 1250 <= top, let floor = floor(from: edge + 500) else { continue }
            let drop = rel(edge - 500) - floor.high
            if (drop >= 15 && floor.spread <= 3) || (drop >= 40 && floor.spread <= 12) {
                // The first edge that fits can sit just under the real one: name the steepest spot.
                return stride(from: edge - 250, through: edge + 250, by: 250).max { rel($0 - 250) - rel($0 + 250) < rel($1 - 250) - rel($1 + 250) }
            }
        }
        return nil
    }

    /// Where the cliff is → the bitrate whose encoder low-pass puts it there (LAME: 128k ≈ 17 kHz, 320k ≈ 20.5 kHz).
    public static func likelySource(_ khz: Double) -> String {
        switch khz {
        case ..<17.5: "MP3 128"
        case ..<19: "MP3 160–192"
        case ..<20: "MP3 256 / V0"
        case ..<21.5: "MP3 320"
        default: "MP3, AAC or Ogg"
        }
    }
}
