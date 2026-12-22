import Foundation
import MeMusicCore

/// How long music stays on the server, set by its owner (`memusic retention`, or the server page on their phone):
/// for good (the default), or so many days after it came. Covers what the server filed itself, the library (music/
/// library) and each person's own folder (music/users/<name>), never the server's own music folders
/// (MEMUSIC_LIBRARY_PATHS). Looked at every hour.
///
/// An album goes once its newest file is older than that; loose songs (Songs/) one by one. A song someone's playlist
/// on the server still needs stays where it is. What goes, goes to the trash first, so for a week it can come back.
actor Retention {
    private let auth: Auth
    private let catalog: Catalog
    private let importer: Importer
    private let trash: Trash
    private let social: Social
    private let file: JSONFile<[String: Int]>
    private(set) var days: Int?

    /// The settings anyone can pick (the phone offers these): a month, three, six, a year.
    static let allowed = 7 ... 3650

    init(config: ServerConfig, auth: Auth, catalog: Catalog, importer: Importer, trash: Trash, social: Social? = nil) {
        self.auth = auth
        self.catalog = catalog
        self.importer = importer
        self.trash = trash
        self.social = social ?? Social(config: config, auth: auth)
        file = JSONFile(url: config.data.appending(path: "retention.json"))
        days = file.load()?["days"]
    }

    /// `GET /v1/owner/retention`: the setting, and what `asking` (or the setting) would delete straight away.
    func setting(asking: Int? = nil) async -> RetentionSetting {
        guard let days = asking ?? days else { return RetentionSetting(days: nil) }
        let plan = await plan(days)
        return RetentionSetting(days: asking == nil ? days : self.days, albums: plan.filter(\.filed.album).count,
                                songs: plan.filter { !$0.filed.album }.count, bytes: plan.reduce(0) { $0 + $1.bytes })
    }

    /// `PUT /v1/owner/retention`: kept until changed, and acted on at once.
    func set(_ new: Int?) async -> RetentionSetting {
        days = new
        file.save(new.map { ["days": $0] } ?? [:])
        log("retention: \(new.map { "music is deleted \($0) days after it comes" } ?? "music is kept for good")")
        await sweep()
        return await setting()
    }

    /// Deletes what's older than the setting: to the trash, each album or song an entry of its own.
    func sweep() async {
        guard let days else { return }
        let plan = await plan(days)
        guard !plan.isEmpty else { return }
        let owner = await auth.owner
        var gone = 0
        for item in plan {
            let d = item.filed.doomed
            let files = item.going.compactMap { d.paths[$0.id] }
            do {
                _ = try await trash.throwAway(title: d.title, user: item.filed.viewer.own ?? owner, files: files, keep: [:],
                                              folder: d.folder, roots: Set(d.roots.values))
                gone += 1
                let age = Int((Date().timeIntervalSince1970 - item.filed.arrived) / 86400)
                log("retention: “\(d.title)” deleted, \(files.count == 1 ? "1 song" : "\(files.count) songs") to the trash (came \(age) days ago)")
            } catch {
                log("retention: couldn't delete “\(d.title)”: \(error.localizedDescription)")
            }
        }
        if gone > 0 { await catalog.invalidate() }
    }

    /// What `days` takes now: each album or song older than that, less the songs someone's playlist still needs.
    private func plan(_ days: Int) async -> [(filed: Catalog.Filed, going: [CatalogTrack], bytes: Int64)] {
        let cutoff = Date().timeIntervalSince1970 - Double(days) * 86400
        let owner = await auth.owner
        let users = await auth.userList().map(\.name).filter { $0 != owner }
        let filed = await catalog.filed(before: cutoff, users: users)
        guard !filed.isEmpty else { return [] }
        var lists: [(viewer: Catalog.Viewer, wanted: [ServerPlaylists.Wanted])] = []
        for user in await importer.users() {
            lists.append((await social.viewer(for: user), await importer.playlists(for: user)))
        }
        let ids = Set(filed.flatMap { $0.doomed.tracks.map(\.id) })
        let needed = Set(await catalog.losses(of: ids, lists: lists).keys)
        return filed.compactMap { f in
            let going = f.doomed.tracks.filter { !needed.contains($0.id) }
            guard !going.isEmpty else { return nil }
            return (f, going, going.reduce(0) { $0 + $1.bytes })
        }
    }
}
