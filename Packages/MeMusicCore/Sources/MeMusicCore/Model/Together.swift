import Foundation

// What the people on one meMusic Server make for each other (`/v1/social/together…`, servers with "together" in
// `ServerInfo.features`): shared playlists, song of the week, songs sent with a note, mixtapes, being on air, and what
// two people's taste has in common. Built on Friends (Model/Social.swift), whose rules hold here too: only between
// people who are both in and neither of whom hides the other, and the server applies all of it.
//
// People don't all see the same music, so a song is told by its name, and each one asking gets it as their own
// catalogue has it (`FoundSong.track`), or without when it hasn't.

/// A song by its name.
public struct SongName: Codable, Sendable, Hashable {
    public var title: String
    public var artist: String?
    public var album: String?
    public var seconds: Double?
    /// Its catalogue id, when the one naming it plays it from this server.
    public var track: String?

    /// Seconds two copies may differ in length and still be heard together: more, and one is another edit.
    public static let near = 1.5

    public init(title: String, artist: String? = nil, album: String? = nil, seconds: Double? = nil, track: String? = nil) {
        self.title = title
        self.artist = artist
        self.album = album
        self.seconds = seconds
        self.track = track
    }
}

/// A song somebody named, for the one asking.
public struct FoundSong: Codable, Sendable, Hashable {
    public var title: String
    public var artist: String?
    public var album: String?
    public var seconds: Double?
    /// The song in the asker's own catalogue, and its album's id there. nil: the server hasn't got it for them.
    public var track: CatalogTrack?
    public var albumID: String?
    /// Not there for them yet, and on its way from the phone of whoever sent it. (Servers with "lend".)
    public var coming: Bool?
    /// Heard together, everyone should have the copy that's played: off the same album, and as long. false: `track` is off
    /// another one, for when theirs can't be had. nil: not looked at, as outside of that, and by older servers.
    public var exact: Bool?

    public init(_ name: SongName, track: CatalogTrack? = nil, albumID: String? = nil) {
        title = name.title
        artist = name.artist
        album = name.album
        seconds = name.seconds
        self.track = track
        self.albumID = albumID
    }

    public var name: SongName { SongName(title: title, artist: artist, album: album, seconds: seconds, track: track?.id) }
}

/// `GET /v1/social/together`: everything of this for the one asking.
public struct Together: Codable, Sendable, Equatable {
    /// The shared playlists they're in, last changed first.
    public var playlists: [SharedPlaylist.Card]
    public var week: SongWeek?
    /// Songs sent to them that they haven't heard, oldest first: first come, first played. One that opens on a date isn't
    /// mentioned before it.
    public var gifts: [Gift]
    /// What they've sent themselves that hasn't opened yet: to whom and when, not what.
    public var sealed: [SealedGift]
    /// Mixtapes to them and from them, newest first.
    public var tapes: [Mixtape]
    /// Albums and playlists to them and from them, newest first, each with its first few songs. (Servers with "lend".)
    public var parcels: [Parcel]?

    public init(playlists: [SharedPlaylist.Card] = [], week: SongWeek? = nil, gifts: [Gift] = [], sealed: [SealedGift] = [], tapes: [Mixtape] = [], parcels: [Parcel]? = nil) {
        self.parcels = parcels
        self.playlists = playlists
        self.week = week
        self.gifts = gifts
        self.sealed = sealed
        self.tapes = tapes
    }
}

// MARK: - Shared playlists

/// `GET /v1/social/playlists/{id}`: a playlist several people add to. `POST /v1/social/playlists` makes one,
/// `DELETE` on it leaves it (the one who made it deletes it for everyone).
public struct SharedPlaylist: Codable, Sendable, Hashable, Identifiable {
    public struct Entry: Codable, Sendable, Hashable, Identifiable {
        public var id: String
        public var song: FoundSong
        /// Who added it; nil for someone the asker doesn't see.
        public var by: String?
        public var at: Double

        public init(id: String, song: FoundSong, by: String?, at: Double) {
            self.id = id
            self.song = song
            self.by = by
            self.at = at
        }
    }

