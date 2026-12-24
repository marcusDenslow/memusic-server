import Foundation
import MeMusicCore

/// The people on the server, to each other (`/v1/social…`): what friends are playing, everyone's pick, +1s on requests,
/// and who may see whose music. Off for everyone until they turn it on for themselves.
///
/// Who sees whom is decided here and nowhere else (`sees`): both are on the server, both are in, and neither has the
/// other hidden. It goes both ways. Everything handed out goes through it at the moment it's asked for, so switching
/// something off or hiding someone counts from the next answer. The one asking is never told why something isn't there:
/// a hidden person, one who isn't in and one who doesn't exist all look the same.
///
/// Kept in data/social.json: settings, each person's last ten plays and pick, +1s by request, and who has played
/// something on an album somebody brought; and in data/pictures/ a picture of each. What someone is playing now is only in
/// memory. Switching something off deletes what was kept for it.
actor Social {
    /// A song someone played, as their phone told it.
    struct Play: Codable, Hashable, Sendable {
        var title: String
        var artist: String?
        var album: String?
        var seconds: Double?
        var at: Double
        var track: String?
    }

    struct Pick: Codable, Sendable {
        var album: String
        var title: String
        var artist: String?
        var year: String?
        var note: String?
        var at: Double
    }

    struct Person: Codable {
        var settings = SocialSettings()
        /// When their plays were last switched on, or a private session ended: nothing heard before this counts, however
        /// late their phone tells of it.
        var since: Double = 0
        /// Newest first, `plays` at most.
        var plays: [Play] = []
        var pick: Pick?
        /// Their picture is pictures/<this>.jpg. A new one gets a new name, so a phone knows to ask for it.
        var picture: String?

        /// Their plays go to the others.
        var telling: Bool { settings.on && settings.activity && !settings.paused }
    }

    /// The +1s on one request, and whose request it is.
    struct Votes: Codable {
        var user: String
        var by: [String] = []
        /// Those of them who want one of their own rather than this one's copy (`KeepRule`).
        var own: [String]?
    }

    /// Someone who gets a request that's ready, and whether as one of their own.
    struct Taker: Sendable, Equatable {
        var user: String
        var own = false
    }

    /// Who has played something on an album, and when last; its folder, to tell when it's gone, and since when it is.
    struct Listeners: Codable {
        var folder: String
        var last: [String: Double] = [:]
        var missing: Double?
    }

    private struct Saved: Codable {
        var people: [String: Person] = [:]
        var votes: [String: Votes] = [:]
        var listeners: [String: Listeners] = [:]
    }

    /// How many plays are kept of each person.
    static let plays = 10
    /// How far ahead a phone's clock may be, and how late a play made offline may come.
    static let ahead: Double = 5 * 60
    static let late: Double = 14 * 86400
    /// A phone says every minute that it's still playing. Not heard from for this long, it isn't: closed, out of reach.
    static let unheard: Double = 150
    /// The most names someone can hide, and how long one is (a user's name is 40 at most).
    static let hiddenLimit = 100
    static let nameLimit = 40

    private let auth: Auth
    /// Whether everyone may keep everything: part of what somebody sees (`viewer`).
    nonisolated let keeping: Keeping
    private let now: @Sendable () -> Double
    private let store: JSONFile<Saved>
    private let pictures: URL
    private var saved: Saved
    private var playing: [String: (play: Play, until: Double)] = [:]

    init(config: ServerConfig, auth: Auth, now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }) {
        self.auth = auth
        self.now = now
        keeping = Keeping(config: config)
        store = JSONFile(url: config.data.appending(path: "social.json"))
        pictures = config.data.appending(path: "pictures")
        saved = store.load() ?? Saved()
    }

    // MARK: Who sees whom

    private func settings(_ user: String) -> SocialSettings { saved.people[user]?.settings ?? SocialSettings() }

    /// `names`: everyone on the server now (`Auth.names`).
    private func sees(_ a: String, _ b: String, _ names: Set<String>) -> Bool {
        let one = settings(a), other = settings(b)
        return names.contains(a) && names.contains(b) && one.on && other.on && !one.hidden.contains(b) && !other.hidden.contains(a)
    }

    /// Someone and the people they see, for what's built on Friends (`Together`, `Air`, `Taste`). Asked for each time:
    /// who sees whom can have changed since.
    struct Circle: Sendable {
        var me: String
        var isIn: Bool
        /// The others they see, who see them.
        var others: Set<String>
        var settings: [String: SocialSettings]
        /// Not to be seen even by what they gave: still in and hidden from each other, or they hid this one before leaving.
        var closed: Set<String>

        /// What somebody gave them is theirs to keep, also when whoever gave it has left Friends or the server.
        func keeps(from name: String) -> Bool { sees(name) || !closed.contains(name) && settings[me]?.hidden.contains(name) != true }
        func sees(_ name: String) -> Bool { name == me || others.contains(name) }
        var gifts: Bool { settings[me]?.gifts == true }
    }

    func circle(of user: String) async -> Circle {
        let names = await auth.names, others = names.filter { $0 != user && sees(user, $0, names) }
        var known = Dictionary(uniqueKeysWithValues: others.map { ($0, settings($0)) })
        known[user] = settings(user)
        return Circle(me: user, isIn: names.contains(user) && settings(user).on, others: Set(others), settings: known,
                      closed: names.filter { $0 != user && !others.contains($0) && (settings($0).on || settings($0).hidden.contains(user)) })
    }

    /// Whose music someone sees, and whose name on it. The one place this is made: for every route, for everyone's
    /// playlists when something is deleted, and for Retention.
    func viewer(for user: String) async -> Catalog.Viewer {
        let owner = await auth.owner, names = await auth.names
        // `sees` holds for oneself too, once in: their own name goes on their own albums the same way.
        let sharing = names.filter { sees(user, $0, names) && settings($0).music }
        // Two names can come to one folder ("A:B" and "A-B", or by case alone on some disks): it's shared once both do.
        func folder(_ name: String) -> String { fileSafe(name).lowercased() }
        let closed = Set(names.filter { $0 != owner && !sharing.contains($0) }.map(folder))
        return Catalog.Viewer(own: user == owner ? nil : user, streams: user, owner: owner,
                              friends: sharing.filter { $0 != user && $0 != owner && !closed.contains(folder($0)) }.sorted(), named: sharing, lent: user,
                              keepsAll: keeping.everyone)
    }

    // MARK: Settings

    /// Told what someone shares from now on, when it's changed; nil once they're off the server.
    private var onChange: (@Sendable (String, SocialSettings?) async -> Void)?
    func whenChanged(_ action: @escaping @Sendable (String, SocialSettings?) async -> Void) { onChange = action }

    /// Everyone on the server, in Friends or not.
    func everyone() async -> Set<String> { await auth.names }

    /// `PUT /v1/social/settings`. Whatever is off afterwards has nothing kept for it.
    func set(_ new: SocialSettings, unsaid: [ToldSettings.Switch] = [], for user: String) async {
        // Taken off the server while asking: nothing of theirs is written down again.
        guard await auth.names.contains(user) else { return }
        var person = saved.people[user] ?? Person(), new = new
        for key in unsaid { new[keyPath: key] = person.settings[keyPath: key] }
        let told = person.telling
        if person.settings.on != new.on { log("social: \(user) is \(new.on ? "in" : "out")") }
        person.settings = new
        person.settings.hidden = Self.hidden(new.hidden, by: user)
        if person.telling, !told { person.since = now() }
        if !person.telling { playing[user] = nil }
        if !new.on || !new.activity {
            person.plays = []
            forgetListener(user)
        }
        if !new.on || !new.requests { saved.votes = saved.votes.filter { $0.value.user != user } }
        let picture = new.on ? nil : person.picture
        if !new.on {
            person.pick = nil
            person.picture = nil
            takeBackVotes(of: user)
        }
        saved.people[user] = person
        store.save(saved)
        discard(picture)
        await onChange?(user, new)
    }

    /// Taken off the server: everything of theirs goes, settings too, so someone invited later under the same name
    /// starts from off. The others keep the name hidden if they had.
    func forget(_ user: String) async {
        let picture = saved.people[user]?.picture
        saved.people[user] = nil
        playing[user] = nil
        saved.votes = saved.votes.filter { $0.value.user != user }
        takeBackVotes(of: user)
        forgetListener(user)
        store.save(saved)
        discard(picture)
        await onChange?(user, nil)
    }

    private func takeBackVotes(of user: String) {
        for id in saved.votes.keys { saved.votes[id]?.by.removeAll { $0 == user } }
        saved.votes = saved.votes.filter { !$0.value.by.isEmpty }
    }

    private func forgetListener(_ user: String) {
        for id in saved.listeners.keys { saved.listeners[id]?.last[user] = nil }
        saved.listeners = saved.listeners.filter { !$0.value.last.isEmpty }
    }

    /// As given, whether or not there's anyone called that: the answer must not tell. Cut by characters alone, as a name
    /// is when someone joins: one cut any shorter would never match, and hide nobody.
    private static func hidden(_ names: [String], by user: String) -> [String] {
        var seen: Set<String> = [user]
        let clean = names.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(nameLimit)).trimmingCharacters(in: .whitespacesAndNewlines) }
        return Array(clean.filter { !$0.isEmpty && seen.insert($0).inserted }.prefix(hiddenLimit))
    }

    /// Picks and +1s are for people who are in.
    private func mustBeIn(_ user: String, _ names: Set<String>) throws {
        guard names.contains(user), settings(user).on else {
            throw Refusal(.forbidden, "You aren't sharing with the others on this server. Turn that on first.")
        }
    }

    // MARK: Pictures

    /// `PUT /v1/social/picture`: theirs from now on, in place of the one before. `DELETE` (nil) takes it down.
    func picture(_ jpeg: Data?, of user: String) async throws {
        try mustBeIn(user, await auth.names)
        var name: String?
        if let jpeg {
            // What every JPEG starts with. Nothing else is kept, so nothing else is ever handed out.
            guard jpeg.count <= SocialPerson.pictureBytes, jpeg.starts(with: [0xFF, 0xD8, 0xFF]) else {
                throw Refusal(.bad, "That picture can't be used.")
            }
            let new = UUID().uuidString.lowercased()
            try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
            try jpeg.write(to: file(new), options: .atomic)
            name = new
        }
        let old = saved.people[user]?.picture
        saved.people[user]?.picture = name
        store.save(saved)
        discard(old)
    }

    /// `GET /v1/social/people/{name}/picture`: for whoever sees them. No picture, nobody by that name and somebody hidden
    /// are all the same answer.
    func pictureFile(of name: String, for user: String) async throws -> URL {
        guard sees(user, name, await auth.names), let picture = saved.people[name]?.picture, FileManager.default.fileExists(atPath: file(picture).path) else {
            throw Refusal(.gone, "There's no picture there.")
        }
        return file(picture)
    }

    private func file(_ picture: String) -> URL { pictures.appending(path: "\(picture).jpg") }

    /// One that's no longer written down. If that couldn't be saved, it's back after a restart, and needs its file.
    private func discard(_ picture: String?) {
        if let picture, Unsaved.now?.any != true { try? FileManager.default.removeItem(at: file(picture)) }
    }

    // MARK: Plays

    /// `POST /v1/social/listens`: kept if they share their plays, dropped without a word if not.
    func listen(_ body: SocialListen, from user: String, catalog: Catalog) async {
        let t = now()
        guard saved.people[user]?.telling == true, body.at <= t + Self.ahead, body.at >= t - Self.late,
              let title = Self.line(body.title) else { return }
        // A length nobody's song has is no length.
        let seconds = body.seconds.flatMap { $0 > 0 && $0 <= 86400 ? $0 : nil }
        var play = Play(title: title, artist: Self.line(body.artist), album: Self.line(body.album), seconds: seconds, at: body.at,
                        track: body.track.flatMap { $0.utf8.count <= 64 ? $0 : nil })
        switch body.state {
        case SocialListen.playing:
            // By this server's clock, not the phone's. Still the same song: it started when it was first told.
            play.at = current(user).flatMap { $0.title == play.title && $0.artist == play.artist ? $0.at : nil } ?? t
            playing[user] = (play, t + Self.unheard)
        case SocialListen.stopped:
            playing[user] = nil
        case SocialListen.played:
            guard play.at >= (saved.people[user]?.since ?? .infinity) else { return }
            keep(play, of: user)
            await mark(play, by: user, catalog: catalog)
        default:
            break // from a newer phone
        }
    }

    private func keep(_ play: Play, of user: String) {
        var plays = saved.people[user]?.plays ?? []
        // Told twice (the first answer never reached the phone).
        guard !plays.contains(where: { $0.title == play.title && $0.artist == play.artist && abs($0.at - play.at) < 1 }) else { return }
        plays.append(play)
        saved.people[user]?.plays = Array(plays.sorted { $0.at > $1.at }.prefix(Self.plays))
        store.save(saved)
    }

    /// An album somebody brought has one more listener: looked up in the listener's own catalogue, now, since later it
    /// may be gone from it.
    private func mark(_ play: Play, by user: String, catalog: Catalog) async {
        let place = await catalog.places(of: [play], for: await viewer(for: user))[play]
        // They may have switched it off while the catalogue was looking.
        guard let place, let folder = place.brought, let person = saved.people[user], person.telling, play.at >= person.since else { return }
        var album = saved.listeners[place.album] ?? Listeners(folder: folder)
        album.last[user] = max(album.last[user] ?? 0, play.at)
        saved.listeners[place.album] = album
        store.save(saved)
    }

    /// How many others have played something on this album since it came, of those whose plays the one asking may see.
    func listeners(of album: String, since: Double, for user: String) async -> Int {
        let names = await auth.names
        return (saved.listeners[album]?.last ?? [:]).filter { who, at in
            who != user && at >= since && settings(who).activity && sees(user, who, names)
        }.count
    }

    // MARK: Picks

    /// `PUT /v1/social/pick`. `album` as the one picking sees it; nil: they can't.
    func pick(_ album: CatalogAlbum?, note: String?, for user: String) async throws {
        try mustBeIn(user, await auth.names)
        guard let album else { throw Refusal(.gone, "That album is no longer on the server.") }
        guard album.playlist != true else { throw Refusal(.bad, "That's a playlist. Pick an album.") }
        guard album.loose != true else { throw Refusal(.bad, "That's a folder of songs. Pick an album.") }
        let note = try Self.said(note, PickRequest.noteLimit)
        saved.people[user]?.pick = Pick(album: album.id, title: album.title, artist: album.artist, year: album.year,
                                        note: note, at: now())
        store.save(saved)
    }

    func unpick(for user: String) async throws {
        try mustBeIn(user, await auth.names)
        saved.people[user]?.pick = nil
        store.save(saved)
    }

    // MARK: +1s

    /// A request its owner shares: not a playlist import's, not an upgrade of an album they have (there can be dozens),
    /// not one played from search, not one they got through someone else's, and not one that's arrived.
    private func shared(_ job: Job) -> Bool {
        guard let user = job.user else { return false }
        return settings(user).on && settings(user).requests && job.importID == nil && job.replaces == nil && job.stream != true
            && job.from == nil && job.state != .delivered
    }

    /// `PUT` (`on`) and `DELETE /v1/social/requests/{id}/vote`. One that isn't theirs to see is answered like one that
    /// doesn't exist. `own`: they want one of their own, not the copy this one got.
    func vote(_ id: String, _ on: Bool, by user: String, own: Bool = false, pipeline: Pipeline) async throws {
        let names = await auth.names, job = await pipeline.job(id, for: nil)
        try mustBeIn(user, names)
        if job?.user == user { throw Refusal(.bad, "That's your own request.") }
        // Taken back whatever has become of the request since.
        if !on, saved.votes[id]?.by.contains(user) == true {
            saved.votes[id]?.by.removeAll { $0 == user }
            saved.votes[id]?.own?.removeAll { $0 == user }
            if saved.votes[id]?.by.isEmpty == true { saved.votes[id] = nil }
            store.save(saved)
            await pipeline.unshare(id, from: user)
        }
        guard let job, let asked = job.user, shared(job), sees(user, asked, names) else {
            throw Refusal(.gone, "That request is gone.")
        }
        if on, saved.votes[id]?.by.contains(user) != true {
            var votes = saved.votes[id] ?? Votes(user: asked)
            votes.by.append(user)
            if own { votes.own = (votes.own ?? []) + [user] }
            saved.votes[id] = votes
            store.save(saved)
            // Here already, and only waiting for a phone: theirs too, now.
            if job.state == .ready { await pipeline.share(id, with: Taker(user: user, own: own)) }
        }
    }

    /// Who gets a request that has just come (`Pipeline.whenReady`): everyone whose +1 still counts, now. Not someone who
    /// has left, hides the one who asked or is hidden by them.
    func getting(_ job: Job) async -> [Taker] {
        let names = await auth.names, own = saved.votes[job.id]?.own ?? []
        return shared(job) ? wanting(job, names).map { Taker(user: $0, own: own.contains($0)) } : []
    }

    /// Asked for again after it couldn't be found: whoever wanted it still does.
    func carry(to job: Job, from jobs: [Job]) {
        guard let user = job.user else { return }
        func key(_ j: Job) -> String { "\(j.candidate.kind)|\(ServerPlaylists.key(j.candidate.title))|\(ServerPlaylists.key(j.candidate.artist ?? ""))" }
        for old in jobs where old.user == user && old.id != job.id && (old.state == .failed || old.state == .rejected) && key(old) == key(job) {
            guard let votes = saved.votes.removeValue(forKey: old.id) else { continue }
            let had = saved.votes[job.id]?.by ?? []
            let own = (saved.votes[job.id]?.own ?? []) + (votes.own ?? [])
            saved.votes[job.id] = Votes(user: user, by: had + votes.by.filter { !had.contains($0) }, own: own.isEmpty ? nil : own)
        }
        store.save(saved)
    }

    /// Who wants a request too. Someone hidden from the one who asked since doesn't count: neither sees anything of the
    /// other.
    private func wanting(_ job: Job, _ names: Set<String>) -> [String] {
        guard let user = job.user else { return [] }
        return (saved.votes[job.id]?.by ?? []).filter { sees(user, $0, names) }
    }

    /// `Job.votes`, for the one who asked and the server's owner: only ever in an answer, never in jobs.json.
    func counted(_ jobs: [Job]) async -> [Job] {
        let names = await auth.names
        return jobs.map { job in
            let votes = wanting(job, names).count
            guard votes > 0 else { return job }
            var job = job
            job.votes = votes
            return job
        }
    }

    // MARK: Everything, for one person

    /// `GET /v1/social`.
    func overview(for user: String, catalog: Catalog, pipeline: Pipeline) async -> SocialOverview {
        let names = await auth.names
        guard names.contains(user), settings(user).on else { return SocialOverview(me: user, settings: settings(user)) }
        let viewer = await viewer(for: user), jobs = await pipeline.jobs(for: nil)
        // What there is to look up in the catalogue, then the answer from how things stand after that.
        let mine = names.filter { sees(user, $0, names) }
        let places = await catalog.places(of: Set(mine.filter { $0 != user }.flatMap { [current($0)].compactMap { $0 } + told($0) }), for: viewer)
        let albums = await catalog.visible(Set(mine.compactMap { saved.people[$0]?.pick?.album }), for: viewer)

        var out = SocialOverview(me: user, settings: settings(user))
        let seen = names.filter { sees(user, $0, names) }
        func shown(_ play: Play) -> SocialPlay {
            SocialPlay(title: play.title, artist: play.artist, album: play.album, at: play.at, trackID: places[play]?.track,
                       albumID: places[play]?.album)
        }
        out.people = seen.filter { $0 != user }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { name in
            SocialPerson(name: name, playing: current(name).map(shown), recent: settings(name).activity ? told(name).map(shown) : nil,
                         gifts: settings(name).gifts ? true : nil, taste: settings(name).taste ? true : nil, picture: saved.people[name]?.picture)
        }
        out.picture = saved.people[user]?.picture
        out.picks = seen.compactMap { name in
            saved.people[name]?.pick.map {
                StaffPick(user: name, title: $0.title, artist: $0.artist, year: $0.year, note: $0.note, at: $0.at,
                          albumID: albums.contains($0.album) ? $0.album : nil)
            }
        }.sorted { ($1.at, $0.user) < ($0.at, $1.user) }
        out.requests = jobs.compactMap { job in
            guard let asked = job.user, seen.contains(asked), shared(job) else { return nil }
            let votes = wanting(job, names)
            // Only what was asked for: not which copy, where from, how far along or what went wrong.
            return SharedRequest(id: job.id, user: asked, title: job.candidate.title, artist: job.candidate.artist, kind: job.candidate.kind,
                                 state: job.state == .failed || job.state == .rejected ? SharedRequest.missing : SharedRequest.coming,
                                 created: job.created, votes: votes.count, voters: votes.filter(seen.contains).sorted(),
                                 voted: votes.contains(user))
        }.sorted { ($0.votes, $0.created) > ($1.votes, $1.created) }
        let called = await auth.called.filter { seen.contains($0.key) || $0.key == user }
        if !called.isEmpty { out.called = called }
        return out
    }

    /// What someone's playing now, if they tell.
    private func current(_ user: String) -> Play? { playing[user].flatMap { settings(user).activity && $0.until > now() ? $0.play : nil } }

    /// Their last plays, if they tell.
    private func told(_ user: String) -> [Play] { settings(user).activity ? saved.people[user]?.plays ?? [] : [] }

    // MARK: Housekeeping

    /// Every hour: +1s for requests that are gone, listeners of albums that are gone, and people who are.
    func tidy(pipeline: Pipeline) async {
        // Only what was there before looking: a +1 given meanwhile is for a request that's there.
        let voted = Set(saved.votes.keys), names = await auth.names
        let gone = voted.subtracting(await pipeline.jobs(for: nil).map(\.id))
        for id in gone { saved.votes[id] = nil }
        saved.listeners = saved.listeners.compactMapValues { album in
            var album = album
            return Provenance.gone(album.folder, since: &album.missing, now: now()) ? nil : album
        }
        store.save(saved)
        for user in saved.people.keys where !names.contains(user) { await forget(user) }
    }

    // MARK: Text from a phone

    /// One line, at most `limit` characters; nil when there's nothing in it.
    static func line(_ text: String?, _ limit: Int = 200) -> String? {
        let words = (text ?? "").split { c in c.isWhitespace || c.unicodeScalars.allSatisfy { $0.properties.generalCategory == .control } }
        return bounded(words.joined(separator: " "), limit).trimmingCharacters(in: .whitespaces).nilIfEmpty
    }

    /// The same, of what somebody wrote for the others to read: some words aren't passed on.
    static func said(_ text: String?, _ limit: Int = 200) throws -> String? {
        let line = line(text, limit)
        if let line, Words.areFoul(line) { throw Refusal(.bad, "Some of those words can't be sent here. Change them and try again.") }
        return line
    }

    /// Its first `limit` characters. One character can be any number of accents on a letter, so those are counted too.
    private static func bounded(_ text: String, _ limit: Int) -> String {
        String(String(text.prefix(limit)).unicodeScalars.prefix(limit * 12))
    }
}

/// Settings from a phone, and which it said nothing about: an older one doesn't know them, and mustn't switch them off.
struct ToldSettings: Decodable {
    typealias Switch = WritableKeyPath<SocialSettings, Bool> & Sendable
    var settings: SocialSettings
    var unsaid: [Switch] = []

    private enum Newer: String, CodingKey { case gifts, taste }

    init(from decoder: Decoder) throws {
        settings = try SocialSettings(from: decoder)
        let said = try decoder.container(keyedBy: Newer.self)
        if !said.contains(.gifts) { unsaid.append(\.gifts) }
        if !said.contains(.taste) { unsaid.append(\.taste) }
    }
}
