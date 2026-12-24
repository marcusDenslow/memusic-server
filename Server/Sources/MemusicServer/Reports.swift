import Foundation
import MeMusicCore

/// What people report about each other (`/v1/social/reports`), for the owner to look at (`/v1/owner/reports`). Kept in
/// data/reports.json until the owner is done with it, or either of the two is off the server.
actor Reports {
    /// How many are kept of one person's, and of everyone's.
    static let limits = (each: 30, all: 500)

    private let social: Social
    private let now: @Sendable () -> Double
    private let store: JSONFile<[Report]>
    private var reports: [Report] { didSet { store.save(reports) } }

    init(config: ServerConfig, social: Social, now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }) {
        self.social = social
        self.now = now
        store = JSONFile(url: config.data.appending(path: "reports.json"))
        reports = store.load() ?? []
    }

    /// Newest first.
    var all: [Report] { reports.sorted { $0.at > $1.at } }

    /// The report, when it's news to the owner. Somebody who isn't there, or whom they've nothing to do with, is answered like
    /// anybody else: the answer mustn't tell.
    func take(_ body: ReportRequest, from user: String, owner: String) async throws -> Report? {
        guard Report.kinds.contains(body.kind) else { throw Refusal(.bad, "That can't be reported.") }
        guard body.about != user, await social.everyone().contains(body.about) else { return nil }
        // Who would look at it is who it's about.
        guard body.about != owner else {
            throw Refusal(.forbidden, "\(body.about) runs this server, so a report wouldn't reach anyone else. You can block them, or unpair from the server.")
        }
        let words = Social.line(body.words, Report.wordsLimit)
        guard !reports.contains(where: { $0.from == user && $0.about == body.about && $0.kind == body.kind && $0.words == words }) else { return nil }
        guard reports.count < Self.limits.all, reports.count(where: { $0.from == user }) < Self.limits.each else {
            throw Refusal(.tooMany, "There are plenty of reports waiting already.")
        }
        let report = Report(id: "r" + randomToken(10), from: user, about: body.about, kind: body.kind, words: words, at: now())
        reports.append(report)
        log("report \(report.id): \(body.kind)")
        return report
    }

    func done(_ id: String) throws {
        guard reports.contains(where: { $0.id == id }) else { throw Refusal(.gone, "That's gone.") }
        reports.removeAll { $0.id == id }
    }

    /// Off the server.
    func forget(_ user: String) {
        if reports.contains(where: { $0.about == user || $0.from == user }) { reports.removeAll { $0.about == user || $0.from == user } }
    }
}
