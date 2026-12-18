import Foundation

// The request and response bodies of memusic-server's HTTP API (v1) that aren't models of their own. Shared by the
// server, its command line and the iPhone app, so all three agree on the JSON.

/// `GET /v1/info`: answers without a token, so a client can check the address before pairing.
public struct ServerInfo: Codable, Sendable {
    public var name: String
    public var version: String
    /// Source ids, in the order results are merged.
    public var sources: [String]
    /// How each source is doing (only for a caller with a token).
    public var status: [SourceState]?
    /// The server owner's Spotify app (client ID only, no secret), for importing playlists from the phone.
    public var spotifyClientID: String?
    /// What this server can do beyond the basics, for clients to check before offering it: "stream" (play a search
    /// result as it arrives, `JobRequest.stream`), "remove" (delete from it, `CatalogRemoveRequest`), "invite"
    /// (`POST /v1/invites`, for the owner), "upgrade" (`POST /v1/upgrades`, lossless copies of lossy albums).
    public var features: [String]?
    /// The caller is the server's owner: may invite people from the phone.
    public var owner: Bool?
    /// The song check (each download's sound looked up in AcoustID): "on", or why it's off ("no AcoustID key…").
    /// nil from a server without it (before 0.5).
    public var songCheck: String?

    public struct SourceState: Codable, Sendable {
        public var id: String
        public var name: String
        public var ready: Bool
        /// "logged in as …", "1,204 albums", "can't reach it"
        public var detail: String?

        public init(id: String, name: String, ready: Bool, detail: String? = nil) {
            self.id = id
            self.name = name
            self.ready = ready
            self.detail = detail
        }
    }

    public init(name: String, version: String, sources: [String], status: [SourceState]? = nil) {
        self.name = name
        self.version = version
        self.sources = sources
        self.status = status
    }
}

/// `POST /v1/pair`
public struct PairRequest: Codable, Sendable {
    public var code: String
    /// Shown in `memusic devices`: "Marcus's iPhone".
    public var device: String

    public init(code: String, device: String) {
        self.code = code
        self.device = device
    }
}

public struct PairResponse: Codable, Sendable {
    public var token: String
    public var name: String

    public init(token: String, name: String) {
        self.token = token
        self.name = name
    }
}

/// `POST /v1/pair/codes` (the server's own token only): a one-time code for a new device.
public struct PairCode: Codable, Sendable {
    public var code: String
    public var expires: Double
    /// Addresses the phone can try, from MEMUSIC_URLS.
    public var urls: [String]

    public init(code: String, expires: Double, urls: [String]) {
        self.code = code
        self.expires = expires
        self.urls = urls
    }

    /// The link to send someone (an invite only): the meMusic website's join page when the server knows the site,
    /// else this server's own invite page when it has an https:// address. Nil: only `link` will do.
    public var invite: String?

    /// `memusic://pair?url=…&url=…&code=…`: opens the app's pairing sheet with both filled in.
    public var link: String {
        var c = URLComponents()
        c.scheme = "memusic"
        c.host = "pair"
        c.queryItems = urls.map { URLQueryItem(name: "url", value: $0) } + [URLQueryItem(name: "code", value: code)]
        return c.string ?? "memusic://pair?code=\(code)"
    }

    /// Addresses fit to send to someone outside: only the https:// ones when there are any (the LAN and Tailscale
    /// addresses mean nothing to them), else all.
    public var publicURLs: [String] {
        let open = urls.filter { $0.hasPrefix("https://") }
        return open.isEmpty ? urls : open
    }

    /// `https://<site>/join#url=…&code=…`: the website's join page. Everything after the `#` stays in the browser,
    /// so the site never sees the server's address or the code. Opens the app straight away where it can (a
    /// universal link), and offers the App Store where meMusic isn't installed.
    public static func join(site: String, urls: [String], code: String) -> String {
        var c = URLComponents()
        c.queryItems = urls.map { URLQueryItem(name: "url", value: $0) } + [URLQueryItem(name: "code", value: code)]
        let base = site.hasSuffix("/") ? String(site.dropLast()) : site
        return base + "/join#" + (c.percentEncodedQuery ?? "code=\(code)")
    }
}

