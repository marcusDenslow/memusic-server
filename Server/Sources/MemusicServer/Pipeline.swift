import Foundation
import MeMusicCore

/// Requests, from asking the source to the inbox:
///
///     queued → downloading (the source's fetch) → verifying → finishing (cover) → ready → delivered
///                                                    │
///                              fake / won't play ────┴──→ next-best copy (queued again), up to 3 tries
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
public actor Pipeline {
    struct Record: Codable {
        var job: Job
        /// The copy being fetched, and the ones to fall back on, best first.
        var offer: Offer
        var alternates: [Offer]
        /// Set once it's checked and ready.
        var item: InboxItem?
        var finished: Double?
    }

    private let config: ServerConfig
    private let auth: Auth
    private let sources: [String: any Source]
    private let store: JSONFile<[Record]>
    private var records: [Record]
    /// Jobs with a fetch, check or cover lookup in flight, so the loop doesn't start a second one.
    private var busy: Set<String> = []
    private var fetches: [String: Task<Void, Never>] = [:]
    private var loop: Task<Void, Never>?
    /// When each user's last fetch started, so users of the same priority take turns.
    private var lastStart: [String: Date] = [:]

    /// How many requests fetch at once…
    static let parallel = 2
    /// …plus this many more, only for the top-priority user's own requests (not imports).
    static let express = 1

    public init(config: ServerConfig, auth: Auth, sources: [any Source]) {
        self.config = config
        self.auth = auth
        self.sources = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let url = config.data.appending(path: "jobs.json")
        store = JSONFile(url: url)
        if let loaded = store.load() {
            records = loaded
        } else {
            records = []
            // Written by an older version (before sources were plugins): keep it aside rather than lose it silently.
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.moveItem(at: url, to: config.data.appending(path: "jobs-old-\(Int(Date().timeIntervalSince1970)).json"))
                log("jobs.json was from an older version; moved it aside and started a fresh list")
            }
        }
    }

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

    func add(_ offer: Offer, alternates: [Offer], playlist: String?, importID: String? = nil, user: String) -> Job {
        var job = Job(id: "j" + randomToken(10), candidate: offer.candidate, playlist: playlist)
        job.importID = importID
        job.user = user
        let auth = auth
        Task { await auth.count(user, .request) }
        records.append(Record(job: job, offer: offer, alternates: alternates))
        let i = records.count - 1
        let others = alternates.count
        note(i, "ask", "Requested \(offer.candidate.title) as \(offer.candidate.label) from \(sourceName(offer))"
            + (others > 0 ? ". \(others) other \(others == 1 ? "copy" : "copies") of it to fall back on." : "."))
        save()
        log("job \(job.id) for \(user): \(offer.candidate.title) (\(offer.candidate.label)) from \(sourceName(offer)), \(others) other copies")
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
        if r.job.state == .downloading || r.job.state == .queued { await sources[r.offer.candidate.source]?.cancel(r.offer) }
        try? FileManager.default.removeItem(at: folder(id))
        records.removeAll { $0.job.id == id }
        busy.remove(id)
        save()
        log("job \(id): cancelled")
        return true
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
        let bytes = item.files.reduce(Int64(0)) { $0 + $1.bytes }
        let auth = auth
        Task { await auth.count(user, .delivered(bytes: bytes)) }
        let archive = owners ? config.library : config.music.appending(path: "users/\(fileSafe(user ?? "unknown"))")
        let fm = FileManager.default
        let source = folder(id)
        guard sources[records[i].offer.candidate.source]?.archivesDeliveries ?? true else {
            // It came from a library the user already has: the phone has its copy, nothing to keep here.
            try? fm.removeItem(at: source)
            records[i].job.state = .delivered
            records[i].item = nil
            records[i].finished = Date().timeIntervalSince1970
            note(i, "done", "The phone has all \(item.files.count) files. The originals stay where they were.")
            save()
            log("job \(id): delivered")
            return true
        }
        let target = item.kind == .album
            ? archive.appending(path: fileSafe([item.artist, item.title].compactMap { $0 }.joined(separator: " - ")))
            : archive.appending(path: "Songs")
        try? fm.createDirectory(at: target, withIntermediateDirectories: true)
        for file in (try? fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)) ?? [] {
            let dest = target.appending(path: file.lastPathComponent)
            try? fm.removeItem(at: dest)
            try? fm.moveItem(at: file, to: dest)
        }
        try? fm.removeItem(at: source)
        records[i].job.state = .delivered
        records[i].item = nil
        records[i].finished = Date().timeIntervalSince1970
        note(i, "done", "The phone has all \(item.files.count) files. The server's copy moved to \(owners ? "library" : "users/\(fileSafe(user ?? "unknown"))")/\(target.lastPathComponent).")
        save()
        log("job \(id): delivered, archived to \(target.lastPathComponent)")
        return true
    }

    // MARK: The loop

    private func tick() async {
        prune()
        // After a restart, pick fetches back up.
        for r in records where r.job.state == .downloading && !busy.contains(r.job.id) { launchFetch(r.job.id) }
        if records.contains(where: { $0.job.state == .queued }) {
            let priority = await auth.priorities()
            startWaiting(priority)
        }
        // Checks and covers that aren't running (after a restart, say).
        for r in records where !busy.contains(r.job.id) {
            switch r.job.state {
            case .verifying: launchCheck(r.job.id)
            case .finishing: launchFinish(r.job.id)
            default: break
            }
        }
    }

    /// Start what's waiting, in turn order, while there are slots.
    private func startWaiting(_ priority: [String: Int]) {
        let top = priority.values.max() ?? 0
        struct Waiting { let id: String; let express: Bool; let who: Requester; let last: Date; let created: Double }
        let waiting = records.filter { $0.job.state == .queued }.map { r -> Waiting in
            let user = r.job.user ?? ""
            let rank = priority[user] ?? Int.min / 2
            return Waiting(id: r.job.id, express: r.job.importID == nil && rank >= top,
                           who: Requester(user: user, priority: rank, background: r.job.importID != nil),
                           last: lastStart[user] ?? .distantPast, created: r.job.created)
        }.sorted { a, b in
            if a.express != b.express { return a.express }
            return Requester.before(a.who, a.last, b.who, b.last) ?? (a.created < b.created)
        }
        var running = records.filter { $0.job.state == .downloading && busy.contains($0.job.id) }.count
        for w in waiting where running < (w.express ? Self.parallel + Self.express : Self.parallel) {
            launchFetch(w.id)
            running += 1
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
        let resuming = records[i].job.state == .downloading
        records[i].job.state = .downloading
        if !resuming { records[i].job.progress = 0 }
        save()
        let dir = folder(id)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fetches[id] = Task {
            do {
                try await source.fetch(offer, into: dir) { event in await self.fetchEvent(id, event) }
                self.fetched(id)
            } catch is CancellationError {
            } catch {
                await self.fetchFailed(id, error)
            }
        }
    }

    private func fetchEvent(_ id: String, _ event: FetchEvent) {
        guard let i = index(id), records[i].job.state == .downloading else { return }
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
        }
        save()
    }

    private func fetchFailed(_ id: String, _ error: Error) async {
        busy.remove(id)
        fetches[id] = nil
        await next(id, because: (error as? FetchFailure)?.reason ?? error.localizedDescription, rejected: false)
    }

    private func fetched(_ id: String) {
        busy.remove(id)
        fetches[id] = nil
        guard let i = index(id), records[i].job.state == .downloading else { return }
        records[i].job.state = .verifying
        records[i].job.progress = nil
        records[i].job.place = nil
        records[i].job.speed = nil
        records[i].job.eta = nil
        save()
        log("job \(id): fetched, checking")
        launchCheck(id)
    }

    // MARK: Checking

    /// Every track gets the playability check; lossless ones also get the spectrum check. The worst track decides.
    private func launchCheck(_ id: String) {
        guard !busy.contains(id), let i = index(id) else { return }
        busy.insert(id)
        let audio = Self.audioFiles(in: folder(id))
        records[i].job.checks = audio.map { Job.TrackCheck(name: $0.lastPathComponent, state: "waiting") }
        note(i, "check", "Checking \(audio.count) \(audio.count == 1 ? "track" : "tracks"), one at a time: decode the first two minutes, "
            + "average the spectrum, look for a cliff. An MP3 turned into FLAC still has the cutoff the MP3 encoder made.")
        save()
        Task.detached(priority: .utility) {
            var verdict: Verdict = audio.isEmpty ? .unplayable : .lossy
            for (n, file) in audio.enumerated() {
                await self.trackStarted(id, n)
                let lossless = Self.isLossless(file)
                let report = await Verifier.inspect(file, lossless: lossless)
                let track = Self.verdict(report.result, lossless: lossless)
                await self.trackChecked(id, n, track, report)
                if track.severity > verdict.severity { verdict = track }
                if verdict == .unplayable { break }
            }
            await self.checked(id, verdict)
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
        records[i].job.checks?[n].sampleRate = report.sampleRate > 0 ? report.sampleRate : nil
        let why: String = switch verdict {
        case .lossless: "the highs fade out gradually, with no cliff anywhere below \(AudioFormat.khz(min(report.sampleRate / 2, 48000))) kHz. Really lossless."
        case let .transcode(khz): "everything above \(AudioFormat.khz(khz * 1000)) kHz drops off a cliff into a flat floor. That's the cutoff an \(Verifier.likelySource(khz)) encoder leaves: a fake."
        case .upsampled: "nothing at all above 25 kHz. A CD master saved at a hi-res rate: real, but not hi-res."
        case .unplayable: "the iPhone's decoder can't read it."
        case .lossy: "MP3/AAC on purpose. It plays fine; there's no lossless claim to check."
        default: verdict.label
        }
        note(i, "check", "\(name): \(why)")
    }

    private func checked(_ id: String, _ verdict: Verdict) async {
        busy.remove(id)
        guard let i = index(id), records[i].job.state == .verifying else { return }
        records[i].job.verdict = verdict
        for n in records[i].job.checks?.indices ?? 0 ..< 0 where records[i].job.checks?[n].state != "done" {
            records[i].job.checks?[n].state = "skipped"
        }
        log("job \(id): \(verdict.label)")
        if verdict.isRejected {
            let user = records[i].job.user, auth = auth
            Task { await auth.count(user, .rejected) }
            try? FileManager.default.removeItem(at: folder(id))
            await next(id, because: verdict.label, rejected: true)
            return
        }
        note(i, "check", "Passed: \(verdict.label). The worst track decides for the whole album.")
        records[i].job.state = .finishing
        save()
        launchFinish(id)
    }

    // MARK: Finishing

    private func launchFinish(_ id: String) {
        guard !busy.contains(id), let r = record(id) else { return }
        busy.insert(id)
        let dir = folder(id)
        let candidate = r.offer.candidate
        Task.detached(priority: .utility) {
            let (item, notes) = await Self.finish(id: id, dir: dir, candidate: candidate)
            await self.finished(id, item, notes: notes)
        }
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
            return AudioFormat(codec: "FLAC", sampleRate: info.sampleRate, bitDepth: info.bitDepth).short
        }
        return FFmpeg.probe(url)?.format.short
    }

    private func finished(_ id: String, _ item: InboxItem, notes: [String]) {
        busy.remove(id)
        guard let i = index(id), records[i].job.state == .finishing else { return }
        for text in notes { note(i, "cover", text) }
        var item = item
        item.verdict = records[i].job.verdict ?? .lossless
        item.playlist = records[i].job.playlist
        records[i].item = item
        records[i].job.state = .ready
        let size = ByteCountFormatter.string(fromByteCount: item.files.reduce(0) { $0 + $1.bytes }, countStyle: .file)
        note(i, "send", "Ready. The phone fetches the \(item.files.count) files (\(size)) the next time it looks, and puts them in Music/\(item.kind == .album ? fileSafe(item.title) : "Songs").")
        save()
        log("job \(id): ready, \(item.files.count) files")
    }

    // MARK: Retrying

    /// This copy didn't work out. Try the next-best one, or give up with the reason.
    private func next(_ id: String, because reason: String, rejected: Bool) async {
        guard let r = record(id) else { return }
        if !rejected { await sources[r.offer.candidate.source]?.cancel(r.offer) }
        try? FileManager.default.removeItem(at: folder(id))
        guard let i = index(id) else { return }
        records[i].job.reason = reason
        records[i].job.progress = nil
        records[i].job.place = nil
        records[i].job.speed = nil
        records[i].job.eta = nil
        if records[i].job.attempt < Job.maxAttempts, !records[i].alternates.isEmpty {
            let alternate = records[i].alternates.removeFirst()
            if rejected, let checks = records[i].job.checks {
                records[i].job.rejectedChecks = checks
                records[i].job.rejectedCopy = records[i].job.attempt
            }
            records[i].offer = alternate
            records[i].job.candidate = alternate.candidate
            records[i].job.attempt += 1
            records[i].job.verdict = nil
            records[i].job.files = nil
            records[i].job.checks = nil
            records[i].job.state = .queued
            note(i, "retry", "\(reason). \(rejected ? "Deleted it" : "Gave up on it"), and trying copy \(records[i].job.attempt) of up to \(Job.maxAttempts), from \(sourceName(alternate)) (\(alternate.candidate.label)).")
            log("job \(id): \(reason). Trying copy \(records[i].job.attempt)")
        } else {
            records[i].job.state = rejected ? .rejected : .failed
            records[i].finished = Date().timeIntervalSince1970
            note(i, "fail", "\(reason). " + (records[i].alternates.isEmpty ? "No other copies left to try." : "That was the last of \(Job.maxAttempts) tries."))
            log("job \(id): \(reason). Giving up")
        }
        save()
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
        for folder in folders where folder.lastPathComponent.count == 11 && folder.lastPathComponent.hasPrefix("j")
            && !known.contains(folder.lastPathComponent) {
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
    private func save() { store.save(records) }

    /// Finished jobs stay listed for a week, then go.
    private func prune() {
        let cutoff = Date().timeIntervalSince1970 - 7 * 86400
        let before = records.count
        records.removeAll { ($0.finished ?? .infinity) < cutoff }
        if records.count != before { save() }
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
