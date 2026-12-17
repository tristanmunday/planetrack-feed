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
