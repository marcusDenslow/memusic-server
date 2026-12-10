import Foundation
import MeMusicCore

// slskd's search-result shapes, which Ranking works on. The slskd client itself (the Helper's API.swift) joins them
// here when the Soulseek source moves into the package (milestone 2).

/// One user's answer to a search.
public struct PeerResponse: Decodable, Sendable {
    public let username: String
    public let files: [PeerFile]
    public let hasFreeUploadSlot: Bool
    public let queueLength: Int
    public let uploadSpeed: Int // bytes/s

    public init(username: String, files: [PeerFile], hasFreeUploadSlot: Bool, queueLength: Int, uploadSpeed: Int) {
        self.username = username
        self.files = files
        self.hasFreeUploadSlot = hasFreeUploadSlot
        self.queueLength = queueLength
        self.uploadSpeed = uploadSpeed
    }
}

public struct PeerFile: Codable, Hashable, Sendable {
    /// Full remote path, backslash-separated: `@@music\Artist\Album\01 - Song.flac`. In a directory listing it may
    /// be just the file name.
    public let filename: String
    public let size: Int64
    public let bitRate: Int?
    public let bitDepth: Int?
    public let sampleRate: Int?
    public let length: Int? // seconds
    public let isVariableBitRate: Bool?

    public init(filename: String, size: Int64, bitRate: Int?, bitDepth: Int?, sampleRate: Int?, length: Int?,
                isVariableBitRate: Bool?) {
        self.filename = filename
        self.size = size
        self.bitRate = bitRate
        self.bitDepth = bitDepth
        self.sampleRate = sampleRate
        self.length = length
        self.isVariableBitRate = isVariableBitRate
    }
}

// MARK: - Remote paths

/// Soulseek paths always use backslashes, whatever the sharer's OS.
public enum PeerPath {
    public static func parts(_ path: String) -> [String] {
        path.split(whereSeparator: { $0 == "\\" || $0 == "/" }).map(String.init)
    }

    public static func directory(_ path: String) -> String {
        guard let cut = path.lastIndex(where: { $0 == "\\" || $0 == "/" }) else { return "" }
        return String(path[..<cut])
    }

    public static func name(_ path: String) -> String {
        parts(path).last ?? path
    }

    /// Lowercased extension, by NSString's `pathExtension` rules (it isn't there on Linux): what follows the last
    /// dot, unless the dot starts the name or the extension has a space in it. Unicode scalars, not Characters, so
    /// a combining mark after the dot can't hide it.
    public static func ext(_ path: String) -> String {
        let s = name(path).unicodeScalars
        guard let dot = s.lastIndex(of: "."), dot != s.startIndex else { return "" }
        let ext = s[s.index(after: dot)...]
        return ext.contains(" ") ? "" : String(ext).lowercased()
    }
}
