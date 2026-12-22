import ArgumentParser
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import MemusicServer
import MeMusicCore

@main
struct Memusic: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "memusic",
        abstract: "meMusic Server: search for music from your iPhone, fetch it at home, check it's really lossless, deliver it.",
        version: MemusicServer.version,
        subcommands: [Serve.self, Pair.self, Users.self, Devices.self, Joins.self, Retention.self, Backups.self, Search.self, Get.self, Jobs.self, Inbox.self,
                      Cancel.self, Verify.self, Status.self]
    )
}

// MARK: - Daemon

struct Serve: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Run the server (what Docker runs). Settings come from MEMUSIC_* environment variables.")

    func run() async throws {
        let config = ServerConfig.fromEnvironment()
        try await MemusicServer.run(config, sources: Self.sources(config))
    }

    /// The sources this server has, from its settings: the built-in music folder, then each plugin.
    static func sources(_ config: ServerConfig) -> [any Source] {
        var sources: [any Source] = []
        if !config.libraryPaths.isEmpty {
            sources.append(LibrarySource(roots: config.libraryPaths, cache: config.data.appending(path: "library-index.json")))
        }
        for plugin in config.plugins {
            sources.append(RemoteSource(id: plugin.id, url: plugin.url, key: config.pluginKey))
        }
        return sources
    }
}

// MARK: - Talking to the server

/// Where the server is and how to prove we're allowed: on the server's own machine, its admin token.
struct Connection: ParsableArguments {
    @Option(help: "Server address. Default: this machine, on MEMUSIC_PORT.")
    var server: String?

    @Option(help: "Token. Default: MEMUSIC_TOKEN, else the server's own token in MEMUSIC_DATA.")
    var token: String?

    var client: Client {
        get throws {
            let env = ProcessInfo.processInfo.environment
            let config = ServerConfig.fromEnvironment()
            let base = server ?? env["MEMUSIC_SERVER"] ?? "http://127.0.0.1:\(config.port)"
            guard let url = URL(string: base) else { throw ValidationError("Not an address: \(base)") }
            let token = token ?? env["MEMUSIC_TOKEN"]
                ?? (try? String(contentsOf: config.data.appending(path: "admin-token"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
            return Client(base: url, token: token)
        }
    }
}

struct Client {
    let base: URL
    let token: String?

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Hummingbird's error shape: {"error":{"message":"…"}}
    struct ErrorBody: Decodable {
        struct Inner: Decodable { let message: String }
        let error: Inner
    }

    func get<T: Decodable>(_ path: String, as _: T.Type = T.self) async throws -> T {
        try JSONDecoder().decode(T.self, from: await send("GET", path, body: Optional<Int>.none))
    }

    func post<T: Decodable>(_ path: String, _ body: some Encodable, as _: T.Type = T.self) async throws -> T {
        try JSONDecoder().decode(T.self, from: await send("POST", path, body: body))
    }

    func delete(_ path: String) async throws {
        _ = try await send("DELETE", path, body: Optional<Int>.none)
    }

    func send(_ method: String, _ path: String, body: (some Encodable)?) async throws -> Data {
        // appending(path:) escapes a "?", so a query goes on separately.
        let split = path.split(separator: "?", maxSplits: 1).map(String.init)
        var url = base.appending(path: split[0])
        if split.count == 2, var c = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            c.percentEncodedQuery = split[1]
            url = c.url ?? url
        }
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = method
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(body)
        }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: req)
        } catch {
            throw Failure(message: "Can't reach the server at \(base.absoluteString) (\(error.localizedDescription)). Is `memusic serve` running?")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200 ..< 300).contains(status) else {
            let message = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error.message
            throw Failure(message: message ?? "The server answered \(status)")
        }
        return data
    }
}

// MARK: - Pairing

