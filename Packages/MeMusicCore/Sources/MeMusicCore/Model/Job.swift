import Foundation

/// A request: one candidate the server fetches, checks and gets ready for the phone.
///
///     queued → downloading → verifying → finishing → ready → delivered
///                                ↓
///                            rejected ──(next-best copy of the same release, up to 6 tries)──→ queued
///
/// `failed` is for when it can't go on at all: the source refused, or every copy tried was rejected.
public struct Job: Codable, Hashable, Identifiable, Sendable {
    public enum State: String, Codable, Hashable, Sendable {
        case queued
        case downloading
        case verifying
        /// Fake or won't play. The files are already deleted; `reason` says why.
        case rejected
        /// Cover and tags.
        case finishing
        /// In the inbox, waiting for the phone.
        case ready
        /// The phone has it; the server has moved it to its library.
        case delivered
        case failed
    }

    /// How many copies one request may try before giving up.
    public static let maxAttempts = 6

    public var id: String
    /// The copy being fetched now. A retry swaps in the next-best one, so this can change.
    public var candidate: Candidate
    /// A phone playlist to add it to on delivery.
    public var playlist: String?
    /// The playlist import it's part of, if any (`ImportStatus.id`): clients group those under the import.
    public var importID: String?
    /// Who asked for it (a server user, see `memusic users`). Each phone only sees its own user's requests.
    public var user: String?
    public var state: State
    /// 0…1 while downloading.
    public var progress: Double?
    /// Why the last copy was rejected or the job failed, in the Helper's chip wording ("Fake · likely MP3 320").
    /// Kept while a retry runs, so the phone can say what's happening.
    public var reason: String?
    /// 1 for the first copy, up to `maxAttempts`; past that for the ones in lower quality (`JobRequest.lower`).
    public var attempt: Int
    /// Waiting in line at the source: our place, when it says.
    public var place: Int?
    /// What the check found, once it has run.
    public var verdict: Verdict?
    /// It's here, and not lossless: what it is instead, "MP3 320", or "MP3 quality" for a FLAC made from one. nil when it is
    /// lossless, and from servers without "lower" in `ServerInfo.features`.
    public var lower: String?
    /// Seconds since 1970, so every client reads it the same way.
    public var created: Double
    /// While downloading: bytes per second right now, and seconds left at that rate.
    public var speed: Double?
    public var eta: Double?
    /// Asked for with ▶ (`JobRequest.stream`): played as it arrives, filed on the server, never delivered.
    public var stream: Bool?
    /// A play-now request's tracks that have arrived and passed their check, as a catalogue album: the phone plays
    /// each through `GET /v1/catalog/tracks/{id}` as soon as it shows up here. Grows while the rest arrive; starts
    /// over if a copy is thrown out and the next one tried.
    public var playable: CatalogAlbumDetail?
    /// Upgrading something already on the phone to lossless: the phone's id for it (an album's), handed back on the
    /// delivered `InboxItem` so the phone swaps the files under it instead of adding a second copy.
    public var replaces: String?
    /// How many others want it too (+1s, `SharedRequest`): for the one who asked, and the server's owner. nil when
    /// nobody has said so.
    public var votes: Int?

    /// Whose request this came with: someone else asked for it, and you gave it a +1. nil for your own.
    public var from: String?

    /// It can't start yet, for want of room: whose (`Held`). nil: it isn't waiting for that.
    public var held: String?

    /// `false`: another of your devices asked for it, and gets it (`InboxItem.mine`). nil otherwise, or from an older server.
    public var mine: Bool?

    // The details, only from `GET /v1/jobs/{id}` (the list leaves them out to stay small).
    /// What happened, oldest first.
    public var steps: [Step]?
    /// Each file of the copy being fetched.
    public var files: [FileProgress]?
    /// Each track's check.
    public var checks: [TrackCheck]?
    /// The last copy that was thrown out for failing the check, and its tracks' checks: the cliff, on show.
    public var rejectedChecks: [TrackCheck]?
    public var rejectedCopy: Int?

