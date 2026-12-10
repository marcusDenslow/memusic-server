import Foundation
import MeMusicCore

public enum Ranking {
    /// What meMusic can play, and cover images (`AudioFiles`, kept here under their old names for the Helper).
    public static let playable = AudioFiles.playable
    public static let images = AudioFiles.images

    public static func quality(of file: PeerFile) -> Quality {
        let ext = PeerPath.ext(file.filename)
        let measured: Int? = file.length.flatMap { $0 > 0 ? Int(file.size * 8 / Int64($0) / 1000) : nil }

        switch ext {
        case "flac", "wav", "aif", "aiff":
            let codec = ext == "flac" ? "FLAC" : ext == "wav" ? "WAV" : "AIFF"
            // Real CD-quality FLAC lands around 600–1100 kbps; under ~400 there isn't room for lossless stereo.
            return Quality(codec: codec, isLossless: true, bitDepth: file.bitDepth, sampleRate: file.sampleRate,
                           kbps: measured, suspicious: (measured ?? 1000) < 400)
        case "m4a":
            // .m4a is either ALAC (lossless) or AAC; only the bitrate tells them apart.
            let kbps = measured ?? file.bitRate
            if let kbps, kbps > 450 {
                return Quality(codec: "ALAC", isLossless: true, bitDepth: file.bitDepth, sampleRate: file.sampleRate,
                               kbps: kbps, suspicious: false)
            }
            return Quality(codec: "AAC", isLossless: false, bitDepth: nil, sampleRate: file.sampleRate, kbps: kbps, suspicious: false)
        default:
            let codec = ext == "mp3" ? "MP3" : "AAC"
            return Quality(codec: codec, isLossless: false, bitDepth: nil, sampleRate: file.sampleRate,
                           kbps: file.bitRate ?? measured, suspicious: false)
        }
    }

    /// Format first (a whole tier is worth more than anything else), then whether you'll actually get it soon, then
    /// resolution as a tie-breaker.
    public static func score(_ q: Quality, slot: Bool, queue: Int, speed: Int) -> Double {
        var s = Double(q.tier) * 1000
        if q.tier == 4 {
            if (q.bitDepth ?? 16) >= 24 { s += 40 }
            if (q.sampleRate ?? 44100) > 48000 { s += 30 }
        } else if let kbps = q.kbps {
            s += Double(min(kbps, 320)) / 4
        }
        if slot { s += 300 } // starts now instead of waiting in a queue
        s -= Double(min(queue, 100)) * 3
        s += min(Double(speed) / 1_000_000, 10) * 20 // up to +200 at 10 MB/s
        return s
    }

    // MARK: Results

    public struct Source: Hashable, Sendable {
        public let username: String
        public let slot: Bool
        public let queue: Int
        public let speed: Int
    }

    public struct Song: Identifiable, Hashable, Sendable {
        public var id: String { source.username + "|" + file.filename }
        public let file: PeerFile
        public let source: Source
        public let quality: Quality
        public let score: Double
        public let title: String
        public let artist: String?
        public let context: String // "Artist · Album (Year)"
        public var otherSources = 0
    }

    public struct Album: Identifiable, Hashable, Sendable {
        public var id: String { source.username + "|" + directory }
        public let directory: String
        public let source: Source
        public let tracks: [PeerFile]
        public let quality: Quality // the weakest track's, so one MP3 in a FLAC folder shows
        public let score: Double
        public let name: String
        public let artist: String?
        public let year: String?
        public let rawName: String // the folder as shared, for the tooltip
        public var otherSources = 0

        public var size: Int64 { tracks.reduce(0) { $0 + $1.size } }
    }

    /// Turns raw responses into Spotify-style sections: a few best songs, then albums (folders with 3+ tracks).
    public static func rank(_ responses: [PeerResponse], query: String) -> (songs: [Song], albums: [Album]) {
        let all = everyCopy(responses)
        return (dedupeSongs(all.songs, query: query), dedupeAlbums(all.albums, query: query))
    }

