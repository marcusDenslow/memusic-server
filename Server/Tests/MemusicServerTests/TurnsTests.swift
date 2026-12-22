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

    /// A gate with one place, taken by `first`, and time standing still: `entries` queue up one by one, however slow the
    /// machine is. Then a window at a time goes by, each letting one of them in. Their names, in that order.
    static func order(after first: Requester, _ entries: [(String, Requester)]) async -> [String] {
        let clock = JoinTests.Clock(), log = Log()
        let gate = RateGate(limit: 1, per: 0.1, reserve: 0, clock: { Date(timeIntervalSince1970: clock.now) })
        await gate.enter(first)
        return await withTaskGroup(of: Void.self) { group in
            for (i, (name, who)) in entries.enumerated() {
                group.addTask {
                    await gate.enter(who)
                    await log.add(name)
                }
                while await gate.snapshot().waiting <= i { try? await Task.sleep(for: .milliseconds(2)) }
            }
            for i in entries.indices {
                clock.advance(1)
                while await log.names.count <= i { try? await Task.sleep(for: .milliseconds(2)) }
            }
            return await log.names
        }
    }

    @Test(.timeLimit(.minutes(1))) func peopleBeforeImportsThenPriority() async {
        let names = await Self.order(after: Self.who("x", 0, background: false), [
            ("ola import", Self.who("ola", 0, background: true)),
            ("owner import", Self.who("owner", 10, background: true)),
            ("ola search", Self.who("ola", 0, background: false)),
            ("owner search", Self.who("owner", 10, background: false)),
        ])
        #expect(names == ["owner search", "ola search", "owner import", "ola import"])
    }

    @Test(.timeLimit(.minutes(1))) func importsNeverTakeTheReservedSlots() async {
        let clock = JoinTests.Clock()
        let gate = RateGate(limit: 3, per: 0.1, reserve: 1, clock: { Date(timeIntervalSince1970: clock.now) })
        await gate.enter(Self.who("ola", 0, background: true))
        await gate.enter(Self.who("ola", 0, background: true))
        // A third import has to wait for the window…
        let third = Task { await gate.enter(Self.who("ola", 0, background: true)) }
        while await gate.snapshot().waiting < 1 { try? await Task.sleep(for: .milliseconds(2)) }
        // …but a person still gets the reserved one at once.
        await gate.enter(Self.who("owner", 10, background: false))
        #expect(await gate.snapshot() == (3, 1))
        clock.advance(1)
        await third.value
        #expect(await gate.snapshot() == (1, 0))
    }

    @Test(.timeLimit(.minutes(1))) func samePriorityTakesTurns() async {
        let names = await Self.order(after: Self.who("x", 0, background: true), [
            ("a1", Self.who("a", 0, background: true)),
            ("a2", Self.who("a", 0, background: true)),
            ("a3", Self.who("a", 0, background: true)),
            ("b1", Self.who("b", 0, background: true)),
        ])
        #expect(names == ["a1", "b1", "a2", "a3"])
    }
}