    public struct Step: Codable, Hashable, Sendable {
        public var at: Double
        /// "ask", "queue", "download", "check", "cover", "send", "done", "retry", "fail". A string, so a newer server
        /// can add one without breaking an older phone.
        public var stage: String
        public var text: String

        public init(at: Double, stage: String, text: String) {
            self.at = at
            self.stage = stage
            self.text = text
        }
    }

    public struct FileProgress: Codable, Hashable, Sendable {
        public var name: String
        public var size: Int64
        public var bytes: Int64
        /// "waiting", "queued", "downloading", "done", "failed"
        public var state: String
        public var speed: Double?
        public var place: Int?

        public init(name: String, size: Int64, bytes: Int64, state: String, speed: Double?, place: Int?) {
            self.name = name
            self.size = size
            self.bytes = bytes
            self.state = state
            self.speed = speed
            self.place = place
        }
    }

    public struct TrackCheck: Codable, Hashable, Sendable {
        public var name: String
        /// "waiting", "checking", "done"
        public var state: String
        public var verdict: Verdict?
        /// `Verifier.Report.levels`: dB against the 10–12 kHz reference, every 500 Hz from 500 Hz up.
        public var levels: [Float]?
        public var sampleRate: Double?
        /// The encoder's blocks, for a fake they gave away. nil otherwise, or from an older server.
        public var blocks: Blocks?
        /// What the song really is, by its sound (AcoustID), against what its tags say. nil: not checked (no
        /// AcoustID key on the server, or an older server).
        public var heard: Heard?

        public init(name: String, state: String, verdict: Verdict? = nil, levels: [Float]? = nil, sampleRate: Double? = nil) {
            self.name = name
            self.state = state
            self.verdict = verdict
            self.levels = levels
            self.sampleRate = sampleRate
        }

        /// A fake: what it was made from, for `AudioFormat.madeFrom`.
        public var madeFrom: String? {
            guard case let .transcode(khz)? = verdict else { return nil }
            if let blocks { return blocks.codec }
            return Verifier.hasCliff(khz) ? Verifier.likelySource(khz).replacingOccurrences(of: " / V0", with: "") : "Lossy"
        }
    }

    /// Where a lossy encoder's blocks start (`BlockGrid`).
    public struct Blocks: Codable, Hashable, Sendable {
        /// "MP3", "AAC", "Ogg"
        public var codec: String
        /// How much each possible start stands out, in 64 bars. The real one towers over the others.
        public var starts: [Float]

        public init(codec: String, starts: [Float]) {
            self.codec = codec
            self.starts = starts
        }
    }

    /// A track's sound, looked up: is it the song its tags say?
    public struct Heard: Codable, Hashable, Sendable {
        /// "same": the song it says. "other": another song by the same artist (a mislabelled track; it plays on).
        /// "different": someone else's song altogether, which counts against the copy. "unknown": AcoustID doesn't
        /// know the sound (or couldn't be asked). A string, so a newer server can add one.
        public var state: String
        /// What the sound is, when known: the recording's title and artists, as MusicBrainz has them.
        public var title: String?
        public var artist: String?
        /// What the file's tags (or its name) said it was.
        public var tagged: String?

        public init(state: String, title: String? = nil, artist: String? = nil, tagged: String? = nil) {
            self.state = state
            self.title = title
            self.artist = artist
            self.tagged = tagged
        }

        public static let same = "same", other = "other", different = "different", unknown = "unknown"
    }

    /// The list version: everything but the details.
    public var summary: Job {
        var copy = self
        copy.steps = nil
        copy.files = nil
        copy.checks = nil
        copy.rejectedChecks = nil
        copy.playable = nil
        return copy
    }

    public init(id: String, candidate: Candidate, playlist: String? = nil, state: State = .queued,
                progress: Double? = nil, reason: String? = nil, attempt: Int = 1, created: Double = Date().timeIntervalSince1970) {
        self.id = id
        self.candidate = candidate
        self.playlist = playlist
        self.state = state
        self.progress = progress
        self.reason = reason
        self.attempt = attempt
        self.created = created
    }

    /// Still going: neither in the inbox nor given up on.
    public var isActive: Bool { [.queued, .downloading, .verifying, .finishing].contains(state) }
}
