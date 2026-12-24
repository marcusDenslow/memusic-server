import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import MeMusicCore

/// Pushes to the phone when a request is ready or has failed, through ntfy (ntfy.sh, or a self-hosted ntfy): a
/// meMusic Server has no way to Apple's push service, and the ntfy app does. Each user picks their own topic in the
/// app (Settings → Server → Notifications); MEMUSIC_NTFY_URL is the owner's when they haven't. Song-by-song jobs of a
/// playlist import stay quiet.
public actor Notifier {
    private let auth: Auth
    private let ownerDefault: String?

    public init(auth: Auth, config: ServerConfig) {
        self.auth = auth
        ownerDefault = config.ntfyURL
    }

    /// The topic a user's notifications go to, if any.
    func topic(for user: String?) async -> String? {
        if let own = await auth.ntfy(user) { return own }
        return await auth.isOwner(user) ? ownerDefault : nil
    }

    func ready(_ job: Job, _ item: InboxItem) async {
        guard job.importID == nil else { return }
        let what = [item.artist, item.format].compactMap { $0 }.joined(separator: " · ")
        await send(to: job.user, title: "\(item.title) is ready",
                   message: (what.isEmpty ? "" : what + ". ") + "It comes over to your iPhone the next time Homespun is open.",
                   tags: ["musical_note"])
    }

    func failed(_ job: Job, reason: String) async {
        guard job.importID == nil else { return }
        await send(to: job.user, title: "Couldn't get \(job.candidate.title)", message: reason, tags: ["warning"])
    }

    /// Someone on the Wi-Fi asking to join (MEMUSIC_JOIN=ask): to the owner, who lets them in from the app or the
    /// command line.
    func joinRequest(user: String, device: String) async {
        await send(to: nil, title: "\(user) wants to join from \(device)",
                   message: "Open Homespun to let them in. The request expires in 15 minutes.",
                   tags: ["wave"])
    }

    /// Somebody reported a friend: to the owner, who can take people off the server.
    func reported(_ report: Report) async {
        await send(to: nil, title: "\(report.about) was reported", message: "Open the app to see why, and what you can do.", tags: ["triangular_flag_on_post"])
    }

    /// `POST /v1/me/notify/test`.
    func test(user: String?) async throws {
        guard let url = await topic(for: user) else { throw NotifyError.noTopic }
        try await post(url, title: "Homespun", message: "Notifications from this server are working. 🎧", tags: ["white_check_mark"])
    }

    enum NotifyError: Error { case noTopic, refused(Int) }

    private func send(to user: String?, title: String, message: String, tags: [String]) async {
        guard let url = await topic(for: user) else { return }
        do {
            try await post(url, title: title, message: message, tags: tags)
        } catch {
            log("notify \(user ?? "owner"): \(error)")
        }
    }

    private func post(_ topic: String, title: String, message: String, tags: [String]) async throws {
        guard let url = URL(string: topic) else { throw NotifyError.noTopic }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.httpBody = Data(message.utf8)
        // ntfy reads these headers; non-ASCII titles go through its RFC 2047 form.
        req.setValue(Self.header(title), forHTTPHeaderField: "Title")
        req.setValue(tags.joined(separator: ","), forHTTPHeaderField: "Tags")
        req.setValue("memusic://", forHTTPHeaderField: "Click")
        let (_, response) = try await URLSession.shared.answer(to: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200 ..< 300).contains(status) else { throw NotifyError.refused(status) }
    }

    /// HTTP headers are ASCII: anything else is sent as an encoded word, which ntfy decodes.
    static func header(_ s: String) -> String {
        s.allSatisfy(\.isASCII) ? s : "=?UTF-8?B?\(Data(s.utf8).base64EncodedString())?="
    }
}
