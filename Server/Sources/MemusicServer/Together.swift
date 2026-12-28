import Foundation
import MeMusicCore

/// Something one person gave another.
protocol Sent {
    var from: String { get }
    var to: String { get }
    /// Whoever sent it has left the server. A person is known by their name, and somebody else can be given it later.
    var gone: Bool? { get set }
}

extension Sent {
    /// Theirs to look at and take back.
    func isBy(_ user: String) -> Bool { from == user && gone != true }

    /// Theirs to keep.
    func isFor(_ circle: Social.Circle) -> Bool {
        to == circle.me && (gone == true ? circle.settings[to]?.hidden.contains(from) != true : circle.keeps(from: from))
    }
}

/// What people on the server make for each other (`/v1/social/together…`): shared playlists, song of the week, songs sent
/// with a note, and mixtapes. Who may see whom is Social's to say (`Social.circle`), asked at every request; songs are kept
/// by name and looked up in the catalogue of whoever is asking.
///
/// Someone who leaves Friends, or is taken off the server, leaves their playlists (one they made goes to whoever has been
/// in it longest), and what was on its way to them is thrown away. What they gave others stays theirs.
///
/// Kept in data: playlists.json, week.json, gifts.json, tapes.json, parcels.json and the mixtapes' voices in voices/. That
/// whoever is sent something can also play it is up to `Lending`. A field added to one of these later has to be optional:
/// a file from before it hasn't got it, and couldn't be read (`TogetherTests.filesAsTheyAreToday`).
actor Together {
    struct List: Codable {
        struct Song: Codable {
            var id: String
            var song: SongName
            var by: String
            var at: Double
        }
        var id: String
        var name: String
        /// Whoever made it first.
        var members: [String]
        var songs: [Song] = []
        var updated: Double
        var maker: String { members.first ?? "" }
    }

    struct Week: Codable {
        struct Round: Codable {
            var id: String
            /// By whoever put it in.
            var songs: [String: SongName]
            /// In the entries' ids, so nobody can work out from one whose it is.
            var secret: String?
            /// What each one said: the song's owner by who they said, for each who has guessed.
            var guesses: [String: [String: String]] = [:]
        }
        var now = Round(id: "w" + randomToken(8), songs: [:], secret: randomToken(16))
        var closes: Double = 0
        var last: Round?
        var points: [String: Int] = [:]
    }

    struct Note: Codable, Sent {
        var id: String
        var from: String
        var to: String
        var song: SongName
        var note: String?
        var sent: Double
        var opens: Double?
        var gone: Bool?
    }

    struct Tape: Codable, Sent {
        struct Song: Codable {
            var song: SongName
            var note: String?
            var voice = false
        }
        var id: String
        var from: String
        var to: String
        var title: String
        var ink: Int
        var minutes: Int
        var a: [Song]
        var b: [Song]
        /// Off: its voices are still coming, and nobody hears of it.
        var off = false
        var sent: Double
        var opened: Double?
        var heard: Double?
        var gone: Bool?
    }

    /// An album or a playlist, as it was when it was sent.
    struct Package: Codable, Sent {
        var id: String
        var from: String
        var to: String
        var title: String
        var artist: String?
        var album: Bool
        var note: String?
        var songs: [SongName]
        var sent: Double
        var opened: Double?
        var gone: Bool?
    }

    /// The most of each somebody can have going: of tapes and parcels, so many to one friend that wait to be opened, and
    /// `kept` in all.
    static let limits = (lists: 100, gifts: 50, tapes: 50, parcels: 50, kept: 500, years: 10.0)

    let social: Social
    let catalog: Catalog
    let lending: Lending
    let now: @Sendable () -> Double
    let calendar: Calendar
    let voices: URL
    private let files: (lists: JSONFile<[List]>, week: JSONFile<Week>, notes: JSONFile<[Note]>, tapes: JSONFile<[Tape]>)
    var lists: [List] { didSet { files.lists.save(lists) } }
    var week: Week { didSet { files.week.save(week) } }
    var notes: [Note] { didSet { files.notes.save(notes) } }
    var tapes: [Tape] { didSet { files.tapes.save(tapes) } }
    private let packed: JSONFile<[Package]>
    var parcels: [Package] { didSet { packed.save(parcels) } }

    init(config: ServerConfig, social: Social, catalog: Catalog, lending: Lending, now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }) {
        self.social = social
        self.catalog = catalog
        self.lending = lending
        self.now = now
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = .current
        self.calendar = calendar
        voices = config.data.appending(path: "voices")
        files = (JSONFile(url: config.data.appending(path: "playlists.json")), JSONFile(url: config.data.appending(path: "week.json")),
                 JSONFile(url: config.data.appending(path: "gifts.json")), JSONFile(url: config.data.appending(path: "tapes.json")))
        lists = files.lists.load() ?? []
        week = files.week.load() ?? Week()
        notes = files.notes.load() ?? []
        tapes = files.tapes.load() ?? []
        packed = JSONFile(url: config.data.appending(path: "parcels.json"))
        parcels = packed.load() ?? []
    }

    // MARK: Everything

    /// `GET /v1/social/together`.
    func everything(for user: String) async -> MeMusicCore.Together {
        let circle = await social.circle(of: user)
        guard circle.isIn else { return MeMusicCore.Together() }
        turn()
        let viewer = await social.viewer(for: user), t = now()
        let mine = lists.filter { $0.members.contains(user) }.sorted { $0.updated > $1.updated }
        var cards: [SharedPlaylist.Card] = [], packages: [Parcel] = []
        for (list, songs) in zip(mine, await found(mine.map { $0.songs.prefix(12).map(\.song) }, viewer, user)) { cards.append(card(list, circle, songs)) }
        // One from somebody they don't see any more isn't there; one that opens on a date isn't mentioned before it.
        let here = notes.filter { $0.isFor(circle) && ($0.opens ?? 0) <= t }.sorted { ($0.opens ?? $0.sent) < ($1.opens ?? $1.sent) }
        let songs = await lending.marked(await catalog.found(here.map(\.song), for: viewer), for: user)
        let theirs = parcels.filter { $0.isFor(circle) || $0.isBy(user) && circle.sees($0.to) }.sorted { $0.sent > $1.sent }
        for (one, songs) in zip(theirs, await found(theirs.map { Array($0.songs.prefix(4)) }, viewer, user)) { packages.append(await shown(one, songs)) }
        return MeMusicCore.Together(
            playlists: cards, week: await shown(week, for: circle, viewer),
            gifts: zip(here, songs).map { Gift(id: $0.id, from: $0.from, song: $1, note: $0.note, sent: $0.sent, opened: $0.opens) },
            sealed: notes.filter { $0.isBy(user) && ($0.opens ?? 0) > t }.sorted { $0.opens! < $1.opens! }.map { SealedGift(id: $0.id, to: $0.to, opens: $0.opens!) },
            tapes: await shown(tapes.filter(\.off), for: circle, viewer), parcels: packages)
    }

    /// The songs of several things, looked up in one go: this is asked for every few seconds, and what's kept only grows.
    private func found(_ groups: [[SongName]], _ viewer: Catalog.Viewer, _ user: String) async -> [[FoundSong]] {
        var all = await lending.marked(await catalog.found(groups.flatMap { $0 }, for: viewer), for: user)[...]
        return groups.map { group in
            defer { all = all.dropFirst(group.count) }
            return Array(all.prefix(group.count))
        }
    }

    // MARK: Who may

    /// Turned away unless they're in.
    func entered(_ user: String) async throws -> Social.Circle {
        let circle = await social.circle(of: user)
        guard circle.isIn else { throw Refusal(.forbidden, "You aren't sharing with the others on this server. Turn that on first.") }
        return circle
    }

    /// Someone they can send something to. Not saying which of the reasons it is: hidden, gone, or not taking any.
    func taking(_ name: String, _ circle: Social.Circle) throws {
        guard circle.gifts else { throw Refusal(.forbidden, "Turn on songs from friends first, so they can send you some too.") }
        guard circle.others.contains(name), circle.settings[name]?.gifts == true else {
            throw Refusal(.gone, "\(name) isn't taking songs.")
        }
    }

    /// Sent once more within this long, it's the same one: the phone didn't hear that it had come. Or it heard that it
    /// couldn't be saved, so it's written again before it's said to be there.
    static let again: Double = 120

    /// For one more to the same friend, by when each of those before was opened.
    private func room(_ opened: [Double?], _ waiting: Int) -> Bool { opened.count < Self.limits.kept && opened.count { $0 == nil } < waiting }

    static func clean(_ song: SongName) -> SongName? {
        guard let title = Social.line(song.title) else { return nil }
        return SongName(title: title, artist: Social.line(song.artist), album: Social.line(song.album),
                        seconds: song.seconds.flatMap { $0 > 0 && $0 <= 86400 ? $0 : nil }, track: song.track.flatMap { $0.utf8.count <= 64 ? $0 : nil })
    }

    static func named(_ song: SongName) throws -> SongName {
        guard let song = clean(song) else { throw Refusal(.bad, "That song has no name.") }
        return song
    }

    /// `POST /v1/social/playable`: yes for whatever they can play, also when they don't share their music. It decides what to send.
    func playable(_ body: PlayableRequest, for user: String) async throws -> [Bool] {
        try taking(body.to, try await entered(user))
        return await catalog.found(Array(body.songs.prefix(ParcelRequest.most)), for: await social.viewer(for: body.to)).map { $0.track != nil }
    }

    // MARK: Leaving

    /// Out of Friends, or off the `server` altogether. Safe to do twice.
    func left(_ user: String, server gone: Bool = false) {
        if lists.contains(where: { $0.members.contains(user) }) {
            lists = lists.compactMap { list in
                var list = list
                list.members.removeAll { $0 == user }
                return list.members.isEmpty ? nil : list
            }
        }
        week.now.songs[user] = nil
        week.last?.songs[user] = nil
        week.last?.guesses[user] = nil
        week.points[user] = nil
        // One to themselves waits for them until they're back.
        notes.removeAll { $0.to == user && ($0.from != user || gone) || $0.isBy(user) && $0.to != user && ($0.opens ?? 0) > now() }
        let taken = tapes.filter { $0.to == user || $0.isBy(user) && !$0.off }.map(\.id)
        if !taken.isEmpty { tapes.removeAll { taken.contains($0.id) } }
        taken.forEach(discard)
        parcels.removeAll { $0.to == user }
        guard gone else { return }
        func signed<Thing: Sent>(_ things: [Thing]) -> [Thing]? {
            guard things.contains(where: { $0.isBy(user) }) else { return nil }
            return things.map { thing in
                var thing = thing
                if thing.isBy(user) { thing.gone = true }
                return thing
            }
        }
        if let all = signed(notes) { notes = all }
        if let all = signed(tapes) { tapes = all }
        if let all = signed(parcels) { parcels = all }
        // Their songs stay on the playlists, as nobody's.
        if lists.contains(where: { $0.songs.contains { $0.by == user } }) {
            lists = lists.map { list in
                var list = list
                for i in list.songs.indices where list.songs[i].by == user { list.songs[i].by = "" }
                return list
            }
        }
    }

    /// Whether these two are in a playlist together.
    func share(_ a: String, _ b: String) -> Bool { lists.contains { $0.members.contains(a) && $0.members.contains(b) } }

    /// Every hour: a week that's over, mixtapes whose sender gave up half way through sending, and people who were taken off
    /// the server while it stopped half way. Answers with those.
    @discardableResult
    func tidy(_ everyone: Set<String>) -> [String] {
        turn()
        func ends(_ things: [any Sent]) -> [String] { things.flatMap { [$0.to] + ($0.gone == true ? [] : [$0.from]) } }
        let added = lists.flatMap { $0.songs.map(\.by) }.filter { !$0.isEmpty }
        let left = Set(lists.flatMap(\.members) + added + ends(notes) + ends(tapes) + ends(parcels) + week.now.songs.keys).subtracting(everyone).sorted()
        for name in left { self.left(name, server: true) }
        let stale = tapes.filter { !$0.off && $0.sent < now() - 86400 }.map(\.id)
        if !stale.isEmpty { tapes.removeAll { stale.contains($0.id) } }
        stale.forEach(discard)
        return left
    }

    /// What's waiting for people, by person: sent and not opened yet, or on a playlist they're in.
    func waitingSongs() -> [String: [SongName]] {
        var out: [String: [SongName]] = [:]
        for note in notes where note.to != note.from { out[note.to, default: []].append(note.song) }
        for one in parcels where one.opened == nil { out[one.to, default: []] += one.songs }
        for tape in tapes where tape.off && tape.heard == nil { out[tape.to, default: []] += (tape.a + tape.b).map(\.song) }
        for list in lists { for name in list.members { out[name, default: []] += list.songs.map(\.song) } }
        return out
    }

    /// The voices of a tape that's no longer written down. If that couldn't be saved, it's back after a restart, and needs them.
    func discard(_ tape: String) {
        guard Unsaved.now?.any != true else { return }
        try? FileManager.default.removeItem(at: voices.appending(path: tape))
    }
}

