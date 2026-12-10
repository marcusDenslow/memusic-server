import Foundation
import MeMusicCore

public extension Candidate {
    /// An album result as the phone sees it. `coverIncluded` is nil when nobody has looked at the folder yet.
    init(album: Ranking.Album, id: String, source: String, coverIncluded: Bool? = nil) {
        let q = album.quality
        let seconds = album.tracks.compactMap(\.length).reduce(0, +)
        var flags: [Flag] = []
        if q.suspicious { flags.append(.tooSmall) }
        if coverIncluded == true { flags.append(.coverIncluded) }
        self.init(id: id, source: source, kind: .album, title: album.name, artist: album.artist, files: album.tracks.count,
                  bytes: album.size, seconds: seconds > 0 ? seconds : nil, format: q.codec, bitDepth: q.bitDepth,
                  sampleRate: q.sampleRate, bitrate: q.isLossless ? nil : q.kbps, tier: 4 - q.tier, flags: flags,
                  availability: Availability(freeSlot: album.source.slot, queue: album.source.queue, speed: album.source.speed))
        year = album.year
        copies = album.otherSources + 1
    }

    init(song: Ranking.Song, id: String, source: String) {
        let q = song.quality
        self.init(id: id, source: source, kind: .song, title: song.title, artist: song.artist, files: 1, bytes: song.file.size,
                  seconds: song.file.length, format: q.codec, bitDepth: q.bitDepth, sampleRate: q.sampleRate,
                  bitrate: q.isLossless ? nil : q.kbps, tier: 4 - q.tier, flags: q.suspicious ? [.tooSmall] : [],
                  availability: Availability(freeSlot: song.source.slot, queue: song.source.queue, speed: song.source.speed))
        context = song.context
        copies = song.otherSources + 1
    }
}
