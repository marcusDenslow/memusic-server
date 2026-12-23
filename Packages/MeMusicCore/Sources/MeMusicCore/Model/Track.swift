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
    /// Whose album it's on, where that isn't simply the song's artist: "Various Artists", or the one name behind an
    /// album full of guests.
    public var albumArtist: String?
    /// The year the album came out: the original's, when the file says that apart from a reissue's.
    public var year: Int?

    public init(title: String? = nil, artist: String? = nil, album: String? = nil, trackNumber: Int? = nil,
                discNumber: Int? = nil, duration: TimeInterval, format: AudioFormat, hasArt: Bool, loudness: Loudness? = nil,
                albumArtist: String? = nil, year: Int? = nil) {
        self.title = title
        self.artist = artist
        self.album = album
        self.trackNumber = trackNumber
        self.discNumber = discNumber
        self.duration = duration
        self.format = format
        self.hasArt = hasArt
        self.loudness = loudness
        self.albumArtist = albumArtist
        self.year = year
    }

    /// The year in a date as tags write them: "1997", "1997-06-16", "19970616", "16/06/1997". nil for "0000" and other fillers.
    public static func year(_ date: String?) -> Int? {
        date?.firstMatch(of: #/(?:^|[^0-9])((?:19|20)\d\d)(?:\d{4})?(?:[^0-9]|$)/#).flatMap { Int($0.1) }
    }
}

public struct Track: Identifiable, Hashable, Sendable {
    /// Path relative to Documents/, stable across launches.
    public let id: String
    public let url: URL
    public let meta: TrackMeta
    /// A picture chosen for it on this phone, shown instead of the file's own.
    public var cover: URL?
    /// What the file itself says, when `meta` was corrected on this phone.
    public var asTagged: TrackMeta?

    public init(id: String, url: URL, meta: TrackMeta) {
        self.id = id
        self.url = url
        self.meta = meta
    }

    /// The song as its file says it is.
    public var untouched: Track { asTagged.map { Track(id: id, url: url, meta: $0) } ?? self }

    /// The same song at another path.
    public func moved(to id: String, url: URL) -> Track {
        var copy = Track(id: id, url: url, meta: meta)
        copy.cover = cover
        copy.asTagged = asTagged
        return copy
    }

    public var title: String { meta.title ?? Track.titleFromFilename(url) }
    public var artist: String? { meta.artist }
    /// Whose song it is, without the guests: "Mira Vale feat. Halden" is Mira Vale's.
    public var leadArtist: String? { meta.artist.map { Names.lead($0, albumArtist: meta.albumArtist) } }
    /// "Various Artists", in the ways it's written: an album by many, and nobody's name.
    public static func isVarious(_ artist: String) -> Bool { Names.isVarious(artist) }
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
