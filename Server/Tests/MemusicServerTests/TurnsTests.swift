import Foundation
@testable import MemusicServer
import Testing

/// The order `RateGate` hands out turns in: who goes first when the window is full.
@Suite struct RateGateTests {
    actor Log {
        var names: [String] = []
        func add(_ name: String) { names.append(name) }
    }

    static func who(_ user: String, _ priority: Int, background: Bool) -> Requester {
        Requester(user: user, priority: priority, background: background)
    }

    /// Queue `entries` one by one (each is waiting before the next arrives), then wait until all have had a turn.
    static func queue(_ gate: RateGate, _ entries: [(String, Requester)], log: Log) async {
        await withTaskGroup(of: Void.self) { group in
            for (name, who) in entries {
                group.addTask {
                    await gate.enter(who)
                    await log.add(name)
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    @Test func peopleBeforeImportsThenPriority() async {
        // One turn per window, so each turn is its own moment and the log's order is the gate's order.
        let gate = RateGate(limit: 1, per: 0.25, reserve: 0)
        await gate.enter(Self.who("x", 0, background: false)) // window full
        let log = Log()
        await Self.queue(gate, [
            ("ola import", Self.who("ola", 0, background: true)),
            ("owner import", Self.who("owner", 10, background: true)),
            ("ola search", Self.who("ola", 0, background: false)),
            ("owner search", Self.who("owner", 10, background: false)),
        ], log: log)
        let names = await log.names
        #expect(names == ["owner search", "ola search", "owner import", "ola import"])
    }

    @Test func importsNeverTakeTheReservedSlots() async {
        let gate = RateGate(limit: 3, per: 1.0, reserve: 1)
        await gate.enter(Self.who("ola", 0, background: true))
        await gate.enter(Self.who("ola", 0, background: true))
        // A third import has to wait for the window…
        let third = Task {
            await gate.enter(Self.who("ola", 0, background: true))
            return Date()
        }
        try? await Task.sleep(for: .milliseconds(50))
        // …but a person still gets the reserved one at once.
        let start = Date()
        await gate.enter(Self.who("owner", 10, background: false))
        #expect(Date().timeIntervalSince(start) < 0.1)
        #expect(await third.value.timeIntervalSince(start) > 0.5)
    }

    @Test func samePriorityTakesTurns() async {
        let gate = RateGate(limit: 1, per: 0.25, reserve: 0)
        await gate.enter(Self.who("x", 0, background: true)) // window full
        let log = Log()
        await Self.queue(gate, [
            ("a1", Self.who("a", 0, background: true)),
            ("a2", Self.who("a", 0, background: true)),
            ("a3", Self.who("a", 0, background: true)),
            ("b1", Self.who("b", 0, background: true)),
        ], log: log)
        let names = await log.names
        #expect(names == ["a1", "b1", "a2", "a3"])
    }
}