    /// Every song and album folder in the responses, scored, before copies of the same thing are merged.
    public static func everyCopy(_ responses: [PeerResponse]) -> (songs: [Song], albums: [Album]) {
        var songs: [Song] = []
        var albums: [Album] = []

        for r in responses {
            let source = Source(username: r.username, slot: r.hasFreeUploadSlot, queue: r.queueLength, speed: r.uploadSpeed)
            let audio = r.files.filter { playable.contains(PeerPath.ext($0.filename)) }
            for (dir, files) in Dictionary(grouping: audio, by: { PeerPath.directory($0.filename) }) {
                let parts = PeerPath.parts(dir)
                let folderName = parts.last ?? dir
                let parent = parts.count >= 2 ? parts[parts.count - 2] : nil
                let folder = Names.folder(folderName)
                let folderArtist = folder.artist ?? (isGeneric(parent) ? nil : parent.map(Names.words))
                let albumLabel = folder.album + (folder.year.map { " (\($0))" } ?? "")
                let scored = files.map { f -> (PeerFile, Quality, Double) in
                    let q = quality(of: f)
                    return (f, q, score(q, slot: source.slot, queue: source.queue, speed: source.speed))
                }
                for (f, q, s) in scored {
                    let named = Names.song(PeerPath.name(f.filename), folderArtist: folderArtist)
                    let artist = named.artist ?? folderArtist
                    songs.append(Song(file: f, source: source, quality: q, score: s, title: named.title, artist: artist,
                                      context: [artist, albumLabel].compactMap { $0 }.joined(separator: " · ")))
                }
                guard files.count >= 3, let weakest = scored.min(by: { $0.1.tier < $1.1.tier }) else { continue }
                let average = scored.map(\.2).reduce(0, +) / Double(scored.count)
                albums.append(Album(
                    directory: dir, source: source,
                    tracks: files.sorted { $0.filename.localizedStandardCompare($1.filename) == .orderedAscending },
                    quality: weakest.1,
                    score: average + Double(min(files.count, 20)) * 3,
                    name: folder.album, artist: folderArtist, year: folder.year, rawName: folderName
                ))
            }
        }
        return (songs, albums)
    }

    /// Other people's copies of the same album, best first: same name, about the same number of tracks, and not
    /// already known to be too small for lossless. What a job falls back on when its copy turns out fake or fails.
    public static func alternatives(to album: Album, in responses: [PeerResponse]) -> [Album] {
        let name = normalized(album.name)
        return everyCopy(responses).albums
            .filter { $0.id != album.id && normalized($0.name) == name && abs($0.tracks.count - album.tracks.count) <= 1 && !$0.quality.suspicious }
            .sorted { $0.score > $1.score }
    }

    /// The same for a song: same title, length within a few seconds.
    public static func alternatives(to song: Song, in responses: [PeerResponse]) -> [Song] {
        let title = normalized(song.title), length = song.file.length ?? 0
        return everyCopy(responses).songs
            .filter { $0.id != song.id && normalized($0.title) == title && abs(($0.file.length ?? 0) - length) <= 4 && !$0.quality.suspicious }
            .sorted { $0.score > $1.score }
    }

    /// How well a name answers what was typed: the whole thing beats a part of something longer.
    private static func relevance(title: String, artist: String?, query: String) -> Double {
        let q = Names.key(query)
        guard !q.isEmpty else { return 0 }
        let t = Names.key(title), a = Names.key(artist ?? "")
        if t == q || a + t == q || t + a == q { return 600 }
        if t.contains(q) || (a + t).contains(q) { return 200 }
        return 0
    }

    /// The same song is usually shared by dozens of people. Keep the best copy of each, and let the number of copies
    /// count as popularity, which is the closest Soulseek gets to "this is the one you meant".
    private static func dedupeSongs(_ songs: [Song], query: String) -> [Song] {
        let groups = Dictionary(grouping: songs) { s in
            normalized(s.title) + "|" + String((s.file.length ?? 0) / 4)
        }
        return groups.values
            .compactMap { copies -> Song? in
                guard var best = copies.max(by: { $0.score < $1.score }) else { return nil }
                best.otherSources = copies.count - 1
                return best
            }
            .map { s in (s, s.score + Double(min(s.otherSources, 30)) * 15 + relevance(title: s.title, artist: s.artist, query: query)) }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
            .prefix(8)
            .map { $0 }
    }

    private static func dedupeAlbums(_ albums: [Album], query: String) -> [Album] {
        let groups = Dictionary(grouping: albums) { a in
            normalized(a.name) + "|\(a.tracks.count)|" + a.quality.label + (a.quality.suspicious ? "|fake" : "")
        }
        return groups.values
            .compactMap { copies -> Album? in
                guard var best = copies.max(by: { $0.score < $1.score }) else { return nil }
                best.otherSources = copies.count - 1
                return best
            }
            .map { a in (a, a.score + relevance(title: a.name, artist: a.artist, query: query) * 0.6) }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
            .prefix(40)
            .map { $0 }
    }

    private static func normalized(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Share roots, A–Z buckets and catch-all folders say nothing about the artist.
    private static func isGeneric(_ name: String?) -> Bool {
        guard let n = name?.lowercased() else { return true }
        return n.count <= 2 || n.hasPrefix("@@") || n.contains("music") || n.contains("flac") || ["music", "mp3", "flac", "albums", "downloads", "complete", "shared", "musik", "musique"].contains(n)
    }
}
