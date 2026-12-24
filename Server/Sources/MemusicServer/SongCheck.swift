import Foundation
import MeMusicCore
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Is each song the song it says it is? The spectrum check proves a file is really lossless; it can't tell that a
/// folder named "Artist - Album" holds that album. Shared folders are sometimes mislabelled: another band's record
/// under a famous name, a live bootleg tagged as the studio take. So each track's sound is fingerprinted (Chromaprint's
/// `fpcalc`, the first two minutes) and looked up in AcoustID, the open fingerprint database behind MusicBrainz
/// Picard, and what it hears is held up against what the file's tags (or its name) claim.
///
///     same       the song it says
///     other      another song by the same artist: a mislabelled track. Noted; the copy stays
///     different  someone else's song altogether. Counts against the copy (see `rejects`)
///     unknown    AcoustID doesn't know the sound, or couldn't be asked. Never counts against anything
///
/// Needs an AcoustID key and `fpcalc` (in the Docker image). Without either it's off, and the request's story says so
/// once. AcoustID is free for open-source, non-commercial use; it asks for at most 3 lookups a second.
public actor SongCheck {
    /// The meMusic Server application's AcoustID key (registered by the project at acoustid.org/new-application; an
    /// application key ships with the application, as Picard's and beets' do). MEMUSIC_ACOUSTID_APP overrides it, for
    /// a fork with its own. Each server still needs its owner's own key (MEMUSIC_ACOUSTID_KEY).
    public static let builtInAppKey = "C09SN3NfCy"

    /// Why it's off, in a line for logs, `memusic status` and the request's story. nil when it's on.
    public static func unavailable(_ config: ServerConfig) -> String? {
        if config.acoustIDApp == nil { return "no AcoustID application key (MEMUSIC_ACOUSTID_APP)" }
        if config.acoustIDUser == nil, Date() >= Self.userKeyRequired { return "no AcoustID key (run setup.sh and paste yours)" }
        if !Fingerprint.available { return "fpcalc (Chromaprint) isn't installed" }
        return nil
    }

    /// From 1 January 2027 AcoustID wants a user key with every lookup, as well as the application's.
    static let userKeyRequired = Date(timeIntervalSince1970: 1_798_761_600)

    public static func make(_ config: ServerConfig) -> SongCheck? {
        guard unavailable(config) == nil, let app = config.acoustIDApp else { return nil }
        return SongCheck(app: app, user: config.acoustIDUser,
                         endpoint: config.acoustIDURL ?? URL(string: "https://api.acoustid.org/v2/lookup")!)
    }

    private let app: String
    private let user: String?
    private var lastLookup = Date.distantPast
    /// Set when AcoustID turned the key down: say so once, then stop asking until a restart.
    private var refused: String?

    init(app: String, user: String?, endpoint: URL = URL(string: "https://api.acoustid.org/v2/lookup")!) {
        self.app = app
        self.user = user
        self.endpoint = endpoint
    }

    private let endpoint: URL

    /// What a track is, by its sound, against what it says it is.
    func hear(_ file: URL, claimed: Claim) async -> Job.Heard {
        let tagged = claimed.line
        guard refused == nil else { return Job.Heard(state: Job.Heard.unknown, tagged: tagged) }
        guard let print = await Task.detached(priority: .utility, operation: { Fingerprint.of(file) }).value else {
            return Job.Heard(state: Job.Heard.unknown, tagged: tagged)
        }
        switch await lookup(print) {
        case let .found(results): return Self.judge(claimed, results)
        case let .refused(why):
            refused = why
            log("song check: AcoustID refused the key (\(why)); off until the server restarts")
            return Job.Heard(state: Job.Heard.unknown, tagged: tagged)
        case .failed: return Job.Heard(state: Job.Heard.unknown, tagged: tagged)
        }
    }

    /// Why lookups stopped, if AcoustID refused the key.
    var refusal: String? { refused }

    // MARK: Looking up

    enum Lookup {
        case found([Recording])
        case refused(String)
        case failed
    }

    /// A recording AcoustID matched the sound to, with how sure it is (0…1).
    struct Recording: Equatable {
        var title: String
        var artists: [String]
        var score: Double
    }

    private func lookup(_ print: Fingerprint) async -> Lookup {
        // At most 3 a second, for the whole server.
        let wait = 0.34 - Date().timeIntervalSince(lastLookup)
        if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
        lastLookup = .now

        var request = URLRequest(url: endpoint, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(app, forHTTPHeaderField: "Acoustid-App-Key")
        if let user { request.setValue(user, forHTTPHeaderField: "Acoustid-User-Key") }
        request.setValue("memusic-server/\(MemusicServer.version)", forHTTPHeaderField: "User-Agent")
        let form = ["duration": String(Int(print.duration.rounded())), "fingerprint": print.fingerprint, "meta": "recordings"]
        request.httpBody = Data(form.map { "\($0.key)=\(Self.formEscape($0.value))" }.joined(separator: "&").utf8)

        for attempt in 0 ..< 3 {
            guard let (data, response) = try? await URLSession.shared.answer(to: request) else { return .failed }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 429 || status == 503 {
                // Asked to slow down: wait longer each time.
                try? await Task.sleep(for: .seconds(Double(attempt + 1) * 1.5))
                continue
            }
            return Self.parse(data)
        }
        return .failed
    }

    /// AcoustID's answer: `{"status": "ok", "results": [{"score": 0.97, "recordings": [{"title", "artists": [{"name"}]}]}]}`,
    /// or `{"status": "error", "error": {"code": 4, "message": "invalid API key"}}`.
    static func parse(_ data: Data) -> Lookup {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .failed }
        if root["status"] as? String != "ok" {
            let error = root["error"] as? [String: Any]
            let message = error?["message"] as? String ?? "AcoustID said no"
            // 4 invalid API key, 5 invalid user key, 21 user key required, 6 invalid application.
            if let code = error?["code"] as? Int, [4, 5, 6, 21].contains(code) { return .refused(message) }
            if message.lowercased().contains("api key") { return .refused(message) }
            return .failed
        }
        var found: [Recording] = []
        for result in root["results"] as? [[String: Any]] ?? [] {
            let score = result["score"] as? Double ?? 0
            for recording in result["recordings"] as? [[String: Any]] ?? [] {
                guard let title = recording["title"] as? String, !title.isEmpty else { continue }
                let artists = (recording["artists"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
                found.append(Recording(title: title, artists: artists, score: score))
            }
        }
        return .found(found)
    }

    private static func formEscape(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    // MARK: Judging

    /// What a file claims to be: its tags, else what its name says.
    struct Claim {
        var title: String
        var artists: [String]

        var line: String { artists.first.map { "\(title) by \($0)" } ?? title }

        /// The file's TITLE and ARTIST tags (ALBUMARTIST, and the request's artist, count too: a feature on one track
        /// still belongs to the album's artist), or for an untagged file its name.
        static func of(_ file: URL, tags: [String: String], requested: Candidate) -> Claim {
            let named = Names.song(file.lastPathComponent, folderArtist: requested.artist)
            let title = tags["TITLE"].flatMap { $0.isEmpty ? nil : $0 } ?? named.title
            let artists = [tags["ARTIST"], tags["ALBUMARTIST"], tags["ALBUM_ARTIST"], named.artist, requested.artist]
                .compactMap { $0 }.filter { !$0.isEmpty }
            var seen = Set<String>()
            return Claim(title: title, artists: artists.filter { seen.insert(comparable($0)).inserted })
        }
    }

    /// AcoustID often knows a sound under several recordings (the album take, a remaster, a single). The song is
    /// what it says if any confident one has its title; it's someone else's if none shares its title or artist.
    static func judge(_ claim: Claim, _ results: [Recording]) -> Job.Heard {
        let tagged = claim.line
        let sure = results.filter { $0.score >= 0.5 }.sorted { $0.score > $1.score }
        guard let best = sure.first else { return Job.Heard(state: Job.Heard.unknown, tagged: tagged) }
        let artistLine = { (r: Recording) in r.artists.isEmpty ? nil : r.artists.joined(separator: ", ") }
        if let same = sure.first(where: { sameTitle(claim.title, $0.title) }) {
            return Job.Heard(state: Job.Heard.same, title: same.title, artist: artistLine(same), tagged: tagged)
        }
        let sharesArtist = sure.first { r in r.artists.contains { a in claim.artists.contains { sameArtist($0, a) } } }
        if let other = sharesArtist {
            return Job.Heard(state: Job.Heard.other, title: other.title, artist: artistLine(other), tagged: tagged)
        }
        return Job.Heard(state: Job.Heard.different, title: best.title, artist: artistLine(best), tagged: tagged)
    }

    /// "Paranoid Android" and "Paranoid Android (Remastered 2017)", "Song - Radio Edit", "Song (feat. X)": the same.
    static func sameTitle(_ a: String, _ b: String) -> Bool {
        let x = comparable(Importer.bareTitle(a)), y = comparable(Importer.bareTitle(b))
        guard !x.isEmpty, !y.isEmpty else { return false }
        if x == y { return true }
        let (short, long) = x.count <= y.count ? (x, y) : (y, x)
        // One holds the other and isn't a scrap of it ("Intro" isn't "Introspection").
        return long.contains(short) && Double(short.count) >= Double(long.count) * 0.6
    }

    /// "The Beatles" and "Beatles", "Björk" and "Bjork", "Simon & Garfunkel" and "Simon and Garfunkel".
    static func sameArtist(_ a: String, _ b: String) -> Bool {
        func norm(_ s: String) -> String {
            var t = comparable(s.replacingOccurrences(of: "&", with: "and"))
            if t.hasPrefix("the") && t.count > 5 { t.removeFirst(3) }
            return t
        }
        let x = norm(a), y = norm(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        if x == y || (min(x.count, y.count) >= 4 && (x.contains(y) || y.contains(x))) { return true }
        // A name in between, or a double surname: "Clara Schumann" and "Clara Wieck-Schumann".
        func words(_ s: String) -> Set<String> {
            Set(s.split { !$0.isLetter && !$0.isNumber }.map { comparable(String($0)) }.filter { !$0.isEmpty })
        }
        let some = words(a), others = words(b)
        return min(some.count, others.count) >= 2 && (some.isSubset(of: others) || others.isSubset(of: some))
    }

    /// Whether what was heard throws the copy out, and why, in the words a request's story uses. A single song:
    /// if it's someone else's. An album: when two or more tracks, and at least a third of those AcoustID knew, are
    /// someone else's. One odd track in an album is only noted, and so is anything from a library that's already here
    /// (`Pipeline.misheard`): that's the owner's own file, and there's no other copy to try.
    static func rejects(_ checks: [Job.TrackCheck], kind: Candidate.Kind) -> String? {
        let heard = checks.compactMap(\.heard)
        let wrong = heard.filter { $0.state == Job.Heard.different }
        let known = heard.filter { $0.state != Job.Heard.unknown }
        guard let first = wrong.first else { return nil }
        let rejected = kind == .song ? true : wrong.count >= 2 && wrong.count * 3 >= known.count
        guard rejected else { return nil }
        let what = [first.title, first.artist].compactMap { $0 }.joined(separator: " by ")
        return kind == .song || wrong.count == 1
            ? "Not the song it says: it's \(what)"
            : "Not what it says: \(wrong.count) of its \(known.count) songs are someone else's (one is \(what))"
    }
}

/// A sound's Chromaprint fingerprint, from `fpcalc -json`: `{"duration": 245.62, "fingerprint": "AQAD…"}`.
struct Fingerprint: Decodable {
    var duration: Double
    var fingerprint: String

    static var available: Bool { run(["-version"]).status == 0 }

    /// The first two minutes are plenty for AcoustID, and quick to decode.
    static func of(_ file: URL) -> Fingerprint? {
        let out = run(["-json", "-length", "120", file.path])
        guard out.status == 0, let print = try? JSONDecoder().decode(Fingerprint.self, from: out.data),
              !print.fingerprint.isEmpty, print.duration > 0 else { return nil }
        return print
    }

    private static func run(_ args: [String]) -> (status: Int32, data: Data) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["fpcalc"] + args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, Data()) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, data)
    }
}
