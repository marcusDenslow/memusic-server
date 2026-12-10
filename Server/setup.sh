#!/usr/bin/env bash
# Setup for meMusic Server in Docker: which sources to use, their settings, the server's name and addresses.
# Writes .env next to compose.yml. Run it again any time to change something; it keeps what you don't change.
set -euo pipefail
cd "$(dirname "$0")"

touch .env && chmod 600 .env
# Values are single-quoted in .env, so Compose takes them literally (a $ in a password stays a $).
get() { grep -E "^$1=" .env | head -1 | cut -d= -f2- | sed -e "s/^'//" -e "s/'$//" || true; }
ask() { # ask VAR "Question" default [secret]
	local current; current="$(get "$1")"; local shown="${current:-$3}"
	if [ -n "${4:-}" ] && [ -n "$current" ]; then shown="(unchanged)"; fi
	local reply
	if [ -n "${4:-}" ]; then read -rsp "$2 [$shown]: " reply; echo >&2; else read -rp "$2 [$shown]: " reply; fi
	printf '%s' "${reply:-${current:-$3}}"
}

echo "meMusic Server setup"
echo
echo "Where should music come from? Pick one or more."
echo "  1  A music folder on this machine: music you already have"
echo "  2  Soulseek: a peer-to-peer file-sharing network, through slskd. What you download, and"
echo "     whether you share back, is your choice and your responsibility."
current=""
[ -n "$(get LIBRARY_DIR)" ] && current="1"
{ [ -n "$(get SOULSEEK_USERNAME)" ] || get COMPOSE_PROFILES | grep -q soulseek; } && current="${current:+$current }2"
read -rp "Sources, e.g. 1, 2 or 1 2 [${current:-1}]: " picked
picked=" $(printf '%s' "${picked:-${current:-1}}" | tr ',' ' ') "
case "$picked" in *" 1 "*) want_library=1 ;; *) want_library="" ;; esac
case "$picked" in *" 2 "*) want_soulseek=1 ;; *) want_soulseek="" ;; esac
[ -n "$want_library$want_soulseek" ] || { echo "Pick at least one."; exit 1; }

library_dir=""
if [ -n "$want_library" ]; then
	echo
	library_dir="$(ask LIBRARY_DIR "Your music folder (full path on this machine)" "")"
	[ -d "$library_dir" ] || { echo "No folder at $library_dir."; exit 1; }
fi

user="" pass="" profiles=""
if [ -n "$want_soulseek" ]; then
	echo
	echo "Soulseek login. If you've never used Soulseek, pick a new name and password: the account is made on first login."
	user="$(ask SOULSEEK_USERNAME "Soulseek username" "")"
	pass="$(ask SOULSEEK_PASSWORD "Soulseek password" "" secret)"
	[ -n "$user" ] && [ -n "$pass" ] || { echo "Both are needed."; exit 1; }
	case "$user$pass" in *"'"*) echo "Sorry, a ' in the name or password can't go in .env. Pick another."; exit 1 ;; esac
	profiles="soulseek"
fi

echo
name="$(ask MEMUSIC_NAME "Server name (shown on the phone)" "$(hostname -s 2>/dev/null || echo meMusic Server)")"

# Addresses the phone can use: Tailscale first (works from anywhere on your tailnet), then the LAN.
guess=""
ts="$(ip -4 -o addr show tailscale0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1 || true)"
[ -n "$ts" ] && guess="http://$ts:8484"
lan="$(ip -4 -o addr show 2>/dev/null | awk '$2 ~ /^(en|eth|wl)/ {print $4}' | cut -d/ -f1 | head -1 || true)"
[ -n "$lan" ] && guess="${guess:+$guess,}http://$lan:8484"
urls="$(ask MEMUSIC_URLS "Addresses for the phone, comma-separated" "$guess")"

echo
echo "Spotify import (optional): lets the meMusic app import your Spotify playlists. Create an app at"
echo "developer.spotify.com/dashboard (any name), add the Redirect URI  memusic://spotify-callback  and choose"
echo "Web API, then paste its Client ID here. Leave empty to skip."
spotify="$(ask MEMUSIC_SPOTIFY_CLIENT_ID "Spotify Client ID" "")"

key="$(get SLSKD_API_KEY)"
[ -n "$key" ] || key="$(head -c 48 /dev/urandom | od -An -tx1 | tr -d ' \n' | head -c 48)"
tz="$(get TZ)"; [ -n "$tz" ] || tz="$({ cat /etc/timezone 2>/dev/null || readlink /etc/localtime 2>/dev/null | sed 's|.*/zoneinfo/||'; } || true)"
review="$(get MEMUSIC_REVIEW_CODE)"

cat > .env <<ENV
# Written by setup.sh. Run it again to change anything.
COMPOSE_PROFILES='$profiles'
MEMUSIC_NAME='$name'
MEMUSIC_URLS='$urls'
LIBRARY_DIR='$library_dir'
MEMUSIC_LIBRARY_PATHS='${library_dir:+/sources/library}'
SOULSEEK_USERNAME='$user'
SOULSEEK_PASSWORD='$pass'
SLSKD_API_KEY='${want_soulseek:+$key}'
MEMUSIC_REVIEW_CODE='$review'
MEMUSIC_SPOTIFY_CLIENT_ID='$spotify'
TZ='${tz:-UTC}'
ENV
chmod 600 .env
# slskd refuses to start if its downloads folder doesn't exist yet.
mkdir -p data/config data/music/incoming data/music/inbox data/music/library data/slskd data/no-library

echo
echo "Saved to $(pwd)/.env. Sources: ${want_library:+your music folder }${want_soulseek:+Soulseek}"
echo "Next:"
echo "  docker compose up -d --build        # the first build takes a few minutes"
echo "  docker compose exec memusic memusic status"
echo "  docker compose exec memusic memusic pair"
