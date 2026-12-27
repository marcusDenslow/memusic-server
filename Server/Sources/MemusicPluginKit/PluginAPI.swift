import Foundation
import MeMusicCore

/// The source plugin protocol: how meMusic Server talks to a source that runs as a program of its own. JSON over HTTP,
/// usually inside a compose network where only the server can reach the plugin. Every route wants
/// `Authorization: Bearer <MEMUSIC_PLUGIN_KEY>` when that key is set on both sides.
///
/// | Method | Path | |
/// |---|---|---|
/// | GET | `/v1/plugin` | `Description`: its id, name, and whether deliveries are archived |
/// | GET | `/v1/status` | `SourceStatus`: ready, and a line about it |
/// | POST | `/v1/searches` | `SearchRequest` → `Started` |
/// | GET | `/v1/searches/{id}?after=N&wait=S` | `SearchState`, once its version passes N (or S seconds go by) |
/// | DELETE | `/v1/searches/{id}` | stop it |
/// | POST | `/v1/alternatives` | `OfferBody` → `Offers`: other copies of the same thing, best first |
/// | POST | `/v1/lower` | `OfferBody` → `Offers`: good copies of it that aren't lossless (404 from plugins built before this) |
/// | POST | `/v1/fetches` | `FetchRequest` → `Started`. The same offer into the same folder again joins the fetch already running |
/// | GET | `/v1/fetches/{id}?after=N&wait=S` | `FetchState`: the events from N on, whether it's done, and why it failed |
/// | DELETE | `/v1/fetches/{id}` | stop following it (the server lost interest; the files stay) |
/// | POST | `/v1/cancel` | `OfferBody`: abandon this offer's fetch and tidy up at the source |
///
/// Files: a fetch writes into `FetchRequest.directory`, a path on the server's own disk. The plugin has to see the
/// server's music folder at the same path (both containers mount it at /music).
public enum PluginAPI {
    /// Bumped only for a change an older server couldn't follow.
    public static let version = 1
    public static let defaultPort = 8485

    public struct Description: Codable, Sendable {
        public var id: String
        public var name: String
        public var archivesDeliveries: Bool
        public var api: Int

        public init(id: String, name: String, archivesDeliveries: Bool, api: Int = PluginAPI.version) {
            self.id = id
            self.name = name
            self.archivesDeliveries = archivesDeliveries
            self.api = api
        }
    }

    public struct SearchRequest: Codable, Sendable {
        public var query: String
        /// Who's asking, so the plugin can share out its limits fairly (`RateGate`). Nil: nobody in particular.
        public var requester: Requester?

        public init(query: String, requester: Requester?) {
            self.query = query
            self.requester = requester
        }
    }

    public struct Started: Codable, Sendable {
        public var id: String
        /// Where to start reading events: 0 for something new, further on when joining a fetch already under way (so
        /// its story isn't told twice).
        public var next: Int

        public init(id: String, next: Int = 0) {
            self.id = id
            self.next = next
        }
    }

    public struct SearchState: Codable, Sendable {
        /// The whole ranked list so far.
        public var offers: [Offer]
        public var answered: Int
        /// Goes up each time the list changes.
        public var version: Int
        public var done: Bool
        public var error: String?

        public init(offers: [Offer], answered: Int, version: Int, done: Bool, error: String? = nil) {
            self.offers = offers
            self.answered = answered
            self.version = version
            self.done = done
            self.error = error
        }
    }

    public struct OfferBody: Codable, Sendable {
        public var offer: Offer

        public init(offer: Offer) { self.offer = offer }
    }

    public struct Offers: Codable, Sendable {
        public var offers: [Offer]

        public init(offers: [Offer]) { self.offers = offers }
    }

    public struct FetchRequest: Codable, Sendable {
        public var offer: Offer
        /// An empty folder on the server's disk, which the plugin can see at the same path.
        public var directory: String
        /// Who it's for (`Requester.current` during the fetch). Nil from a server that doesn't say.
        public var requester: Requester?

        public init(offer: Offer, directory: String, requester: Requester? = nil) {
            self.offer = offer
            self.directory = directory
            self.requester = requester
        }
    }

    public struct FetchState: Codable, Sendable {
        public var events: [FetchEvent]
        /// Ask for `after=next` to get only what's new.
        public var next: Int
        public var done: Bool
        /// Done, but it didn't work: why, for the request's story.
        public var failure: String?

        public init(events: [FetchEvent], next: Int, done: Bool, failure: String? = nil) {
            self.events = events
            self.next = next
            self.done = done
            self.failure = failure
        }
    }
}
