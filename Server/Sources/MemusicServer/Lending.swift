import Foundation
import MeMusicCore

/// Music that goes along with what friends send each other (`/v1/social/lend`): whoever is sent a song, or is in a jam or
/// a shared playlist with it, can play it, also when it isn't in what they see on this server. A song the sender has here
/// is lent as it is, the same file on the disk (a hard link). One that's only on their phone gets a ticket, and the phone
/// sends the file with it.
///
///     music/lent/<person>/<loan>/   the song, and its cover
///
/// Theirs to play and to download, not in their list of albums, and gone `days` after it was last played. Who may lend to
/// whom is checked before this is asked (`Making.lend`). Open tickets are in data/tickets.json.
///
/// What was only lent for a jam, or for listening along (`LendRequest.passing`), goes minutes after that's over.
actor Lending {
    struct Ticket: Codable {
        var id: String
        var from: String
        var to: [String]
        var song: SongName
        /// The album or playlist it's part of.
        var parcel: String?
        var made: Double
        /// Only for as long as they hear the same thing. nil: as before there was such a thing.
        var passing: Bool?
    }

    /// In a loan's folder: it's only for a jam, or for listening along. Sent as well, it no longer is.
    private static let mark = ".passing"
    /// In a loan's folder: what the sender calls it. Its tags may say something else, once they've changed that on their phone.
    static let called = ".song"
    /// How long after that is over, and after they last played it, it stays: a jam may go on in a moment.
    static let grace: Double = 20 * 60

    /// `bytes`: of one song, and `held` of all that phones have sent for one person. `spare`: this much of the disk stays free.
    static let limits = (songs: ParcelRequest.most, tickets: 2000, bytes: Int64(2) << 30, held: Int64(50) << 30, cover: 5 << 20, spare: Int64(5) << 30, days: 30.0, open: 7.0)
    static let formats: Set<String> = ["flac", "mp3", "m4a", "aac", "wav", "aif", "aiff", "ogg", "opus"]

    private let root: URL
    private let social: Social
    private let catalog: Catalog
    private let now: @Sendable () -> Double
    private let store: JSONFile<[Ticket]>
    private var tickets: [Ticket] { didSet { store.save(tickets) } }

    init(config: ServerConfig, social: Social, catalog: Catalog, now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }) {
        root = config.lent
        self.social = social
        self.catalog = catalog
        self.now = now
        store = JSONFile(url: config.data.appending(path: "tickets.json"))
        tickets = store.load() ?? []
    }

    // MARK: Lending

    /// Sees to it that each of these people can play each of these songs. A ticket for every song that has to come from the
    /// sender's phone; nil where nothing is needed any more. `exact`: the copy the sender plays, and not another one of the same
    /// song (`FoundSong.exact`). `spare`: till it comes, they all have another one.
    func lend(_ songs: [SongName], to names: [String], from user: String, parcel: String? = nil, passing: Bool = false, exact: Bool = false) async -> [(ticket: String?, spare: Bool)] {
        let songs = Array(songs.prefix(Self.limits.songs)), sender = await social.viewer(for: user)
        let all = await catalog.found(songs, for: sender, together: passing)
        var needing = songs.map { _ in [String]() }, spare = songs.map { _ in true }
        for name in names where name != user {
            // What the sender sees of another friend's isn't for somebody who doesn't see that friend.
            let circle = await social.circle(of: name)
            var from = sender
            from.friends.removeAll { !circle.sees($0) }
            let mine = from.friends == sender.friends ? all : await catalog.found(songs, for: from, together: passing)
            let theirs = await catalog.found(songs, for: await social.viewer(for: name), together: passing)
            var linked = false
            // There from a jam, and now it's sent to them: it stays as long as anything that's sent.
            if !passing { for song in theirs where song.track?.lent == true { await settle(song.track!.id, for: name) } }
            func does(_ song: FoundSong) -> Bool { song.track != nil && !(exact && song.exact == false) }
            for i in songs.indices where !does(theirs[i]) {
                var has = theirs[i].track != nil
                if let track = mine[i].track, !has || does(mine[i]), let file = await catalog.file(track.id, for: from) {
                    var cover: URL?
                    if let album = mine[i].albumID { cover = await catalog.cover(album, for: from) }
                    if link(file, cover, to: name, called: songs[i], passing: passing) {
                        linked = true
                        if does(mine[i]) { continue }
                        has = true
                    }
                }
                needing[i].append(name)
                if !has { spare[i] = false }
            }
            if linked { await catalog.lentChanged(name) }
        }
        var open = tickets
        let out: [String?] = songs.indices.map { i in
            guard !needing[i].isEmpty else { return nil }
            // Asked for already, and not here yet: the same one.
            if let at = open.firstIndex(where: { $0.from == user && $0.song == songs[i] && $0.parcel == parcel && Set($0.to).isSuperset(of: needing[i]) }) {
                if !passing { open[at].passing = nil }
                return open[at].id
            }
            guard open.count(where: { $0.from == user }) < Self.limits.tickets else { return nil }
            let new = Ticket(id: "k" + randomToken(12), from: user, to: needing[i], song: songs[i], parcel: parcel, made: now(), passing: passing ? true : nil)
            open.append(new)
            return new.id
        }
        if open.count != tickets.count || open.map(\.passing) != tickets.map(\.passing) { tickets = open }
        return zip(out, spare).map { ($0, $0 != nil && $1) }
    }

    /// The same file in somebody's folder. By where it comes from, so lending it twice is lending it once.
    private func link(_ file: URL, _ cover: URL?, to name: String, called song: SongName, passing: Bool) -> Bool {
        put(file, as: file.lastPathComponent, cover, in: folder(name).appending(path: stableID("l", file.path)), called: song, passing: passing)
    }

    /// Not only for a jam any more.
    private func settle(_ track: String, for name: String) async {
        if let file = await catalog.file(track, for: await social.viewer(for: name)) { settle(file.deletingLastPathComponent()) }
    }

    private func settle(_ loan: URL) { try? FileManager.default.removeItem(at: loan.appending(path: Self.mark)) }

    private func put(_ file: URL, as title: String, _ cover: URL?, in folder: URL, called song: SongName, passing: Bool) -> Bool {
        let fm = FileManager.default, name = try? JSONEncoder().encode(song)
        func same(_ from: URL, _ to: URL) throws { do { try fm.linkItem(at: from, to: to) } catch { try fm.copyItem(at: from, to: to) } }
        if fm.fileExists(atPath: folder.path) {
            if !passing { settle(folder) }
            try? name?.write(to: folder.appending(path: Self.called), options: .atomic)
            return true
        }
        // Beside it first: a folder that's there is whole.
        let half = root.appending(path: ".incoming/\(UUID().uuidString)")
        do {
            try fm.createDirectory(at: half, withIntermediateDirectories: true)
            try same(file, half.appending(path: title))
            if let cover { try? same(cover, half.appending(path: "cover." + cover.pathExtension)) }
            if passing { try Data().write(to: half.appending(path: Self.mark)) }
            try name?.write(to: half.appending(path: Self.called))
            try fm.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: half, to: folder)
            return true
        } catch {
            try? fm.removeItem(at: half)
            log("lend: \(error.localizedDescription)")
            return fm.fileExists(atPath: folder.path)
        }
    }

    private func folder(_ name: String) -> URL { root.appending(path: Catalog.lentName(name)) }

    // MARK: From a phone

    /// Before its bytes: whose ticket it is, and whether there's room. Where to write them.
    func expect(_ id: String, from user: String) throws -> URL {
        guard let ticket = tickets.first(where: { $0.id == id && $0.from == user }) else { throw Refusal(.gone, "Nobody's waiting for that song any more.") }
        for name in ticket.to where held(for: name) > Self.limits.held { throw Refusal(.full, "The server holds plenty of songs for \(name) already.") }
        let incoming = root.appending(path: ".incoming")
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        guard hasRoom(at: incoming, sparing: Self.limits.spare) else { throw Refusal(.full, "The server's disk is nearly full.") }
        return incoming.appending(path: UUID().uuidString)
    }

    /// How much phones have sent for somebody that's still here. What's linked takes no room.
    private func held(for name: String) -> Int64 {
        let fm = FileManager.default, sent = ((try? fm.contentsOfDirectory(at: folder(name), includingPropertiesForKeys: nil)) ?? []).filter { $0.lastPathComponent.hasPrefix("k") }
        return sent.flatMap { (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.fileSizeKey])) ?? [] }
            .reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    /// Its cover, sent before the song when the file has none in it.
    func cover(_ data: Data, for id: String, from user: String) throws {
        let at = try expect(id, from: user).deletingLastPathComponent().appending(path: "\(id).jpg")
        guard data.starts(with: [0xFF, 0xD8, 0xFF]) || data.starts(with: [0x89, 0x50, 0x4E, 0x47]) else { throw Refusal(.bad, "That isn't a picture.") }
        try data.write(to: at, options: .atomic)
    }

    /// The song is here, whole. It goes to everyone who needs it. Answers with them, its parcel, and how many of that are
    /// still to come.
    func take(_ file: URL, named name: String, for id: String, from user: String) async throws -> (to: [String], parcel: String?, coming: Int) {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: file) }
        let circle = await social.circle(of: user)
        guard var ticket = tickets.first(where: { $0.id == id && $0.from == user }) else { throw Refusal(.gone, "Nobody's waiting for that song any more.") }
        ticket.to = ticket.to.filter(circle.others.contains)
        guard !ticket.to.isEmpty else {
            tickets.removeAll { $0.id == id }
            throw Refusal(.gone, "Nobody's waiting for that song any more.")
        }
        let whole = URL(fileURLWithPath: name), kind = whole.pathExtension.lowercased()
        guard Self.formats.contains(kind) else {
            log("lend: refused a file of a kind that can't be sent (.\(fileSafe(String(kind.prefix(8)))))")
            throw Refusal(.bad, "That kind of file can't be sent.")
        }
        // Cut before the extension, not through it.
        let given = fileSafe(whole.deletingPathExtension().lastPathComponent) + "." + kind
        // Under a name that says what it is, as its reader goes by that.
        let named = file.deletingLastPathComponent().appending(path: "\(file.lastPathComponent).\(kind)")
        defer { try? fm.removeItem(at: named) }
        try fm.moveItem(at: file, to: named)
        let bytes = (try? fm.attributesOfItem(atPath: named.path)[.size] as? Int64) ?? 0
        // Reading it can take a while, and the others needn't wait for that.
        guard let read = await Task.detached(operation: { LibrarySource.readTrack(named, size: bytes) }).value, read.seconds > 0 else {
            log("lend: refused a .\(kind) of \(bytes) bytes: not music, or damaged")
            throw Refusal(.unusable, "That file isn't music, or arrived damaged.")
        }
        guard let now = tickets.first(where: { $0.id == id }) else { throw Refusal(.gone, "Nobody's waiting for that song any more.") }
        ticket.passing = now.passing // sent for good while this was read
        let picture = root.appending(path: ".incoming/\(id).jpg"), cover = fm.fileExists(atPath: picture.path) ? picture : nil
        for person in ticket.to {
            guard put(named, as: given, cover, in: folder(person).appending(path: id), called: ticket.song, passing: ticket.passing == true) else {
                throw Refusal(.full, "The server couldn't write the file.")
            }
            await catalog.lentChanged(person)
        }
        try? fm.removeItem(at: picture)
        tickets.removeAll { $0.id == id }
        return (ticket.to, ticket.parcel, ticket.parcel.map(coming) ?? 0)
    }

    /// It isn't coming: the phone hasn't got the file either.
    func drop(_ id: String, from user: String) { tickets.removeAll { $0.id == id && $0.from == user } }

    /// Taken back, or thrown away by whoever it was for.
    func drop(parcel: String) { if coming(parcel) > 0 { tickets.removeAll { $0.parcel == parcel } } }

    /// How many songs of a parcel are still on their way.
    func coming(_ parcel: String) -> Int { tickets.count { $0.parcel == parcel } }

    /// Which of these somebody can't play yet but will: a phone is sending them.
    func marked(_ songs: [FoundSong], for user: String) -> [FoundSong] {
        func key(_ s: SongName) -> [String?] { [s.title, s.artist, s.album] }
        let theirs = Set(tickets.filter { $0.to.contains(user) }.map { key($0.song) })
        guard !theirs.isEmpty else { return songs }
        return songs.map { song in
            guard song.track == nil, theirs.contains(key(song.name)) else { return song }
            var song = song
            song.coming = true
            return song
        }
    }

    // MARK: Upkeep

    /// These wait for somebody, or are on a playlist of theirs: they count as played.
    func keep(_ songs: [SongName], for user: String) async {
        let viewer = await social.viewer(for: user)
        for song in await catalog.found(songs, for: viewer) {
            guard let track = song.track, let file = await catalog.file(track.id, for: viewer) else { continue }
            if track.lent == true { settle(file.deletingLastPathComponent()) }
        }
    }

    /// Nobody they were hearing it with is on any more.
    func clearPassing(for user: String) async {
        let fm = FileManager.default, cutoff = now() - Self.grace
        var went = false
        for loan in (try? fm.contentsOfDirectory(at: folder(user), includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            guard fm.fileExists(atPath: loan.appending(path: Self.mark).path),
                  let played = try? loan.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, played.timeIntervalSince1970 < cutoff else { continue }
            try? fm.removeItem(at: loan)
            went = true
        }
        if went { await catalog.lentChanged(user) }
        // On their way for nothing.
        let left = tickets.filter { !($0.passing == true && $0.made < cutoff && $0.to == [user]) }
        if left.count != tickets.count { tickets = left }
    }

    /// Not among friends any more: what was lent to them goes, and what was on its way from or to them.
    func forget(_ user: String) async {
        try? FileManager.default.removeItem(at: folder(user))
        await catalog.lentChanged(user)
        var left = tickets.filter { $0.from != user }
        for i in left.indices { left[i].to.removeAll { $0 == user } }
        left.removeAll(where: \.to.isEmpty)
        if left.count != tickets.count { tickets = left }
    }

    /// Every hour: what nobody has played for a month, tickets no phone came with, and halves of files.
    func tidy() async {
        let fm = FileManager.default, keys: [URLResourceKey] = [.contentModificationDateKey]
        func old(_ url: URL, _ days: Double) -> Bool {
            let when = (try? url.resourceValues(forKeys: Set(keys)).contentModificationDate)?.timeIntervalSince1970 ?? 0
            return when < now() - days * 86400
        }
        for person in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: keys)) ?? [] {
            let half = person.lastPathComponent == ".incoming"
            for loan in (try? fm.contentsOfDirectory(at: person, includingPropertiesForKeys: keys)) ?? [] where old(loan, half ? 1 : Self.limits.days) { try? fm.removeItem(at: loan) }
        }
        let cutoff = now() - Self.limits.open * 86400
        if tickets.contains(where: { $0.made < cutoff }) { tickets.removeAll { $0.made < cutoff } }
    }
}