/// Those that are built on Friends, and what one of them doing something means for the others: whose phone rings, and what
/// happens when someone leaves.
struct Making: Sendable {
    let together: Together
    let air: Air
    let taste: Taste
    let lending: Lending
    let reports: Reports
    private let social: Social

    /// `settling`: so long after the start, phones that were on air haven't all said so again.
    init(config: ServerConfig, social: Social, catalog: Catalog, settling: Double = 0, now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }) {
        lending = Lending(config: config, social: social, catalog: catalog, now: now)
        together = Together(config: config, social: social, catalog: catalog, lending: lending, now: now)
        air = Air(social: social, catalog: catalog, lending: lending, settling: settling, now: now)
        taste = Taste(config: config, social: social, catalog: catalog, now: now)
        reports = Reports(config: config, social: social, now: now)
        self.social = social
    }

    // MARK: Sent, and whose phone hears of it

    func give(_ body: GiftRequest, from user: String) async throws {
        if let to = try await together.give(body, from: user) { await air.ring([to]) }
    }

    func pack(_ body: ParcelRequest, from user: String) async throws -> ParcelSent {
        let sent = try await together.pack(body, from: user)
        await air.ring([body.to])
        return sent
    }

    func step(_ step: String, _ tape: String, by user: String) async throws {
        if let to = try await together.step(step, tape, by: user) { await air.ring([to]) }
    }

    // MARK: Leaving, and upkeep

    func follow(_ social: Social) async {
        await social.whenChanged { [self] user, told in
            let shares = told ?? SocialSettings()
            if !shares.on || !shares.taste { await taste.forget(user) }
            if !shares.on || shares.paused { await air.off(user) }
            if told == nil { await reports.forget(user) }
            if !shares.on {
                await together.left(user, server: told == nil)
                await lending.forget(user)
            }
        }
    }

    /// Every hour.
    func tidy() async {
        for name in await together.tidy(await social.everyone()) { await lending.forget(name) }
        for (name, songs) in await together.waitingSongs() { await lending.keep(songs, for: name) }
        await lending.tidy()
    }

    /// Every few minutes: songs that were only for a jam, or for listening along, once that's over.
    func clearPassing() async {
        for name in await social.everyone() { await lending.clearPassing(for: name, hearing: await air.hearing(name)) }
    }

    /// `POST /v1/social/lend`. To whoever takes songs, is in a playlist with them, or hears the same thing right now.
    func lend(_ body: LendRequest, from user: String) async throws -> LendAnswer {
        let circle = try await together.entered(user)
        var to: [String] = []
        for name in Set(body.to.prefix(100)).sorted() where circle.others.contains(name) {
            var may = circle.gifts && circle.settings[name]?.gifts == true
            if !may { may = await together.share(user, name) }
            if !may { may = await air.together(user, name) }
            if may { to.append(name) }
        }
        guard !to.isEmpty else { throw Refusal(.gone, "They aren't taking songs.") }
        // One without a name keeps its place.
        let songs = body.songs.prefix(Lending.limits.songs).map { Together.clean($0) }, named = songs.compactMap { $0 }
        let passing = body.passing == true
        var hearing: [String: Hearing] = [:]
        if passing { for name in to { hearing[name] = await air.hearing(name, with: user) } }
        var lent = await lending.lend(named, to: to, from: user, passing: passing, hearing: hearing, exact: passing && body.exact == true)[...]
        // Some may have been there all along, only out of sight.
        await air.heard(more: to)
        let all = songs.map { $0 == nil ? nil : lent.popFirst() }
        return LendAnswer(tickets: all.map { $0?.ticket }, spare: all.map { $0?.spare ?? false })
    }

    /// A file came: whoever it's for can play it. Answers with the tickets it was good for.
    func took(_ file: URL, named name: String, for ticket: String, from user: String) async throws -> [String] {
        let done = try await lending.take(file, named: name, for: ticket, from: user)
        for one in done {
            await air.heard(more: one.to)
            // Of an album, once it's all there: not for every song.
            if one.parcel == nil || one.coming == 0 { await air.ring(one.to) }
        }
        return done.map(\.ticket)
    }
}

