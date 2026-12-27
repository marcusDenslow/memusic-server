import Foundation

/// What a file claims to be, judged from its name, size, length and whatever attributes its source reported, before
/// anything is downloaded: a best guess that the check later confirms or not.
public struct Quality: Hashable, Sendable {
    public let codec: String // "FLAC", "ALAC", "WAV", "AIFF", "MP3", "AAC"
    public let isLossless: Bool
    public let bitDepth: Int?
    public let sampleRate: Int?
    /// Effective bitrate: size × 8 ÷ length. Reported bitrates are often missing or wrong; the size can't lie.
    public let kbps: Int?
    /// Claims to be lossless but is too small to be: almost always an MP3 renamed or re-encoded to FLAC.
    public let suspicious: Bool

    public init(codec: String, isLossless: Bool, bitDepth: Int?, sampleRate: Int?, kbps: Int?, suspicious: Bool) {
        self.codec = codec
        self.isLossless = isLossless
        self.bitDepth = bitDepth
        self.sampleRate = sampleRate
        self.kbps = kbps
        self.suspicious = suspicious
    }

    /// 4 lossless · 3 MP3 320 / AAC 256+ · 2 MP3 V0–256 · 1 anything lower or a likely fake.
    public var tier: Int {
        if isLossless { return suspicious ? 1 : 4 }
        guard let kbps else { return 1 }
        if kbps >= 300 || (codec == "AAC" && kbps >= 250) { return 3 }
        return kbps >= 190 ? 2 : 1
    }

    /// "FLAC 24/96", "FLAC", "MP3 320", "AAC 256"
    public var label: String {
        if isLossless {
            guard let bitDepth, let sampleRate, sampleRate > 0 else { return codec }
            return "\(codec) \(bitDepth)/\(AudioFormat.khz(Double(sampleRate)))"
        }
        return kbps.map { "\(codec) \(Self.nominal($0))" } ?? codec
    }

    /// 318 → 320, 251 → 256: show the familiar number rather than the measured one.
    private static func nominal(_ kbps: Int) -> Int {
        [128, 160, 192, 224, 256, 320].min { abs($0 - kbps) < abs($1 - kbps) } ?? kbps
    }
}

/// What "accept lower quality" lets through, when no lossless copy works out: 256 kbps or better, or a fake that was made
/// from something like that. Anything less isn't worth having.
public enum LowerQuality {
    /// A V0 averages 245 and goes as 256.
    public static let kbps = 240
    /// Where the sound of an MP3 at 256 stops, in kHz (`Verifier.likelySource`).
    public static let khz = 19.0
}

/// What meMusic plays (only what AVFoundation on iOS decodes: APE, WavPack, OGG, Opus, WMA and DSD would sit there
/// unplayable), and the images that count as covers.
public enum AudioFiles {
    public static let playable: Set = ["flac", "m4a", "mp3", "wav", "aif", "aiff", "aac"]
    public static let images: Set = ["jpg", "jpeg", "png"]
}
