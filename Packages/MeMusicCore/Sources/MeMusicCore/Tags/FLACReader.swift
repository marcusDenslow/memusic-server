import Foundation

/// Reads FLAC metadata blocks directly. AVFoundation decodes FLAC fine but surfaces its Vorbis-comment tags and
/// embedded pictures unreliably, and this also gives the exact bit depth and length from STREAMINFO.
///
/// Layout: "fLaC", then blocks of [1 bit last-flag | 7 bit type][24 bit length][payload].
/// Types used: 0 STREAMINFO, 4 VORBIS_COMMENT (little-endian!), 6 PICTURE (big-endian).
public enum FLACReader {
    public struct Info: Sendable {
        public var sampleRate: Double = 0
        public var bitDepth = 0
        /// Samples per block. Apple's decoder refuses blocks under 192 (ffmpeg's FLAC from MP3 input uses 47).
        public var minBlockSize = 0
        public var maxBlockSize = 0
        public var totalSamples: UInt64 = 0
        public var comments: [String: String] = [:]
        public var hasPicture = false
        public var picture: Data?

        public var duration: TimeInterval { sampleRate > 0 ? Double(totalSamples) / sampleRate : 0 }
    }

    /// Only STREAMINFO and comments are read unless `picture` is asked for; picture blocks can be megabytes, so
    /// they're skipped with a seek.
    public static func read(_ url: URL, picture wantPicture: Bool = false) -> Info? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }

        var magic = read(file, 4)
        // Some taggers put an ID3v2 tag in front of the FLAC stream. Its size is "synchsafe": 7 bits per byte.
        if magic?.starts(with: [0x49, 0x44, 0x33]) == true, let rest = read(file, 6) {
            let size = rest[2...5].reduce(0) { $0 << 7 | Int($1 & 0x7f) }
            try? file.seek(toOffset: UInt64(10 + size))
            magic = read(file, 4)
        }
        guard magic == Array("fLaC".utf8) else { return nil }

        var info = Info()
        var pictureType: UInt32?
        var isLast = false
        while !isLast {
            guard let header = read(file, 4) else { break }
            isLast = header[0] & 0x80 != 0
            let type = header[0] & 0x7f
            let length = Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])

            switch type {
            case 0:
                guard let block = read(file, length) else { return info }
                streamInfo(block, into: &info)
            case 4:
                guard let block = read(file, length) else { return info }
                info.comments = vorbisComments(block)
            case 6:
                info.hasPicture = true
                // Keep the first picture, but let a front cover (type 3) replace anything else.
                if wantPicture, pictureType != 3, let block = read(file, length), let pic = parsePicture(block) {
                    if pictureType == nil || pic.type == 3 {
                        info.picture = pic.data
                        pictureType = pic.type
                    }
                } else {
                    skip(file, length)
                }
            default:
                skip(file, length)
            }
        }
        return info
    }

    // MARK: Blocks

    private static func streamInfo(_ b: [UInt8], into info: inout Info) {
        guard b.count >= 18 else { return }
        info.minBlockSize = Int(b[0]) << 8 | Int(b[1])
        info.maxBlockSize = Int(b[2]) << 8 | Int(b[3])
        // Bytes 10–17: sample rate (20 bits) | channels−1 (3) | bits per sample−1 (5) | total samples (36)
        let rate = Int(b[10]) << 12 | Int(b[11]) << 4 | Int(b[12]) >> 4
        let bits = (Int(b[12] & 0x01) << 4 | Int(b[13]) >> 4) + 1
        let total = UInt64(b[13] & 0x0f) << 32 | UInt64(b[14]) << 24 | UInt64(b[15]) << 16 | UInt64(b[16]) << 8 | UInt64(b[17])
        info.sampleRate = Double(rate)
        info.bitDepth = bits
        info.totalSamples = total
    }

    private static func vorbisComments(_ b: [UInt8]) -> [String: String] {
        var r = ByteReader(b)
        guard let vendorLength = r.u32le(), r.skip(Int(vendorLength)), let count = r.u32le() else { return [:] }
        var out: [String: String] = [:]
        for _ in 0 ..< min(count, 512) {
            guard let n = r.u32le(), let bytes = r.take(Int(n)) else { break }
            let entry = String(decoding: bytes, as: UTF8.self)
            guard let eq = entry.firstIndex(of: "=") else { continue }
            let key = entry[..<eq].uppercased()
            // Repeated keys (several ARTIST=) keep the first; that's what most players show.
            if out[key] == nil { out[key] = String(entry[entry.index(after: eq)...]) }
        }
        return out
    }

    private static func parsePicture(_ b: [UInt8]) -> (type: UInt32, data: Data)? {
        var r = ByteReader(b)
        guard let type = r.u32be(),
              let mimeLength = r.u32be(), r.skip(Int(mimeLength)),
              let descLength = r.u32be(), r.skip(Int(descLength)),
              r.skip(16), // width, height, depth, colours
              let dataLength = r.u32be(), let data = r.take(Int(dataLength))
        else { return nil }
        return (type, Data(data))
    }

    // MARK: IO

    private static func read(_ file: FileHandle, _ count: Int) -> [UInt8]? {
        guard let data = try? file.read(upToCount: count), data.count == count else { return nil }
        return [UInt8](data)
    }

    private static func skip(_ file: FileHandle, _ count: Int) {
        guard let offset = try? file.offset() else { return }
        try? file.seek(toOffset: offset + UInt64(count))
    }
}

/// A bounds-checked cursor: every read returns nil instead of trapping on a truncated or lying length field.
private struct ByteReader {
    let bytes: [UInt8]
    var pos = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    mutating func take(_ n: Int) -> ArraySlice<UInt8>? {
        guard n >= 0, pos + n <= bytes.count else { return nil }
        defer { pos += n }
        return bytes[pos ..< pos + n]
    }

    mutating func skip(_ n: Int) -> Bool { take(n) != nil }

    mutating func u32le() -> UInt32? {
        take(4).map { $0.reversed().reduce(0) { $0 << 8 | UInt32($1) } }
    }

    mutating func u32be() -> UInt32? {
        take(4).map { $0.reduce(0) { $0 << 8 | UInt32($1) } }
    }
}
