import Foundation

// The people on one meMusic Server, to each other (`/v1/social…`, servers with "social" in `ServerInfo.features`):
// what friends are playing, who brought an album, everyone's pick, and +1s on requests. Shared by the server and the
// iPhone app.
//
// Everything here is off until someone turns it on for themselves, and it goes both ways: only people who are in see
// anyone, and two people who are hidden from each other see nothing of one another. The server applies all of it; a
// phone is only ever sent what its user may see.

/// `PUT /v1/social/settings`, and part of `GET /v1/social`: what someone shares with the others on the server.
public struct SocialSettings: Codable, Sendable, Equatable {
    /// In: the others who are in see your name and picture, and you see theirs. Off (the default): nobody sees you, you
    /// see nobody, and nothing below counts. Turned off, the server deletes what it kept for the others (picture, plays,
    /// pick, +1s).
    public var on: Bool
    /// What you're playing now, and your last ten plays. Turned off, they're deleted.
    public var activity: Bool
    /// What the server gets for you (requests, imports, songs kept from search) is in everyone's catalogue, with your
    /// name on the albums. The owner's music is in everyone's already: for them it's only the name.
    public var music: Bool
    /// Your requests that are on their way or couldn't be found, for the others to +1.
    public var requests: Bool
    /// A private session: nothing you play is told to anyone until it's switched off again. What was there stays.
    public var paused: Bool
    /// People you and who see nothing of each other, by name.
    public var hidden: [String]
    /// Songs with a note and mixtapes, from the others and to them (`Gift`, `Mixtape`).
    public var gifts: Bool
    /// The songs you play most, to compare with the others who share theirs (`Blend`). Turned off, they're deleted.
    public var taste: Bool

    public init(on: Bool = false, activity: Bool = false, music: Bool = false, requests: Bool = false, paused: Bool = false,
                hidden: [String] = [], gifts: Bool = false, taste: Bool = false) {
        self.on = on
        self.activity = activity
        self.music = music
        self.requests = requests
        self.paused = paused
        self.hidden = hidden
        self.gifts = gifts
        self.taste = taste
    }

    /// Phones and servers from before `gifts` and `taste` don't send them.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        on = try c.decode(Bool.self, forKey: .on)
        activity = try c.decode(Bool.self, forKey: .activity)
        music = try c.decode(Bool.self, forKey: .music)
        requests = try c.decode(Bool.self, forKey: .requests)
        paused = try c.decode(Bool.self, forKey: .paused)
        hidden = try c.decode([String].self, forKey: .hidden)
        gifts = try c.decodeIfPresent(Bool.self, forKey: .gifts) ?? false
        taste = try c.decodeIfPresent(Bool.self, forKey: .taste) ?? false
    }
}

/// `GET /v1/social`: everything the one asking may see, in one go. Empty but for `me` and `settings` until they're in.
public struct SocialOverview: Codable, Sendable, Equatable {
    /// The asker's own name on the server.
    public var me: String
    public var settings: SocialSettings
    /// The others who are in, A–Z; never the asker, never anyone hidden.
    public var people: [SocialPerson]
    /// One each at most, newest first, the asker's own among them.
    public var picks: [StaffPick]
    /// Open requests people share, most wanted first, the asker's own among them (so they see who wants it too).
    public var requests: [SharedRequest]
    /// The asker's own picture, as `SocialPerson.picture`. nil: the server has none of them.
    public var picture: String?
    /// What to show for the names of people the owner calls something else, the asker's own among them. Everything else
    /// here goes by their names.
    public var called: [String: String]?
    /// How many reports are waiting, for the owner alone. nil: none.
    public var reports: Int?

    public init(me: String, settings: SocialSettings, people: [SocialPerson] = [], picks: [StaffPick] = [],
                requests: [SharedRequest] = [], picture: String? = nil) {
        self.me = me
        self.settings = settings
        self.people = people
        self.picks = picks
        self.requests = requests
        self.picture = picture
    }
}

/// Someone else on the server who's in. `playing` and `recent` only from someone who shares their activity.
public struct SocialPerson: Codable, Sendable, Identifiable, Hashable {
    public var name: String
    public var playing: SocialPlay?
    /// Their last plays, newest first, ten at most. nil: they don't share them (an empty list: they do, nothing yet).
    public var recent: [SocialPlay]?
    /// They take songs and mixtapes, and send them (`SocialSettings.gifts`); they share their taste; they're on air
    /// now. nil from servers without "together".
    public var gifts: Bool?
    public var taste: Bool?
    public var air: Bool?
    /// They're on air with a jam (`AirJam.id`): friends can put songs on too.
    public var jam: String?
    /// Which picture of them the server has: another word for every new one. The picture itself is at
    /// `GET /v1/social/people/{name}/picture`. nil: none, or a server without "pictures".
    public var picture: String?
    public var id: String { name }

    /// The most a picture may weigh (`PUT /v1/social/picture`, a JPEG).
    public static let pictureBytes = 300 << 10

