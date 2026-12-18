# meMusic Server

A self-hosted server for the meMusic iPhone app: search from the phone, let a machine at home get the music from your
sources, check it's really lossless, and deliver only what passed.

- **Sources are plugins.** Built in: **your music folder** (music you already have; found instantly, copied, never
  moved). Everything else is a plugin: a program of its own, in its own container, that the server talks to over
  HTTP. Results from every source come back together, with what you already own first. Writing a plugin is one Swift
  type and one line of `main` (see *Plugins*).
- **Ranks by quality:** format first (lossless > MP3 320 > V0 > the rest), then how soon you'd get it, then
  resolution. A "FLAC" too small for its length is marked *too small to be real* before anything is fetched.
- **Checks every download** before the phone sees it. Fakes (an MP3 converted to FLAC leaves a cliff in the spectrum),
  CD masters passed off as hi-res, and files the iPhone can't decode are caught here. A fake is deleted and the
  next-best copy of the same album is tried, up to three.
- **Delivers by itself.** The meMusic app picks up whatever passed and files it into your library. Then the server
  moves its copy into `data/music/library`.

Use it for music you have the rights to. What a plugin fetches, and from where, is your choice and your legal
responsibility as the server's owner. Downloading commercial music without permission is illegal in many countries
(Norway included), whatever route it takes.

## What you need