    /// One in a list of them.
    public struct Card: Codable, Sendable, Hashable, Identifiable {
        public var id: String
        public var name: String
        /// Who made it, and everyone in it, them first and the asker among them.
        public var maker: String
        public var members: [String]
        public var songs: Int
        /// Up to four albums of its first songs, for a cover, and the song on each that's in here: a folder of all sorts
        /// has no cover of its own, so it's the song's picture that shows.
        public var covers: [String]
        public var coverSongs: [String]?
        public var updated: Double

        public init(id: String, name: String, maker: String, members: [String], songs: Int, covers: [String] = [], coverSongs: [String]? = nil, updated: Double) {
            self.id = id
            self.name = name
            self.maker = maker
            self.members = members
            self.songs = songs
            self.covers = covers
            self.coverSongs = coverSongs
            self.updated = updated
        }
    }

    public var card: Card
    public var entries: [Entry]
    public var id: String { card.id }

    public init(card: Card, entries: [Entry]) {
        self.card = card
        self.entries = entries
    }

    public static let nameLimit = 60, songLimit = 2000
}

/// `POST /v1/social/playlists`.
public struct SharedPlaylistRequest: Codable, Sendable {
    public var name: String
    public var members: [String]
    public var songs: [SongName]

    public init(name: String, members: [String] = [], songs: [SongName] = []) {
        self.name = name
        self.members = members
        self.songs = songs
    }
}

/// `POST /v1/social/playlists/{id}/changes`, a list of them, made in order: one thing done to a shared playlist, never
/// the whole list, so two people can change it at once. One about a song that's gone meanwhile does nothing. Everyone in
/// it adds, moves and renames; a song is taken out by whoever added it or whoever made the playlist, who also takes
/// people out. Anyone in it can bring in someone they see.
public struct SharedPlaylistChange: Codable, Sendable, Hashable {
    /// "add" (`songs`), "remove" (`entry`), "move" (`entry` before `before`, or last), "rename" (`name`),
    /// "invite" and "expel" (`name`).
    public var op: String
    public var songs: [SongName]?
    public var entry: String?
    public var before: String?
    public var name: String?

    private init(_ op: String, songs: [SongName]? = nil, entry: String? = nil, before: String? = nil, name: String? = nil) {
        self.op = op
        self.songs = songs
        self.entry = entry
        self.before = before
        self.name = name
    }

    public static func add(_ songs: [SongName]) -> Self { .init("add", songs: songs) }
    public static func remove(_ entry: String) -> Self { .init("remove", entry: entry) }
    public static func move(_ entry: String, before: String?) -> Self { .init("move", entry: entry, before: before) }
    public static func rename(_ name: String) -> Self { .init("rename", name: name) }
    public static func invite(_ name: String) -> Self { .init("invite", name: name) }
    public static func expel(_ name: String) -> Self { .init("expel", name: name) }
}

// MARK: - Song of the week

/// Everyone puts in one song by Sunday night (`PUT /v1/social/week`, `DELETE` takes it back). On Monday they're a list
/// without names, everyone guesses who put in what (`POST /v1/social/week/guesses`), and is told once they have. The
/// server opens and closes the weeks itself.
public struct SongWeek: Codable, Sendable, Hashable {
    /// When this week's songs come out, seconds since 1970.
    public var closes: Double
    /// The asker's own song for this week.
    public var mine: FoundSong?
    /// Who has put one in, of the people the asker sees and themselves. Never which.
    public var players: [String]
    /// The last week that had songs in it, if there was one.
    public var last: Round?
    /// Everyone who has guessed right at some point, most points first.
    public var scores: [Score]

    public struct Round: Codable, Sendable, Hashable, Identifiable {
        public var id: String
        /// In an order of its own that says nothing about who.
        public var songs: [Entry]
        /// Whose they can be: everyone who put in one of them but the asker.
        public var people: [String]
        /// The asker has guessed (or there's nothing to guess, with fewer than two songs of others): names are told.
        public var told: Bool

        public init(id: String, songs: [Entry], people: [String], told: Bool) {
            self.id = id
            self.songs = songs
            self.people = people
            self.told = told
        }
    }

    public struct Entry: Codable, Sendable, Hashable, Identifiable {
        public var id: String
        public var song: FoundSong
        /// Whose it is: the asker's own always, the others' once they've guessed.
        public var by: String?
        /// Who the asker said.
        public var guess: String?