struct Pair: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Make a one-time code (10 minutes) to pair an iPhone.",
                                                    discussion: "Without --user the phone is the owner's. A new --user is created with priority 0 (the owner has 10).")
    @OptionGroup var connection: Connection
    @Option(help: "Pair it for this user (created if new). They only see their own requests.") var user: String?
    @Option(help: "Give that user this priority: higher goes first at the sources.") var priority: Int?
    @Option(help: "Make an invite link to send instead, good for this many days (1–30). Its code is long, so it's only usable as the link.")
    var days: Int?
    @Flag(help: "Don't draw the QR code.") var noQR = false

    struct Body: Encodable { let user: String?; let priority: Int?; let days: Int? }

    /// The link as a QR code, for the iPhone's camera (or meMusic's Scan): only on a terminal, never into a log.
    func showQR(_ link: String, _ caption: String) {
        guard !noQR, isatty(STDOUT_FILENO) != 0, let qr = QRCode(link) else { return }
        print(caption + "\n")
        print(qr.terminal(), terminator: "")
        print("")
    }

    func run() async throws {
        let code: PairCode = try await connection.client.post("v1/admin/pair", Body(user: user, priority: priority, days: days))
        if let days {
            print("""

              Invite\(user.map { " for \($0)" } ?? "")   (works once, for \(days) day\(days == 1 ? "" : "s"))

            """)
            if let web = code.invite {
                print("""
                Text them this link. It opens meMusic and connects it by itself (or a page with a button that does,
                and the App Store if they don't have meMusic yet):

                  \(web)

                Or, opened straight on an iPhone with meMusic (Notes, AirDrop; Messages won't make it tappable):

                  \(code.link)

                You can also make invites from your iPhone: Settings → Servers → this server → Invite someone.

                """)
                showQR(web, "Or have them point their camera at this:")
            } else {
                print("""
                Open this on their iPhone (Notes, AirDrop; Messages won't make it tappable). It pairs by itself:

                  \(code.link)

                Tip: with an https:// address first in MEMUSIC_URLS (./setup.sh can set one up), or MEMUSIC_SITE_URL set,
                this prints a web link you can text instead.

                """)
            }
            if code.urls.isEmpty { print("Warning: MEMUSIC_URLS is empty, so the link has no address in it. Set it first.\n") }
            return
        }
        print("""

          Pairing code   \(code.code.prefix(3)) \(code.code.suffix(3))     (works once, for 10 minutes\(user.map { ", for \($0)" } ?? ""))

        On the iPhone: meMusic → your picture → Settings → Server → Pair with a server.
        """)
        if code.urls.isEmpty {
            print("Enter this server's address (e.g. http://<tailscale-ip>:8484) and the code.")
            print("Tip: set MEMUSIC_URLS so this can list the addresses for you.\n")
        } else {
            print("Address: \(code.urls.joined(separator: "  or  "))")
            print("Or open this link on the iPhone (AirDrop / Notes / Messages), which fills in both:\n  \(code.link)\n")
            showQR(code.link, "Or scan this with the iPhone's camera, or in meMusic's pairing sheet (Scan):")
        }
    }
}

struct Devices: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List paired devices, or unpair one.")
    @OptionGroup var connection: Connection
    @Option(help: "Unpair the device with this name.") var unpair: String?
    @Option(help: "Only that user's device of that name (phones are often all called \"iPhone\").") var user: String?

    struct Device: Decodable { let name: String; let paired: Double; let lastSeen: Double?; let user: String? }

    func run() async throws {
        let client = try connection.client
        if let unpair {
            let query = user.map { "?user=" + ($0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? $0) } ?? ""
            try await client.delete("v1/admin/devices/\(unpair)" + query)
            print("Unpaired \(unpair)\(user.map { " (\($0))" } ?? "").")
            return
        }
        let devices: [Device] = try await client.get("v1/admin/devices")
        if devices.isEmpty { print("Nothing paired yet. Run `memusic pair`."); return }
        for d in devices {
            let seen = d.lastSeen.map { "last seen " + Date(timeIntervalSince1970: $0).formatted(.relative(presentation: .named)) } ?? "never used"
            print("\(d.name)\(d.user.map { " (\($0))" } ?? "")  ·  paired \(Date(timeIntervalSince1970: d.paired).formatted(date: .abbreviated, time: .omitted))  ·  \(seen)")
        }
    }
}

