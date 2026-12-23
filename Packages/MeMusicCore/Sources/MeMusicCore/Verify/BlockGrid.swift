import Foundation

/// Finds the block grid a lossy encoder leaves behind, for the fakes that have no cliff (MP3 V0 and 320, AAC 256, Ogg).
///
/// MP3, AAC and Vorbis cut sound into blocks of a fixed length, turn each into frequency lines, and round the lines,
/// many of them to exactly zero. The rounded blocks are still there after converting to FLAC. Doing the encoder's own
/// transform again, starting at the very sample its blocks started at, brings the zeros back; one sample off, they're
/// gone. So: do the transform at every possible start (576 for MP3, 1024 for the others) and see whether a single one
/// has far more near-zero lines than its neighbours. A real recording has no such start, whatever it sounds like, and
/// every file is only ever compared with itself.
///
/// Measured 2026-12-23 with the prototype this is written from: fakes from 48 songs score 13 to 700 and nearly all over
/// 30; real recordings 3 to 9 (see `threshold`). Opus isn't covered (it works at 48 kHz, so its grid is gone once it's a 44.1 kHz file;
/// its cliff at 20 kHz gives most away), nor is anything resampled after the encoder.
public enum BlockGrid {
    public enum Codec: String, Sendable { case mp3 = "MP3", aac = "AAC", vorbis = "Ogg" }

    public struct Match: Sendable, Equatable {
        public var codec: Codec
        /// How far the best start stands out from all others, in (robust) standard deviations.
        public var score: Float
        /// That for every start, the best of each 64th of them, for drawing: one bar far above the rest.
        public var starts: [Float]
    }

    /// Lossy files are 44.1 or 48 kHz; a grid at a higher rate would be gone.
    static let highestRate = 48000.0
    /// Songs built on a lossy sample score up to about 13 without being fakes.
    public static let threshold: Float = 15
    /// Ten seconds at 44.1 kHz: less says too little.
    static let shortest = 441_000
    /// Blocks looked at, spread over the livelier parts of the song.
    static let usualBlocks = 24
    /// The lines looked at: below, one line's rounding is small against the music; above, encoders drop everything.
    static let lines = 2500.0 ... 15500.0

    /// The grid in `channels` (one or two, full scale ±1), or nil when there is none.
    public static func find(_ channels: [[Float]]) -> Match? {
        guard let first = channels.first, first.count >= shortest else { return nil }
        return best(channels).flatMap { $0.score >= threshold ? $0 : nil }
    }

    /// The best start found, however little it stands out.
    static func best(_ channels: [[Float]], blocks: Int = usualBlocks) -> Match? {
        guard let left = channels.first, let right = channels.last, left.count == right.count else { return nil }
        // Encoders round either left and right or their sum and difference, whichever is smaller.
        var pairs = [[left, right]]
        if channels.count > 1 {
            let half = Float(0.5).squareRoot()
            pairs.append([zip(left, right).map { ($0 + $1) * half }, zip(left, right).map { ($0 - $1) * half }])
        }
        var found: Match?
        func offer(_ codec: Codec, _ starts: [Float]) {
            guard let score = starts.max(), score > found?.score ?? -.infinity else { return }
            let share = starts.count / 64 // 576, 1024 and 128 all divide by it
            found = Match(codec: codec, score: score, starts: (0 ..< 64).map { max(0, starts[$0 * share ..< ($0 + 1) * share].max() ?? 0) })
        }
        let mp3 = MP3Blocks(), mdct = MDCTBlocks()
        for pair in pairs {
            let hybrid = pair.flatMap { curves($0, blocks, hop: MP3Blocks.hop, length: MP3Blocks.length, mp3.levels) }
            if let mean = mean(hybrid.map { $0[0] }) { offer(.mp3, standout(mean)) }
            let long = pair.flatMap { curves($0, blocks, hop: MDCTBlocks.hop, length: MDCTBlocks.length, mdct.levels) }
            for window in 0 ..< 2 {
                if let mean = mean(long.map { $0[window] }) { offer(.aac, standout(mean)) }
            }
            // Vorbis moves its grid by multiples of 128 whenever it uses short blocks, so each block votes for its best
            // start of the eight that are the same but for that.
            let votes = long.map { curve -> [Float] in
                let z = standout(curve[2])
                return (0 ..< 128).map { i in stride(from: i, to: z.count, by: 128).map { z[$0] }.max() ?? 0 }
            }
            if let mean = mean(votes) { offer(.vorbis, spread(mean)) }
        }
        return found
    }

