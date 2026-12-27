@testable import MemusicServer
import Testing

@Suite struct AtOnceTests {
    actor Room {
        private(set) var most = 0, done = 0
        private var inside = 0
        func enter() { inside += 1; most = max(most, inside) }
        func leave() { inside -= 1; done += 1 }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [1, 2, 3]) func neverMoreAndNobodyIsForgotten(places: Int) async {
        let gate = AtOnce(places), room = Room()
        // Twice: a place that's been given back is there again.
        for round in 1 ... 2 {
            await withTaskGroup(of: Void.self) { group in
                for _ in 0 ..< 30 {
                    group.addTask {
                        await gate.enter()
                        await room.enter()
                        try? await Task.sleep(for: .milliseconds(3))
                        await room.leave()
                        await gate.leave()
                    }
                }
            }
            #expect(await room.done == 30 * round)
        }
        #expect(await room.most == places)
    }
}