struct Joins: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "People on your Wi-Fi asking to join: list them, let one in, or turn one away.",
        discussion: """
        With MEMUSIC_JOIN=ask, a phone on the server's own Wi-Fi can ask to join from meMusic (Add a server). Each \
        becomes a new user at MEMUSIC_JOIN_PRIORITY (-1), and a request waits 15 minutes. The owner's phone can answer \
        too: Settings → Servers → Join requests.
        """)
    @OptionGroup var connection: Connection
    @Argument(help: "approve or deny.") var action: Action?
    @Argument(help: "The name they asked for.") var name: String?

    enum Action: String, ExpressibleByArgument { case approve, deny }

    func run() async throws {
        let client = try connection.client
        let pending: [JoinPending] = try await client.get("v1/joins")
        guard let action else {
            if pending.isEmpty { print("Nobody's asking to join."); return }
            for p in pending {
                let asked = Date(timeIntervalSince1970: p.created).formatted(.relative(presentation: .named))
                let left = max(0, Int(((p.expires - Date().timeIntervalSince1970) / 60).rounded(.up)))
                print("\(Table.pad(p.user, 16))  \(Table.pad(p.device, 24))  \(Table.pad(p.address, 16))  asked \(asked), \(left) min left")
            }
            print("\nLet one in: memusic joins approve NAME   ·   Turn one away: memusic joins deny NAME")
            return
        }
        guard let name else { throw ValidationError("Say who: memusic joins \(action.rawValue) NAME") }
        guard let request = pending.first(where: { $0.user.lowercased() == name.lowercased() }) else {
            throw ValidationError(pending.isEmpty ? "Nobody's asking to join." : "Nobody called \(name) is asking. Waiting: \(pending.map(\.user).joined(separator: ", ")).")
        }
        _ = try await client.send("POST", "v1/joins/\(request.id)/\(action.rawValue)", body: Optional<Int>.none)
        print(action == .approve ? "Let \(request.user) in. Their phone connects by itself in a few seconds." : "Turned \(request.user) away.")
    }
}

struct Retention: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "How long music stays on the server: for good (the default), or so many days after it came.",
        discussion: """
        Covers what the server filed itself (its library and each person's own folder), never your own music folders \
        (MEMUSIC_LIBRARY_PATHS). An album goes once its newest file is older than that, loose songs one by one, and \
        songs a playlist on the server still needs stay. What goes sits in the server's trash for a week first.

          memusic retention            what it's set to
          memusic retention 90         delete music 90 days after it comes (shows what goes now; add --yes to do it)
          memusic retention forever    keep everything
        """)
    @OptionGroup var connection: Connection
    @Argument(help: "A number of days, or forever.") var setting: String?
    @Flag(help: "Do it, even if it deletes music straight away.") var yes = false

    struct Body: Encodable { let days: Int? }

    func run() async throws {
        let client = try connection.client
        let size = { (b: Int64) in ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }
        guard let setting else {
            let now: RetentionSetting = try await client.get("v1/owner/retention")
            print(now.days.map { "Music is deleted \($0) days after it comes." } ?? "Music is kept for good.")
            return
        }
        if setting.lowercased() == "forever" {
            _ = try await client.send("PUT", "v1/owner/retention", body: Body(days: nil))
            print("Music is kept for good.")
            return
        }
        guard let days = Int(setting), (7 ... 3650).contains(days) else {
            throw ValidationError("Say a number of days (7 to 3650), or forever.")
        }
        let preview: RetentionSetting = try await client.get("v1/owner/retention?days=\(days)")
        let goes = preview.albums + preview.songs
        if goes > 0, !yes {
            print("""
            Music older than \(days) days goes straight away: \(preview.albums == 1 ? "1 album" : "\(preview.albums) albums") and \(preview.songs == 1 ? "1 song" : "\(preview.songs) songs"), \(size(preview.bytes)).
            It sits in the server's trash for a week first. Run it again with --yes to go ahead.
            """)
            return
        }
        _ = try await client.send("PUT", "v1/owner/retention", body: Body(days: days))
        print("Music is deleted \(days) days after it comes." + (goes > 0 ? " \(goes) went to the trash just now." : ""))
    }
}

