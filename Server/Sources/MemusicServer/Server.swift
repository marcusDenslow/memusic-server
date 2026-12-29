import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import MeMusicCore

public enum MemusicServer {
    public static let version = "0.6.0"

    /// `memusic serve`: the HTTP API, the search sessions and the job loop, until the process is stopped.
    public static func run(_ config: ServerConfig, sources: [any Source]) async throws {
        try config.prepare()
        let auth = try Auth(config: config)
        let searches = Searches(sources: sources)
        let pipeline = Pipeline(config: config, auth: auth, sources: sources)
        await pipeline.start()
        let importer = Importer(config: config, auth: auth, searches: searches, pipeline: pipeline)
        await importer.start()
        let upgrader = Upgrader(config: config, auth: auth, searches: searches, pipeline: pipeline)
        await upgrader.start()
        let catalog = Catalog(config: config, shelf: pipeline.shelf, provenance: pipeline.provenance)
        // Something filed (a delivery archived, a song played from search kept): in the catalogue at once.
        await pipeline.whenFiled { await catalog.invalidate() }
        let backups = Backups(config: config)
        let trash = Trash(config: config)
        let joins = Joins(config: config, auth: auth)
        let social = Social(config: config, auth: auth)
        await auth.whenRemoved { name in
            await social.forget(name)
            await pipeline.space.forget(name)
            // What they asked for stops too: nobody's left to get it.
            for one in await importer.list(for: name) {
                _ = await importer.remove(one.id, for: name)
                _ = await pipeline.removeImport(one.id, for: name)
            }
            for one in await upgrader.list(for: name) { _ = await upgrader.remove(one.key, for: name) }
            for job in await pipeline.jobs(for: name) { _ = await pipeline.cancel(job.id, for: name) }
        }
        await pipeline.whenReady { await social.getting($0) }
        let making = Making(config: config, social: social, catalog: catalog, settling: AirState.heartbeat * 2)
        await making.follow(social)
        let retention = Retention(config: config, auth: auth, catalog: catalog, importer: importer, trash: trash, social: social)
        // What was deleted a week ago goes for good, music past the owner's retention goes to the trash, and what was
        // written down about albums and requests that are gone is forgotten: checked now and every hour.
        Task {
            while !Task.isCancelled {
                await trash.purge()
                await retention.sweep()
                await pipeline.provenance.tidy()
                await social.tidy(pipeline: pipeline)
                await making.tidy()
                try? await Task.sleep(for: .seconds(3600))
            }
        }
        // What friends don't keep here makes room: a week after it's on their phone, sooner when the disk is nearly full.
        let clearing = Clearing(space: pipeline.space, auth: auth, catalog: catalog, importer: importer, trash: trash, social: social,
                                waiting: { await making.together.waitingSongs().values.flatMap { $0 } })
        Task {
            var last = Date.distantPast
            while !Task.isCancelled {
                let short = await pipeline.space.shortBy != nil
                if short || last.timeIntervalSinceNow < -3600 {
                    await clearing.sweep()
                    last = .now
                }
                try? await Task.sleep(for: .seconds(120))
            }
        }
        // Songs that were only for a jam: gone soon after it.
        Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(300))
                await making.clearPassing()
            }
        }
        if let days = await retention.days { log("retention: music is deleted \(days) days after it comes") }

        if !FFmpeg.available { log("warning: ffmpeg/ffprobe not found on PATH; downloads can't be checked") }
        if sources.isEmpty { log("warning: no sources set up; searching is off (MEMUSIC_LIBRARY_PATHS, MEMUSIC_PLUGINS)") }
        for source in sources {
            let status = await source.status()
            log("source \(source.name): \(status.ready ? "ready" : "not ready")\(status.detail.map { ", \($0)" } ?? "")")
        }
        if config.reviewCode != nil { log("review code set: pairing with it works any number of times") }
        log("song check: \(SongCheck.unavailable(config).map { "off, \($0)" } ?? "on (AcoustID)")")
        if config.join == .open, config.joinMode != .open {
            log("warning: MEMUSIC_JOIN=open needs MEMUSIC_PUBLIC=1 (nothing from the internet reaches this server); it's \(config.exposure.map { "MEMUSIC_PUBLIC=\($0)" } ?? "unset"), so joining asks the owner first")
        }
        let joining = await joins.mode
        if joining != .off {
            log("joining from the Wi-Fi: \(joining == .open ? "open, anyone on it is let in" : "on, the owner lets each one in") (priority \(config.joinPriority))")
        }

        let router = routes(config: config, auth: auth, sources: sources, searches: searches, pipeline: pipeline, importer: importer,
                            upgrader: upgrader, catalog: catalog, backups: backups, trash: trash, joins: joins, retention: retention,
                            social: social, making: making)
        let app = Application(router: router, configuration: .init(address: .hostname("0.0.0.0", port: config.port),
                                                                    serverName: "memusic"))
        log("meMusic Server \(version) “\(config.name)” on port \(config.port), data in \(config.data.path), music in \(config.music.path)")
        do { try await app.runService() } catch {
            await pipeline.flush()
            throw error
        }
        await pipeline.flush()
    }

    /// Someone's name in a path, as it was before it was made fit for one.
    static func name(_ context: MemusicRequestContext) throws -> String {
        let raw = try context.parameters.require("name")
        return raw.removingPercentEncoding ?? raw
    }

    static func routes(config: ServerConfig, auth: Auth, sources: [any Source], searches: Searches, pipeline: Pipeline,
                       importer: Importer, upgrader: Upgrader, catalog: Catalog, backups: Backups, trash: Trash,
                       joins: Joins, retention: Retention? = nil, social: Social? = nil,
                       making: Making? = nil) -> Router<MemusicRequestContext> {
        let router = Router(context: MemusicRequestContext.self)
        let social = social ?? Social(config: config, auth: auth)
        let making = making ?? Making(config: config, social: social, catalog: catalog)
        let together = making.together, air = making.air, taste = making.taste
        let notifier = Notifier(auth: auth, config: config)
        let desk = SpaceDesk(space: pipeline.space, auth: auth, pipeline: pipeline, importer: importer, notifier: notifier)

        /// Who's asking, for a route behind the token check: `viewer` filters what they see (nil = the server's
        /// command line, which sees everyone's), `user` is who new work is for.
        @Sendable func who(_ request: Request) async throws -> (viewer: String?, user: String) {
            switch await auth.caller(request.bearer) {
            case let .user(name): return (name, name)
            case .admin: return (nil, await auth.owner)
            // Let through by the token check, and taken off the server while the rest of their request arrived.
            case .nobody: throw HTTPError(.unauthorized, message: "Not paired with this server.")
            }
        }

        /// Whose music joins the library in the catalogue: someone who isn't the owner, their folder (music/users/<name>);
        /// anyone, what they played from search without keeping it (music/stream/<name>), and the folders of those who
        /// share their music with them.
        @Sendable func viewer(_ request: Request) async throws -> Catalog.Viewer { try await social.viewer(for: try await who(request).user) }

        /// Whether the one asking keeps only what they got themselves (`KeepRule`), and the server's owner hasn't said
        /// everyone may keep everything.
        @Sendable func keepsOwn(_ request: Request) async -> Bool {
            guard request.headers.contains(where: { $0.name.canonicalName == KeepRule.header.lowercased() && $0.value == KeepRule.own }) else { return false }
            return !social.keeping.everyone
        }

        /// The same, for what comes out of the owner's folder: the owner has that already.
        @Sendable func notTheOwners(_ request: Request, _ user: String) async -> Bool {
            guard await keepsOwn(request) else { return false }
            return !(await auth.isOwner(user))
        }

        /// Search results as this person may have them: the owner's own music is there to play, unless everyone may keep it.
        @Sendable func marked(_ results: SearchResults, for user: String) async -> SearchResults {
            let owners = await auth.isOwner(user), theirs = owners || social.keeping.everyone
            var results = results
            for i in results.candidates.indices {
                let owned = searches.isOwners(results.candidates[i])
                results.candidates[i].keep = owned ? theirs : nil
            }
            return results
        }

        /// The server's own command line (the admin token) and the owner's phones; anyone else is turned away.
        @Sendable func ownerOnly(_ request: Request, _ message: String) async throws {
            if let name = try await who(request).viewer, !(await auth.isOwner(name)) { throw HTTPError(.forbidden, message: message) }
        }

        @Sendable func checked(_ change: SpaceChange) throws {
            if let bytes = change.bytes, !(0 ... 1_000_000_000_000_000).contains(bytes) { throw HTTPError(.badRequest, message: "Pick an amount up to 1,000 TB.") }
        }

        // Open: enough to check an address before pairing, and pairing itself.
        router.get("v1/info") { request, context -> ServerInfo in
            // Without a token, only enough to tell the address is right: which sources it has is for paired callers.
            // A phone on the Wi-Fi also hears whether it may ask to join.
            if case .nobody = await auth.caller(request.bearer) {
                var info = ServerInfo(name: config.name, version: version, sources: [])
                info.source = config.sourceURL
                let joining = await joins.mode
                if joining != .off, JoinGate.isLocal(ip: context.remoteIP, headers: request.headerDictionary) {
                    info.join = joining.rawValue
                }
                return info
            }
            var info = ServerInfo(name: config.name, version: version, sources: sources.map(\.id))
            var status: [SourceStatus] = []
            for source in sources { status.append(await source.status()) }
            info.status = status
            info.source = config.sourceURL
            info.spotifyClientID = config.spotifyClientID
            // "owner": the owner's server page (/v1/owner/…). "join": joining is on, so there may be people asking.
            info.features = ["stream", "remove", "invite", "upgrade", "owner", "social", "together", "pictures", "jam", "lend", "names", "reports", "keeps", "steer", "reactions", "leave", "space", "lower", "stay", "devices", "own", "parts"] + (await joins.mode == .off ? [] : ["join"])
            info.songCheck = SongCheck.unavailable(config) ?? "on"
            if case let .user(name) = await auth.caller(request.bearer) { info.owner = await auth.isOwner(name) } else { info.owner = true }
            return info
        }
        router.get("invite") { _, _ -> Response in InvitePage.response(config: config) }
        router.post("v1/pair") { request, context -> PairResponse in
            let body = try await request.decode(as: PairRequest.self, context: context)
            // Behind a reverse proxy the caller's address comes in X-Real-IP; it's only used for the log.
            let address = request.headers.first { $0.name.canonicalName == "x-real-ip" }?.value
            let token = try await auth.pair(code: body.code.trimmingCharacters(in: .whitespaces), device: body.device, from: address)
            return PairResponse(token: token, name: config.name)
        }
        // Joining from the Wi-Fi (MEMUSIC_JOIN): a new person asks, then follows their request until it's answered.
        router.post("v1/join") { request, context -> JoinReply in
            let body = try await request.decode(as: JoinRequest.self, context: context)
            return try await joins.request(body, address: context.remoteIP, headers: request.headerDictionary)
        }
        router.get("v1/join/:id") { request, context -> JoinReply in
            let secret = request.uri.queryParameters["secret"].map(String.init) ?? ""
            let wait = request.uri.queryParameters["wait"].flatMap { Double(String($0)) } ?? 0
            guard let reply = await joins.poll(try context.parameters.require("id"), secret: secret, wait: wait) else {
                throw HTTPError(.notFound, message: "That request is gone. Ask again.")
            }
            return reply
        }
        router.delete("v1/join/:id") { request, context -> HTTPResponse.Status in
            let secret = request.uri.queryParameters["secret"].map(String.init) ?? ""
            return await joins.cancel(try context.parameters.require("id"), secret: secret) ? .noContent : .notFound
        }

        // The command line on the server itself.
        let admin = router.group("v1/admin").add(middleware: TokenMiddleware(auth: auth, adminOnly: true))
        admin.post("pair") { request, context -> PairCode in
            // Older command lines send {}; a missing user means the owner.
            let body = (try? await request.decode(as: PairFor.self, context: context)) ?? PairFor()
            return invite(try await auth.newCode(urls: config.urls, user: body.user, priority: body.priority, days: body.days),
                          days: body.days)
        }
        admin.get("devices") { _, _ -> [Auth.DeviceSummary] in await auth.list() }
        admin.delete("devices/:name") { request, context -> HTTPResponse.Status in
            await auth.unpair(name: try context.parameters.require("name"), user: request.uri.queryParameters["user"].map(String.init)) > 0
                ? .noContent : .notFound
        }
        admin.get("users") { _, _ -> [Auth.UserSummary] in await auth.userList() }
        admin.get("backups") { _, _ -> [BackupStore] in
            await backups.all().map { BackupStore(user: $0.user, stored: $0.stored, backups: $0.backups) }
        }
        admin.put("users/:name") { request, context -> HTTPResponse.Status in
            let body = try await request.decode(as: PairFor.self, context: context)
            guard let priority = body.priority else { throw HTTPError(.badRequest, message: "Say which priority.") }
            let name = try context.parameters.require("name")
            return await auth.setPriority(name.removingPercentEncoding ?? name, priority) ? .noContent : .notFound
        }

        /// An invite's link to send, when it's an invite: through the website if there is one, else this server's own
        /// page if it has an https address.
        @Sendable func invite(_ code: PairCode, days: Int?) -> PairCode {
            guard days != nil else { return code }
            var code = code
            if let site = config.siteURL {
                code.invite = PairCode.join(site: site, urls: code.publicURLs, code: code.code)
            } else if let web = code.urls.first(where: { $0.hasPrefix("https://") }) {
                code.invite = web + "/invite#" + code.code
            }
            return code
        }

        // Paired devices and the command line.
        let api = router.group("v1").add(middleware: FailureLog()).add(middleware: TokenMiddleware(auth: auth))
        // The owner inviting someone from their phone: the same as `memusic pair --user NAME --days N`.
        api.post("invites") { request, context -> PairCode in
            try await ownerOnly(request, "Only the server's owner can invite people.")
            let body = try await request.decode(as: InviteRequest.self, context: context)
            let user = body.user.trimmingCharacters(in: .whitespaces)
            guard !user.isEmpty else { throw HTTPError(.badRequest, message: "Give them a name.") }
            if await auth.isOwner(user) { throw HTTPError(.badRequest, message: "That's your own name. Pick theirs.") }
            let days = body.days ?? 7
            return invite(try await auth.newCode(urls: config.urls, user: user, priority: nil, days: days), days: days)
        }
        // Another device of the caller's own: anybody's phone may ask, and it can only ever add to who's asking.
        api.post("devices/code") { request, _ -> PairCode in
            try await auth.ownCode(for: request.bearer, urls: config.urls)
        }
        // People on the Wi-Fi asking to join: the owner lets them in or doesn't (`memusic joins`).
        api.get("joins") { request, _ -> [JoinPending] in
            try await ownerOnly(request, "Only the server's owner can see who's asking to join.")
            return await joins.pending()
        }
        api.post("joins/:id/approve") { request, context -> HTTPResponse.Status in
            try await ownerOnly(request, "Only the server's owner can let people in.")
            guard try await joins.approve(try context.parameters.require("id")) else {
                throw HTTPError(.notFound, message: "That request is gone. It was answered, cancelled or it expired.")
            }
            return .noContent
        }
        // The owner's server page: everyone, their phones, joining, and everyone's requests. The same as `memusic users`,
        // `devices` and `jobs` on the server.
        let owner = api.group("owner")
        @Sendable func name(_ context: MemusicRequestContext) throws -> String {
            let raw = try context.parameters.require("name")
            return raw.removingPercentEncoding ?? raw
        }
        owner.get("users") { request, _ -> [ServerUser] in
            try await ownerOnly(request, "Only the server's owner can see who's on it.")
            return await auth.ownerUsers(current: request.bearer)
        }
        owner.put("users/:name") { request, context -> HTTPResponse.Status in
            try await ownerOnly(request, "Only the server's owner can change someone's place in line.")
            let body = try await request.decode(as: PriorityChange.self, context: context)
            guard (-100 ... 100).contains(body.priority) else { throw HTTPError(.badRequest, message: "Priority has to be between -100 and 100.") }
            return await auth.setPriority(try name(context), body.priority) ? .noContent : .notFound
        }
        owner.put("users/:name/called") { request, context -> HTTPResponse.Status in
            try await ownerOnly(request, "Only the server's owner can change what people are called.")
            return try await auth.call(try name(context), try await request.decode(as: NameChange.self, context: context).called) ? .noContent : .notFound
        }
        owner.delete("users/:name") { request, context -> HTTPResponse.Status in
            try await ownerOnly(request, "Only the server's owner can remove people.")
            return try await auth.removeUser(try name(context)) ? .noContent : .notFound
        }
        owner.get("reports") { request, _ -> [Report] in
            try await ownerOnly(request, "Only the server's owner can see what's been reported.")
            return await making.reports.all
        }
        owner.delete("reports/:id") { request, context -> HTTPResponse.Status in
            try await ownerOnly(request, "Only the server's owner can see what's been reported.")
            try await making.reports.done(try context.parameters.require("id"))
            return .noContent
        }
        owner.delete("devices/:id") { request, context -> HTTPResponse.Status in
            try await ownerOnly(request, "Only the server's owner can unpair phones.")
            return await auth.unpair(id: try context.parameters.require("id")) ? .noContent : .notFound
        }
        owner.get("jobs") { request, _ -> [Job] in
            try await ownerOnly(request, "Only the server's owner can see everyone's requests.")
            return await social.counted(await pipeline.jobs(for: nil))
        }
        owner.delete("jobs/:id") { request, context -> HTTPResponse.Status in
            try await ownerOnly(request, "Only the server's owner can stop someone else's request.")
            return await pipeline.cancel(try context.parameters.require("id"), for: nil) ? .noContent : .notFound
        }
        owner.get("imports") { request, _ -> [ImportStatus] in
            try await ownerOnly(request, "Only the server's owner can see everyone's imports.")
            return await importer.everyone(owner: await auth.owner)
        }
        // How long music stays: for good, or so many days after it came. `?days=N` says what that would delete now.
        owner.get("retention") { request, _ -> RetentionSetting in
            try await ownerOnly(request, "Only the server's owner can see how long music stays.")
            guard let retention else { throw HTTPError(.notFound) }
            let asking = request.uri.queryParameters["days"].flatMap { Int(String($0)) }
            if let asking, !Retention.allowed.contains(asking) { throw HTTPError(.badRequest, message: "Pick 7 to 3650 days.") }
            return await retention.setting(asking: asking)
        }
        owner.put("retention") { request, context -> RetentionSetting in
            try await ownerOnly(request, "Only the server's owner can change how long music stays.")
            guard let retention else { throw HTTPError(.notFound) }
            struct Change: Decodable { let days: Int? }
            let body = try await request.decode(as: Change.self, context: context)
            if let days = body.days, !Retention.allowed.contains(days) { throw HTTPError(.badRequest, message: "Pick 7 to 3650 days.") }
            return await retention.set(body.days)
        }
        // May everyone copy everything on the server to their phones, or only what they got themselves (`KeepRule`)?
        owner.get("downloads") { request, _ -> DownloadSetting in
            try await ownerOnly(request, "Only the server's owner can see who may download what.")
            return social.keeping.setting
        }
        owner.put("downloads") { request, context -> DownloadSetting in
            try await ownerOnly(request, "Only the server's owner can change who may download what.")
            return social.keeping.set(try await request.decode(as: DownloadSetting.self, context: context))
        }
        // How much of the disk each person may have (`Space`), and those asking for more.
        owner.get("space") { request, _ -> SpaceOverview in
            try await ownerOnly(request, "Only the server's owner can see everyone's space.")
            return await desk.overview()
        }
        owner.put("space") { request, context -> SpaceOverview in
            try await ownerOnly(request, "Only the server's owner can change how much space people have.")
            let body = try await request.decode(as: SpaceChange.self, context: context)
            try checked(body)
            await pipeline.space.setEach(body.bytes)
            return await desk.overview()
        }
        owner.put("users/:name/space") { request, context -> SpaceOverview in
            try await ownerOnly(request, "Only the server's owner can change how much space people have.")
            let body = try await request.decode(as: SpaceChange.self, context: context), name = try name(context)
            try checked(body)
            guard await auth.names.contains(name), !(await auth.isOwner(name)) else { throw HTTPError(.notFound, message: "Nobody else here is called that.") }
            await desk.set(name, body)
            return await desk.overview()
        }
        owner.get("space/asks") { request, _ -> [SpaceAsk] in
            try await ownerOnly(request, "Only the server's owner can see who asks for space.")
            return await desk.asks()
        }
        owner.post("space/asks/:id/allow") { request, context -> HTTPResponse.Status in
            try await ownerOnly(request, "Only the server's owner can give people space.")
            guard await desk.allow(try context.parameters.require("id")) else { throw HTTPError(.notFound, message: "That's been answered, or isn't needed any more.") }
            return .noContent
        }
        owner.post("space/asks/:id/deny") { request, context -> HTTPResponse.Status in
            try await ownerOnly(request, "Only the server's owner can answer that.")
            guard await desk.deny(try context.parameters.require("id")) else { throw HTTPError(.notFound, message: "That's been answered, or isn't needed any more.") }
            return .noContent
        }
        // Whether friends' music stays here once it's on their phone (`Space.stays`), and those who ask for that.
        owner.get("stay") { request, _ -> StayRule in
            try await ownerOnly(request, "Only the server's owner can see that.")
            return await desk.stayRule()
        }
        owner.put("stay") { request, context -> StayRule in
            try await ownerOnly(request, "Only the server's owner can change what stays here.")
            return await desk.setStayRule(try await request.decode(as: StayChange.self, context: context).on)
        }
        owner.put("users/:name/stay") { request, context -> StayRule in
            try await ownerOnly(request, "Only the server's owner can change what stays here.")
            let on = try await request.decode(as: StayChange.self, context: context).on, name = try name(context)
            guard await auth.names.contains(name), !(await auth.isOwner(name)) else { throw HTTPError(.notFound, message: "Nobody else here is called that.") }
            await pipeline.space.letStay(name, on, asked: await pipeline.space.wish(of: name) != nil)
            return await desk.stayRule()
        }
        owner.get("stay/asks") { request, _ -> [StayAsk] in
            try await ownerOnly(request, "Only the server's owner can see who asks.")
            return await desk.stayAsks()
        }
        owner.post("stay/asks/:id/:answer") { request, context -> HTTPResponse.Status in
            try await ownerOnly(request, "Only the server's owner can answer that.")
            let answer = try context.parameters.require("answer")
            guard ["allow", "deny"].contains(answer) else { return .notFound }
            guard await desk.answerStay(try context.parameters.require("id"), answer == "allow") else { throw HTTPError(.notFound, message: "That's been answered already.") }
            return .noContent
        }
        owner.get("join") { request, _ -> JoinSetting in
            try await ownerOnly(request, "Only the server's owner can see how people join.")
            return await joins.setting()
        }
        owner.put("join") { request, context -> JoinSetting in
            try await ownerOnly(request, "Only the server's owner can change how people join.")
            struct Change: Decodable { let mode: String }
            let body = try await request.decode(as: Change.self, context: context)
            guard let mode = ServerConfig.JoinMode(rawValue: body.mode) else { throw HTTPError(.badRequest, message: "Pick off, ask or open.") }
            return await joins.set(mode)
        }
        api.post("joins/:id/deny") { request, context -> HTTPResponse.Status in
            try await ownerOnly(request, "Only the server's owner can turn people away.")
            guard await joins.deny(try context.parameters.require("id")) else {
                throw HTTPError(.notFound, message: "That request is gone. It was answered, cancelled or it expired.")
            }
            return .noContent
        }
        api.post("searches") { request, context -> SearchResults in
            let body = try await request.decode(as: SearchRequest.self, context: context)
            let query = body.query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { throw HTTPError(.badRequest, message: "Type something to search for.") }
            let user = try await who(request).user
            await auth.count(user, .search)
            // A person waiting: their place in the sources' queues comes from their priority.
            let started = await Requester.$current.withValue(await auth.requester(user, background: false)) {
                await searches.start(query)
            }
            return await marked(started, for: user)
        }
        api.get("searches/:id") { request, context -> SearchResults in
            guard let results = await searches.results(try context.parameters.require("id")) else {
                throw HTTPError(.notFound, message: "That search has expired. Search again.")
            }
            return await marked(results, for: try await who(request).user)
        }
        api.post("jobs") { request, context -> Job in
            let body = try await request.decode(as: JobRequest.self, context: context)
            let user = try await who(request).user
            // To play it, it may come from anywhere.
            let own = body.stream == true ? false : await notTheOwners(request, user)
            guard let found = await searches.pick(body.candidate, own: own, lower: body.lower == true) else {
                if own, await searches.pick(body.candidate) != nil {
                    throw HTTPError(.forbidden, message: "That's in the server owner's own music: you can play it, not download it.")
                }
                throw HTTPError(.notFound, message: "That result has expired. Search again.")
            }
            // Somebody is waiting to hear it: a full disk says so at once, and without room of their own it plays but isn't kept.
            var keep = body.keep ?? true
            if body.stream == true {
                if await pipeline.space.low { throw Refusal(.full, "The server's disk is nearly full, so it can't get anything new to play.") }
                if keep { keep = await desk.fits(found.offer.candidate.bytes, for: user) }
            }
            let job = await pipeline.add(found.offer, alternates: found.alternates, playlist: body.playlist, user: user,
                                         stream: body.stream == true, keep: keep, lower: body.lower == true ? found.lower : nil, device: await auth.device(request.bearer))
            if job.stream != true { await social.carry(to: job, from: await pipeline.jobs(for: job.user)) }
            return job
        }
        api.get("jobs") { request, _ -> [Job] in
            let viewer = try await who(request).viewer, jobs = await social.counted(await pipeline.jobs(for: viewer))
            guard let viewer, let device = await auth.device(request.bearer) else { return jobs }
            return await pipeline.told(jobs, viewer: viewer, device: device)
        }
        // Upgrades to lossless: albums the phone has only lossy, found and requested one at a time.
        api.post("upgrades") { request, context -> [UpgradeStatus] in
            let body = try await request.decode(as: UpgradeRequest.self, context: context)
            guard !body.albums.isEmpty else { throw HTTPError(.badRequest, message: "Pick at least one album.") }
            let user = try await who(request).user
            return await upgrader.add(body, user: user, own: await notTheOwners(request, user), device: await auth.device(request.bearer))
        }
        api.get("upgrades") { request, _ -> [UpgradeStatus] in await upgrader.list(for: try await who(request).viewer) }
        // ?key=: the phone's album id, which has slashes in it.
        api.delete("upgrades") { request, _ -> HTTPResponse.Status in
            guard let key = request.uri.queryParameters["key"].map(String.init), !key.isEmpty else {
                throw HTTPError(.badRequest, message: "Say which (?key=).")
            }
            return await upgrader.remove(key, for: try await who(request).viewer) ? .noContent : .notFound
        }
        // Kill switches: data/flags.json, e.g. {"nav-autohide": false}, turns that change off in every paired app until
        // the entry is removed. Read each time, so editing the file is enough.
        api.get("flags") { _, _ -> FeatureFlags in
            let file = config.data.appending(path: "flags.json")
            let flags = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: Bool].self, from: $0) }
            return FeatureFlags(flags: flags ?? [:])
        }
        api.post("imports") { request, context -> ImportStatus in
            let body = try await request.decode(as: ImportRequest.self, context: context)
            guard !body.tracks.isEmpty else { throw HTTPError(.badRequest, message: "That playlist is empty.") }
            let user = try await who(request).user
            return await importer.add(body, user: user, own: await notTheOwners(request, user), device: await auth.device(request.bearer))
        }
        api.get("imports") { request, _ -> [ImportStatus] in await importer.list(for: try await who(request).viewer) }
        api.post("imports/:id/retry") { request, context -> ImportStatus in
            let caller = try await who(request)
            guard let status = await importer.retry(try context.parameters.require("id"), for: caller.viewer, own: await notTheOwners(request, caller.user)) else {
                throw HTTPError(.conflict, message: "That import is still running.")
            }
            return status
        }
        api.delete("imports/:id") { request, context -> HTTPResponse.Status in
            let id = try context.parameters.require("id"), viewer = try await who(request).viewer
            guard await importer.remove(id, for: viewer) else { return .notFound }
            await pipeline.removeImport(id, for: viewer)
            return .noContent
        }
        api.get("imports/:id") { request, context -> ImportStatus in
            guard let status = await importer.detail(try context.parameters.require("id"), for: try await who(request).viewer) else {
                throw HTTPError(.notFound, message: "No such import.")
            }
            return status
        }
        api.get("jobs/:id") { request, context -> Job in
            let viewer = try await who(request).viewer
            guard let job = await pipeline.job(try context.parameters.require("id"), for: viewer) else {
                throw HTTPError(.notFound, message: "No such request.")
            }
            let counted = await social.counted([job])
            guard let viewer, let device = await auth.device(request.bearer) else { return counted[0] }
            return await pipeline.told(counted, viewer: viewer, device: device)[0]
        }
        api.delete("jobs/:id") { request, context -> HTTPResponse.Status in
            await pipeline.cancel(try context.parameters.require("id"), for: try await who(request).viewer) ? .noContent : .notFound
        }
        // How much of the server is yours, what waits for more of it, and asking for that.
        api.get("me/space") { request, _ -> SpaceStatus in await desk.status(try await who(request).user) }
        api.post("me/space/ask") { request, context -> SpaceStatus in
            let body = try await request.decode(as: SpaceRequest.self, context: context)
            return try await desk.ask(try await who(request).user, note: body.note)
        }
        // Whether what you download stays on the server too, and asking its owner when it may not.
        api.get("me/stay") { request, _ -> StayStatus in await desk.stay(try await who(request).user) }
        api.put("me/stay") { request, context -> StayStatus in
            try await desk.setStay(try await who(request).user, try await request.decode(as: StayChange.self, context: context).on)
        }
        api.post("me/stay/ask") { request, context -> StayStatus in
            let body = try await request.decode(as: SpaceRequest.self, context: context)
            return try await desk.askToStay(try await who(request).user, note: body.note)
        }
        // Leaving for good, from one's own phone (Settings → Servers → Leave and delete me). Off the server like someone its
        // owner takes off, and everything kept about them goes too: what they shared, their backups, playlists and requests.
        // The music they got stays, as it's on somebody else's server and others may be playing it. The app says so.
        api.delete("me") { request, _ -> HTTPResponse.Status in
            let caller = try await who(request)
            guard caller.viewer != nil, !(await auth.isOwner(caller.user)) else {
                throw HTTPError(.badRequest, message: "This server is yours, so there's nobody to leave it to. Unpair this iPhone instead.")
            }
            let name = caller.user
            guard try await auth.leave(name) else { return .notFound } // their requests go with them (`whenRemoved`)
            await backups.forget(name)
            log("\(name) left, and what was kept about them is deleted")
            return .noContent
        }
        // Each of a person's devices gets what it asked for (`Pipeline.inbox(for:device:)`).
        api.get("inbox") { request, _ -> [InboxItem] in
            let viewer = try await who(request).viewer
            guard let viewer, let device = await auth.device(request.bearer) else { return await pipeline.inbox(for: viewer) }
            return await pipeline.inbox(for: viewer, device: device)
        }
        api.post("inbox/:id/delivered") { request, context -> HTTPResponse.Status in
            await pipeline.delivered(try context.parameters.require("id"), for: try await who(request).viewer) ? .noContent : .notFound
        }
        api.delete("inbox/:id") { request, context -> HTTPResponse.Status in
            await pipeline.cancel(try context.parameters.require("id"), for: try await who(request).viewer) ? .noContent : .notFound
        }
        api.get("files/:id") { request, context -> Response in
            guard let url = await pipeline.filePath(try context.parameters.require("id"), for: try await who(request).viewer) else {
                throw HTTPError(.notFound, message: "No such file.")
            }
            return try await serve(url, request: request, context: context)
        }
        // The server's whole collection, to play on the phone without keeping it there.
        api.get("catalog") { request, _ -> [CatalogAlbum] in await catalog.list(for: try await viewer(request)) }
        api.get("catalog/albums/:id") { request, context -> CatalogAlbumDetail in
            let id = try context.parameters.require("id")
            let user = try await who(request).user
            if var detail = await catalog.album(id, for: try await viewer(request)) {
                // How many it reached: only for the one who brought it.
                if let brought = detail.album.brought, brought.you {
                    detail.album.brought?.listeners = await social.listeners(of: id, since: brought.at, for: user)
                }
                return detail
            }
            // A playlist opens the same way as an album.
            let lists = await catalog.playlists(await importer.playlists(for: user), user: user, for: try await viewer(request))
            guard let detail = lists.first(where: { $0.album.id == id }) else {
                throw HTTPError(.notFound, message: "That album is no longer on the server.")
            }
            return detail
        }
        // Your playlists as the server has their songs: each imported playlist, matched against what's here.
        // Songs by name, for a phone whose playlist has one the server has since moved or got again. In the order asked.
        api.post("catalog/find") { request, context -> [FoundSong] in
            let names = try await request.decode(as: [SongName].self, context: context)
            return await catalog.found(Array(names.prefix(200)), for: try await viewer(request))
        }
        api.get("catalog/playlists") { request, _ -> [CatalogAlbum] in
            let user = try await who(request).user
            return await catalog.playlists(await importer.playlists(for: user), user: user, for: try await viewer(request)).map(\.album)
        }
        // Deleting from a phone: an album, one of your playlists, or songs. Into the trash (a week), all or nothing; what
        // a playlist would lose stays, moved to Songs, when deleting an album. `dryRun` says what it would do.
        api.post("catalog/remove") { request, context -> CatalogRemoval in
            let body = try await request.decode(as: CatalogRemoveRequest.self, context: context)
            let caller = try await who(request), seeing = try await viewer(request)

            // One of your playlists: only the list goes.
            if let id = body.album, let list = await importer.playlists(for: caller.user).first(where: { ServerPlaylists.id(caller.user, $0.name) == id }) {
                let songs = await catalog.playlists([list], user: caller.user, for: seeing).first?.tracks.count ?? 0
                var result = CatalogRemoval(title: list.name, songs: 0, bytes: 0, kept: songs, playlists: [], playlist: true)
                guard !body.dryRun else { return result }
                let records = await importer.takePlaylist(id, user: caller.user)
                guard !records.isEmpty else { throw HTTPError(.notFound, message: "That playlist is no longer on the server.") }
                result.undo = await trash.keep(playlist: list.name, user: caller.user, records: records)
                return result
            }

            let doomed: Catalog.Doomed
            do {
                if let id = body.album {
                    doomed = try await catalog.doomed(album: id, for: seeing)
                } else {
                    // Songs played from search are found by the ids they were offered with, through the shelf.
                    var paths: [String: String] = [:]
                    for id in body.tracks ?? [] {
                        if let url = await pipeline.shelf.file(id, for: caller.viewer) { paths[id] = url.path }
                    }
                    doomed = try await catalog.doomed(tracks: body.tracks ?? [], paths: paths, for: seeing)
                }
            } catch Catalog.RemoveError.refused(let why) {
                throw HTTPError(.forbidden, message: why)
            } catch {
                throw HTTPError(.notFound, message: "That's no longer on the server.")
            }

            // Everyone's playlists: one of the owner's songs may be in someone else's, and so may one that's shared. Only
            // the owner is told the names of other people's.
            var lists: [(viewer: Catalog.Viewer, wanted: [ServerPlaylists.Wanted])] = []
            let toldNames = await auth.isOwner(caller.user)
            for user in await importer.users() {
                let wanted = await importer.playlists(for: user).map { list in
                    user == caller.user || toldNames ? list : ServerPlaylists.Wanted(name: CatalogRemoval.friends, tracks: list.tracks, updated: list.updated)
                }
                lists.append((await social.viewer(for: user), wanted))
            }
            let losses = await catalog.losses(of: Set(doomed.tracks.map(\.id)), lists: lists)
            let keep = body.keepPlaylistSongs ? Set(losses.keys) : []
            let going = doomed.tracks.filter { !keep.contains($0.id) }
            var result = CatalogRemoval(title: doomed.title, songs: going.count, bytes: going.reduce(0) { $0 + $1.bytes }, kept: keep.count,
                                        playlists: Array(Set(losses.values.joined())).sorted())
            guard !body.dryRun else { return result }
            do {
                result.undo = try await trash.throwAway(
                    title: doomed.title, user: caller.user, files: going.compactMap { doomed.paths[$0.id] },
                    keep: Dictionary(uniqueKeysWithValues: keep.compactMap { id in doomed.paths[id].map { ($0, doomed.roots[id] ?? "") } }),
                    folder: doomed.folder, roots: Set(doomed.roots.values))
            } catch {
                throw HTTPError(.internalServerError, message: "Couldn't delete it: \(error.localizedDescription)")
            }
            await catalog.invalidate()
            log("“\(doomed.title)” deleted by \(caller.user): \(going.count == 1 ? "1 song" : "\(going.count) songs") to the trash\(keep.isEmpty ? "" : ", \(keep.count) kept for playlists")")
            return result
        }
        api.post("catalog/restore/:id") { request, context -> HTTPResponse.Status in
            guard let entry = await trash.restore(try context.parameters.require("id"), user: try await who(request).viewer) else {
                throw HTTPError(.notFound, message: "That's gone from the server's trash.")
            }
            if let records = entry.records { await importer.putBack(records) }
            await catalog.invalidate()
            return .noContent
        }

        // Songs played from search (the pipeline's shelf) come first: a dictionary lookup, where the catalogue may be
        // rebuilding its index.
        api.get("catalog/albums/:id/cover") { request, context -> Response in
            let id = try context.parameters.require("id")
            var url = await pipeline.shelf.cover(id, for: try await who(request).viewer)
            if url == nil { url = await catalog.cover(id, for: try await viewer(request)) }
            guard let url else { throw HTTPError(.notFound, message: "That album has no cover.") }
            return try await serve(url, request: request, context: context)
        }
        // A song's embedded picture: for albums and folders without a cover image of their own.
        api.get("catalog/tracks/:id/cover") { request, context -> Response in
            let id = try context.parameters.require("id")
            var picture = await pipeline.shelf.picture(id, for: try await who(request).viewer)
            if picture == nil { picture = await catalog.picture(id, for: try await viewer(request)) }
            guard let data = picture else { throw HTTPError(.notFound, message: "That song has no picture.") }
            var headers = HTTPFields()
            headers[.contentType] = data.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "image/png" : "image/jpeg"
            headers[.contentLength] = String(data.count)
            return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: data)))
        }
        api.get("catalog/tracks/:id") { request, context -> Response in
            let id = try context.parameters.require("id")
            var url = await pipeline.shelf.file(id, for: try await who(request).viewer)
            if url == nil { url = await catalog.file(id, for: try await viewer(request)) }
            guard let url else { throw HTTPError(.notFound, message: "That song is no longer on the server.") }
            return try await serve(url, request: request, context: context)
        }

        // The people on this server, to each other: friends' plays, picks and +1s. Off until someone turns it on for
        // themselves; who sees what is all decided in Social. Who's asking is settled before the body is read: someone taken
        // off the server while theirs is still arriving is nobody by then.
        @Sendable func friends(of user: String) async -> SocialOverview {
            var all = await social.overview(for: user, catalog: catalog, pipeline: pipeline)
            if await auth.isOwner(user) {
                let waiting = await making.reports.all.count
                if waiting > 0 { all.reports = waiting }
            }
            for i in all.people.indices {
                let standing = await air.standing(all.people[i].name, for: user)
                if standing.on { (all.people[i].air, all.people[i].jam) = (true, standing.jam) }
            }
            return all
        }
        api.get("social") { request, _ -> SocialOverview in await friends(of: try await who(request).user) }
        api.put("social/settings") { request, context -> SocialOverview in
            let user = try await who(request).user
            let told = try await request.decode(as: ToldSettings.self, context: context)
            await social.set(told.settings, unsaid: told.unsaid, for: user)
            return await friends(of: user)
        }
        // The same answer whether there's anyone by that name or not.
        api.post("social/reports") { request, context -> HTTPResponse.Status in
            let user = try await who(request).user, owner = await auth.owner
            if let report = try await making.reports.take(try await request.decode(as: ReportRequest.self, context: context), from: user, owner: owner) {
                await notifier.reported(report)
                await air.ring([owner])
            }
            return .noContent
        }
        api.put("social/picture") { request, context -> SocialOverview in
            let user = try await who(request).user
            try await social.picture(Data(buffer: try await request.body.collect(upTo: SocialPerson.pictureBytes)), of: user)
            return await friends(of: user)
        }
        api.delete("social/picture") { request, _ -> SocialOverview in
            let user = try await who(request).user
            try await social.picture(nil, of: user)
            return await friends(of: user)
        }
        api.get("social/people/:name/picture") { request, context -> Response in
            let file = try await social.pictureFile(of: try Self.name(context), for: try await who(request).user)
            return try await serve(file, request: request, context: context)
        }
        // The same answer whether it was kept or dropped: the phone needn't know, and doesn't try again.
        api.post("social/listens") { request, context -> HTTPResponse.Status in
            let user = try await who(request).user
            await social.listen(try await request.decode(as: SocialListen.self, context: context), from: user, catalog: catalog)
            return .noContent
        }
        api.put("social/pick") { request, context -> HTTPResponse.Status in
            let user = try await who(request).user
            let body = try await request.decode(as: PickRequest.self, context: context), seeing = await social.viewer(for: user)
            var album = await catalog.album(body.album, for: seeing)?.album
            if album == nil {
                album = await catalog.playlists(await importer.playlists(for: user), user: user, for: seeing).first { $0.album.id == body.album }?.album
            }
            try await social.pick(album, note: body.note, for: user)
            return .noContent
        }
        api.delete("social/pick") { request, _ -> HTTPResponse.Status in
            try await social.unpick(for: try await who(request).user)
            return .noContent
        }
        api.put("social/requests/:id/vote") { request, context -> HTTPResponse.Status in
            try await social.vote(try context.parameters.require("id"), true, by: try await who(request).user, own: await keepsOwn(request), pipeline: pipeline)
            return .noContent
        }
        api.delete("social/requests/:id/vote") { request, context -> HTTPResponse.Status in
            try await social.vote(try context.parameters.require("id"), false, by: try await who(request).user, pipeline: pipeline)
            return .noContent
        }

        // What they make for each other (Together), being on air (Air) and taste (Taste). Theirs to decide who may.
        api.get("social/together") { request, _ -> MeMusicCore.Together in await together.everything(for: try await who(request).user) }
        api.get("social/songs") { request, _ -> [FoundSong] in
            let user = try await who(request).user
            return await catalog.songs(matching: request.uri.queryParameters["q"].map(String.init) ?? "", for: await social.viewer(for: user))
        }
        api.post("social/playable") { request, context -> [Bool] in
            let user = try await who(request).user
            return try await together.playable(try await request.decode(as: PlayableRequest.self, context: context), for: user)
        }
        api.post("social/playlists") { request, context -> SharedPlaylist in
            let user = try await who(request).user
            return try await together.make(try await request.decode(as: SharedPlaylistRequest.self, context: context), by: user)
        }
        api.get("social/playlists/:id") { request, context -> SharedPlaylist in
            try await together.playlist(try context.parameters.require("id"), for: try await who(request).user)
        }
        api.post("social/playlists/:id/changes") { request, context -> SharedPlaylist in
            let user = try await who(request).user, id = try context.parameters.require("id")
            return try await together.change(id, try await request.decode(as: [SharedPlaylistChange].self, context: context), by: user)
        }
        api.delete("social/playlists/:id") { request, context -> HTTPResponse.Status in
            try await together.leave(try context.parameters.require("id"), try await who(request).user)
            return .noContent
        }
        api.put("social/week") { request, context -> HTTPResponse.Status in
            let user = try await who(request).user
            try await together.nominate(try await request.decode(as: SongName.self, context: context), by: user)
            return .noContent
        }
        api.delete("social/week") { request, _ -> HTTPResponse.Status in
            try await together.nominate(nil, by: try await who(request).user)
            return .noContent
        }
        api.post("social/week/guesses") { request, context -> HTTPResponse.Status in
            let user = try await who(request).user
            try await together.guess(try await request.decode(as: WeekGuesses.self, context: context), by: user)
            return .noContent
        }
        api.post("social/gifts") { request, context -> HTTPResponse.Status in
            let user = try await who(request).user
            try await making.give(try await request.decode(as: GiftRequest.self, context: context), from: user)
            return .noContent
        }
        api.delete("social/gifts/:id") { request, context -> HTTPResponse.Status in
            try await together.putAway(try context.parameters.require("id"), try await who(request).user)
            return .noContent
        }
        api.post("social/parcels") { request, context -> ParcelSent in
            let user = try await who(request).user
            let body = try JSONDecoder().decode(ParcelRequest.self, from: Data(buffer: try await request.body.collect(upTo: 4 << 20)))
            return try await making.pack(body, from: user)
        }
        api.get("social/parcels/:id") { request, context -> Parcel in
            try await together.parcel(try context.parameters.require("id"), for: try await who(request).user)
        }
        api.post("social/parcels/:id/open") { request, context -> HTTPResponse.Status in
            try await together.opened(try context.parameters.require("id"), by: try await who(request).user)
            return .noContent
        }
        api.delete("social/parcels/:id") { request, context -> HTTPResponse.Status in
            try await together.unpack(try context.parameters.require("id"), by: try await who(request).user)
            return .noContent
        }
        api.post("social/lend") { request, context -> LendAnswer in
            let user = try await who(request).user
            return try await making.lend(try await request.decode(as: LendRequest.self, context: context), from: user)
        }
        /// Which tickets a file was good for, for the phone that sent it.
        @Sendable func took(_ done: [String]) -> Response {
            var headers = HTTPFields()
            if !done.isEmpty { headers[HTTPField.Name(LendParts.done)!] = done.prefix(100).joined(separator: ",") }
            return Response(status: .noContent, headers: headers)
        }
        api.put("social/lend/:ticket") { request, context -> Response in
            let user = try await who(request).user, ticket = try context.parameters.require("ticket")
            let name = request.uri.queryParameters["name"].map(String.init) ?? "", temp = try await making.lending.expect(ticket, from: user)
            try await Upload.save(request, to: temp, most: Lending.limits.bytes, spare: Lending.limits.spare)
            return took(try await making.took(temp, named: name, for: ticket, from: user))
        }
        api.get("social/lend/:ticket/parts") { request, context -> LendParts in
            let user = try await who(request).user, version = request.uri.queryParameters["v"].map(String.init) ?? ""
            return LendParts(have: try await making.lending.parts(of: try context.parameters.require("ticket"), version, from: user))
        }
        api.put("social/lend/:ticket/parts") { request, context -> Response in
            let user = try await who(request).user, ticket = try context.parameters.require("ticket"), query = request.uri.queryParameters
            guard let at = query["at"].flatMap({ Int64($0) }), let of = query["of"].flatMap({ Int64($0) }) else { throw HTTPError(.badRequest, message: "Which part of the song is this?") }
            let version = query["v"].map(String.init) ?? "", temp = try await making.lending.expect(ticket, from: user, version, at: at, of: of)
            try await Upload.save(request, to: temp, most: of - at, spare: Lending.limits.spare)
            guard let whole = try await making.lending.add(temp, to: ticket, version, at: at, of: of) else { return took([]) }
            do {
                let done = try await making.took(whole, named: query["name"].map(String.init) ?? "", for: ticket, from: user)
                await making.lending.clear(ticket)
                return took(done)
            } catch {
                // Of no use, or nobody waits for it any more. Anything else, a full disk say, and it's tried again from the last piece on.
                if let why = (error as? Refusal)?.reason, why != .full { await making.lending.clear(ticket) } else { await making.lending.joined(ticket) }
                throw error
            }
        }
        api.put("social/lend/:ticket/cover") { request, context -> HTTPResponse.Status in
            let user = try await who(request).user
            try await making.lending.cover(Data(buffer: try await request.body.collect(upTo: Lending.limits.cover)), for: try context.parameters.require("ticket"), from: user)
            return .noContent
        }
        api.delete("social/lend/:ticket") { request, context -> HTTPResponse.Status in
            await making.lending.drop(try context.parameters.require("ticket"), from: try await who(request).user)
            return .noContent
        }
        api.post("social/tapes") { request, context -> Mixtape in
            let user = try await who(request).user
            return try await together.tape(try await request.decode(as: MixtapeRequest.self, context: context), from: user)
        }
        api.get("social/tapes/:id") { request, context -> Mixtape in
            try await together.mixtape(try context.parameters.require("id"), for: try await who(request).user)
        }
        api.put("social/tapes/:id/voices/:spot") { request, context -> HTTPResponse.Status in
            let user = try await who(request).user
            let sound = try await request.body.collect(upTo: Mixtape.voiceBytes)
            try await together.voice(Data(buffer: sound), try context.parameters.require("spot"), on: try context.parameters.require("id"), by: user)
            return .noContent
        }
        api.get("social/tapes/:id/voices/:spot") { request, context -> Response in
            let file = try await together.voiceFile(try context.parameters.require("spot"), on: try context.parameters.require("id"), for: try await who(request).user)
            return try await serve(file, request: request, context: context)
        }
        api.post("social/tapes/:id/:step") { request, context -> HTTPResponse.Status in
            try await making.step(try context.parameters.require("step"), try context.parameters.require("id"), by: try await who(request).user)
            return .noContent
        }
        api.delete("social/tapes/:id") { request, context -> HTTPResponse.Status in
            try await together.bin(try context.parameters.require("id"), by: try await who(request).user)
            return .noContent
        }
        api.put("social/air") { request, context -> [String] in
            let user = try await who(request).user
            return try await air.tell(try await request.decode(as: AirState.self, context: context), from: user)
        }
        api.delete("social/air") { request, _ -> HTTPResponse.Status in
            await air.off(try await who(request).user)
            return .noContent
        }
        api.get("social/air/:name") { request, context -> AirNow in
            let after = request.uri.queryParameters["after"].flatMap { Int($0) }
            let apart = request.uri.queryParameters["apart"] == "1"
            return try await air.listen(to: try Self.name(context), after: after, apart: apart, as: try await who(request).user)
        }
        api.get("social/air") { request, _ -> JamDesk in
            try await air.desk(of: try await who(request).user, after: request.uri.queryParameters["after"].flatMap { Int($0) })
        }
        api.post("social/air/:name/songs") { request, context -> JamAnswer in
            let user = try await who(request).user
            return try await air.add(try await request.decode(as: [SongName].self, context: context), to: try Self.name(context), by: user)
        }
        api.delete("social/air/:name/songs/:id") { request, context -> HTTPResponse.Status in
            try await air.takeOut(try context.parameters.require("id"), of: try Self.name(context), by: try await who(request).user)
            return .noContent
        }
        api.post("social/air/:name/moves") { request, context -> HTTPResponse.Status in
            let user = try await who(request).user
            try await air.move(try await request.decode(as: JamMove.self, context: context), of: try Self.name(context), by: user)
            return .noContent
        }
        api.post("social/air/:name/reactions") { request, context -> HTTPResponse.Status in
            let user = try await who(request).user
            try await air.react(try await request.decode(as: JamReaction.self, context: context).what, to: try Self.name(context), by: user)
            return .noContent
        }
        api.get("social/news") { request, _ -> SocialNews in
            let user = try await who(request).user
            let version = await air.news(for: user, after: request.uri.queryParameters["after"].flatMap { Int($0) })
            return SocialNews(version: version, waiting: await together.waiting(for: user))
        }
        api.delete("social/air/:name") { request, context -> HTTPResponse.Status in
            await air.leave(try Self.name(context), try await who(request).user, apart: request.uri.queryParameters["apart"] == "1")
            return .noContent
        }
        api.put("social/taste") { request, context -> HTTPResponse.Status in
            let user = try await who(request).user
            await taste.set(try await request.decode(as: [TastePlay].self, context: context), for: user)
            return .noContent
        }
        api.get("social/blend/:name") { request, context -> Blend in
            try await taste.blend(try await who(request).user, with: try Self.name(context))
        }

        // Notifications: the caller's own ntfy topic.
        api.get("me/notify") { request, _ -> NotifySettings in
            NotifySettings(ntfy: await auth.ntfy(try await who(request).user))
        }
        api.put("me/notify") { request, context -> HTTPResponse.Status in
            let body = try await request.decode(as: NotifySettings.self, context: context)
            let url = body.ntfy?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let url, !url.isEmpty {
                guard let parsed = URL(string: url), ["http", "https"].contains(parsed.scheme ?? ""), parsed.host != nil,
                      parsed.path.count > 1 else {
                    throw HTTPError(.badRequest, message: "That isn't an ntfy topic address, like https://ntfy.sh/your-topic.")
                }
                let user = try await who(request).user
                guard await notifier.allows(url, for: user) else {
                    throw HTTPError(.badRequest, message: "That address isn't out on the internet. Use an ntfy anyone can reach, like https://ntfy.sh/your-topic.")
                }
                await auth.setNtfy(user, url)
            } else {
                await auth.setNtfy(try await who(request).user, nil)
            }
            return .noContent
        }
        api.post("me/notify/test") { request, _ -> HTTPResponse.Status in
            do {
                try await pipeline.testNotification(user: try await who(request).user)
            } catch Notifier.NotifyError.noTopic {
                throw HTTPError(.conflict, message: "Notifications aren't set up for you on this server.")
            } catch {
                throw HTTPError(.badGateway, message: "ntfy didn't take it. Check the topic address.")
            }
            return .noContent
        }

        // Backups: each phone's files, kept once per user however many backups have them.
        api.get("backups") { request, _ -> [BackupSummary] in await backups.list(try await who(request).user) }
        api.get("backups/:id") { request, context -> BackupManifest in
            guard let manifest = await backups.manifest(try await who(request).user, id: try context.parameters.require("id")) else {
                throw HTTPError(.notFound, message: "No such backup.")
            }
            return manifest
        }
        api.put("backups/:id") { request, context -> HTTPResponse.Status in
            let id = try context.parameters.require("id")
            guard Backups.validID(id) else { throw HTTPError(.badRequest, message: "That isn't a backup id.") }
            // Thousands of songs make a manifest of a megabyte or two; well under this.
            let body = try await request.body.collect(upTo: 64 << 20)
            guard var manifest = try? JSONDecoder().decode(BackupManifest.self, from: Data(buffer: body)) else {
                throw HTTPError(.badRequest, message: "That backup didn't read right.")
            }
            manifest.id = id
            let missing = try await backups.save(try await who(request).user, manifest)
            guard missing.isEmpty else {
                throw HTTPError(.conflict, message: missing.count == 1 ? "A file of this backup hasn't arrived. Send it first."
                    : "\(missing.count) files of this backup haven't arrived. Send them first.")
            }
            return .noContent
        }
        api.delete("backups/:id") { request, context -> HTTPResponse.Status in
            await backups.delete(try await who(request).user, id: try context.parameters.require("id")) ? .noContent : .notFound
        }
        api.post("backups/missing") { request, context -> BackupHashes in
            let body = try await request.body.collect(upTo: 16 << 20)
            guard let asked = try? JSONDecoder().decode(BackupHashes.self, from: Data(buffer: body)) else {
                throw HTTPError(.badRequest, message: "That list didn't read right.")
            }
            return BackupHashes(hashes: await backups.missing(try await who(request).user, asked.hashes))
        }
        // One file, streamed to disk as it comes and hashed on the way: it's kept only if it matches its name.
        api.put("backups/blobs/:hash") { request, context -> HTTPResponse.Status in
            let hash = try context.parameters.require("hash")
            guard BackupHashes.valid(hash) else { throw HTTPError(.badRequest, message: "That isn't a file's hash.") }
            let user = try await who(request).user
            let temp = try await backups.incoming(user)
            guard FileManager.default.createFile(atPath: temp.path, contents: nil),
                  let out = try? FileHandle(forWritingTo: temp) else {
                throw HTTPError(.init(code: 507, reasonPhrase: "Insufficient Storage"), message: "The server couldn't write the file.")
            }
            var sha = SHA256Hasher()
            do {
                for try await chunk in request.body {
                    let bytes = Array(chunk.readableBytesView)
                    sha.update(bytes)
                    try out.write(contentsOf: bytes)
                }
                try out.close()
            } catch {
                try? out.close()
                try? FileManager.default.removeItem(at: temp)
                throw HTTPError(.init(code: 507, reasonPhrase: "Insufficient Storage"), message: "The server couldn't write the file. Is its disk full?")
            }
            guard sha.finish() == hash else {
                try? FileManager.default.removeItem(at: temp)
                throw HTTPError(.unprocessableContent, message: "The file arrived damaged. Try again.")
            }
            try await backups.accept(user, temp: temp, hash: hash)
            return .noContent
        }
        api.get("backups/blobs/:hash") { request, context -> Response in
            guard let url = await backups.blob(try await who(request).user, try context.parameters.require("hash")) else {
                throw HTTPError(.notFound, message: "That file isn't in your backups.")
            }
            return try await serve(url, request: request, context: context, type: "application/octet-stream")
        }
        return router
    }

    /// A file, honouring `Range` so an interrupted download can resume where it stopped.
    static func serve(_ url: URL, request: Request, context: some RequestContext, type: String? = nil) async throws -> Response {
        let size = Int((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)??.intValue ?? 0)
        guard size > 0 else { throw HTTPError(.notFound, message: "No such file.") }
        let io = FileIO()
        var headers = HTTPFields()
        headers[.acceptRanges] = "bytes"
        headers[.contentType] = type ?? mimeType(url.pathExtension)

        if let range = request.headers[.range].flatMap({ byteRange($0, size: size) }) {
            headers[.contentRange] = "bytes \(range.lowerBound)-\(range.upperBound)/\(size)"
            headers[.contentLength] = String(range.count)
            let body = try await io.loadFile(path: url.path, range: range, context: context)
            return Response(status: .partialContent, headers: headers, body: body)
        }
        headers[.contentLength] = String(size)
        return Response(status: .ok, headers: headers, body: try await io.loadFile(path: url.path, context: context))
    }

    /// "bytes=100-", "bytes=100-199", "bytes=-500" → a range inside the file; nil if it can't be satisfied.
    static func byteRange(_ header: String, size: Int) -> ClosedRange<Int>? {
        guard header.hasPrefix("bytes="), !header.contains(",") else { return nil }
        let spec = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard spec.count == 2 else { return nil }
        let start = Int(spec[0].trimmingCharacters(in: .whitespaces)), end = Int(spec[1].trimmingCharacters(in: .whitespaces))
        switch (start, end) {
        case let (s?, e?) where s <= e && s < size: return s ... min(e, size - 1)
        case let (s?, nil) where s < size: return s ... size - 1
        case let (nil, n?) where n > 0: return max(0, size - n) ... size - 1
        default: return nil
        }
    }

    static func mimeType(_ ext: String) -> String {
        switch ext.lowercased() {
        case "flac": "audio/flac"
        case "mp3": "audio/mpeg"
        case "m4a", "aac": "audio/mp4"
        case "wav": "audio/wav"
        case "aif", "aiff": "audio/aiff"
        case "jpg", "jpeg": "image/jpeg"
        case "png": "image/png"
        default: "application/octet-stream"
        }
    }
}

