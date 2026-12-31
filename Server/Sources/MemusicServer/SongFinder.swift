import Foundation
import MeMusicCore
import MemusicPluginKit

/// Every source of new music was away, so this says nothing about whether the song exists.
struct NobodyLooked: Error {}

/// One song, looked for in every source: for a playlist import, and for the upgrade of a song that isn't in an album.
struct SongFinder {
    typealias Found = (offer: Offer, alternates: [Offer], lower: [Offer])

    let searches: Searches
    let auth: Auth

    /// "artist title" first. A source may find nothing under some artists' names, however they're spelled there, so
    /// then the title alone, then title and album: without the artist in the words, a match must show the artist in
    /// its folder or file names. Title and length must agree either way; the quality preset picks among the rest.
    ///
    /// `lower` is the request's (`ImportRequest.lower`). true: something good that isn't lossless will do, once all three
    /// searches have come back without anything lossless.
    func match(_ track: ImportTrack, quality: ImportQuality, own: Bool, lower: Bool?) async throws -> Found? {
        let title = Importer.bareTitle(track.title), artist = Importer.mainArtist(track.artist)
        let wanted = comparable(title), who = comparable(artist)
        guard !wanted.isEmpty else { return nil }
        var queries = ["\(artist) \(title)", title]
        if let album = track.album, comparable(album) != wanted { queries.append("\(title) \(album)") }
        var lossy: Found?
        let first = Importer.searchable(queries[0])
        for query in Importer.searches(queries) {
            guard let found = try await attempt(query, wanted: wanted, artist: query == first ? nil : who, track: track, quality: quality, own: own,
                                            lower: lower) else { continue }
            if lower == nil || found.offer.candidate.tier == 0 { return found }
            lossy = lossy ?? found
        }
        return lossy
    }

    private func attempt(_ query: String, wanted: String, artist: String?, track: ImportTrack,
                         quality: ImportQuality, own: Bool, lower: Bool?) async throws -> Found? {
        if let who = Requester.current { await auth.count(who.user, .search) }
        var results = await searches.start(query)
        // Long, as searches for playlists wait their turn at the source. It ends its own.
        let deadline = Date().addingTimeInterval(240)
        while !results.done, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(800))
            results = await searches.results(results.id) ?? results
        }
        let fits = results.candidates.enumerated().filter { _, c in
            guard c.kind == .song, !c.flags.contains(.tooSmall), !(own && searches.isOwners(c)) else { return false }
            guard Self.takes(c, lower: lower) else { return false }
            let title = comparable(c.title)
            guard title.contains(wanted) || wanted.contains(title), title.count >= wanted.count / 2 else { return false }
            if let a = track.seconds, let b = c.seconds, abs(a - b) > 6 { return false } // another version
            if let artist, !artist.isEmpty, !comparable((c.artist ?? "") + (c.context ?? "") + c.title).contains(artist) { return false }
            return true
        }
        if fits.isEmpty, await searches.nobodyLooked(results.id) { throw NobodyLooked() }
        // Quality preset first, then the server's own ranking (the order results came in).
        guard let best = fits.min(by: { Importer.rank($0.element, quality) * 1000 + $0.offset < Importer.rank($1.element, quality) * 1000 + $1.offset })
        else { return nil }
        guard let picked = await searches.pick(best.element.id, own: own, lower: lower == true) else { return nil }
        return (picked.offer, picked.alternates.filter { Self.takes($0.candidate, lower: lower) }, picked.lower)
    }

    /// Whether a copy is one to ask for at all.
    static func takes(_ c: Candidate, lower: Bool?) -> Bool {
        guard let lower else { return true }
        return c.tier == 0 || (lower && c.isGoodLossy)
    }
}