    public init(name: String, playing: SocialPlay? = nil, recent: [SocialPlay]? = nil, gifts: Bool? = nil, taste: Bool? = nil, air: Bool? = nil,
                jam: String? = nil, picture: String? = nil) {
        self.name = name
        self.playing = playing
        self.recent = recent
        self.gifts = gifts
        self.taste = taste
        self.air = air
        self.jam = jam
        self.picture = picture
    }
}

/// A song someone played.
public struct SocialPlay: Codable, Sendable, Hashable {
    public var title: String
    public var artist: String?
    public var album: String?
    /// When it started, seconds since 1970.
    public var at: Double
    /// Where the one asking can play it: the song and its album in their catalogue. nil when the server doesn't have
    /// it for them (it's on the friend's phone, or in music they don't share).
    public var trackID: String?
    public var albumID: String?

    public init(title: String, artist: String? = nil, album: String? = nil, at: Double, trackID: String? = nil, albumID: String? = nil) {
        self.title = title
        self.artist = artist
        self.album = album
        self.at = at
        self.trackID = trackID
        self.albumID = albumID
    }
}

/// `POST /v1/social/listens`: a song the phone is playing, or has played, wherever it plays from. The server drops it
/// unless its user is in, shares their activity and isn't in a private session.
public struct SocialListen: Codable, Sendable, Hashable {
    /// "playing" (it just started, went on after a pause, or still plays: told again every minute), "stopped" (paused, or
    /// nothing left to play) or "played" (heard past half, or four minutes). Someone the server hasn't heard "playing"
    /// from for a few minutes isn't playing any more, whatever became of the phone.
    public var state: String
    public var title: String
    public var artist: String?
    public var album: String?
    /// How long the song is.
    public var seconds: Double?
    /// When it started, seconds since 1970. A play made offline comes later, with the time it was heard.
    public var at: Double
    /// Its catalogue id, when it's played from this server.
    public var track: String?

    public static let playing = "playing", stopped = "stopped", played = "played"

    public init(state: String, title: String, artist: String?, album: String?, seconds: Double?, at: Double, track: String? = nil) {
        self.state = state
        self.title = title
        self.artist = artist
        self.album = album
        self.seconds = seconds
        self.at = at
        self.track = track
    }
}

/// The one album someone wants everyone to hear, with a line on why.
public struct StaffPick: Codable, Sendable, Identifiable, Hashable {
    public var user: String
    public var title: String
    public var artist: String?
    public var year: String?
    public var note: String?
    /// When it was picked, seconds since 1970.
    public var at: Double
    /// The album in the asker's catalogue; nil when they can't play it (it's in music its owner doesn't share).
    public var albumID: String?
    public var id: String { user }

    public init(user: String, title: String, artist: String? = nil, year: String? = nil, note: String? = nil, at: Double,
                albumID: String? = nil) {
        self.user = user
        self.title = title
        self.artist = artist
        self.year = year
        self.note = note
        self.at = at
        self.albumID = albumID
    }
}

/// `PUT /v1/social/pick`: replaces the one before. `DELETE` takes it down.
public struct PickRequest: Codable, Sendable {
    /// A catalogue album the one picking can see; not a playlist, not a folder of loose songs.
    public var album: String
    /// At most `noteLimit` characters, one line.
    public var note: String?

    public static let noteLimit = 140

    public init(album: String, note: String? = nil) {
        self.album = album
        self.note = note
    }
}

/// A request someone shares, for the others to +1 (`PUT` / `DELETE /v1/social/requests/{id}/vote`): "get this for me
/// too". When it's ready, everyone who has gets it in their own inbox as well (`Job.from`); taken back before that, they
/// don't. One that couldn't be found comes to nobody until it's asked for again and found. Never says where a copy comes
/// from. Songs of a playlist import, upgrades to lossless and songs played from search aren't shared.
public struct SharedRequest: Codable, Sendable, Identifiable, Hashable {
    /// The request's (`Job.id`).
    public var id: String
    public var user: String
    public var title: String
    public var artist: String?
    public var kind: Candidate.Kind
    /// "coming" (on its way) or "missing" (no good copy found). A string, so a newer server can add one.
    public var state: String
    public var created: Double
    /// How many want it too, and who of them the asker may see.
    public var votes: Int
    public var voters: [String]
    /// The asker is one of them.
    public var voted: Bool

    public static let coming = "coming", missing = "missing"

    public init(id: String, user: String, title: String, artist: String?, kind: Candidate.Kind, state: String, created: Double,
                votes: Int = 0, voters: [String] = [], voted: Bool = false) {
        self.id = id
        self.user = user
        self.title = title
        self.artist = artist
        self.kind = kind
        self.state = state
        self.created = created
        self.votes = votes
        self.voters = voters
        self.voted = voted
    }
}

/// "Brought here by Anna · March": who got an album onto the server, on `CatalogAlbum.brought`.
public struct AlbumCredit: Codable, Sendable, Hashable {
    public var user: String
    /// When it came, seconds since 1970.
    public var at: Double
    /// The one asking brought it.
    public var you: Bool
    /// Only to the one who brought it, on the album's own page: how many others have played something on it since.
    public var listeners: Int?

    public init(user: String, at: Double, you: Bool, listeners: Int? = nil) {
        self.user = user
        self.at = at
        self.you = you
        self.listeners = listeners
    }
}