// MARK: - Shared playlists

extension Together {
    private func card(_ list: List, _ circle: Social.Circle, _ found: [FoundSong]) -> SharedPlaylist.Card {
        // One of each album, told apart by name too: a folder of all sorts holds songs from many.
        var fronts: [(album: String, name: String?, song: String)] = []
        for song in found where fronts.count < 4 {
            guard let album = song.albumID, let track = song.track, !fronts.contains(where: { $0.album == album && $0.name == song.album }) else { continue }
            fronts.append((album, song.album, track.id))
        }
        return SharedPlaylist.Card(id: list.id, name: list.name, maker: circle.sees(list.maker) ? list.maker : "", members: list.members.filter(circle.sees),
                                   songs: list.songs.count, covers: fronts.map(\.album), coverSongs: fronts.map(\.song), updated: list.updated)
    }

    /// The ones that aren't there yet, each once: by title and artist, however they're written. Another version is another song.
    private func new(_ songs: [SongName], beside had: [SongName] = []) -> [SongName] {
        func plain(_ s: String) -> String {
            let letters = s.lowercased().filter { $0.isLetter || $0.isNumber }
            return letters.isEmpty ? s : letters
        }
        func key(_ song: SongName) -> [String] { [plain(song.title), plain(song.artist ?? "")] }
        var seen = Set(had.map(key))
        return songs.compactMap(Self.clean).filter { seen.insert(key($0)).inserted }
    }

