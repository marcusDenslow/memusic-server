import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import MeMusicCore

/// A source plugin running as a program of its own (`PluginHost`), reached over HTTP. To the rest of the server it's
/// a `Source` like any other: the pipeline, searches and importer never know the difference.
///
/// Its id comes from the server's settings (`MEMUSIC_PLUGINS=<id>=<url>`), so requests stored with it find it again
/// even while the plugin is still starting. Its name and whether it archives deliveries come from the plugin itself.
public final class RemoteSource: Source, @unchecked Sendable {
    public let id: String
    let base: URL
    let key: String?

    private let lock = NSLock()
    private var described: PluginAPI.Description?

    public var name: String { lock.withLock { described?.name } ?? id.prefix(1).uppercased() + id.dropFirst() }
    public var archivesDeliveries: Bool { lock.withLock { described?.archivesDeliveries } ?? true }

    /// Nothing heard from the plugin for this long while following a fetch: give up on that copy.
    static let patience: TimeInterval = 120

    public init(id: String, url: URL, key: String?) {
        self.id = id
        self.base = url
        self.key = key
    }

    // MARK: Source

    public func status() async -> SourceStatus {
        do {
            let description: PluginAPI.Description = try await get("v1/plugin")
            lock.withLock { described = description }
            if description.id != id {
                return SourceStatus(id: id, name: name, ready: false,
                                    detail: "the plugin at \(base.absoluteString) says it is “\(description.id)”, not “\(id)”")
            }
            if description.api > PluginAPI.version {
                return SourceStatus(id: id, name: name, ready: false, detail: "the plugin is newer than this server; update the server")
            }
            var status: SourceStatus = try await get("v1/status")
            status.id = id
            return status
        } catch {
            return SourceStatus(id: id, name: name, ready: false, detail: "can't reach the plugin at \(base.absoluteString)")
        }
    }

    public func search(_ query: String) -> AsyncThrowingStream<SourceResults, Error> {
        // Unstructured, so it inherits `Requester.current` from whoever started the search.
        let requester = Requester.current
        return AsyncThrowingStream { continuation in
            let task = Task {
                var started: String?
                var failure: Error?
                do {
                    // What it is decides whose music it finds (`Searches.isOwners`), and it may have been away when the server started.
                    if self.lock.withLock({ self.described == nil }) {
                        let description: PluginAPI.Description = try await self.get("v1/plugin")
                        self.lock.withLock { self.described = description }
                    }
                    let reply: PluginAPI.Started = try await self.post("v1/searches", PluginAPI.SearchRequest(query: query, requester: requester))
                    started = reply.id
                    var version = 0
                    while !Task.isCancelled {
                        let state: PluginAPI.SearchState = try await self.get("v1/searches/\(reply.id)?after=\(version)&wait=10")
                        if state.version > version {
                            version = state.version
                            continuation.yield(SourceResults(offers: state.offers.filter { $0.candidate.source == self.id }, answered: state.answered))
                        }
                        if state.done {
                            if let error = state.error { throw FetchFailure(error) }
                            break
                        }
                    }
                } catch {
                    failure = error
                }
                // Asked first: finishing cancels this task too, and then every search would look like one that was left.
                let left = Task.isCancelled
                continuation.finish(throwing: failure)
                if left, let id = started { Task { try? await self.delete("v1/searches/\(id)") } }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func alternatives(to offer: Offer) async -> [Offer] {
        let reply: PluginAPI.Offers? = try? await post("v1/alternatives", PluginAPI.OfferBody(offer: offer))
        return reply?.offers ?? []
    }

    public func lower(than offer: Offer) async -> [Offer] {
        let reply: PluginAPI.Offers? = try? await post("v1/lower", PluginAPI.OfferBody(offer: offer))
        return reply?.offers ?? []
    }

    public func fetch(_ offer: Offer, into directory: URL, report: @escaping @Sendable (FetchEvent) async -> Void) async throws {
        let request = PluginAPI.FetchRequest(offer: offer, directory: directory.path, requester: Requester.current)
        var fetch: PluginAPI.Started?
        var lastHeard = Date()
        let following = Following()
        do {
            try await withTaskCancellationHandler {
                while true {
                    try Task.checkCancellation()
                    do {
                        // (Re)start: after a plugin restart its fetch is gone, and asking again picks the transfer up.
                        if fetch == nil {
                            fetch = try await post("v1/fetches", request)
                            following.set(fetch?.id)
                        }
                        guard let current = fetch else { continue }
                        let state: PluginAPI.FetchState = try await get("v1/fetches/\(current.id)?after=\(current.next)&wait=15")
                        lastHeard = .now
                        for event in state.events { await report(event) }
                        fetch?.next = state.next
                        if state.done {
                            if let failure = state.failure { throw FetchFailure(failure) }
                            return
                        }
                    } catch let failure as FetchFailure {
                        throw failure
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch PluginError.status(404, _) {
                        fetch = nil // the plugin restarted and forgot it
                    } catch PluginError.status(_, let message) {
                        throw FetchFailure(message)
                    } catch {
                        if Date().timeIntervalSince(lastHeard) > Self.patience { throw FetchFailure("Lost touch with the \(name) plugin") }
                        try await Task.sleep(for: .seconds(2))
                    }
                }
            } onCancel: {
                // Stop the plugin following it too; the files it already brought stay where they are.
                if let id = following.get() { Task { try? await self.delete("v1/fetches/\(id)") } }
            }
        }
    }

    public func cancel(_ offer: Offer) async {
        try? await send("POST", "v1/cancel", body: PluginAPI.OfferBody(offer: offer))
    }

    /// Which fetch at the plugin this one is following, readable from the cancellation handler.
    private final class Following: @unchecked Sendable {
        private let lock = NSLock()
        private var id: String?
        func set(_ id: String?) { lock.withLock { self.id = id } }
        func get() -> String? { lock.withLock { id } }
    }

    // MARK: HTTP

    /// Hummingbird's error shape: {"error":{"message":"…"}}
    struct ErrorBody: Decodable {
        struct Inner: Decodable { let message: String }
        let error: Inner
    }

    enum PluginError: LocalizedError {
        case status(Int, String)
        var errorDescription: String? { if case let .status(_, message) = self { message } else { nil } }
    }

    private func get<T: Decodable>(_ path: String) async throws -> T {
        try JSONDecoder().decode(T.self, from: await send("GET", path, body: Optional<Int>.none))
    }

    private func post<T: Decodable>(_ path: String, _ body: some Encodable) async throws -> T {
        try JSONDecoder().decode(T.self, from: await send("POST", path, body: body))
    }

    private func delete(_ path: String) async throws {
        _ = try await send("DELETE", path, body: Optional<Int>.none)
    }

    @discardableResult
    private func send(_ method: String, _ path: String, body: (some Encodable)?) async throws -> Data {
        // appending(path:) would escape the "?", so the query goes on separately.
        let split = path.split(separator: "?", maxSplits: 1).map(String.init)
        var url = base.appending(path: split[0])
        if split.count == 2, var c = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            c.percentEncodedQuery = split[1]
            url = c.url ?? url
        }
        var request = URLRequest(url: url, timeoutInterval: 40)
        request.httpMethod = method
        if let key, !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let (data, response) = try await URLSession.shared.answer(to: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200 ..< 300).contains(status) else {
            let message = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error.message
            throw PluginError.status(status, message ?? "The \(name) plugin answered \(status)")
        }
        return data
    }
}
