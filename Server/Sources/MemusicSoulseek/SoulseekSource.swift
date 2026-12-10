import Foundation
import MemusicServer
import MeMusicCore
import SoulseekKit

/// The Soulseek source, through slskd (a headless Soulseek client) running beside the server, reached over its
/// REST API. A separate module: the server core doesn't know Soulseek exists.
///
/// Search: one slskd search, polled while answers trickle in, stopped early once it has heard enough, ranked with
/// `Ranking` (format first, then who'll send it soonest). Fetch: list the sharer's folder (a search only returns the
/// files that matched the words), ask for everything in it, follow slskd's transfer list, then move the files from
/// slskd's downloads folder into the request's folder.
public actor SoulseekSource: Source {
    public nonisolated let id = "soulseek"
    public nonisolated let name = "Soulseek"
    public nonisolated let archivesDeliveries = true

    /// Who shares it and which files. Lives in `Offer.payload`; never leaves the server.
    struct Pick: Codable {
        var username: String
        /// The remote folder (an album's, or the one a song sits in).
        var directory: String
        /// An album: the tracks the search found. A song: the one file.
        var files: [PeerFile]
    }

    private let slskd: Slskd
    /// slskd's downloads folder as this server sees it.
    private let incoming: URL
    /// The last searches' raw answers, for finding other copies of something (`alternatives`). Kept an hour.
    private var recent: [String: (responses: [PeerResponse], album: Ranking.Album?, song: Ranking.Song?, at: Date)] = [:]

    /// Nothing moved for this long: give up on the copy. Waiting in a queue gets longer than a stalled transfer.
    static let queuedLimit: TimeInterval = 15 * 60
    static let stalledLimit: TimeInterval = 5 * 60

    public init(slskd: Slskd, incoming: URL) {
        self.slskd = slskd
        self.incoming = incoming
    }

    public func status() async -> SourceStatus {
        do {
            let server = try await slskd.server()
            let on = server.isLoggedIn == true
            let (used, waiting) = await gate.snapshot()
            let budget = "\(used) of \(Self.searchLimit.count) searches in the last \(Int(Self.searchLimit.per)) s"
                + (waiting > 0 ? ", \(waiting) waiting" : "")
            return SourceStatus(id: id, name: name, ready: on,
                                detail: on ? (server.username.map { "logged in as \($0)" } ?? "logged in") + " · " + budget
                                    : "slskd is up but not logged in (check its log)")
        } catch {
            return SourceStatus(id: id, name: name, ready: false, detail: "can't reach slskd: \(error.localizedDescription)")
        }
    }

    // MARK: Searching

    public nonisolated func search(_ query: String) -> AsyncThrowingStream<SourceResults, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.follow(query) { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Soulseek quietly stops answering clients that search much faster than 30 per 220 s (the limit the community's
    /// batch downloaders use). One gate for the whole server, whoever is searching, handed out by priority
    /// (`Requester`): people before playlist imports, and 6 of the 30 kept for people, so a typed search never
    /// waits a whole window behind an import.
    static let searchLimit = (count: 30, per: 220.0, reserve: 6)
    private let gate = RateGate(limit: searchLimit.count, per: searchLimit.per, reserve: searchLimit.reserve)

    private func follow(_ query: String, yield: (SourceResults) -> Void) async throws {
        await gate.enter(Requester.current ?? .anonymous)
        let search = try await slskd.startSearch(query)
        let started = Date()
        var lastCount = 0, rankedCount = -1
        var lastChange = Date(), lastFetch = Date.distantPast
        var stopped = false

        while true {
            try await Task.sleep(for: .milliseconds(600))
            let info = try await slskd.search(search.id)
            let count = info.responseCount ?? 0
            if count != lastCount { lastCount = count; lastChange = .now }
            let elapsed = Date().timeIntervalSince(started)
            // Re-rank at most every 1.2 s: responses can be a few MB once 200 people have answered.
            if count != rankedCount, info.isComplete || Date().timeIntervalSince(lastFetch) >= 1.2 {
                let responses = try await slskd.responses(search.id)
                lastFetch = .now
                rankedCount = count
                yield(rank(responses, query: query))
            }
            if info.isComplete || elapsed > 30 { break }
            if !stopped, Self.enough(count: count, elapsed: elapsed, quiet: Date().timeIntervalSince(lastChange)) {
                stopped = true
                try? await slskd.stopSearch(search.id) // slskd keeps what arrived and reports Completed
            }
        }
        yield(rank(try await slskd.responses(search.id), query: query))
        // Tidy up later: deleting at once races slskd's own bookkeeping for the search.
        let slskd = slskd
        Task { try? await Task.sleep(for: .seconds(60)); try? await slskd.deleteSearch(search.id) }
    }

    private func rank(_ responses: [PeerResponse], query: String) -> SourceResults {
        recent = recent.filter { $0.value.at.timeIntervalSinceNow > -3600 }
        let ranked = Ranking.rank(responses, query: query)
        var offers: [Offer] = []
        for album in ranked.albums {
            guard let offer = try? Self.offer(album) else { continue }
            recent[offer.candidate.id] = (responses, album, nil, .now)
            offers.append(offer)
        }
        for song in ranked.songs {
            guard let offer = try? Self.offer(song) else { continue }
            recent[offer.candidate.id] = (responses, nil, song, .now)
            offers.append(offer)
        }
        return SourceResults(offers: offers, answered: responses.count)
    }

    static func offer(_ album: Ranking.Album) throws -> Offer {
        let id = stableID("c", album.source.username + "|" + album.directory)
        return try Offer(candidate: Candidate(album: album, id: id, source: "soulseek"),
                         payload: Pick(username: album.source.username, directory: album.directory, files: album.tracks))
    }

    static func offer(_ song: Ranking.Song) throws -> Offer {
        let id = stableID("c", song.source.username + "|" + song.file.filename)
        return try Offer(candidate: Candidate(song: song, id: id, source: "soulseek"),
                         payload: Pick(username: song.source.username, directory: PeerPath.directory(song.file.filename), files: [song.file]))
    }

    public func alternatives(to offer: Offer) async -> [Offer] {
        guard let found = recent[offer.candidate.id] else { return [] }
        if let album = found.album {
            return Ranking.alternatives(to: album, in: found.responses).prefix(5).compactMap { try? Self.offer($0) }
        }
        if let song = found.song {
            return Ranking.alternatives(to: song, in: found.responses).prefix(5).compactMap { try? Self.offer($0) }
        }
        return []
    }

    /// When a search has heard enough. Plenty of answers ends it at once; a few end it once they stop coming;
    /// nothing at all keeps listening, since rare music takes a while to be found.
    static func enough(count: Int, elapsed: TimeInterval, quiet: TimeInterval) -> Bool {
        if count >= 120 { return true }
        if count >= 40, elapsed >= 2.5 { return true }
        if count >= 1, elapsed >= 4, quiet >= 1.5 { return true }
        return count >= 1 && elapsed >= 7
    }

    // MARK: Fetching

    public func fetch(_ offer: Offer, into directory: URL, report: @escaping @Sendable (FetchEvent) async -> Void) async throws {
        let pick = try offer.decode(Pick.self)
        let album = offer.candidate.kind == .album

        // After a server restart the transfers may already be under way: follow them rather than ask twice.
        var keys = (try? await mine(pick, album: album))?.filter { !$0.isFinished || $0.succeeded }.map(\.key) ?? []
        if keys.isEmpty {
            var files = pick.files
            var listed = false
            if album, let listing = try? await slskd.directory(pick.username, pick.directory) {
                let keep = listing.filter { Ranking.playable.contains(PeerPath.ext($0.filename)) || Ranking.images.contains(PeerPath.ext($0.filename)) }
                if keep.contains(where: { Ranking.playable.contains(PeerPath.ext($0.filename)) }) {
                    files = keep
                    listed = true
                }
            }
            do {
                try await slskd.enqueue(pick.username, files)
            } catch {
                throw FetchFailure("Couldn't ask the sharer (\(error.localizedDescription))")
            }
            keys = files.map { pick.username + "|" + $0.filename }
            let tracks = files.filter { Ranking.playable.contains(PeerPath.ext($0.filename)) }.count
            await report(.note(stage: "ask", text: (listed ? "Listed the sharer's folder, then asked" : "Asked the sharer")
                + " for \(files.count) files" + (files.count > tracks ? " (\(tracks) tracks + \(files.count - tracks) other)" : "")
                + ", \(Self.bytes(files.reduce(0) { $0 + $1.size })). Their Soulseek client decides when to send."))
        } else {
            await report(.note(stage: "ask", text: "Picked up the \(keys.count) transfers already under way."))
        }

        let started = Date()
        var lastMovement = Date(), bytesSeen: Int64 = 0, lastPlace: Int?, done: Set<String> = [], failures = 0
        while true {
            try await Task.sleep(for: .milliseconds(1500))
            guard let all = try? await slskd.downloads() else {
                failures += 1
                if failures > 80 { throw FetchFailure("Lost touch with slskd") } // two minutes
                continue
            }
            failures = 0
            let byKey = Dictionary(all.map { ($0.key, $0) }, uniquingKeysWith: { a, b in a.isFinished ? b : a })
            let known = keys.compactMap { byKey[$0] }
            if known.isEmpty {
                if Date().timeIntervalSince(started) > 120 { throw FetchFailure("The sharer never answered") }
                continue
            }

            await report(.files(known.map { t in
                let state = t.succeeded ? "done" : t.isFinished ? "failed" : t.state.contains("InProgress") ? "downloading" : "queued"
                return Job.FileProgress(name: PeerPath.name(t.filename), size: t.size, bytes: t.succeeded ? t.size : t.bytesTransferred,
                                        state: state, speed: state == "downloading" ? t.averageSpeed : nil, place: t.placeInQueue)
            }))
            for t in known where t.succeeded && !done.contains(t.key) {
                done.insert(t.key)
                await report(.note(stage: "download", text: "Got \(PeerPath.name(t.filename)) (\(Self.bytes(t.size)))."))
            }

            let audio = known.filter { Ranking.playable.contains(PeerPath.ext($0.filename)) }
            // Every track is in; a cover image that failed doesn't matter.
            if known.count == keys.count, known.allSatisfy(\.isFinished), !audio.isEmpty, audio.allSatisfy(\.succeeded) {
                try await collect(known.filter(\.succeeded), into: directory, started: started, report: report)
                return
            }
            if let failed = audio.first(where: { $0.isFinished && !$0.succeeded }) { throw FetchFailure(failed.failure) }

            let total = known.reduce(Int64(0)) { $0 + $1.size }
            let got = known.reduce(Int64(0)) { $0 + ($1.succeeded ? $1.size : $1.bytesTransferred) }
            let place = got == 0 ? known.compactMap(\.placeInQueue).min() : nil
            let speed = known.filter { $0.state.contains("InProgress") }.compactMap(\.averageSpeed).reduce(0, +)
            if let place, place != lastPlace {
                await report(.note(stage: "queue", text: "#\(place) in the sharer's queue. They send to a few people at a time; the rest wait in line."))
            }
            lastPlace = place
            if got > 0, bytesSeen == 0 {
                await report(.note(stage: "download", text: "The sharer started sending" + (speed > 0 ? ", \(Self.rate(speed))" : "") + ". It comes straight from them to slskd, peer to peer."))
            }
            await report(.progress(fraction: total > 0 ? Double(got) / Double(total) : 0, speed: speed > 0 ? speed : nil,
                                   eta: speed > 0 ? Double(total - got) / speed : nil, place: place))
            if got > bytesSeen {
                bytesSeen = got
                lastMovement = .now
            }
            let quiet = Date().timeIntervalSince(lastMovement)
            if quiet > (got == 0 ? Self.queuedLimit : Self.stalledLimit) {
                throw FetchFailure(got == 0 ? "Waited too long in the sharer's queue" : "The download stalled")
            }
        }
    }

    /// slskd saves to <incoming>/<remote folder's name>/<file>. Move them into the request's folder.
    private func collect(_ transfers: [Slskd.Transfer], into target: URL, started: Date,
                         report: @Sendable (FetchEvent) async -> Void) async throws {
        let fm = FileManager.default
        var sources: Set<URL> = []
        for t in transfers {
            let dir = incoming.appending(path: PeerPath.parts(PeerPath.directory(t.filename)).last ?? "")
            guard let local = Self.locate(PeerPath.name(t.filename), size: t.size, in: dir) else {
                if Ranking.playable.contains(PeerPath.ext(t.filename)) {
                    throw FetchFailure("Downloaded, but \(PeerPath.name(t.filename)) wasn't in \(dir.path)")
                }
                continue
            }
            let dest = target.appending(path: local.lastPathComponent)
            try? fm.removeItem(at: dest)
            do { try fm.moveItem(at: local, to: dest) } catch {
                throw FetchFailure("Couldn't move the download: \(error.localizedDescription)")
            }
            sources.insert(dir)
        }
        for dir in sources where ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).allSatisfy({ $0.hasPrefix(".") }) {
            try? fm.removeItem(at: dir)
        }
        for t in transfers { try? await slskd.remove(t) } // keep slskd's list tidy
        let took = Date().timeIntervalSince(started)
        let bytes = transfers.reduce(Int64(0)) { $0 + $1.size }
        await report(.note(stage: "download", text: "All \(transfers.count) files in after \(Self.duration(took)) (\(Self.rate(Double(bytes) / max(took, 1))) on average). "
            + "Moved out of slskd's downloads into the inbox, where nothing reaches the phone until it passes."))
    }

    public func cancel(_ offer: Offer) async {
        guard let pick = try? offer.decode(Pick.self), let transfers = try? await mine(pick, album: offer.candidate.kind == .album) else { return }
        for t in transfers {
            if !t.isFinished { try? await slskd.cancel(t) }
            try? await slskd.remove(t)
        }
    }

    /// This pick's transfers in slskd's list: the whole remote folder for an album, the one file for a song.
    private func mine(_ pick: Pick, album: Bool) async throws -> [Slskd.Transfer] {
        let files = Set(pick.files.map(\.filename))
        return try await slskd.downloads().filter {
            $0.username == pick.username && (album ? PeerPath.directory($0.filename) == pick.directory : files.contains($0.filename))
        }
    }

    /// slskd can tidy a name (characters some file systems refuse), so fall back to a file of the same size.
    static func locate(_ name: String, size: Int64, in dir: URL) -> URL? {
        let exact = dir.appending(path: name)
        if FileManager.default.fileExists(atPath: exact.path) { return exact }
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.first { (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) == size } ?? false }
    }

    static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
    static func rate(_ bytesPerSecond: Double) -> String { bytes(Int64(bytesPerSecond)) + "/s" }
    static func duration(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return s < 60 ? "\(s) s" : s < 3600 ? "\(s / 60) min \(s % 60) s" : "\(s / 3600) h \(s / 60 % 60) min"
    }
}