    /// For the livelier blocks of `x`: the mean level of the lines at every start, once per window.
    private static func curves(_ x: [Float], _ blocks: Int, hop: Int, length: Int,
                               _ levels: (UnsafePointer<Float>) -> [[Float]]) -> [[[Float]]] {
        let need = hop + length, count = (x.count - need) / hop
        guard count > 0 else { return [] }
        return x.withUnsafeBufferPointer { x -> [[[Float]]] in
            let lively = (0 ..< count).map { block -> Float in
                var sum: Float = 0
                for i in block * hop ..< block * hop + need - 2 { sum += abs(x[i + 2] - 2 * x[i + 1] + x[i]) }
                return sum
            }
            let order = (0 ..< count).filter { lively[$0] > 0 }.sorted { lively[$0] > lively[$1] }
            guard !order.isEmpty else { return [] }
            let top = Array(order.prefix(max(1, order.count * 3 / 5))), n = min(blocks, top.count)
            return (0 ..< n).map { top[n == 1 ? 0 : $0 * (top.count - 1) / (n - 1)] }.map { levels(x.baseAddress! + $0 * hop) }
        }
    }

    private static func mean(_ rows: [[Float]]) -> [Float]? {
        guard let first = rows.first else { return nil }
        var sum = [Float](repeating: 0, count: first.count)
        for row in rows { for i in row.indices { sum[i] += row[i] } }
        return sum.map { $0 / Float(rows.count) }
    }

    /// How far each start dips below the ones around it (the level drifts slowly from start to start by itself).
    private static func standout(_ curve: [Float]) -> [Float] {
        let n = curve.count, reach = 12
        return spread(curve.indices.map { i in
            let around = (i - reach ... i + reach).map { curve[($0 + n) % n] }.sorted()
            return around[reach] - curve[i]
        })
    }

    /// In standard deviations from the median, both measured so that one outlier doesn't count.
    private static func spread(_ values: [Float]) -> [Float] {
        let middle = median(values), deviation = 1.4826 * median(values.map { abs($0 - middle) }) + 1e-9
        return values.map { ($0 - middle) / deviation }
    }

    private static func median(_ values: [Float]) -> Float {
        let sorted = values.sorted(), n = sorted.count
        return n == 0 ? 0 : n % 2 == 1 ? sorted[n / 2] : (sorted[n / 2 - 1] + sorted[n / 2]) / 2
    }

    /// Adds log2(level² + a little) to `sums`. The little is about what 16-bit rounding leaves of a zero. The logarithm
    /// is read off the float's exponent, straight between powers of two: close enough, and it runs eight at a time.
    @inline(__always) static func add(_ level: Float, to sum: inout Float) {
        sum += Float(Int32(bitPattern: (level * level + 0.1).bitPattern))
    }

    /// 16-bit steps, the scale the rounding is in.
    static let scale: Float = 32768
}

/// AAC's and Vorbis's transform: an MDCT of 2048 samples to 1024 lines, at 1024 starts, for three windows at once.
///
/// A window that's a sum of a few sines makes each line a sum of a few neighbouring bins of a plain Fourier transform,
/// and those slide from one start to the next with one multiplication each. That's some hundred times less work than a
/// transform per start.
struct MDCTBlocks {
    static let hop = 1024, length = 2048
    /// sin((2m+1)π(n+½)/2048) for m = 0…5, fitted to AAC's sine and Kaiser–Bessel (α = 4) windows and Vorbis's.
    static let windows: [[Float]] = [
        [1],
        [0.9885486, -0.1062346, -0.1068026, -0.0082994, 0.0030566, -0.0008184],
        [0.9929911, -0.0823311, -0.0837627, -0.0115336, -0.0050208, -0.0030633],
    ]

