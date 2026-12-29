import Foundation
import MeMusicCore

/// Searches every source at once. Each source streams its own ranked list as answers arrive; the merged list puts
/// what you already have (sources that don't archive, i.e. your library) first, then the rest in source order, albums
/// before songs. Clients poll `results` and replace their list each time.
public actor Searches {
    private struct Session {
        let id: String
        let query: String
        let started: Date
        var pending: Set<String>
        var results: [String: SourceResults] = [:] // by source id
        var errors: [String] = []
        /// The sources that couldn't look, by id.
        var failed: Set<String> = []
    }

    private var sessions: [String: Session] = [:]
    private let sources: [any Source]

    public init(sources: [any Source]) { self.sources = sources }

    /// Whether it's the server owner's own already: in their folder, or in another library of theirs that a plugin looks in. Asked
    /// each time, as a plugin only says what it is once it has been reached. One that finds new music too says so on each result
    /// (`Candidate.keep`).
    nonisolated func isOwners(_ candidate: Candidate) -> Bool {
        candidate.keep != true && sources.first { $0.id == candidate.source }?.archivesDeliveries == false
    }

    public func start(_ query: String) -> SearchResults {
        // Searches are kept an hour: long enough to pick something from the results.
        sessions = sessions.filter { $0.value.started.timeIntervalSinceNow > -3600 }
        let id = "s" + randomToken(12)
        var session = Session(id: id, query: query, started: .now, pending: Set(sources.map(\.id)))
        if sources.isEmpty { session.errors.append("This server has no sources set up. Run setup.sh again and choose one.") }
        sessions[id] = session
        for source in sources {
            Task { await self.follow(id, source: source, query: query) }
        }
        log("search “\(query)” in \(sources.map(\.name).joined(separator: ", "))")
        return results(session)
    }

    public func results(_ id: String) -> SearchResults? { sessions[id].map(results) }

    /// Nobody who could have new music was there to ask: what wasn't found may well exist. Not so when at least one of them looked.
    func nobodyLooked(_ id: String) -> Bool {
        let finders = sources.filter(\.archivesDeliveries)
        guard let failed = sessions[id]?.failed, !finders.isEmpty else { return false }
        return finders.allSatisfy { failed.contains($0.id) }
    }

    /// The offer behind a candidate id, and what to fall back on: other copies from the same source first, then
    /// matching results from the other sources. `own`: nothing out of the owner's folder, for someone who only keeps what
    /// they got themselves (`KeepRule`).
    func pick(_ candidateID: String, own: Bool = false, lower wantsLower: Bool = false) async
        -> (offer: Offer, source: any Source, alternates: [Offer], lower: [Offer])? {
        for session in sessions.values {
            for source in sources {
                guard let offer = session.results[source.id]?.offers.first(where: { $0.candidate.id == candidateID }) else { continue }
                if own, isOwners(offer.candidate) { return nil }
                var alternates = await source.alternatives(to: offer).filter { !(own && isOwners($0.candidate)) }
                let lossless = offer.candidate.bitrate == nil
                var lower = wantsLower && lossless ? await source.lower(than: offer).filter { !(own && isOwners($0.candidate)) } : []
                let wanted = comparable(offer.candidate.title)
                for other in sources where other.id != source.id {
                    let same = (session.results[other.id]?.offers ?? []).filter {
                        !(own && isOwners($0.candidate)) && $0.candidate.kind == offer.candidate.kind && comparable($0.candidate.title) == wanted
                            && abs($0.candidate.files - offer.candidate.files) <= 1 && !$0.candidate.flags.contains(.tooSmall)
                    }
                    alternates += same.filter { $0.candidate.bitrate == nil || !lossless } // lossless stays lossless
                    if wantsLower, lossless { lower += same.filter(\.candidate.isGoodLossy) }
                }
                return (offer, source, Array(alternates.prefix(5)), Array(lower.prefix(3)))
            }
        }
        return nil
    }

    private func follow(_ id: String, source: any Source, query: String) async {
        do {
            for try await update in source.search(query) {
                sessions[id]?.results[source.id] = update
            }
        } catch {
            sessions[id]?.errors.append("\(source.name): \(error.localizedDescription)")
            sessions[id]?.failed.insert(source.id)
            log("search “\(query)” in \(source.name) failed: \(error.localizedDescription)")
        }
        sessions[id]?.pending.remove(source.id)
        if let s = sessions[id], s.pending.isEmpty {
            let counts = sources.map { "\($0.name) \(s.results[$0.id]?.offers.count ?? 0)" }.joined(separator: ", ")
            log("search “\(query)” done: \(counts)")
        }
    }

    private func results(_ s: Session) -> SearchResults {
        // Yours first: a copy you already have needs no downloading at all.
        let ordered = sources.sorted { !$0.archivesDeliveries && $1.archivesDeliveries }
        let lists = ordered.compactMap { s.results[$0.id]?.offers.map(\.candidate) }
        let albums = lists.flatMap { $0.filter { $0.kind == .album } }
        let songs = lists.flatMap { $0.filter { $0.kind == .song } }
        let answered = s.results.values.reduce(0) { $0 + $1.answered }
        let error = s.errors.isEmpty || !(albums.isEmpty && songs.isEmpty) ? nil : s.errors.joined(separator: " ")
        // Whichever kind the words name more closely goes first: a song's title brings songs up, an album's albums.
        // Clients show the sections in the order the kinds first appear.
        let songsFirst = Self.closeness(songs, to: s.query) > Self.closeness(albums, to: s.query)
        return SearchResults(id: s.id, query: s.query, done: s.pending.isEmpty, responses: answered,
                             candidates: Array((songsFirst ? songs + albums : albums + songs).prefix(100)), error: error)
    }

    /// How closely the best few results' names match what was typed: 3 the whole name (with or without the artist),
    /// 2 a name that starts with it, 1 a name that contains it, 0 nothing.
    static func closeness(_ candidates: [Candidate], to query: String) -> Int {
        let q = comparable(query)
        guard !q.isEmpty else { return 0 }
        return candidates.prefix(8).map { c -> Int in
            let t = comparable(c.title), a = comparable(c.artist ?? "")
            if t == q || a + t == q || t + a == q { return 3 }
            if t.hasPrefix(q) || (a + t).hasPrefix(q) { return 2 }
            return t.contains(q) || (a + t).contains(q) ? 1 : 0
        }.max() ?? 0
    }
}