struct Users: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Who uses this server, their priority, and how much each has asked of it.",
        discussion: """
        Higher priority goes first everywhere: searches at sources with limits, download slots, playlist imports. People typing go \
        before imports either way, and the top-priority user's own requests get an extra download slot, so they start \
        at once. Users of the same priority take turns.
        """)
    @OptionGroup var connection: Connection
    @Argument(help: "A user, to change their priority or remove them.") var name: String?
    @Option(help: "Their new priority.") var priority: Int?
    @Flag(help: "Take them off the server: their phones are unpaired. What they got stays, and their name can't be joined with; inviting it again brings them back.")
    var remove = false

    struct User: Decodable {
        struct Usage: Decodable { let searches: Int; let requests: Int; let delivered: Int; let bytes: Int64; let rejected: Int; let lastActive: Double? }
        let name: String; let priority: Int; let owner: Bool; let devices: [String]; let usage: Usage
    }

    func run() async throws {
        let client = try connection.client
        if let name, remove {
            // Escaped on the way: the address is built with appending(path:).
            try await client.delete("v1/owner/users/\(name)")
            print("Removed \(name). Their phones are unpaired.")
            return
        }
        if let name {
            guard let priority else { throw ValidationError("Say the new priority: memusic users \(name) --priority 5, or --remove") }
            struct Body: Encodable { let priority: Int }
            _ = try await client.send("PUT", "v1/admin/users/\(name)", body: Body(priority: priority))
            print("\(name): priority \(priority).")
            return
        }
        let users: [User] = try await client.get("v1/admin/users")
        print("\(Table.pad("USER", 14))  \(Table.pad("PRIO", 4, right: true))  \(Table.pad("SEARCHES", 8, right: true))  \(Table.pad("REQUESTS", 8, right: true))  \(Table.pad("DELIVERED", 9, right: true))  \(Table.pad("SIZE", 9, right: true))  \(Table.pad("FAKES", 5, right: true))  LAST ACTIVE · PHONES")
        for u in users {
            let seen = u.usage.lastActive.map { Date(timeIntervalSince1970: $0).formatted(.relative(presentation: .named)) } ?? "never"
            let phones = u.devices.isEmpty ? "no phone yet" : u.devices.joined(separator: ", ")
            print("\(Table.pad(u.name + (u.owner ? " ★" : ""), 14))  \(Table.pad(String(u.priority), 4, right: true))  \(Table.pad(String(u.usage.searches), 8, right: true))  \(Table.pad(String(u.usage.requests), 8, right: true))  \(Table.pad(String(u.usage.delivered), 9, right: true))  \(Table.pad(ByteCountFormatter.string(fromByteCount: u.usage.bytes, countStyle: .file), 9, right: true))  \(Table.pad(String(u.usage.rejected), 5, right: true))  \(seen) · \(phones)")
        }
    }
}

struct Backups: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Phones' backups on this server: whose, how big, from when.",
                                                    discussion: "Phones back themselves up from Settings → Backup. Each file is stored once per user, however many backups have it.")
    @OptionGroup var connection: Connection

    struct Store: Decodable {
        struct Summary: Decodable { let device: String; let made: Double; let songs: Int; let files: Int; let bytes: Int64 }
        let user: String
        let stored: Int64
        let backups: [Summary]
    }

    func run() async throws {
        let stores: [Store] = try await connection.client.get("v1/admin/backups")
        guard stores.contains(where: { !$0.backups.isEmpty }) else { print("No backups yet. Phones make them from Settings → Backup."); return }
        let size = { (b: Int64) in ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }
        for store in stores where !store.backups.isEmpty {
            print("\(store.user)  ·  \(size(store.stored)) on disk")
            for b in store.backups {
                let when = Date(timeIntervalSince1970: b.made).formatted(.relative(presentation: .named))
                print("  \(Table.pad(b.device, 24))  \(Table.pad(b.songs == 1 ? "1 song" : "\(b.songs) songs", 12, right: true))  \(Table.pad(size(b.bytes), 9, right: true))  \(when)")
            }
        }
    }
}

// MARK: - Searching and requesting

/// The last search's results, so `memusic get 3` knows what 3 was.
struct LastSearch: Codable {
    let id: String
    let candidates: [String]

    static var file: URL {
        let dir = FileManager.default.temporaryDirectory
        return dir.appending(path: "memusic-last-search-\(getuid()).json")
    }
}

struct Search: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Search every source. Results re-rank as answers come in; pick one with `memusic get N`.")
    @OptionGroup var connection: Connection
    @Argument(parsing: .remaining, help: "What to look for.") var words: [String]

    func run() async throws {
        let client = try connection.client
        let query = words.joined(separator: " ")
        guard !query.isEmpty else { throw ValidationError("Say what to search for: memusic search heaven or las vegas") }
        var results: SearchResults = try await client.post("v1/searches", SearchRequest(query: query))
        let interactive = isatty(STDOUT_FILENO) != 0
        while !results.done {
            if interactive {
                FileHandle.standardOutput.write(Data("\rSearching for “\(query)”…  \(results.responses) answers, \(results.candidates.count) results ".utf8))
            }
            try await Task.sleep(for: .milliseconds(700))
            results = try await client.get("v1/searches/\(results.id)")
        }
        if interactive { FileHandle.standardOutput.write(Data("\r\u{1b}[2K".utf8)) }
        if let error = results.error { throw Client.Failure(message: error) }
        guard !results.candidates.isEmpty else {
            print("Nothing found for “\(query)” (\(results.responses) answers). Try fewer or different words.")
            return
        }
        try JSONEncoder().encode(LastSearch(id: results.id, candidates: results.candidates.map(\.id))).write(to: LastSearch.file)

        print("“\(query)”: \(results.responses) people answered\n")
        var n = 0
        let songsFirst = results.candidates.first?.kind == .song
        for (title, kind) in songsFirst ? [("SONGS", Candidate.Kind.song), ("ALBUMS", .album)] : [("ALBUMS", .album), ("SONGS", .song)] {
            let rows = results.candidates.filter { $0.kind == kind }
            guard !rows.isEmpty else { continue }
            print(title)
            for c in rows.prefix(kind == .album ? 15 : 8) {
                n = results.candidates.firstIndex { $0.id == c.id }.map { $0 + 1 } ?? n
                print(Table.row(n, c))
            }
            print("")
        }
        print("Get one: memusic get <number>   (lower in the list = worse quality or slower)")
    }
}

