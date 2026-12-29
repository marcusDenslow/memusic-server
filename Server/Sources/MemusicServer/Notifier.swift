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

    /// `reason`: what our own check found. What a source said about it stays in the request's log: this goes through ntfy.
    func failed(_ job: Job, reason: String?) async {
        guard job.importID == nil else { return }
        await send(to: job.user, title: "Couldn't get \(job.candidate.title)", message: reason ?? "It didn't work out.", tags: ["warning"])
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

    /// Somebody's downloads wait for more space than they have: to the owner, who answers in the app. What they wrote stays
    /// between the two of them: it isn't sent through ntfy.
    func wantsSpace(_ ask: SpaceAsk) async {
        let songs = ask.need.songs == 1 ? "1 song" : "\(ask.need.songs) songs"
        await send(to: nil, title: "\(ask.name) asks for more space",
                   message: "\(ask.what)\(ask.others > 0 ? " and \(ask.others) more" : ""): \(songs), at most about \(SpaceEstimate.about(ask.need.most)). Open Homespun to answer.",
                   tags: ["floppy_disk"])
    }

    func gotSpace(_ user: String) async {
        await send(to: user, title: "You have more space", message: "Your downloads go on by themselves.", tags: ["white_check_mark"])
    }

    func noSpace(_ user: String) async {
        await send(to: user, title: "No more space for now", message: "The server's owner said no. Deleting music you don't need makes room too.",
                   tags: ["floppy_disk"])
    }

    /// A friend would like their music to stay on the server. What they wrote isn't sent (as in `wantsSpace`).
    func wantsToStay(_ user: String, called: String?) async {
        await send(to: nil, title: "\(called ?? user) asks to keep music on the server", message: "Answer in Homespun: Settings, Servers, Manage.", tags: ["floppy_disk"])
    }

    func stayAnswered(_ user: String, _ yes: Bool) async {
        await send(to: user, title: yes ? "Your music stays on the server" : "Your music doesn't stay on the server",
                   message: yes ? "What you download is kept there too from now on." : "The server's owner said no. It stays on your iPhone.", tags: ["floppy_disk"])
    }

    /// A playlist is as far ahead of the phone as it goes.
    func phoneFull(_ user: String, _ server: String) async {
        await send(to: user, title: "Songs are waiting for your phone", message: "Open Homespun to get them from \(server). The rest of your playlist comes after that.", tags: ["iphone"])
    }

    /// The disk is nearly full, so everyone's downloads wait.
    func diskFull(_ server: String) async {
        await send(to: nil, title: "\(server)'s disk is nearly full",
                   message: "New downloads wait until there's room. Nothing is deleted.", tags: ["warning"])
    }

    /// `POST /v1/me/notify/test`.
    func test(user: String?) async throws {
        guard let url = await topic(for: user) else { throw NotifyError.noTopic }
        try await post(url, to: user, title: "Homespun", message: "Notifications from this server are working. 🎧", tags: ["white_check_mark"])
    }

    enum NotifyError: Error { case noTopic, refused(Int) }

    private func send(to user: String?, title: String, message: String, tags: [String]) async {
        guard let url = await topic(for: user) else { return }
        do {
            try await post(url, to: user, title: title, message: message, tags: tags)
        } catch {
            log("notify \(user ?? "owner"): \(error)")
        }
    }

    /// Whether this person's notifications may go to that address. The owner's may go anywhere: it's their machine and
    /// their network, and a self-hosted ntfy is often on it. Anyone else's only out to the internet, or to the ntfy the
    /// owner set for the server (MEMUSIC_NTFY_URL): the server sends from inside the owner's network, and what's only
    /// reachable from there (the router, other containers, a cloud's metadata address) isn't for a friend to post to.
    func allows(_ topic: String, for user: String?) async -> Bool {
        guard let url = URL(string: topic), let host = url.host, !host.isEmpty else { return false }
        if await auth.isOwner(user) { return true }
        if let own = ownerDefault.flatMap(URL.init(string:)), own.host?.lowercased() == host.lowercased(), own.port == url.port, own.scheme == url.scheme { return true }
        return await Task.detached { Outside.isPublic(host: host) }.value
    }

    /// Never follows a redirect: an address out on the internet could answer with one that leads back inside.
    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private func post(_ topic: String, to user: String?, title: String, message: String, tags: [String]) async throws {
        // Checked as it's sent, not only when it's set: a name can come to mean another address, and one may have been
        // set before this was checked at all.
        guard let url = URL(string: topic), await allows(topic, for: user) else { throw NotifyError.noTopic }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.httpBody = Data(message.utf8)
        // ntfy reads these headers; non-ASCII titles go through its RFC 2047 form.
        req.setValue(Self.header(title), forHTTPHeaderField: "Title")
        req.setValue(tags.joined(separator: ","), forHTTPHeaderField: "Tags")
        req.setValue("memusic://", forHTTPHeaderField: "Click")
        let (_, response) = try await Self.session.answer(to: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200 ..< 300).contains(status) else { throw NotifyError.refused(status) }
    }

    /// HTTP headers are ASCII: anything else is sent as an encoded word, which ntfy decodes.
    static func header(_ s: String) -> String {
        s.allSatisfy(\.isASCII) ? s : "=?UTF-8?B?\(Data(s.utf8).base64EncodedString())?="
    }
}

