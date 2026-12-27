import Foundation

/// What's inside an audio file. Lossless only means something if the whole path stays lossless, so the app shows it.
public struct AudioFormat: Hashable, Codable, Sendable {
    public var codec: String // "FLAC", "ALAC", "WAV", "AIFF", "AAC", "MP3"
    public var sampleRate: Double // Hz
    public var bitDepth: Int? // nil for lossy codecs, where it isn't a property of the file
    /// A lossless file whose sound isn't: what it was made from ("MP3 320", "AAC", "Lossy"). Written in the file itself
    /// (`madeFromTag`) by the server that let it through, so it's known wherever the file goes, for as long as it exists.
    public var madeFrom: String?

    /// The FLAC comment `madeFrom` is kept in.
    public static let madeFromTag = "LOSSY_SOURCE"

    public init(codec: String, sampleRate: Double, bitDepth: Int? = nil, madeFrom: String? = nil) {
        self.codec = codec
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.madeFrom = madeFrom.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Lossless to the ear, not only in name: a FLAC made from an MP3 isn't.
    public var isLossless: Bool { madeFrom == nil && ["FLAC", "ALAC", "WAV", "AIFF", "PCM"].contains(codec) }

    /// What the sound went through: "MP3" for an MP3 and for a FLAC made from one.
    public var soundsLike: String { madeFrom.map { String($0.prefix { $0 != " " && $0 != "," }) } ?? codec }

    /// "FLAC 24/96", "MP3", and "MP3 quality" for a FLAC made from one.
    public var short: String {
        if madeFrom != nil { return "\(soundsLike) quality" }
        guard let bitDepth, sampleRate > 0 else { return codec }
        return "\(codec) \(bitDepth)/\(Self.khz(sampleRate))"
    }

    /// "FLAC · 24-bit · 96 kHz", "MP3 quality · FLAC file"
    public var long: String {
        if madeFrom != nil { return "\(short) · \(codec) file" }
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
