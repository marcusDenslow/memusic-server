import Foundation

/// Tags as read from the file. Cached on disk so a relaunch doesn't re-read every file.
public struct TrackMeta: Codable, Hashable, Sendable {
    public var title: String?
    public var artist: String?
    public var album: String?
    public var trackNumber: Int?
    public var discNumber: Int?
    public var duration: TimeInterval
    public var format: AudioFormat
    public var hasArt: Bool
    /// ReplayGain levels, when the file (or its server) has them.
    public var loudness: Loudness?

    public init(title: String? = nil, artist: String? = nil, album: String? = nil, trackNumber: Int? = nil,
                discNumber: Int? = nil, duration: TimeInterval, format: AudioFormat, hasArt: Bool, loudness: Loudness? = nil) {
        self.title = title
        self.artist = artist
        self.album = album
        self.trackNumber = trackNumber
        self.discNumber = discNumber
        self.duration = duration
        self.format = format
        self.hasArt = hasArt
        self.loudness = loudness
    }
}

public struct Track: Identifiable, Hashable, Sendable {
    /// Path relative to Documents/, stable across launches.
    public let id: String
    public let url: URL
    public let meta: TrackMeta

    public init(id: String, url: URL, meta: TrackMeta) {
        self.id = id
        self.url = url
        self.meta = meta
    }

    public var title: String { meta.title ?? Track.titleFromFilename(url) }
    public var artist: String? { meta.artist }
    public var duration: TimeInterval { meta.duration }
    public var format: AudioFormat { meta.format }

    /// "03 - Song Name.flac" → "Song Name"
    public static func titleFromFilename(_ url: URL) -> String {
        let base = url.deletingPathExtension().lastPathComponent
        let stripped = base.replacingOccurrences(of: #"^\d{1,3}(-\d{1,3})?[\s.\-_]+"#, with: "", options: .regularExpression)
        return stripped.isEmpty ? base : stripped
    }

    /// Leading digits in the filename, for files with no track-number tag.
    public static func numberFromFilename(_ url: URL) -> Int? {
        let base = url.deletingPathExtension().lastPathComponent
        guard let range = base.range(of: #"^\d{1,3}"#, options: .regularExpression) else { return nil }
        return Int(base[range])
    }
}
