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
  next-best copy of the same album is tried, up to six.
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
- Homespun (the app, formerly meMusic) on your iPhone.

New to Docker, or want it slower? The same steps with everything explained: [memusic.pages.dev/setup](https://memusic.pages.dev/setup).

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

On the phone: your picture, the gear for Settings, then **Servers → Add a server → meMusic Server**. Scan the QR code the
command drew, or type the address and the six-digit code. You can also send yourself the `memusic://pair?…` link it prints and open it on the phone, which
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

Each user sees only their own requests, inbox and playlist imports, unless they choose to share more (see *Friends*).
What they get is archived in `data/music/users/<name>/`, not your library. Your library is still searched for them, though. In Homespun from
the App Store they can play an album you already have, but not download it, unless you allow that (see *Who may download what* below). Other
clients that don't ask for this rule get a copy straight from disk.

Everyone shares the server's sources, and a source with a limit (searches per minute, say) shares it out. Here is
who goes first:

- **People before imports.** A search someone typed goes ahead of playlist imports, and imports never get the last
  few turns of a limited source, so a typed search never waits a whole window behind someone's 500-song playlist.
- **Then priority.** Higher goes first. You (the owner) start at 10, and new users at 0. Users with the same
  priority take turns.
- **Downloads:** 8 at a time, plus one more that only the top-priority user's own requests can use. So when you try
  something, it starts at once even if someone else's downloads are running. A download that's only waiting for its
  source to start, or that crawls (under 75 KB/s), doesn't count, so it doesn't hold up the others. If there's another
  copy of it, that one is tried after two and a half minutes without a byte, or a minute and a half of crawling.

```bash
memusic users                     # everyone: priority, searches, requests, delivered, fakes caught
memusic users ola --priority 5    # move someone up or down
memusic users ola --remove        # take them off: phones unpaired, their name stays taken
memusic devices --unpair iPhone --user ola
```

`memusic status` shows how much of the search limit is in use and how many searches are waiting.

Everyone's downloads go through your sources' accounts and your internet connection, so what they download is your
legal responsibility too.

### Friends

People on the server can let each other see what they're playing. It's off for everyone, you included, until they turn
it on for themselves in the app, and it goes both ways: only people who are in see anyone. Each picks what to share:

- **What they play:** what's on now, and their last ten plays.
- **Their music:** what the server got for them joins everyone's catalogue to play, and albums say who brought them
  ("brought here by Anna"). Only the person whose music it is can delete it, not even you from your iPhone. Your
  library is in everyone's catalogue already, so for you it's only the name. What someone played from search and didn't
  keep is never shared.
- **Their requests:** what's on its way or couldn't be found, for the others to +1. You see how many want each one,
  under everyone's requests. Where a copy comes from is never shown, and playlist imports aren't shared.

Everyone who's in can also pick one album they want the others to hear, with a line on why. In a private session nothing
is told, and a song heard offline during one isn't told afterwards either. Two people hidden from each other see nothing
of one another. Switching something off deletes what the server kept for it, and removing someone from the server
deletes all of it, except what they had already sent: that stays with whoever got it. It's kept in `data/config/`, with
the notes and voices people send each other. As the server's owner you can open all of that, so tell your friends.

They can also send each other songs, albums, playlists and mixtapes, share playlists, and listen together. Whoever is
sent a song can play it: one the server has is linked for them and takes no extra space, and one it hasn't got is sent by
the sender's phone. Those are in `data/music/lent/`, up to 50 GB for each person, and go 30 days after they were last
played. Phones can't send any while the disk has less than 5 GB free.

### Joining from your Wi-Fi

With `MEMUSIC_JOIN` on (`./setup.sh` asks), a new phone on your Wi-Fi finds the server in meMusic (Add a server),
and its owner types a name and asks to join:

- `ask`: you let each one in. On your iPhone it pops up (meMusic open, or playing in the background: a notification
  with Let in on it; closed: ntfy, if you have it on), and Settings → Servers → **Manage** lists who's asking. On the
  server: `memusic joins approve <name>` (`memusic joins` lists who's waiting, `deny` turns one away). A request
  lapses after 15 minutes.
- `open`: they're in at once. Only for a server nothing from the internet reaches (`MEMUSIC_PUBLIC=1`, "only my Wi-Fi
  and Tailscale" in setup.sh); anywhere else the server says so when it starts and asks you instead.

Each joiner is a new user, never a phone added to someone who's already there (a name that's taken gets "pick
another"), at priority `MEMUSIC_JOIN_PRIORITY` (-1: behind you at 10 and invited people at 0), with no more say than
anyone invited. Only a caller with a private address (10/8, 172.16/12, 192.168/16, 169.254/16, fc00::/7, loopback)
may ask; Tailscale addresses don't count, and nor does anything that came through a proxy (`X-Forwarded-For`,
`X-Real-IP`, `Forwarded` or `Cf-Connecting-Ip`), which is how the Cloudflare tunnel, Caddy and the nginx config below
are kept out. At most five requests a minute, and five waiting at once.

Manage (Settings → Servers, your phone as the owner) also switches joining off, ask or open: that's kept on the
server (`data/config/join.json`) over `MEMUSIC_JOIN` until you change it again.

### Who may download what

Everyone on the server can play everything on it. What they may copy to their phone is what they got there themselves: the
server marks each album with whether it's the asker's to keep. Your own folders are yours, and each person has theirs.

An app that keeps to this says so with every request (`Memusic-Keep: own`). It then gets a 403 for a download out of your own
music, and requests, playlist imports and upgrades are never made from somebody else's copy: they find that person one of
their own. Other clients see the marks and go on as before.

If your music may be shared, let everyone download everything: Manage on your phone, or `MEMUSIC_DOWNLOADS=everyone` in `.env`
(the phone's choice, kept in `data/config/downloads.json`, wins).

### The server from your phone

Settings → Servers → **Manage** (the owner's phones only): everyone on the server with their priority, phones and
what they've asked for (change a priority, unpair a phone, remove someone), joining, what's downloading for everyone
(stop it), and each source's state. Removing someone unpairs their phones and takes them off the list; what they got
stays filed under their name, which is why nobody joining can take it. Inviting the name again brings them back.

The pencil on someone's page changes the name everyone sees, yours included ("owner" until you do). It's only what's
shown: folders and commands (`memusic pair --user …`) keep the name they were invited with.

### How long music stays

Music the server files stays until someone deletes it. To have it tidy up after itself, set a limit on the server page
(Settings → Servers → Manage → Delete music after) or with `memusic retention 90`, in days. It covers what the server
filed itself, the library and each person's own folder, and never your own music folders (`MEMUSIC_LIBRARY_PATHS`).
An album goes once its newest file is older than the limit, loose songs one by one, and songs a playlist on the server
still uses stay. Before anything goes straight away, both say what and ask. Deleted music sits in the server's trash
for a week. `memusic retention forever` switches it off again.

### Invites and reaching it from the internet

From your iPhone: Settings → Servers → your server → **Invite someone**, give their name, and send the link. Or on
the server:

```bash
memusic pair --user ola --days 7    # prints the link to send
```

Tapping the link pairs their phone by itself. Its code is long (about 120 bits) and works once, so it can safely last
days on a public address. Tapping it again says the code is wrong, also for whoever is already in: they only have to
open meMusic. A plain `memusic pair` makes the 6-digit, 10-minute kind for typing in. With
`MEMUSIC_SITE_URL` set (the meMusic website), the link goes through its join page, which opens meMusic straight away
or sends someone without it to the App Store; otherwise it's this server's own `/invite` page.

Someone not on your Tailscale needs a public https address. `./setup.sh` asks how, and sets everything up.
Each way step by step: [memusic.pages.dev/setup](https://memusic.pages.dev/setup#outside). Tailscale Funnel is the easiest.

| Choice | What you need | What runs |
|---|---|---|
| Cloudflare Tunnel | a free Cloudflare account and a domain on it; no ports opened | `cloudflared` (tunnel.yml) |
| Your own domain | DNS pointing here, ports 80 and 443 forwarded | Caddy, which gets and renews the certificate (https.yml) |
| Tailscale Funnel | Tailscale (not Headscale) on this machine: `sudo tailscale funnel --bg 8484` (on a Mac without `sudo`) | nothing extra |
| Your own reverse proxy | below | nothing extra |

Cloudflare's free plan is made for websites: its [terms](https://www.cloudflare.com/service-specific-terms-application-services/)
let it limit an address that sends a lot of audio.

Don't use a temporary Cloudflare address (`cloudflared tunnel --url …`, ending in `trycloudflare.com`) for more than
trying it out: it changes whenever that tunnel restarts, and can stop by itself. Invites you've sent and phones that
paired through it then can't reach the server any more. If it has changed, put the new address first in `MEMUSIC_URLS`
in `.env`, run `docker compose up -d`, and send new invites.

The public address goes first in `MEMUSIC_URLS` (the phone uses the first that answers), and invites carry only it.
Without a token the server answers only its name, version and where its code is, the invite page and pairing (five wrong codes a minute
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

### Bringing playlists over

Nothing to set up on the server. In the app, Get Music → **Bring a playlist** takes a CSV file with a song and an artist on each
line, whatever made it (the first line names the columns, like Title, Artist and Album), or a .zip with several. The app only reads
the names; the server looks for the songs in its sources, and lists the ones it can't find.

## The command line

Everything the app does, from a terminal on the server:

```bash
alias memusic='docker compose -f /path/to/memusic/Server/compose.yml exec memusic memusic'

memusic search goldberg variations    # ranked results; they re-rank as people answer
memusic get 1 --wait                  # request result 1 and follow it until it's ready
memusic jobs                          # every request and where it's at
memusic jobs <job>                    # one request's whole story, step by step
memusic inbox                         # checked and waiting for the phone
memusic cancel <job>                  # stop one and delete what it downloaded
memusic devices                       # paired phones (--unpair "<name>" [--user <name>])
memusic users                         # who uses the server, their priority and usage
memusic joins                         # who's asking to join from the Wi-Fi (approve NAME / deny NAME)
memusic retention 90                  # delete music 90 days after it comes (forever: keep it, the default)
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

### How much space people get

Your server makes room by itself:

- **A friend's music leaves a week after it's on their phone**, and sits in the trash for another week. What hasn't reached their
  phone is never touched, and neither is your own music, a song on a playlist of someone whose music stays, or one that was sent to
  a friend who hasn't heard it. With the disk nearly full, music that's leaving anyway goes sooner, and for good.
- **Unless you let friends keep music here**: Settings → Servers → Manage. Each of them then decides for themselves (Keep my
  downloads on the server, off to begin with). When you don't, they can ask you, once a week at most, and you can let just that person.
- **An amount for each person who keeps music**, if you want one: Each person can keep, right below it. Someone's own page gives them an
  amount of their own. You never have one. When it's full, what they have stays and what doesn't fit waits.
- **A long playlist waits for its phone**: with 10 GB of someone's import on its way or waiting for their phone (`MEMUSIC_AHEAD_GB`; 0 is
  never), the rest comes as their phone takes it. Songs they ask for one by one never wait for that.
- **Some room is always kept free**: 10 GB (`MEMUSIC_SPARE_GB`), or a tenth of a small disk. With only that left, new
  downloads wait for everyone, you included, until there's room. You get a notification.

A server from before this keeps everything until you've chosen in the app. Someone with an older app keeps theirs until they've updated,
since that app can't tell them. This isn't a backup: a phone's own backups are (above), and those stay.

Whoever runs out can ask you for more, and say why. You see the most it could come to (as if every song were 24-bit, 192 kHz)
and what's likely. **Allow just this** lets through what they were waiting for, and their amount grows by what that turns out to
be. **Configure** gives them an amount you pick. After a **Deny** they can ask again a day later. Deleted music stops counting at
once, but sits in the trash for a week before the disk gets its room back.

## Notifications

The server can tell people when a request is ready or couldn't be found, through [ntfy](https://ntfy.sh) (a free,
open notification app; the server has no way to Apple's push service of its own). Each user turns it on in the app
(Settings → Notifications), which makes a private topic and hands it to the server. For the owner, `MEMUSIC_NTFY_URL`
in `.env` works too (`https://ntfy.sh/<a long random name>`, or a topic on your own ntfy). The songs of a playlist
import don't notify one by one.

## When something doesn't work

| What you see | What to do |
|---|---|
| The phone can't reach the server | Open `http://<address>:8484/v1/info` in Safari on the phone. A line of text with the server's name: the address is right, so pair again. Nothing: wrong address, another network (or Tailscale is off on the phone), or a firewall on the server that doesn't let 8484 in |
| "Wrong code" | Codes work once, for ten minutes: run `memusic pair` again. After five wrong ones in a minute, wait a minute |
| `status` shows ✗ at your music folder | `LIBRARY_DIR` in `.env` has to be a full path on the server that Docker may read. Run `./setup.sh` again. On a Mac, allow the folder in Docker's own settings |
| `status` finds 0 albums | The files need tags, and to be music the iPhone can play |
| The first build stops, or says `Killed` | Out of memory: close other things or add swap, then run the same command again |
| `port is already allocated` | Something else uses 8484: stop it, or change the first 8484 in `compose.yml` and in `MEMUSIC_URLS` |
| Everything's on, nothing's found | Only a music folder is built in: a search finds what's in it |
| Something else | `docker compose logs --tail 100 memusic` says what the server did last. Leave out addresses and codes when you post it in an [issue](https://github.com/marcusDenslow/memusic-server/issues) |

## Where things are

| Path | What |
|---|---|
| `.env` | your settings, and each plugin's |
| `data/config/` | users (`users.json`), paired devices, requests (`jobs.json`), what people share (`social.json`), who brought which album (`brought.json`), the server's own token |
| `data/music/incoming/` | plugins' downloads, while they arrive |
| `data/music/inbox/` | checked, waiting for the phone |
| `data/music/library/` | everything delivered to you, one folder per album, plus `Songs/` |
| `data/music/users/<name>/` | the same for each other user |
| `data/music/lent/<name>/` | what friends have sent them, for as long as they play it |
| `data/music/backups/<user>/` | phones' backups: `blobs/` (each file once) and `phones/` (one list per phone) |
| `data/<plugin>/`, `data/caddy/` | a plugin's own state; Caddy's certificates |

## Updating

```bash
cp -a data/config "data/config.$(date +%F)"
git pull && ./setup.sh --keep && docker compose up -d --build
```

`./setup.sh --keep` asks nothing: it rewrites `.env` from your answers, adding whatever a new version needs. Coming
from 0.3, where a source was built into the server, it moves you onto that source's plugin with the same settings;
run it once before `docker compose up`, or the server starts without it. Coming from 0.5, nothing has to be set:
joining from the Wi-Fi is new and stays off until you run `./setup.sh` and switch it on.

The libraries are downloaded once and cached, so an update only recompiles: about 3½ minutes on a 4-core machine
(the very first build is about 7).

`data/config` is everything but the music, and phones' backups don't cover it: keep a copy. To go back to the version
before, `docker compose down`, check out that version, put the copy back as `data/config` and run
`docker compose up -d --build`.

### If you change the server

It's AGPL-3.0: whoever uses a server you've changed has to be able to get your version of its code. Put that somewhere
they can reach (a public fork will do) and set `MEMUSIC_SOURCE_URL='https://…'` in `.env`. The app links to it in
Settings → Servers, and so does the invite page. Unchanged, it links to this repository by itself.

## The song check (optional)

The spectrum check proves a file is really lossless; it can't tell that a folder called "Artist - Album" holds that
album. With two AcoustID keys of yours the server also listens: each track's first two minutes are fingerprinted (Chromaprint's
`fpcalc`, in the image) and looked up in [AcoustID](https://acoustid.org), the open database behind MusicBrainz Picard.
What it hears is held up against the file's tags:

- **the same song** (a remaster's or single's title counts): fine.
- **another song by the same artist**: a mislabelled track; noted, the copy stays.
- **someone else's song**: a single song is thrown out like a fake, and so is an album where two or more tracks, and a
  third of those AcoustID knows, are; the next copy is tried. What comes from your own library folder is only noted: it's
  what you put there.
- **not known** to AcoustID (rare records), or AcoustID unreachable: never counts against anything.

The app's Show what's happening says what each track sounded like. To turn it on:

```bash
./setup.sh --song-check
docker compose up -d
docker compose exec memusic memusic status      # ✓ Song check: on
```

It asks for the two keys, says where to get them, tries them, and leaves your other settings alone:

1. An application key: sign in at [acoustid.org/login](https://acoustid.org/login) (a MusicBrainz or Google account), then
   [acoustid.org/new-application](https://acoustid.org/new-application). Any name will do.
2. Your own key: [acoustid.org/api-key](https://acoustid.org/api-key).

No keys come with the server: AcoustID is free for non-commercial use, and whether yours is, only you can say. It asks for
at most 3 lookups a second, which the server keeps to. Had only the second key, from before? The check is off until the first
one is there too.

## Lower quality, for who wants it

Normally it's lossless or nothing. A request or a playlist import can say that lower quality is fine when nothing else is
found (`"lower": true`; in the app it's a switch, off to begin with). Then, once every lossless copy has failed:

1. a real MP3 or AAC at 256 kbps or better, from the search that was already done. One that was itself made from something
   poorer is thrown out;
2. else the best of the fakes that came by, if it was made from something like that.

Never another song, a file that won't play, or anything poorer. A fake gets a comment in its own file,
`LOSSY_SOURCE=MP3 320`, so the app shows what it is wherever the file ends up, and doesn't count it as lossless.

## Upgrades to lossless

The app's Settings → Library → Upgrade to lossless sends the albums, and the songs by themselves, that the phone has only
in lower quality (`POST /v1/upgrades`). The server looks for each in turn, behind people searching, and requests the best lossless copy
whose title, artist and track count fit (at the quality picked: CD, hi-res or highest); it's checked like any other
request, and its delivery tells the phone which album it replaces, so the phone swaps the files in under the old songs.
`GET /v1/upgrades` says how each is getting on.

## Sources and plugins

| Source | What it does | Set up with |
|---|---|---|
| Your music folder (built in) | Searches the tags of music you already have; fetching copies it (hard-links when it can), the originals are never moved; nothing is archived twice | `setup.sh` → 1 (`LIBRARY_DIR`, mounted read-only) |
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
    var archivesDeliveries: Bool { get }   // false if the files already live in the owner's library: others can then play them, not keep them,
                                           // but for results with `keep = true` (not there yet, and fetched for whoever asks)
    func status() async -> SourceStatus
    func search(_ query: String) -> AsyncThrowingStream<SourceResults, Error>   // ranked lists as they arrive
    func alternatives(to offer: Offer) async -> [Offer]                       // other copies, for retries
    func lower(than offer: Offer) async -> [Offer]                            // good MP3s and AACs of it (optional)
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
(made by `setup.sh`) is sent with every call. No plugins come with this repository. Natural ones to write: Navidrome/Subsonic (`search3` + `download`), a Bandcamp
collection.

## App Review / demo servers

`MEMUSIC_REVIEW_CODE='123456'` in `.env` makes that pairing code work any number of times, never expiring, for a demo
server someone else has to pair with (App Review). Leave it empty otherwise.

## How the check works

Each track is decoded (the first two minutes) and its averaged spectrum examined. MP3 encoders throw away everything
above a cutoff (about 16 kHz at 128k, about 20 kHz at 320k), and converting to FLAC can't bring it back. So a fake
shows a cliff: a sudden fall, then a flat floor all the way up. How far it falls depends on the song (in a quiet one,
noise hides most of it), so the shape decides, not the depth. Real recordings roll off gradually, even quiet 1970s
analog ones. MP3 V0, AAC 256 and Ogg keep nearly all of the treble and leave no cliff, so a file without one gets a second
check. Those encoders cut sound into blocks and round each one, and that survives converting to FLAC: redo the encoder's
own transform at the right starting sample and the zeros it left come back. This takes a second or so per song. The two
together can't catch everything (some Opus, anything resampled in between), and a release that was itself made from a
lossy file looks like a fake in every copy. A 96 kHz file with nothing above 25 kHz is a CD master resampled up, which is flagged but kept.
A FLAC whose blocks are shorter than 192 samples (ffmpeg's default when it converts from MP3) can't be decoded by the
iPhone, so it's rejected too.

## API

JSON over HTTP on port 8484. Every route needs `Authorization: Bearer <token>`, except `GET /v1/info`,
`POST /v1/pair` and the `/v1/join` calls.

| Method | Path | |
|---|---|---|
| GET | `/v1/info` | name and version; with a token, each source's state, features, and whether you're the owner; without one, from the Wi-Fi, `join` (`ask` or `open`) when joining is on |
| POST | `/v1/pair` | `{ code, device }` → `{ token, name }` |
| POST | `/v1/devices/code` | any paired device: a code (10 minutes, once) to pair another device of the same person |
| POST | `/v1/invites` | the owner only: `{ user, days }` → the invite (`invite` is the link to send) |
| POST | `/v1/join` | no token, from the Wi-Fi only: `{ user, device }` → `{ status: "joined", token, name, urls }` or `{ status: "waiting", id, secret }` |
| GET | `/v1/join/{id}?secret=…&wait=25` | waits up to `wait` seconds for an answer: `waiting`, `approved` (with `token`, once), `denied` or `expired` |
| DELETE | `/v1/join/{id}?secret=…` | the phone gives up asking |
| GET | `/v1/joins` | the owner only: who's waiting to join |
| POST | `/v1/joins/{id}/approve`, `/v1/joins/{id}/deny` | the owner only: let them in, or don't |
| GET | `/v1/owner/users` | the owner only: everyone, with their phones (an `id` each, never the token) and usage |
| PUT / DELETE | `/v1/owner/users/{name}` | the owner only: `{ priority }`, or take them off the server |
| PUT | `/v1/owner/users/{name}/called` | the owner only: `{ called }`, the name everyone sees; none for their own again |
| DELETE | `/v1/owner/devices/{id}` | the owner only: unpair one phone |
| GET / DELETE | `/v1/owner/jobs`, `/v1/owner/jobs/{id}` | the owner only: everyone's requests; stop one |
| GET | `/v1/owner/imports` | the owner only: everyone's playlist imports, with whose each is |
| GET / PUT | `/v1/owner/join` | the owner only: `{ mode }` off, ask or open, kept on the server over `MEMUSIC_JOIN` |
| GET / PUT | `/v1/owner/retention` | the owner only: `{ days }`, or null to keep music for good; `GET ?days=N` says what N would delete now |
| GET / PUT | `/v1/owner/space` | the owner only: the disk and what everyone uses; `{ bytes }` each person may keep, null for no limit |
| PUT | `/v1/owner/users/{name}/space` | the owner only: `{ bytes }` for one person, null for no limit, or `{ usual: true }` for what everyone gets |
| GET | `/v1/owner/space/asks` | the owner only: who asks for more, for what, and what it could come to |
| POST | `/v1/owner/space/asks/{id}/allow`, `…/deny` | the owner only: let what they asked for through, or don't |
| GET / PUT | `/v1/owner/downloads` | the owner only: `{ everyone }`, whether everyone may keep everything, over `MEMUSIC_DOWNLOADS` |
| POST | `/v1/catalog/find` | `[{ title, artist, album, seconds }]` → the same songs as the server has them now, in that order (feature `keeps`) |
| POST | `/v1/searches` | `{ query }` → results so far, with an `id` |
| GET | `/v1/searches/{id}` | the whole ranked list so far; `done` once nobody else is answering |
| POST | `/v1/jobs` | `{ candidate, playlist?, lower? }` → the job |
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
| GET | `/v1/social` | what the caller may see of the others: who's in, what they play, picks, shared requests; only their own settings until they're in |
| PUT | `/v1/social/settings` | `{ on, activity, music, requests, paused, hidden, gifts, taste }` → the same as `GET /v1/social`, after the change |
| POST | `/v1/social/listens` | `{ state, title, artist?, album?, seconds?, at, track? }`, `state` being `playing` (at the start, and every minute while it plays), `stopped` or `played`; 204 whether it's kept or dropped |
| PUT / DELETE | `/v1/social/pick` | `{ album, note? }`: the caller's pick, or take it down; 403 for someone who isn't in |
| PUT / DELETE | `/v1/social/requests/{id}/vote` | +1 someone else's request, or take it back; 403 for someone who isn't in |
| GET | `/v1/me/space` | what the caller uses, their limit, and what waits for room (feature `space`) |
| POST | `/v1/me/space/ask` | `{ note? }`: ask the owner for more |
| GET / PUT | `/v1/me/notify` | `{ ntfy }`: the caller's ntfy topic, or null |
| POST | `/v1/me/notify/test` | send a test notification there |
