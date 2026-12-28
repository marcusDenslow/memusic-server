import Foundation
import MeMusicCore

/// What people hear together: on whose air, and in which jam.
struct Hearing: Codable, Hashable, Sendable {
    var host: String
    var jam: String?
}

/// Music that goes along with what friends send each other (`/v1/social/lend`): whoever is sent a song, or is in a jam or
/// a shared playlist with it, can play it, also when it isn't in what they see on this server. A song the sender has here
/// is lent as it is, the same file on the disk (a hard link). One that's only on their phone gets a ticket, and the phone
/// sends the file with it.
///
///     music/lent/<person>/<loan>/   the song, and its cover
///
/// Theirs to play and never to keep, not in their list of albums, and gone `days` after it was last played. Who may lend to
/// whom is checked before this is asked (`Making.lend`). Open tickets are in data/tickets.json.
///
/// What was only lent for a jam, or for listening along (`LendRequest.passing`), goes minutes after that's over. It can't be
/// sent on, and what was sent for good only to somebody who sees the friend it came from.
///
/// A phone sends each song once: what's here goes to everyone it's waited for by, and to whoever it's sent to later
/// (`sentBefore`). In pieces (`LendParts`), so a connection that breaks costs one of them and not the song.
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
        /// What each of them would hear it in.
        var hearing: [String: Hearing]?
    }

    /// In a loan's folder: it's only for a jam, or for listening along. Sent as well, it no longer is.
    private static let mark = ".passing"
    /// What's in there: what it's for, and since when none of that is on any more. Empty in one from before 28 December 2026.
    private struct Passing: Codable {
        var hearing: Set<Hearing> = []
        var over: Double?
    }
    /// In a loan's folder: the friend it came from.
    private static let origin = ".from"
    /// In a loan's folder: what the sender calls it. Its tags may say something else, once they've changed that on their phone.
    static let called = ".song"
    /// How long after that is over it stays: a jam may go on in a moment. That it's over is noticed within a few minutes
    /// (`Making.clearPassing`), and the review notes promise half an hour in all.
    static let grace: Double = 15 * 60

    /// `bytes`: of one song, and `held` of all that phones have sent for one person. `spare`: this much of the disk stays free.
    static let limits = (songs: ParcelRequest.most, tickets: 2000, bytes: Int64(2) << 30, held: Int64(50) << 30, cover: 5 << 20, spare: Int64(5) << 30, days: 30.0, open: 7.0)
    static let formats: Set<String> = ["flac", "mp3", "m4a", "aac", "wav", "aif", "aiff", "ogg", "opus"]

    private let root: URL
    private let social: Social
    private let catalog: Catalog
    private let now: @Sendable () -> Double
    private let store: JSONFile<[Ticket]>
    private var tickets: [Ticket] {
        didSet {
            store.save(tickets)
            for id in Set(oldValue.map(\.id)).subtracting(tickets.map(\.id)) where !joining.contains(id) { clear(id) }
        }
    }
    /// Songs whose pieces are being put together.
    private var joining = Set<String>()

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
    /// song (`FoundSong.exact`). `spare`: till it comes, they all have another one. `hearing`: what each would hear it in, when it's `passing`.
    func lend(_ songs: [SongName], to names: [String], from user: String, parcel: String? = nil, passing: Bool = false, hearing: [String: Hearing] = [:],
              exact: Bool = false) async -> [(ticket: String?, spare: Bool)] {
        let songs = Array(songs.prefix(Self.limits.songs)), sender = await social.viewer(for: user)
        let all = await catalog.found(songs, for: sender, together: passing)
        var needing = songs.map { _ in [String]() }, spare = songs.map { _ in true }, before: [SongName: (file: URL, cover: URL?)]?
        for name in names where name != user {
            // What the sender sees of another friend's isn't for somebody who doesn't see that friend.
            let circle = await social.circle(of: name)
            var from = sender
            from.friends.removeAll { !circle.sees($0) }
            let mine = from.friends == sender.friends ? all : await catalog.found(songs, for: from, together: passing)
            let theirs = await catalog.found(songs, for: await social.viewer(for: name), together: passing)
            var linked = false
            // What the sender only has from a friend isn't theirs to give.
            var barred = Set<Int>(), came: [Int: String] = [:]
            for i in songs.indices {
                guard let track = mine[i].track, track.lent == true, let file = await catalog.file(track.id, for: from) else { continue }
                let loan = file.deletingLastPathComponent()
                came[i] = (try? String(contentsOf: loan.appending(path: Self.origin), encoding: .utf8)) ?? ""
                if !passing, Self.isPassing(loan) || !circle.sees(came[i]!) { barred.insert(i) }
            }
            // There from a jam, and now it's sent to them: it stays as long as anything that's sent.
            if !passing { for i in songs.indices where !barred.contains(i) && theirs[i].track?.lent == true { await settle(theirs[i].track!.id, for: name) } }
            func does(_ song: FoundSong) -> Bool { song.track != nil && !(exact && song.exact == false) }
            for i in songs.indices where !does(theirs[i]) {
                var has = theirs[i].track != nil
                if let track = mine[i].track, !barred.contains(i), !has || does(mine[i]), let file = await catalog.file(track.id, for: from) {
                    var cover: URL?
                    if let album = mine[i].albumID { cover = await catalog.cover(album, for: from) }
                    if link(file, cover, to: name, called: songs[i], from: came[i] ?? user, passing: passing ? Passing(hearing: Set([hearing[name]].compactMap { $0 })) : nil) {
                        linked = true
                        if does(mine[i]) { continue }
                        has = true
                    }
                }
                // For somebody else, by then or since.
                if before == nil { before = sentBefore(by: user) }
                if let (file, cover) = before?[Self.bare(songs[i])],
                   link(file, cover, to: name, called: songs[i], from: user, passing: passing ? Passing(hearing: Set([hearing[name]].compactMap { $0 })) : nil) {
                    linked = true
                    continue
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
                if !passing { (open[at].passing, open[at].hearing) = (nil, nil) } else if open[at].passing == true { open[at].hearing = (open[at].hearing ?? [:]).merging(hearing) { $1 } }
                return open[at].id
            }
            guard open.count(where: { $0.from == user }) < Self.limits.tickets else { return nil }
            let new = Ticket(id: "k" + randomToken(12), from: user, to: needing[i], song: songs[i], parcel: parcel, made: now(), passing: passing ? true : nil, hearing: passing ? hearing : nil)
            open.append(new)
            return new.id
        }
        if open.count != tickets.count || open.map(\.passing) != tickets.map(\.passing) || open.map(\.hearing) != tickets.map(\.hearing) { tickets = open }
        return zip(out, spare).map { ($0, $0 != nil && $1) }
    }

    /// The song, whatever its id here.
    private static func bare(_ song: SongName) -> SongName { SongName(title: song.title, artist: song.artist, album: song.album, seconds: song.seconds) }

    /// What their phone has sent already, for whoever it was, and what's still here of that.
    private func sentBefore(by user: String) -> [SongName: (file: URL, cover: URL?)] {
        let fm = FileManager.default
        var all: [SongName: (file: URL, cover: URL?)] = [:]
        for person in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [] {
            for loan in (try? fm.contentsOfDirectory(at: person, includingPropertiesForKeys: nil)) ?? [] where loan.lastPathComponent.hasPrefix("k") {
                guard (try? String(contentsOf: loan.appending(path: Self.origin), encoding: .utf8)) == user,
                      let song = (try? Data(contentsOf: loan.appending(path: Self.called))).flatMap({ try? JSONDecoder().decode(SongName.self, from: $0) }) else { continue }
                let files = (try? fm.contentsOfDirectory(at: loan, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
                guard let file = files.first(where: { Self.formats.contains($0.pathExtension.lowercased()) }) else { continue }
                all[Self.bare(song)] = (file, files.first { $0.deletingPathExtension().lastPathComponent == "cover" })
            }
        }
        return all
    }

    /// The same file in somebody's folder. By where it comes from, so lending it twice is lending it once.
    private func link(_ file: URL, _ cover: URL?, to name: String, called song: SongName, from origin: String, passing: Passing?) -> Bool {
        put(file, as: file.lastPathComponent, cover, in: folder(name).appending(path: stableID("l", file.path)), called: song, from: origin, passing: passing)
    }

    /// Not only for a jam any more.
    private func settle(_ track: String, for name: String) async {
        if let file = await catalog.file(track, for: await social.viewer(for: name)) { settle(file.deletingLastPathComponent()) }
    }

    private func settle(_ loan: URL) { try? FileManager.default.removeItem(at: loan.appending(path: Self.mark)) }

    private static func isPassing(_ loan: URL) -> Bool { FileManager.default.fileExists(atPath: loan.appending(path: mark).path) }

    /// Written over what's there, and not beside it first: the folder's own date says when it was last played.
    private func note(_ passing: Passing, on loan: URL) { try? JSONEncoder().encode(passing).write(to: loan.appending(path: Self.mark)) }

    private func passing(_ loan: URL) -> Passing? {
        guard let data = try? Data(contentsOf: loan.appending(path: Self.mark)) else { return nil }
        return (try? JSONDecoder().decode(Passing.self, from: data)) ?? Passing()
    }

    /// `passing`: it's only for this. nil: sent for good.
    private func put(_ file: URL, as title: String, _ cover: URL?, in folder: URL, called song: SongName, from origin: String, passing: Passing?) -> Bool {
        let fm = FileManager.default, name = try? JSONEncoder().encode(song)
        func same(_ from: URL, _ to: URL) throws { do { try fm.linkItem(at: from, to: to) } catch { try fm.copyItem(at: from, to: to) } }
        if fm.fileExists(atPath: folder.path) {
            if let passing {
                if let there = self.passing(folder) { note(Passing(hearing: there.hearing.union(passing.hearing)), on: folder) }
            } else { settle(folder) }
            try? name?.write(to: folder.appending(path: Self.called), options: .atomic)
            return true
        }
        // Beside it first: a folder that's there is whole.
        let half = root.appending(path: ".incoming/\(UUID().uuidString)")
        do {
            try fm.createDirectory(at: half, withIntermediateDirectories: true)
            try same(file, half.appending(path: title))
            if let cover { try? same(cover, half.appending(path: "cover." + cover.pathExtension)) }
            if let passing { try JSONEncoder().encode(passing).write(to: half.appending(path: Self.mark)) }
            try Data(origin.utf8).write(to: half.appending(path: Self.origin))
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

    private func pieces(_ id: String, _ version: String) -> URL { root.appending(path: ".incoming/\(id)-\(version)") }

    /// What's here of it, if it's this file it's being sent.
    func parts(of id: String, _ version: String, from user: String) throws -> [LendParts.Part] {
        guard tickets.contains(where: { $0.id == id && $0.from == user }) else { throw Refusal(.gone, "Nobody's waiting for that song any more.") }
        return try parts(id, checked(version))
    }

    private func checked(_ version: String) throws -> String {
        guard (1 ... 60).contains(version.count), version.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { throw Refusal(.bad, "Which version of the song is this?") }
        return version
    }

    private func parts(_ id: String, _ version: String) -> [LendParts.Part] {
        ((try? FileManager.default.contentsOfDirectory(atPath: pieces(id, version).path)) ?? []).compactMap { name in
            let numbers = name.split(separator: "-").compactMap { Int64($0) }
            return numbers.count == 2 && name == "\(numbers[0])-\(numbers[1])" ? LendParts.Part(at: numbers[0], bytes: numbers[1]) : nil
        }.sorted { ($0.at, $1.bytes) < ($1.at, $0.bytes) }
    }

    /// The same as `expect`, for a piece of it.
    func expect(_ id: String, from user: String, _ version: String, at: Int64, of: Int64) throws -> URL {
        let temp = try expect(id, from: user), version = try checked(version)
        guard of > 0, of <= Self.limits.bytes, (0 ..< of).contains(at) else { throw Refusal(.bad, "That isn't a part of a song.") }
        // It has changed on the phone since: what's here of it is of no use.
        clear(id, but: version)
        return temp
    }

    /// A piece is here, whole. The song, once this makes it whole, and nil before.
    func add(_ piece: URL, to id: String, _ version: String, at: Int64, of: Int64) async throws -> URL? {
        let fm = FileManager.default, folder = pieces(id, version)
        defer { try? fm.removeItem(at: piece) }
        let bytes = (try? fm.attributesOfItem(atPath: piece.path)[.size] as? Int64) ?? 0
        guard bytes >= LendParts.least || at + bytes == of, bytes > 0 else { throw Refusal(.bad, "That part of the song is too small.") }
        guard tickets.contains(where: { $0.id == id }) else { throw Refusal(.gone, "Nobody's waiting for that song any more.") }
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let place = folder.appending(path: "\(at)-\(bytes)")
            try? fm.removeItem(at: place)
            try fm.moveItem(at: piece, to: place)
        } catch {
            log("lend: \(error.localizedDescription)")
            throw Refusal(.full, "The server couldn't write the file.")
        }
        var there: Int64 = 0, all: [URL] = []
        for part in parts(id, version) where part.at == there {
            all.append(folder.appending(path: "\(part.at)-\(part.bytes)"))
            there += part.bytes
        }
        guard there == of, joining.insert(id).inserted else { return nil }
        let whole = root.appending(path: ".incoming/\(UUID().uuidString)"), files = all
        let made = await Task.detached { () -> Bool in
            do {
                try Data().write(to: whole)
                let out = try FileHandle(forWritingTo: whole)
                defer { try? out.close() }
                for file in files {
                    let from = try FileHandle(forReadingFrom: file)
                    defer { try? from.close() }
                    while let chunk = try from.read(upToCount: 1 << 20), !chunk.isEmpty { try out.write(contentsOf: chunk) }
                }
                return true
            } catch {
                try? FileManager.default.removeItem(at: whole)
                log("lend: \(error.localizedDescription)")
                return false
            }
        }.value
        guard made else {
            joining.remove(id)
            throw Refusal(.full, "The server couldn't write the file.")
        }
        return whole
    }

    /// Its pieces were put together, whatever became of that.
    func joined(_ id: String) { joining.remove(id) }

    /// Its pieces go, all but those of one version.
    func clear(_ id: String, but version: String? = nil) {
        if version == nil { joining.remove(id) }
        let fm = FileManager.default, incoming = root.appending(path: ".incoming")
        for name in (try? fm.contentsOfDirectory(atPath: incoming.path)) ?? [] where name.hasPrefix(id + "-") && name != version.map({ "\(id)-\($0)" }) {
            try? fm.removeItem(at: incoming.appending(path: name))
        }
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

    struct Arrived {
        var ticket: String
        var to: [String]
        var parcel: String?
        /// How many songs of that are still to come.
        var coming = 0
    }

    /// The song is here, whole. It goes to everyone who needs it, whichever ticket they wait with. Answers with those, the one it
    /// came for first.
    func take(_ file: URL, named name: String, for id: String, from user: String) async throws -> [Arrived] {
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
        (ticket.passing, ticket.hearing) = (now.passing, now.hearing) // sent for good while this was read
        let picture = root.appending(path: ".incoming/\(id).jpg"), cover = fm.fileExists(atPath: picture.path) ? picture : nil
        for person in ticket.to {
            guard put(named, as: given, cover, in: folder(person).appending(path: id), called: ticket.song, from: ticket.from,
                      passing: ticket.passing == true ? Passing(hearing: Set([ticket.hearing?[person]].compactMap { $0 })) : nil) else {
                throw Refusal(.full, "The server couldn't write the file.")
            }
            await catalog.lentChanged(person)
        }
        var done = [Arrived(ticket: id, to: ticket.to, parcel: ticket.parcel)]
        for other in tickets where other.id != id && other.from == user && Self.bare(other.song) == Self.bare(ticket.song) {
            let to = other.to.filter(circle.others.contains)
            guard !to.isEmpty, to.allSatisfy({ person in
                put(named, as: given, cover, in: folder(person).appending(path: other.id), called: other.song, from: user,
                    passing: other.passing == true ? Passing(hearing: Set([other.hearing?[person]].compactMap { $0 })) : nil)
            }) else { continue }
            done.append(Arrived(ticket: other.id, to: to, parcel: other.parcel))
        }
        try? fm.removeItem(at: picture)
        let gone = Set(done.map(\.ticket))
        tickets.removeAll { gone.contains($0.id) }
        for i in done.indices {
            done[i].coming = done[i].parcel.map(coming) ?? 0
            if i > 0 { for person in done[i].to { await catalog.lentChanged(person) } }
        }
        return done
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

    /// What was only for hearing it together goes a while after that's over, whatever else they've gone on to and also when they
    /// play it again. `hearing`: what they're in now.
    func clearPassing(for user: String, hearing: Set<Hearing>) async {
        let fm = FileManager.default, cutoff = now() - Self.grace
        // From before it was noted what for: as long as they're in anything.
        func isOn(_ what: some Collection<Hearing>) -> Bool { what.isEmpty ? !hearing.isEmpty : what.contains(where: hearing.contains) }
        var went = false
        for loan in (try? fm.contentsOfDirectory(at: folder(user), includingPropertiesForKeys: nil)) ?? [] {
            guard var passing = passing(loan) else { continue }
            if isOn(passing.hearing) {
                guard passing.over != nil else { continue }
                passing.over = nil
            } else if let over = passing.over {
                guard over <= cutoff else { continue }
                try? fm.removeItem(at: loan)
                went = true
                continue
            } else { passing.over = now() }
            note(passing, on: loan)
        }
        if went { await catalog.lentChanged(user) }
        // On their way for nothing.
        let left = tickets.filter { !($0.passing == true && $0.made < cutoff && $0.to == [user] && !isOn([$0.hearing?[user]].compactMap { $0 })) }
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
            for loan in (try? fm.contentsOfDirectory(at: person, includingPropertiesForKeys: keys)) ?? [] where old(loan, half ? 3 : Self.limits.days) { try? fm.removeItem(at: loan) }
        }
        let cutoff = now() - Self.limits.open * 86400
        if tickets.contains(where: { $0.made < cutoff }) { tickets.removeAll { $0.made < cutoff } }
    }
}
