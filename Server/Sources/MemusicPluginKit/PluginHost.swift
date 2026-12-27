import Foundation
import Hummingbird
import MeMusicCore

/// Serves a `Source` as a meMusic Server plugin (`PluginAPI`). A plugin's whole `main` is its source and one call:
///
///     try await PluginHost.run(MySource(...), port: 8485, key: env["MEMUSIC_PLUGIN_KEY"])
///
/// Searches and fetches live here between the server's calls: a search's latest list, a fetch's events so far. The
/// server asks with `after=` and `wait=` (a long poll), so it hears about changes within a tenth of a second without
/// asking ten times a second.
public enum PluginHost {
    /// Runs until the task is cancelled or the process is stopped. `onRunning` gets the port (useful with port 0).
    public static func run(_ source: some Source, port: Int = PluginAPI.defaultPort, key: String? = nil,
                           onRunning: (@Sendable (Int) async -> Void)? = nil) async throws {
        let sessions = PluginSessions(source: source)
        let app = Application(router: router(sessions, key: key),
                              configuration: .init(address: .hostname("0.0.0.0", port: port), serverName: "memusic-plugin"),
                              onServerRunning: { channel in
                                  let bound = channel.localAddress?.port ?? port
                                  pluginLog("\(source.name) plugin (\(source.id)) on port \(bound)\(key?.isEmpty == false ? ", key required" : "")")
                                  await onRunning?(bound)
                              })
        let sweep = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                await sessions.prune()
            }
        }
        defer { sweep.cancel() }
        try await app.runService()
    }

    static func router<S: Source>(_ sessions: PluginSessions<S>, key: String?) -> Router<BasicRequestContext> {
        let router = Router()
        if let key, !key.isEmpty { router.add(middleware: KeyMiddleware(key: key)) }
        let source = sessions.source

        router.get("v1/plugin") { _, _ in
            PluginAPI.Description(id: source.id, name: source.name, archivesDeliveries: source.archivesDeliveries)
        }
        router.get("v1/status") { _, _ in await source.status() }

        router.post("v1/searches") { request, context -> PluginAPI.Started in
            let body = try await request.decode(as: PluginAPI.SearchRequest.self, context: context)
            return PluginAPI.Started(id: await sessions.startSearch(body))
        }
        router.get("v1/searches/:id") { request, context -> PluginAPI.SearchState in
            let id = try context.parameters.require("id")
            guard let state = await sessions.search(id, after: request.int("after") ?? -1, wait: request.wait) else {
                throw HTTPError(.notFound, message: "No such search.")
            }
            return state
        }
        router.delete("v1/searches/:id") { _, context -> HTTPResponse.Status in
            await sessions.stopSearch(try context.parameters.require("id"))
            return .noContent
        }
        router.post("v1/alternatives") { request, context -> PluginAPI.Offers in
            let body = try await request.decode(as: PluginAPI.OfferBody.self, context: context)
            return PluginAPI.Offers(offers: await source.alternatives(to: body.offer))
        }
        router.post("v1/lower") { request, context -> PluginAPI.Offers in
            let body = try await request.decode(as: PluginAPI.OfferBody.self, context: context)
            return PluginAPI.Offers(offers: await source.lower(than: body.offer))
        }

        router.post("v1/fetches") { request, context -> PluginAPI.Started in
            let body = try await request.decode(as: PluginAPI.FetchRequest.self, context: context)
            return try await sessions.startFetch(body)
        }
        router.get("v1/fetches/:id") { request, context -> PluginAPI.FetchState in
            let id = try context.parameters.require("id")
            guard let state = await sessions.fetch(id, after: request.int("after") ?? 0, wait: request.wait) else {
                throw HTTPError(.notFound, message: "No such fetch.")
            }
            return state
        }
        router.delete("v1/fetches/:id") { _, context -> HTTPResponse.Status in
            await sessions.stopFetch(try context.parameters.require("id"))
            return .noContent
        }
        router.post("v1/cancel") { request, context -> HTTPResponse.Status in
            let body = try await request.decode(as: PluginAPI.OfferBody.self, context: context)
            await sessions.cancel(body.offer)
            return .noContent
        }
        return router
    }
}

