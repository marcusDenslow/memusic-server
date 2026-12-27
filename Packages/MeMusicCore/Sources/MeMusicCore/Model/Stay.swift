import Foundation

// Whether what friends download stays on the server once their phone has it. The server's owner says who may; each of them
// says whether they want to. Otherwise it goes a week after it came to the phone.

/// `GET /v1/me/stay`. Asking also tells the server that this phone knows about it: nothing leaves before then.
public struct StayStatus: Codable, Sendable, Hashable {
    /// The owner lets your music stay.
    public var allowed: Bool
    /// It does. Never without `allowed`.
    public var on: Bool
    /// How many days it's there after it came to your phone, when it doesn't stay.
    public var days: Int
    /// What's there now that will leave, and when the first of it does.
    public var leaving: Int64?
    public var from: Double?
    /// Asked the owner, and not answered yet: when.
    public var asked: Double?
    /// The owner said no, and when you can ask again.
    public var again: Double?

    public init(allowed: Bool, on: Bool, days: Int, leaving: Int64? = nil, from: Double? = nil, asked: Double? = nil, again: Double? = nil) {
        self.allowed = allowed
        self.on = on
        self.days = days
        self.leaving = leaving
        self.from = from
        self.asked = asked
        self.again = again
    }
}

/// `PUT /v1/me/stay` (yours) and `PUT /v1/owner/users/{name}/stay` (whether they may).
public struct StayChange: Codable, Sendable {
    public var on: Bool
    public init(on: Bool) { self.on = on }
}

/// `GET` and `PUT /v1/owner/stay`: whether friends may keep music on the server.
public struct StayRule: Codable, Sendable, Hashable {
    /// nil: never decided (a server from before this). Everything stays until it is.
    public var friends: Bool?
    public var days: Int
    /// What friends have there now that would leave if they might not keep it.
    public var bytes: Int64
    /// Those who may, whatever `friends` says.
    public var people: [String]

    public init(friends: Bool?, days: Int, bytes: Int64, people: [String]) {
        self.friends = friends
        self.days = days
        self.bytes = bytes
        self.people = people
    }
}

/// Somebody who'd like their music to stay (`GET /v1/owner/stay/asks`).
public struct StayAsk: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var user: String
    /// What they're called, if that isn't their name.
    public var called: String?
    public var note: String?
    public var created: Double
    /// What they have there now, and what the disk has left for music.
    public var used: Int64
    public var free: Int64

    public init(id: String, user: String, called: String?, note: String?, created: Double, used: Int64, free: Int64) {
        self.id = id
        self.user = user
        self.called = called
        self.note = note
        self.created = created
        self.used = used
        self.free = free
    }

    public var name: String { called ?? user }
}
