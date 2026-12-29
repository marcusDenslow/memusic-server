import Foundation
import MeMusicCore

/// Upgrades to lossless: albums a phone has only as MP3 or AAC, one search each (a few seconds apart, behind people
/// searching, as imports are), and the best lossless copy whose title, artist and track count fit, requested as an
/// ordinary request marked `replaces` the phone's album. The phone swaps the files in under the songs it has, so
/// playlists, likes and listening history carry over. Saved as it goes; a restart carries on.
///
/// Users take turns, an album at a time, the highest priority first (`Requester.before`).
public actor Upgrader {
    struct Record: Codable, Sendable {
        var status: UpgradeStatus
        var wanted: UpgradeWanted
        var quality: ImportQuality
        var user: String
        /// Not out of the owner's folder (`KeepRule`).
        var own: Bool?
        /// Which device asked (`Pipeline.Record.device`).
        var device: String?
    }

    private let auth: Auth
    private let searches: Searches
    private let pipeline: Pipeline
    private let store: JSONFile<[Record]>
    private var records: [Record]
    private var running = false
    private var lastTurn: [String: Date] = [:]
    /// Since when nobody could be asked (`NobodyLooked`).
    private var unanswered: Date?

    public init(config: ServerConfig, auth: Auth, searches: Searches, pipeline: Pipeline) {
        self.auth = auth
        self.searches = searches
        self.pipeline = pipeline
        store = JSONFile(url: config.data.appending(path: "upgrades.json"))
        records = store.load() ?? []
        // One that was mid-search when the server stopped goes back in line.
        for i in records.indices where records[i].status.state == "searching" { records[i].status.state = "waiting" }
    }

    public func start() { work() }

    /// Adds albums to look for. One already looked for (by its key) starts over, so "try again" is the same call.
    func add(_ request: UpgradeRequest, user: String, own: Bool = false, device: String? = nil) -> [UpgradeStatus] {
        let now = Date().timeIntervalSince1970
        for album in request.albums {
            records.removeAll { $0.user == user && $0.status.key == album.key }
            let status = UpgradeStatus(key: album.key, title: album.title, artist: album.artist, format: album.format,
                                       state: "waiting", created: now)
            records.append(Record(status: status, wanted: album, quality: request.quality, user: user, own: own ? true : nil, device: device))
        }
        store.save(records)
        log("upgrade for \(user): \(request.albums.count) \(request.albums.count == 1 ? "album" : "albums") to find lossless (\(request.quality.rawValue))")
        work()
        return list(for: user)
    }

    /// A person's upgrades, newest first. `viewer` nil: everyone's (the command line).
    func list(for viewer: String?) -> [UpgradeStatus] {
        records.filter { viewer == nil || $0.user == viewer }.map(\.status).sorted { $0.created > $1.created }
    }

    /// Forgets one; a request it made carries on (cancel that from the phone like any other).
    func remove(_ key: String, for viewer: String?) -> Bool {
        let before = records.count
        records.removeAll { $0.status.key == key && (viewer == nil || $0.user == viewer) }
        guard records.count != before else { return false }
        store.save(records)
        return true
    }

    private func set(_ key: String, user: String, _ change: (inout UpgradeStatus) -> Void) {
        guard let i = records.firstIndex(where: { $0.status.key == key && $0.user == user }) else { return }
        change(&records[i].status)
        store.save(records)
    }

    private func work() {
        guard !running else { return }
        running = true
        Task {
            while let i = await nextTurn() {
                let r = records[i]
                lastTurn[r.user] = .now
                set(r.status.key, user: r.user) { $0.state = "searching" }
                let who = await auth.requester(r.user, background: true)
                let found: (offer: Offer, alternates: [Offer])?
                do {
                    found = try await Requester.$current.withValue(who) { try await self.match(r.wanted, quality: r.quality, own: r.own == true) }
                    unanswered = nil
                } catch {
                    // Nobody could be asked, which isn't "not found": again in a while, for half a day at most.
                    let since = unanswered ?? .now
                    unanswered = since
                    if Date.now.timeIntervalSince(since) < 43200 {
                        set(r.status.key, user: r.user) { $0.state = "waiting" }
                        try? await Task.sleep(for: .seconds(60))
                        continue
                    }
                    found = nil
                }
                // Forgotten while it was being looked for: drop what was found.
                guard records.contains(where: { $0.status.key == r.status.key && $0.user == r.user }) else { continue }
                if let found {
                    let job = await pipeline.add(found.offer, alternates: found.alternates, playlist: nil, user: r.user,
                                                 replaces: r.wanted.key, device: r.device)
                    let c = found.offer.candidate
                    set(r.status.key, user: r.user) {
                        $0.state = "requested"
                        $0.job = job.id
                        $0.found = "\(c.label) · \(c.files) \(c.files == 1 ? "file" : "files")"
                    }
                    log("upgrade “\(r.wanted.title)”: found \(c.label), requested as \(job.id)")
                } else {
                    set(r.status.key, user: r.user) { $0.state = "notFound" }
                    log("upgrade “\(r.wanted.title)”: no lossless copy that fits")
                }
                try? await Task.sleep(for: .seconds(2))
            }
            running = false
        }
    }

    private func nextTurn() async -> Int? {
        guard records.contains(where: { $0.status.state == "waiting" }) else { return nil }
        let priority = await auth.priorities()
        // Only now: one may have been removed during that wait, and the indexes move.
        let open = records.indices.filter { records[$0].status.state == "waiting" }
        return open.min { a, b in
            let ua = records[a].user, ub = records[b].user
            let ra = Requester(user: ua, priority: priority[ua] ?? Int.min / 2, background: true)
            let rb = Requester(user: ub, priority: priority[ub] ?? Int.min / 2, background: true)
            return Requester.before(ra, lastTurn[ua] ?? .distantPast, rb, lastTurn[ub] ?? .distantPast)
                ?? ((records[a].status.created, a) < (records[b].status.created, b))
        }
    }

    // MARK: Matching

    /// "artist album" first, then the album's name alone (a source may find nothing under some artists' names), where the artist then has
    /// to show in the result itself.
    private func match(_ album: UpgradeWanted, quality: ImportQuality, own: Bool) async throws -> (offer: Offer, alternates: [Offer])? {
        if let seconds = album.seconds {
            let song = ImportTrack(title: album.title, artist: album.artist ?? "", album: nil, seconds: seconds, isrc: nil)
            return try await SongFinder(searches: searches, auth: auth).match(song, quality: quality, own: own, lower: false).map { ($0.offer, $0.alternates) }
        }
        let title = Self.bareAlbum(album.title)
        guard !comparable(title).isEmpty else { return nil }
        var queries = [title]
        if let artist = album.artist, !artist.isEmpty { queries.insert("\(Importer.mainArtist(artist)) \(title)", at: 0) }
        for query in queries.map(Importer.searchable) where !query.isEmpty {
            if let who = Requester.current { await auth.count(who.user, .search) }
            var results = await searches.start(query)
            let deadline = Date().addingTimeInterval(240) // as in SongFinder
            while !results.done, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(800))
                results = await searches.results(results.id) ?? results
            }
            let fits = results.candidates.enumerated().filter { Self.fits($0.element, album) && !(own && searches.isOwners($0.element)) }
            if fits.isEmpty, await searches.nobodyLooked(results.id) { throw NobodyLooked() }
            guard let best = fits.min(by: {
                Importer.rank($0.element, quality) * 1000 + $0.offset < Importer.rank($1.element, quality) * 1000 + $1.offset
            }) else { continue }
            if let picked = await searches.pick(best.element.id, own: own) {
                // Lossless stays lossless: no falling back on an MP3 if this copy fails.
                return (picked.offer, picked.alternates.filter { $0.candidate.tier == 0 })
            }
        }
        return nil
    }

    /// A lossless album, not too small to be real, named like the one on the phone, by its artist, with at least as
    /// many songs (a deluxe edition's extras are fine; fewer means another release).
    static func fits(_ c: Candidate, _ album: UpgradeWanted) -> Bool {
        guard c.kind == .album, c.tier == 0, !c.flags.contains(.tooSmall) else { return false }
        guard c.files >= album.tracks, c.files <= max(album.tracks * 2, album.tracks + 8) else { return false }
        let want = comparable(bareAlbum(album.title)), got = comparable(bareAlbum(c.title))
        guard !want.isEmpty, !got.isEmpty else { return false }
        let titled = want == got || (got.contains(want) && Double(want.count) >= Double(got.count) * 0.6)
            || (want.contains(got) && Double(got.count) >= Double(want.count) * 0.6)
        guard titled else { return false }
        if let artist = album.artist, !artist.isEmpty {
            let who = comparable(Importer.mainArtist(artist))
            let theirs = comparable((c.artist ?? "") + " " + c.title + " " + (c.context ?? ""))
            guard who.isEmpty || theirs.contains(who) || SongCheck.sameArtist(c.artist ?? "", artist) else { return false }
        }
        return true
    }

    /// "OK Computer (Remastered)", "Nevermind [Deluxe Edition]", "Blue (2011 Remaster)" → the album's own name.
    static func bareAlbum(_ title: String) -> String {
        title.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*(deluxe|remaster|edition|expanded|anniversary|bonus|version|explicit|flac|mp3|\d{4})[^\)\]]*[\)\]]"#,
                                   with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespaces)
    }
}
