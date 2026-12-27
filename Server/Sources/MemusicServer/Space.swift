import Foundation
import MeMusicCore

/// How much of the server's disk music may take, all of it and each person's.
///
/// Two rules, and neither ever deletes anything. The disk always keeps some room free (`MEMUSIC_SPARE_GB`): with only that
/// left, new downloads wait, everyone's. And the owner can say how much each person may keep (nobody has a limit until they
/// do): what doesn't fit waits, what's there already stays. Both let go by themselves as soon as there's room.
///
/// Somebody whose downloads wait can ask the owner for more. Allowing it lets through what they were waiting for, however
/// big that turns out to be, and their amount grows by just that. Or the owner gives them an amount of their own.
actor Space {
    struct Person: Codable {
        /// Their own amount; nil with `unlimited` for none, else what everyone gets.
        var limit: Int64?
        var unlimited: Bool?
        /// What allowed downloads came to, on top.
        var given: Int64?
        /// When the owner last said no.
        var refused: Double?
    }

    struct Ask: Codable {
        var id: String
        var user: String
        var note: String?
        var created: Double
        /// What it's for: the requests and imports that waited when they asked. Allowing it covers these and nothing later.
        var jobs: Set<String>
        var imports: Set<String>
    }

    private struct Kept: Codable {
        var each: Int64?
        var people: [String: Person] = [:]
        var asks: [Ask] = []
        /// The owner has been told the disk is nearly full, and it still is.
        var told: Bool?
    }

    /// What the pipeline goes by for a moment: how much each person has left, and the disk. Before what's on its way.
    struct Room {
        var used: [String: Int64] = [:]
        /// Only those who have one.
        var limit: [String: Int64] = [:]
        var free: Int64 = .max
    }

    /// After a no, asking again has to wait this long.
    static let patience: Double = 24 * 3600
    /// Folders are measured again at most this often; what's filed in between is added up.
    static let fresh: Double = 30

    private let config: ServerConfig
    private let auth: Auth
    private let file: JSONFile<Kept>
    private var kept: Kept { didSet { file.save(kept) } }
    private var measured: [String: (bytes: Int64, at: Double)] = [:]
    private let disk: @Sendable () -> (free: Int64, total: Int64)?
    private let now: @Sendable () -> Double

    init(config: ServerConfig, auth: Auth, disk: (@Sendable () -> (free: Int64, total: Int64)?)? = nil,
         now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }) {
        self.config = config
        self.auth = auth
        self.now = now
        let music = config.music.path
        self.disk = disk ?? {
            guard let at = try? FileManager.default.attributesOfFileSystem(forPath: music),
                  let free = (at[.systemFreeSize] as? NSNumber)?.int64Value, let total = (at[.systemSize] as? NSNumber)?.int64Value else { return nil }
            return (free, total)
        }
        file = JSONFile(url: config.data.appending(path: "space.json"))
        kept = file.load() ?? Kept()
    }

    // MARK: The disk

    /// What's left for music, over what's kept free. On a small disk that's a tenth of it at most. A disk that can't say has
    /// room.
    var room: (free: Int64, total: Int64) {
        guard let disk = disk() else { return (.max, .max) }
        return (disk.free - min(config.spare, disk.total / 10), disk.total)
    }

    var low: Bool { room.free <= 0 }

    /// Whether the owner still has to hear that downloads wait for the disk. Once, until there's room again.
    func tellAboutDisk(waiting: Bool) -> Bool {
        if waiting {
            guard kept.told != true else { return false }
            kept.told = true
            return true
        }
        if kept.told == true, !low { kept.told = nil }
        return false
    }

    // MARK: Who may keep how much

    func limit(for user: String) async -> Int64? {
        if await auth.isOwner(user) { return nil }
        let person = kept.people[user]
        if person?.unlimited == true { return nil }
        guard let base = person?.limit ?? kept.each else { return nil }
        return base + (person?.given ?? 0)
    }

    var each: Int64? { kept.each }

    /// They have an amount of their own.
    func own(_ user: String) -> Bool { kept.people[user].map { $0.limit != nil || $0.unlimited == true } ?? false }

    func setEach(_ bytes: Int64?) {
        kept.each = bytes
        log("space: \(bytes.map { "everyone may keep \(Self.size($0))" } ?? "no limit for anyone who hasn't one of their own")")
    }

    /// Their own amount from now on, or no limit, or what everyone gets. What was asked for is answered with it.
    func set(_ user: String, _ change: SpaceChange) {
        var person = kept.people[user] ?? Person()
        (person.limit, person.unlimited, person.given, person.refused) = (nil, nil, nil, nil)
        if change.usual != true { if let bytes = change.bytes { person.limit = bytes } else { person.unlimited = true } }
        kept.people[user] = person
        kept.asks.removeAll { $0.user == user }
        log("space: \(user) \(change.usual == true ? "gets what everyone gets" : change.bytes.map { "may keep \(Self.size($0))" } ?? "has no limit")")
    }

    func forget(_ user: String) {
        kept.people[user] = nil
        kept.asks.removeAll { $0.user == user }
        measured[user] = nil
    }

    // MARK: What's there

    /// What somebody has on the server: their own folder. What they only played goes by itself, and what's in the trash is
    /// theirs no longer.
    func used(by user: String) -> Int64 {
        if let last = measured[user], now() - last.at < Self.fresh { return last.bytes }
        let folder = config.music.appending(path: "users/\(fileSafe(user))")
        var bytes: Int64 = 0
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey]
        if let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys)) {
            // Only files: on Linux a folder has a size too.
            for case let file as URL in files {
                guard let its = try? file.resourceValues(forKeys: keys), its.isRegularFile == true else { continue }
                bytes += Int64(its.fileSize ?? 0)
            }
        }
        measured[user] = (bytes, now())
        return bytes
    }

    /// Something of theirs was filed. `allowed`: the owner let it through, so there's that much more they may keep.
    func filed(_ bytes: Int64, for user: String, allowed: Bool) {
        measured[user]?.bytes += bytes
        if allowed { kept.people[user, default: Person()].given = (kept.people[user]?.given ?? 0) + bytes }
    }

    func room(for users: Set<String>) async -> Room {
        var out = Room(free: room.free)
        for user in users {
            guard let limit = await limit(for: user) else { continue }
            out.limit[user] = limit
            out.used[user] = used(by: user)
        }
        return out
    }

    // MARK: Asking

    var asks: [Ask] { kept.asks.sorted { $0.created < $1.created } }

    func ask(of user: String) -> Ask? { kept.asks.first { $0.user == user } }

    func again(_ user: String) -> Double? { kept.people[user]?.refused.map { $0 + Self.patience }.flatMap { $0 > now() ? $0 : nil } }

    /// One at a time: asking again before it's answered changes what was asked. True: it's a new one.
    func ask(_ user: String, note: String?, jobs: Set<String>, imports: Set<String>) -> Bool {
        if let i = kept.asks.firstIndex(where: { $0.user == user }) {
            var ask = kept.asks[i]
            (ask.note, ask.jobs, ask.imports) = (note ?? ask.note, jobs, imports)
            kept.asks[i] = ask
            return false
        }
        kept.asks.append(Ask(id: "s" + randomToken(10), user: user, note: note, created: now(), jobs: jobs, imports: imports))
        log("space: \(user) asks for more")
        return true
    }

    /// Off the list, answered or not needed any more.
    func close(_ id: String) -> Ask? {
        guard let i = kept.asks.firstIndex(where: { $0.id == id }) else { return nil }
        return kept.asks.remove(at: i)
    }

    func refuse(_ id: String) -> Ask? {
        guard let ask = close(id) else { return nil }
        kept.people[ask.user, default: Person()].refused = now()
        log("space: \(ask.user) was told no")
        return ask
    }

    static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

