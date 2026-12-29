import Foundation
import MeMusicCore

/// Requests, from asking the source to the inbox:
///
///     queued → downloading (the source's fetch) → verifying → finishing (cover) → ready → delivered
///                                                    │
///                              fake / won't play ────┴──→ next-best copy (queued again), up to 6 tries
///
/// Getting the files is each source's job (`Source.fetch`); everything after they land is the same for every source.
/// A loop starts queued requests a couple at a time; fetches, checks and cover lookups run as their own tasks. Every
/// change is saved, so a restart picks up where it was.
///
/// Every job belongs to a user (`Job.user`), and a phone only sees its own user's. Which waiting job starts next:
/// a request from the top-priority user (the owner, normally) can always take the express slot, so trying something
/// never waits behind someone else's playlist import; then people before imports, higher priority first, and users
/// of the same priority take turns.
///
/// Each job also narrates itself (`Job.steps`, `files`, `checks`) for the app's "Show what's happening" page.
///
/// A play-now request (▶ in search, `Job.stream`) goes the same way with three differences: each track is checked the
/// moment it lands and offered to the phone at once (`Job.playable`, served from the `Shelf`), so an album starts on
/// its first track; a copy stuck in a queue at its source gives way to the next one after `streamPatience`; and at the end
/// it's filed on the server (library, or music/stream when not kept) instead of waiting in the inbox for the phone.
///
/// Whoever gave a request a +1 (`Social.vote`) gets it too: the moment it's ready, each has a request of their own
/// (`Job.from`), ready as well, whose files are the same ones on the disk (hard links). Fetched once, checked once, and
/// once their phone has it, thrown away: the one who asked is who the server keeps it for.
public actor Pipeline {
    struct Record: Codable {
        var job: Job
        /// The copy being fetched, and the ones to fall back on, best first.
        var offer: Offer
        var alternates: [Offer]
        /// Set once it's checked and ready.
        var item: InboxItem?
        var finished: Double?
        /// A play-now request: file it into the library afterwards (nil = yes), or keep it only a week.
        var keep: Bool?
        /// The request this is a +1's own copy of.
        var of: String?
        /// The request this was made for: somebody wanted the same, as one of their own (`Social.Taker.own`).
        var after: String?
        /// The owner let it through, whatever room its user has left (`Space`).
        var allowed: Bool?
        /// Lower quality is accepted (`JobRequest.lower`): the good lossy copies, for once the lossless ones have failed.
        /// Empty: none (left). nil: lossless only.
        var lower: [Offer]?
        /// The best fake so far, kept in case nothing better comes. Only when lower quality is accepted.
        var aside: Aside?
        /// The device that asked for it, which is the one that gets it (`Auth.device`). nil: any of theirs.
        var device: String?
    }

    /// A copy that isn't lossless though its files say so, but good, playable and the right song. Its files are in
    /// `asideFolder`, until it's the one that's sent.
    struct Aside: Codable {
        var offer: Offer
        var checks: [Job.TrackCheck]
        /// Where its worst track's sound stops.
        var khz: Double
        var sending: Bool?
    }

    private let config: ServerConfig
    private let auth: Auth
    private let notifier: Notifier
    private let sources: [String: any Source]
    private let store: JSONFile<[Record]>
    private var records: [Record]
    static let saveEvery: TimeInterval = 3
    /// Something changed since the last write; one is under way; the task that writes.
    private var unwritten = false
    private var writing = false
    private var writer: Task<Void, Never>?
    /// Jobs with a fetch, check or cover lookup in flight, so the loop doesn't start a second one.
    private var busy: Set<String> = []
    /// Songs checked at once: each keeps a core busy for seconds, and with eight coming in at a time that was all of them,
    /// so the server was slow to answer. Play now doesn't wait here: somebody is listening.
    private let checkers = AtOnce(max(1, ProcessInfo.processInfo.activeProcessorCount / 2))
    private var fetches: [String: Task<Void, Never>] = [:]
    private var loop: Task<Void, Never>?
    /// When each user's last fetch started, so users of the same priority take turns.
    private var lastStart: [String: Date] = [:]
    /// Requests whose source can't be reached: since when, and when to ask again.
    private var away: [String: (since: Date, next: Date)] = [:]
    /// Copies of cancelled requests that their source is still letting go of.
    private var lettingGo: Set<Copy> = []
    /// Told whenever something is filed into the library or a user's folder (the catalogue looks again).
    private var onFiled: (@Sendable () async -> Void)?
    /// Asked when a request is ready: who else wants it.
    private var wanting: (@Sendable (Job) async -> [Social.Taker])?
    /// When each running fetch started (or picked up after a restart).
    private var fetchStarted: [String: Date] = [:]
    /// How far each running fetch was at the start of the stretch its speed is being measured over, and whether it crawled
    /// through the last one.
    private var paces: [String: Pace] = [:]
    struct Pace { var since: Date; var fraction: Double; var crawls = false }
    /// Play-now requests: tracks that have landed and wait for their check, one checker per request.
    private var streamQueue: [String: [String]] = [:]
    private var streamCheckers: Set<String> = []
    /// Where play-now songs go when they aren't kept, and every play-now song's file by its track id.
    nonisolated let shelf: Shelf
    /// Who got each album, written down as it's filed: for "brought here by" in the catalogue.
    nonisolated let provenance: Provenance
    private let keeping: Keeping
    nonisolated let space: Space
    private let name: String
    /// Whether each song is the song it says, by its sound (AcoustID). nil when it's off; `songCheckOff` says why.
    private let songCheck: SongCheck?
    private let songCheckOff: String?
    private var streamRoot: URL { config.music.appending(path: "stream") }

    /// How many requests fetch at once. One that's only waiting for its source to start, or that crawls, doesn't count:
    /// most copies are in within seconds, and the few that aren't used to hold up everybody else's. With four, songs from
    /// sharers at a few hundred KB/s, too fast to be crawling, still took all the places now and then.
    static let parallel = 8
    /// …plus this many more, only for the top-priority user's own requests (not imports).
    static let express = 1
    /// How many may wait or crawl on the side.
    static let aside = 12
    /// When a copy counts as waiting, or as crawling, and when it gives way to the next one.
    struct Pacing: Sendable {
        /// It counts as being fetched this long before it has sent anything; after that it's waiting.
        var settling: TimeInterval = 20
        /// No byte after this long: the next copy gets a go. Nearly every copy that comes at all has started by then. The
        /// last one left waits for as long as its source lets it.
        var patience: TimeInterval = 150
        /// A source that can't be reached is asked again this often.
        var away: TimeInterval = 30
        /// Speed is measured over stretches this long.
        var window: TimeInterval = 90
        /// Bytes a second. Under this it crawls, and gives way too, unless it's halfway or nearly in.
        var crawl = 75_000.0

        /// Slow, and with more than two minutes to go at this rate.
        func crawls(from: Double, to: Double, of bytes: Int64, in seconds: TimeInterval) -> Bool {
            let rate = Self.rate(from: from, to: to, of: bytes, in: seconds)
            return rate < crawl && (1 - to) * Double(bytes) > rate * 120
        }

        static func rate(from: Double, to: Double, of bytes: Int64, in seconds: TimeInterval) -> Double {
            max(0, to - from) * Double(bytes) / max(seconds, 0.001)
        }
    }

    private let pacing: Pacing
    /// Playlists that waited this long for a phone that takes nothing: its owner hears of it.
    static let stall: TimeInterval = 15 * 60
    private var stalled: [String: (at: Date, told: Bool)] = [:]
    /// Play-now requests have slots of their own: someone is waiting with headphones on.
    static let streams = 2
    /// A play-now copy that hasn't sent a byte after this long gives way to the next copy.
    static let streamPatience: TimeInterval = 45

    public init(config: ServerConfig, auth: Auth, sources: [any Source]) {
        self.init(config: config, auth: auth, sources: sources, space: Space(config: config, auth: auth))
    }

    init(config: ServerConfig, auth: Auth, sources: [any Source], space: Space, pacing: Pacing = Pacing()) {
        self.space = space
        self.pacing = pacing
        name = config.name
        self.config = config
        self.auth = auth
        notifier = Notifier(auth: auth, config: config)
        self.sources = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        shelf = Shelf(file: config.data.appending(path: "shelf.json"))
        provenance = Provenance(file: config.data.appending(path: "brought.json"))
        keeping = Keeping(config: config)
        songCheck = SongCheck.make(config)
        songCheckOff = SongCheck.unavailable(config)
        store = JSONFile(url: config.data.appending(path: "jobs.json"))
        records = store.load() ?? []
    }

    func whenFiled(_ action: @escaping @Sendable () async -> Void) { onFiled = action }

    /// `who`: whoever gave a request a +1 and may still have it. Asked for each one that's ready, those from before a
    /// restart included.
    func whenReady(_ who: @escaping @Sendable (Job) async -> [Social.Taker]) async {
        wanting = who
        for job in records.filter({ $0.job.state == .ready && $0.of == nil }).map(\.job) { await shareAll(job) }
    }

    private func filed() {
        guard let onFiled else { return }
        Task { await onFiled() }
    }

    /// Sends a test notification to this user's topic.
    func testNotification(user: String?) async throws { try await notifier.test(user: user) }

    public func start() async {
        guard loop == nil else { return }
        // Requests from before there were users are the owner's.
        let owner = await auth.owner
        if records.contains(where: { $0.job.user == nil }) {
            for i in records.indices where records[i].job.user == nil { records[i].job.user = owner }
            save()
        }
        removeOrphans()
        loop = Task {
            while !Task.isCancelled {
                await tick()
                try? await Task.sleep(for: .milliseconds(1500))
            }
        }
    }

    // MARK: API

    func add(_ offer: Offer, alternates: [Offer], playlist: String?, importID: String? = nil, user: String,
             stream: Bool = false, keep: Bool = true, replaces: String? = nil, allowed: Bool = false, lower: [Offer]? = nil, device: String? = nil) -> Job {
        var job = Job(id: "j" + randomToken(10), candidate: offer.candidate, playlist: stream ? nil : playlist)
        job.importID = importID
        job.replaces = stream ? nil : replaces
        job.user = user
        if stream { job.stream = true }
        let auth = auth
        Task { await auth.count(user, .request) }
        records.append(Record(job: job, offer: offer, alternates: alternates, keep: stream ? keep : nil, allowed: allowed ? true : nil,
                              lower: stream ? nil : lower, device: device))
        let i = records.count - 1
        let others = alternates.count
        note(i, "ask", (stream ? "Asked to play \(offer.candidate.title) now, " : "Requested \(offer.candidate.title) ")
            + "as \(offer.candidate.label) from \(sourceName(offer))"
            + (others > 0 ? ". \(others) other \(others == 1 ? "copy" : "copies") of it to fall back on." : ".")
            + (stream ? " Each track goes to the phone the moment it's here and checked." : ""))
        save()
        log("job \(job.id) for \(user)\(stream ? " (play now)" : ""): \(offer.candidate.title) (\(offer.candidate.label)) from \(sourceName(offer)), \(others) other copies")
        return job
    }

    /// `viewer`: a user sees only their own; nil (the server's command line) sees everyone's.
    private func visible(_ r: Record, to viewer: String?) -> Bool { viewer == nil || r.job.user == viewer }

    /// The list: without each job's details, so polling it stays cheap.
    public func jobs(for viewer: String?) -> [Job] {
        records.filter { visible($0, to: viewer) }.map(\.job.summary).sorted { $0.created > $1.created }
    }

    /// One job with everything: steps, files, checks.
    public func job(_ id: String, for viewer: String?) -> Job? { record(id).flatMap { visible($0, to: viewer) ? $0.job : nil } }

    /// The same, as one of the person's devices sees them: what goes to another of theirs says so.
    func told(_ jobs: [Job], viewer: String, device: String) async -> [Job] {
        let others = await auth.pile(for: viewer, device: device).others
        return jobs.map { job in
            var job = job
            if let asked = record(job.id)?.device, asked != device, others.contains(asked) { job.mine = false }
            return job
        }
    }

    /// What's ready for one of a person's devices: what it asked for, and what no other of theirs is waiting for. `mine` says
    /// which it asked for itself, or that there's no other device to have it: a Mac takes only those, so what came before
    /// this was kept track of still goes to the phone.
    func inbox(for viewer: String, device: String) async -> [InboxItem] {
        let pile = await auth.pile(for: viewer, device: device)
        return records.compactMap { r in
            guard r.job.state == .ready, visible(r, to: viewer), var item = r.item else { return nil }
            if let asked = r.device, asked != device, pile.others.contains(asked) { return nil }
            item.mine = r.device == device || pile.alone
            return item
        }
    }

    public func inbox(for viewer: String?) -> [InboxItem] {
        records.compactMap { $0.job.state == .ready && visible($0, to: viewer) ? $0.item : nil }
    }

    func filePath(_ fileID: String, for viewer: String?) -> URL? {
        for r in records where r.job.state == .ready && visible(r, to: viewer) {
            if let file = r.item?.files.first(where: { $0.id == fileID }) {
                return folder(r.job.id).appending(path: String(file.path.split(separator: "/").last ?? ""))
            }
        }
        return nil
    }

    /// Stops a job wherever it is and forgets it, files and all.
    func cancel(_ id: String, for viewer: String?) async -> Bool {
        guard let r = record(id), visible(r, to: viewer) else { return false }
        fetches[id]?.cancel()
        fetches[id] = nil
        streamQueue[id] = nil
        // Off the list before anything is waited for: the loop would start one that was still queued.
        records.removeAll { $0.job.id == id }
        busy.remove(id)
        away[id] = nil
        save()
        if r.job.state == .downloading {
            // Nobody else's request for this same copy starts until the source has let go of it.
            lettingGo.insert(Copy(r.offer))
            await sources[r.offer.candidate.source]?.cancel(r.offer)
            lettingGo.remove(Copy(r.offer))
        }
        // A play-now request that finished is filed already; one still on its way takes its tracks with it.
        if r.job.stream == true, r.job.state != .delivered { await shelf.forget(folder(id)) }
        try? FileManager.default.removeItem(at: folder(id))
        try? FileManager.default.removeItem(at: asideFolder(id))
        log("job \(id): cancelled")
        return true
    }

    // MARK: Room

    /// What a request takes of its user's room (`Space`) once it's here. Nothing when the server won't keep it, or its owner
    /// let it through.
    private func weight(_ r: Record) -> Int64 {
        guard r.allowed != true, r.of == nil, r.keep != false, sources[r.offer.candidate.source]?.archivesDeliveries ?? true else { return 0 }
        return r.job.candidate.bytes
    }

    /// What's on its way to somebody and will be kept for them.
    func coming(for user: String) -> Int64 {
        records.reduce(0) { sum, r in
            guard r.job.user == user else { return sum }
            switch r.job.state {
            case .downloading, .verifying, .finishing, .ready: return sum + weight(r)
            default: return sum
            }
        }
    }

    /// Somebody's requests that haven't started, and need room.
    func queued(for user: String) -> [SpaceDesk.Waiting] {
        records.filter { $0.job.user == user && $0.job.state == .queued && weight($0) > 0 }.map { r in
            let c = r.job.candidate
            return .init(job: r.job.id, importID: r.job.importID, title: c.title, need: SpaceNeed(songs: max(1, c.kind == .song ? 1 : c.files), likely: c.bytes, most: c.bytes),
                         held: r.job.held == Held.space)
        }
    }

    /// The owner let these through, and whatever these imports have asked for.
    func allow(_ jobs: Set<String>, imports: Set<String>) {
        for i in records.indices where jobs.contains(records[i].job.id) || records[i].job.importID.map(imports.contains) == true {
            guard records[i].job.state == .queued else { continue }
            records[i].allowed = true
            records[i].job.held = nil
        }
        save()
    }

    /// The imports with songs waiting for room, and whose room it is.
    func heldImports() -> [String: String] {
        var out: [String: String] = [:]
        for r in records { if r.job.state == .queued, let id = r.job.importID, let held = r.job.held { out[id] = [Held.disk, Held.space].first { $0 == held || $0 == out[id] } ?? held } }
        return out
    }

    /// What's here or coming for one of somebody's devices, and it hasn't got yet.
    private func ahead(of user: String, on device: String?) -> Int64 {
        records.reduce(0) { sum, r in
            guard r.job.user == user, r.device == device, r.job.stream != true else { return sum }
            switch r.job.state {
            case .downloading, .verifying, .finishing, .ready: return sum + (r.item?.files.reduce(0) { $0 + $1.bytes } ?? r.job.candidate.bytes)
            default: return sum
            }
        }
    }

    /// Whose playlists wait for their phone, and hasn't taken anything for a while: they hear of it, once.
    private func nudge() {
        let waiting = Set(records.filter { $0.job.state == .queued && $0.job.held == Held.phone }.compactMap(\.job.user))
        for user in stalled.keys where !waiting.contains(user) { stalled[user] = nil }
        for user in waiting {
            guard let since = stalled[user] else { stalled[user] = (Date(), false); continue }
            guard !since.told, Date().timeIntervalSince(since.at) > Self.stall else { continue }
            stalled[user] = (since.at, true)
            // Not waited for: downloads go on meanwhile.
            let (notifier, server) = (notifier, config.name)
            Task { await notifier.phoneFull(user, server) }
        }
    }

    // MARK: For those who +1'd

    private func shareAll(_ job: Job) async {
        for taker in await wanting?(job) ?? [] { await share(job.id, with: taker) }
    }

    /// Someone else's own copy of a request that's ready. Once each, however often it's asked for; nothing when it isn't
    /// ready yet (they get it when it is) or not any more. One who wants their own gets a request of their own instead.
    func share(_ id: String, with taker: Social.Taker) async {
        let user = taker.user
        // Not lossless, which the one who asked said was fine. Nobody asked the others.
        if let r = record(id), r.lower != nil, r.job.lower != nil { return }
        guard !taker.own else { return again(id, for: user) }
        guard let r = record(id), r.job.state == .ready, r.of == nil, r.job.user != user, let item = r.item,
              !records.contains(where: { $0.of == id && $0.job.user == user }) else { return }
        let copy = "j" + randomToken(10), source = folder(id), target = folder(copy), fm = FileManager.default
        do {
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            for file in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
                let to = target.appending(path: file.lastPathComponent)
                do { try fm.linkItem(at: file, to: to) } catch { try fm.copyItem(at: file, to: to) }
            }
        } catch {
            try? fm.removeItem(at: target)
            log("job \(id): couldn't make \(user)'s copy: \(error.localizedDescription)")
            return
        }
        var job = Job(id: copy, candidate: r.job.candidate, state: .ready)
        // Which copy it was and where from is between the server and whoever asked.
        job.candidate.id = copy
        job.candidate.source = "friends"
        job.candidate.context = nil
        job.user = user
        job.from = r.job.user
        job.verdict = r.job.verdict
        var theirs = item
        theirs.id = copy
        theirs.playlist = nil
        theirs.replaces = nil
        for n in theirs.files.indices { theirs.files[n].id = "\(copy)-\(n)" }
        records.append(Record(job: job, offer: Offer(candidate: job.candidate, payload: r.offer.payload), alternates: [], item: theirs, of: id))
        note(records.count - 1, "ask", "\(r.job.user ?? "Someone") asked for it, and you wanted it too. Got once, for everyone.")
        save()
        log("job \(copy) for \(user): \(item.title), with \(id)")
        await notifier.ready(job, theirs)
    }

    /// The same, asked for once more on somebody's own behalf: fetched, checked and filed as theirs. Never out of someone's
    /// own folder: without another copy to be had, there's nothing for them.
    private func again(_ id: String, for user: String) {
        guard let r = record(id), r.job.state == .ready, r.of == nil, r.job.user != user,
              !records.contains(where: { $0.after == id && $0.job.user == user }) else { return }
        let copies = ([r.offer] + r.alternates).filter { sources[$0.candidate.source]?.archivesDeliveries == true }
        guard let first = copies.first else { return }
        let job = add(first, alternates: Array(copies.dropFirst()), playlist: nil, user: user)
        guard let i = index(job.id) else { return }
        records[i].after = id
        records[i].job.from = r.job.user
        // Where the other's came from is between the server and them.
        records[i].job.candidate.context = nil
        save()
    }

    /// The +1 was taken back: their copy goes, unless their phone has it already.
    func unshare(_ id: String, from user: String) async {
        for r in records where r.job.user == user && (r.of == id && r.job.state == .ready || r.after == id && r.job.state != .delivered) {
            _ = await cancel(r.job.id, for: user)
        }
    }

    /// Every request a playlist import made, whatever state it's in: on the phone already (only the list entry goes),
    /// on its way (stopped, files deleted) or given up on.
    @discardableResult
    func removeImport(_ importID: String, for viewer: String?) async -> Int {
        let ids = records.filter { $0.job.importID == importID && visible($0, to: viewer) }.map(\.job.id)
        for id in ids { _ = await cancel(id, for: viewer) }
        return ids.count
    }

    /// The phone has it: archive it. The owner's go into the library (which the library source can offer again);
    /// everyone else's into music/users/<name>, so they don't turn up as the owner's music.
    func delivered(_ id: String, for viewer: String?) async -> Bool {
        let owners = await auth.isOwner(record(id)?.job.user)
        guard let i = index(id), visible(records[i], to: viewer), records[i].job.state == .ready, let item = records[i].item
        else { return false }
        let user = records[i].job.user
        stalled[user ?? ""] = nil
        let bytes = item.files.reduce(Int64(0)) { $0 + $1.bytes }
        let auth = auth
        Task { await auth.count(user, .delivered(bytes: bytes)) }
        let fm = FileManager.default
        let source = folder(id)
        guard records[i].of == nil, sources[records[i].offer.candidate.source]?.archivesDeliveries ?? true else {
            // It came from a library the user already has, or somebody else asked for it and it's kept for them: the phone
            // has its copy, nothing to keep here.
            try? fm.removeItem(at: source)
            records[i].job.state = .delivered
            records[i].item = nil
            records[i].finished = Date().timeIntervalSince1970
            note(i, "done", "The phone has all \(item.files.count) files." + (records[i].of == nil ? " The originals stay where they were." : ""))
            save()
            log("job \(id): delivered")
            return true
        }
        let target = archiveFolder(for: item, owners: owners, user: user)
        // A friend's dates from now, when their phone has it: what doesn't stay goes so many days after this (`Clearing`).
        if !owners {
            for file in Self.audioFiles(in: source) { try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path) }
        }
        Self.move(source, into: target, keepOthers: item.kind != .album)
        records[i].job.state = .delivered
        records[i].item = nil
        records[i].finished = Date().timeIntervalSince1970
        note(i, "done", "The phone has all \(item.files.count) files. The server's copy moved to \(owners ? "library" : "users/\(fileSafe(user ?? "unknown"))")/\(target.lastPathComponent).")
        save()
        let allowed = records[i].allowed == true
        if !owners, let user { await space.filed(bytes, for: user, allowed: allowed) }
        if item.kind == .album, let user { await provenance.filed(target, by: user) }
        filed()
        log("job \(id): delivered, archived to \(target.lastPathComponent)")
        return true
    }

    /// Where a finished request is kept on the server: the owner's in the library (which the library source can offer
    /// again); everyone else's in music/users/<name>, so they don't turn up as the owner's music. An album gets its
    /// own "Artist - Album" folder; songs share Songs.
    /// An album never goes into a folder that already has music (another copy of it, got before): it gets one of its
    /// own, "Artist - Album (2)", so two copies never mix into one 30-song album, and either can be deleted whole.
    private func archiveFolder(for item: InboxItem, owners: Bool, user: String?) -> URL {
        let archive = owners ? config.library : config.music.appending(path: "users/\(fileSafe(user ?? "unknown"))")
        return item.kind == .album
            ? Self.ownFolder(archive.appending(path: fileSafe([item.artist, item.title].compactMap { $0 }.joined(separator: " - "))))
            : archive.appending(path: "Songs")
    }

    /// `target`, or "… (2)", "… (3)"… if music is already in it.
    static func ownFolder(_ target: URL) -> URL {
        var candidate = target, n = 2
        while !audioFiles(in: candidate).isEmpty {
            candidate = target.deletingLastPathComponent().appending(path: "\(target.lastPathComponent) (\(n))")
            n += 1
        }
        return candidate
    }

    /// Every file of a request's folder into `target`, then the folder goes. A file of the same name already there is
    /// replaced, unless `keepOthers` (a shared folder like Songs) and it's a different file (another size): then the
    /// new one gets a number ("Intro 2.flac"). Returns where each file went, old path → new.
    @discardableResult
    private static func move(_ source: URL, into target: URL, keepOthers: Bool = false) -> [String: String] {
        let fm = FileManager.default
        try? fm.createDirectory(at: target, withIntermediateDirectories: true)
        var moved: [String: String] = [:], stuck = false
        for file in (try? fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)) ?? [] {
            var dest = target.appending(path: file.lastPathComponent)
            if keepOthers, fm.fileExists(atPath: dest.path), size(of: dest) != size(of: file) {
                let base = file.deletingPathExtension().lastPathComponent, ext = file.pathExtension
                var n = 2
                repeat {
                    dest = target.appending(path: ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
                    n += 1
                } while fm.fileExists(atPath: dest.path) && size(of: dest) != size(of: file)
            }
            try? fm.removeItem(at: dest)
            if (try? fm.moveItem(at: file, to: dest)) != nil { moved[file.path] = dest.path } else { stuck = true }
        }
        // One that couldn't go (the disk is full, say) stays where it is: it may be the only copy.
        if stuck { log("couldn't move everything in \(source.lastPathComponent) to \(target.path), so it stays there") } else { try? fm.removeItem(at: source) }
        return moved
    }

    private static func size(of url: URL) -> Int? { try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize }

    // MARK: The loop

    private func tick() async {
        prune()
        giveUpOnQueues()
        giveUpOnCrawlers()
        // After a restart, pick fetches back up.
        for r in records where r.job.state == .downloading && !busy.contains(r.job.id) { launchFetch(r.job.id) }
        if records.contains(where: { $0.job.state == .queued }) {
            let priority = await auth.priorities()
            let room = await space.room(for: Set(records.filter { $0.job.state == .queued }.compactMap(\.job.user)))
            startWaiting(priority, room)
        }
        nudge()
        let full = records.contains { $0.job.held == Held.disk }
        if await space.tellAboutDisk(waiting: full) {
            log("space: the disk is nearly full, so downloads wait")
            Task { await notifier.diskFull(name) }
        }
        // Checks and covers that aren't running (after a restart, say).
        for r in records where !busy.contains(r.job.id) {
            switch r.job.state {
            case .verifying: if r.job.stream == true { resumeStreamChecks(r.job.id) } else { launchCheck(r.job.id) }
            case .finishing: launchFinish(r.job.id)
            default: break
            }
        }
    }

    /// Requests whose copy hasn't sent a byte in `Pacing.patience` (`streamPatience` for play-now, where someone is waiting to
    /// hear it): the next copy gets a go. With no other copy left it keeps waiting, which beats giving up.
    private func giveUpOnQueues() {
        let now = Date()
        for r in records where r.job.state == .downloading && (r.job.progress ?? 0) == 0 && hasAnother(r) {
            let patience = r.job.stream == true ? Self.streamPatience : pacing.patience
            guard let started = fetchStarted[r.job.id], now.timeIntervalSince(started) > patience else { continue }
            giveUp(r.job.id, because: "Nothing arrived after \(Int(patience)) s (waiting in line at the source, most likely)")
        }
    }

    /// Measures every fetch that has begun, a stretch at a time, and moves on from the copies that crawl. Play-now requests
    /// are left alone: what has come of one may be playing.
    private func giveUpOnCrawlers() {
        let now = Date()
        for r in records where r.job.state == .downloading && r.job.stream != true && fetchStarted[r.job.id] != nil {
            let id = r.job.id, fraction = r.job.progress ?? 0
            guard fraction > 0 else { continue }
            guard let pace = paces[id] else {
                paces[id] = Pace(since: now, fraction: fraction)
                continue
            }
            let took = now.timeIntervalSince(pace.since)
            guard took >= pacing.window else { continue }
            let bytes = r.job.candidate.bytes
            let crawls = pacing.crawls(from: pace.fraction, to: fraction, of: bytes, in: took)
            paces[id] = Pace(since: now, fraction: fraction, crawls: crawls)
            if crawls, fraction < 0.5, hasAnother(r) {
                let rate = Pacing.rate(from: pace.fraction, to: fraction, of: bytes, in: took)
                giveUp(id, because: "It came in at only \(Int(rate / 1000)) KB/s")
            }
        }
    }

    /// One in lower quality only counts once those are being tried: a lossless copy is worth waiting for.
    private func hasAnother(_ r: Record) -> Bool {
        !r.alternates.isEmpty && r.job.attempt < Job.maxAttempts || r.offer.candidate.bitrate != nil && r.lower?.isEmpty == false
    }

    /// Stops a fetch that's under way and lines up the next copy. On its own, as the source may take a while to let go; the
    /// request stays busy until then, so the loop doesn't take it for one a restart left behind.
    private func giveUp(_ id: String, because reason: String) {
        fetches[id]?.cancel()
        fetches[id] = nil
        fetchStarted[id] = nil
        paces[id] = nil
        Task { await self.next(id, because: reason, rejected: false) }
    }

    /// Whether a fetch takes one of the places: it's coming in, or it has only just been asked for.
    private func holdsPlace(_ job: Job) -> Bool {
        guard let started = fetchStarted[job.id] else { return false }
        if (job.progress ?? 0) > 0 { return paces[job.id]?.crawls != true }
        return Date().timeIntervalSince(started) < pacing.settling
    }

    /// One copy at one source, whoever asked for it.
    private struct Copy: Hashable {
        let source: String, id: String
        init(_ offer: Offer) { (source, id) = (offer.candidate.source, offer.candidate.id) }
    }

    /// Start what's waiting, in turn order, while there are slots.
    private func startWaiting(_ priority: [String: Int], _ room: Space.Room) {
        let top = priority.values.max() ?? 0
        struct Waiting { let id: String; let stream: Bool; let express: Bool; let who: Requester; let last: Date; let created: Double }
        let now = Date()
        let waiting = records.filter { $0.job.state == .queued && (away[$0.job.id]?.next ?? now) <= now }.map { r -> Waiting in
            let user = r.job.user ?? ""
            let rank = priority[user] ?? Int.min / 2
            return Waiting(id: r.job.id, stream: r.job.stream == true, express: r.job.importID == nil && rank >= top,
                           who: Requester(user: user, priority: rank, background: r.job.importID != nil),
                           last: lastStart[user] ?? .distantPast, created: r.job.created)
        }.sorted { a, b in
            if a.stream != b.stream { return a.stream }
            if a.express != b.express { return a.express }
            return Requester.before(a.who, a.last, b.who, b.last) ?? (a.created < b.created)
        }
        let fetching = records.filter { $0.job.state == .downloading && busy.contains($0.job.id) }
        // Play-now requests that only wait in line somewhere don't keep the next person's from starting, up to a point.
        let playing = fetching.filter { $0.job.stream == true }.count
        var streams = max(fetching.filter { $0.job.stream == true && holdsPlace($0.job) }.count, playing - Self.aside)
        var running = fetching.filter { $0.job.stream != true && holdsPlace($0.job) }.count
        let aside = fetching.count - playing - running
        // The same copy for two requests, one after the other: at the source it's one download, and only one of them would get it.
        var under = lettingGo.union(records.filter { $0.job.state == .downloading }.map { Copy($0.offer) })
        // What's on its way has its room already.
        var free = records.reduce(room.free) { $1.job.state == .downloading ? $0 - Int64(Double($1.job.candidate.bytes) * (1 - min(max($1.job.progress ?? 0, 0), 1))) : $0 }
        var left = room.limit
        for (user, used) in room.used { left[user, default: 0] -= used + coming(for: user) }
        var ahead: [[String]: Int64] = [:]
        for w in waiting {
            guard let copy = record(w.id).map({ Copy($0.offer) }), !under.contains(copy) else { continue }
            if w.stream {
                guard streams < Self.streams else { continue }
                streams += 1
            } else {
                // Each on its own: a song may still fit where an album doesn't.
                guard let i = index(w.id) else { continue }
                let bytes = records[i].job.candidate.bytes, theirs = weight(records[i])
                records[i].job.held = bytes >= free ? Held.disk : theirs > 0 && left[w.who.user].map { theirs > $0 } == true ? Held.space : nil
                // A playlist goes only so far ahead of its phone. Something asked for by itself never waits for that.
                let pile = [w.who.user, records[i].device ?? ""], before = ahead[pile] ?? self.ahead(of: w.who.user, on: records[i].device)
                ahead[pile] = before
                if records[i].job.held == nil, records[i].job.importID != nil, before > 0, before + bytes > room.ahead { records[i].job.held = Held.phone }
                guard records[i].job.held == nil else { continue }
                guard running < (w.express ? Self.parallel + Self.express : Self.parallel), w.express || aside < Self.aside else { continue }
                running += 1
                free -= bytes
                ahead[pile] = before + bytes
                left[w.who.user]? -= theirs
            }
            under.insert(copy)
            launchFetch(w.id)
        }
    }

    private func launchFetch(_ id: String) {
        guard !busy.contains(id), let i = index(id) else { return }
        let offer = records[i].offer
        if records[i].job.state == .queued { lastStart[records[i].job.user ?? ""] = .now }
        guard let source = sources[offer.candidate.source] else {
            Task { await next(id, because: "The server no longer has the source this came from", rejected: false) }
            return
        }
        busy.insert(id)
        fetchStarted[id] = .now
        paces[id] = nil
        let resuming = records[i].job.state == .downloading
        records[i].job.held = nil
        records[i].job.state = .downloading
        if !resuming { records[i].job.progress = 0 }
        saveSoon()
        let dir = folder(id)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Everything the fetch says is tied to this copy: one given up on mid-fetch (a play-now request moving on from
        // a queue) may still say something while the next copy is already on its way.
        let attempt = records[i].job.attempt
        // So a source can tell someone's own request from an import working through a playlist.
        let who = Requester(user: records[i].job.user ?? "", priority: 0, background: records[i].job.importID != nil)
        fetches[id] = Task {
            do {
                try await source.fetch(offer, into: dir, for: who) { event in await self.fetchEvent(id, attempt, event) }
                // Given up on just as it finished: the next copy is being lined up already.
                guard !Task.isCancelled else { return }
                self.fetched(id, attempt)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                await self.fetchFailed(id, attempt, error)
            }
        }
    }

    private func fetchEvent(_ id: String, _ attempt: Int, _ event: FetchEvent) {
        guard let i = index(id), records[i].job.attempt == attempt, records[i].job.state == .downloading else { return }
        switch event {
        case let .note(stage, text):
            note(i, stage, text)
        case let .progress(fraction, speed, eta, place):
            records[i].job.progress = fraction
            records[i].job.speed = speed
            records[i].job.eta = eta
            records[i].job.place = place
        case let .files(files):
            records[i].job.files = files
        case let .landed(name):
            if records[i].job.stream == true { landed(id, name) }
        }
        saveSoon()
    }

    private func fetchFailed(_ id: String, _ attempt: Int, _ error: Error) async {
        guard record(id)?.job.attempt == attempt else { return }
        busy.remove(id)
        fetches[id] = nil
        fetchStarted[id] = nil
        await next(id, because: (error as? FetchFailure)?.reason ?? error.localizedDescription, rejected: false)
    }

    private func fetched(_ id: String, _ attempt: Int) {
        guard record(id)?.job.attempt == attempt else { return }
        busy.remove(id)
        fetches[id] = nil
        fetchStarted[id] = nil
        away[id] = nil
        guard let i = index(id), records[i].job.state == .downloading else { return }
        records[i].job.state = .verifying
        records[i].job.progress = nil
        records[i].job.place = nil
        records[i].job.speed = nil
        records[i].job.eta = nil
        saveSoon()
        log("job \(id): fetched, checking")
        if records[i].job.stream == true { resumeStreamChecks(id) } else { launchCheck(id) }
    }

    // MARK: Checking

    /// Every track gets the playability check; lossless ones also get the spectrum check. The worst track decides.
    private func launchCheck(_ id: String) {
        guard !busy.contains(id), let i = index(id) else { return }
        busy.insert(id)
        let audio = Self.audioFiles(in: folder(id))
        records[i].job.checks = audio.map { Job.TrackCheck(name: $0.lastPathComponent, state: "waiting") }
        note(i, "check", "Checking \(audio.count) \(audio.count == 1 ? "track" : "tracks"), one at a time: decode the first two minutes, "
            + "average the spectrum, look for a cliff. An MP3 turned into FLAC still has the cutoff the MP3 encoder made. "
            + "If there's no cliff, look for the blocks an MP3, AAC or Ogg encoder rounds sound in."
            + (songCheck != nil ? " Then listen to each: is it the song its tags say? (AcoustID, by its sound.)" : ""))
        if let songCheckOff { note(i, "check", "Not checking the songs are what they say: \(songCheckOff).") }
        saveSoon()
        let candidate = records[i].offer.candidate, songCheck = songCheck, checkers = checkers
        let accepts = records[i].lower != nil
        // One from a library here that says itself it isn't lossless is what it says.
        let owned = sources[candidate.source]?.archivesDeliveries == false
        Task.detached(priority: .utility) {
            var verdict: Verdict = audio.isEmpty ? .unplayable : .lossy
            for (n, file) in audio.enumerated() {
                await checkers.enter()
                await self.trackStarted(id, n)
                let lossless = Self.isLossless(file) && !(owned && Self.isMarked(file))
                // An MP3 that's taken for being a good one has to be: not 320 kbps made out of 128.
                let claims = !lossless && accepts && candidate.isGoodLossy
                let report = await Verifier.inspect(file, lossless: lossless || claims)
                await checkers.leave()
                var track = Self.verdict(report.result, lossless: lossless)
                if claims {
                    if let end = Verifier.end(of: report.levels), end < LowerQuality.khz { track = .transcode(end) }
                    if track == .upsampled || Self.isGoodFake(track) { track = .lossy }
                }
                await self.trackChecked(id, n, track, report)
                if track.severity > verdict.severity { verdict = track }
                if verdict == .unplayable { break }
                // A copy already failing the spectrum check isn't worth listening to, unless it may be sent after all.
                if !verdict.isRejected || accepts && Self.isGoodFake(verdict), let songCheck {
                    let heard = await songCheck.hear(file, claimed: .of(file, tags: Self.tags(file), requested: candidate))
                    await self.trackHeard(id, n, heard)
                }
            }
            await self.checked(id, verdict)
        }
    }

    /// What a track sounds like, against what it says it is.
    private func trackHeard(_ id: String, _ n: Int, _ heard: Job.Heard) {
        guard let i = index(id), n < (records[i].job.checks?.count ?? 0), let name = records[i].job.checks?[n].name else { return }
        records[i].job.checks?[n].heard = heard
        if let line = Self.explain(heard) { note(i, "check", "\(name): \(line)") }
    }

    /// What listening found, for the request's story. Nothing for a song that's what it says.
    static func explain(_ heard: Job.Heard) -> String? {
        let what = [heard.title, heard.artist].compactMap { $0 }.joined(separator: " by ")
        switch heard.state {
        case Job.Heard.other: return "tagged \(heard.tagged ?? "as another song"), but it sounds like \(what): the same artist, another song. Mislabelled; it stays."
        case Job.Heard.different: return "tagged \(heard.tagged ?? "as one song"), but it's \(what)."
        case Job.Heard.unknown: return "AcoustID doesn't know this recording, so there's nothing to compare."
        default: return nil
        }
    }

    static func verdict(_ result: Verifier.Result, lossless: Bool) -> Verdict {
        switch result {
        case .unplayable: .unplayable
        case let .cutoff(khz): .transcode(khz)
        case .upsampled: .upsampled
        case .lossless: lossless ? .lossless : .lossy
        }
    }

    /// A fake made from something good enough for whoever accepts lower quality.
    static func isGoodFake(_ verdict: Verdict?) -> Bool {
        if case let .transcode(khz)? = verdict { khz >= LowerQuality.khz } else { false }
    }

    /// It says itself that it isn't lossless (`AudioFormat.madeFrom`).
    private static func isMarked(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "flac" && FLACReader.read(url)?.comments[AudioFormat.madeFromTag] != nil
    }

    static func isLossless(_ url: URL) -> Bool {
        switch url.pathExtension.lowercased() {
        case "flac", "wav", "aif", "aiff": true
        case "m4a": FFmpeg.probe(url)?.codec == "alac"
        default: false
        }
    }

    private func trackStarted(_ id: String, _ n: Int) {
        guard let i = index(id), n < (records[i].job.checks?.count ?? 0) else { return }
        records[i].job.checks?[n].state = "checking"
    }

    private func trackChecked(_ id: String, _ n: Int, _ verdict: Verdict, _ report: Verifier.Report) {
        guard let i = index(id), n < (records[i].job.checks?.count ?? 0), let name = records[i].job.checks?[n].name else { return }
        records[i].job.checks?[n].state = "done"
        records[i].job.checks?[n].verdict = verdict
        records[i].job.checks?[n].levels = report.levels
        records[i].job.checks?[n].blocks = report.grid.map { Job.Blocks(codec: $0.codec.rawValue, starts: $0.starts) }
        records[i].job.checks?[n].sampleRate = report.sampleRate > 0 ? report.sampleRate : nil
        note(i, "check", "\(name): \(Self.explain(verdict, report))")
    }

    /// What a track's check found, in words for the request's story.
    static func explain(_ verdict: Verdict, _ report: Verifier.Report) -> String {
        switch verdict {
        case .lossless: "the highs fade out gradually, with no cliff anywhere below \(AudioFormat.khz(min(report.sampleRate / 2, 48000))) kHz, and no trace of an encoder's blocks. No sign of a fake."
        case .transcode where report.grid != nil: "no cliff, but the sound is rounded in blocks that all line up, the way \(report.grid?.codec.rawValue ?? "lossy") encoding does it. No recording has that by itself: a fake."
        case let .transcode(khz): "everything above \(AudioFormat.khz(khz * 1000)) kHz drops off a cliff into a flat floor. That's the cutoff an \(Verifier.likelySource(khz)) encoder leaves: a fake."
        case .upsampled: "nothing at all above 25 kHz. A CD master saved at a hi-res rate: real, but not hi-res."
        case .unplayable: "the iPhone's decoder can't read it."
        case .lossy: "MP3/AAC on purpose. It plays fine; there's no lossless claim to check."
        default: verdict.label
        }
    }

    /// Why what was heard throws this copy out, if it does. What the owner has is what they put there: only noted.
    private func misheard(_ i: Int) -> String? {
        let candidate = records[i].offer.candidate
        guard sources[candidate.source]?.archivesDeliveries != false else { return nil }
        return SongCheck.rejects(records[i].job.checks ?? [], kind: records[i].job.candidate.kind)
    }

    private func checked(_ id: String, _ verdict: Verdict) async {
        busy.remove(id)
        guard let i = index(id), records[i].job.state == .verifying else { return }
        records[i].job.verdict = verdict
        for n in records[i].job.checks?.indices ?? 0 ..< 0 where records[i].job.checks?[n].state != "done" {
            records[i].job.checks?[n].state = "skipped"
        }
        let misheard = verdict.isRejected ? nil : misheard(i)
        // A fake known by its blocks: say whose they are.
        let found = verdict == .transcode(Verifier.noCliff) ? records[i].job.checks?.first { $0.blocks != nil }?.label : nil
        let label = found ?? verdict.label
        log("job \(id): \(label)\(misheard.map { ", but \($0)" } ?? "")")
        if verdict.isRejected || misheard != nil {
            let user = records[i].job.user, auth = auth
            Task { await auth.count(user, .rejected) }
            if misheard == nil { setAside(i) }
            try? FileManager.default.removeItem(at: folder(id))
            await next(id, because: misheard ?? label, rejected: true)
            return
        }
        let heard = (records[i].job.checks ?? []).compactMap(\.heard)
        let same = heard.filter { $0.state == Job.Heard.same }.count
        note(i, "check", "Passed: \(verdict.label). The worst track decides for the whole album."
            + (heard.isEmpty ? "" : " \(same) of \(heard.count) \(heard.count == 1 ? "song" : "songs") heard to be what \(heard.count == 1 ? "it says" : "they say")."))
        records[i].job.state = .finishing
        saveSoon()
        launchFinish(id)
    }

    // MARK: Lower quality

    private func asideFolder(_ id: String) -> URL { config.inbox.appending(path: id + "-aside") }

    /// Keeps a fake for later, if lower quality is accepted and it's the best one yet: every track plays, is the right song, and
    /// was made from something good. Only FLAC, which can carry the mark of what it is.
    private func setAside(_ i: Int) {
        let r = records[i]
        guard r.lower != nil, r.job.stream != true, let checks = r.job.checks, !checks.isEmpty, checks.allSatisfy({ $0.state == "done" }),
              misheard(i) == nil else { return }
        let fakes = checks.filter { $0.madeFrom != nil }
        guard fakes.allSatisfy({ Self.isGoodFake($0.verdict) && $0.name.lowercased().hasSuffix(".flac") }),
              !checks.contains(where: { $0.verdict == .unplayable }) else { return }
        let khz = fakes.map { if case let .transcode(khz)? = $0.verdict { khz } else { 0 } }.min() ?? 0
        guard khz > r.aside?.khz ?? 0 else { return }
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: asideFolder(r.job.id).path) { try fm.removeItem(at: asideFolder(r.job.id)) }
            records[i].aside = nil
            try fm.moveItem(at: folder(r.job.id), to: asideFolder(r.job.id))
            records[i].aside = Aside(offer: r.offer, checks: checks, khz: khz)
        } catch {
            log("job \(r.job.id): couldn't keep the fake: \(error.localizedDescription)")
        }
    }

    /// Nothing better came: the fake that was kept goes to the phone, marked as one.
    private func sendAside(_ i: Int) -> Bool {
        let id = records[i].job.id
        guard let aside = records[i].aside, aside.sending != true else { return false }
        do { try FileManager.default.moveItem(at: asideFolder(id), to: folder(id)) } catch {
            records[i].aside = nil
            log("job \(id): couldn't bring the kept fake back: \(error.localizedDescription)")
            return false
        }
        records[i].aside?.sending = true
        records[i].offer = aside.offer
        records[i].job.candidate = aside.offer.candidate
        records[i].job.checks = aside.checks
        records[i].job.files = nil
        records[i].job.verdict = .lossy
        records[i].job.state = .finishing
        note(i, "check", "No lossless copy worked out, and no good MP3 or AAC. You accept lower quality, so this is the best of the fakes, "
            + "marked as what it is: \(Self.quality(aside.checks) ?? "lossy").")
        log("job \(id): nothing better, sending the best fake")
        save()
        return true
    }

    /// "MP3 quality": what the worst track of a fake really is.
    static func quality(_ checks: [Job.TrackCheck]) -> String? {
        let worst = checks.filter { $0.madeFrom != nil }.min { a, b in
            guard case let .transcode(x)? = a.verdict, case let .transcode(y)? = b.verdict else { return false }
            return x < y
        }
        return worst.map { AudioFormat(codec: "FLAC", sampleRate: 0, madeFrom: $0.madeFrom).short }
    }

    // MARK: Play now

    /// A track of a play-now request is in its folder: check it next.
    private func landed(_ id: String, _ name: String) {
        guard let i = index(id), AudioFiles.playable.contains(URL(fileURLWithPath: name).pathExtension.lowercased()) else { return }
        // Picked up again after a restart: already checked, or already waiting.
        if records[i].job.checks?.contains(where: { $0.name == name && $0.state == "done" }) == true { return }
        if streamQueue[id]?.contains(name) == true { return }
        streamQueue[id, default: []].append(name)
        if records[i].job.checks?.contains(where: { $0.name == name }) != true {
            records[i].job.checks = (records[i].job.checks ?? []) + [Job.TrackCheck(name: name, state: "waiting")]
        }
        runStreamChecks(id)
    }

    /// The fetch is done (or the server restarted mid-check): check whatever hasn't been, then decide.
    private func resumeStreamChecks(_ id: String) {
        guard !streamCheckers.contains(id), let i = index(id) else { return }
        let done = Set((records[i].job.checks ?? []).filter { $0.state == "done" }.map(\.name))
        for file in Self.audioFiles(in: folder(id)) where !done.contains(file.lastPathComponent) {
            landed(id, file.lastPathComponent)
        }
        decideSoon(id)
    }

    /// Once no checker is running: `busy` meanwhile, so the loop doesn't ask twice.
    private func decideSoon(_ id: String) {
        guard !busy.contains(id), !streamCheckers.contains(id) else { return }
        busy.insert(id)
        Task { await self.decideStream(id) }
    }

    /// One checker per request, taking the tracks in the order they landed. `attempt` ties it to one copy: a copy
    /// thrown out mid-check can't mark the next one's tracks.
    private func runStreamChecks(_ id: String) {
        guard !streamCheckers.contains(id), let attempt = record(id)?.job.attempt else { return }
        streamCheckers.insert(id)
        let dir = folder(id)
        Task.detached(priority: .userInitiated) {
            while let name = await self.nextStreamTrack(id, attempt: attempt) {
                let file = dir.appending(path: name)
                let lossless = Self.isLossless(file)
                let report = await Verifier.inspect(file, lossless: lossless)
                let verdict = Self.verdict(report.result, lossless: lossless)
                var heard: Job.Heard?
                if !verdict.isRejected, let songCheck = await self.songCheck, let candidate = await self.record(id)?.offer.candidate {
                    heard = await songCheck.hear(file, claimed: .of(file, tags: Self.tags(file), requested: candidate))
                }
                guard await self.streamTrackChecked(id, attempt: attempt, name, verdict, report, heard: heard) else { break }
            }
            await self.streamCheckerDone(id)
        }
    }

    private func nextStreamTrack(_ id: String, attempt: Int) -> String? {
        guard let i = index(id), records[i].job.attempt == attempt, [.downloading, .verifying].contains(records[i].job.state),
              var queue = streamQueue[id], !queue.isEmpty else { return nil }
        let name = queue.removeFirst()
        streamQueue[id] = queue
        if let n = records[i].job.checks?.firstIndex(where: { $0.name == name }) { records[i].job.checks?[n].state = "checking" }
        return name
    }

    private func streamCheckerDone(_ id: String) {
        streamCheckers.remove(id)
        guard let r = record(id) else { return }
        if streamQueue[id]?.isEmpty == false {
            runStreamChecks(id) // more landed while the last one was being checked
        } else if r.job.state == .verifying {
            decideSoon(id)
        }
    }

    /// Records a track's check. Passed: offered to the phone at once. Failed: the whole copy goes (the worst track
    /// decides, as for any request) and the next one is tried. Returns whether to go on checking this copy.
    private func streamTrackChecked(_ id: String, attempt: Int, _ name: String, _ verdict: Verdict, _ report: Verifier.Report,
                                    heard: Job.Heard? = nil) async -> Bool {
        guard let i = index(id), records[i].job.attempt == attempt, [.downloading, .verifying].contains(records[i].job.state),
              let n = records[i].job.checks?.firstIndex(where: { $0.name == name }) else { return false }
        records[i].job.checks?[n].state = "done"
        records[i].job.checks?[n].verdict = verdict
        records[i].job.checks?[n].levels = report.levels
        records[i].job.checks?[n].blocks = report.grid.map { Job.Blocks(codec: $0.codec.rawValue, starts: $0.starts) }
        records[i].job.checks?[n].sampleRate = report.sampleRate > 0 ? report.sampleRate : nil
        records[i].job.checks?[n].heard = heard
        note(i, "check", "\(name): \(Self.explain(verdict, report))")
        if let heard, let line = Self.explain(heard) { note(i, "check", "\(name): \(line)") }
        let misheard = verdict.isRejected ? nil : misheard(i)
        if verdict.isRejected || misheard != nil {
            records[i].job.verdict = verdict
            let r = records[i]
            fetches[id]?.cancel()
            fetches[id] = nil
            fetchStarted[id] = nil
            // Busy until `next` has lined up another: letting go takes a while, and the loop would fetch this same copy again.
            busy.insert(id)
            streamQueue[id] = nil
            if r.job.state == .downloading { await sources[r.offer.candidate.source]?.cancel(r.offer) }
            let user = r.job.user, auth = auth
            Task { await auth.count(user, .rejected) }
            let label = report.grid.map { "Fake · likely \($0.codec.rawValue)" } ?? verdict.label
            log("job \(id): \(name) is \(misheard ?? label), dropping this copy")
            await next(id, because: misheard ?? label, rejected: true)
            saveSoon()
            return false
        }
        await offer(id, attempt: attempt, name)
        saveSoon()
        return true
    }

    /// A checked track, out to the phone: on the shelf (so `v1/catalog/tracks/{id}` serves it) and in `Job.playable`.
    /// Ids are tied to the copy, so a later copy's file of the same name never passes for one the phone has cached.
    private func offer(_ id: String, attempt: Int, _ name: String) async {
        guard let r = record(id) else { return }
        let file = folder(id).appending(path: name)
        let size = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        guard let t = LibrarySource.readTrack(file, size: size) else { return }
        let candidate = r.offer.candidate, album = candidate.kind == .album
        let albumID = stableID("a", "stream|\(id)|\(attempt)")
        let trackID = stableID("t", "stream|\(id)|\(attempt)|\(name)")
        await shelf.add(track: trackID, file: file, album: albumID, folder: album ? folder(id) : nil,
                        user: r.job.user ?? "", keep: r.keep ?? true)
        // Out of the owner's own folder, it's the owner's, whoever plays it.
        let owned = sources[candidate.source]?.archivesDeliveries == false, owners = await auth.isOwner(r.job.user)
        let theirs = !owned || owners || keeping.everyone
        // The record may have moved on while the shelf was busy.
        guard let i = index(id), records[i].job.attempt == attempt else { return }
        var detail = records[i].job.playable ?? CatalogAlbumDetail(
            album: CatalogAlbum(id: albumID, title: album ? (t.album ?? candidate.title) : (t.album ?? t.title),
                                artist: album ? (t.albumArtist ?? t.artist ?? candidate.artist) : (t.artist ?? candidate.artist),
                                year: candidate.year, songs: 0, seconds: 0, bytes: 0, hasCover: false),
            tracks: [])
        guard !detail.tracks.contains(where: { $0.id == trackID }) else { return }
        var track = CatalogTrack(id: trackID, title: t.title, artist: t.artist ?? detail.album.artist, number: t.number,
                                 seconds: t.seconds, bytes: t.bytes, format: t.format, file: name)
        track.keep = theirs
        detail.album.keep = theirs
        detail.tracks.append(track)
        detail.tracks.sort { ($0.number ?? .max, $0.file) < ($1.number ?? .max, $1.file) }
        detail.album.songs = detail.tracks.count
        detail.album.seconds = detail.tracks.reduce(0) { $0 + $1.seconds }
        detail.album.bytes = detail.tracks.reduce(0) { $0 + $1.bytes }
        let formats = Set(detail.tracks.map(\.format.short))
        detail.album.format = formats.count == 1 ? formats.first : nil
        records[i].job.playable = detail
        if detail.tracks.count == 1 { note(i, "send", "\(t.title) is ready to play: the phone streams it while the rest arrive.") }
    }

    /// Every track is in and checked: the worst decides, as for any request.
    private func decideStream(_ id: String) async {
        guard let i = index(id), records[i].job.state == .verifying, !streamCheckers.contains(id) else {
            busy.remove(id)
            return
        }
        let verdicts = (records[i].job.checks ?? []).compactMap(\.verdict)
        let verdict = verdicts.max { $0.severity < $1.severity } ?? .unplayable
        await checked(id, verdict)
    }

    /// A play-now request is done: its files are filed on the server, where the shelf keeps serving them. Kept: the
    /// library (or users/<name>), as a delivery would be. Not kept, or from a library already here: music/stream,
    /// for a week after it was last played.
    private func file(_ id: String, _ item: InboxItem) async {
        guard let i = index(id) else { return }
        let r = records[i]
        let archives = sources[r.offer.candidate.source]?.archivesDeliveries ?? true
        let kept = archives && r.keep != false
        let target = kept
            ? archiveFolder(for: item, owners: await auth.isOwner(r.job.user), user: r.job.user)
            : streamRoot.appending(path: "\(fileSafe(r.job.user ?? "unknown"))/\(id)")
        let source = folder(id)
        // Songs is shared: a different song that happens to have the same file name stays, and keeps its own id.
        let renamed = Self.move(source, into: target, keepOthers: item.kind != .album)
        await shelf.moved(from: source, to: target, renamed: renamed, coverHere: item.kind == .album)
        guard let i = index(id) else { return }
        records[i].job.state = .delivered
        records[i].finished = Date().timeIntervalSince1970
        let place = target.path.hasPrefix(config.music.path + "/") ? String(target.path.dropFirst(config.music.path.count + 1)) : target.lastPathComponent
        note(i, "done", kept
            ? "Played from search, and kept: it's in \(place) on the server now, so it plays from there next time."
            : archives ? "Played from search. Not kept: it waits in \(place) until a week after it was last played, then goes."
                : "Played from search. The originals stay where they were.")
        save()
        if kept {
            if let user = r.job.user, !(await auth.isOwner(user)) {
                await space.filed(item.files.reduce(0) { $0 + $1.bytes }, for: user, allowed: r.allowed == true)
            }
            if item.kind == .album, let user = r.job.user { await provenance.filed(target, by: user) }
            filed()
        } else if !archives, !(await auth.isOwner(r.job.user)) {
            await provenance.filed(target, by: await auth.owner)
        }
        log("job \(id): played, filed in \(place)")
    }

    // MARK: Finishing

    private func launchFinish(_ id: String) {
        guard !busy.contains(id), let r = record(id) else { return }
        busy.insert(id)
        let dir = folder(id)
        let candidate = r.offer.candidate
        let fakes = r.aside?.sending == true ? (r.job.checks ?? []).compactMap { c in c.madeFrom.map { (name: c.name, from: $0) } } : []
        Task.detached(priority: .utility) {
            // In the files themselves, before anything else happens to them. Without it they'd pass for lossless for good.
            for fake in fakes where !FLACTag.set(AudioFormat.madeFromTag, to: fake.from, in: dir.appending(path: fake.name)) {
                return await self.unmarked(id)
            }
            let (item, notes) = await Self.finish(id: id, dir: dir, candidate: candidate)
            await self.finished(id, item, notes: notes)
        }
    }

    private func unmarked(_ id: String) async {
        guard let i = index(id) else { return }
        records[i].aside = nil
        await next(id, because: "Couldn't mark it as lower quality", rejected: false)
    }

    /// Tags for the title, a cover for an album that came without one, and the file list the phone downloads.
    static func finish(id: String, dir: URL, candidate: Candidate) async -> (InboxItem, [String]) {
        let fm = FileManager.default
        var notes: [String] = []
        let files = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
            .filter { !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        let audio = files.filter { AudioFiles.playable.contains($0.pathExtension.lowercased()) }
        let tags = audio.first.map(Self.tags) ?? [:]
        let format = audio.first.flatMap(Self.format)

        var title = candidate.title, artist = candidate.artist
        if candidate.kind == .album {
            title = tags["ALBUM"] ?? title
            artist = tags["ALBUMARTIST"] ?? tags["ARTIST"] ?? artist
            if tags["ALBUM"] != nil { notes.append("Named it from the files' own tags: \(title)\(artist.map { " by \($0)" } ?? "").") }
            if let image = files.first(where: { AudioFiles.images.contains($0.pathExtension.lowercased()) }) {
                notes.append("The folder came with a cover (\(image.lastPathComponent)).")
            } else {
                notes.append("No cover in the folder. Asking MusicBrainz for the album, then the Cover Art Archive for its front cover.")
                switch await CoverFetcher.fetch(artist: artist, album: title, into: dir) {
                case true?: notes.append("Found the cover and saved it as cover.jpg.")
                case false?: notes.append("MusicBrainz didn't know this album well enough. It'll show the tracks' own art, if they have any.")
                case nil: notes.append("Couldn't reach MusicBrainz, so no cover this time.")
                }
            }
        } else {
            title = tags["TITLE"] ?? title
            artist = tags["ARTIST"] ?? artist
        }

        // Re-list: a fetched cover is a new file.
        let final = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
            .filter { !$0.lastPathComponent.hasPrefix(".") }
            .filter { candidate.kind == .album || AudioFiles.playable.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        let albumFolder = fileSafe(title)
        let entries = final.enumerated().map { n, url in
            InboxItem.File(id: "\(id)-\(n)",
                           path: candidate.kind == .album ? "\(albumFolder)/\(url.lastPathComponent)" : "Songs/\(url.lastPathComponent)",
                           bytes: Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0))
        }
        let item = InboxItem(id: id, kind: candidate.kind, title: title, artist: artist, verdict: .lossless, format: format,
                             files: entries)
        return (item, notes)
    }

    static func tags(_ url: URL) -> [String: String] {
        if url.pathExtension.lowercased() == "flac", let info = FLACReader.read(url) { return info.comments }
        return FFmpeg.probe(url)?.tags ?? [:]
    }

    static func format(_ url: URL) -> String? {
        if url.pathExtension.lowercased() == "flac", let info = FLACReader.read(url) {
            return AudioFormat(codec: "FLAC", sampleRate: info.sampleRate, bitDepth: info.bitDepth,
                               madeFrom: info.comments[AudioFormat.madeFromTag]).short
        }
        return FFmpeg.probe(url)?.format.short
    }

    private func finished(_ id: String, _ item: InboxItem, notes: [String]) async {
        busy.remove(id)
        guard let i = index(id), records[i].job.state == .finishing else { return }
        for text in notes { note(i, "cover", text) }
        var item = item
        item.verdict = records[i].job.verdict ?? .lossless
        item.playlist = records[i].job.playlist
        item.replaces = records[i].job.replaces
        if item.verdict == .lossy {
            let marked = item.format.flatMap { $0.hasSuffix(" quality") ? $0 : nil }
            records[i].job.lower = Self.quality(records[i].aside?.sending == true ? records[i].job.checks ?? [] : []) ?? marked ?? records[i].job.candidate.label
        }
        if records[i].job.stream == true { return await file(id, item) }
        // What was kept in case this didn't work out.
        records[i].aside = nil
        records[i].job.reason = nil
        try? FileManager.default.removeItem(at: asideFolder(id))
        records[i].item = item
        records[i].job.state = .ready
        let size = ByteCountFormatter.string(fromByteCount: item.files.reduce(0) { $0 + $1.bytes }, countStyle: .file)
        note(i, "send", "Ready. The phone fetches the \(item.files.count) files (\(size)) the next time it looks, and puts them in Music/\(item.kind == .album ? fileSafe(item.title) : "Songs").")
        saveSoon()
        log("job \(id): ready, \(item.files.count) files")
        let job = records[i].job
        Task { await notifier.ready(job, item) }
        Task { await shareAll(job) }
    }

    // MARK: Retrying

    /// This copy didn't work out. Try the next-best one, or give up with the reason.
    private func next(_ id: String, because reason: String, rejected: Bool) async {
        guard let r = record(id) else { return }
        // Busy until the next copy is lined up. The source can take a while to let go of this one, and the loop would take the
        // request for one a restart left behind: fetch the same copy again, and leave it busy, holding a slot, for good.
        busy.insert(id)
        defer { busy.remove(id) }
        if !rejected { await sources[r.offer.candidate.source]?.cancel(r.offer) }
        if r.job.stream == true {
            // The tracks already offered from this copy go with it; the phone keeps the ones it has.
            streamQueue[id] = nil
            await shelf.forget(folder(id))
        }
        try? FileManager.default.removeItem(at: folder(id))
        if !rejected, r.job.stream != true, await waitsForSource(id, r.offer) { return }
        guard let i = index(id) else { return }
        records[i].job.reason = reason
        records[i].job.progress = nil
        records[i].job.place = nil
        records[i].job.speed = nil
        records[i].job.eta = nil
        if records[i].job.attempt < Job.maxAttempts, !records[i].alternates.isEmpty {
            let alternate = records[i].alternates.removeFirst()
            swap(i, for: alternate, rejected: rejected)
            note(i, "retry", "\(reason). \(!rejected ? "Gave up on it" : records[i].aside?.offer.candidate.id == r.offer.candidate.id ? "Kept it in case nothing better comes" : "Deleted it"), and trying copy \(records[i].job.attempt) of up to \(Job.maxAttempts), from \(sourceName(alternate)) (\(alternate.candidate.label)).")
            log("job \(id): \(reason). Trying copy \(records[i].job.attempt)")
        } else if records[i].lower?.isEmpty == false, let lossy = records[i].lower?.removeFirst() {
            swap(i, for: lossy, rejected: rejected)
            note(i, "retry", "\(reason). That was the last lossless copy worth trying. You accept lower quality, so next is \(lossy.candidate.label), from \(sourceName(lossy)).")
            log("job \(id): \(reason). Trying \(lossy.candidate.label)")
        } else if sendAside(i) {
        } else {
            records[i].aside = nil
            try? FileManager.default.removeItem(at: asideFolder(id))
            records[i].job.state = rejected ? .rejected : .failed
            records[i].finished = Date().timeIntervalSince1970
            note(i, "fail", "\(reason). " + (records[i].alternates.isEmpty ? "No other copies left to try." : "That was the last of \(Job.maxAttempts) tries."))
            log("job \(id): \(reason). Giving up")
            let job = records[i].job
            // Someone pressing ▶ is in the app, watching it.
            if job.stream != true { Task { await notifier.failed(job, reason: rejected ? reason : nil) } }
        }
        saveSoon()
    }

    /// The source is away for now (restarting, offline, signed out). That says nothing about this copy, and the others there would fail
    /// the same way within seconds: the same one again in a while. After half a day it counts as failed.
    private func waitsForSource(_ id: String, _ offer: Offer) async -> Bool {
        guard let source = sources[offer.candidate.source], !(await source.status()).ready, let i = index(id) else {
            away[id] = nil
            return false
        }
        let since = away[id]?.since ?? Date()
        guard Date().timeIntervalSince(since) < 43200 else { return false }
        if away[id] == nil {
            note(i, "queue", "\(source.name) can't be reached right now. It's asked again every \(Int(pacing.away)) s.")
            log("job \(id): \(source.name) is away, so this waits for it")
        }
        away[id] = (since, Date().addingTimeInterval(pacing.away))
        records[i].job.progress = nil
        records[i].job.place = nil
        records[i].job.speed = nil
        records[i].job.eta = nil
        records[i].job.files = nil
        records[i].job.state = .queued
        saveSoon()
        return true
    }

    /// Lines up another copy.
    private func swap(_ i: Int, for offer: Offer, rejected: Bool) {
        if rejected, let checks = records[i].job.checks {
            records[i].job.rejectedChecks = checks
            records[i].job.rejectedCopy = records[i].job.attempt
        }
        records[i].offer = offer
        records[i].job.candidate = offer.candidate
        records[i].job.attempt += 1
        records[i].job.verdict = nil
        records[i].job.files = nil
        records[i].job.checks = nil
        records[i].job.playable = nil
        records[i].job.state = .queued
    }

    private func sourceName(_ offer: Offer) -> String {
        sources[offer.candidate.source]?.name ?? offer.candidate.source
    }

    // MARK: Bookkeeping

    /// Inbox folders no request owns (left by a crash, or by a jobs.json from an older version): nothing will ever
    /// deliver them. Only folders named like a job id are touched.
    private func removeOrphans() {
        let known = Set(records.map(\.job.id))
        let folders = (try? FileManager.default.contentsOfDirectory(at: config.inbox, includingPropertiesForKeys: nil)) ?? []
        let kept = Set(records.filter { $0.aside != nil && $0.aside?.sending != true }.map { $0.job.id + "-aside" })
        for folder in folders where [11, 17].contains(folder.lastPathComponent.count) && folder.lastPathComponent.hasPrefix("j")
            && (folder.lastPathComponent.count == 11 || folder.lastPathComponent.hasSuffix("-aside"))
            && !known.contains(folder.lastPathComponent) && !kept.contains(folder.lastPathComponent) {
            try? FileManager.default.removeItem(at: folder)
            log("removed \(folder.lastPathComponent) from the inbox: no request owns it")
        }
    }

    /// A line in the job's story. Capped, so an album of 40 tracks doesn't grow it without end.
    private func note(_ i: Int, _ stage: String, _ text: String) {
        var steps = records[i].job.steps ?? []
        steps.append(Job.Step(at: Date().timeIntervalSince1970, stage: stage, text: text))
        if steps.count > 150 { steps.removeFirst(steps.count - 150) }
        records[i].job.steps = steps
    }

    private func folder(_ id: String) -> URL { config.inbox.appending(path: id) }
    private func index(_ id: String) -> Int? { records.firstIndex { $0.job.id == id } }
    private func record(_ id: String) -> Record? { index(id).map { records[$0] } }
    /// Writes every request down, now: for what somebody did, and for what nothing else would bring back.
    private func save() {
        store.save(records)
        // One being written meanwhile is older than this, and lands on top of it: once more after that.
        unwritten = writing
    }

    /// For how requests are getting on, which changes all the time: written in the background, all at once, every few
    /// seconds. The file has every request's whole story in it, so with a thousand of them it's megabytes, and writing it at
    /// each step of each download once took all the time the server had. A crash costs those seconds: a request picks up
    /// from where it was.
    private func saveSoon() {
        unwritten = true
        guard writer == nil else { return }
        writer = Task {
            while unwritten {
                try? await Task.sleep(for: .seconds(Self.saveEvery))
                await write()
            }
            writer = nil
        }
    }

    private func write() async {
        guard unwritten, !writing else { return }
        unwritten = false
        writing = true
        let store = store, records = records
        await Task.detached(priority: .utility) { store.save(records) }.value
        writing = false
    }

    /// What `saveSoon` still has to write, when the server is stopping.
    func flush() async {
        while writing { try? await Task.sleep(for: .milliseconds(50)) }
        if unwritten { save() }
    }

    /// Finished jobs stay listed for a week, then go. Play-now songs that weren't kept go a week after their last play.
    private func prune() {
        let cutoff = Date().timeIntervalSince1970 - 7 * 86400
        let before = records.count
        records.removeAll { ($0.finished ?? .infinity) < cutoff }
        if records.count != before { saveSoon() }
        let shelf = shelf, root = streamRoot
        Task { await shelf.sweep(streamRoot: root) }
    }

    static func audioFiles(in dir: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { AudioFiles.playable.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// 1_200_000 → "1.2 MB/s"
    static func rate(_ bytesPerSecond: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file) + "/s"
    }

    /// 75 → "1 min 15 s"
    static func duration(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return s < 60 ? "\(s) s" : s < 3600 ? "\(s / 60) min \(s % 60) s" : "\(s / 3600) h \(s / 60 % 60) min"
    }
}
