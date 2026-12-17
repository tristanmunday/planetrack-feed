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