/// Space, with what's waiting for it: what the phones see and the owner answers.
struct SpaceDesk: Sendable {
    let space: Space
    let auth: Auth
    let pipeline: Pipeline
    let importer: Importer
    let notifier: Notifier

    /// Everything of theirs that hasn't started and nobody has let through yet.
    private func waiting(_ user: String) async -> [Waiting] {
        let left = await importer.left(for: user), queued = await pipeline.queued(for: user)
        return left + queued
    }

    /// One thing waiting: a playlist's songs still to be looked for, or a request in the queue.
    struct Waiting: Sendable {
        var job: String?
        var importID: String?
        var title: String
        var need: SpaceNeed
        /// It's been kept from starting for want of room.
        var held = false
    }

    private func sum(_ list: [Waiting]) -> SpaceNeed? {
        guard !list.isEmpty else { return nil }
        return SpaceNeed(songs: list.reduce(0) { $0 + $1.need.songs }, likely: list.reduce(0) { $0 + $1.need.likely }, most: list.reduce(0) { $0 + $1.need.most })
    }

    /// Not all of it will fit.
    private func short(_ list: [Waiting], used: Int64, limit: Int64?) -> Bool {
        guard let limit, let need = sum(list) else { return false }
        return list.contains(where: \.held) || used + need.likely > limit
    }

