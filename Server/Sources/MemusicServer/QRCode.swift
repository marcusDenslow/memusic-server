import Foundation

/// A QR code for a short text (a pairing link), byte mode, medium error correction, versions 1–20: enough for
/// several hundred characters. After Project Nayuki's reference encoder, cut down to what `memusic pair` needs. The
/// iPhone's camera opens a `memusic://pair…` link straight in the app.
///
/// The encoder it's adapted from:
///
/// Copyright © Project Nayuki. (MIT License)
/// https://www.nayuki.io/page/qr-code-generator-library
///
/// Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
/// documentation files (the "Software"), to deal in the Software without restriction, including without limitation the
/// rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
/// permit persons to whom the Software is furnished to do so, subject to the following conditions:
///
/// * The above copyright notice and this permission notice shall be included in all copies or substantial portions of
///   the Software.
///
/// * The Software is provided "as is", without warranty of any kind, express or implied, including but not limited to
///   the warranties of merchantability, fitness for a particular purpose and noninfringement. In no event shall the
///   authors or copyright holders be liable for any claim, damages or other liability, whether in an action of
///   contract, tort or otherwise, arising from, out of or in connection with the Software or the use or other dealings
///   in the Software.
public struct QRCode {
    /// Dark modules, row by row.
    public let modules: [[Bool]]
    public var size: Int { modules.count }

    // Per version 1…20, medium error correction (index 0 unused).
    private static let eccPerBlock = [-1, 10, 16, 26, 18, 24, 16, 18, 22, 22, 26, 30, 22, 22, 24, 24, 28, 28, 26, 26, 26]
    private static let blocks = [-1, 1, 1, 1, 2, 2, 4, 4, 4, 5, 5, 5, 8, 9, 9, 10, 10, 11, 13, 14, 16]
    /// Medium's two format bits.
    private static let eccFormat = 0

    public init?(_ text: String) {
        let data = Array(text.utf8)
        guard let version = (1 ... 20).first(where: { Self.fits(data.count, version: $0) }) else { return nil }
        var grid = Grid(version: version)
        grid.drawFunctionPatterns()
        grid.drawCodewords(Self.codewords(data, version: version))
        // The mask that leaves the fewest confusing patterns.
        var best: (mask: Int, penalty: Int)?
        for mask in 0 ..< 8 {
            var trial = grid
            trial.apply(mask: mask)
            trial.drawFormatBits(mask: mask, ecc: Self.eccFormat)
            let p = trial.penalty()
            if best == nil || p < best!.penalty { best = (mask, p) }
        }
        grid.apply(mask: best!.mask)
        grid.drawFormatBits(mask: best!.mask, ecc: Self.eccFormat)
        modules = grid.modules
    }

    // MARK: Data

    private static func rawModules(_ v: Int) -> Int {
        var result = (16 * v + 128) * v + 64
        if v >= 2 {
            let align = v / 7 + 2
            result -= (25 * align - 10) * align - 55
            if v >= 7 { result -= 36 }
        }
        return result
    }

    private static func dataCodewords(_ v: Int) -> Int { rawModules(v) / 8 - eccPerBlock[v] * blocks[v] }

    private static func countBits(_ v: Int) -> Int { v <= 9 ? 8 : 16 }

    private static func fits(_ bytes: Int, version v: Int) -> Bool {
        bytes < 1 << countBits(v) && 4 + countBits(v) + bytes * 8 <= dataCodewords(v) * 8
    }

    /// Mode, length, bytes, terminator and padding, split into blocks with Reed–Solomon codes, interleaved.
    private static func codewords(_ data: [UInt8], version v: Int) -> [UInt8] {
        var bits: [Bool] = []
        func append(_ value: Int, _ count: Int) { for i in (0 ..< count).reversed() { bits.append((value >> i) & 1 == 1) } }
        append(0b0100, 4) // byte mode
        append(data.count, countBits(v))
        for b in data { append(Int(b), 8) }
        let capacity = dataCodewords(v) * 8
        append(0, min(4, capacity - bits.count))
        append(0, (8 - bits.count % 8) % 8)
        var bytes = stride(from: 0, to: bits.count, by: 8).map { i in (0 ..< 8).reduce(UInt8(0)) { $0 << 1 | (bits[i + $1] ? 1 : 0) } }
        var pad: UInt8 = 0xEC
        while bytes.count < dataCodewords(v) {
            bytes.append(pad)
            pad = pad == 0xEC ? 0x11 : 0xEC
        }

        let count = blocks[v], eccLen = eccPerBlock[v], raw = rawModules(v) / 8
        let short = count - raw % count, shortLen = raw / count
        let divisor = reedSolomonDivisor(eccLen)
        var split: [[UInt8]] = []
        var k = 0
        for i in 0 ..< count {
            let length = shortLen - eccLen + (i < short ? 0 : 1)
            var block = Array(bytes[k ..< k + length])
            k += length
            let ecc = reedSolomon(block, divisor)
            if i < short { block.append(0) } // a gap, so all blocks line up; skipped below
            split.append(block + ecc)
        }
        var out: [UInt8] = []
        for i in 0 ..< split[0].count {
            for (j, block) in split.enumerated() where i != shortLen - eccLen || j >= short { out.append(block[i]) }
        }
        return out
    }

