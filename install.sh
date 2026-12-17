#!/usr/bin/env bash
# shellcheck disable=SC2317  # helper functions are called indirectly (run_step "$@")
#
# PlaneTrack feeder installer: sends your receiver's Beast data and MLAT timing
# to PlaneTrack.ai.
#
#   Install:    curl -sSL https://planetrack.ai/install.sh | sudo bash
#               curl -sSL https://planetrack.ai/install.sh | sudo bash -s -- YOUR_UUID_OR_PROVIDER_KEY
#   Update:     curl -sSL https://planetrack.ai/install.sh | sudo bash -s -- --update
#   Uninstall:  sudo bash /usr/local/share/planetrack/uninstall.sh [--purge]
#   Options:    curl -sSL https://planetrack.ai/install.sh | bash -s -- --help
#
# Settings are kept in /etc/default/planetrack, the station UUID in
# /usr/local/share/planetrack/planetrack-uuid.
#
# What it installs:
#   planetrack-feed.service  readsb (net only, built from source) reads Beast from
#                            your decoder and sends it to feed.planetrack.ai:30004
#                            (beast_reduce_plus_out, tagged with the station UUID)
#   planetrack-mlat.service  mlat-client (built in a Python venv) connected to
#                            feed.planetrack.ai:31090
# Both run as the unprivileged system user "planetrack" and open no listening ports.
#
# ----------------------------------------------------------------------------
# MIT License
#
# Copyright (c) 2026 PlaneTrack.ai
#
# Portions (UUID handling, the readsb feed options, the mlat-client venv build
# steps and the decoder hints) are adapted from airplanes-live/feed
# (https://github.com/airplanes-live/feed) and adsbfi/adsb-fi-scripts
# (https://github.com/adsbfi/adsb-fi-scripts), also under the MIT License:
#
# Copyright (c) 2015-2016 Joe Prochazka
# Copyright (c) 2020 ADSBx
# Copyright (c) 2023 AirDG
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.
#
# readsb (https://github.com/wiedehopf/readsb) and mlat-client
# (https://github.com/wiedehopf/mlat-client) are GPL-3.0-or-later. This script
# downloads their source from GitHub and builds it on your machine; it does not
# contain or redistribute their code.
# ----------------------------------------------------------------------------

# Plain POSIX guard so "| sudo sh" fails with a clear message instead of a syntax error.
if [ -z "${BASH_VERSION:-}" ]; then
    echo "ERROR: this installer needs bash. Run: curl -sSL https://planetrack.ai/install.sh | sudo bash" >&2
    exit 1
fi

# Everything runs from main() at the very end of the file, so a download that is
# cut off part way through never executes a partial script.

PT_SCRIPT_VERSION="2026.11.12"

# Pinned upstream sources (bump deliberately, after a test build).
READSB_REPO="wiedehopf/readsb"
READSB_REF="${PT_READSB_REF:-321931802d89f1695a38f6dfb0a64ba5c1211be4}"   # tag v3.16.21 (2026-11-01)
MLAT_REPO="wiedehopf/mlat-client"
MLAT_REF="${PT_MLAT_REF:-28ae4f7409c9dfddd2bb8984baadce5d31fdc8e3}"       # master 2026-03-31 (v0.4.2 + fixes)

DEFAULT_FEED_HOST="feed.planetrack.ai"
DEFAULT_FEED_PORT="30004"
DEFAULT_MLAT_SERVER="feed.planetrack.ai:31090"
SITE="https://planetrack.ai"

# Paths (overridable for testing only).
PREFIX="${PT_PREFIX:-/usr/local/share/planetrack}"
CONFIG_FILE="${PT_CONFIG_FILE:-/etc/default/planetrack}"
UNIT_DIR="${PT_UNIT_DIR:-/etc/systemd/system}"
SVC_USER="planetrack"
UUID_FILE="$PREFIX/planetrack-uuid"
BIN_DIR="$PREFIX/bin"
READSB_BIN="$BIN_DIR/planetrack-readsb"
VENV="$PREFIX/venv"
SRC_DIR="$PREFIX/src"
LOG="$PREFIX/install.log"

APT_PACKAGES=(ca-certificates curl tar gzip gcc make libc6-dev zlib1g-dev libzstd-dev python3 python3-venv python3-dev)

# ---------------------------------------------------------------- output ---

if [[ -t 1 ]]; then
    C_RED=$'\033[1;31m'; C_GRN=$'\033[1;32m'; C_YEL=$'\033[1;33m'; C_BLU=$'\033[1;34m'; C_BLD=$'\033[1m'; C_OFF=$'\033[0m'
else
    C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_BLD=""; C_OFF=""
fi

step() { printf '%s==>%s %s\n' "$C_BLU" "$C_OFF" "$*"; }
ok()   { printf '%s ok%s %s\n' "$C_GRN" "$C_OFF" "$*"; }
note() { printf '    %s\n' "$*"; }
warn() { printf '%sWARNING:%s %s\n' "$C_YEL" "$C_OFF" "$*"; }   # stdout, so it stays in order with the notes
log()  { [[ -d "$PREFIX" ]] && printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >>"$LOG" 2>/dev/null; return 0; }

die() {
    printf '\n%sERROR:%s %s\n' "$C_RED" "$C_OFF" "$1" >&2
    shift
    local line
    for line in "$@"; do printf '       %s\n' "$line" >&2; done
    log "ERROR: $*"
    if [[ -s "$LOG" ]]; then printf '       Full log: %s\n' "$LOG" >&2; fi
    printf '       Nothing else was changed after this point. Questions: support@planetrack.ai\n' >&2
    exit 1
}

# Stop with the last lines of the log, so a failed build or apt run is never silent.
die_with_log() {
    printf '\n%sERROR:%s %s\n' "$C_RED" "$C_OFF" "$1" >&2
    if [[ -s "$LOG" ]]; then
        printf '       Last lines of %s:\n' "$LOG" >&2
        tail -n 30 "$LOG" | sed 's/^/       | /' >&2
    fi
    shift
    local line
    for line in "$@"; do printf '       %s\n' "$line" >&2; done
    printf '       Questions: support@planetrack.ai (attach %s)\n' "$LOG" >&2
    exit 1
}

on_unexpected_error() {
    local rc=$1 line=$2 cmd=$3
    trap - ERR
    die_with_log "unexpected failure (exit $rc) at line $line: $cmd"
}

# run_step "description" command args...: output goes to the log (or the screen
# with PT_VERBOSE=1); returns the command's exit status.
run_step() {
    local desc=$1
    shift
    step "$desc"
    log "=== $desc: $*"
    if [[ "${PT_VERBOSE:-0}" == 1 ]]; then
        "$@" </dev/null 2>&1 | tee -a "$LOG"
        return "${PIPESTATUS[0]}"
    fi
    "$@" </dev/null >>"$LOG" 2>&1
}

# ------------------------------------------------------------ prompting ---

HAVE_TTY=0
detect_tty() {
    if [[ "${PT_NONINTERACTIVE:-0}" != 1 ]] && { : </dev/tty; } 2>/dev/null; then HAVE_TTY=1; fi
}

# ask "Question" "default" -> answer on stdout (reads /dev/tty so it works under curl | bash)
ask() {
    local q=$1 def=${2:-} ans=""
    if [[ -n "$def" ]]; then q="$q [$def]"; fi
    printf '%s%s:%s ' "$C_BLD" "$q" "$C_OFF" >/dev/tty
    IFS= read -r ans </dev/tty || ans=""
    ans="${ans#"${ans%%[![:space:]]*}"}"; ans="${ans%"${ans##*[![:space:]]}"}"
    printf '%s' "${ans:-$def}"
}

# confirm "Question" y|n -> 0 for yes. Without a terminal: PT_YES=1 means yes, else the default.
confirm() {
    local q=$1 def=${2:-n} ans
    if [[ "${PT_YES:-0}" == 1 ]]; then return 0; fi
    if [[ $HAVE_TTY != 1 ]]; then [[ "$def" == y ]]; return; fi
    while true; do
        if [[ "$def" == y ]]; then ans=$(ask "$q (Y/n)"); else ans=$(ask "$q (y/N)"); fi
        ans=${ans,,}
        case "${ans:-$def}" in
            y|yes) return 0 ;;
            n|no) return 1 ;;
        esac
    done
}