    private func used(_ user: String) async -> Int64 { await space.used(by: user) + pipeline.coming(for: user) }

    /// `GET /v1/me/space`.
    func status(_ user: String) async -> SpaceStatus {
        let limit = await space.limit(for: user), used = await used(user), low = await space.low
        let list = await waiting(user)
        return SpaceStatus(used: used, limit: limit, need: sum(list), short: short(list, used: used, limit: limit), low: low, asked: await space.ask(of: user)?.created,
                           again: await space.again(user))
    }

    /// `POST /v1/me/space/ask`.
    func ask(_ user: String, note: String?) async throws -> SpaceStatus {
        guard let limit = await space.limit(for: user) else { throw Refusal(.bad, "You have no limit here.") }
        let list = await waiting(user)
        guard short(list, used: await used(user), limit: limit) else { throw Refusal(.bad, "Nothing of yours is waiting for space.") }
        if await space.again(user) != nil { throw Refusal(.tooMany, "The server's owner said no. You can ask again a day after that.") }
        let note = note?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty.map { String($0.prefix(SpaceRequest.longest)) }
        if let note, Words.areFoul(note) { throw Refusal(.unusable, "Write that another way.") }
        if await space.ask(user, note: note, jobs: Set(list.compactMap(\.job)), imports: Set(list.compactMap(\.importID))),
           let ask = await asks().first(where: { $0.user == user }) { await notifier.wantsSpace(ask) }
        return await status(user)
    }

    /// `GET /v1/owner/space/asks`: who's asking, oldest first. One whose downloads are done, stopped or fit after all isn't.
    func asks() async -> [SpaceAsk] {
        var out: [SpaceAsk] = []
        let called = await auth.called, room = await space.room
        for ask in await space.asks {
            let all = await waiting(ask.user), used = await used(ask.user)
            let list = all.filter { $0.job.map(ask.jobs.contains) == true || $0.importID.map(ask.imports.contains) == true }
            guard let need = sum(list), let limit = await space.limit(for: ask.user), short(all, used: used, limit: limit) else { _ = await space.close(ask.id); continue }
            // The biggest of them says what it's about. A playlist's found songs and those still to be found are one thing.
            let things = Dictionary(grouping: list) { $0.importID ?? $0.job ?? "" }
            let main = things.values.max { a, b in a.reduce(0) { $0 + $1.need.songs } < b.reduce(0) { $0 + $1.need.songs } }?.first
            var what = main?.title ?? ""
            if let id = main?.importID, let name = await importer.playlist(id) { what = name }
            out.append(SpaceAsk(id: ask.id, user: ask.user, called: called[ask.user], note: ask.note, created: ask.created, what: what,
                                others: things.count - 1, need: need, used: used, limit: limit,
                                free: max(0, room.free), total: room.total))
        }
        return out
    }

    /// Lets through what they asked for, and nothing they ask for later.
    func allow(_ id: String) async -> Bool {
        guard let ask = await space.close(id) else { return false }
        await importer.allow(ask.imports)
        await pipeline.allow(ask.jobs, imports: ask.imports)
        log("space: \(ask.user)'s downloads were let through")
        await notifier.gotSpace(ask.user)
        return true
    }

    func deny(_ id: String) async -> Bool {
        guard let ask = await space.refuse(id) else { return false }
        await notifier.noSpace(ask.user)
        return true
    }

    /// `PUT /v1/owner/users/{name}/space`: their own amount. They hear of it when they had asked.
    func set(_ user: String, _ change: SpaceChange) async {
        let asked = await space.ask(of: user) != nil
        await space.set(user, change)
        if asked { await notifier.gotSpace(user) }
    }

    /// `GET /v1/owner/space`.
    func overview() async -> SpaceOverview {
        var people: [SpaceOverview.Person] = []
        for name in await auth.names.sorted() where !(await auth.isOwner(name)) {
            people.append(.init(name: name, used: await used(name), limit: await space.limit(for: name), own: await space.own(name)))
        }
        let room = await space.room
        return SpaceOverview(each: await space.each, free: max(0, room.free), total: room.total, low: room.free <= 0, people: people)
    }

    /// Whether something they play now may stay on the server afterwards.
    func fits(_ bytes: Int64, for user: String) async -> Bool {
        guard let limit = await space.limit(for: user) else { return true }
        return await used(user) + bytes <= limit
    }
}