    private static func multiply(_ x: UInt8, _ y: UInt8) -> UInt8 {
        var z = 0
        for i in (0 ..< 8).reversed() {
            z = (z << 1) ^ ((z >> 7) * 0x11D)
            z ^= Int((y >> UInt8(i)) & 1) * Int(x)
        }
        return UInt8(z & 0xFF)
    }

    private static func reedSolomonDivisor(_ degree: Int) -> [UInt8] {
        var result = [UInt8](repeating: 0, count: degree)
        result[degree - 1] = 1
        var root: UInt8 = 1
        for _ in 0 ..< degree {
            for j in 0 ..< degree {
                result[j] = multiply(result[j], root)
                if j + 1 < degree { result[j] ^= result[j + 1] }
            }
            root = multiply(root, 0x02)
        }
        return result
    }

    private static func reedSolomon(_ data: [UInt8], _ divisor: [UInt8]) -> [UInt8] {
        var result = [UInt8](repeating: 0, count: divisor.count)
        for b in data {
            let factor = b ^ result.removeFirst()
            result.append(0)
            for i in result.indices { result[i] ^= multiply(divisor[i], factor) }
        }
        return result
    }

    // MARK: Drawing

    private struct Grid {
        let version: Int
        let size: Int
        var modules: [[Bool]]
        var function: [[Bool]]

        init(version: Int) {
            self.version = version
            size = version * 4 + 17
            modules = Array(repeating: Array(repeating: false, count: size), count: size)
            function = modules
        }

        mutating func set(_ x: Int, _ y: Int, _ dark: Bool) {
            modules[y][x] = dark
            function[y][x] = true
        }

        mutating func drawFunctionPatterns() {
            for i in 0 ..< size {
                set(6, i, i % 2 == 0)
                set(i, 6, i % 2 == 0)
            }
            finder(3, 3)
            finder(size - 4, 3)
            finder(3, size - 4)
            let positions = alignmentPositions()
            let n = positions.count
            for i in 0 ..< n {
                for j in 0 ..< n where !(i == 0 && j == 0) && !(i == 0 && j == n - 1) && !(i == n - 1 && j == 0) {
                    for dy in -2 ... 2 {
                        for dx in -2 ... 2 { set(positions[i] + dx, positions[j] + dy, max(abs(dx), abs(dy)) != 1) }
                    }
                }
            }
            drawFormatBits(mask: 0, ecc: 0) // reserves the area; drawn for real once the mask is chosen
            if version >= 7 {
                var rem = version
                for _ in 0 ..< 12 { rem = (rem << 1) ^ ((rem >> 11) * 0x1F25) }
                let bits = version << 12 | rem
                for i in 0 ..< 18 {
                    let dark = (bits >> i) & 1 == 1
                    let a = size - 11 + i % 3, b = i / 3
                    set(a, b, dark)
                    set(b, a, dark)
                }
            }
        }

        private mutating func finder(_ x: Int, _ y: Int) {
            for dy in -4 ... 4 {
                for dx in -4 ... 4 {
                    let xx = x + dx, yy = y + dy
                    guard (0 ..< size).contains(xx), (0 ..< size).contains(yy) else { continue }
                    let distance = max(abs(dx), abs(dy))
                    set(xx, yy, distance != 2 && distance != 4)
                }
            }
        }

        private func alignmentPositions() -> [Int] {
            guard version > 1 else { return [] }
            let n = version / 7 + 2
            let step = (version * 8 + n * 3 + 5) / (n * 2 - 2) * 2
            var result = [Int](repeating: 6, count: n)
            var pos = size - 7
            for i in stride(from: n - 1, through: 1, by: -1) {
                result[i] = pos
                pos -= step
            }
            return result
        }