    private func place(_ id: String, _ user: String) throws -> Int {
        guard let i = lists.firstIndex(where: { $0.id == id && $0.members.contains(user) }) else { throw Refusal(.gone, "That playlist is gone.") }
        return i
    }

    /// `GET /v1/social/playlists/{id}`.
    func playlist(_ id: String, for user: String) async throws -> SharedPlaylist {
        let circle = try await entered(user), list = lists[try place(id, user)]
        let found = await lending.marked(await catalog.found(list.songs.map(\.song), for: await social.viewer(for: user)), for: user)
        return SharedPlaylist(card: card(list, circle, found),
                              entries: zip(list.songs, found).map { .init(id: $0.id, song: $1, by: circle.sees($0.by) ? $0.by : nil, at: $0.at) })
    }

    /// `POST /v1/social/playlists`.
    func make(_ body: SharedPlaylistRequest, by user: String) async throws -> SharedPlaylist {
        let circle = try await entered(user)
        guard let name = try Social.said(body.name, SharedPlaylist.nameLimit) else { throw Refusal(.bad, "Give it a name.") }
        guard lists.count(where: { $0.maker == user }) < Self.limits.lists else { throw Refusal(.tooMany, "That's a lot of playlists. Delete one first.") }
        var list = List(id: "s" + randomToken(10), name: name, members: [user], updated: now())
        for name in body.members where circle.others.contains(name) && !list.members.contains(name) { list.members.append(name) }
        let songs = new(Array(body.songs.prefix(SharedPlaylist.songLimit)))
        if let had = lists.first(where: { $0.maker == user && $0.name == name && $0.members == list.members && $0.songs.map(\.song) == songs && now() - $0.updated < Self.again }) {
            files.lists.save(lists)
            return try await playlist(had.id, for: user)
        }
        list.songs = songs.map { .init(id: randomToken(8), song: $0, by: user, at: now()) }
        lists.append(list)
        log("shared playlist \(list.id) made, for \(list.members.count)")
        return try await playlist(list.id, for: user)
    }