# ----------------------------------------------------- value validation ---

# A station UUID, or a 64-hex PlaneTrack provider key (its first 32 hex are the
# feeder UUID: same rule as the server and provider-setup.html). Prints the
# dashed lowercase UUID.
normalize_id() {
    local s=${1,,} h
    s=${s//[\{\}[:space:]]/}
    if [[ $s =~ ^[0-9a-f]{64}$ ]]; then
        h=${s:0:32}
    elif [[ $s =~ ^[0-9a-f]{8}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{12}$ ]]; then
        h=${s//-/}
    else
        return 1
    fi
    [[ $h =~ ^0+$ ]] && return 1
    printf '%s-%s-%s-%s-%s\n' "${h:0:8}" "${h:8:4}" "${h:12:4}" "${h:16:4}" "${h:20:12}"
}

is_provider_key() { [[ ${1,,} =~ ^[0-9a-f]{64}$ ]]; }

# Decimal degrees. Accepts a comma as the decimal mark. Prints the cleaned value.
clean_coord() {
    local v=${1//[[:space:]]/} max=$2
    if [[ $v != *.* && $v =~ ^-?[0-9]+,[0-9]+$ ]]; then v=${v/,/.}; fi
    [[ $v =~ ^[+-]?[0-9]{1,3}(\.[0-9]+)?$ ]] || return 1
    v=${v#+}
    awk -v x="$v" -v m="$max" 'BEGIN { exit !(x >= -m && x <= m) }' || return 1
    printf '%s' "$v"
}
clean_lat() { clean_coord "$1" 90; }
clean_lon() { clean_coord "$1" 180; }

# Fewer than 4 decimals is ~10 m or worse: too coarse for MLAT.
coord_precise() { [[ $1 =~ \.[0-9]{4,}$ ]]; }

# Altitude: meters by default, or with an m / ft suffix. Prints meters.
clean_alt() {
    local v=${1//[[:space:]]/} unit=m num
    v=${v,,}
    if [[ $v =~ ^([+-]?[0-9]+(\.[0-9]+)?)(m|ft|feet)?$ ]]; then
        num=${BASH_REMATCH[1]#+}
        [[ ${BASH_REMATCH[3]} == ft || ${BASH_REMATCH[3]} == feet ]] && unit=ft
    else
        return 1
    fi
    if [[ $unit == ft ]]; then num=$(awk -v f="$num" 'BEGIN { printf "%.1f", f * 0.3048 }'); fi
    awk -v a="$num" 'BEGIN { exit !(a >= -500 && a <= 9000) }' || return 1
    printf '%s' "$num"
}

clean_name() {
    local v
    v=$(printf '%s' "$1" | tr -c 'A-Za-z0-9_-' '_' | sed -e 's/__*/_/g' -e 's/^[_-]*//' -e 's/[_-]*$//')
    v=${v:0:40}
    [[ -n "$v" ]] || return 1
    printf '%s' "$v"
}

# host:port with a plain hostname or IPv4 address.
valid_hostport() { [[ $1 =~ ^[A-Za-z0-9._-]+:[0-9]{1,5}$ ]] && (( ${1##*:} > 0 && ${1##*:} < 65536 )); }

# --------------------------------------------------------------- probes ---

port_open() { timeout 3 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null; }

# First byte (hex) sent by host:port within N seconds, or empty.
first_byte() {
    timeout "$3" bash -c "exec 3<>/dev/tcp/$1/$2 && head -c 1 <&3" 2>/dev/null | od -An -tx1 | tr -d ' \n' || true
}

svc_active() { systemctl is-active --quiet "$1" 2>/dev/null; }

in_container() { systemd-detect-virt --container --quiet 2>/dev/null; }

# ------------------------------------------------------- argument parsing ---

usage() {
    cat <<EOF
PlaneTrack feeder installer $PT_SCRIPT_VERSION (Beast + MLAT)

Usage:
  curl -sSL $SITE/install.sh | sudo bash
  curl -sSL $SITE/install.sh | sudo bash -s -- [UUID or PROVIDER_KEY] [options]
  curl -sSL $SITE/install.sh | sudo bash -s -- --update
  sudo bash $PREFIX/uninstall.sh [--purge]

  UUID or PROVIDER_KEY  optional. A station UUID you already use, or the 64-character
                        provider key from your PlaneTrack account (the station UUID is
                        taken from it; the key itself is not stored). Without one, a new
                        station UUID is created, or the existing one is reused.

Options:
  --no-mlat             set up the Beast feed only
  --lat DEG --lon DEG   antenna position in decimal degrees (5 decimals is best)
  --alt METERS          antenna altitude above sea level (add ft for feet: 394ft)
  --name NAME           station name for MLAT (letters, digits, - and _)
  --input HOST:PORT     Beast source (default: detected, normally 127.0.0.1:30005)
  --yes                 answer yes to confirmations (for scripted installs)
  --update              rebuild/refresh using the saved settings, no questions
  --reinstall           rebuild readsb and mlat-client even if they are current
  --verbose             show build output on screen
  --help                this text

The same settings can be preseeded with environment variables:
  PT_LAT PT_LON PT_ALT PT_NAME PT_INPUT PT_MLAT=no PT_UUID PROVIDER_KEY PT_YES=1

Example (no questions asked):
  curl -sSL $SITE/install.sh | sudo bash -s -- --lat 51.47002 --lon -0.45429 --alt 25 --name heathrow-north
EOF
}

ARG_ID="${PT_UUID:-${PROVIDER_KEY:-}}"
ARG_LAT="${PT_LAT:-}"; ARG_LON="${PT_LON:-}"; ARG_ALT="${PT_ALT:-}"; ARG_NAME="${PT_NAME:-}"
ARG_INPUT="${PT_INPUT:-}"
ARG_MLAT="${PT_MLAT:-}"
MODE=install
FORCE_BUILD="${PT_FORCE_BUILD:-0}"

parse_args() {
    local need
    while (($#)); do
        need=""
        case "$1" in
            -h|--help) usage; exit 0 ;;
            --no-mlat) ARG_MLAT=no ;;
            --mlat) ARG_MLAT=yes ;;
            --yes|-y) PT_YES=1 ;;
            --update) MODE=update ;;
            --reinstall) FORCE_BUILD=1 ;;
            --verbose) PT_VERBOSE=1 ;;
            --lat) need=1; ARG_LAT=${2:-} ;;
            --lon) need=1; ARG_LON=${2:-} ;;
            --alt) need=1; ARG_ALT=${2:-} ;;
            --name) need=1; ARG_NAME=${2:-} ;;
            --input) need=1; ARG_INPUT=${2:-} ;;
            --uuid|--key) need=1; ARG_ID=${2:-} ;;
            --lat=*|--lon=*|--alt=*|--name=*|--input=*|--uuid=*|--key=*)
                set -- "${1%%=*}" "${1#*=}" "${@:2}"; continue ;;
            -*) die "unknown option: $1" "Run with --help to see the options." ;;
            *)
                [[ -z "$ARG_ID" || "$ARG_ID" == "$1" ]] || die "more than one UUID/key given: $1"
                ARG_ID=$1 ;;
        esac
        if [[ -n "$need" ]]; then
            [[ $# -ge 2 && -n "$2" ]] || die "option $1 needs a value"
            shift
        fi
        shift
    done
    case "${ARG_MLAT,,}" in
        ""|yes|y|1|on|true) ARG_MLAT=${ARG_MLAT:+yes} ;;
        no|n|0|off|false|disable) ARG_MLAT=no ;;
        *) die "PT_MLAT must be yes or no (got: $ARG_MLAT)" ;;
    esac
}