/// `POST /v1/invites` (the owner's phones and the server's command line): an invite link for someone, made a user of
/// their own if they aren't one yet.
public struct InviteRequest: Codable, Sendable {
    public var user: String
    /// How long the link works, 1–30 days (default 7).
    public var days: Int?

    public init(user: String, days: Int? = nil) {
        self.user = user
        self.days = days
    }
}

/// `POST /v1/searches`
public struct SearchRequest: Codable, Sendable {
    public var query: String

    public init(query: String) { self.query = query }
}

/// `POST /v1/searches` and `GET /v1/searches/{id}`: the whole ranked list so far, so a client just replaces its own.
public struct SearchResults: Codable, Sendable {
    public var id: String
    public var query: String
    /// No more answers coming.
    public var done: Bool
    /// How many people have answered.
    public var responses: Int
    /// Albums first, then songs; best first within each.
    public var candidates: [Candidate]
    public var error: String?

    public init(id: String, query: String, done: Bool, responses: Int, candidates: [Candidate], error: String? = nil) {
        self.id = id
        self.query = query
        self.done = done
        self.responses = responses
        self.candidates = candidates
        self.error = error
    }
}

/// `POST /v1/jobs`
public struct JobRequest: Codable, Sendable {
    /// A `Candidate.id` from a search that's still fresh (the server keeps searches for an hour).
    public var candidate: String
    public var playlist: String?
    /// Play it now rather than deliver it (▶ in search): each track is offered to the phone (`Job.playable`) the
    /// moment it has arrived and passed its check, and the phone streams it. Nothing goes to the phone's inbox.
    /// Servers that don't know it (before 0.2, no "stream" in `ServerInfo.features`) make an ordinary request.
    public var stream: Bool?
    /// With `stream`: file it into the server's library afterwards (the default), or keep it only a week after it
    /// was last played.
    public var keep: Bool?

    public init(candidate: String, playlist: String? = nil, stream: Bool? = nil, keep: Bool? = nil) {
        self.candidate = candidate
        self.playlist = playlist
        self.stream = stream
        self.keep = keep
    }
}

public extension Verdict {
    /// The Helper's chip wording.
    var label: String {
        switch self {
        case .waiting: "Waiting"
        case .checking: "Checking"
        case .lossless: "Verified lossless"
        case .upsampled: "CD quality, upsampled"
        case let .transcode(khz): "Fake · likely \(Verifier.likelySource(khz))"
        case .unplayable: "Won't play on iPhone"
        case .lossy: "Lossy"
        case let .unchecked(why): "Not checked: \(why)"
        }
    }

    /// Fake or unplayable: never sent to the phone.
    var isRejected: Bool {
        switch self {
        case .transcode, .unplayable: true
        default: false
        }
    }
}

// MARK: - Playlist import

/// How to choose between copies of a song when importing a whole playlist.
public enum ImportQuality: String, Codable, Sendable, CaseIterable {
    /// CD quality (16-bit, 44.1/48 kHz) first; hi-res only when there's nothing else. Small and quick.
    case efficient
    /// Up to 24/96; 192 kHz only when nothing else is there.
    case hires
    /// The highest sample rate going.
    case highest
}

public struct ImportTrack: Codable, Sendable, Hashable {
    public var title: String
    public var artist: String
    public var album: String?
    public var seconds: Int?
    public var isrc: String?

    public init(title: String, artist: String, album: String?, seconds: Int?, isrc: String?) {
        self.title = title
        self.artist = artist
        self.album = album
        self.seconds = seconds
        self.isrc = isrc
    }
}

/// `POST /v1/imports`: a playlist's songs; each becomes a request tagged with the playlist's name.
public struct ImportRequest: Codable, Sendable {
    public var playlist: String
    public var quality: ImportQuality
    public var tracks: [ImportTrack]

    public init(playlist: String, quality: ImportQuality, tracks: [ImportTrack]) {
        self.playlist = playlist
        self.quality = quality
        self.tracks = tracks
    }
}