    /// `POST /v1/social/playlists/{id}/changes`.
    func change(_ id: String, _ changes: [SharedPlaylistChange], by user: String) async throws -> SharedPlaylist {
        let circle = try await entered(user), maker = await social.circle(of: lists[try place(id, user)].maker)
        var list = lists[try place(id, user)]
        for change in changes.prefix(500) {
            switch change.op {
            case "add":
                let room = max(0, SharedPlaylist.songLimit - list.songs.count)
                list.songs += new(change.songs ?? [], beside: list.songs.map(\.song)).prefix(room).map { .init(id: randomToken(8), song: $0, by: user, at: now()) }
            case "remove":
                guard let song = list.songs.first(where: { $0.id == change.entry }) else { continue }
                guard song.by == user || list.maker == user else {
                    throw Refusal(.forbidden, "Only \(circle.sees(song.by) ? song.by : "whoever added it")\(circle.sees(list.maker) && list.maker != song.by ? " and \(list.maker)" : "") can take that out.")
                }
                list.songs.removeAll { $0.id == song.id }
            case "move":
                guard let from = list.songs.firstIndex(where: { $0.id == change.entry }), change.before != change.entry else { continue }
                let song = list.songs.remove(at: from)
                list.songs.insert(song, at: change.before.flatMap { before in list.songs.firstIndex { $0.id == before } } ?? list.songs.count)
            case "rename":
                if let name = try Social.said(change.name, SharedPlaylist.nameLimit) { list.name = name }
            case "invite":
                guard let name = change.name, circle.others.contains(name), !list.members.contains(name) else { continue }
                // It's the maker's playlist: nobody they've hidden, or who hid them. Not saying that's why.
                guard list.maker == user || maker.others.contains(name) else { throw Refusal(.forbidden, "\(name) can't be brought into this one.") }
                list.members.append(name)
            case "expel":
                guard list.maker == user else { throw Refusal(.forbidden, "Only \(circle.sees(list.maker) ? list.maker : "whoever made it") can take people out.") }
                if let name = change.name, name != user { list.members.removeAll { $0 == name } }
            default: break // from a newer phone
            }
        }
        list.updated = now()
        // Nothing has come in between: this is all one step but for asking who's who, before the list was read.
        lists[try place(id, user)] = list
        return try await playlist(id, for: user)
    }

    /// `DELETE /v1/social/playlists/{id}`: gone for everyone when its maker does it, else they leave.
    func leave(_ id: String, _ user: String) throws {
        let i = try place(id, user)
        if lists[i].maker == user { lists.remove(at: i) } else { lists[i].members.removeAll { $0 == user } }
    }

    static func key(_ song: SongName) -> String { ServerPlaylists.key(song.title) + "|" + ServerPlaylists.key(song.artist ?? "") }
}

// MARK: - Song of the week

extension Together {
    /// Closes the week if it's over: Monday at midnight, by the server's clock and time zone. One nobody put anything in
    /// leaves the one before where it was.
    func turn() {
        let t = now()
        guard week.closes <= t else { return }
        var next = week
        if next.closes > 0, !next.now.songs.isEmpty {
            next.last = next.now
            next.now = .init(id: "w" + randomToken(8), songs: [:], secret: randomToken(16))
        }
        let date = Date(timeIntervalSince1970: t), start = calendar.dateInterval(of: .weekOfYear, for: date)?.start ?? date
        next.closes = (calendar.date(byAdding: .weekOfYear, value: 1, to: start) ?? date.addingTimeInterval(7 * 86400)).timeIntervalSince1970
        week = next
    }

