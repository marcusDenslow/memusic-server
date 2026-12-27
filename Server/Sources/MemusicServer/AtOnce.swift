/// Only so many at once; the rest wait, first come first served. (`RateGate` is the one for so many per minute.)
actor AtOnce {
    private var free: Int
    private var line: [CheckedContinuation<Void, Never>] = []

    init(_ places: Int) { free = places }

    func enter() async {
        if free > 0 { free -= 1 } else { await withCheckedContinuation { line.append($0) } }
    }

    /// Straight to whoever is next, or free again.
    func leave() {
        if line.isEmpty { free += 1 } else { line.removeFirst().resume() }
    }
}
