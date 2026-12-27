import Foundation
import MeMusicCore

/// Makes room of what friends don't keep on the server (`Space.stays`): a week after an album or song came to their phone it
/// goes to the trash, for another week. With the disk nearly full it doesn't wait: what's in the trash from here goes first, then what
/// came longest ago, for good, until there's room again.
///
/// Never what hasn't come to their phone (that's in the inbox, not here), what came before their phone could know of this and a
/// week hasn't passed since, the owner's, or what somebody still needs: a playlist of those whose music stays, and songs friends have been
/// sent and haven't heard.
struct Clearing: Sendable {
    let space: Space
    let auth: Auth
    let catalog: Catalog
    let importer: Importer
    let trash: Trash
    let social: Social
    /// Songs people have been sent and haven't heard, or have on a playlist together.
    let waiting: @Sendable () async -> [SongName]

    func sweep(now: Double = Date().timeIntervalSince1970) async {
        let week = Double(Space.days) * 86400
        var old: [Catalog.Filed] = [], early: [Catalog.Filed] = []
        var short = await space.shortBy
        if let need = short {
            let freed = await trash.empty(cleared: need)
            if freed > 0 { log("space: \(Space.size(freed)) of friends' music emptied from the trash, the disk is nearly full") }
            short = freed >= need ? nil : need - freed
        }
        for user in await auth.names.sorted() {
            guard let since = await space.leaves(user) else { continue }
            for item in await catalog.filed(before: .greatestFiniteMagnitude, users: [user]) where item.viewer.own == user {
                if max(item.arrived, since) + week < now { old.append(item) } else if item.arrived > since { early.append(item) }
            }
        }
        guard !old.isEmpty || short != nil && !early.isEmpty else { return }
        let needed = await needed((old + early).flatMap(\.doomed.tracks))
        var gone = false
        for item in old {
            if await clear(item, but: needed, forGood: short != nil) { gone = true }
            if let left = short { short = left > bytes(item) ? left - bytes(item) : nil }
        }
        for item in early.sorted(by: { $0.arrived < $1.arrived }) {
            guard let left = short else { break }
            if await clear(item, but: needed, forGood: true) {
                gone = true
                short = left > bytes(item) ? left - bytes(item) : nil
            }
        }
        if gone { await catalog.invalidate() }
    }

    private func bytes(_ item: Catalog.Filed) -> Int64 { item.doomed.tracks.reduce(0) { $0 + $1.bytes } }

    private func clear(_ item: Catalog.Filed, but needed: Set<String>, forGood: Bool) async -> Bool {
        let d = item.doomed, user = item.viewer.own ?? ""
        let files = d.tracks.filter { !needed.contains($0.id) }.compactMap { d.paths[$0.id] }
        guard !files.isEmpty else { return false }
        do {
            let id = try await trash.throwAway(title: d.title, user: user, files: files, keep: [:], folder: d.folder, roots: Set(d.roots.values), cleared: true)
            if forGood { await trash.forget(id) }
            await space.changed(user)
            log("space: “\(d.title)” of \(user) left the server, it's on their phone")
            return true
        } catch {
            log("space: couldn't clear “\(d.title)”: \(error.localizedDescription)")
            return false
        }
    }

    private func needed(_ tracks: [CatalogTrack]) async -> Set<String> {
        var lists: [(viewer: Catalog.Viewer, wanted: [ServerPlaylists.Wanted])] = []
        for user in await importer.users() where await space.stays(user) {
            lists.append((await social.viewer(for: user), await importer.playlists(for: user)))
        }
        var out = Set(await catalog.losses(of: Set(tracks.map(\.id)), lists: lists).keys)
        // By name alone: whoever was sent one gets it out of the sender's own folder, shared or not.
        let sent = ServerPlaylists.Finder(tracks)
        for song in await waiting() {
            let track = ImportTrack(title: song.title, artist: song.artist ?? "", album: song.album, seconds: song.seconds.map { Int($0.rounded()) }, isrc: nil)
            if let id = sent.find(track)?.id { out.insert(id) }
        }
        return out
    }
}