    /// The songs of others in a round that someone sees.
    private func others(_ round: Week.Round, _ circle: Social.Circle) -> [String] { round.songs.keys.filter { $0 != circle.me && circle.sees($0) } }

    /// The entry's id: says nothing about whose it is, and stays the same.
    private static func entry(_ round: Week.Round, _ user: String) -> String { stableID("e", [round.id, round.secret, user].compactMap { $0 }.joined(separator: "|")) }

    fileprivate func shown(_ week: Week, for circle: Social.Circle, _ viewer: Catalog.Viewer) async -> SongWeek {
        let me = circle.me
        var out = SongWeek(closes: week.closes, players: week.now.songs.keys.filter(circle.sees).sorted())
        if let mine = week.now.songs[me] { out.mine = await catalog.found([mine], for: viewer).first }
        out.scores = week.points.filter { circle.sees($0.key) && $0.value > 0 }.map { .init(user: $0.key, points: $0.value) }.sorted { ($1.points, $0.user) < ($0.points, $1.user) }
        guard let last = week.last else { return out }
        let others = others(last, circle), whose = (others + (last.songs[me] == nil ? [] : [me])).sorted { Self.entry(last, $0) < Self.entry(last, $1) }
        guard !whose.isEmpty else { return out }
        let guesses = last.guesses[me], told = guesses != nil || others.count < 2
        let songs = await catalog.found(whose.map { last.songs[$0]! }, for: viewer)
        out.last = .init(id: last.id, songs: zip(whose, songs).map { user, song in
            let id = Self.entry(last, user)
            return .init(id: id, song: song, by: told || user == me ? user : nil, guess: guesses?[user])
        }, people: others.sorted(), told: told)
        return out
    }

    /// `PUT` and `DELETE /v1/social/week`.
    func nominate(_ song: SongName?, by user: String) async throws {
        _ = try await entered(user)
        turn()
        week.now.songs[user] = try song.map(Self.named)
    }

    /// `POST /v1/social/week/guesses`. Counted once; a point for each that's right.
    func guess(_ body: WeekGuesses, by user: String) async throws {
        let circle = try await entered(user)
        turn()
        guard let last = week.last, last.id == body.round else { throw Refusal(.gone, "That week is over.") }
        let others = others(last, circle)
        guard last.guesses[user] == nil, others.count > 1 else { return }
        var said: [String: String] = [:]
        for whose in others { if let name = body.who[Self.entry(last, whose)], others.contains(name) { said[whose] = name } }
        week.last?.guesses[user] = said
        let right = said.count { $0.key == $0.value }
        if right > 0 { week.points[user, default: 0] += right }
    }
}

// MARK: - A song with a note

extension Together {
    /// `POST /v1/social/gifts`. Whoever is to hear of it now: one with a date isn't news before it.
    func give(_ body: GiftRequest, from user: String) async throws -> String? {
        let circle = try await entered(user), t = now()
        let song = try Self.named(body.song), opens = body.opens.flatMap { $0 > t ? $0 : nil }
        if body.to == user {
            guard opens != nil else { throw Refusal(.bad, "One to yourself needs a date to open on.") }
        } else {
            try taking(body.to, circle)
        }
        if let opens, opens > t + Self.limits.years * 366 * 86400 { throw Refusal(.bad, "That's too far away.") }
        guard notes.count(where: { $0.from == user && $0.to == body.to }) < Self.limits.gifts else {
            throw Refusal(.tooMany, "\(body.to == user ? "You have" : "\(body.to) has") plenty waiting already.")
        }
        let note = try Social.said(body.note, GiftRequest.noteLimit)
        guard !notes.contains(where: { $0.from == user && $0.to == body.to && $0.song == song && $0.note == note && $0.opens == opens && t - $0.sent < Self.again }) else {
            files.notes.save(notes)
            return nil
        }
        notes.append(Note(id: "g" + randomToken(10), from: user, to: body.to, song: song, note: note, sent: t, opens: opens))
        return opens == nil ? body.to : nil
    }

    /// Songs, wrapped mixtapes, albums and playlists that wait for them.
    func waiting(for user: String) -> Int {
        let t = now()
        return parcels.count { $0.to == user && $0.opened == nil } + notes.count { $0.to == user && ($0.opens ?? 0) <= t } + tapes.count { $0.to == user && $0.off && $0.opened == nil }
    }