    private let low: Int, count: Int // of the lines
    private let bins: Int, reach = 6 // bin `b` here is `low - reach + b` of the transform
    private let turn: (re: [Float], im: [Float]), entry: (re: [Float], im: [Float])
    private let cosines: [Float], sines: [Float]

    init() {
        let n = Self.hop
        low = Int(Double(n) * BlockGrid.lines.lowerBound / 22050)
        count = Int(Double(n) * BlockGrid.lines.upperBound / 22050) - low
        bins = count + 2 * reach
        let range = 0 ..< bins, first = low - reach
        func wave(_ f: (Double) -> Double, _ step: Double) -> [Float] {
            range.map { Float(f(-Double.pi * Double(first + $0) * step / Double(n))) }
        }
        turn = (wave(cos, 1), wave(sin, 1))
        entry = (wave(cos, 0.5), wave(sin, 0.5))
        cosines = (0 ..< 4 * n).map { Float(cos(Double.pi * Double($0) / Double(2 * n))) }
        sines = (0 ..< 4 * n).map { Float(sin(Double.pi * Double($0) / Double(2 * n))) }
    }

    /// The mean level of the lines for blocks starting at `x`, `x + 1`, … `x + 1023`, per window.
    func levels(_ x: UnsafePointer<Float>) -> [[Float]] {
        let n = Self.hop, first = low - reach, bins = bins, count = count
        var re = [Float](repeating: 0, count: bins), im = re
        let gain = BlockGrid.scale * Float(0.5 * (2 / Double(n)).squareRoot())
        var out = Self.windows.map { _ in [Float](repeating: 0, count: n) }
        // Σ x[i]·e^(iπ(i+½)p/1024), the slow way once.
        cosines.withUnsafeBufferPointer { cosines in
            sines.withUnsafeBufferPointer { sines in
                for b in 0 ..< bins {
                    let step = 2 * (first + b)
                    var angle = first + b, r: Float = 0, i: Float = 0
                    for s in 0 ..< 2 * n {
                        let at = angle & (4 * n - 1)
                        r += x[s] * cosines[at]
                        i += x[s] * sines[at]
                        angle += step
                    }
                    re[b] = r
                    im[b] = i
                }
            }
        }
        // Line k is Im(e^(iπ(k/2+¼)) · Σ window[m]·(bin[k+m+1] − bin[k−m])): by k mod 4, ±re ± im over √2.
        let half = Float(0.5).squareRoot() * gain
        let signs = (0 ..< count).map { k -> (Float, Float) in
            switch (low + k) & 3 { case 0: (half, half); case 1: (half, -half); case 2: (-half, -half); default: (-half, half) }
        }
        let onRe = signs.map(\.0), onIm = signs.map(\.1)
        var line = [Float](repeating: 0, count: bins)
        re.withUnsafeMutableBufferPointer { re in im.withUnsafeMutableBufferPointer { im in
        line.withUnsafeMutableBufferPointer { line in onRe.withUnsafeBufferPointer { onRe in onIm.withUnsafeBufferPointer { onIm in
        turn.re.withUnsafeBufferPointer { tr in turn.im.withUnsafeBufferPointer { ti in
        entry.re.withUnsafeBufferPointer { er in entry.im.withUnsafeBufferPointer { ei in
            for start in 0 ..< n {
                for (w, window) in Self.windows.enumerated() {
                    for k in 0 ..< count { line[k] = 0 }
                    for (m, a) in window.enumerated() {
                        let up = reach + m + 1, down = reach - m
                        for k in 0 ..< count {
                            line[k] += a * ((re[k + up] - re[k + down]) * onRe[k] + (im[k + up] - im[k + down]) * onIm[k])
                        }
                    }
                    var sum: Float = 0
                    for k in 0 ..< count { BlockGrid.add(line[k], to: &sum) }
                    out[w][start] = sum / Float(count) / Float(1 << 23)
                }
                let change = x[start + 2 * n] - x[start]
                for b in 0 ..< bins {
                    let r = re[b] * tr[b] - im[b] * ti[b] + change * er[b]
                    im[b] = re[b] * ti[b] + im[b] * tr[b] + change * ei[b]
                    re[b] = r
                }
            }
        }}}}}}}}}
        return out
    }
}

