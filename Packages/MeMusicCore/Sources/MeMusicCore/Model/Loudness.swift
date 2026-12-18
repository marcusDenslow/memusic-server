import Foundation

/// How loud a song is, as ReplayGain says it: the dB to add (usually a negative number) to bring it to the reference
/// loudness (-18 LUFS, ReplayGain 2), and the loudest sample (1.0 = full scale), per song and per album. Read from the
/// file's tags, or from a server that measured it itself (Jellyfin's normalization gain).
public struct Loudness: Codable, Hashable, Sendable {
    public var trackGain: Double?
    public var trackPeak: Double?
    public var albumGain: Double?
    public var albumPeak: Double?

    public init(trackGain: Double? = nil, trackPeak: Double? = nil, albumGain: Double? = nil, albumPeak: Double? = nil) {
        self.trackGain = trackGain
        self.trackPeak = trackPeak
        self.albumGain = albumGain
        self.albumPeak = albumPeak
    }

    public var isEmpty: Bool { trackGain == nil && albumGain == nil }

    /// Fills in whatever this one lacks from `other` (the file's own tags first, the server's measurement after).
    public func merged(with other: Loudness?) -> Loudness {
        guard let other else { return self }
        return Loudness(trackGain: trackGain ?? other.trackGain, trackPeak: trackPeak ?? other.trackPeak,
                        albumGain: albumGain ?? other.albumGain, albumPeak: albumPeak ?? other.albumPeak)
    }

    /// From tags by name, any case: Vorbis comments (FLAC), ID3 TXXX descriptions, iTunes freeform names.
    ///
    ///     REPLAYGAIN_TRACK_GAIN  "-6.54 dB"      REPLAYGAIN_TRACK_PEAK  "0.988525"
    ///     REPLAYGAIN_ALBUM_GAIN  "-7.10 dB"      REPLAYGAIN_ALBUM_PEAK  "1.000000"
    ///     R128_TRACK_GAIN        "-1536"         (Q7.8 dB against -23 LUFS, as Opus taggers write it)
    ///
    /// nil when there's no gain at all.
    public static func parse(_ tags: [String: String]) -> Loudness? {
        var upper: [String: String] = [:]
        for (key, value) in tags { upper[key.uppercased()] = value }
        var out = Loudness(trackGain: decibels(upper["REPLAYGAIN_TRACK_GAIN"]), trackPeak: number(upper["REPLAYGAIN_TRACK_PEAK"]),
                           albumGain: decibels(upper["REPLAYGAIN_ALBUM_GAIN"]), albumPeak: number(upper["REPLAYGAIN_ALBUM_PEAK"]))
        // R128 gains aim at -23 LUFS; ReplayGain at -18, five dB louder.
        if out.trackGain == nil, let q = upper["R128_TRACK_GAIN"].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) {
            out.trackGain = Double(q) / 256 + 5
        }
        if out.albumGain == nil, let q = upper["R128_ALBUM_GAIN"].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) {
            out.albumGain = Double(q) / 256 + 5
        }
        return out.isEmpty ? nil : out
    }

    /// iTunes Sound Check (`iTunNORM`): ten hex numbers; the first two are the loudness of each channel, in a unit
    /// where 1000 is "leave it alone". Only used when there's no ReplayGain.
    public static func soundCheck(_ text: String) -> Loudness? {
        let parts = text.split(separator: " ").compactMap { UInt32($0, radix: 16) }
        guard parts.count >= 2, max(parts[0], parts[1]) > 0 else { return nil }
        let gain = -10 * log10(Double(max(parts[0], parts[1])) / 1000)
        let peak = parts.count >= 8 ? Double(max(parts[6], parts[7])) / 32768 : nil
        guard gain.isFinite, abs(gain) < 30 else { return nil }
        return Loudness(trackGain: gain, trackPeak: peak.flatMap { $0 > 0 ? $0 : nil })
    }

    /// "-6.54 dB", "+1.2 dB", "-6,54 dB" (some taggers use the decimal comma).
    static func decibels(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        let cleaned = raw.replacingOccurrences(of: "dB", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)
        guard let value = Double(cleaned.hasPrefix("+") ? String(cleaned.dropFirst()) : cleaned), value.isFinite,
              abs(value) < 60 else { return nil }
        return value
    }

    static func number(_ raw: String?) -> Double? {
        guard let raw, let value = Double(raw.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)),
              value.isFinite, value > 0 else { return nil }
        return value
    }
}