/// `GET /v1/imports`: how an import is getting on.
public struct ImportStatus: Codable, Sendable, Identifiable {
    public var id: String
    public var playlist: String
    public var total: Int
    /// Songs searched so far.
    public var searched: Int
    /// Found and requested.
    public var requested: Int
    /// "Artist – Title" of songs no source had.
    public var notFound: [String]
    public var done: Bool
    /// Every song, in playlist order (only from `GET /v1/imports/{id}`).
    public var songs: [Song]?
    /// A second try at the songs not found the first time: how many, and how many searched so far.
    public var retryTotal: Int?
    public var retrySearched: Int?

    public struct Song: Codable, Sendable, Hashable {
        public var title: String
        public var artist: String
        /// "waiting", "searching", "requested" (see `job`), "notFound"
        public var state: String
        public var job: String?
        /// 2 for a song being tried again.
        public var attempt: Int?

        public init(title: String, artist: String, state: String, job: String? = nil) {
            self.title = title
            self.artist = artist
            self.state = state
            self.job = job
        }
    }

    public init(id: String, playlist: String, total: Int, searched: Int, requested: Int, notFound: [String], done: Bool) {
        self.id = id
        self.playlist = playlist
        self.total = total
        self.searched = searched
        self.requested = requested
        self.notFound = notFound
        self.done = done
    }
}

/// `GET` / `PUT /v1/me/notify`: where this user's "ready" and "couldn't get it" notifications go. nil = nowhere.
public struct NotifySettings: Codable, Sendable {
    /// An ntfy topic URL: "https://ntfy.sh/memusic-k3j9…".
    public var ntfy: String?

    public init(ntfy: String?) {
        self.ntfy = ntfy
    }
}

// MARK: - Upgrades to lossless

/// `POST /v1/upgrades`: albums the phone has only as MP3 or AAC, to find lossless copies of. The server searches its
/// sources for each in turn (behind people searching, like an import), requests the best lossless copy whose title,
/// artist and track count fit, and marks the request `replaces` the phone's album. Servers with "upgrade" in
/// `ServerInfo.features` (0.5 on).
public struct UpgradeRequest: Codable, Sendable {
    public var quality: ImportQuality
    public var albums: [UpgradeWanted]

    public init(quality: ImportQuality, albums: [UpgradeWanted]) {
        self.quality = quality
        self.albums = albums
    }
}

public struct UpgradeWanted: Codable, Sendable, Hashable {
    /// The phone's id for the album; handed back on the request and the delivered item (`replaces`).
    public var key: String
    public var title: String
    public var artist: String?
    public var year: String?
    /// How many songs the phone has of it: a copy with fewer is a different release.
    public var tracks: Int
    /// What it is now, for the list: "MP3 320".
    public var format: String?

    public init(key: String, title: String, artist: String?, year: String? = nil, tracks: Int, format: String? = nil) {
        self.key = key
        self.title = title
        self.artist = artist
        self.year = year
        self.tracks = tracks
        self.format = format
    }
}

/// `GET /v1/upgrades`: one album's upgrade, newest first.
public struct UpgradeStatus: Codable, Sendable, Identifiable, Hashable {
    public var id: String { key }
    public var key: String
    public var title: String
    public var artist: String?
    /// What it was: "MP3 320".
    public var format: String?
    /// "waiting", "searching", "requested" (`job` is fetching it), "notFound" (no lossless copy that fits). A string,
    /// so a newer server can add one.
    public var state: String
    /// The request fetching the lossless copy; its own state says how that's going.
    public var job: String?
    /// The copy picked: "FLAC 24/96 · 12 songs".
    public var found: String?
    /// Seconds since 1970.
    public var created: Double

    public init(key: String, title: String, artist: String?, format: String?, state: String, job: String? = nil,
                found: String? = nil, created: Double = Date().timeIntervalSince1970) {
        self.key = key
        self.title = title
        self.artist = artist
        self.format = format
        self.state = state
        self.job = job
        self.found = found
        self.created = created
    }
}