    /// `DELETE /v1/social/gifts/{id}`: put away by whoever got it, or taken back before its date by whoever sent it.
    func putAway(_ id: String, _ user: String) throws {
        let t = now()
        guard let i = notes.firstIndex(where: { n in n.id == id && ((n.opens ?? 0) <= t ? n.to == user : n.isBy(user)) }) else {
            throw Refusal(.gone, "That's gone.")
        }
        notes.remove(at: i)
    }
}

// MARK: - An album or a playlist

extension Together {
    fileprivate func shown(_ one: Package, _ songs: [FoundSong]) async -> Parcel {
        Parcel(id: one.id, from: one.from, to: one.to, title: one.title, artist: one.artist, album: one.album, note: one.note, sent: one.sent, opened: one.opened,
               count: one.songs.count, coming: await lending.coming(one.id), songs: songs)
    }

    /// `POST /v1/social/parcels`.
    func pack(_ body: ParcelRequest, from user: String) async throws -> ParcelSent {
        try taking(body.to, try await entered(user))
        let songs = body.songs.prefix(Lending.limits.songs).map(Self.clean), named = songs.compactMap { $0 }
        guard !named.isEmpty else { throw Refusal(.bad, "There's nothing on it.") }
        guard room(parcels.filter { $0.isBy(user) && $0.to == body.to }.map(\.opened), Self.limits.parcels) else { throw Refusal(.tooMany, "\(body.to) has plenty from you already.") }
        let note = try Social.said(body.note, GiftRequest.noteLimit), t = now()
        // An album is called what it's called; a playlist, what they call it.
        let title = body.album ? Social.line(body.title, 100) : try Social.said(body.title, 100)
        let had = parcels.first { $0.from == user && $0.to == body.to && $0.songs == named && $0.note == note && $0.opened == nil && t - $0.sent < Self.again }
        let id = had?.id ?? "b" + randomToken(10)
        // Written down before the wait, so the same one again finds it.
        if had == nil {
            parcels.append(Package(id: id, from: user, to: body.to, title: title ?? "Songs", artist: Social.line(body.artist, 100), album: body.album,
                                   note: note, songs: named, sent: t))
        } else {
            packed.save(parcels)
        }
        var tickets = await lending.lend(named, to: [body.to], from: user, parcel: id).map(\.ticket)[...]
        return ParcelSent(id: id, tickets: songs.map { $0 == nil ? nil : tickets.popFirst() ?? nil })
    }

    private func parcel(_ id: String, _ user: String) async throws -> Int {
        let circle = try await entered(user)
        guard let i = parcels.firstIndex(where: { $0.id == id && ($0.isFor(circle) || $0.isBy(user) && circle.sees($0.to)) }) else {
            throw Refusal(.gone, "That's gone.")
        }
        return i
    }

    /// `GET /v1/social/parcels/{id}`.
    func parcel(_ id: String, for user: String) async throws -> Parcel {
        let one = parcels[try await parcel(id, user)]
        return await shown(one, await found([one.songs], await social.viewer(for: user), user)[0])
    }

    /// `POST …/{id}/open`, by the one it's for.
    func opened(_ id: String, by user: String) async throws {
        let i = try await parcel(id, user)
        if parcels[i].to == user, parcels[i].opened == nil { parcels[i].opened = now() }
    }

    /// `DELETE …/{id}`, by either. What was lent with it goes in its own time.
    func unpack(_ id: String, by user: String) async throws {
        parcels.remove(at: try await parcel(id, user))
        await lending.drop(parcel: id)
    }
}

// MARK: - Mixtapes

extension Together {
    fileprivate func shown(_ tapes: [Tape], for circle: Social.Circle, _ viewer: Catalog.Viewer) async -> [Mixtape] {
        let here = tapes.filter { $0.isBy(circle.me) ? circle.sees($0.to) : $0.off && $0.isFor(circle) }.sorted { $0.sent > $1.sent }
        // Wrapped: that there is one, and who from.
        func open(_ tape: Tape) -> Bool { tape.opened != nil || tape.isBy(circle.me) }
        let songs = await found(here.map { open($0) ? ($0.a + $0.b).map(\.song) : [] }, viewer, circle.me)
        return zip(here, songs).map { tape, songs in
            var one = Mixtape(id: tape.id, from: tape.from, to: tape.to, title: tape.title, ink: tape.ink, minutes: tape.minutes,
                              sent: tape.sent, opened: tape.opened, heard: tape.heard)
            if open(tape) {
                func side(_ side: [Tape.Song], _ songs: some Sequence<FoundSong>) -> [Mixtape.Song] { zip(side, songs).map { .init(song: $1, note: $0.note, voice: $0.voice) } }
                one.a = side(tape.a, songs.prefix(tape.a.count))
                one.b = side(tape.b, songs.dropFirst(tape.a.count))
            }
            return one
        }
    }