/// MP3's transform: 32 bands from a 512-tap filter, each through an MDCT of 36 samples to 18 lines, then the butterflies
/// that undo the bands' overlap. For 576 starts.
struct MP3Blocks {
    static let hop = 576, length = 512 + 35 * 32
    private static let slots = 36

    private let low: Int, high: Int // bands
    private let filter: [Float], bands: [Float], mdct: [Float]
    private let cs: [Float], ca: [Float]

    init() {
        // Whole bands of 689 Hz, and one more on either side for the butterflies.
        low = Int(BlockGrid.lines.lowerBound / (22050 / 32))
        high = Int(BlockGrid.lines.upperBound / (22050 / 32))
        // The second half mirrors the first, with every sign turned but those at multiples of 64.
        var full = [Double](repeating: 0, count: 512)
        for (i, v) in Self.window.enumerated() {
            full[i] = Double(v)
            if i > 0 { full[512 - i] = i & 63 == 0 ? Double(v) : -Double(v) }
        }
        let energy = (full.reduce(0) { $0 + $1 * $1 } / 2).squareRoot()
        filter = full.map { Float($0 / energy) }
        let range = low - 1 ... high + 1
        bands = (0 ..< 64).flatMap { r in range.map { Float(cos(Double((2 * $0 + 1) * (r - 16)) * .pi / 64)) } }
        mdct = (0 ..< 18).flatMap { i in (0 ..< Self.slots).map { m in
            Float(sin(.pi / 36 * (Double(m) + 0.5)) * cos(.pi / 72 * Double((2 * m + 19) * (2 * i + 1))) / 3)
        } }
        let c = [-0.6, -0.535, -0.33, -0.185, -0.095, -0.041, -0.0142, -0.0037]
        cs = c.map { Float(1 / (1 + $0 * $0).squareRoot()) }
        ca = c.map { Float($0 / (1 + $0 * $0).squareRoot()) }
    }

    /// The mean level of the lines for blocks starting at `x`, `x + 1`, … `x + 575`.
    func levels(_ x: UnsafePointer<Float>) -> [[Float]] {
        let hop = Self.hop, slots = Self.slots, count = high - low + 3, times = hop + (slots - 1) * 32
        // Every band at every sample.
        var band = [Float](repeating: 0, count: count * times), folded = [Float](repeating: 0, count: 64)
        var now = [Float](repeating: 0, count: count)
        band.withUnsafeMutableBufferPointer { band in folded.withUnsafeMutableBufferPointer { folded in
        now.withUnsafeMutableBufferPointer { now in
        filter.withUnsafeBufferPointer { filter in bands.withUnsafeBufferPointer { bands in
            for t in 0 ..< times {
                let newest = t + 511
                for r in 0 ..< 64 { folded[r] = 0 }
                for block in stride(from: 0, to: 512, by: 64) {
                    for r in 0 ..< 64 { folded[r] += filter[block + r] * x[newest - block - r] }
                }
                for k in 0 ..< count { now[k] = 0 }
                for r in 0 ..< 64 {
                    let v = folded[r]
                    for k in 0 ..< count { now[k] += v * bands[r * count + k] }
                }
                for k in 0 ..< count { band[k * times + t] = now[k] * BlockGrid.scale }
            }
        }}}}}
        // Lines, all starts of one line next to each other.
        var line = [Float](repeating: 0, count: count * 18 * hop), out = [Float](repeating: 0, count: hop)
        line.withUnsafeMutableBufferPointer { line in band.withUnsafeBufferPointer { band in out.withUnsafeMutableBufferPointer { out in
            for k in 0 ..< count {
                let odd = (low - 1 + k) & 1 == 1
                for i in 0 ..< 18 {
                    let to = (k * 18 + i) * hop
                    for m in 0 ..< slots {
                        let a = odd && m & 1 == 1 ? -mdct[i * slots + m] : mdct[i * slots + m], from = k * times + 32 * m
                        for s in 0 ..< hop { line[to + s] += a * band[from + s] }
                    }
                }
            }
            for k in 0 ..< count - 1 {
                for i in 0 ..< 8 {
                    let up = (k * 18 + 17 - i) * hop, down = ((k + 1) * 18 + i) * hop, cs = cs[i], ca = ca[i]
                    for s in 0 ..< hop {
                        let u = line[up + s], d = line[down + s]
                        line[up + s] = u * cs + d * ca
                        line[down + s] = d * cs - u * ca
                    }
                }
            }
            for l in 18 ..< (count - 1) * 18 {
                for s in 0 ..< hop { BlockGrid.add(line[l * hop + s], to: &out[s]) }
            }
        }}}
        let lines = Float((count - 2) * 18) * Float(1 << 23)
        return [out.map { $0 / lines }]
    }

