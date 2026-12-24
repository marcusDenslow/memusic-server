import Foundation
import MeMusicCore

/// Phones' backups, per user, in `<music>/backups/<user>/`:
///
///     blobs/<sha256>      every file any of the user's backups has, once
///     phones/<id>.json    each phone's latest manifest
///
/// A phone asks which of its files are missing, sends those (each checked against its hash as it arrives), then its
/// manifest. Blobs no manifest uses any more are removed a day later (not at once: another of the user's phones may be
/// halfway through sending its own).
public actor Backups {
    private let root: URL

    public init(config: ServerConfig) {
        root = config.music.appending(path: "backups")
    }

    private func home(_ user: String) -> URL { root.appending(path: fileSafe(user)) }
    private func blobs(_ user: String) -> URL { home(user).appending(path: "blobs") }
    private func phones(_ user: String) -> URL { home(user).appending(path: "phones") }

    /// A phone's id goes into a file name: letters, digits and dashes only.
    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    func list(_ user: String) -> [BackupSummary] {
        let files = (try? FileManager.default.contentsOfDirectory(at: phones(user), includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { JSONFile<BackupManifest>(url: $0).load()?.summary }
            .sorted { $0.made > $1.made }
    }

    /// Someone left for good: every backup of theirs, now and not a day later.
    func forget(_ user: String) {
        guard !fileSafe(user).isEmpty else { return }
        try? FileManager.default.removeItem(at: home(user))
    }

    /// Every user's, for `memusic backups`.
    func all() -> [(user: String, backups: [BackupSummary], stored: Int64)] {
        let users = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return users.sorted().map { user in (user, list(user), size(of: blobs(user))) }
    }

    func manifest(_ user: String, id: String) -> BackupManifest? {
        guard Self.validID(id) else { return nil }
        return JSONFile<BackupManifest>(url: phones(user).appending(path: "\(id).json")).load()
    }

    func missing(_ user: String, _ hashes: [String]) -> [String] {
        let dir = blobs(user)
        var seen = Set<String>()
        return hashes.filter { hash in
            guard BackupHashes.valid(hash), seen.insert(hash).inserted else { return false }
            return !FileManager.default.fileExists(atPath: dir.appending(path: hash).path)
        }
    }

    func blob(_ user: String, _ hash: String) -> URL? {
        guard BackupHashes.valid(hash) else { return nil }
        let url = blobs(user).appending(path: hash)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Where an arriving blob is written until its hash is checked.
    func incoming(_ user: String) throws -> URL {
        let dir = blobs(user).appending(path: ".incoming")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appending(path: UUID().uuidString)
    }

    /// The blob arrived whole and its contents hash to its name: keep it.
    func accept(_ user: String, temp: URL, hash: String) throws {
        let target = blobs(user).appending(path: hash)
        if FileManager.default.fileExists(atPath: target.path) {
            try? FileManager.default.removeItem(at: temp) // sent twice: the first is as good
        } else {
            try FileManager.default.moveItem(at: temp, to: target)
        }
    }

    /// Saves a phone's manifest once every file in it is here; returns the hashes still missing otherwise.
    func save(_ user: String, _ manifest: BackupManifest) throws -> [String] {
        let absent = missing(user, manifest.files.map(\.hash))
        guard absent.isEmpty else { return absent }
        try FileManager.default.createDirectory(at: phones(user), withIntermediateDirectories: true)
        JSONFile<BackupManifest>(url: phones(user).appending(path: "\(manifest.id).json")).save(manifest)
        log("backup from \(manifest.device) for \(user): \(manifest.files.count) files, \(ByteCountFormatter.string(fromByteCount: manifest.summary.bytes, countStyle: .file))")
        sweep(user)
        return []
    }

    func delete(_ user: String, id: String) -> Bool {
        guard Self.validID(id) else { return false }
        let url = phones(user).appending(path: "\(id).json")
        guard (try? FileManager.default.removeItem(at: url)) != nil else { return false }
        log("backup \(id) of \(user) deleted")
        sweep(user)
        return true
    }

    /// Removes blobs no manifest uses that are over a day old, and half-sent ones left from a dropped upload.
    private func sweep(_ user: String) {
        let fm = FileManager.default
        let used = Set(((try? fm.contentsOfDirectory(at: phones(user), includingPropertiesForKeys: nil)) ?? [])
            .compactMap { JSONFile<BackupManifest>(url: $0).load() }.flatMap { $0.files.map(\.hash) })
        let dayAgo = Date().addingTimeInterval(-86400)
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        for url in (try? fm.contentsOfDirectory(at: blobs(user), includingPropertiesForKeys: Array(keys))) ?? [] {
            let name = url.lastPathComponent
            let modified = (try? url.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast
            if name == ".incoming" {
                for part in (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys))) ?? [] {
                    if ((try? part.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast) < dayAgo {
                        try? fm.removeItem(at: part)
                    }
                }
            } else if !used.contains(name), modified < dayAgo {
                try? fm.removeItem(at: url)
            }
        }
    }

    private func size(of dir: URL) -> Int64 {
        let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey])
        var total: Int64 = 0
        while let url = walker?.nextObject() as? URL {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }
}