/// Is a host out on the internet, and not on the server's own machine or network? By every address its name stands for:
/// one of them inside is enough to say no. An address written in an odd way ("127.1", "2130706433") is read here as the
/// system reads it when connecting.
enum Outside {
    static func isPublic(host: String) -> Bool {
        let host = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        var found: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, nil, &found) == 0, let first = found else { return false }
        defer { freeaddrinfo(first) }
        var next: UnsafeMutablePointer<addrinfo>? = first, any = false
        while let info = next {
            defer { next = info.pointee.ai_next }
            guard let address = info.pointee.ai_addr else { continue }
            if info.pointee.ai_family == AF_INET {
                let bytes = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) } }
                guard publicV4(bytes) else { return false }
            } else if info.pointee.ai_family == AF_INET6 {
                let bytes = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) } }
                guard publicV6(bytes) else { return false }
            } else {
                return false
            }
            any = true
        }
        return any
    }

    /// Not this machine, a private network, link-local (a cloud's metadata address is there), Tailscale and carrier NAT
    /// (100.64/10), the ranges kept for tests and protocols, or multicast and above.
    static func publicV4(_ b: [UInt8]) -> Bool {
        guard b.count == 4 else { return false }
        if b[0] == 0 || b[0] == 10 || b[0] == 127 || b[0] >= 224 { return false }
        if b[0] == 100, (64 ... 127).contains(b[1]) { return false }
        if b[0] == 169, b[1] == 254 { return false }
        if b[0] == 172, (16 ... 31).contains(b[1]) { return false }
        if b[0] == 192, b[1] == 168 { return false }
        if b[0] == 192, b[1] == 0, b[2] == 0 { return false }
        if b[0] == 198, b[1] == 18 || b[1] == 19 { return false }
        return true
    }

    /// An IPv4 address inside an IPv6 one (::ffff:a.b.c.d, 64:ff9b::a.b.c.d) is judged as that. Not ::, ::1 and the rest of
    /// ::/96, unique local (fc00::/7), link-local (fe80::/10) or multicast.
    static func publicV6(_ b: [UInt8]) -> Bool {
        guard b.count == 16 else { return false }
        if b[0 ..< 10].allSatisfy({ $0 == 0 }), b[10] == 0xFF, b[11] == 0xFF { return publicV4(Array(b[12...])) }
        if b[0 ..< 12].elementsEqual([0, 0x64, 0xFF, 0x9B, 0, 0, 0, 0, 0, 0, 0, 0]) { return publicV4(Array(b[12...])) }
        if b[0 ..< 12].allSatisfy({ $0 == 0 }) { return false }
        if b[0] & 0xFE == 0xFC || b[0] == 0xFF { return false }
        if b[0] == 0xFE, b[1] & 0xC0 == 0x80 { return false }
        return true
    }
}
