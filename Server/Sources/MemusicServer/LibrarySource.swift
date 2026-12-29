import Foundation
import MeMusicCore

/// Music you already have: one or more folders on the server (in Docker, mounted read-only). Every folder holding
/// audio files is an album; searching matches artist, album and title tags; fetching copies the files (the originals
/// are never touched or moved). Delivered copies aren't archived again, since they're already in your library.
///
/// The index is built on first use and refreshed when it's ten minutes old. Tags are cached by path, size and
/// modification time, so a refresh only reads what's new or changed.
public actor LibrarySource: Source {
    public nonisolated let id = "library"
    public nonisolated let name = "Your library"
    public nonisolated let archivesDeliveries = false

    struct Track: Codable, Sendable {
        var path: String
        var title: String
        var artist: String?
        var album: String?
        var albumArtist: String?
        var number: Int?
        var seconds: Double
        var bytes: Int64
        var format: AudioFormat
        var kbps: Int?
        /// When the file last changed, seconds since 1970, as the scan found it.
        var modified: Double?
    }

    struct Album: Codable, Sendable {
        var folder: String
        var title: String
        var artist: String?
        var year: String?
        var tracks: [Track]
        var images: [String]
    }

    /// What an offer points at.
    struct Payload: Codable {
        var folder: String
        /// A single song: its path. nil: the whole album.
        var track: String?
    }

    private struct Cached: Codable {
        var size: Int64
        var modified: Double
        var track: Track
    }

    private let roots: [URL]
    private let cacheFile: URL
    private var albums: [Album] = []
    private var indexed: Date?
    /// Counts what was filed: one that came while the folders were being walked may have been missed.
    private var changes = 0
    private var indexing: Task<Void, Never>?

    public init(roots: [URL], cache: URL) {
        self.roots = roots
        cacheFile = cache
    }

    public func status() async -> SourceStatus {
        let missing = roots.filter { !FileManager.default.fileExists(atPath: $0.path) }
        if !missing.isEmpty {
            return SourceStatus(
                id: id, name: name, ready: false,
                detail: "can't find \(missing.map(\.path).joined(separator: ", "))")
        }
        await ensureIndex()
        let songs = albums.reduce(0) { $0 + $1.tracks.count }
        return SourceStatus(
            id: id, name: name, ready: true, detail: "\(albums.count) albums, \(songs) songs")
    }

    // MARK: Searching

    public nonisolated func search(_ query: String) -> AsyncThrowingStream<SourceResults, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.ensureIndex()
                let offers = await self.matches(query)
                continuation.yield(SourceResults(offers: offers, answered: offers.isEmpty ? 0 : 1))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Every word typed has to appear somewhere in the artist, album or title. Albums first, then songs.
    private func matches(_ query: String) -> [Offer] {
        let words = query.split(whereSeparator: \.isWhitespace).map { comparable(String($0)) }
            .filter { !$0.isEmpty }
        guard !words.isEmpty else { return [] }
        func hit(_ text: String) -> Bool {
            let t = comparable(text)
            return words.allSatisfy { t.contains($0) }
        }

        var albumOffers: [Offer] = []
        var songOffers: [Offer] = []
        for album in albums {
            // Folders of loose songs (Songs, Singles, Unsorted) aren't albums; their songs still count one by one.
            let loose = Self.looseFolders.contains(
                URL(fileURLWithPath: album.folder).lastPathComponent.lowercased())
            if !loose, hit("\(album.artist ?? "") \(album.title) \(album.year ?? "")"),
                let offer = try? offer(album)
            {
                albumOffers.append(offer)
            }
            for track in album.tracks
            where hit(
                "\(track.artist ?? album.artist ?? "") \(track.title) \(track.album ?? album.title)"
            ) {
                if let offer = try? offer(track, in: album) { songOffers.append(offer) }
            }
        }
        return Array(albumOffers.prefix(20)) + Array(songOffers.prefix(20))
    }

    private func offer(_ album: Album) throws -> Offer {
        let first = album.tracks.first?.format
        let lossless = album.tracks.allSatisfy(\.format.isLossless)
        let candidate = Candidate(
            id: stableID("l", album.folder), source: id, kind: .album, title: album.title,
            artist: album.artist,
            files: album.tracks.count, bytes: album.tracks.reduce(0) { $0 + $1.bytes },
            seconds: Int(album.tracks.reduce(0) { $0 + $1.seconds }),
            format: first?.soundsLike ?? "FLAC",
            bitDepth: lossless ? first?.bitDepth : nil,
            sampleRate: first.map { Int($0.sampleRate) },
            bitrate: lossless ? nil : album.tracks.compactMap(\.kbps).min(),
            tier: Self.tier(album.tracks),
            flags: album.images.isEmpty ? [] : [.coverIncluded],
            availability: .init(freeSlot: true, queue: 0, speed: 0))
        var c = candidate
        c.year = album.year
        return try Offer(candidate: c, payload: Payload(folder: album.folder, track: nil))
    }

    private func offer(_ track: Track, in album: Album) throws -> Offer {
        var c = Candidate(
            id: stableID("l", track.path), source: id, kind: .song, title: track.title,
            artist: track.artist ?? album.artist,
            files: 1, bytes: track.bytes, seconds: Int(track.seconds), format: track.format.soundsLike,
            bitDepth: track.format.isLossless ? track.format.bitDepth : nil,
            sampleRate: Int(track.format.sampleRate),
            bitrate: track.format.isLossless ? nil : track.kbps, tier: Self.tier([track]),
            flags: [],
            availability: .init(freeSlot: true, queue: 0, speed: 0))
        c.context = [track.artist ?? album.artist, track.album ?? album.title].compactMap { $0 }
            .joined(separator: " · ")
        return try Offer(candidate: c, payload: Payload(folder: album.folder, track: track.path))
    }

    /// The API's tier: 0 lossless, 1 MP3 320 / AAC 256+, 2 V0–256, 3 lower. The weakest track decides.
    private static func tier(_ tracks: [Track]) -> Int {
        tracks.map { t -> Int in
            if t.format.isLossless { return 0 }
            guard let kbps = t.kbps else { return 3 }
            if kbps >= 300 || (t.format.codec == "AAC" && kbps >= 250) { return 1 }
            return kbps >= 190 ? 2 : 3
        }.max() ?? 3
    }

    public func alternatives(to offer: Offer) async -> [Offer] { [] }

    /// The same folders the app treats as loose songs rather than albums.
    static let looseFolders: Set = ["songs", "singles", "unsorted"]

    // MARK: Fetching

    /// Copies (hard-links when it can, which costs no space) into the request's folder. The originals stay put.
    public func fetch(
        _ offer: Offer, into directory: URL, report: @escaping @Sendable (FetchEvent) async -> Void
    ) async throws {
        let payload = try offer.decode(Payload.self)
        // Right after a restart the folder hasn't been looked through yet.
        await ensureIndex()
        guard let album = albums.first(where: { $0.folder == payload.folder }) else {
            throw FetchFailure("It's no longer in the library folder")
        }
        var paths = payload.track.map { [$0] } ?? album.tracks.map(\.path) + album.images
        paths = paths.filter { FileManager.default.fileExists(atPath: $0) }
        guard !paths.isEmpty else { throw FetchFailure("It's no longer in the library folder") }

        await report(
            .note(
                stage: "ask",
                text:
                    "Found in your library: \(URL(fileURLWithPath: album.folder).lastPathComponent). Copying \(paths.count) files; the originals stay where they are."
            ))
        var files = paths.map { p in
            Job.FileProgress(
                name: URL(fileURLWithPath: p).lastPathComponent, size: Self.size(p), bytes: 0,
                state: "waiting", speed: nil, place: nil)
        }
        let total = max(1, files.reduce(0) { $0 + $1.size })
        var done: Int64 = 0
        for (n, path) in paths.enumerated() {
            try Task.checkCancellation()
            let source = URL(fileURLWithPath: path)
            let target = directory.appending(path: source.lastPathComponent)
            try? FileManager.default.removeItem(at: target)
            do {
                do { try FileManager.default.linkItem(at: source, to: target) } catch {
                    try FileManager.default.copyItem(at: source, to: target)
                }
            } catch {
                throw FetchFailure(
                    "Couldn't copy \(source.lastPathComponent): \(error.localizedDescription)")
            }
            done += files[n].size
            files[n].bytes = files[n].size
            files[n].state = "done"
            await report(.files(files))
            await report(.landed(target.lastPathComponent))
            await report(
                .progress(fraction: Double(done) / Double(total), speed: nil, eta: nil, place: nil))
        }
        await report(.note(stage: "download", text: "All \(paths.count) files copied."))
    }

    public func cancel(_ offer: Offer) async {}

    /// Look again the next time it's asked, rather than when the index is ten minutes old: something was just filed.
    func invalidate() {
        indexed = nil
        changes += 1
    }

    func snapshot() async -> [Album] {
        await ensureIndex()
        return albums
    }

    // MARK: Indexing

    private func ensureIndex() async {
        if let indexed, indexed.timeIntervalSinceNow > -600 { return }
        if let indexing {
            await indexing.value
            return
        }
        let roots = roots, cacheFile = cacheFile, seen = changes
        let task = Task.detached(priority: .utility) { Self.scan(roots, cacheFile: cacheFile) }
        indexing = Task { [weak self] in
            let result = await task.value
            await self?.finishIndex(result, seen)
        }
        await indexing?.value
    }

    private func finishIndex(_ result: [Album], _ seen: Int) {
        albums = result
        indexed = changes == seen ? .now : nil
        indexing = nil
        log("library: \(result.count) albums, \(result.reduce(0) { $0 + $1.tracks.count }) songs")
    }

    /// Walks the folders, reading tags for new or changed files only.
    private nonisolated static func scan(_ roots: [URL], cacheFile: URL) -> [Album] {
        let fm = FileManager.default
        let cache = JSONFile<[String: Cached]>(url: cacheFile)
        let old = cache.load() ?? [:]
        var fresh: [String: Cached] = [:]
        var byFolder: [String: (tracks: [Track], images: [String])] = [:]
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]

        for root in roots {
            guard
                let walker = fm.enumerator(
                    at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
            else { continue }
            while let url = walker.nextObject() as? URL {
                guard let values = try? url.resourceValues(forKeys: Set(keys)),
                    values.isRegularFile == true
                else { continue }
                let ext = url.pathExtension.lowercased()
                let folder = url.deletingLastPathComponent().path
                if AudioFiles.images.contains(ext) {
                    byFolder[folder, default: ([], [])].images.append(url.path)
                    continue
                }
                guard AudioFiles.playable.contains(ext) else { continue }
                let size = Int64(values.fileSize ?? 0)
                let modified = values.contentModificationDate?.timeIntervalSince1970 ?? 0
                var track: Track
                if let hit = old[url.path], hit.size == size, hit.modified == modified {
                    track = hit.track
                } else if let read = readTrack(url, size: size) {
                    track = read
                } else {
                    continue
                }
                track.modified = modified > 0 ? modified : nil
                fresh[url.path] = Cached(size: size, modified: modified, track: track)
                byFolder[folder, default: ([], [])].tracks.append(track)
            }
        }
        cache.save(fresh)

        return byFolder.compactMap { folder, content -> Album? in
            guard !content.tracks.isEmpty else { return nil }
            let tracks = content.tracks.sorted {
                ($0.number ?? .max, $0.path) < ($1.number ?? .max, $1.path)
            }
            let guess = Names.folder(URL(fileURLWithPath: folder).lastPathComponent)
            // Album and artist from the tags (whatever most tracks say), else from the folder's name.
            return Album(
                folder: folder, title: mostCommon(tracks.compactMap(\.album)) ?? guess.album,
                artist: mostCommon(tracks.compactMap { $0.albumArtist ?? $0.artist })
                    ?? guess.artist,
                year: guess.year, tracks: tracks, images: content.images.sorted())
        }
        .sorted { ($0.artist ?? "", $0.title) < ($1.artist ?? "", $1.title) }
    }

    private nonisolated static func mostCommon(_ values: [String]) -> String? {
        Dictionary(grouping: values, by: { $0 }).max { $0.value.count < $1.value.count }?.key
    }

    /// A file's tags, length and format (FLAC read directly, anything else through ffprobe). Also what a play-now
    /// request offers each track as.
    nonisolated static func readTrack(_ url: URL, size: Int64) -> Track? {
        if url.pathExtension.lowercased() == "flac" {
            guard let info = FLACReader.read(url) else { return nil }
            let c = info.comments
            return Track(
                path: url.path, title: c["TITLE"] ?? MeMusicCore.Track.titleFromFilename(url),
                artist: c["ARTIST"] ?? c["ALBUMARTIST"],
                album: c["ALBUM"], albumArtist: c["ALBUMARTIST"],
                number: c["TRACKNUMBER"].flatMap { Int($0.prefix(while: \.isNumber)) },
                seconds: info.duration, bytes: size,
                format: AudioFormat(
                    codec: "FLAC", sampleRate: info.sampleRate, bitDepth: info.bitDepth, madeFrom: c[AudioFormat.madeFromTag]),
                kbps: c[AudioFormat.madeFromTag].flatMap { Int($0.split(separator: " ").last ?? "") })
        }
        guard let probe = FFmpeg.probe(url) else { return nil }
        let t = probe.tags
        return Track(
            path: url.path, title: t["TITLE"] ?? MeMusicCore.Track.titleFromFilename(url),
            artist: t["ARTIST"] ?? t["ALBUM_ARTIST"],
            album: t["ALBUM"], albumArtist: t["ALBUM_ARTIST"],
            number: t["TRACK"].flatMap { Int($0.prefix(while: \.isNumber)) },
            seconds: probe.duration, bytes: size,
            format: probe.format, kbps: probe.bitRate.map { $0 / 1000 })
    }

    private static func size(_ path: String) -> Int64 {
        Int64(
            (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)??
                .int64Value ?? 0)
    }
}