/// `POST /v1/admin/pair` and `PUT /v1/admin/users/{name}`: which user a code is for (nil = the owner), and a
/// priority to give them.
struct PairFor: Codable {
    var user: String?
    var priority: Int?
    /// An invite link lasting this many days instead of a 10-minute code.
    var days: Int?
}

extension ServerInfo: @retroactive ResponseEncodable {}
extension PairResponse: @retroactive ResponseEncodable {}
extension PairCode: @retroactive ResponseEncodable {}
extension SearchResults: @retroactive ResponseEncodable {}
extension Job: @retroactive ResponseEncodable {}
extension InboxItem: @retroactive ResponseEncodable {}
extension ImportStatus: @retroactive ResponseEncodable {}
extension CatalogAlbumDetail: @retroactive ResponseEncodable {}
extension CatalogRemoval: @retroactive ResponseEncodable {}
extension BackupSummary: @retroactive ResponseEncodable {}
extension BackupManifest: @retroactive ResponseEncodable {}
extension BackupHashes: @retroactive ResponseEncodable {}
extension NotifySettings: @retroactive ResponseEncodable {}
extension JoinReply: @retroactive ResponseEncodable {}
extension ServerUser: @retroactive ResponseEncodable {}
extension JoinSetting: @retroactive ResponseEncodable {}
extension DownloadSetting: @retroactive ResponseEncodable {}
extension RetentionSetting: @retroactive ResponseEncodable {}
extension JoinPending: @retroactive ResponseEncodable {}
extension SpaceStatus: @retroactive ResponseEncodable {}
extension SpaceOverview: @retroactive ResponseEncodable {}
extension SpaceAsk: @retroactive ResponseEncodable {}
extension StayStatus: @retroactive ResponseEncodable {}
extension StayRule: @retroactive ResponseEncodable {}
extension StayAsk: @retroactive ResponseEncodable {}

/// Each request's context: Hummingbird's own, and the address the connection came from (for joining, `JoinGate`).
public struct MemusicRequestContext: RequestContext, RemoteAddressRequestContext {
    public var coreContext: CoreRequestContextStorage
    public let remoteAddress: SocketAddress?

    public init(source: ApplicationRequestContextSource) {
        coreContext = .init(source: source)
        remoteAddress = source.channel.remoteAddress
    }

    /// "192.168.1.23": the caller's address, or nil (a test, a Unix socket).
    var remoteIP: String? { remoteAddress?.ipAddress }
}

extension Request {
    /// The headers by lowercased name; the first of each.
    var headerDictionary: [String: String] {
        Dictionary(headers.map { ($0.name.canonicalName.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
    }
}

/// `GET /v1/admin/backups`: one user's backups and the space they take.
public struct BackupStore: Codable, Sendable, ResponseEncodable {
    public var user: String
    public var stored: Int64
    public var backups: [BackupSummary]
}

/// GET v1/flags: features the server owner switched off.
struct FeatureFlags: Codable, Sendable, ResponseEncodable {
    var flags: [String: Bool]
}