    /// The first half of the filter every MP3 encoder and decoder uses (ISO/IEC 11172-3, table B.3), times 65536.
    private static let window: [Int32] = [
        0, -1, -1, -1, -1, -1, -1, -2, -2, -2, -2, -3, -3, -4, -4, -5, -5, -6, -7, -7, -8, -9, -10, -11, -13,
        -14, -16, -17, -19, -21, -24, -26, -29, -31, -35, -38, -41, -45, -49, -53, -58, -63, -68, -73, -79, -85,
        -91, -97, -104, -111, -117, -125, -132, -139, -147, -154, -161, -169, -176, -183, -190, -196, -202,
        -208, 213, 218, 222, 225, 227, 228, 228, 227, 224, 221, 215, 208, 200, 189, 177, 163, 146, 127, 106, 83,
        57, 29, -2, -36, -72, -111, -153, -197, -244, -294, -347, -401, -459, -519, -581, -645, -711, -779,
        -848, -919, -991, -1064, -1137, -1210, -1283, -1356, -1428, -1498, -1567, -1634, -1698, -1759, -1817,
        -1870, -1919, -1962, -2001, -2032, -2057, -2075, -2085, -2087, -2080, -2063, 2037, 2000, 1952, 1893,
        1822, 1739, 1644, 1535, 1414, 1280, 1131, 970, 794, 605, 402, 185, -45, -288, -545, -814, -1095, -1388,
        -1692, -2006, -2330, -2663, -3004, -3351, -3705, -4063, -4425, -4788, -5153, -5517, -5879, -6237, -6589,
        -6935, -7271, -7597, -7910, -8209, -8491, -8755, -8998, -9219, -9416, -9585, -9727, -9838, -9916, -9959,
        -9966, -9935, -9863, -9750, -9592, -9389, -9139, -8840, -8492, -8092, -7640, -7134, 6574, 5959, 5288,
        4561, 3776, 2935, 2037, 1082, 70, -998, -2122, -3300, -4533, -5818, -7154, -8540, -9975, -11455, -12980,
        -14548, -16155, -17799, -19478, -21189, -22929, -24694, -26482, -28289, -30112, -31947, -33791, -35640,
        -37489, -39336, -41176, -43006, -44821, -46617, -48390, -50137, -51853, -53534, -55178, -56778, -58333,
        -59838, -61289, -62684, -64019, -65290, -66494, -67629, -68692, -69679, -70590, -71420, -72169, -72835,
        -73415, -73908, -74313, -74630, -74856, -74992, 75038,
    ]
}
