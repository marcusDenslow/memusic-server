# meMusic Server

A self-hosted server for the meMusic iPhone app: search from the phone, let a machine at home get the music from your
sources, check it's really lossless, and deliver only what passed.

- **Sources are plugins.** Built in: **your music folder** (music you already have; found instantly, copied, never
  moved). Optional: **Soulseek**, through [slskd](https://github.com/slskd/slskd) running next to it. Results from
  every source come back together, with what you already own first. Writing another source is one Swift type (see
  *Writing a source*).
- **Ranks by quality:** format first (lossless > MP3 320 > V0 > the rest), then how soon you'd get it, then
  resolution. A "FLAC" too small for its length is marked *too small to be real* before anything is fetched.
- **Checks every download** before the phone sees it. Fakes (an MP3 converted to FLAC leaves a cliff in the spectrum),
  CD masters passed off as hi-res, and files the iPhone can't decode are caught here. A fake is deleted and the
  next-best copy of the same album is tried, up to three.
- **Delivers by itself.** The meMusic app picks up whatever passed and files it into your library. Then the server
  moves its copy into `data/music/library`.

Use it for music you have the rights to. The Soulseek source connects to a peer-to-peer file-sharing network: what you
download, and whether you share anything back, is your choice and your legal responsibility. Downloading commercial
music without permission is illegal in many countries (Norway included), whatever route it takes.

## What you need

- A machine that's always on, with Docker and Docker Compose (a homelab box, a NAS, a Raspberry Pi 4 or better).
- For the Soulseek source, a Soulseek account. There's no sign-up: the name and password you first log in with become
  your account.
- A way for the phone to reach the machine. At home the LAN works. Away from home, put both on
  [Tailscale](https://tailscale.com) (or Headscale), which is what this guide assumes.
- The meMusic app on your iPhone.

## Install

**1. Get this folder onto the server.** From a clone of the repository:

```bash
git clone https://github.com/marcusDenslow/memusic-server.git && cd memusic-server/Server
```

**2. Answer a few questions.** Which sources (your music folder, Soulseek, or both) and what each needs (the folder's
path; a Soulseek name and password), a name for the server, and the addresses the phone should use. The script
suggests the Tailscale and LAN addresses it finds. Only the containers your sources need are started (slskd only
with Soulseek).

```bash
./setup.sh
```

The answers go into `.env` (readable only by you). Run it again any time to change them.

**3. Start it.** The first build compiles the server, which takes a few minutes. After that, starting is instant.

```bash
docker compose up -d --build
docker compose exec memusic memusic status
```

`status` lists each source with a ✓ once it's ready: your folder with how many albums it found, Soulseek once it's
logged in (give it half a minute). If Soulseek stays ✗, check `docker compose logs slskd`: `INVALIDPASS` means
someone else already has that name.

**4. Pair your iPhone.**

```bash
docker compose exec memusic memusic pair
```

On the phone, tap your picture, then the gear for Settings, then **Pair with a server**. Enter the address and the
six-digit code. You can also send yourself the `memusic://pair?…` link it prints and open it on the phone, which
fills both in. A code works once, for ten minutes.

**5. Get music.** A ↓ button now sits next to the ♥ on Home, and searching your own library offers
*Get "…" from <server>*. Tap a result to request it. Requests show their progress under the search
(*In the sharer's queue · #3*, *Downloading 40% · 1.2 MB/s · ~3 min left*, *Checking*, *Coming to your iPhone*), and
the album turns up in your library on its own. Each result shows the sharer's speed and roughly how long it'd take,
so you can trade quality against waiting yourself.

To watch it work, turn on Settings → Server → **Show what's happening**. Tapping a request then opens its page: the
six stages (ask, queue, get, check, cover, send), each file arriving, each track's spectrum drawn as it's checked
(a fake shows its cliff, marked in red), and the server's own log of what it did and why.

## Away from home

Install Tailscale on the server and the phone and sign both into the same tailnet. The server's `100.x.y.z` address
then works from anywhere, and it's what `setup.sh` puts first. The app tries each address it was given and uses
whichever answers. On the phone, Tailscale has to be connected while you're out.

Only port 8484 (meMusic) needs to be reachable. slskd's own web UI and API stay inside Docker. Port 50300 is
Soulseek's incoming port: it's optional, but forwarding it on your router lets more people send to you.

## Sharing it with someone

Pair their phone for a user of their own:

```bash
memusic pair --user ola
```

Each user sees only their own requests, inbox and playlist imports. What they get is archived in
`data/music/users/<name>/`, not your library. Your library is still searched for them, though: an album you already
have is copied to them straight from disk, with no download.

Everyone shares the server's Soulseek account and its limit of 30 searches per 220 seconds. Here is who goes first:

- **People before imports.** A search someone typed goes ahead of playlist imports, and imports may use only 24 of
  the 30, so a typed search never waits a whole window behind someone's 500-song playlist.
- **Then priority.** Higher goes first. You (the owner) start at 10, and new users at 0. Users with the same
  priority take turns.
- **Downloads:** 2 at a time, plus one more that only the top-priority user's own requests can use. So when you try
  something, it starts at once even if someone else's downloads are running.

```bash
memusic users                     # everyone: priority, searches, requests, delivered, fakes caught
memusic users ola --priority 5    # move someone up or down
memusic devices --unpair iPhone --user ola
```

`memusic status` shows how much of the search limit is in use and how many searches are waiting.

Everyone's downloads go through your Soulseek account and your internet connection, so what they download is your
legal responsibility too.

### Invites and reaching it from the internet

For someone who isn't on your Tailscale, put the server behind your HTTPS reverse proxy and send an invite link:

```bash
memusic pair --user ola --days 7    # prints memusic://pair?url=…&code=<24 characters>
```

Tapping the link pairs the phone by itself. Its code is long (about 120 bits) and works once, so it can safely last
days on a public address. A plain `memusic pair` makes the 6-digit, 10-minute kind for typing in. Put the public
address first in `MEMUSIC_URLS` (for example `https://example.duckdns.org/memusic`), since the phone uses the first
address that answers.

nginx, inside the HTTPS `server` block of a host you already have:

```nginx
# in http context (e.g. conf.d/memusic-zones.conf):
#   limit_req_zone $binary_remote_addr zone=memusic_pair:1m rate=10r/m;
location /memusic/v1/admin/ { return 404; }       # admin calls are for the server's own command line
location = /memusic/v1/pair {
    limit_req zone=memusic_pair burst=5 nodelay;
    limit_req_status 429;
    proxy_pass http://127.0.0.1:8484/v1/pair;
    proxy_set_header X-Real-IP $remote_addr;      # shown in the log next to wrong codes
}
location /memusic/ {
    proxy_pass http://127.0.0.1:8484/;
    proxy_buffering off;                          # stream FLACs instead of spooling them to disk
    client_max_body_size 2m;
    proxy_set_header X-Real-IP $remote_addr;
}
```

What this exposes: without a token, only the server's name and version and the pairing call (rate-limited, and
wrong codes are logged with the address). Everything else needs a token, and a token only reaches its own user's
requests. Remove someone with `memusic devices --unpair "<name>" --user <user>`, which takes effect at once.

## The command line

Everything the app does, from a terminal on the server:

```bash
alias memusic='docker compose -f /path/to/memusic/Server/compose.yml exec memusic memusic'

memusic search heaven or las vegas    # ranked results; they re-rank as people answer
memusic get 1 --wait                  # request result 1 and follow it until it's ready
memusic jobs                          # every request and where it's at
memusic jobs <job>                    # one request's whole story, step by step
memusic inbox                         # checked and waiting for the phone
memusic cancel <job>                  # stop one and delete what it downloaded
memusic devices                       # paired phones (--unpair "<name>" [--user <name>])
memusic users                         # who uses the server, their priority and usage
memusic verify *.flac                 # check files yourself, the same way downloads are checked
```

## Where things are

| Path | What |
|---|---|
| `.env` | your settings and Soulseek login |
| `data/config/` | users (`users.json`), paired devices, requests (`jobs.json`), the server's own token |
| `data/music/incoming/` | slskd's downloads, while they arrive |
| `data/music/inbox/` | checked, waiting for the phone |
| `data/music/library/` | everything delivered to you, one folder per album, plus `Songs/` |
| `data/music/users/<name>/` | the same for each other user |
| `data/slskd/` | slskd's own state and logs |

## Updating

```bash
git pull && docker compose up -d --build
```

The libraries are downloaded once and cached, so an update only recompiles: about 3½ minutes on a 4-core machine
(the very first build is about 7).

## Sources

| Source | What it does | Set up with |
|---|---|---|
| Your music folder | Searches the tags of music you already have; fetching copies it (hard-links when it can), the originals are never moved; nothing is archived twice | `setup.sh` → 1 (`LIBRARY_DIR`, mounted read-only) |
| Soulseek | Searches the Soulseek network through slskd, asks the best-ranked sharer for the whole folder, falls back to other copies | `setup.sh` → 2 (starts the `slskd` container) |

Everything after the files arrive is the same for every source: the check, retrying another copy (from any source)
when one fails or is fake, the cover, the inbox, delivery.

### Writing a source

A source is a type conforming to `Source` (`Sources/MemusicServer/Source.swift`):

```swift
public protocol Source: Sendable {
    var id: String { get }                 // stable, stored with every request: "navidrome"
    var name: String { get }               // "Navidrome"
    var archivesDeliveries: Bool { get }   // false if the files already live in the user's library
    func status() async -> SourceStatus
    func search(_ query: String) -> AsyncThrowingStream<SourceResults, Error>   // ranked lists as they arrive
    func alternatives(to offer: Offer) async -> [Offer]                       // other copies, for retries
    func fetch(_ offer: Offer, into directory: URL,
               report: @escaping @Sendable (FetchEvent) async -> Void) async throws
    func cancel(_ offer: Offer) async
}
```

An `Offer` is a `Candidate` (what the phone sees) plus a private payload only your source reads (an id, a URL, a peer).
Put it in its own module like `Sources/MemusicSoulseek`, and add one line to `memusic`'s `Serve.sources(_:)` that
creates it when its settings are present. Natural next ones: Navidrome/Subsonic (`search3` + `download`), Lidarr
(request an album, watch its import folder), a Bandcamp collection.

## App Review / demo servers

`MEMUSIC_REVIEW_CODE='123456'` in `.env` makes that pairing code work any number of times, never expiring, for a demo
server someone else has to pair with (App Review). Leave it empty otherwise.

## How the check works

Each track is decoded (the first two minutes) and its averaged spectrum examined. MP3 encoders throw away everything
above a cutoff (about 16 kHz at 128k, about 20 kHz at 320k), and converting to FLAC can't bring it back. So a fake
shows a cliff: 30 dB or more lost within 500 Hz, then a flat floor. Real recordings roll off gradually, even quiet
1970s analog ones. A 96 kHz file with nothing above 25 kHz is a CD master resampled up, which is flagged but kept.
A FLAC whose blocks are shorter than 192 samples (ffmpeg's default when it converts from MP3) can't be decoded by the
iPhone, so it's rejected too.

## API

JSON over HTTP on port 8484. Every route needs `Authorization: Bearer <token>`, except `GET /v1/info` and
`POST /v1/pair`.

| Method | Path | |
|---|---|---|
| GET | `/v1/info` | name, version, whether Soulseek is logged in |
| POST | `/v1/pair` | `{ code, device }` → `{ token, name }` |
| POST | `/v1/searches` | `{ query }` → results so far, with an `id` |
| GET | `/v1/searches/{id}` | the whole ranked list so far; `done` once nobody else is answering |
| POST | `/v1/jobs` | `{ candidate, playlist? }` → the job |
| GET | `/v1/jobs` | every request and its state |
| GET | `/v1/jobs/{id}` | one request with its steps, files and per-track checks (spectrum curves included) |
| DELETE | `/v1/jobs/{id}` | cancel, and delete what it downloaded |
| GET | `/v1/inbox` | checked items, with their files |
| GET | `/v1/files/{id}` | one file; supports `Range`, so a download can resume |
| POST | `/v1/inbox/{id}/delivered` | the phone has it; the server archives it |