enum Table {
    static func row(_ n: Int, _ c: Candidate) -> String {
        let name = c.title + (c.year.map { " (\($0))" } ?? "")
        let size = ByteCountFormatter.string(fromByteCount: c.bytes, countStyle: .file)
        var notes: [String] = []
        if c.source == "library" { notes.append("ALREADY YOURS") }
        if c.flags.contains(.tooSmall) { notes.append("TOO SMALL TO BE REAL") }
        if c.source != "library" { notes.append(c.availability.freeSlot ? "free slot" : "queue \(c.availability.queue)") }
        if c.availability.speed > 0 {
            let rate = ByteCountFormatter.string(fromByteCount: Int64(c.availability.speed), countStyle: .file)
            notes.append("\(rate)/s, ~\(Int((Double(c.bytes) / Double(c.availability.speed) / 60).rounded(.up))) min")
        }
        if let copies = c.copies, copies > 1 { notes.append("\(copies) copies") }
        let what = c.kind == .album ? "\(c.files) tracks" : (c.seconds.map { TimeInterval($0).clock } ?? "")
        return "\(pad(String(n), 3, right: true))  \(pad(name, 34))  \(pad(c.artist ?? "", 20))  \(pad(c.label, 13))  \(pad(size, 8, right: true))  \(pad(what, 9))  \(notes.joined(separator: ", "))"
    }

    static func pad(_ s: String, _ width: Int, right: Bool = false) -> String {
        let cut = s.count > width ? String(s.prefix(width - 1)) + "…" : s
        let space = String(repeating: " ", count: max(0, width - cut.count))
        return right ? space + cut : cut + space
    }
}

extension TimeInterval {
    var clock: String { String(format: "%d:%02d", Int(self) / 60, Int(self) % 60) }
}

struct Get: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Request result N from the last search: download, check, and get it ready for the phone.")
    @OptionGroup var connection: Connection
    @Argument(help: "The number from `memusic search`.") var number: Int
    @Option(help: "A phone playlist to add it to.") var playlist: String?
    @Flag(help: "Follow it until it's ready (or fails).") var wait = false

    func run() async throws {
        guard let data = try? Data(contentsOf: LastSearch.file), let last = try? JSONDecoder().decode(LastSearch.self, from: data) else {
            throw ValidationError("Search first: memusic search <words>")
        }
        guard (1 ... last.candidates.count).contains(number) else { throw ValidationError("Pick 1–\(last.candidates.count).") }
        let client = try connection.client
        var job: Job = try await client.post("v1/jobs", JobRequest(candidate: last.candidates[number - 1], playlist: playlist))
        print("Requested \(job.candidate.title) (\(job.candidate.label)). Job \(job.id).")
        guard wait else { print("Follow it with: memusic jobs"); return }
        var last_ = ""
        while job.isActive {
            try await Task.sleep(for: .seconds(2))
            guard let fresh = try await client.get("v1/jobs", as: [Job].self).first(where: { $0.id == job.id }) else { break }
            job = fresh
            let line = Jobs.describe(job)
            if line != last_ { print(line); last_ = line }
        }
    }
}