        public init(id: String, song: FoundSong, by: String? = nil, guess: String? = nil) {
            self.id = id
            self.song = song
            self.by = by
            self.guess = guess
        }
    }

    public struct Score: Codable, Sendable, Hashable, Identifiable {
        public var user: String
        public var points: Int
        public var id: String { user }

        public init(user: String, points: Int) {
            self.user = user
            self.points = points
        }
    }

    public init(closes: Double, mine: FoundSong? = nil, players: [String] = [], last: Round? = nil, scores: [Score] = []) {
        self.closes = closes
        self.mine = mine
        self.players = players
        self.last = last
        self.scores = scores
    }
}

/// `POST /v1/social/week/guesses`: who put in which, by the entries' ids. The first answer counts.
public struct WeekGuesses: Codable, Sendable {
    public var round: String
    public var who: [String: String]

    public init(round: String, who: [String: String]) {
        self.round = round
        self.who = who
    }
}

// MARK: - A song with a note

/// `POST /v1/social/gifts`: "play this for Ben", now or on a date. Only to someone who takes them
/// (`SocialSettings.gifts`), and from someone who does; to oneself, on a date, always.
public struct GiftRequest: Codable, Sendable {
    public var to: String
    public var song: SongName
    /// At most `noteLimit` characters.
    public var note: String?
    /// When it opens, seconds since 1970. nil: at once.
    public var opens: Double?

    public static let noteLimit = 280

    public init(to: String, song: SongName, note: String? = nil, opens: Double? = nil) {
        self.to = to
        self.song = song
        self.note = note
        self.opens = opens
    }
}

/// One that has arrived. `DELETE /v1/social/gifts/{id}` puts it away: heard, or not wanted.
public struct Gift: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    /// Whoever sent it; the asker themselves, from a while ago.
    public var from: String
    public var song: FoundSong
    public var note: String?
    /// When it was sent, and the date it was kept for if there was one.
    public var sent: Double
    public var opened: Double?

    public init(id: String, from: String, song: FoundSong, note: String? = nil, sent: Double, opened: Double? = nil) {
        self.id = id
        self.from = from
        self.song = song
        self.note = note
        self.sent = sent
        self.opened = opened
    }
}

/// One on its way to a date, for whoever sent it. `DELETE /v1/social/gifts/{id}` takes it back.
public struct SealedGift: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var to: String
    public var opens: Double

    public init(id: String, to: String, opens: Double) {
        self.id = id
        self.to = to
        self.opens = opens
    }
}

// MARK: - An album or a playlist

/// `POST /v1/social/parcels`: a whole album or playlist for a friend, as it is now. Who can be sent one is as with songs.
/// The answer is `ParcelSent`.
public struct ParcelRequest: Codable, Sendable {
    public var to: String
    public var title: String
    public var artist: String?
    /// An album; otherwise a playlist.
    public var album: Bool
    public var note: String?
    public var songs: [SongName]

    /// So many songs go in one, and in one `LendRequest`.
    public static let most = 500

    public init(to: String, title: String, artist: String? = nil, album: Bool, note: String? = nil, songs: [SongName]) {
        self.to = to
        self.title = title
        self.artist = artist
        self.album = album
        self.note = note
        self.songs = songs
    }
}

/// It's on its way. `tickets`: one a song, for those the server hasn't got and the phone has to send (`LendAnswer`).
public struct ParcelSent: Codable, Sendable, Hashable {
    public var id: String
    public var tickets: [String?]

    public init(id: String, tickets: [String?]) {
        self.id = id
        self.tickets = tickets
    }
}

/// One of them, for either of the two. `GET /v1/social/parcels/{id}` has all its songs; `POST …/{id}/open` once it has been
/// looked at by the one it's for; `DELETE` throws it away, for both.
public struct Parcel: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var from: String
    public var to: String
    public var title: String
    public var artist: String?
    public var album: Bool
    public var note: String?
    public var sent: Double
    public var opened: Double?
    public var count: Int
    /// So many of its songs are still on their way from the sender's phone.
    public var coming: Int
    public var songs: [FoundSong]

    public init(id: String, from: String, to: String, title: String, artist: String? = nil, album: Bool, note: String? = nil, sent: Double, opened: Double? = nil,
                count: Int, coming: Int = 0, songs: [FoundSong] = []) {
        self.id = id
        self.from = from
        self.to = to
        self.title = title
        self.artist = artist
        self.album = album
        self.note = note
        self.sent = sent
        self.opened = opened
        self.count = count
        self.coming = coming
        self.songs = songs
    }
}

