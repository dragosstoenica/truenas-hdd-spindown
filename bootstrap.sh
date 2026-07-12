#!/usr/bin/env bash
#
# bootstrap.sh — POSTINIT entrypoint. Starts the hdd-spindown daemon.
#
# Register once (survives reboots AND upgrades — it lives in the config DB):
#
#   sudo midclt call initshutdownscript.create \
#     '{"type":"COMMAND","command":"/mnt/<pool>/hdd-spindown/bootstrap.sh","when":"POSTINIT","enabled":true,"timeout":120}'
#
# This launches the daemon as a transient systemd unit named `hdd-spindown`, so
# it gets journald logging and automatic restart-on-failure without installing a
# persistent unit file. It deliberately does NOT touch the middleware patch —
# that is applied by hand with apply-patch.sh.
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DAEMON="${SCRIPT_DIR}/hdd-spindown.sh"
UNIT="hdd-spindown"

[ -r "$DAEMON" ] || { echo "hdd-spindown: daemon not found at $DAEMON" >&2; exit 1; }

# Replace any previous instance.
systemctl stop "${UNIT}.service" 2>/dev/null || true

exec systemd-run \
    --unit="$UNIT" \
    --collect \
    --property=Restart=on-failure \
    --property=RestartSec=10 \
    --description="HDD idle spindown daemon" \
    /usr/bin/env bash "$DAEMON"
