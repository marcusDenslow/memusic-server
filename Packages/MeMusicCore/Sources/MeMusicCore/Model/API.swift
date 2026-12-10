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

    /// `memusic://pair?url=…&url=…&code=…`: opens the app's pairing sheet with both filled in.
    public var link: String {
        var c = URLComponents()
        c.scheme = "memusic"
        c.host = "pair"
        c.queryItems = urls.map { URLQueryItem(name: "url", value: $0) } + [URLQueryItem(name: "code", value: code)]
        return c.string ?? "memusic://pair?code=\(code)"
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

    public init(candidate: String, playlist: String? = nil) {
        self.candidate = candidate
        self.playlist = playlist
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