- A machine that's always on, with Docker and Docker Compose (a homelab box, a NAS, a Raspberry Pi 4 or better).
- Whatever the plugins you choose need (each plugin's README says).
- A way for the phone to reach the machine. At home the LAN works. Away from home, put both on
  [Tailscale](https://tailscale.com) (or Headscale), which is what this guide assumes.
- The meMusic app on your iPhone.

## Install

**1. Get this folder onto the server.** From a clone of the repository:

```bash
git clone https://github.com/marcusDenslow/memusic-server.git && cd memusic-server/Server
```

**2. Answer a few questions.** Which sources (your music folder, and any plugins it finds in `../Plugins` or
`PLUGIN_DIRS`) and what each needs, a name for the server, how people outside your network reach it (see *Invites*),
and the addresses the phone should use. The script suggests the Tailscale and LAN addresses it finds. Only the
containers your choices need are started: the script lists their compose files in `COMPOSE_FILE` in `.env`.

```bash
./setup.sh
```

The answers go into `.env` (readable only by you). Run it again any time to change them.

**3. Start it.** The first build compiles the server, which takes a few minutes. After that, starting is instant.

```bash
docker compose up -d --build
docker compose exec memusic memusic status
```

`status` lists each source with a ✓ once it's ready: your folder with how many albums it found, each plugin once it
answers and says it's ready (give it half a minute). A plugin that stays ✗ says why on the same line; its container's
log (`docker compose logs <name>`) says more.

**4. Pair your iPhone.**

```bash
docker compose exec memusic memusic pair
```

On the phone, tap your picture, then the gear for Settings, then **Pair with a server**. Enter the address and the
six-digit code. You can also send yourself the `memusic://pair?…` link it prints and open it on the phone, which
fills both in. A code works once, for ten minutes.

**5. Get music.** A ↓ button now sits next to the ♥ on Home, and searching your own library offers
*Get "…" from <server>*. Tap a result to request it. Requests show their progress under the search
(*Waiting in line · #3*, *Downloading 40% · 1.2 MB/s · ~3 min left*, *Checking*, *Coming to your iPhone*), and
the album turns up in your library on its own. Where a source can tell, each result shows roughly how long it'd take,
so you can trade quality against waiting yourself.

To watch it work, turn on Settings → Server → **Show what's happening**. Tapping a request then opens its page: the
six stages (ask, queue, get, check, cover, send), each file arriving, each track's spectrum drawn as it's checked
(a fake shows its cliff, marked in red), and the server's own log of what it did and why.

## Away from home

Install Tailscale on the server and the phone and sign both into the same tailnet. The server's `100.x.y.z` address
then works from anywhere, and it's what `setup.sh` puts first. The app tries each address it was given and uses
whichever answers. On the phone, Tailscale has to be connected while you're out.

Only port 8484 (meMusic) needs to be reachable. Plugins stay inside Docker; any port of their own is in their README.

## Sharing it with someone

Pair their phone for a user of their own:

```bash
memusic pair --user ola
```

Each user sees only their own requests, inbox and playlist imports. What they get is archived in
`data/music/users/<name>/`, not your library. Your library is still searched for them, though: an album you already
have is copied to them straight from disk, with no download.

Everyone shares the server's sources, and a source with a limit (searches per minute, say) shares it out. Here is
who goes first:

- **People before imports.** A search someone typed goes ahead of playlist imports, and imports never get the last
  few turns of a limited source, so a typed search never waits a whole window behind someone's 500-song playlist.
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

Everyone's downloads go through your sources' accounts and your internet connection, so what they download is your
legal responsibility too.

### Invites and reaching it from the internet

From your iPhone: Settings → Servers → your server → **Invite someone**, give their name, and send the link. Or on
the server:

```bash
memusic pair --user ola --days 7    # prints the link to send
```

Tapping the link pairs their phone by itself. Its code is long (about 120 bits) and works once, so it can safely last
days on a public address. A plain `memusic pair` makes the 6-digit, 10-minute kind for typing in. With
`MEMUSIC_SITE_URL` set (the meMusic website), the link goes through its join page, which opens meMusic straight away
or sends someone without it to the App Store; otherwise it's this server's own `/invite` page.

Someone not on your Tailscale needs a public https address. `./setup.sh` asks how, and sets everything up:

| Choice | What you need | What runs |
|---|---|---|
| Cloudflare Tunnel | a free Cloudflare account and a domain on it; no ports opened | `cloudflared` (tunnel.yml) |
| Your own domain | DNS pointing here, ports 80 and 443 forwarded | Caddy, which gets and renews the certificate (https.yml) |
| Tailscale Funnel | Tailscale (not Headscale) on this machine: `tailscale funnel --bg 8484` | nothing extra |
| Your own reverse proxy | below | nothing extra |

The public address goes first in `MEMUSIC_URLS` (the phone uses the first that answers), and invites carry only it.
Without a token the server answers only its name and version, the invite page and pairing (five wrong codes a minute
and everyone waits).

Your own nginx, inside the HTTPS `server` block of a host you already have:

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
memusic backups                       # phones' backups: whose, how big, from when
memusic verify *.flac                 # check files yourself, the same way downloads are checked
```

`memusic pair` also draws the pairing link as a QR code (on a terminal; `--no-qr` leaves it out). Scan it in the
app's pairing sheet, or with the iPhone's Camera app, which opens meMusic with everything filled in.

## Backups

Phones back themselves up here from Settings → Backup: their music, playlists, listening history and settings
(never sign-ins), once a day by themselves after the first. A file is stored once per user however many backups or
phones have it, named by its SHA-256 and checked against it as it arrives, so after the first backup a phone only
sends what's new. A new iPhone that pairs as the same user is offered the latest backup to restore.

They live in `data/music/backups/<user>/` and take about as much room as that user's music. `memusic backups` shows
what each user has; a phone can delete its backups from the app. Files no backup uses any more are removed a day
later.

## Notifications

The server can tell people when a request is ready or couldn't be found, through [ntfy](https://ntfy.sh) (a free,
open notification app; the server has no way to Apple's push service of its own). Each user turns it on in the app
(Settings → Notifications), which makes a private topic and hands it to the server. For the owner, `MEMUSIC_NTFY_URL`
in `.env` works too (`https://ntfy.sh/<a long random name>`, or a topic on your own ntfy). The songs of a playlist
import don't notify one by one.

## Where things are

| Path | What |
|---|---|
| `.env` | your settings, and each plugin's |
| `data/config/` | users (`users.json`), paired devices, requests (`jobs.json`), the server's own token |
| `data/music/incoming/` | plugins' downloads, while they arrive |
| `data/music/inbox/` | checked, waiting for the phone |
| `data/music/library/` | everything delivered to you, one folder per album, plus `Songs/` |
| `data/music/users/<name>/` | the same for each other user |
| `data/music/backups/<user>/` | phones' backups: `blobs/` (each file once) and `phones/` (one list per phone) |
| `data/<plugin>/`, `data/caddy/` | a plugin's own state; Caddy's certificates |

## Updating

```bash
git pull && ./setup.sh --keep && docker compose up -d --build
```

`./setup.sh --keep` asks nothing: it rewrites `.env` from your answers, adding whatever a new version needs. Coming
from 0.3, where a source was built into the server, it moves you onto that source's plugin with the same settings;
run it once before `docker compose up`, or the server starts without it.

The libraries are downloaded once and cached, so an update only recompiles: about 3½ minutes on a 4-core machine
(the very first build is about 7).

## The song check (recommended)

The spectrum check proves a file is really lossless; it can't tell that a folder called "Artist - Album" holds that
album. With an AcoustID key the server also listens: each track's first two minutes are fingerprinted (Chromaprint's
`fpcalc`, in the image) and looked up in [AcoustID](https://acoustid.org), the open database behind MusicBrainz Picard.
What it hears is held up against the file's tags:

- **the same song** (a remaster's or single's title counts): fine.
- **another song by the same artist**: a mislabelled track; noted, the copy stays.
- **someone else's song**: a single song is thrown out like a fake, and so is an album where two or more tracks, and a
  third of those AcoustID knows, are; the next copy is tried.
- **not known** to AcoustID (rare records), or AcoustID unreachable: never counts against anything.

The app's Show what's happening says what each track sounded like. To turn it on:

1. Sign in at [acoustid.org/login](https://acoustid.org/login) (a MusicBrainz or Google account; it's free).
2. Copy your API key from [acoustid.org/api-key](https://acoustid.org/api-key).
3. `./setup.sh`, paste it at "AcoustID API key", then `docker compose up -d`.
4. `docker compose exec memusic memusic status` shows `✓ Song check: on`.

From 1 January 2027 AcoustID wants that key with every lookup; without it the check stays off. AcoustID is free for
non-commercial use and asks for at most 3 lookups a second, which the server keeps to.

## Upgrades to lossless

The app's Settings → Library → Upgrade to lossless sends the albums the phone has only as MP3 or AAC
(`POST /v1/upgrades`). The server looks for each in turn, behind people searching, and requests the best lossless copy
whose title, artist and track count fit (at the quality picked: CD, hi-res or highest); it's checked like any other
request, and its delivery tells the phone which album it replaces, so the phone swaps the files in under the old songs.
`GET /v1/upgrades` says how each is getting on.

## Sources and plugins

| Source | What it does | Set up with |
|---|---|---|
| Your music folder (built in) | Searches the tags of music you already have; fetching copies it (hard-links when it can), the originals are never moved; nothing is archived twice | `setup.sh` → 1 (`LIBRARY_DIR`, mounted read-only) |
| Lidarr (`Plugins/lidarr`) | The albums your Lidarr has, at once; any other it adds, searches for with your indexers, follows through its queue and hands over once imported | `setup.sh` → Lidarr: its address, API key and music folder |
| Soulseek (`Plugins/soulseek`) | Searches and fetches through slskd | `setup.sh` → Soulseek |
| A plugin | Whatever it does: the server only knows the plugin protocol | `setup.sh` lists the plugins it finds |

Everything after the files arrive is the same for every source: the check, retrying another copy (from any source)
when one fails or is fake, the cover, the inbox, delivery.

### Plugins

A plugin is a folder with a `compose.yml` (its containers, plus `MEMUSIC_PLUGIN_<ID>: http://<container>:8485` on the
`memusic` service), a one-line `plugin.txt`, and optionally a `setup.sh` that asks for its settings (it gets `ask`,
`get` and `put` from the server's setup). `setup.sh` finds them in `../Plugins/*` and in the folders listed in
`PLUGIN_DIRS`. A plugin running anywhere else can be named directly: `MEMUSIC_PLUGINS='bandcamp=http://host:8485'`.

The program inside is a `Source` (`Sources/MemusicPluginKit/Source.swift`) served by `PluginHost`:

```swift
public protocol Source: Sendable {
    var id: String { get }                 // stable, stored with every request: "bandcamp"
    var name: String { get }               // "Bandcamp"
    var archivesDeliveries: Bool { get }   // false if the files already live in the user's library
    func status() async -> SourceStatus
    func search(_ query: String) -> AsyncThrowingStream<SourceResults, Error>   // ranked lists as they arrive
    func alternatives(to offer: Offer) async -> [Offer]                       // other copies, for retries
    func fetch(_ offer: Offer, into directory: URL,
               report: @escaping @Sendable (FetchEvent) async -> Void) async throws
    func cancel(_ offer: Offer) async
}

// main.swift
try await PluginHost.run(MySource(), port: 8485, key: ProcessInfo.processInfo.environment["MEMUSIC_PLUGIN_KEY"])
```

Depend on this package's `MemusicPluginKit` product only, never the server. An `Offer` is a `Candidate` (what the
phone sees) plus a private payload only your plugin reads. `fetch` writes into a folder under the server's music
folder, so mount `./data/music` at `/music` in the plugin's container, as the server does. The wire protocol (long
polls, events, cancelling) is in `PluginAPI.swift`; `RemoteSource` is the server's side of it. `MEMUSIC_PLUGIN_KEY`
(made by `setup.sh`) is sent with every call. `Plugins/lidarr` is a small, complete example (its README, and a stand-in
Lidarr in `Tests/e2e` to test against). Natural ones to write: Navidrome/Subsonic (`search3` + `download`), a Bandcamp
collection.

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
| GET | `/v1/info` | name and version; with a token, each source's state, features, and whether you're the owner |
| POST | `/v1/pair` | `{ code, device }` → `{ token, name }` |
| POST | `/v1/invites` | the owner only: `{ user, days }` → the invite (`invite` is the link to send) |
| POST | `/v1/searches` | `{ query }` → results so far, with an `id` |
| GET | `/v1/searches/{id}` | the whole ranked list so far; `done` once nobody else is answering |
| POST | `/v1/jobs` | `{ candidate, playlist? }` → the job |
| GET | `/v1/jobs` | every request and its state |
| GET | `/v1/jobs/{id}` | one request with its steps, files and per-track checks (spectrum curves included) |
| DELETE | `/v1/jobs/{id}` | cancel, and delete what it downloaded |
| GET | `/v1/inbox` | checked items, with their files |
| GET | `/v1/files/{id}` | one file; supports `Range`, so a download can resume |
| POST | `/v1/inbox/{id}/delivered` | the phone has it; the server archives it |
| GET | `/v1/backups` | the caller's backups, newest first |
| POST | `/v1/backups/missing` | `{ hashes }` → the ones the server doesn't have yet |
| PUT | `/v1/backups/blobs/{sha256}` | one file, as the body; kept only if it hashes to its name |
| GET | `/v1/backups/blobs/{sha256}` | one file back; supports `Range` |
| PUT | `/v1/backups/{id}` | a phone's manifest (`{ device, made, files: [{ path, hash, size }] }`); 409 while files are missing |
| GET | `/v1/backups/{id}` | that manifest |
| DELETE | `/v1/backups/{id}` | delete a backup |
| GET / PUT | `/v1/me/notify` | `{ ntfy }`: the caller's ntfy topic, or null |
| POST | `/v1/me/notify/test` | send a test notification there |
