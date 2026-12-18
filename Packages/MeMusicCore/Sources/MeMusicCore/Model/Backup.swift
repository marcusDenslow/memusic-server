import Foundation

// Phone backups on a meMusic Server (`/v1/backups`): a phone sends every file it keeps (music, playlists, listening
// history, settings) as content-addressed blobs, then a manifest saying which file is which. Each file is stored once
// per user, however many backups or phones have it, so a backup after the first sends only what changed.

/// One file in a backup.
public struct BackupFile: Codable, Sendable, Hashable {
    /// Where it lives on the phone: "Documents/Music/<Album>/01.flac", "Support/plays.json", "Settings/settings.plist".
    public var path: String
    /// SHA-256 of the contents, lowercase hex.
    public var hash: String
    public var size: Int64

    public init(path: String, hash: String, size: Int64) {
        self.path = path
        self.hash = hash
        self.size = size
    }

    /// A song (by extension), for the counts a backup shows.
    public var isMusic: Bool {
        path.hasPrefix("Documents/Music/")
            && ["flac", "m4a", "mp3", "wav", "aif", "aiff", "aifc", "caf", "aac"].contains((path as NSString).pathExtension.lowercased())
    }
}

/// `PUT /v1/backups/{id}` and `GET /v1/backups/{id}`: one phone's latest backup.
public struct BackupManifest: Codable, Sendable {
    /// The phone's own backup id (made once, on the phone).
    public var id: String
    /// The phone's name, to tell backups apart: "Marcus's iPhone".
    public var device: String
    /// Seconds since 1970.
    public var made: Double
    public var appVersion: String
    public var files: [BackupFile]

    public init(id: String, device: String, made: Double, appVersion: String, files: [BackupFile]) {
        self.id = id
        self.device = device
        self.made = made
        self.appVersion = appVersion
        self.files = files
    }

    public var summary: BackupSummary {
        BackupSummary(id: id, device: device, made: made, appVersion: appVersion,
                      songs: files.filter(\.isMusic).count, files: files.count, bytes: files.reduce(0) { $0 + $1.size })
    }
}

/// `GET /v1/backups`: the caller's backups, newest first.
public struct BackupSummary: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var device: String
    public var made: Double
    public var appVersion: String
    public var songs: Int
    public var files: Int
    public var bytes: Int64

    public init(id: String, device: String, made: Double, appVersion: String, songs: Int, files: Int, bytes: Int64) {
        self.id = id
        self.device = device
        self.made = made
        self.appVersion = appVersion
        self.songs = songs
        self.files = files
        self.bytes = bytes
    }
}

/// `POST /v1/backups/missing`: which of these the server doesn't have yet (asked with the whole list, answered with
/// the ones to send).
public struct BackupHashes: Codable, Sendable {
    public var hashes: [String]

    public init(hashes: [String]) {
        self.hashes = hashes
    }

    /// 64 lowercase hex digits: anything else is refused before it's used in a path.
    public static func valid(_ hash: String) -> Bool {
        hash.utf8.count == 64 && hash.utf8.allSatisfy { (48 ... 57).contains($0) || (97 ... 102).contains($0) }
    }
}