// MARK: - Lending

/// `POST /v1/social/lend`: these people should be able to play these songs, as they've been sent them, or are in a jam or a
/// shared playlist with them. What the server has and they can't see, they get. (Servers with "lend".)
public struct LendRequest: Codable, Sendable {
    public var to: [String]
    public var songs: [SongName]
    /// Only for as long as they hear the same thing: a jam, or listening along. Gone soon after it's over, instead of a
    /// month after they last played it. (Servers with "reports"; others don't know of it.)
    public var passing: Bool?
    /// With `passing`: the same song off another album won't do (`FoundSong.exact`). Older apps don't say, and get by with one.
    public var exact: Bool?

    public init(to: [String], songs: [SongName], passing: Bool? = nil, exact: Bool? = nil) {
        self.to = to
        self.songs = songs
        self.passing = passing
        self.exact = exact
    }
}

/// One a song. A ticket: the server hasn't got it, and takes the file with `PUT /v1/social/lend/{ticket}?name=…`, its cover
/// before it if there's none in the file (`PUT …/{ticket}/cover`). `DELETE …/{ticket}`: it isn't coming. nil: nothing to do.
/// Servers with "parts" also take it in pieces (`LendParts`). What a file was good for is in the answer's `LendParts.done`.
public struct LendAnswer: Codable, Sendable, Hashable {
    public var tickets: [String?]
    /// One a song: whether everyone who waits for it has another copy to play till then. (Servers that know `LendRequest.exact`.)
    public var spare: [Bool]?

    public init(tickets: [String?], spare: [Bool]? = nil) {
        self.tickets = tickets
        self.spare = spare
    }
}

/// A song sent in pieces, in any order and by more than one connection: `PUT /v1/social/lend/{ticket}/parts?name=…&v=…&at=…&of=…`
/// takes the bytes from `at` of a file of `of` bytes, and `GET …/{ticket}/parts?v=…` answers with what's there. `v` is up to the
/// phone: another one is another file, and starts over. The piece that makes it whole delivers it. (Servers with "parts".)
public struct LendParts: Codable, Sendable, Hashable {
    public struct Part: Codable, Sendable, Hashable {
        public var at: Int64
        public var bytes: Int64

        public init(at: Int64, bytes: Int64) { (self.at, self.bytes) = (at, bytes) }
    }

    public var have: [Part]

    public init(have: [Part]) { self.have = have }

    /// The header with every ticket a file was good for, its own first: the same song for somebody else needn't be sent again.
    public static let done = "Memusic-Done"
    /// A piece is at least this big, but for the last one.
    public static let least: Int64 = 1 << 20
}

// MARK: - Mixtapes

/// A tape for someone: two sides, a note on each song, and a few seconds of the sender's voice before the ones they
/// wanted to say something about. Made with `POST /v1/social/tapes`, the voices with `PUT …/{id}/voices/{side}{n}`
/// ("a0" is the first song), and off with `POST …/{id}/send`. The one it's for sees only that there is one until they
/// open it (`POST …/{id}/open`); what's on it comes from then on, and it plays in order until they've been
/// through it once (`POST …/{id}/heard`).
public struct Mixtape: Codable, Sendable, Hashable, Identifiable {
    public struct Song: Codable, Sendable, Hashable {
        public var song: FoundSong
        public var note: String?
        /// There's a voice before it.
        public var voice: Bool

        public init(song: FoundSong, note: String? = nil, voice: Bool = false) {
            self.song = song
            self.note = note
            self.voice = voice
        }
    }

    public var id: String
    public var from: String
    public var to: String
    public var title: String
    /// Which of the app's tape colours.
    public var ink: Int
    /// How long the tape is, in minutes: half on each side.
    public var minutes: Int
    /// nil until it's opened, for the one it's for.
    public var a: [Song]?
    public var b: [Song]?
    public var sent: Double
    public var opened: Double?
    /// When it had been played through once.
    public var heard: Double?

