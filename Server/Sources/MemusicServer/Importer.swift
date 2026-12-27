import Foundation
import MeMusicCore

/// Imports a playlist: one search per song (a few seconds apart, so the sources aren't flooded), the best matching
/// copy by the chosen quality, then an ordinary request tagged with the playlist's name, so the phone files it there
/// on delivery. Saved as it goes, so a restart carries on where it was.
///
/// Imports belong to users and take turns a song at a time: the highest-priority user's first, users of the same
/// priority alternating. Their searches queue as background work (`Requester.background`), behind people searching.
public actor Importer {
    struct Record: Codable, Sendable {
        var status: ImportStatus
        var quality: ImportQuality
        var tracks: [ImportTrack]
        /// A second pass over these track numbers only (Try missing again).
        var retry: [Int]?
        /// Whose it is. Imports from before there were users are the owner's.
        var user: String?
        var created: Double?
        /// None of its songs out of the owner's folder (`KeepRule`).
        var own: Bool?
        /// The server's owner let all of it through, whatever room its user has (`Space`).
        var allowed: Bool?
    }

    private let auth: Auth
    private let searches: Searches
    private let pipeline: Pipeline
    private let store: JSONFile<[Record]>
    private var records: [Record]
    private var running = false
    private var lastTurn: [String: Date] = [:]

    public init(config: ServerConfig, auth: Auth, searches: Searches, pipeline: Pipeline) {
        self.auth = auth
        self.searches = searches
        self.pipeline = pipeline
        store = JSONFile(url: config.data.appending(path: "imports.json"))
        var loaded = store.load() ?? []
        // A retry started by an older version: mark what's left of it as a second try.
        for i in loaded.indices where loaded[i].retry != nil && loaded[i].status.retryTotal == nil {
            let left = loaded[i].retry ?? []
            if loaded[i].status.songs == nil { loaded[i].status.songs = Self.songs(loaded[i]) }
            for n in left where n < loaded[i].status.songs!.count { loaded[i].status.songs![n].attempt = 2 }
            loaded[i].status.retryTotal = left.count
            loaded[i].status.retrySearched = 0
        }
        records = loaded
    }

    public func start() async {
        let owner = await auth.owner
        if records.contains(where: { $0.user == nil }) {
            for i in records.indices where records[i].user == nil { records[i].user = owner }
            store.save(records)
        }
        work()
    }

    private func visible(_ r: Record, to viewer: String?) -> Bool { viewer == nil || r.user == viewer }

    func add(_ request: ImportRequest, user: String, own: Bool = false) -> ImportStatus {
        var status = ImportStatus(id: "i" + randomToken(10), playlist: request.playlist, total: request.tracks.count,
                                  searched: 0, requested: 0, notFound: [], done: request.tracks.isEmpty)
        status.songs = request.tracks.map { ImportStatus.Song(title: $0.title, artist: $0.artist, state: "waiting") }
        records.append(Record(status: status, quality: request.quality, tracks: request.tracks, user: user,
                              created: Date().timeIntervalSince1970, own: own ? true : nil))
        store.save(records)
        log("import “\(request.playlist)” for \(user): \(request.tracks.count) songs, \(request.quality.rawValue)")
        work()
        return status
    }

    /// A person's playlists as their imports make them: one per playlist name (several imports into it are one, the
    /// newest's songs in its order, then any only an older one had), newest first.
    func playlists(for user: String) -> [ServerPlaylists.Wanted] {
        let mine = records.filter { $0.user == user }.sorted { ($0.created ?? 0) > ($1.created ?? 0) }
        var order: [String] = [], byName: [String: (name: String, tracks: [ImportTrack], updated: Double)] = [:]
        for r in mine {
            let key = r.status.playlist.lowercased()
            if var entry = byName[key] {
                let have = Set(entry.tracks.map { ServerPlaylists.key($0.title) + "|" + $0.artist.lowercased() })
                entry.tracks += r.tracks.filter { !have.contains(ServerPlaylists.key($0.title) + "|" + $0.artist.lowercased()) }
                byName[key] = entry
            } else {
                order.append(key)
                byName[key] = (r.status.playlist, r.tracks, r.created ?? 0)
            }
        }
        return order.compactMap { byName[$0].map { ServerPlaylists.Wanted(name: $0.name, tracks: $0.tracks, updated: $0.updated) } }
    }

    /// Imports, newest first, without the song lists.
    func list(for viewer: String?) async -> [ImportStatus] {
        let held = await pipeline.heldImports()
        return records.filter { visible($0, to: viewer) }.map { var s = $0.status; s.songs = nil; s.held = held[s.id]; return s }.reversed()
    }

    /// Everyone's, for the owner's server page: each with whose it is. `owner` for imports from before users.
    func everyone(owner: String) async -> [ImportStatus] {
        let held = await pipeline.heldImports()
        return records.map { var s = $0.status; s.songs = nil; s.user = $0.user ?? owner; s.held = held[s.id]; return s }.reversed()
    }

    /// One import with every song's state. Imports saved before songs were tracked get theirs worked out, and a song
    /// marked "waiting" that this pass has already been past was found the first time (an older retry got that wrong).
    func detail(_ id: String, for viewer: String?) async -> ImportStatus? {
        let held = await pipeline.heldImports()
        guard let r = records.first(where: { $0.status.id == id && visible($0, to: viewer) }) else { return nil }
        var s = r.status
        s.held = held[id]
        s.songs = Self.songs(r)
        for n in s.songs!.indices where s.songs![n].state == "waiting" && !Self.unprocessed(r, n) {
            s.songs![n].state = "requested"
        }
        return s
    }

    /// Not yet looked at in the pass that's running: the retry's list, or everything past `searched`.
    private static func unprocessed(_ r: Record, _ n: Int) -> Bool {
        if let retry = r.retry { return retry.contains(n) }
        return r.status.retryTotal == nil && n >= r.status.searched
    }

    private static func songs(_ r: Record) -> [ImportStatus.Song] {
        r.status.songs ?? r.tracks.enumerated().map { n, t in
            let missing = r.status.notFound.contains("\(t.artist) – \(t.title)")
            return ImportStatus.Song(title: t.title, artist: t.artist, state: n >= r.status.searched ? "waiting" : missing ? "notFound" : "requested")
        }
    }

    private func setSong(_ id: String, _ n: Int, _ state: String, job: String? = nil, attempt: Int? = nil) {
        guard let i = records.firstIndex(where: { $0.status.id == id }) else { return }
        if records[i].status.songs == nil { records[i].status.songs = Self.songs(records[i]) }
        guard n < records[i].status.songs!.count else { return }
        records[i].status.songs![n].state = state
        records[i].status.songs![n].job = job
        if let attempt { records[i].status.songs![n].attempt = attempt }
    }

    private func work() {
        guard !running else { return }
        running = true
        Task {
            while records.contains(where: { !$0.status.done }) {
                // Those left wait for room: no use asking for songs that can't come yet.
                guard let i = await nextTurn() else {
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }
                let r = records[i]
                let owner = await auth.owner
                let user = r.user ?? owner
                lastTurn[user] = .now
                // A retry walks its own list; a first pass goes in order.
                let n = r.retry?.first ?? r.status.searched
                let track = r.tracks[n]
                setSong(r.status.id, n, "searching")
                let who = await auth.requester(user, background: true)
                let found = await Requester.$current.withValue(who) { await match(track, quality: r.quality, own: r.own == true) }
                // Removed while its song was being looked for: drop what was found.
                guard records.contains(where: { $0.status.id == r.status.id }) else { continue }
                var requested: Job?
                if let found {
                    let job = await pipeline.add(found.offer, alternates: found.alternates, playlist: r.status.playlist,
                                                 importID: r.status.id, user: user,
                                                 allowed: records.first { $0.status.id == r.status.id }?.allowed == true)
                    requested = job
                }
                // Indexes move when an import is removed, so find it again after every suspension.
                guard let j = records.firstIndex(where: { $0.status.id == r.status.id }) else {
                    if let requested { _ = await pipeline.cancel(requested.id, for: nil) }
                    continue
                }
                if let requested {
                    records[j].status.requested += 1
                    setSong(r.status.id, n, "requested", job: requested.id)
                } else {
                    records[j].status.notFound.append("\(track.artist) – \(track.title)")
                    setSong(r.status.id, n, "notFound")
                }
                if records[j].retry != nil {
                    records[j].status.retrySearched = (records[j].status.retrySearched ?? 0) + 1
                    records[j].retry?.removeFirst()
                    if records[j].retry?.isEmpty == true { records[j].retry = nil }
                }
                records[j].status.searched += 1
                if records[j].status.searched >= records[j].status.total {
                    records[j].status.done = true
                    log("import “\(r.status.playlist)” done: \(records[j].status.requested) requested, \(records[j].status.notFound.count) not found")
                }
                store.save(records)
                try? await Task.sleep(for: .seconds(2))
            }
            running = false
        }
    }

    /// The unfinished import whose turn it is: highest priority, then whoever had a song looked at longest ago, then
    /// the oldest import. Indexes are only good until the next suspension, so this is read right before use.
    private func nextTurn() async -> Int? {
        guard records.contains(where: { !$0.status.done }) else { return nil }
        let priority = await auth.priorities()
        let owner = await auth.owner, held = await pipeline.heldImports()
        let open = records.indices.filter { !records[$0].status.done && held[records[$0].status.id] == nil }
        return open.min { a, b in
            let ua = records[a].user ?? owner, ub = records[b].user ?? owner
            let ra = Requester(user: ua, priority: priority[ua] ?? Int.min / 2, background: true)
            let rb = Requester(user: ub, priority: priority[ub] ?? Int.min / 2, background: true)
            return Requester.before(ra, lastTurn[ua] ?? .distantPast, rb, lastTurn[ub] ?? .distantPast)
                ?? ((records[a].created ?? 0, a) < (records[b].created ?? 0, b))
        }
    }

    /// "artist title" first. Some sources block some names (a search with "deftones" in it can come back empty), so
    /// then the title alone, then title and album: without the artist in the words, a match must show the artist in
    /// its folder or file names. Title and length must agree either way; the quality preset picks among the rest.
    private func match(_ track: ImportTrack, quality: ImportQuality, own: Bool) async -> (offer: Offer, alternates: [Offer])? {
        let title = Self.bareTitle(track.title), artist = Self.mainArtist(track.artist)
        let wanted = comparable(title), who = comparable(artist)
        guard !wanted.isEmpty else { return nil }
        var queries = ["\(artist) \(title)", title]
        if let album = track.album, comparable(album) != wanted { queries.append("\(title) \(album)") }
        for (n, query) in queries.map(Self.searchable).enumerated() where !query.isEmpty {
            if let found = await attempt(query, wanted: wanted, artist: n == 0 ? nil : who, track: track, quality: quality, own: own) {
                return found
            }
        }
        return nil
    }

    private func attempt(_ query: String, wanted: String, artist: String?, track: ImportTrack,
                         quality: ImportQuality, own: Bool) async -> (offer: Offer, alternates: [Offer])? {
        if let who = Requester.current { await auth.count(who.user, .search) }
        var results = await searches.start(query)
        let deadline = Date().addingTimeInterval(40)
        while !results.done, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(800))
            results = await searches.results(results.id) ?? results
        }
        let fits = results.candidates.enumerated().filter { _, c in
            guard c.kind == .song, !c.flags.contains(.tooSmall), !(own && searches.owned.contains(c.source)) else { return false }
            let title = comparable(c.title)
            guard title.contains(wanted) || wanted.contains(title), title.count >= wanted.count / 2 else { return false }
            if let a = track.seconds, let b = c.seconds, abs(a - b) > 6 { return false } // another version
            if let artist, !artist.isEmpty, !comparable((c.artist ?? "") + (c.context ?? "") + c.title).contains(artist) { return false }
            return true
        }
        // Quality preset first, then the server's own ranking (the order results came in).
        guard let best = fits.min(by: { Self.rank($0.element, quality) * 1000 + $0.offset < Self.rank($1.element, quality) * 1000 + $1.offset })
        else { return nil }
        guard let picked = await searches.pick(best.element.id, own: own) else { return nil }
        return (picked.offer, picked.alternates)
    }

    /// Lower is better. Lossless always beats lossy; then the preset's idea of the right resolution.
    static func rank(_ c: Candidate, _ quality: ImportQuality) -> Int {
        guard c.tier == 0 else { return 10 + c.tier }
        let rate = c.sampleRate ?? 44100, depth = c.bitDepth ?? 16
        switch quality {
        case .efficient: return rate <= 48000 ? (depth <= 16 ? 0 : 1) : (rate <= 96000 ? 2 : 3)
        case .hires: return rate > 48000 && rate <= 96000 ? 0 : rate <= 48000 ? 1 : 2
        case .highest: return rate > 96000 ? 0 : rate > 48000 ? 1 : 2
        }
    }

    /// "Song - Remastered 2011", "Song (feat. X)", "Song - Radio Edit" → "Song": what file names tend to say.
    static func bareTitle(_ title: String) -> String {
        var t = title
        if let dash = t.range(of: " - ") { t = String(t[..<dash.lowerBound]) }
        t = t.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*(feat|remaster|version|edit|mono|stereo|live)[^\)\]]*[\)\]]"#,
                                   with: "", options: [.regularExpression, .caseInsensitive])
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// What a file-name search can match: no apostrophes ("Don't" → "Dont", as file names write it), no brackets or
    /// other punctuation.
    static func searchable(_ s: String) -> String {
        s.replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "\u{2019}", with: "")
            .components(separatedBy: CharacterSet.alphanumerics.union(.whitespaces).inverted).joined(separator: " ")
            .split(separator: " ").joined(separator: " ")
    }

    /// Searches the songs nobody had again (after a pause, a source can answer differently).
    func retry(_ id: String, for viewer: String?) -> ImportStatus? {
        guard let i = records.firstIndex(where: { $0.status.id == id && visible($0, to: viewer) }), records[i].status.done
        else { return nil }
        let missing = Set(records[i].status.notFound)
        guard !missing.isEmpty else { return records[i].status }
        if records[i].status.songs == nil { records[i].status.songs = Self.songs(records[i]) }
        records[i].retry = records[i].tracks.indices.filter { missing.contains("\(records[i].tracks[$0].artist) – \(records[i].tracks[$0].title)") }
        for n in records[i].retry ?? [] { setSong(id, n, "waiting", attempt: 2) }
        records[i].status.retryTotal = records[i].retry?.count
        records[i].status.retrySearched = 0
        records[i].status.notFound = []
        records[i].status.searched -= records[i].retry?.count ?? 0
        records[i].status.done = false
        store.save(records)
        work()
        return records[i].status
    }

    /// Forgets an import, finished or not: a running one stops looking. The caller cancels its requests.
    func remove(_ id: String, for viewer: String?) -> Bool {
        guard let i = records.firstIndex(where: { $0.status.id == id && visible($0, to: viewer) }) else { return false }
        log("import “\(records[i].status.playlist)” removed")
        records.remove(at: i)
        store.save(records)
        return true
    }

    // MARK: Room (`Space`)

    /// What somebody's playlists still have to look for, and what that would take. Not what the owner has let through.
    func left(for user: String) -> [SpaceDesk.Waiting] {
        records.filter { $0.user == user && !$0.status.done && $0.allowed != true }.compactMap { r in
            let tracks = r.retry.map { $0.filter { $0 < r.tracks.count }.map { r.tracks[$0] } } ?? Array(r.tracks.dropFirst(r.status.searched))
            guard !tracks.isEmpty else { return nil }
            let seconds = Double(tracks.reduce(0) { $0 + min(max($1.seconds ?? SpaceEstimate.song, 0), 86400) })
            return .init(importID: r.status.id, title: r.status.playlist,
                         need: SpaceNeed(songs: tracks.count, likely: SpaceEstimate.bytes(seconds: seconds, r.quality), most: SpaceEstimate.bytes(seconds: seconds, .highest)))
        }
    }

    func allow(_ ids: Set<String>) {
        for i in records.indices where ids.contains(records[i].status.id) { records[i].allowed = true }
        store.save(records)
    }

    func playlist(_ id: String) -> String? { records.first { $0.status.id == id }?.status.playlist }

    /// Everyone with an import: whose playlists there are.
    func users() -> Set<String> { Set(records.compactMap(\.user)) }

    /// Takes away one of a person's playlists (`ServerPlaylists.id`): the imports behind it, every one into that name.
    /// Its songs stay where they are. Returns them, to put back.
    func takePlaylist(_ id: String, user: String) -> [Record] {
        let taken = records.filter { $0.user == user && ServerPlaylists.id(user, $0.status.playlist) == id }
        guard !taken.isEmpty else { return [] }
        let ids = Set(taken.map(\.status.id))
        records.removeAll { ids.contains($0.status.id) }
        store.save(records)
        log("playlist “\(taken[0].status.playlist)” deleted by \(user)")
        return taken
    }

    /// A deleted playlist's imports, back as they were.
    func putBack(_ taken: [Record]) {
        let have = Set(records.map(\.status.id))
        records += taken.filter { !have.contains($0.status.id) }
        records.sort { ($0.created ?? 0) < ($1.created ?? 0) }
        store.save(records)
    }

    /// "Artist A, Artist B" → "Artist A".
    static func mainArtist(_ artist: String) -> String {
        String(artist.split(separator: ",").first ?? Substring(artist)).trimmingCharacters(in: .whitespaces)
    }
}
