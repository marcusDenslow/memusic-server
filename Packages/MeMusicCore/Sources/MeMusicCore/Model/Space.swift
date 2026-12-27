import Foundation

// How much room everyone has on the server: what each person may keep there, and asking its owner for more.

/// What music takes on a disk, before anybody knows which copy it will be.
public enum SpaceEstimate {
    /// A song whose length nobody said, in seconds.
    public static let song = 220

    /// Bytes for each second of music, as FLAC at the most a preset goes for.
    public static func perSecond(_ quality: ImportQuality) -> Double {
        switch quality {
        case .efficient: 110_000
        case .hires: 360_000
        case .highest: 700_000
        }
    }

    public static func bytes(seconds: Double, _ quality: ImportQuality) -> Int64 { Int64(seconds * perSecond(quality)) }

    /// Bytes as an estimate is said: whole numbers from ten up ("168 GB", never "167.93 GB").
    public static func about(_ bytes: Int64) -> String {
        for (unit, name) in [(1e12, "TB"), (1e9, "GB"), (1e6, "MB")] where Double(bytes) >= unit {
            let n = Double(bytes) / unit
            return "\(n.formatted(.number.precision(.fractionLength(n >= 10 || n == n.rounded() ? 0 : 1)))) \(name)"
        }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// What somebody's waiting downloads would take.
public struct SpaceNeed: Codable, Sendable, Hashable {
    public var songs: Int
    /// In the quality that was picked, or the copy that was found.
    public var likely: Int64
    /// If every song still being looked for came in 24-bit, 192 kHz: far more than it's likely to be.
    public var most: Int64

    public init(songs: Int, likely: Int64, most: Int64) {
        self.songs = songs
        self.likely = likely
        self.most = most
    }
}

/// `GET /v1/me/space`: how much of the server is yours, and what waits for more of it.
public struct SpaceStatus: Codable, Sendable, Hashable {
    /// Your music on the server, what's coming now included.
    public var used: Int64
    /// nil: as much as there is.
    public var limit: Int64?
    /// What hasn't started yet. nil: nothing.
    public var need: SpaceNeed?
    /// It won't all fit.
    public var short: Bool
    /// The server's disk is nearly full: new downloads wait, everyone's.
    public var low: Bool
    /// Asked the owner for more, and not answered yet: when.
    public var asked: Double?
    /// The owner said no, and when you can ask again.
    public var again: Double?

    public init(used: Int64, limit: Int64?, need: SpaceNeed?, short: Bool, low: Bool, asked: Double? = nil, again: Double? = nil) {
        self.used = used
        self.limit = limit
        self.need = need
        self.short = short
        self.low = low
        self.asked = asked
        self.again = again
    }

    public var left: Int64? { limit.map { max(0, $0 - used) } }
}

/// `POST /v1/me/space/ask`: more room, please.
public struct SpaceRequest: Codable, Sendable {
    /// Why, in their own words.
    public var note: String?
    public init(note: String?) { self.note = note }
    /// The longest a note gets.
    public static let longest = 200
}

/// Somebody asking the owner for more room (`GET /v1/owner/space/asks`).
public struct SpaceAsk: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var user: String
    /// What they're called, if that isn't their name.
    public var called: String?
    public var note: String?
    public var created: Double
    /// The playlist, album or song it's for, and how many other things besides.
    public var what: String
    public var others: Int
    public var need: SpaceNeed
    public var used: Int64
    public var limit: Int64
    /// What the server's disk has left for music, and all of it.
    public var free: Int64
    public var total: Int64

    public init(id: String, user: String, called: String?, note: String?, created: Double, what: String, others: Int, need: SpaceNeed,
                used: Int64, limit: Int64, free: Int64, total: Int64) {
        self.id = id
        self.user = user
        self.called = called
        self.note = note
        self.created = created
        self.what = what
        self.others = others
        self.need = need
        self.used = used
        self.limit = limit
        self.free = free
        self.total = total
    }

    public var name: String { called ?? user }
}

/// `GET /v1/owner/space`: the disk, what each person may keep, and what they do keep.
public struct SpaceOverview: Codable, Sendable, Hashable {
    /// What each person gets, unless they have an amount of their own. nil: no limit.
    public var each: Int64?
    /// Left on the disk for music, over what's always kept free.
    public var free: Int64
    public var total: Int64
    public var low: Bool
    public var people: [Person]

    public struct Person: Codable, Sendable, Hashable, Identifiable {
        public var name: String
        public var used: Int64
        /// nil: no limit.
        public var limit: Int64?
        /// Set for them, rather than what everyone gets.
        public var own: Bool
        public var id: String { name }

        public init(name: String, used: Int64, limit: Int64?, own: Bool) {
            self.name = name
            self.used = used
            self.limit = limit
            self.own = own
        }
    }

    public init(each: Int64?, free: Int64, total: Int64, low: Bool, people: [Person]) {
        self.each = each
        self.free = free
        self.total = total
        self.low = low
        self.people = people
    }
}

/// `PUT /v1/owner/space` (everyone) and `PUT /v1/owner/users/{name}/space` (one person): so many bytes, no limit
/// (`bytes` nil), or for one person what everyone gets (`usual`).
public struct SpaceChange: Codable, Sendable {
    public var bytes: Int64?
    public var usual: Bool?

    public init(bytes: Int64?, usual: Bool? = nil) {
        self.bytes = bytes
        self.usual = usual
    }
}

/// Why something waits (`Job.held`, `ImportStatus.held`). Strings, so an older phone reads a newer server.
public enum Held {
    /// The one who asked for it has no room left.
    public static let space = "space"
    /// The server's disk is nearly full.
    public static let disk = "disk"
    /// Enough of the same person's is waiting for their phone already: a playlist goes on as the phone takes it.
    public static let phone = "phone"
}
