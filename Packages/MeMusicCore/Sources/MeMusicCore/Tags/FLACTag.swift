import Foundation

/// Writes one comment into a FLAC file, everything else left exactly as it was: the other comments, the pictures and, above
/// all, the sound. Any earlier value of the same comment goes.
///
/// The new file is written beside the old one and takes its place at the end, so a crash halfway leaves the old one.
public enum FLACTag {
    /// False: it isn't a FLAC file, or it couldn't be written. The file is as it was then.
    public static func set(_ key: String, to value: String, in url: URL) -> Bool {
        guard let old = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? old.close() }
        let temporary = url.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).flac")
        defer { try? FileManager.default.removeItem(at: temporary) }
        do {
            guard let (prefix, blocks) = try metadata(old) else { return false }
            guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else { return false }
            let new = try FileHandle(forWritingTo: temporary)
            defer { try? new.close() }

            var comments = blocks.first { $0.type == 4 }.map(\.body) ?? Data([0, 0, 0, 0, 0, 0, 0, 0])
            guard let edited = with(key, value, in: comments) else { return false }
            comments = edited
            guard comments.count < 1 << 24 else { return false }
            // STREAMINFO has to be first; padding isn't needed any more, and there's one comment block at most.
            var out = blocks.filter { $0.type != 4 && $0.type != 1 }
            guard out.first?.type == 0 else { return false }
            out.insert((4, comments), at: 1)

            try new.write(contentsOf: prefix)
            for (n, block) in out.enumerated() {
                let size = block.body.count
                try new.write(contentsOf: Data([block.type | (n == out.count - 1 ? 0x80 : 0), UInt8(size >> 16 & 0xff), UInt8(size >> 8 & 0xff), UInt8(size & 0xff)]))
                try new.write(contentsOf: block.body)
            }
            // `old` is at the first audio frame now.
            while let chunk = try old.read(upToCount: 1 << 20), !chunk.isEmpty { try new.write(contentsOf: chunk) }
            try new.synchronize()
            guard FLACReader.read(temporary)?.comments[key.uppercased()] == value else { return false }
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
            return true
        } catch {
            return false
        }
    }

    /// What comes before the metadata ("fLaC", after an ID3 tag some taggers put there), and the blocks. Leaves the file at the
    /// first audio frame.
    private static func metadata(_ file: FileHandle) throws -> (prefix: Data, blocks: [(type: UInt8, body: Data)])? {
        func read(_ count: Int) throws -> Data? {
            guard count > 0 else { return Data() }
            guard let data = try file.read(upToCount: count), data.count == count else { return nil }
            return Data(data)
        }
        guard var prefix = try read(4) else { return nil }
        if prefix.starts(with: Data("ID3".utf8)) {
            guard let rest = try read(6) else { return nil }
            let size = rest[2 ... 5].reduce(0) { $0 << 7 | Int($1 & 0x7f) }
            guard let tag = try read(size), let magic = try read(4) else { return nil }
            prefix += rest + tag + magic
        }
        guard prefix.suffix(4) == Data("fLaC".utf8) else { return nil }
        var blocks: [(type: UInt8, body: Data)] = []
        while true {
            guard let header = try read(4), blocks.count < 1024 else { return nil }
            guard let body = try read(Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])) else { return nil }
            blocks.append((header[0] & 0x7f, body))
            if header[0] & 0x80 != 0 { return (prefix, blocks) }
        }
    }

    /// A comment block (lengths little-endian) with `key` set to `value`. nil if it doesn't add up.
    private static func with(_ key: String, _ value: String, in block: Data) -> Data? {
        let bytes = [UInt8](block)
        var at = 0
        func number() -> Int? {
            guard at + 4 <= bytes.count else { return nil }
            defer { at += 4 }
            return Int(bytes[at]) | Int(bytes[at + 1]) << 8 | Int(bytes[at + 2]) << 16 | Int(bytes[at + 3]) << 24
        }
        func take(_ n: Int) -> ArraySlice<UInt8>? {
            guard n >= 0, at + n <= bytes.count else { return nil }
            defer { at += n }
            return bytes[at ..< at + n]
        }
        guard let vendorLength = number(), let vendor = take(vendorLength), let count = number() else { return nil }
        var entries: [ArraySlice<UInt8>] = []
        let name = Array((key.uppercased() + "=").utf8)
        for _ in 0 ..< count {
            guard let length = number(), let entry = take(length) else { return nil }
            if String(decoding: entry.prefix(name.count), as: UTF8.self).uppercased() != key.uppercased() + "=" { entries.append(entry) }
        }
        entries.append(ArraySlice(name + Array(value.utf8)))
        func little(_ n: Int) -> [UInt8] { [UInt8(n & 0xff), UInt8(n >> 8 & 0xff), UInt8(n >> 16 & 0xff), UInt8(n >> 24 & 0xff)] }
        var out = Data(little(vendor.count) + vendor + little(entries.count))
        for entry in entries { out += little(entry.count) + entry }
        return out
    }
}