    public init(id: String, from: String, to: String, title: String, ink: Int = 0, minutes: Int = 60, a: [Song]? = nil, b: [Song]? = nil,
                sent: Double, opened: Double? = nil, heard: Double? = nil) {
        self.id = id
        self.from = from
        self.to = to
        self.title = title
        self.ink = ink
        self.minutes = minutes
        self.a = a
        self.b = b
        self.sent = sent
        self.opened = opened
        self.heard = heard
    }

    public static let titleLimit = 40, noteLimit = 140
    /// The most a voice may weigh: ten seconds of speech are a tenth of it.
    public static let voiceBytes = 1 << 20
}

/// `POST /v1/social/tapes`.
public struct MixtapeRequest: Codable, Sendable {
    public struct Song: Codable, Sendable, Hashable {
        public var song: SongName
        public var note: String?

        public init(song: SongName, note: String? = nil) {
            self.song = song
            self.note = note
        }
    }

    public var to: String
    public var title: String
    public var ink: Int
    public var minutes: Int
    public var a: [Song]
    public var b: [Song]

    public init(to: String, title: String, ink: Int, minutes: Int, a: [Song], b: [Song]) {
        self.to = to
        self.title = title
        self.ink = ink
        self.minutes = minutes
        self.a = a
        self.b = b
    }
}

/// `POST /v1/social/playable`: which of these songs someone else has on the server, so nobody makes them a tape they
/// can't hear. The answer is one Bool a song.
public struct PlayableRequest: Codable, Sendable {
    public var to: String
    public var songs: [SongName]

    public init(to: String, songs: [SongName]) {
        self.to = to
        self.songs = songs
    }
}

// MARK: - On air

/// `PUT /v1/social/air`: what someone who's on air is playing and where they are in it, told whenever that changes and
/// every `AirState.heartbeat` seconds. `DELETE` goes off. Answered with who's listening along.
public struct AirState: Codable, Sendable, Hashable {
    public var song: SongName?
    public var playing: Bool
    public var position: Double
    /// What they have lined up after it, the next one first: whoever is along has it ready, and somewhere to skip to.
    public var queue: [AirRow<SongName>]?
    /// Friends put songs on too. nil: they only listen.
    public var jam: AirJam?

    /// Not heard from for three of these, they're off.
    public static let heartbeat: Double = 15
    /// As many as `queue` holds.
    public static let ahead = 50

    public init(song: SongName?, playing: Bool, position: Double, queue: [AirRow<SongName>]? = nil, jam: AirJam? = nil) {
        self.song = song
        self.playing = playing
        self.position = position
        self.queue = queue
        self.jam = jam
    }

    /// The same, but for where they are in the song.
    public func isSame(as other: AirState) -> Bool {
        var here = self
        here.position = other.position
        return here == other
    }
}

/// A song lined up on somebody's phone, by the name it goes by there. `by`: who put it on, in a jam; nil, the host.
public struct AirRow<Song: Codable & Sendable & Hashable>: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var song: Song
    public var by: String?

    public init(id: String, song: Song, by: String? = nil) {
        self.id = id
        self.song = song
        self.by = by
    }
}

/// What makes being on air a jam: one queue that everyone in it puts songs on, played on each of their phones.
public struct AirJam: Codable, Sendable, Hashable {
    /// A word of its own, another for each jam.
    public var id: String
    /// Who put on the song that's on; nil: the host.
    public var by: String?
    /// So many of the queue, from the front, were put there by hand. After those it's the host's list.
    public var added: Int
    /// What that list is called.
    public var list: String?
    /// Whom the host has asked in: nobody else hears of it. nil, from an app that doesn't ask: all their friends. The
    /// others aren't told who.
    public var with: [String]?
    /// They were on air before it, so whoever isn't asked in can still listen along. Otherwise it's as if they were off.
    public var open: Bool?
    /// The song that's on, by its id in the queue: what a `JamMove` is about. nil from an app that doesn't know those.
    public var on: String?
    /// When the others skip, go back or move a song, it's for everyone (`JamMove`). Otherwise that's on their own phone.
    public var steer: Bool?
    /// Those the host has asked in again since, and how often: each time they're told anew. The others aren't told.
    public var again: [String: Int]?
    /// What one of the others did to it last.
    public var did: JamDid?

