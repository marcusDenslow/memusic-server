#!/usr/bin/env bash
# Setup for meMusic Server in Docker: where music comes from (your folder, plugins), the server's name and addresses,
# and how people outside your network reach it. Writes .env next to compose.yml. Run it again any time to change
# something; it keeps what you don't change.
#
#   ./setup.sh          ask everything, current answers as defaults
#   ./setup.sh --keep   ask nothing: rewrite .env from the current answers (after an update)
set -euo pipefail
cd "$(dirname "$0")"

keep=""
[ "${1:-}" = "--keep" ] && keep=1

touch .env && chmod 600 .env
# Values are single-quoted in .env, so Compose takes them literally (a $ in a password stays a $).
get() { grep -E "^$1=" .env | head -1 | cut -d= -f2- | sed -e "s/^'//" -e "s/'$//" || true; }
ask() { # ask VAR "Question" default [secret]
	local current; current="$(get "$1")"; local shown="${current:-$3}"
	if [ -n "$keep" ]; then printf '%s' "${current:-$3}"; return; fi
	if [ -n "${4:-}" ] && [ -n "$current" ]; then shown="(unchanged)"; fi
	local reply
	if [ -n "${4:-}" ]; then read -rsp "$2 [$shown]: " reply; echo >&2; else read -rp "$2 [$shown]: " reply; fi
	printf '%s' "${reply:-${current:-$3}}"
}
random() { head -c 64 /dev/urandom | od -An -tx1 | tr -d ' \n' | head -c "${1:-48}"; }
plugin_env="$(mktemp)"
trap 'rm -f "$plugin_env"' EXIT
put() { # put VAR value: a plugin's setting, written to .env
	case "$2" in *"'"*) echo "Sorry, a ' can't go in .env ($1). Pick another." >&2; return 1 ;; esac
	printf "%s='%s'\n" "$1" "$2" >> "$plugin_env"
}

echo "meMusic Server setup"

