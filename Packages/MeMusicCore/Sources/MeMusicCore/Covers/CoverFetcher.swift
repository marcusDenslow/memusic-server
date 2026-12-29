import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking // URLSession on Linux
#endif

/// Front covers from MusicBrainz's Cover Art Archive: free, no key, community-scanned.
public enum CoverFetcher {
    /// MusicBrainz wants to know who's asking, and where to reach them.
    private static let agent = "HomespunServer/0.6 (https://github.com/marcusDenslow/memusic-server)"

    /// At most one request a second to MusicBrainz, whoever asks here: its rule for everyone.
    private actor Pace {
        private var next = Date.distantPast
        func turn() async {
            let mine = max(next, .now)
            next = mine.addingTimeInterval(1.1)
            try? await Task.sleep(for: .seconds(max(0, mine.timeIntervalSinceNow)))
        }
    }

    private static let pace = Pace()

    /// Finds the album's release group and saves its front cover as cover.jpg. Returns whether it found one, or nil
    /// when MusicBrainz couldn't be asked (busy, offline) so the caller can try again later.
    public static func fetch(artist: String?, album: String, into dir: URL) async -> Bool? {
        let clean = { (s: String) in s.replacingOccurrences(of: "\"", with: "") }
        var query = "releasegroup:\"\(clean(album))\""
        if let artist, !artist.isEmpty { query += " AND artist:\"\(clean(artist))\"" }

        var search = URLComponents(string: "https://musicbrainz.org/ws/2/release-group/")!
        search.queryItems = [.init(name: "query", value: query), .init(name: "fmt", value: "json"), .init(name: "limit", value: "1")]
        struct Hit: Decodable { let id: String; let score: Int? }
        struct Hits: Decodable { let releaseGroups: [Hit]
            enum CodingKeys: String, CodingKey { case releaseGroups = "release-groups" }
        }
        guard let data = await get(search.url!) else { return nil }
        guard let hit = (try? JSONDecoder().decode(Hits.self, from: data))?.releaseGroups.first,
              (hit.score ?? 0) >= 90
        else { return false }

        // 1200 px is plenty for a phone; fall back to whatever size the archive has.
        for size in ["front-1200", "front-500", "front"] {
            if let image = await get(URL(string: "https://coverartarchive.org/release-group/\(hit.id)/\(size)")!), image.count > 1000 {
                return (try? image.write(to: dir.appending(path: "cover.jpg"))) != nil
            }
        }
        return false
    }

    /// MusicBrainz allows about one request a second and answers 503 when pushed; back off and retry a few times.
    private static func get(_ url: URL) async -> Data? {
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue(agent, forHTTPHeaderField: "User-Agent")
        for attempt in 0 ..< 4 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(1.5 * Double(attempt))) }
            if url.host() == "musicbrainz.org" { await pace.turn() }
            guard let (data, response) = try? await URLSession.shared.answer(to: req) else { continue }
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200: return data
            case 503, 429: continue
            default: return nil
            }
        }
        return nil
    }

    /// "No Doubt - Tragic Kingdom (1995) [FLAC 16-44]" → ("No Doubt", "Tragic Kingdom")
    public static func guess(fromFolder name: String) -> (artist: String?, album: String) {
        let stripped = name.replacingOccurrences(of: #"\s*[\(\[\{][^\)\]\}]*[\)\]\}]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        let parts = stripped.components(separatedBy: " - ")
        return parts.count >= 2 ? (parts[0], parts.dropFirst().joined(separator: " - ")) : (nil, stripped)
    }
}