# --------------------------------------------------------- system checks ---

OS_ID=""; OS_VER=""; OS_NAME=""
# The first check: anything without apt stops here, before touching the system.
check_apt() {
    command -v apt-get >/dev/null 2>&1 && return 0
    local pm="this system"
    if command -v dnf >/dev/null 2>&1; then pm="dnf"; elif command -v yum >/dev/null 2>&1; then pm="yum"; fi
    die "this installer only supports Raspberry Pi OS, Debian and Ubuntu (apt); $pm is not supported." \
        "Use the Docker / Ultrafeeder setup instead: $SITE/feed.html (Path 1)."
}

check_system() {
    [[ $(id -u) == 0 ]] || die "this installer must run as root." \
        "Run: curl -sSL $SITE/install.sh | sudo bash"
    [[ -d /run/systemd/system ]] || die "systemd is not running on this machine." \
        "The PlaneTrack feeder runs as systemd services (standard on Raspberry Pi OS, Debian and Ubuntu)." \
        "Docker users: use the Ultrafeeder setup instead, see $SITE/feed.html (Path 1)."

    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        OS_ID=$(. /etc/os-release; printf '%s' "${ID:-}")
        # shellcheck disable=SC1091
        OS_VER=$(. /etc/os-release; printf '%s' "${VERSION_ID:-}")
        # shellcheck disable=SC1091
        OS_NAME=$(. /etc/os-release; printf '%s' "${PRETTY_NAME:-unknown}")
    fi
    case "$OS_ID:$OS_VER" in
        debian:12|debian:13|raspbian:12|raspbian:13|ubuntu:22.04|ubuntu:24.04)
            ok "System: $OS_NAME ($(uname -m))" ;;
        *)
            warn "$OS_NAME ($(uname -m)) has not been tested with this installer."
            note "Tested: Raspberry Pi OS / Debian 12 and 13, Ubuntu 22.04 and 24.04, PiAware image (Bookworm)."
            confirm "Try anyway?" n || die "stopped on an untested system." \
                "To try anyway without questions, add --yes (or PT_YES=1)."
            ;;
    esac

    local free_kb
    free_kb=$(df -Pk /usr/local 2>/dev/null | awk 'NR==2 {print $4}')
    if [[ -n "$free_kb" ]] && (( free_kb < 350000 )); then
        die "not enough free disk space: $((free_kb / 1024)) MB free, about 350 MB is needed for the build."
    fi
}