        mutating func drawFormatBits(mask: Int, ecc: Int) {
            let data = ecc << 3 | mask
            var rem = data
            for _ in 0 ..< 10 { rem = (rem << 1) ^ ((rem >> 9) * 0x537) }
            let bits = (data << 10 | rem) ^ 0x5412
            func bit(_ i: Int) -> Bool { (bits >> i) & 1 == 1 }
            for i in 0 ... 5 { set(8, i, bit(i)) }
            set(8, 7, bit(6))
            set(8, 8, bit(7))
            set(7, 8, bit(8))
            for i in 9 ..< 15 { set(14 - i, 8, bit(i)) }
            for i in 0 ..< 8 { set(size - 1 - i, 8, bit(i)) }
            for i in 8 ..< 15 { set(8, size - 15 + i, bit(i)) }
            set(8, size - 8, true)
        }

        mutating func drawCodewords(_ data: [UInt8]) {
            var i = 0
            var right = size - 1
            while right >= 1 {
                if right == 6 { right = 5 }
                for vert in 0 ..< size {
                    for j in 0 ..< 2 {
                        let x = right - j
                        let upward = (right + 1) & 2 == 0
                        let y = upward ? size - 1 - vert : vert
                        if !function[y][x], i < data.count * 8 {
                            modules[y][x] = (data[i >> 3] >> (7 - UInt8(i & 7))) & 1 == 1
                            i += 1
                        }
                    }
                }
                right -= 2
            }
        }

        mutating func apply(mask: Int) {
            for y in 0 ..< size {
                for x in 0 ..< size where !function[y][x] {
                    let invert: Bool = switch mask {
                    case 0: (x + y) % 2 == 0
                    case 1: y % 2 == 0
                    case 2: x % 3 == 0
                    case 3: (x + y) % 3 == 0
                    case 4: (x / 3 + y / 2) % 2 == 0
                    case 5: x * y % 2 + x * y % 3 == 0
                    case 6: (x * y % 2 + x * y % 3) % 2 == 0
                    default: ((x + y) % 2 + x * y % 3) % 2 == 0
                    }
                    if invert { modules[y][x].toggle() }
                }
            }
        }

        /// Long runs of one colour, 2×2 blocks and an uneven balance of dark and light, as the standard scores them
        /// (the finder-lookalike rule is left out: any mask still reads).
        func penalty() -> Int {
            var result = 0
            for line in 0 ..< size {
                for horizontal in [true, false] {
                    var run = 1
                    for i in 1 ..< size {
                        let a = horizontal ? modules[line][i] : modules[i][line]
                        let b = horizontal ? modules[line][i - 1] : modules[i - 1][line]
                        if a == b {
                            run += 1
                            if run == 5 { result += 3 } else if run > 5 { result += 1 }
                        } else {
                            run = 1
                        }
                    }
                }
            }
            for y in 0 ..< size - 1 {
                for x in 0 ..< size - 1 {
                    let c = modules[y][x]
                    if c == modules[y][x + 1], c == modules[y + 1][x], c == modules[y + 1][x + 1] { result += 3 }
                }
            }
            let dark = modules.reduce(0) { $0 + $1.filter { $0 }.count }
            let total = size * size
            let k = (abs(dark * 20 - total * 10) + total - 1) / total - 1
            return result + k * 10
        }
    }

    // MARK: Showing it

    /// For a terminal: two rows of modules per line, black on white whatever the terminal's colours, with a quiet zone.
    public func terminal(quiet: Int = 2) -> String {
        let n = size + quiet * 2
        func dark(_ x: Int, _ y: Int) -> Bool {
            let mx = x - quiet, my = y - quiet
            guard (0 ..< size).contains(mx), (0 ..< size).contains(my) else { return false }
            return modules[my][mx]
        }
        var out = ""
        for y in stride(from: 0, to: n, by: 2) {
            out += "\u{1B}[30;107m"
            for x in 0 ..< n {
                switch (dark(x, y), dark(x, y + 1)) {
                case (false, false): out += " "
                case (true, false): out += "▀"
                case (false, true): out += "▄"
                case (true, true): out += "█"
                }
            }
            out += "\u{1B}[0m\n"
        }
        return out
    }
}
