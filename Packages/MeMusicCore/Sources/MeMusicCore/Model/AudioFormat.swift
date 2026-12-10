import Foundation

/// What's inside an audio file. Lossless only means something if the whole path stays lossless, so the app shows it.
public struct AudioFormat: Hashable, Codable, Sendable {
    public var codec: String // "FLAC", "ALAC", "WAV", "AIFF", "AAC", "MP3"
    public var sampleRate: Double // Hz
    public var bitDepth: Int? // nil for lossy codecs, where it isn't a property of the file

    public init(codec: String, sampleRate: Double, bitDepth: Int? = nil) {
        self.codec = codec
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
    }

    public var isLossless: Bool { ["FLAC", "ALAC", "WAV", "AIFF", "PCM"].contains(codec) }

    /// "FLAC 24/96"
    public var short: String {
        guard let bitDepth, sampleRate > 0 else { return codec }
        return "\(codec) \(bitDepth)/\(Self.khz(sampleRate))"
    }

    /// "FLAC · 24-bit · 96 kHz"
    public var long: String {
        var parts = [codec]
        if let bitDepth { parts.append("\(bitDepth)-bit") }
        if sampleRate > 0 { parts.append("\(Self.khz(sampleRate)) kHz") }
        return parts.joined(separator: " · ")
    }

    /// 44100 → "44.1", 96000 → "96"
    public static func khz(_ hz: Double) -> String {
        let k = hz / 1000
        return k.rounded() == k ? String(Int(k)) : String(format: "%.1f", k)
    }
}