struct Jobs: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "What's downloading, being checked, ready or rejected. With an id: that request's whole story.")
    @OptionGroup var connection: Connection
    @Argument(help: "A job id, to see everything that happened to it.") var id: String?

    func run() async throws {
        if let id {
            let job: Job = try await connection.client.get("v1/jobs/\(id)")
            print(Self.describe(job) + "\n")
            let clock = Date.FormatStyle(date: .omitted, time: .standard)
            for step in job.steps ?? [] {
                print("\(Date(timeIntervalSince1970: step.at).formatted(clock))  \(Table.pad(step.stage, 8))  \(step.text)")
            }
            return
        }
        let jobs: [Job] = try await connection.client.get("v1/jobs")
        if jobs.isEmpty { print("No requests yet. memusic search <words>, then memusic get <number>."); return }
        for job in jobs { print(Self.describe(job)) }
    }

    static func describe(_ job: Job) -> String {
        let state: String = switch job.state {
        case .queued: job.attempt > 1 ? "queued (copy \(job.attempt))" : "queued"
        case .downloading:
            if let place = job.place { "waiting, #\(place) in line at the source" } else {
                "downloading \(Int((job.progress ?? 0) * 100))%"
                    + (job.speed.map { " · \(ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file))/s" } ?? "")
                    + (job.eta.map { " · ~\(Int(($0 / 60).rounded(.up))) min left" } ?? "")
            }
        case .verifying: "checking"
        case .finishing: "finding a cover"
        case .ready: "ready for the phone"
        case .delivered: "on the phone"
        case .rejected: "rejected"
        case .failed: "failed"
        }
        var line = "\(job.id)  \(Table.pad(job.user ?? "", 10))  \(Table.pad(job.candidate.title, 34))  \(Table.pad(job.candidate.label, 13))  \(state)"
        if let verdict = job.verdict, !verdict.isRejected { line += "  · \(verdict.label)" }
        if let reason = job.reason {
            if job.isActive { line += "  (last copy: \(reason))" }
            else if [.rejected, .failed].contains(job.state) { line += "  · \(reason)" }
            else if job.attempt > 1 { line += "  (copy \(job.attempt); an earlier one was: \(reason))" }
        }
        return line
    }
}

struct Inbox: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Checked music waiting for the phone.")
    @OptionGroup var connection: Connection

    func run() async throws {
        let items: [InboxItem] = try await connection.client.get("v1/inbox")
        if items.isEmpty { print("Inbox empty: the phone has everything."); return }
        for item in items {
            let bytes = item.files.reduce(Int64(0)) { $0 + $1.bytes }
            print("\(item.id)  \(item.title)\(item.artist.map { " · \($0)" } ?? "")  ·  \(item.format ?? "")  ·  \(item.verdict.label)  ·  \(item.files.count) files, \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))")
        }
    }
}

struct Cancel: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Stop a request and delete what it downloaded.")
    @OptionGroup var connection: Connection
    @Argument(help: "Job id from `memusic jobs`.") var id: String

    func run() async throws {
        try await connection.client.delete("v1/jobs/\(id)")
        print("Cancelled \(id).")
    }
}

struct Status: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Is the server up, and how is each source doing?")
    @OptionGroup var connection: Connection

    func run() async throws {
        let client = try connection.client
        let info: ServerInfo = try await client.get("v1/info")
        print("\(info.name) · meMusic Server \(info.version)")
        if info.sources.isEmpty { print("No sources set up: run setup.sh and choose at least one.") }
        for source in info.status ?? [] {
            print("\(source.ready ? "✓" : "✗") \(source.name)\(source.detail.map { ": \($0)" } ?? "")")
        }
        if let check = info.songCheck {
            print(check == "on" ? "✓ Song check: on (AcoustID hears each download)" : "✗ Song check: off, \(check)")
        }
        if let jobs = try? await client.get("v1/jobs", as: [Job].self) {
            let active = jobs.filter(\.isActive).count, ready = jobs.filter { $0.state == .ready }.count
            print("Requests: \(active) in progress, \(ready) ready for the phone")
        }
    }
}

// MARK: - Local tools

struct Verify: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Check audio files here, the way downloads are checked (no server needed).")
    @Argument(help: "Files to check.") var files: [String]

    func run() async throws {
        for path in files {
            let url = URL(fileURLWithPath: path)
            let lossless = ["flac", "wav", "aif", "aiff"].contains(url.pathExtension.lowercased())
                || (url.pathExtension.lowercased() == "m4a" && FFmpeg.probe(url)?.codec == "alac")
            let verdict: Verdict = switch await Verifier.check(url, lossless: lossless) {
            case .unplayable: .unplayable
            case let .cutoff(khz): .transcode(khz)
            case .upsampled: .upsampled
            case .lossless: lossless ? .lossless : .lossy
            }
            print("\(verdict.isRejected ? "✗" : "✓")  \(verdict.label)  \(url.lastPathComponent)")
        }
    }
}
