import Foundation
@testable import MemusicServer
import MeMusicCore
import Testing
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(CoreImage)
import CoreImage
#endif

@Suite struct HashTests {
    static func hex(_ s: String) -> String {
        var sha = SHA256Hasher()
        sha.update(Array(s.utf8))
        return sha.finish()
    }

    @Test func knownVectors() {
        #expect(Self.hex("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(Self.hex("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(Self.hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")
            == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
    }

    /// Fed in odd-sized pieces, as a body arrives, it matches the one-go hash (and CryptoKit's, where there is one).
    @Test func inPieces() {
        var rng = SystemRandomNumberGenerator()
        let bytes = (0 ..< 200_003).map { _ in UInt8.random(in: 0 ... 255, using: &rng) }
        var whole = SHA256Hasher()
        whole.update(bytes)
        var pieces = SHA256Hasher()
        var i = 0
        for size in [1, 63, 64, 65, 4096, 17].cycled(until: bytes.count) {
            let end = min(i + size, bytes.count)
            pieces.update(bytes[i ..< end])
            i = end
            if i == bytes.count { break }
        }
        let a = whole.finish(), b = pieces.finish()
        #expect(a == b)
        #if canImport(CryptoKit)
        #expect(a == CryptoKit.SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined())
        #endif
    }

    @Test func blobNames() {
        #expect(BackupHashes.valid(String(repeating: "a", count: 64)))
        #expect(!BackupHashes.valid("../../etc/passwd"))
        #expect(!BackupHashes.valid(String(repeating: "A", count: 64)))
        #expect(Backups.validID("3F2A-77"))
        #expect(!Backups.validID("../x"))
    }
}

@Suite struct QRTests {
    #if canImport(CoreImage)
    /// Drawn, then read back by Core Image's own QR reader.
    @Test(arguments: ["memusic://pair?url=http://100.64.0.1:8484&url=http://192.168.68.100:8484&code=123456",
                      "https://music.example.org/invite#abcdefghijkmnopqrstuvwx", "hi"])
    func readsBack(_ text: String) throws {
        let qr = try #require(QRCode(text))
        let scale = 8, quiet = 4, side = (qr.size + quiet * 2) * scale
        var pixels = [UInt8](repeating: 255, count: side * side)
        for y in 0 ..< qr.size {
            for x in 0 ..< qr.size where qr.modules[y][x] {
                for dy in 0 ..< scale {
                    for dx in 0 ..< scale { pixels[((y + quiet) * scale + dy) * side + (x + quiet) * scale + dx] = 0 }
                }
            }
        }
        let image = CIImage(bitmapData: Data(pixels), bytesPerRow: side, size: CGSize(width: side, height: side),
                            format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())
        let detector = try #require(CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: nil))
        let found = detector.features(in: image).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
        #expect(found == [text])
    }
    #endif

    @Test func tooLong() {
        #expect(QRCode(String(repeating: "x", count: 2000)) == nil)
    }
}

private extension Array {
    /// The elements over and over, enough of them to add up past `total` (as piece sizes).
    func cycled(until total: Int) -> [Element] where Element == Int {
        var out: [Int] = [], sum = 0
        while sum < total { for e in self { out.append(e); sum += e } }
        return out
    }
}
