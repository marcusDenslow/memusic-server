import Foundation
import Hummingbird

/// `GET /invite#<code>`: the page an invite link opens. Messages only makes http(s) links tappable, not
/// `memusic://` ones, so the link sent is this page, and its button opens the app with the code. The code sits after
/// the `#`, which browsers never send to the server, so it stays out of proxy and server logs. No token needed: the
/// page holds nothing but this server's name and addresses.
enum InvitePage {
    static func response(config: ServerConfig) -> Response {
        var headers = HTTPFields()
        headers[.contentType] = "text/html; charset=utf-8"
        headers[.cacheControl] = "no-store"
        return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer(string: html(config))))
    }

    static func html(_ config: ServerConfig) -> String {
        // Anyone can load this page, and someone invited from outside can only use the public addresses anyway: the
        // LAN and Tailscale ones stay off it when there's an https one.
        let open = config.urls.filter { $0.hasPrefix("https://") }
        let urls = (try? JSONEncoder().encode(open.isEmpty ? config.urls : open)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let name = escape(config.name)
        return """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="referrer" content="no-referrer">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'">
        <title>Join \(name) on meMusic</title>
        <style>
          :root { color-scheme: light dark; --bg: #fff; --ink: #111; --muted: #6b6b70; --accent: #2948c7; --soft: #f1f1f3; }
          @media (prefers-color-scheme: dark) { :root { --bg: #000; --ink: #ededed; --muted: #8f8f94; --accent: #52a8ff; --soft: #1a1a1a; } }
          body { margin: 0; background: var(--bg); color: var(--ink); font: 17px/1.45 -apple-system, system-ui, sans-serif; }
          main { max-width: 420px; margin: 0 auto; padding: 72px 24px; }
          .caps { font-size: 12px; font-weight: 600; letter-spacing: .08em; text-transform: uppercase; color: var(--muted); }
          h1 { font-size: 30px; line-height: 1.15; letter-spacing: -.02em; margin: 8px 0 18px; }
          a.button { display: block; text-align: center; padding: 15px; border-radius: 999px; background: var(--accent);
                     color: #fff; font-weight: 600; text-decoration: none; margin: 28px 0 18px; }
          p { color: var(--muted); font-size: 15px; margin: 0 0 10px; }
          .bad { background: var(--soft); border-radius: 12px; padding: 14px; color: var(--ink); }
        </style>
        </head>
        <body>
        <main>
          <div class="caps">meMusic invite</div>
          <h1>Join \(name)</h1>
          <div id="ok" hidden>
            <a class="button" id="open" href="#">Open in meMusic</a>
            <p>meMusic opens and connects to \(name) by itself. Then tap the arrow next to the heart on Home to get music.</p>
            <p>This invite works once. Don't pass it on.</p>
          </div>
          <p class="bad" id="bad" hidden>This page opened without the whole invite. Go back to the message and tap the link itself, not its preview.</p>
          <p>Nothing happens when you tap the button? \(get(config)), then open this page again.</p>
          <p>This server is free software: <a href="\(escape(config.sourceURL))">get its source code</a>.</p>
        </main>
        <script>
          const urls = \(urls.replacingOccurrences(of: "<", with: "\\u003c"));
          // Again whenever the part after the # changes: a link tapped while this page is already open doesn't load it anew.
          function show() {
            const code = location.hash.slice(1);
            const ok = /^[a-z0-9]{16,64}$/.test(code) && urls.length > 0;
            if (ok) document.getElementById("open").href = "memusic://pair?" + urls.map(u => "url=" + encodeURIComponent(u)).join("&") + "&code=" + code;
            document.getElementById("ok").hidden = !ok;
            document.getElementById("bad").hidden = ok;
          }
          addEventListener("hashchange", show);
          show();
        </script>
        </body>
        </html>
        """
    }

    /// "Get Homespun" linking to the website (which has the App Store link) when the server knows it.
    static func get(_ config: ServerConfig) -> String {
        guard let site = config.siteURL else { return "Install Homespun from the App Store first" }
        return "<a href=\"\(escape(site))\">Get Homespun</a> first"
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}