    public init(id: String, by: String? = nil, added: Int = 0, list: String? = nil, with: [String]? = nil, open: Bool? = nil,
                on: String? = nil, steer: Bool? = nil, again: [String: Int]? = nil, did: JamDid? = nil) {
        self.id = id
        self.by = by
        self.added = added
        self.list = list
        self.with = with
        self.open = open
        self.on = on
        self.steer = steer
        self.again = again
        self.did = did
    }
}

/// `POST /v1/social/air/{name}/moves`: what somebody in a jam wants done to it, one thing at a time. The host's phone does
/// it, if they may (`AirJam.steer`); 403 when not. (Servers with "steer".)
public struct JamMove: Codable, Sendable, Hashable {
    /// The song that was on for them (`AirJam.on`). Once it isn't, somebody was faster: skipping or going back does nothing.
    public var on: String
    /// On to the next song.
    public var skip: Bool?
    /// On to this one, further down the queue.
    public var to: String?
    /// true: the song before. false: as the Back button does, which starts this one over when it's been on for a bit.
    public var back: Bool?
    /// This one of the queue goes ahead of `before`; without that, to the end of its part.
    public var song: String?
    public var before: String?

    public init(on: String, skip: Bool? = nil, to: String? = nil, back: Bool? = nil, song: String? = nil, before: String? = nil) {
        self.on = on
        self.skip = skip
        self.to = to
        self.back = back
        self.song = song
        self.before = before
    }
}

/// A `JamMove` that was done, for everyone else in the jam to hear of.
public struct JamDid: Codable, Sendable, Hashable {
    /// Counts up, so the same thing twice is two things.
    public var number: Int
    public var by: String
    /// "skip", "back", "to" or "move".
    public var what: String
    public var title: String?

    public init(number: Int, by: String, what: String, title: String? = nil) {
        self.number = number
        self.by = by
        self.what = what
        self.title = title
    }
}

/// `POST /v1/social/air/{name}/songs`, a list of `SongName`: songs for somebody's jam, `most` at a time. The answer is
/// which of them won't be heard by whom. One the host hasn't got isn't put on; the others are. `DELETE …/songs/{id}`
/// takes one of your own out again. To your own jam nothing is added, as it's your phone's queue: it's only the answer.
public struct JamAnswer: Codable, Sendable, Hashable {
    public struct Missing: Codable, Sendable, Hashable {
        public var title: String
        public var who: [String]

        public init(title: String, who: [String]) {
            self.title = title
            self.who = who
        }
    }

    public var missing: [Missing]
    public static let most = 50

    public init(missing: [Missing] = []) { self.missing = missing }
}

/// One of `all`, from somebody in a jam: everyone in it sees it go by, and it's gone. `POST /v1/social/air/{name}/reactions`
/// with only `what`, by whoever is in step, the host too. Answers have the last few (`AirNow`, `JamDesk`): what's
/// numbered higher than the last one seen is new. (Servers with "reactions".)
public struct JamReaction: Codable, Sendable, Hashable {
    /// Counts up, so the same one twice is two.
    public var number: Int?
    public var by: String?
    public var what: String

    /// No others: it isn't a way to write something.
    public static let all = ["❤️", "🔥", "😂", "😭", "💀"]
    /// How long the server keeps one, in seconds, and how many one person can send in that time.
    public static let kept: Double = 10
    public static let most = 12

    public init(number: Int? = nil, by: String? = nil, what: String) {
        self.number = number
        self.by = by
        self.what = what
    }
}

/// `GET /v1/social/air?after={version}`, the host's question while a jam is on: what friends want done with the queue, and
/// who's in. With the last `version`, which says those before it are done, it waits up to 25 seconds for more.
public struct JamDesk: Codable, Sendable, Hashable {
    /// Somebody wants songs added, or one of their own taken out.
    public struct Ask: Codable, Sendable, Hashable {
        public var number: Int
        public var by: String
        public var add: [FoundSong]?
        public var takeOut: String?
        /// Skipping, going back, moving a song.
        public var move: JamMove?