    /// `POST /v1/social/tapes`: written down, and not sent until its voices are here.
    func tape(_ body: MixtapeRequest, from user: String) async throws -> Mixtape {
        let circle = try await entered(user)
        try taking(body.to, circle)
        guard !body.a.isEmpty || !body.b.isEmpty else { throw Refusal(.bad, "There's nothing on it yet.") }
        guard room(tapes.filter { $0.isBy(user) && $0.to == body.to }.map(\.opened), Self.limits.tapes) else { throw Refusal(.tooMany, "\(body.to) has plenty of your tapes.") }
        func side(_ songs: [MixtapeRequest.Song]) throws -> [Tape.Song] {
            try songs.prefix(60).map { .init(song: try Self.named($0.song), note: try Social.said($0.note, Mixtape.noteLimit)) }
        }
        let tape = Tape(id: "t" + randomToken(10), from: user, to: body.to, title: try Social.said(body.title, Mixtape.titleLimit) ?? "Mixtape", ink: abs(body.ink % 100),
                        minutes: body.minutes == 90 ? 90 : 60, a: try side(body.a), b: try side(body.b), sent: now())
        tapes.append(tape)
        return try await mixtape(tape.id, for: user)
    }

    func mixtape(_ id: String, for user: String) async throws -> Mixtape {
        let circle = try await entered(user)
        guard let tape = tapes.first(where: { $0.id == id }),
              let one = await shown([tape], for: circle, await social.viewer(for: user)).first else { throw Refusal(.gone, "That tape is gone.") }
        return one
    }

    private func index(_ id: String, _ mine: (Tape) -> Bool) throws -> Int {
        guard let i = tapes.firstIndex(where: { $0.id == id && mine($0) }) else { throw Refusal(.gone, "That tape is gone.") }
        return i
    }

    /// "a0", "b11": the side, and which song on it.
    private static func spot(_ text: String) -> (side: Character, n: Int)? {
        guard let side = text.first, "ab".contains(side), let n = Int(text.dropFirst()), n >= 0, n < 60, text == "\(side)\(n)" else { return nil }
        return (side, n)
    }

    /// `PUT /v1/social/tapes/{id}/voices/{spot}`: an m4a, while it hasn't been sent.
    func voice(_ data: Data, _ spot: String, on id: String, by user: String) throws {
        let i = try index(id) { $0.isBy(user) && !$0.off }
        guard let at = Self.spot(spot), at.n < (at.side == "a" ? tapes[i].a : tapes[i].b).count else { throw Refusal(.gone, "There's no song there.") }
        // What every m4a starts with, after its length. Nothing else is kept, so nothing else is ever handed out.
        guard data.count <= Mixtape.voiceBytes, data.count > 12, data.dropFirst(4).prefix(4).elementsEqual("ftyp".utf8) else {
            throw Refusal(.bad, "That recording can't be used.")
        }
        let folder = voices.appending(path: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: folder.appending(path: "\(at.side)\(at.n).m4a"), options: .atomic)
        if at.side == "a" { tapes[i].a[at.n].voice = true } else { tapes[i].b[at.n].voice = true }
    }

    /// `GET …/voices/{spot}`: for whoever made it, and whoever it's for once it's open.
    func voiceFile(_ spot: String, on id: String, for user: String) async throws -> URL {
        let circle = try await entered(user)
        let tape = tapes[try index(id) { $0.isBy(user) || $0.off && $0.opened != nil && $0.isFor(circle) }]
        guard let at = Self.spot(spot) else { throw Refusal(.gone) }
        let file = voices.appending(path: "\(tape.id)/\(at.side)\(at.n).m4a")
        guard FileManager.default.fileExists(atPath: file.path) else { throw Refusal(.gone, "There's no voice there.") }
        return file
    }

    /// `POST …/{id}/send`, `/open` and `/heard`.
    /// Whoever is to hear of it, if somebody is.
    func step(_ step: String, _ id: String, by user: String) async throws -> String? {
        let circle = try await entered(user)
        switch step {
        case "send":
            let i = try index(id) { $0.isBy(user) }
            try taking(tapes[i].to, circle)
            guard !tapes[i].off else {
                files.tapes.save(tapes)
                return nil
            }
            tapes[i].off = true
            tapes[i].sent = now()
            log("mixtape \(id) sent")
            return tapes[i].to
        case "open", "heard":
            let i = try index(id) { $0.off && $0.isFor(circle) }
            if tapes[i].opened == nil { tapes[i].opened = now() }
            if step == "heard", tapes[i].heard == nil { tapes[i].heard = now() }
            return nil
        default: throw Refusal(.gone)
        }
    }

    /// `DELETE /v1/social/tapes/{id}`: by either of the two, for both.
    func bin(_ id: String, by user: String) throws {
        let i = try index(id) { $0.isBy(user) || $0.to == user && $0.off }
        tapes.remove(at: i)
        discard(id)
    }
}
