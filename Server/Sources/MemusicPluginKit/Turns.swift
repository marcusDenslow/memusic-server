import Foundation

/// Who a piece of work is for. Set by the HTTP routes (a person searching) and the importer (a playlist working
/// through its songs) with `Requester.$current.withValue`, and read deep inside a source, so sources can queue fairly
/// without the `Source` protocol having to carry it. Unstructured `Task {}`s inherit it, which is how it gets from a
/// route through `Searches` into a source's search.
public struct Requester: Codable, Sendable {
    public var user: String
    /// Higher goes first (`memusic users NAME --priority N`).
    public var priority: Int
    /// A playlist import rather than a person waiting at a screen: it waits behind people, and never takes the
    /// slots kept for them.
    public var background: Bool

    public init(user: String, priority: Int, background: Bool) {
        self.user = user
        self.priority = priority
        self.background = background
    }

    @TaskLocal public static var current: Requester?

    /// Work that nobody in particular asked for: last in line.
    public static let anonymous = Requester(user: "", priority: Int.min, background: true)

    /// Who goes first: people before imports, then priority, then whoever had a turn longest ago. Nil for a tie,
    /// which the caller breaks by first come.
    public static func before(_ a: Requester, _ aLast: Date, _ b: Requester, _ bLast: Date) -> Bool? {
        if a.background != b.background { return !a.background }
        if a.priority != b.priority { return a.priority > b.priority }
        if aLast != bLast { return aLast < bLast }
        return nil
    }
}

/// At most `limit` entries per `window` seconds, handed out in `Requester` order rather than whoever wakes first.
/// Background work only gets `limit - reserve` of them, so a person searching never waits for a whole window
/// behind a playlist import.
public actor RateGate {
    public nonisolated let limit: Int
    public nonisolated let window: TimeInterval
    public nonisolated let reserve: Int

    private struct Waiter {
        let serial: Int
        let who: Requester
        let continuation: CheckedContinuation<Void, Never>
    }

    private var granted: [Date] = []
    private var waiting: [Waiter] = []
    private var lastTurn: [String: Date] = [:]
    private var serial = 0
    private var wake: Task<Void, Never>?
    private let clock: @Sendable () -> Date

    public init(limit: Int, per window: TimeInterval, reserve: Int, clock: @escaping @Sendable () -> Date = { .now }) {
        self.clock = clock
        self.limit = limit
        self.window = window
        self.reserve = min(reserve, limit - 1)
    }

    /// Returns when it's this caller's turn.
    public func enter(_ who: Requester) async {
        serial += 1
        let serial = serial
        await withCheckedContinuation { continuation in
            waiting.append(Waiter(serial: serial, who: who, continuation: continuation))
            dispatch()
        }
    }

    /// "12 of 30 in the last 220 s, 3 waiting"
    public func snapshot() -> (used: Int, waiting: Int) {
        prune()
        return (granted.count, waiting.count)
    }

    private func prune() {
        let cutoff = clock().addingTimeInterval(-window)
        granted.removeAll { $0 < cutoff }
    }

    private func dispatch() {
        prune()
        while let best = waiting.indices.min(by: { order(waiting[$0], waiting[$1]) }) {
            let w = waiting[best]
            let room = w.who.background ? limit - reserve : limit
            guard granted.count < room else {
                // Full: come back when the oldest one leaves the window.
                let at = (granted.first ?? clock()).addingTimeInterval(window + 0.2)
                wake?.cancel()
                wake = Task {
                    try? await Task.sleep(for: .seconds(max(0.2, at.timeIntervalSince(self.clock()))))
                    guard !Task.isCancelled else { return }
                    self.dispatch()
                }
                return
            }
            waiting.remove(at: best)
            let now = clock()
            granted.append(now)
            lastTurn[w.who.user] = now
            w.continuation.resume()
        }
    }

    private func order(_ a: Waiter, _ b: Waiter) -> Bool {
        Requester.before(a.who, lastTurn[a.who.user] ?? .distantPast, b.who, lastTurn[b.who.user] ?? .distantPast)
            ?? (a.serial < b.serial)
    }
}
