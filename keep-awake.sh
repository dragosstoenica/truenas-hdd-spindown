#!/usr/bin/env bash
#
# keep-awake.sh — hold ZFS spinning-disk pools awake while you work.
#
# Run ON THE NAS (e.g. inside tmux after ssh'ing in); Ctrl-C to release.
# Every INTERVAL minutes it rewrites a small hidden file on each selected pool
# and syncs that filesystem. The forced ZFS transaction commit does real disk
# I/O, so the hdd-spindown daemon's idle timer keeps resetting. On Ctrl-C the
# poke files are removed and the pools spin down normally after the daemon's
# idle timeout.
#
# Usage:
#   keep-awake.sh                     # help: pools + timeout from conf
#   keep-awake.sh <pool> [pool ...]           # poke every IDLE_TIMEOUT/2 min
#   keep-awake.sh <pool> [pool ...] <minutes> # poke at the given interval
#   (pool names and the numeric interval can appear in any order)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Daemon idle timeout from the conf; default poke = half of it.
IDLE_TIMEOUT_MIN=20
CONF="${SCRIPT_DIR}/hdd-spindown.conf"
if [ -r "$CONF" ]; then
    conf_timeout="$(sed -n 's/^IDLE_TIMEOUT_MIN=\([0-9]\+\).*/\1/p' "$CONF" | head -1)"
    [ -n "$conf_timeout" ] && IDLE_TIMEOUT_MIN="$conf_timeout"
fi
DEFAULT_INTERVAL=$(( IDLE_TIMEOUT_MIN / 2 ))
[ "$DEFAULT_INTERVAL" -lt 1 ] && DEFAULT_INTERVAL=1

# Pools whose vdevs include at least one rotational disk.
spinning_pools() {
    local pool dev base rot
    for pool in $(zpool list -H -o name 2>/dev/null); do
        while read -r dev; do
            base="$(lsblk -no pkname "$dev" 2>/dev/null | head -1)"
            [ -z "$base" ] && base="$(basename "$dev")"
            rot="/sys/block/$base/queue/rotational"
            if [ -r "$rot" ] && [ "$(cat "$rot" 2>/dev/null)" = "1" ]; then
                echo "$pool"
                break
            fi
        done < <(zpool status -LP "$pool" 2>/dev/null | grep -oE '/dev/[a-z0-9]+')
    done
}

# Somewhere on the pool we can actually write (pool roots are root-owned).
writable_dir() {
    local mnt="/mnt/$1"
    if [ -w "$mnt" ]; then
        echo "$mnt"
    else
        find "$mnt" -mindepth 1 -maxdepth 2 -type d -writable 2>/dev/null | head -1
    fi
}

ALL_POOLS=($(spinning_pools))

INTERVAL_MIN=""
POOLS=()
for arg in "$@"; do
    case "$arg" in
        *[!0-9]*) POOLS+=("$arg") ;;
        *)        INTERVAL_MIN="$arg" ;;
    esac
done

# No pools named -> help screen.
if [ ${#POOLS[@]} -eq 0 ]; then
    self="$(basename "$0")"
    echo "keep-awake — poke ZFS spinning-disk pools so they don't spin down; Ctrl-C releases."
    echo
    echo "usage: $self <pool> [pool ...] [interval_minutes]"
    echo
    echo "spinning-disk pools on this system:"
    if [ ${#ALL_POOLS[@]} -eq 0 ]; then
        echo "  (none found)"
    else
        for pool in "${ALL_POOLS[@]}"; do
            printf '  %-10s (pokes %s/.keep-awake)\n' "$pool" "$(writable_dir "$pool")"
        done
    fi
    echo
    echo "daemon idle timeout (from $(basename "$CONF")): ${IDLE_TIMEOUT_MIN}m"
    echo "default poke interval: ${DEFAULT_INTERVAL}m (half the timeout)"
    echo
    echo "examples:"
    echo "  $self storage            # keep storage awake, poke every ${DEFAULT_INTERVAL}m"
    echo "  $self storage backup 5   # keep both awake, poke every 5m"
    exit 0
fi

if [ ${#ALL_POOLS[@]} -eq 0 ]; then
    echo "error: no spinning-disk pools found" >&2
    exit 1
fi

for pool in "${POOLS[@]}"; do
    case " ${ALL_POOLS[*]} " in
        *" $pool "*) ;;
        *) echo "error: '$pool' is not a spinning-disk pool (have: ${ALL_POOLS[*]})" >&2
           exit 1 ;;
    esac
done

[ -z "$INTERVAL_MIN" ] && INTERVAL_MIN="$DEFAULT_INTERVAL"
if [ "$INTERVAL_MIN" -lt 1 ]; then
    echo "error: interval must be at least 1 minute" >&2
    exit 1
fi
if [ "$INTERVAL_MIN" -ge "$IDLE_TIMEOUT_MIN" ]; then
    echo "warning: ${INTERVAL_MIN}m interval >= ${IDLE_TIMEOUT_MIN}m idle timeout — disks may spin down between pokes" >&2
fi

declare -A POKE_FILE
for pool in "${POOLS[@]}"; do
    dir="$(writable_dir "$pool")"
    if [ -z "$dir" ]; then
        echo "warning: no writable directory under /mnt/$pool — skipping it" >&2
        continue
    fi
    POKE_FILE[$pool]="$dir/.keep-awake"
done
if [ ${#POKE_FILE[@]} -eq 0 ]; then
    echo "error: nothing pokeable" >&2
    exit 1
fi

release() {
    local pool
    for pool in "${!POKE_FILE[@]}"; do
        rm -f "${POKE_FILE[$pool]}"
    done
    echo
    echo "released — pools spin down ${IDLE_TIMEOUT_MIN}m after last activity"
    exit 0
}
trap release INT TERM

echo "keeping awake: ${!POKE_FILE[*]} (poke every ${INTERVAL_MIN}m) — Ctrl-C to stop"
n=0
while true; do
    for pool in "${!POKE_FILE[@]}"; do
        date +%s > "${POKE_FILE[$pool]}" 2>/dev/null \
            || echo "warning: write failed: ${POKE_FILE[$pool]}" >&2
        sync -f "${POKE_FILE[$pool]}" 2>/dev/null || sync
    done
    n=$((n + 1))
    echo "[$(date '+%H:%M:%S')] poke #$n -> ${!POKE_FILE[*]} — next in ${INTERVAL_MIN}m"
    sleep $(( INTERVAL_MIN * 60 )) &
    wait $!   # interruptible sleep so Ctrl-C reacts immediately
done