/// What the server started and hasn't collected yet.
actor PluginSessions<S: Source> {
    nonisolated let source: S

    private struct Search {
        var state: PluginAPI.SearchState
        var task: Task<Void, Never>?
        var started: Date
    }

    private struct Fetch {
        /// The offer and the folder: asking for the same again joins this one.
        var key: String
        var offer: Offer
        var events: [FetchEvent] = []
        var done = false
        var failure: String?
        var task: Task<Void, Never>?
        var touched = Date()
    }

    private var searches: [String: Search] = [:]
    private var fetches: [String: Fetch] = [:]

    init(source: S) { self.source = source }

    // MARK: Searches

    func startSearch(_ request: PluginAPI.SearchRequest) -> String {
        let id = UUID().uuidString.lowercased()
        searches[id] = Search(state: PluginAPI.SearchState(offers: [], answered: 0, version: 0, done: false), started: .now)
        // The source reads `Requester.current` in the task its stream starts, which inherits it from here.
        let stream = Requester.$current.withValue(request.requester) { source.search(request.query) }
        searches[id]?.task = Task {
            do {
                for try await results in stream { self.update(id, results) }
                self.finish(id, error: nil)
            } catch is CancellationError {
                self.finish(id, error: nil)
            } catch {
                self.finish(id, error: error.localizedDescription)
            }
        }
        return id
    }

    private func update(_ id: String, _ results: SourceResults) {
        guard var search = searches[id] else { return }
        search.state.offers = results.offers
        search.state.answered = results.answered
        search.state.version += 1
        searches[id] = search
    }

    private func finish(_ id: String, error: String?) {
        guard var search = searches[id], !search.state.done else { return }
        search.state.done = true
        search.state.error = error
        search.state.version += 1
        searches[id] = search
    }

    func search(_ id: String, after: Int, wait: TimeInterval) async -> PluginAPI.SearchState? {
        let deadline = Date().addingTimeInterval(wait)
        while true {
            guard let state = searches[id]?.state else { return nil }
            if state.version > after || state.done || Date() >= deadline { return state }
            try? await Task.sleep(for: .milliseconds(100))
            if Task.isCancelled { return searches[id]?.state }
        }
    }

    func stopSearch(_ id: String) {
        searches[id]?.task?.cancel()
        searches[id] = nil
    }

    // MARK: Fetches

    func startFetch(_ request: PluginAPI.FetchRequest) throws -> PluginAPI.Started {
        let key = request.offer.candidate.id + "|" + request.directory
        if let (id, running) = fetches.first(where: { $0.value.key == key && !$0.value.done }) {
            fetches[id]?.touched = .now
            return PluginAPI.Started(id: id, next: running.events.count)
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: request.directory, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw HTTPError(.badRequest, message: "This plugin can't see \(request.directory). Mount the server's music folder at the "
                + "same path in the plugin's container (both use /music).")
        }
        let id = UUID().uuidString.lowercased()
        let offer = request.offer
        fetches[id] = Fetch(key: key, offer: offer)
        let directory = URL(fileURLWithPath: request.directory)
        fetches[id]?.task = Task {
            do {
                try await source.fetch(offer, into: directory, for: request.requester) { event in await self.append(id, event) }
                self.end(id, failure: nil)
            } catch is CancellationError {
                self.end(id, failure: "Stopped")
            } catch let failure as FetchFailure {
                self.end(id, failure: failure.reason)
            } catch {
                self.end(id, failure: error.localizedDescription)
            }
        }
        return PluginAPI.Started(id: id)
    }

    private func append(_ id: String, _ event: FetchEvent) {
        fetches[id]?.events.append(event)
    }

    private func end(_ id: String, failure: String?) {
        guard fetches[id]?.done == false else { return }
        fetches[id]?.done = true
        fetches[id]?.failure = failure
        fetches[id]?.touched = .now
    }

    func fetch(_ id: String, after: Int, wait: TimeInterval) async -> PluginAPI.FetchState? {
        let deadline = Date().addingTimeInterval(wait)
        while true {
            guard let fetch = fetches[id] else { return nil }
            fetches[id]?.touched = .now
            if fetch.events.count > after || fetch.done || Date() >= deadline {
                let from = min(max(after, 0), fetch.events.count)
                return PluginAPI.FetchState(events: Array(fetch.events[from...]), next: fetch.events.count, done: fetch.done,
                                            failure: fetch.failure)
            }
            try? await Task.sleep(for: .milliseconds(100))
            if Task.isCancelled { return nil }
        }
    }

    func stopFetch(_ id: String) {
        fetches[id]?.task?.cancel()
        fetches[id] = nil
    }

    func cancel(_ offer: Offer) async {
        for (id, fetch) in fetches where fetch.offer.candidate.id == offer.candidate.id {
            fetch.task?.cancel()
            fetches[id] = nil
        }
        await source.cancel(offer)
    }

    // MARK: Tidying

    /// Searches go after an hour; finished fetches nobody has asked about for ten minutes go too.
    func prune() {
        let now = Date()
        for (id, search) in searches where now.timeIntervalSince(search.started) > 3600 {
            search.task?.cancel()
            searches[id] = nil
        }
        for (id, fetch) in fetches where fetch.done && now.timeIntervalSince(fetch.touched) > 600 {
            fetches[id] = nil
        }
    }
}

/// `Authorization: Bearer <key>` on every route.
struct KeyMiddleware<Context: RequestContext>: RouterMiddleware {
    let key: String

    func handle(_ request: Request, context: Context, next: (Request, Context) async throws -> Response) async throws -> Response {
        let given: String? = request.headers[.authorization]
        guard given == "Bearer \(key)" else {
            throw HTTPError(.unauthorized, message: "Wrong or missing plugin key (MEMUSIC_PLUGIN_KEY).")
        }
        return try await next(request, context)
    }
}

extension Request {
    func int(_ name: String) -> Int? { uri.queryParameters.get(name, as: Int.self) }
    /// `wait=` seconds, 0…25: long enough to save requests, short enough for any proxy's timeout.
    var wait: TimeInterval { min(max(uri.queryParameters.get("wait", as: Double.self) ?? 0, 0), 25) }
}

extension PluginAPI.Description: ResponseEncodable {}
extension PluginAPI.Started: ResponseEncodable {}
extension PluginAPI.SearchState: ResponseEncodable {}
extension PluginAPI.Offers: ResponseEncodable {}
extension PluginAPI.FetchState: ResponseEncodable {}
extension ServerInfo.SourceState: @retroactive ResponseEncodable {}

/// One line to stdout, which is where `docker logs` looks.
public func pluginLog(_ text: String) {
    let stamp = Date().formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day().time(includingFractionalSeconds: false))
    FileHandle.standardOutput.write(Data("\(stamp) \(text)\n".utf8))
}