# Plugins: each folder next to this one's ../Plugins with a compose.yml, plus any listed in PLUGIN_DIRS (for plugins
# cloned elsewhere). A plugin's plugin.txt says what it is in a line; its setup.sh asks for its settings.
plugin_dirs=()
for dir in ../Plugins/*/ $(get PLUGIN_DIRS | tr ',' ' '); do
	dir="${dir%/}"
	[ -f "$dir/compose.yml" ] && plugin_dirs+=("$dir")
done

echo
echo "Where should music come from? Pick one or more."
echo "  1  A music folder on this machine: music you already have"
n=1
for dir in "${plugin_dirs[@]+"${plugin_dirs[@]}"}"; do
	n=$((n + 1))
	about="$(head -1 "$dir/plugin.txt" 2>/dev/null || basename "$dir")"
	echo "  $n  $about"
done
[ ${#plugin_dirs[@]} -eq 0 ] && echo "     (No plugins found. A plugin is a folder with a compose.yml; put it in ../Plugins or list it in PLUGIN_DIRS.)"

current=""
[ -n "$(get LIBRARY_DIR)" ] && current="1"
n=1
for dir in "${plugin_dirs[@]+"${plugin_dirs[@]}"}"; do
	n=$((n + 1))
	name="$(basename "$dir")"
	# On now: in COMPOSE_FILE, or (before plugins) a compose profile of the same name.
	if get COMPOSE_FILE | tr ':' '\n' | grep -qx "$dir/compose.yml" || get COMPOSE_PROFILES | tr ', ' '\n\n' | grep -qx "$name"; then
		current="${current:+$current }$n"
	fi
done
if [ -n "$keep" ]; then picked="${current:-1}"; else read -rp "Sources, e.g. 1, 2 or 1 2 [${current:-1}]: " picked; fi
picked=" $(printf '%s' "${picked:-${current:-1}}" | tr ',' ' ') "

library_dir=""
case "$picked" in *" 1 "*)
	echo
	library_dir="$(ask LIBRARY_DIR "Your music folder (full path on this machine)" "")"
	[ -d "$library_dir" ] || { echo "No folder at $library_dir."; exit 1; }
	;;
esac

compose_files="compose.yml"
plugins_on=""
n=1
for dir in "${plugin_dirs[@]+"${plugin_dirs[@]}"}"; do
	n=$((n + 1))
	case "$picked" in *" $n "*)
		echo
		echo "$(basename "$dir"):"
		echo "# plugin: $(basename "$dir")" >> "$plugin_env"
		if [ -f "$dir/setup.sh" ]; then
			# Sourced in a subshell: it uses ask, get and put, and can't change anything here.
			( . "$dir/setup.sh" ) || exit 1
		fi
		compose_files="$compose_files:$dir/compose.yml"
		plugins_on="${plugins_on:+$plugins_on, }$(basename "$dir")"
		;;
	esac
done
[ -n "$library_dir$plugins_on" ] || { echo "Pick at least one."; exit 1; }

echo
name="$(ask MEMUSIC_NAME "Server name (shown on the phone)" "$(hostname -s 2>/dev/null || echo meMusic Server)")"

# Reaching it from outside your network, for invites. Tailscale already works for anyone on your tailnet.
echo
echo "How do people outside your home network reach it? (Tailscale and your Wi-Fi work either way.)"
echo "  1  They don't: only my Wi-Fi and Tailscale"
echo "  2  Cloudflare Tunnel: no ports to open. Needs a free Cloudflare account and a domain on it"
echo "  3  My own domain, with HTTPS done for me (Caddy). Needs ports 80 and 443 forwarded to this machine"
echo "  4  Tailscale Funnel: a public https://….ts.net address. Needs Tailscale (not Headscale) on this machine"
echo "  5  My own reverse proxy (nginx…): Server/README.md has the config"
was="$(get MEMUSIC_PUBLIC)"
exposure="$(ask MEMUSIC_PUBLIC "Pick one" "${was:-1}")"
public_url="" tunnel_token="" domain=""
case "$exposure" in
2)
	echo
	echo "In Cloudflare: Zero Trust → Networks → Tunnels → Create a tunnel (Cloudflared), copy its token. Then add a"
	echo "public hostname (e.g. music.example.com) with the service  http://memusic:8484"
	tunnel_token="$(ask CLOUDFLARE_TUNNEL_TOKEN "Tunnel token" "" secret)"
	[ -n "$tunnel_token" ] || { echo "The token is needed."; exit 1; }
	domain="$(ask MEMUSIC_DOMAIN "The public hostname you added (e.g. music.example.com)" "")"
	public_url="https://${domain#https://}"
	compose_files="$compose_files:tunnel.yml"
	;;
3)
	echo
	echo "Point the domain's DNS (an A record) at this machine's public IP and forward ports 80 and 443 to it."
	domain="$(ask MEMUSIC_DOMAIN "Domain (e.g. music.example.com)" "")"
	[ -n "$domain" ] || { echo "The domain is needed."; exit 1; }
	domain="${domain#https://}"
	public_url="https://$domain"
	compose_files="$compose_files:https.yml"
	mkdir -p data/caddy
	;;
4)
	echo
	echo "On this machine (not in Docker):  tailscale funnel --bg 8484"
	echo "It prints the address, like https://box.tail1234.ts.net"
	public_url="$(ask MEMUSIC_PUBLIC_URL "That address" "")"
	;;
5)
	public_url="$(ask MEMUSIC_PUBLIC_URL "The https:// address your proxy serves it at (e.g. https://example.org/memusic)" "")"
	;;
*) exposure=1 ;;
esac
public_url="${public_url%/}"

# Joining from the Wi-Fi: a new phone finds the server in meMusic (Add a server) and asks to be a user of its own.
echo
echo "Phones on your Wi-Fi can ask to join this server from meMusic. Each becomes a new user of its own, behind"
echo "everyone else in line, with no say over the server."
echo "  off   nobody can ask: invites only (memusic pair --user NAME --days 7)"
echo "  ask   you let each one in, from your iPhone or with: memusic joins approve NAME"
if [ "$exposure" = 1 ]; then
	echo "  open  anyone on your Wi-Fi is in at once"
	join_choices="off / ask / open"
else
	echo "  (open, letting anyone in at once, is only for a server the internet can't reach)"
	join_choices="off / ask"
fi
join="$(ask MEMUSIC_JOIN "Let phones on your Wi-Fi join? $join_choices" "off")"
join="$(printf '%s' "$join" | tr '[:upper:]' '[:lower:]')"
case "$join" in
off | ask) ;;
open) if [ "$exposure" != 1 ]; then echo "Open joining is only for a server the internet can't reach: using ask."; join=ask; fi ;;
*) echo "That's not off, ask or open: leaving it off."; join=off ;;
esac
join_priority="$(get MEMUSIC_JOIN_PRIORITY)"

# Addresses the phone can use: the public one first (invites send only that), then Tailscale, then the LAN.
guess=""
ts="$(ip -4 -o addr show tailscale0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1 || true)"
# macOS has no `ip`: Tailscale's 100.64–127.x address on any interface, and the Wi-Fi or Ethernet address.
[ -n "$ts" ] || ts="$(ifconfig 2>/dev/null | awk '/inet 100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\./ {print $2; exit}' || true)"
[ -n "$ts" ] && guess="http://$ts:8484"
lan="$(ip -4 -o addr show 2>/dev/null | awk '$2 ~ /^(en|eth|wl)/ {print $4}' | cut -d/ -f1 | head -1 || true)"
[ -n "$lan" ] || lan="$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || true)"
[ -n "$lan" ] && guess="${guess:+$guess,}http://$lan:8484"
existing="$(get MEMUSIC_URLS)"
urls="$(ask MEMUSIC_URLS "Addresses for the phone, comma-separated" "${existing:-$guess}")"
if [ -n "$public_url" ]; then
	urls="$public_url,$(printf '%s' "$urls" | tr ',' '\n' | grep -vx "$public_url" | paste -sd, -)"
	urls="${urls%,}"
fi

echo
echo "Spotify import (optional): lets the meMusic app import Spotify playlists. Create an app at"
echo "developer.spotify.com/dashboard (any name), add the Redirect URI  memusic://spotify-callback  and choose"
echo "Web API, then paste its Client ID here (not the secret). Your Spotify account needs Premium. Anyone else who'll"
echo "import: add their Spotify email under User Management, up to 5 people. Leave empty to skip."
spotify="$(ask MEMUSIC_SPOTIFY_CLIENT_ID "Spotify Client ID" "")"

echo
echo "Song check (recommended): listens to each download and looks its sound up in AcoustID, so an album that"
echo "isn't what its folder says gets thrown out like a fake. Free: sign in at acoustid.org/login (a MusicBrainz"
echo "or Google account), then copy the key from acoustid.org/api-key. Leave empty to skip."
acoustid="$(ask MEMUSIC_ACOUSTID_KEY "AcoustID API key" "")"
acoustid_app="$(get MEMUSIC_ACOUSTID_APP)"
# AcoustID also wants the application's own key. Built into the server once the project has one; until then, a free
# one of your own: acoustid.org/new-application.
if [ -n "$acoustid" ] && grep -q 'builtInAppKey = ""' Sources/MemusicServer/SongCheck.swift 2>/dev/null; then
	echo "This server has no AcoustID application key built in yet. Register one (free, a minute): acoustid.org/new-application,"
	echo "name it meMusic Server, then paste the API key it shows."
	acoustid_app="$(ask MEMUSIC_ACOUSTID_APP "AcoustID application key" "")"
fi
song_check="off (run ./setup.sh again with an AcoustID key to turn it on)"
if [ -n "$acoustid" ]; then
	if [ -n "$acoustid_app" ] || ! grep -q 'builtInAppKey = ""' Sources/MemusicServer/SongCheck.swift 2>/dev/null; then
		song_check="on"
	else
		song_check="off until it has an application key (run ./setup.sh again)"
	fi
fi

plugin_key="$(get MEMUSIC_PLUGIN_KEY)"
[ -n "$plugin_key" ] || plugin_key="$(random 48)"
tz="$(get TZ)"; [ -n "$tz" ] || tz="$({ cat /etc/timezone 2>/dev/null || readlink /etc/localtime 2>/dev/null | sed 's|.*/zoneinfo/||'; } || true)"
review="$(get MEMUSIC_REVIEW_CODE)"
site="$(get MEMUSIC_SITE_URL)"
source_url="$(get MEMUSIC_SOURCE_URL)"
downloads="$(get MEMUSIC_DOWNLOADS)"
extra_plugins="$(get MEMUSIC_PLUGINS)"
plugin_dirs_setting="$(get PLUGIN_DIRS)"