        public init(number: Int, by: String, add: [FoundSong]? = nil, takeOut: String? = nil, move: JamMove? = nil) {
            self.number = number
            self.by = by
            self.add = add
            self.takeOut = takeOut
            self.move = move
        }
    }

    public var version: Int
    public var asks: [Ask]
    public var listeners: [String]
    /// `AirNow.aside`.
    public var aside: [String]?
    /// `AirNow.reactions`.
    public var reactions: [JamReaction]?

    public init(version: Int, asks: [Ask] = [], listeners: [String] = [], aside: [String]? = nil, reactions: [JamReaction]? = nil) {
        self.version = version
        self.aside = aside
        self.reactions = reactions
        self.asks = asks
        self.listeners = listeners
    }
}

/// `GET /v1/social/news?after={version}`: waits up to 25 seconds for something new for whoever asks: a song or a mixtape
/// sent to them, or a jam somebody started. What it is, `social` and `social/together` say. (Servers with "jam".)
public struct SocialNews: Codable, Sendable, Hashable {
    public var version: Int
    /// Songs and mixtapes waiting for them: one with a date on it turns up by itself.
    public var waiting: Int

    public init(version: Int, waiting: Int) {
        self.version = version
        self.waiting = waiting
    }
}

/// `GET /v1/social/air/{name}?after={version}`: what they're playing now. With the last `version` it waits, up to 25
/// seconds, until something has changed; 404 once they're off air. Everyone plays their own copy. With `apart=1` it only
/// looks: whoever asks has gone their own way in the music, and doesn't count as listening. For as long as they go on asking
/// they're still in a jam, out of step (`aside`). `DELETE` with it says so at once; without it they've left.
public struct AirNow: Codable, Sendable, Hashable {
    public var version: Int
    public var song: FoundSong?
    public var playing: Bool
    /// Where they are in it as this is sent.
    public var position: Double
    /// Who's listening along, of the people the asker sees and themselves.
    public var listeners: [String]
    /// In the jam, and out of step with it: they skipped something, say, and can come back any moment. nil from a server
    /// before it.
    public var aside: [String]?
    /// `AirState.queue`, as the asker has them. nil from a server before it.
    public var queue: [AirRow<FoundSong>]?
    public var jam: AirJam?
    /// In a jam: what was sent in the last few seconds, oldest first.
    public var reactions: [JamReaction]?

    public init(version: Int, song: FoundSong?, playing: Bool, position: Double, listeners: [String] = [], aside: [String]? = nil, queue: [AirRow<FoundSong>]? = nil, jam: AirJam? = nil,
                reactions: [JamReaction]? = nil) {
        self.version = version
        self.aside = aside
        self.reactions = reactions
        self.song = song
        self.playing = playing
        self.position = position
        self.listeners = listeners
        self.queue = queue
        self.jam = jam
    }
}

// MARK: - Taste

/// `PUT /v1/social/taste`, a list of these: the songs someone played most lately and how often, as their phone counts
/// them. The server keeps this list and nothing about when, and only while `SocialSettings.taste` is on.
public struct TastePlay: Codable, Sendable, Hashable {
    public var song: SongName
    public var plays: Int

    public static let limit = 300

    public init(song: SongName, plays: Int) {
        self.song = song
        self.plays = plays
    }
}

/// `GET /v1/social/blend/{name}`: what the two of them have in common, and a playlist of it, new every day. 404 unless
/// both share their taste.
public struct Blend: Codable, Sendable, Hashable {
    /// How alike they are, 0…100.
    public var percent: Int
    /// Artists they both play, the most first.
    public var artists: [String]
    /// Today's songs, those of them the asker can play.
    public var songs: [Song]
    /// What the other one loves and the asker has never played.
    public var blind: [FoundSong]

    public struct Song: Codable, Sendable, Hashable {
        public var song: FoundSong
        /// Who plays it: one of the two, or nil for both.
        public var by: String?

        public init(song: FoundSong, by: String?) {
            self.song = song
            self.by = by
        }
    }

    public init(percent: Int, artists: [String], songs: [Song], blind: [FoundSong]) {
        self.percent = percent
        self.artists = artists
        self.songs = songs
        self.blind = blind
    }
}