# What else runs here: for hints and conflict checks only.
DECODERS=()
detect_environment() {
    local s
    for s in readsb dump1090-fa dump1090-mutability dump1090 piaware fr24feed rbfeeder pfclient; do
        svc_active "$s" && DECODERS+=("$s")
    done
    if ((${#DECODERS[@]})); then ok "Found running: ${DECODERS[*]}"; fi

    if [[ -d /opt/adsb/config ]] && command -v docker >/dev/null 2>&1; then
        warn "This looks like an adsb.im image."
        note "adsb.im has PlaneTrack built in: open its web page, then Setup, then the PlaneTrack row ($SITE/feed.html, Path 2)."
        note "Installing this feeder as well would send your data twice."
        confirm "Install the separate PlaneTrack feeder anyway?" n || die "stopped: use the adsb.im setting instead."
    elif command -v docker >/dev/null 2>&1 && docker ps --format '{{.Image}}' 2>/dev/null | grep -qi ultrafeeder; then
        warn "An ultrafeeder container is running."
        note "You can add PlaneTrack to ULTRAFEEDER_CONFIG instead: see $SITE/feed.html (Path 1)."
        confirm "Install the separate PlaneTrack feeder anyway?" n || die "stopped: add PlaneTrack to ultrafeeder instead."
    fi

    local f dup=""
    for f in /etc/default/readsb /etc/default/dump1090-fa /etc/default/dump1090-mutability; do
        if grep -qs 'feed\.planetrack\.ai' "$f"; then dup=$f; fi
    done
    if [[ -n "$dup" ]]; then
        warn "$dup already sends data to feed.planetrack.ai."
        note "Running this feeder as well would send the same data twice."
        note "Remove the PlaneTrack --net-connector from $dup first, or keep that setup and skip this one."
        confirm "Install anyway?" n || die "stopped: PlaneTrack is already configured in $dup."
    fi
}

# --------------------------------------------------------------- settings ---

# Previous settings (re-run or --update).
OLD_CONFIG=0
load_old_config() {
    [[ -r "$CONFIG_FILE" ]] || return 0
    OLD_CONFIG=1
    # shellcheck disable=SC1090
    OLD=$(
        set +u
        . "$CONFIG_FILE" >/dev/null 2>&1 || true
        printf '%s\n' "$INPUT_HOST" "$INPUT_PORT" "$INPUT_TYPE" "$MLAT_ENABLED" "$LAT" "$LON" "$ALT" \
            "$STATION_NAME" "$MLAT_PRIVACY" "$MLAT_RESULTS" "$FEED_HOST" "$FEED_PORT" "$MLAT_SERVER" "${FEED_EXTRA_ARGS:-}"
    )
    local -a v
    mapfile -t v <<<"$OLD"
    O_INPUT_HOST=${v[0]:-}; O_INPUT_PORT=${v[1]:-}; O_INPUT_TYPE=${v[2]:-}; O_MLAT=${v[3]:-}
    O_LAT=${v[4]:-}; O_LON=${v[5]:-}; O_ALT=${v[6]:-}; O_NAME=${v[7]:-}; O_PRIVACY=${v[8]:-}
    O_RESULTS=${v[9]:-}; O_FEED_HOST=${v[10]:-}; O_FEED_PORT=${v[11]:-}; O_MLAT_SERVER=${v[12]:-}
    O_EXTRA=${v[13]:-}
    O_HAS_RESULTS=0
    grep -q '^MLAT_RESULTS=' "$CONFIG_FILE" && O_HAS_RESULTS=1
    return 0
}
O_INPUT_HOST=""; O_INPUT_PORT=""; O_INPUT_TYPE=""; O_MLAT=""; O_LAT=""; O_LON=""; O_ALT=""; O_NAME=""
O_PRIVACY=""; O_RESULTS=""; O_FEED_HOST=""; O_FEED_PORT=""; O_MLAT_SERVER=""; O_EXTRA=""; O_HAS_RESULTS=0

# ---- station UUID
STATION_UUID=""; UUID_SOURCE=""
resolve_uuid() {
    local existing="" given=""
    if [[ -r "$UUID_FILE" ]]; then
        existing=$(normalize_id "$(head -n 1 "$UUID_FILE")" 2>/dev/null) || existing=""
        [[ -n "$existing" ]] || warn "$UUID_FILE does not hold a valid UUID; it will be replaced."
    fi
    if [[ -n "$ARG_ID" ]]; then
        if [[ "$ARG_ID" == *YOUR* || "$ARG_ID" == *KEY* ]]; then
            die "\"$ARG_ID\" is a placeholder." "Copy your own UUID or provider key from $SITE/provider-setup.html, or leave it out to create a new station UUID."
        fi
        given=$(normalize_id "$ARG_ID") || die "\"$ARG_ID\" is not a station UUID or a PlaneTrack provider key." \
            "A UUID looks like 3fbabcdc-b4d9-4ca9-baa4-341369903681; a provider key is 64 hex characters."
        if is_provider_key "$ARG_ID"; then UUID_SOURCE=key; else UUID_SOURCE=given; fi
    fi
    if [[ -n "$given" ]]; then
        STATION_UUID=$given
        if [[ -n "$existing" && "$existing" != "$given" ]]; then
            local bak
            bak="$UUID_FILE.replaced-$(date -u +%Y%m%d%H%M%S)"
            cp -p "$UUID_FILE" "$bak"
            warn "This station used UUID $existing; it now uses $given. The old one is saved in $bak"
        fi
    elif [[ -n "$existing" ]]; then
        STATION_UUID=$existing; UUID_SOURCE=existing
    else
        STATION_UUID=$(normalize_id "$(cat /proc/sys/kernel/random/uuid)") || die "could not create a UUID"
        UUID_SOURCE=new
    fi
}

write_uuid() {
    local tmp="$UUID_FILE.tmp.$$"
    printf '%s\n' "$STATION_UUID" >"$tmp"
    chmod 0644 "$tmp"
    mv -f "$tmp" "$UUID_FILE"
}

# ---- Beast input
INPUT_HOST=""; INPUT_PORT=""; INPUT_TYPE="dump1090"
choose_input() {
    local hp="" byte
    if [[ -n "$ARG_INPUT" ]]; then
        valid_hostport "$ARG_INPUT" || die "--input must be HOST:PORT, e.g. 127.0.0.1:30005 (got: $ARG_INPUT)"
        hp=$ARG_INPUT
    elif [[ -n "$O_INPUT_HOST" && -n "$O_INPUT_PORT" ]]; then
        hp="$O_INPUT_HOST:$O_INPUT_PORT"; INPUT_TYPE=${O_INPUT_TYPE:-dump1090}
    elif [[ $(hostname) == radarcape ]] || pgrep -x rcd >/dev/null 2>&1; then
        hp="127.0.0.1:10003"; INPUT_TYPE="radarcape_gps"
    else
        hp="127.0.0.1:30005"
    fi
    INPUT_HOST=${hp%:*}; INPUT_PORT=${hp##*:}

    if port_open "$INPUT_HOST" "$INPUT_PORT"; then
        byte=$(first_byte "$INPUT_HOST" "$INPUT_PORT" 10)
        if [[ "$byte" == 1a ]]; then
            ok "Beast data found on $INPUT_HOST:$INPUT_PORT"
        elif [[ -z "$byte" ]]; then
            ok "Beast port $INPUT_HOST:$INPUT_PORT is open (no data in 10 s: fine if no aircraft are in range right now)"
        else
            warn "$INPUT_HOST:$INPUT_PORT is open but does not send Beast data (first byte 0x$byte)."
            note "PlaneTrack needs Beast output (dump1090-fa / readsb port 30005), not SBS (30003) or raw (30002)."
            confirm "Use $INPUT_HOST:$INPUT_PORT anyway?" n || die "stopped: no Beast source." "Choose one with --input HOST:PORT."
        fi
        return 0
    fi

    warn "Nothing is listening on $INPUT_HOST:$INPUT_PORT, so there is no Beast data to send yet."
    if [[ -f /etc/fr24feed.ini ]] || svc_active fr24feed; then
        note "Flightradar24 (fr24feed) with its built-in decoder usually does not share Beast on port 30005."
    fi
    if [[ -f /etc/rbfeeder.ini ]] || svc_active rbfeeder; then
        note "RadarBox (rbfeeder) in standalone mode keeps the SDR to itself and does not share Beast data."
    fi
    if svc_active pfclient; then
        note "Plane Finder (pfclient) reads Beast from a decoder; it does not provide port 30005 itself."
    fi
    note "Install a standalone decoder that serves Beast on 30005 (readsb or dump1090-fa), then point"
    note "FR24 / RadarBox / Plane Finder at it. A good guide:"
    note "  https://github.com/wiedehopf/adsb-scripts/wiki/Automatic-installation-for-readsb"
    note "If your decoder runs on another machine, use --input HOST:PORT."
    confirm "Install anyway (the feed starts sending as soon as $INPUT_HOST:$INPUT_PORT appears)?" n \
        || die "stopped: no Beast source on $INPUT_HOST:$INPUT_PORT." \
               "Re-run once your decoder is running, or add --input HOST:PORT (or --yes to install anyway)."
}

# ---- MLAT settings
MLAT_ENABLED="no"; LAT=""; LON=""; ALT=""; STATION_NAME=""
ask_location() {
    local v def_name
    def_name=$(clean_name "$(hostname -s 2>/dev/null || hostname)-${STATION_UUID:0:4}") || def_name="station-${STATION_UUID:0:6}"

    LAT=${ARG_LAT:-$O_LAT}; LON=${ARG_LON:-$O_LON}; ALT=${ARG_ALT:-$O_ALT}; STATION_NAME=${ARG_NAME:-$O_NAME}

    # Decide whether MLAT is on.
    if [[ "$ARG_MLAT" == no ]]; then MLAT_ENABLED=no; return 0; fi
    if [[ "$ARG_MLAT" == yes ]]; then
        MLAT_ENABLED=yes
    elif [[ $HAVE_TTY == 1 && -z "$ARG_LAT$ARG_LON$ARG_ALT" ]]; then
        printf '\n'
        note "MLAT lets PlaneTrack place aircraft that do not broadcast a position, by comparing"
        note "when nearby receivers hear them. It needs your antenna's exact position (within about 25 m / 80 ft)."
        if confirm "Turn on MLAT?" "$( [[ "$O_MLAT" == no ]] && echo n || echo y )"; then MLAT_ENABLED=yes; else MLAT_ENABLED=no; return 0; fi
    elif [[ -n "$ARG_LAT$ARG_LON$ARG_ALT" ]]; then
        MLAT_ENABLED=yes                       # position given on the command line
    elif [[ "$O_MLAT" == no ]]; then
        MLAT_ENABLED=no; return 0              # turned off earlier: keep it off
    elif [[ -n "$LAT" && -n "$LON" && -n "$ALT" ]]; then
        MLAT_ENABLED=yes                       # saved position from the last install
    else
        die "MLAT needs your antenna position, and there is no terminal to ask for it." \
            "Add it to the command, for example:" \
            "  curl -sSL $SITE/install.sh | sudo bash -s -- --lat 51.47002 --lon -0.45429 --alt 25 --name my-station" \
            "or set up the Beast feed only with --no-mlat."
    fi

    if [[ $HAVE_TTY == 1 ]]; then
        while true; do
            v=$(ask "Antenna latitude, decimal degrees (e.g. 34.05223)" "$LAT")
            if v=$(clean_lat "$v"); then
                if ! coord_precise "$v"; then
                    warn "$v has few decimals; MLAT needs about 5 (e.g. 34.05223)."
                    confirm "Keep $v?" n || continue
                fi
                LAT=$v; break
            fi
            warn "enter a number between -90 and 90"
        done
        while true; do
            v=$(ask "Antenna longitude, decimal degrees (e.g. -118.24368, west is negative)" "$LON")
            if v=$(clean_lon "$v"); then
                if ! coord_precise "$v"; then
                    warn "$v has few decimals; MLAT needs about 5 (e.g. -118.24368)."
                    confirm "Keep $v?" n || continue
                fi
                LON=$v; break
            fi
            warn "enter a number between -180 and 180"
        done
        while true; do
            v=$(ask "Antenna altitude above sea level in meters (or add ft, e.g. 120 or 394ft)" "$ALT")
            if v=$(clean_alt "$v"); then ALT=$v; break; fi
            warn "enter a height like 120 (meters) or 394ft"
        done
        while true; do
            v=$(ask "Station name (letters, digits, - and _)" "${STATION_NAME:-$def_name}")
            if v=$(clean_name "$v"); then STATION_NAME=$v; break; fi
            warn "use letters, digits, - and _"
        done
    else
        LAT=$(clean_lat "$LAT") || die "latitude \"$LAT\" is not valid (decimal degrees, -90 to 90)"
        LON=$(clean_lon "$LON") || die "longitude \"$LON\" is not valid (decimal degrees, -180 to 180)"
        ALT=$(clean_alt "$ALT") || die "altitude \"$ALT\" is not valid (meters, or add ft)"
        STATION_NAME=$(clean_name "${STATION_NAME:-$def_name}") || STATION_NAME=$def_name
        if ! coord_precise "$LAT" || ! coord_precise "$LON"; then
            warn "latitude/longitude have few decimals; MLAT needs your position within about 25 m (5 decimals)."
        fi
    fi
    if awk -v a="$LAT" -v o="$LON" 'BEGIN { exit !((a < 0.1 && a > -0.1) && (o < 0.1 && o > -0.1)) }'; then
        die "latitude/longitude $LAT, $LON is not a real antenna position (mlat-client refuses 0,0)."
    fi
    return 0
}

# MLAT results back into the local decoder, so your own map shows them.
MLAT_RESULTS=""
choose_mlat_results() {
    if [[ -n "${PT_MLAT_RESULTS:-}" ]]; then
        MLAT_RESULTS=$PT_MLAT_RESULTS; [[ "$MLAT_RESULTS" == none ]] && MLAT_RESULTS=""
    elif [[ $O_HAS_RESULTS == 1 ]]; then
        MLAT_RESULTS=$O_RESULTS
    elif port_open 127.0.0.1 30104; then
        MLAT_RESULTS="beast,connect,127.0.0.1:30104"
    fi
    [[ -z "$MLAT_RESULTS" || "$MLAT_RESULTS" =~ ^(beast|basestation|ext_basestation),(connect|listen),[A-Za-z0-9.:_-]+$ ]] \
        || die "MLAT results setting \"$MLAT_RESULTS\" is not valid (example: beast,connect,127.0.0.1:30104)"
}

check_clock() {
    local s
    s=$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)
    if [[ "$s" == no ]]; then
        warn "the system clock is not synchronized (timedatectl). MLAT works best with NTP on (systemd-timesyncd or chrony)."
    fi
}

# ------------------------------------------------------------- packages ---

install_packages() {
    local missing=() p
    for p in "${APT_PACKAGES[@]}"; do
        dpkg-query -W -f='${db:Status-Abbrev}' "$p" 2>/dev/null | grep -q '^ii' || missing+=("$p")
    done
    if ((${#missing[@]} == 0)); then ok "Build tools already installed"; return 0; fi
    export DEBIAN_FRONTEND=noninteractive
    local opts=(-y -q --no-install-recommends -o DPkg::Lock::Timeout=300)
    if run_step "Installing packages: ${missing[*]}" apt-get install "${opts[@]}" "${missing[@]}"; then return 0; fi
    # Package lists may be missing or stale (fresh images): refresh, then retry once.
    run_step "Refreshing package lists (apt-get update)" apt-get update -q \
        || warn "apt-get update reported errors (details in $LOG); trying the install anyway."
    run_step "Installing packages: ${missing[*]}" apt-get install "${opts[@]}" "${missing[@]}" \
        || die_with_log "could not install: ${missing[*]}" \
            "Fix apt first (sudo apt-get update should finish without errors), then run this installer again."
}

ensure_user() {
    if id -u "$SVC_USER" >/dev/null 2>&1; then return 0; fi
    useradd --system --user-group --no-create-home --home-dir "$PREFIX" --shell /usr/sbin/nologin "$SVC_USER" \
        || die "could not create the system user $SVC_USER"
    ok "Created system user $SVC_USER"
}

# ----------------------------------------------------------------- build ---

# fetch_source owner/repo ref dest: GitHub tarball of a pinned commit.
fetch_source() {
    local url="https://github.com/$1/archive/$2.tar.gz"
    rm -rf "$3" "$3.tar.gz"
    mkdir -p "$3"
    curl -fsSL --retry 3 --connect-timeout 20 -o "$3.tar.gz" "$url"
    tar -xzf "$3.tar.gz" --strip-components=1 -C "$3"
    rm -f "$3.tar.gz"
}

build_jobs() {
    local n mem_kb
    n=$(nproc 2>/dev/null || echo 1)
    mem_kb=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)
    if (( mem_kb > 0 && mem_kb < 900000 )); then n=1; fi
    (( n > 4 )) && n=4
    echo "$n"
}

make_readsb() {
    ( cd "$1" && make -j"$2" AIRCRAFT_HASH_BITS=12 DISABLE_INTERACTIVE=yes )
}

make_readsb_no_werror() {
    ( cd "$1" && { make clean >/dev/null 2>&1 || true; } && sed -i 's/ -Werror / /' Makefile \
        && make -j"$2" AIRCRAFT_HASH_BITS=12 DISABLE_INTERACTIVE=yes )
}

readsb_current() {
    [[ -x "$READSB_BIN" ]] && [[ "$(cat "$PREFIX/.readsb-ref" 2>/dev/null)" == "$READSB_REF" ]] \
        && "$READSB_BIN" --version >/dev/null 2>&1
}

build_readsb() {
    if [[ "$FORCE_BUILD" != 1 ]] && readsb_current; then ok "readsb is current (${READSB_REF:0:12})"; return 0; fi
    local src="$SRC_DIR/readsb" jobs
    jobs=$(build_jobs)
    mkdir -p "$SRC_DIR" "$BIN_DIR"
    run_step "Downloading readsb ${READSB_REF:0:12}" fetch_source "$READSB_REPO" "$READSB_REF" "$src" \
        || die_with_log "could not download readsb from github.com" "Check this machine can reach https://github.com and try again."
    if ! run_step "Compiling readsb (1-3 minutes; up to 15 minutes on a Pi Zero)" make_readsb "$src" "$jobs"; then
        run_step "Compiling readsb again with warnings allowed" make_readsb_no_werror "$src" "$jobs" \
            || die_with_log "readsb did not compile"
    fi
    "$src/readsb" --version >>"$LOG" 2>&1 || die_with_log "the new readsb binary does not run"
    install -m 0755 "$src/readsb" "$READSB_BIN.new"
    mv -f "$READSB_BIN.new" "$READSB_BIN"
    printf '%s\n' "$READSB_REF" >"$PREFIX/.readsb-ref"
    rm -rf "$src"
    rmdir "$SRC_DIR" 2>/dev/null || true
    ok "readsb built ($("$READSB_BIN" --version 2>&1 | head -n 1))"
}

venv_install() {
    local src=$1 venv=$2 py pipq=(--no-cache-dir --disable-pip-version-check -q)
    python3 -m venv "$venv"
    py="$venv/bin/python3"
    # setuptools/wheel: not preinstalled in venvs from Python 3.12 on.
    "$py" -m pip install "${pipq[@]}" setuptools wheel
    # asyncore left the standard library in Python 3.12; pyasyncore restores it.
    "$py" -c 'import asyncore' >/dev/null 2>&1 || "$py" -m pip install "${pipq[@]}" pyasyncore
    "$py" -m pip install "${pipq[@]}" --no-build-isolation "$src"
    "$venv/bin/mlat-client" --help >/dev/null
}

mlat_current() {
    [[ -x "$VENV/bin/mlat-client" ]] && [[ "$(cat "$PREFIX/.mlat-ref" 2>/dev/null)" == "$MLAT_REF" ]] \
        && "$VENV/bin/mlat-client" --help >/dev/null 2>&1
}

build_mlat() {
    if [[ "$FORCE_BUILD" != 1 ]] && mlat_current; then ok "mlat-client is current (${MLAT_REF:0:12})"; return 0; fi
    local src="$SRC_DIR/mlat-client"
    mkdir -p "$SRC_DIR"
    run_step "Downloading mlat-client ${MLAT_REF:0:12}" fetch_source "$MLAT_REPO" "$MLAT_REF" "$src" \
        || die_with_log "could not download mlat-client from github.com" "Check this machine can reach https://github.com and try again."
    # A venv cannot be moved after creation, so build in place and keep the old one aside.
    rm -rf "$VENV.previous"
    [[ -d "$VENV" ]] && mv "$VENV" "$VENV.previous"
    if run_step "Building mlat-client in $VENV (Python venv; needs pypi.org)" venv_install "$src" "$VENV"; then
        rm -rf "$VENV.previous" "$src"
        rmdir "$SRC_DIR" 2>/dev/null || true
        printf '%s\n' "$MLAT_REF" >"$PREFIX/.mlat-ref"
        ok "mlat-client built"
    else
        rm -rf "$VENV"
        [[ -d "$VENV.previous" ]] && mv "$VENV.previous" "$VENV"
        die_with_log "mlat-client did not build (any previous version was put back)." \
            "To set up the Beast feed without MLAT, run the installer again with --no-mlat."
    fi
}

# ---------------------------------------------------------------- config ---

write_config() {
    local tmp="$CONFIG_FILE.tmp.$$"
    cat >"$tmp" <<EOF
# PlaneTrack feeder settings, written by the PlaneTrack feeder installer $PT_SCRIPT_VERSION on $(date -u +%Y-%m-%d).
# After editing: sudo systemctl restart planetrack-feed planetrack-mlat
# Or run the installer again: it asks again, with these values as defaults.

# Beast source (your decoder)
INPUT_HOST="$INPUT_HOST"
INPUT_PORT="$INPUT_PORT"
INPUT_TYPE="$INPUT_TYPE"

# MLAT (planetrack-mlat.service). Position in decimal degrees, altitude in meters above sea level.
MLAT_ENABLED="$MLAT_ENABLED"
LAT="$LAT"
LON="$LON"
ALT="$ALT"
STATION_NAME="$STATION_NAME"
# Set to yes to hide the station name and position from public MLAT views.
MLAT_PRIVACY="${O_PRIVACY:-no}"
# Where mlat-client sends MLAT positions back to (your own decoder's Beast input); empty = nowhere.
MLAT_RESULTS="$MLAT_RESULTS"

# PlaneTrack servers
FEED_HOST="$FEED_HOST"
FEED_PORT="$FEED_PORT"
MLAT_SERVER="$MLAT_SERVER"

# Extra readsb options for the feed (advanced; normally empty)
FEED_EXTRA_ARGS="$O_EXTRA"

UUID_FILE="$UUID_FILE"
EOF
    # It holds the antenna position: readable by root and the service user only.
    if chown "root:$SVC_USER" "$tmp" 2>/dev/null; then chmod 0640 "$tmp"; else chmod 0644 "$tmp"; fi
    mv -f "$tmp" "$CONFIG_FILE"
}

write_runners() {
    mkdir -p "$BIN_DIR"
    cat >"$BIN_DIR/planetrack-feed-run" <<EOF
#!/bin/bash
# Started by planetrack-feed.service. Settings: $CONFIG_FILE
# shellcheck source=/dev/null
. "$CONFIG_FILE" || { echo "ERROR: cannot read $CONFIG_FILE"; exit 64; }
if [[ ! -r "\$UUID_FILE" ]] || ! grep -Eq '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\$' "\$UUID_FILE"; then
    echo "ERROR: station UUID file \$UUID_FILE is missing, unreadable or invalid; run the PlaneTrack installer again."
    exit 64
fi
args=(--net --net-only --quiet
    --uuid-file="\$UUID_FILE"
    --net-connector "\${INPUT_HOST},\${INPUT_PORT},beast_in,silent_fail"
    --net-connector "\${FEED_HOST},\${FEED_PORT},beast_reduce_plus_out"
    --net-beast-reduce-interval 0.5 --net-heartbeat 60 --net-ro-size 1280 --net-ro-interval 0.2
    --net-ri-port 0 --net-ro-port 0 --net-sbs-port 0 --net-bi-port 0 --net-bo-port 0)
if [[ -n "\${LAT:-}" && -n "\${LON:-}" ]]; then args+=(--lat "\$LAT" --lon "\$LON"); fi
# shellcheck disable=SC2206
extra=(\${FEED_EXTRA_ARGS:-})
exec "$READSB_BIN" "\${args[@]}" "\${extra[@]}"
EOF
    cat >"$BIN_DIR/planetrack-mlat-run" <<EOF
#!/bin/bash
# Started by planetrack-mlat.service. Settings: $CONFIG_FILE
# shellcheck source=/dev/null
. "$CONFIG_FILE" || { echo "ERROR: cannot read $CONFIG_FILE"; exit 64; }
if [[ "\${MLAT_ENABLED:-no}" != yes ]]; then
    echo "MLAT is turned off (MLAT_ENABLED in $CONFIG_FILE). Run the PlaneTrack installer again to turn it on."
    exit 64
fi
for v in LAT LON ALT STATION_NAME; do
    if [[ -z "\${!v:-}" ]]; then echo "ERROR: \$v is empty in $CONFIG_FILE; run the PlaneTrack installer again."; exit 64; fi
done
if [[ ! -r "\$UUID_FILE" ]]; then echo "ERROR: station UUID file \$UUID_FILE is missing; run the PlaneTrack installer again."; exit 64; fi
args=(--input-type "\${INPUT_TYPE:-dump1090}" --no-udp
    --input-connect "\${INPUT_HOST}:\${INPUT_PORT}"
    --server "\$MLAT_SERVER"
    --user "\$STATION_NAME"
    --lat "\$LAT" --lon "\$LON" --alt "\$ALT"
    --uuid-file "\$UUID_FILE")
if [[ "\${MLAT_PRIVACY:-no}" == yes ]]; then args+=(--privacy); fi
if [[ -n "\${MLAT_RESULTS:-}" ]]; then args+=(--results "\$MLAT_RESULTS"); fi
exec "$VENV/bin/mlat-client" "\${args[@]}"
EOF
    chmod 0755 "$BIN_DIR/planetrack-feed-run" "$BIN_DIR/planetrack-mlat-run"
}

write_unit() { # name description runner
    local hardening=""
    # Sandboxing needs mount namespaces, which unprivileged containers (LXC, rootless podman) often lack.
    # PT_FORCE_SANDBOX=1 (testing only, deliberately not in --help) keeps it inside a container,
    # to prove the directives work in a privileged test container.
    if ! in_container || [[ "${PT_FORCE_SANDBOX:-0}" == 1 ]]; then
        hardening=$'NoNewPrivileges=yes\nProtectSystem=strict\nProtectHome=yes\nPrivateTmp=yes\nPrivateDevices=yes'
    fi
    cat >"$UNIT_DIR/$1.service.tmp" <<EOF
# Installed by the PlaneTrack feeder installer $PT_SCRIPT_VERSION ($SITE/install.sh). Settings: $CONFIG_FILE
[Unit]
Description=$2
Documentation=$SITE/feed.html
Wants=network-online.target
After=network-online.target readsb.service dump1090-fa.service
StartLimitIntervalSec=0

[Service]
Type=simple
User=$SVC_USER
Group=$SVC_USER
ExecStart=$BIN_DIR/$3
Restart=always
RestartSec=30
# exit 64 = a settings problem the runner already explained in the journal; do not loop
RestartPreventExitStatus=64
SyslogIdentifier=$1
$hardening

[Install]
WantedBy=multi-user.target
EOF
    mv -f "$UNIT_DIR/$1.service.tmp" "$UNIT_DIR/$1.service"
}

# The standalone update.sh / uninstall.sh are embedded here so they exist on
# disk after a "curl | bash" install. Keep them in sync with tools/embed.py.
write_helpers() {
    cat >"$PREFIX/update.sh" <<'PT_EMBED_UPDATE'
#!/usr/bin/env bash
#
# PlaneTrack feeder update. Same as:
#   curl -sSL https://planetrack.ai/install.sh | sudo bash -s -- --update
# It downloads the latest PlaneTrack feeder installer and runs it in update mode:
# same settings and station UUID, rebuilds readsb / mlat-client only when their
# pinned versions changed, rewrites and restarts the services.
#
#   sudo bash /usr/local/share/planetrack/update.sh [--reinstall]
#
# Options are passed on to the installer (--reinstall forces a rebuild).
# MIT License, Copyright (c) 2026 PlaneTrack.ai (full text: header of https://planetrack.ai/install.sh)

set -euo pipefail

URL="${PT_INSTALL_URL:-https://planetrack.ai/install.sh}"
CONFIG_FILE="${PT_CONFIG_FILE:-/etc/default/planetrack}"

if [[ $(id -u) != 0 ]]; then
    echo "ERROR: run with sudo: sudo bash $0" >&2
    exit 1
fi
if [[ ! -r "$CONFIG_FILE" ]]; then
    echo "ERROR: the PlaneTrack feeder is not installed here ($CONFIG_FILE is missing)." >&2
    echo "       Install it with: curl -sSL https://planetrack.ai/install.sh | sudo bash" >&2
    exit 1
fi

tmp=$(mktemp /tmp/planetrack-install.XXXXXX)
trap 'rm -f "$tmp"' EXIT

echo "==> Downloading the latest PlaneTrack feeder installer from $URL"
if ! curl -fsSL --retry 3 --connect-timeout 20 -o "$tmp" "$URL"; then
    echo "ERROR: could not download $URL. Check the network and try again." >&2
    exit 1
fi
if ! head -n 1 "$tmp" | grep -q '^#!.*bash' || ! tail -n 1 "$tmp" | grep -q '^# PT_INSTALL_SH_END'; then
    echo "ERROR: $URL did not return the PlaneTrack feeder installer (download incomplete?)." >&2
    exit 1
fi

bash "$tmp" --update "$@"
PT_EMBED_UPDATE
    cat >"$PREFIX/uninstall.sh" <<'PT_EMBED_UNINSTALL'
#!/usr/bin/env bash
#
# PlaneTrack feeder uninstall: stops and removes planetrack-feed and
# planetrack-mlat, the "planetrack" system user, the settings and the built
# programs. The station UUID is kept (a later install reuses it, so the station
# keeps its identity and account link) unless you add --purge.
#
#   sudo bash /usr/local/share/planetrack/uninstall.sh [--purge]
#
# MIT License, Copyright (c) 2026 PlaneTrack.ai (full text: header of https://planetrack.ai/install.sh)

set -uo pipefail

PREFIX="${PT_PREFIX:-/usr/local/share/planetrack}"
CONFIG_FILE="${PT_CONFIG_FILE:-/etc/default/planetrack}"
UNIT_DIR="${PT_UNIT_DIR:-/etc/systemd/system}"
SVC_USER="planetrack"
UUID_FILE="$PREFIX/planetrack-uuid"
PURGE=no

for a in "$@"; do
    case "$a" in
        --purge) PURGE=yes ;;
        -h|--help) sed -n '2,10p' "$0" 2>/dev/null || echo "usage: uninstall.sh [--purge]"; exit 0 ;;
        *) echo "ERROR: unknown option $a (only --purge is supported)" >&2; exit 1 ;;
    esac
done

if [[ $(id -u) != 0 ]]; then
    echo "ERROR: run with sudo: sudo bash $0" >&2
    exit 1
fi

problems=0
echo "==> Stopping and removing the PlaneTrack feeder services"
for svc in planetrack-mlat planetrack-feed; do
    systemctl disable --now "$svc.service" >/dev/null 2>&1 || true
    if systemctl is-active --quiet "$svc.service" 2>/dev/null; then
        echo "WARNING: $svc is still running" >&2; problems=1
    fi
    rm -f "$UNIT_DIR/$svc.service"
done
systemctl daemon-reload || true
systemctl reset-failed planetrack-feed.service planetrack-mlat.service >/dev/null 2>&1 || true

uuid=""
if [[ -r "$UUID_FILE" ]]; then uuid=$(head -n 1 "$UUID_FILE"); fi

echo "==> Removing files"
keep=""
if [[ "$PURGE" != yes && -n "$uuid" ]]; then
    keep=$(mktemp /tmp/planetrack-uuid.XXXXXX)
    cp -p "$UUID_FILE" "$keep"
fi
rm -rf "$PREFIX"
rm -f "$CONFIG_FILE"
if [[ -n "$keep" ]]; then
    mkdir -p "$PREFIX"
    install -m 0644 "$keep" "$UUID_FILE"
    rm -f "$keep"
fi

if id -u "$SVC_USER" >/dev/null 2>&1; then
    echo "==> Removing system user $SVC_USER"
    userdel "$SVC_USER" >/dev/null 2>&1 || { echo "WARNING: could not remove user $SVC_USER" >&2; problems=1; }
fi
if getent group "$SVC_USER" >/dev/null 2>&1; then
    groupdel "$SVC_USER" >/dev/null 2>&1 || true
fi

echo
echo "The PlaneTrack feeder has been removed."
if [[ -n "$keep" ]]; then
    echo "Your station UUID was kept in $UUID_FILE ($uuid)."
    echo "Installing again reuses it. To delete it too: sudo rm -rf $PREFIX"
elif [[ "$PURGE" == yes && -n "$uuid" ]]; then
    echo "The station UUID ($uuid) was deleted as well."
fi
echo "Build packages that were installed with apt (gcc, make, libzstd-dev, python3-dev, ...) were left in place."
exit "$problems"
PT_EMBED_UNINSTALL
    chmod 0755 "$PREFIX/update.sh" "$PREFIX/uninstall.sh"
}

# The SBS uploader from the old install.sh (planetrack-feeder.service) would make
# the same receiver feed twice: stop and disable it. Its unit file carries the
# provider key in plain text (world-readable), so it is removed too when it is
# ours; the program files in /opt/planetrack are left alone.
retire_old_uploader() {
    local unit=planetrack-feeder.service ufs as file=/etc/systemd/system/planetrack-feeder.service
    ufs=$(systemctl show -p UnitFileState --value "$unit" 2>/dev/null || true)
    as=$(systemctl show -p ActiveState --value "$unit" 2>/dev/null || true)
    if [[ "$ufs" == enabled* || "$as" == active || "$as" == activating || "$as" == reloading ]]; then
        systemctl disable --now "$unit" >/dev/null 2>&1 || true
        ok "Replaced the older PlaneTrack uploader (planetrack-feeder.service is stopped and disabled); to delete its files: sudo rm -rf /opt/planetrack"
    fi
    if [[ -f "$file" ]] && grep -q "planetrack_feeder.py" "$file" 2>/dev/null; then
        systemctl disable "$unit" >/dev/null 2>&1 || true
        rm -f "$file"
        systemctl daemon-reload >/dev/null 2>&1 || true
        ok "Removed the older uploader's service file (it held your provider key in plain text)"
    fi
}

# ------------------------------------------------------------- services ---

# peer_connected HOST PORT: is there an established TCP connection to HOST:PORT?
# (Matched by address, not by process: ss -p needs ptrace rights that some containers lack.)
peer_connected() {
    local addrs ip peers
    if [[ $1 =~ ^[0-9.]+$ ]]; then addrs=$1; else addrs=$(getent ahosts "$1" 2>/dev/null | awk '{print $1}' | sort -u); fi
    [[ -n "$addrs" ]] || return 1
    peers=$(ss -Htn state established 2>/dev/null | awk '{print $4}')
    for ip in $addrs; do
        if grep -qxF -e "$ip:$2" -e "[$ip]:$2" -e "[::ffff:$ip]:$2" <<<"$peers"; then return 0; fi
    done
    return 1
}

start_services() {
    systemctl daemon-reload
    run_step "Starting planetrack-feed" systemctl enable planetrack-feed.service \
        || die_with_log "could not enable planetrack-feed"
    systemctl restart planetrack-feed.service || true
    if [[ "$MLAT_ENABLED" == yes ]]; then
        run_step "Starting planetrack-mlat" systemctl enable planetrack-mlat.service \
            || die_with_log "could not enable planetrack-mlat"
        systemctl restart planetrack-mlat.service || true
    else
        systemctl disable --now planetrack-mlat.service >/dev/null 2>&1 || true
    fi

    sleep 5
    local s
    for s in planetrack-feed $([[ "$MLAT_ENABLED" == yes ]] && echo planetrack-mlat); do
        if ! svc_active "$s"; then
            printf '\n' >&2
            journalctl -u "$s" -n 20 --no-pager >&2 2>/dev/null || true
            die "$s did not start (its last log lines are above)." "Check with: sudo systemctl status $s"
        fi
    done
    ok "Services running"

    # Are we actually connected? DNS, firewalls and outbound port blocks show up here.
    CONNECTED_FEED=0; CONNECTED_MLAT=0
    local feed_port=${FEED_PORT} mlat_port=${MLAT_SERVER##*:}
    if command -v ss >/dev/null 2>&1; then
        for _ in $(seq 1 15); do
            peer_connected "$FEED_HOST" "$feed_port" && CONNECTED_FEED=1
            if [[ "$MLAT_ENABLED" != yes ]] || peer_connected "${MLAT_SERVER%:*}" "$mlat_port"; then CONNECTED_MLAT=1; fi
            [[ $CONNECTED_FEED == 1 && $CONNECTED_MLAT == 1 ]] && break
            sleep 2
        done
        if [[ $CONNECTED_FEED == 1 ]]; then ok "Connected to $FEED_HOST:$feed_port"; else
            warn "no connection to $FEED_HOST:$feed_port yet."
            note "Check that this network allows outgoing TCP to port $feed_port, then: sudo journalctl -u planetrack-feed -n 30"
        fi
        if [[ "$MLAT_ENABLED" == yes ]]; then
            if [[ $CONNECTED_MLAT == 1 ]]; then ok "Connected to $MLAT_SERVER"; else
                warn "no MLAT connection to $MLAT_SERVER yet."
                note "Check outgoing TCP to port $mlat_port, then: sudo journalctl -u planetrack-mlat -n 30"
            fi
        fi
    fi
}

summary() {
    local claim="$SITE/myip?uuid=$STATION_UUID"
    printf '\n%s------------------------------------------------------------------%s\n' "$C_GRN" "$C_OFF"
    printf '%s PlaneTrack feeder is installed%s\n' "$C_BLD" "$C_OFF"
    printf '%s------------------------------------------------------------------%s\n\n' "$C_GRN" "$C_OFF"
    printf '  Station UUID:  %s%s%s\n' "$C_BLD" "$STATION_UUID" "$C_OFF"
    printf '  Claim link:    %s\n' "$claim"
    if [[ "$UUID_SOURCE" == key ]]; then
        note "This UUID comes from your provider key, so it should already count for your account."
        note "Open the link to check: it shows whether this receiver is feeding and linked."
    else
        note "Open the claim link while signed in to PlaneTrack to link this receiver to your"
        note "account (Premium is free while you feed). It also shows whether it is feeding."
    fi
    printf '\n  Feeding:       %s:%s -> %s:%s\n' "$INPUT_HOST" "$INPUT_PORT" "$FEED_HOST" "$FEED_PORT"
    if [[ "$MLAT_ENABLED" == yes ]]; then
        printf '  MLAT:          on, station "%s" at %s, %s, %s m\n' "$STATION_NAME" "$LAT" "$LON" "$ALT"
    else
        printf '  MLAT:          off (run the installer again to turn it on)\n'
    fi
    cat <<EOF

  Check status:  sudo systemctl status planetrack-feed planetrack-mlat
  Logs:          sudo journalctl -u planetrack-feed -u planetrack-mlat -n 50
  Connections:   ss -tn | grep -E ':(30004|31090) '
  Settings:      $CONFIG_FILE (then: sudo systemctl restart planetrack-feed planetrack-mlat)
  Update:        curl -sSL $SITE/install.sh | sudo bash -s -- --update   (or: sudo bash $PREFIX/update.sh)
  Uninstall:     sudo bash $PREFIX/uninstall.sh   (keeps the station UUID; add --purge to delete it)

EOF
}

# ------------------------------------------------------------------ main ---

main() {
    set -Eeuo pipefail
    trap 'on_unexpected_error $? $LINENO "$BASH_COMMAND"' ERR
    parse_args "$@"
    detect_tty

    printf '%sPlaneTrack feeder installer%s %s (Beast + MLAT)\n\n' "$C_BLD" "$C_OFF" "$PT_SCRIPT_VERSION"
    check_apt
    check_system
    mkdir -p "$PREFIX"
    chmod 0755 "$PREFIX"
    if [[ -f "$LOG" ]] && (( $(stat -c %s "$LOG" 2>/dev/null || echo 0) > 2000000 )); then
        tail -n 3000 "$LOG" >"$LOG.tmp" && mv -f "$LOG.tmp" "$LOG"
    fi
    log "=== PlaneTrack feeder installer $PT_SCRIPT_VERSION mode=$MODE on $OS_NAME $(uname -m)"
    load_old_config

    if [[ "$MODE" == update ]]; then
        [[ $OLD_CONFIG == 1 ]] || die "the PlaneTrack feeder is not installed here ($CONFIG_FILE is missing)." \
            "Install it with: curl -sSL $SITE/install.sh | sudo bash"
        HAVE_TTY=0
        [[ -n "$ARG_MLAT" ]] || ARG_MLAT=${O_MLAT:-no}
        PT_YES=1
    else
        detect_environment
    fi

    FEED_HOST=${PT_FEED_HOST:-${O_FEED_HOST:-$DEFAULT_FEED_HOST}}
    FEED_PORT=${PT_FEED_PORT:-${O_FEED_PORT:-$DEFAULT_FEED_PORT}}
    MLAT_SERVER=${PT_MLAT_SERVER:-${O_MLAT_SERVER:-$DEFAULT_MLAT_SERVER}}
    valid_hostport "$FEED_HOST:$FEED_PORT" || die "feed server \"$FEED_HOST:$FEED_PORT\" is not HOST:PORT"
    valid_hostport "$MLAT_SERVER" || die "MLAT server \"$MLAT_SERVER\" is not HOST:PORT"

    # Questions first, then the long part runs unattended.
    resolve_uuid
    case "$UUID_SOURCE" in
        existing) ok "Station UUID $STATION_UUID (reused from $UUID_FILE)" ;;
        new) ok "Station UUID $STATION_UUID (new)" ;;
        key) ok "Station UUID $STATION_UUID (from your provider key)" ;;
        given) ok "Station UUID $STATION_UUID" ;;
    esac
    if [[ "$MODE" == update && "$UUID_SOURCE" == new ]]; then
        warn "$UUID_FILE was missing, so this station got a NEW UUID. If you had linked the old one, link this one at the claim link below."
    fi
    choose_input
    ask_location
    if [[ "$MLAT_ENABLED" == yes ]]; then choose_mlat_results; check_clock; else MLAT_RESULTS=${O_RESULTS:-}; fi
    if ! getent hosts "$FEED_HOST" >/dev/null 2>&1; then
        warn "$FEED_HOST does not resolve right now (DNS). The feed will keep retrying."
    fi

    printf '\n'
    install_packages
    ensure_user
    build_readsb
    if [[ "$MLAT_ENABLED" == yes ]]; then build_mlat; fi

    write_uuid
    write_config
    write_runners
    write_unit planetrack-feed "PlaneTrack Beast feed (readsb, network only)" planetrack-feed-run
    write_unit planetrack-mlat "PlaneTrack MLAT client" planetrack-mlat-run
    write_helpers
    ok "Settings saved in $CONFIG_FILE"
    retire_old_uploader
    start_services
    log "=== done: uuid=$STATION_UUID mlat=$MLAT_ENABLED input=$INPUT_HOST:$INPUT_PORT"
    summary
}

if [[ "${PT_SOURCE_ONLY:-0}" != 1 ]]; then
    main "$@"
fi
# PT_INSTALL_SH_END (update.sh checks for this line to reject incomplete downloads)