cat > .env <<ENV
# Written by setup.sh. Run it again to change anything (./setup.sh --keep after an update).
COMPOSE_FILE='$compose_files'
MEMUSIC_NAME='$name'
MEMUSIC_URLS='$urls'
MEMUSIC_PUBLIC='$exposure'
MEMUSIC_JOIN='$join'
MEMUSIC_JOIN_PRIORITY='${join_priority:--1}'
MEMUSIC_PUBLIC_URL='$public_url'
MEMUSIC_DOMAIN='$domain'
CLOUDFLARE_TUNNEL_TOKEN='$tunnel_token'
LIBRARY_DIR='$library_dir'
MEMUSIC_LIBRARY_PATHS='${library_dir:+/sources/library}'
MEMUSIC_PLUGINS='$extra_plugins'
MEMUSIC_PLUGIN_KEY='$plugin_key'
PLUGIN_DIRS='$plugin_dirs_setting'
MEMUSIC_REVIEW_CODE='$review'
MEMUSIC_SPOTIFY_CLIENT_ID='$spotify'
MEMUSIC_ACOUSTID_KEY='$acoustid'
MEMUSIC_ACOUSTID_APP='$acoustid_app'
MEMUSIC_SITE_URL='$site'
MEMUSIC_SOURCE_URL='$source_url'
MEMUSIC_DOWNLOADS='${downloads:-own}'
TZ='${tz:-UTC}'
ENV
cat "$plugin_env" >> .env
chmod 600 .env
mkdir -p data/config data/music/incoming data/music/inbox data/music/library data/no-library

echo
echo "Saved to $(pwd)/.env."
echo "Sources: ${library_dir:+your music folder}${library_dir:+${plugins_on:+, }}$plugins_on"
echo "Song check: $song_check"
[ -n "$public_url" ] && echo "From the internet: $public_url"
echo "Joining from the Wi-Fi: $join"
echo "Next:"
echo "  docker compose up -d --build        # the first build takes a few minutes"
echo "  docker compose exec memusic memusic status"
echo "  docker compose exec memusic memusic pair"
