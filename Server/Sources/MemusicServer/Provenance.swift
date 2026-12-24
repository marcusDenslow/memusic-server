import Foundation

/// Who got each album onto the server, and when (data/brought.json): written down by the pipeline the moment it files
/// one (a request delivered, an album played from search and kept), by the folder it went to. The folder a person's
/// music is in says whose it is already, so this gives nothing new away; showing the name to others is what they
/// decide themselves (`SocialSettings.music`). An album from before this has no entry: the catalogue goes by its folder
/// and its newest file.
actor Provenance {
    struct Entry: Codable, Sendable {
        var user: String
        var at: Double
        /// Since when its folder hasn't been there.
        var missing: Double?
    }

    private let store: JSONFile<[String: Entry]>
    /// By folder, its links followed: the catalogue's index may name the same one differently.
    private(set) var entries: [String: Entry]

    init(file: URL) {
        store = JSONFile(url: file)
        entries = store.load() ?? [:]
    }

    /// An album just went into `folder`. Also a song played out of somebody's own folder and set aside for a while, by whose
    /// it really is: it isn't the listener's for having been played (`Catalog.keeps`).
    func filed(_ folder: URL, by user: String) {
        entries[folder.resolvingSymlinksInPath().path] = Entry(user: user, at: Date().timeIntervalSince1970)
        store.save(entries)
    }

    /// Forgets albums whose folder is gone for good.
    func tidy(now: Double = Date().timeIntervalSince1970) {
        var changed = false
        for (folder, entry) in entries {
            var entry = entry
            let before = entry.missing, gone = Self.gone(folder, since: &entry.missing, now: now)
            guard gone || entry.missing != before else { continue }
            entries[folder] = gone ? nil : entry
            changed = true
        }
        if changed { store.save(entries) }
    }

    /// Whether a folder has been missing for longer than the trash keeps things: until then an album may be put back, or
    /// the disk it's on may only not be there yet. `since` keeps count from one look to the next.
    static func gone(_ folder: String, since: inout Double?, now: Double) -> Bool {
        if FileManager.default.fileExists(atPath: folder) {
            since = nil
            return false
        }
        let first = since ?? now
        since = first
        return now - first > Trash.life + 86400
    }
}
