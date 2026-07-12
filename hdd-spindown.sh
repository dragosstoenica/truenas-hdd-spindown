#!/usr/bin/env bash
#
# hdd-spindown.sh — idle-based HDD spindown daemon for TrueNAS SCALE.
#
# Why this exists: some drives ignore the TrueNAS UI "HDD Standby" timer, so we
# drive spindown ourselves with `hdparm -y` after a configurable idle period.
# It also maintains ${STANDBY_FILE} (the list of currently-sleeping disks) which
# the middleware anti-wake patch reads so SMART/temperature polling won't wake
# a disk we've put to sleep.
#
# Idle is detected purely from /proc/diskstats (an in-memory kernel counter) so
# checking activity NEVER touches — and never wakes — a drive.
#
# Runs as root (started from bootstrap.sh via systemd-run). Logs to journald
# (stdout) and appends one JSON line per sleep/wake transition to events.log.
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF="${SCRIPT_DIR}/hdd-spindown.conf"

# ---- defaults (overridden by hdd-spindown.conf) ----
IDLE_TIMEOUT_MIN=20
POLL_INTERVAL_SEC=60
EXCLUDE_DISKS=""
ENABLE_SPINDOWN=1
STANDBY_FILE="/var/run/middleware/standby_disks"
# ----------------------------------------------------

[ -r "$CONF" ] && . "$CONF"

EVENTS_LOG="${SCRIPT_DIR}/events.log"
HDPARM="$(command -v hdparm || echo /usr/sbin/hdparm)"
IDLE_TIMEOUT_SEC=$(( IDLE_TIMEOUT_MIN * 60 ))

declare -A LAST_IO      # disk -> last (reads_completed + writes_completed)
declare -A LAST_ACTIVE  # disk -> epoch seconds of last observed activity
declare -A ASLEEP       # disk -> 1 if we consider it spun down, else 0
declare -A POOL         # disk -> zpool name (best effort, for logging)

ts_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }
now()    { date +%s; }
log()    { echo "[$(ts_utc)] $*"; }   # -> journald via stdout

emit_event() {  # disk event idle_min power_state
    printf '{"ts":"%s","disk":"%s","event":"%s","idle_min":%s,"pool":"%s","power_state":"%s"}\n' \
        "$(ts_utc)" "$1" "$2" "$3" "${POOL[$1]:-unknown}" "$4" >> "$EVENTS_LOG" 2>/dev/null || true
}

# Best-effort disk -> pool map (for nicer logs). Uses cached ZFS state; no disk I/O.
build_pool_map() {
    POOL=()
    local p dev base
    for p in $(zpool list -H -o name 2>/dev/null); do
        while read -r dev; do
            dev="$(basename "$dev")"
            base="$(lsblk -no pkname "/dev/$dev" 2>/dev/null | head -1)"
            [ -z "$base" ] && base="$dev"
            POOL[$base]="$p"
        done < <(zpool status -LP "$p" 2>/dev/null | grep -oE '/dev/[a-z0-9]+')
    done
}

# Every rotational whole-disk (auto-excludes SSDs, NVMe, zvols), minus EXCLUDE_DISKS.
target_disks() {
    local d name
    for d in /sys/block/*; do
        name="$(basename "$d")"
        [ -r "$d/queue/rotational" ] || continue
        [ "$(cat "$d/queue/rotational" 2>/dev/null)" = "1" ] || continue
        case "$name" in
            sd*) ;;                     # SATA/SAS spinning disks
            *)   continue ;;
        esac
        case " $EXCLUDE_DISKS " in *" $name "*) continue ;; esac
        echo "$name"
    done
}

# reads_completed + writes_completed for a disk; -1 if the disk isn't present.
read_io() {
    awk -v d="$1" '$3==d {print $4 + $8; f=1} END{if(!f) print -1}' /proc/diskstats
}

# CHECK POWER MODE — does NOT spin the drive up. -> standby|active|unknown
power_state() {
    case "$("$HDPARM" -C "/dev/$1" 2>/dev/null | tr '[:upper:]' '[:lower:]')" in
        *standby*)        echo standby ;;
        *active*|*idle*)  echo active  ;;
        *)                echo unknown ;;
    esac
}

# Atomically rewrite STANDBY_FILE from the current ASLEEP set:
# sorted, comma-joined, no trailing newline — exactly what disk_class.temp() parses.
write_standby_file() {
    local k list=()
    for k in "${!ASLEEP[@]}"; do [ "${ASLEEP[$k]}" = "1" ] && list+=("$k"); done
    local joined=""
    [ ${#list[@]} -gt 0 ] && joined="$(printf '%s\n' "${list[@]}" | sort | paste -sd, -)"
    local dir tmp
    dir="$(dirname "$STANDBY_FILE")"
    mkdir -p "$dir" 2>/dev/null
    tmp="${STANDBY_FILE}.tmp.$$"
    printf '%s' "$joined" > "$tmp" && mv -f "$tmp" "$STANDBY_FILE"
}

spin_down() {  # disk -> 0 on success
    [ "$ENABLE_SPINDOWN" = "1" ] || { log "spindown disabled (ENABLE_SPINDOWN=0): would sleep $1"; return 1; }
    "$HDPARM" -y "/dev/$1" >/dev/null 2>&1
}

cleanup() { log "hdd-spindown stopping (signal received); leaving standby_disks intact"; exit 0; }
trap cleanup TERM INT

# ---------------------------------------------------------------------------
log "hdd-spindown starting: idle=${IDLE_TIMEOUT_MIN}m poll=${POLL_INTERVAL_SEC}s enable=${ENABLE_SPINDOWN} exclude='${EXCLUDE_DISKS}' hdparm='${HDPARM}'"
[ -x "$HDPARM" ] || log "WARNING: hdparm not found/executable at '$HDPARM' — spindown will fail"

build_pool_map

# Seed state from the ACTUAL current power mode so a restart doesn't drop a disk
# that is genuinely already asleep (which would let middleware wake it).
for d in $(target_disks); do
    LAST_IO[$d]="$(read_io "$d")"
    LAST_ACTIVE[$d]="$(now)"
    if [ "$(power_state "$d")" = "standby" ]; then ASLEEP[$d]=1; else ASLEEP[$d]=0; fi
done
write_standby_file
log "monitoring: $(target_disks | paste -sd' ' -)"

refresh=0
while true; do
    sleep "$POLL_INTERVAL_SEC"
    refresh=$((refresh + 1))
    # Refresh the pool map roughly every 30 polls (cheap, no disk I/O).
    [ $((refresh % 30)) -eq 0 ] && build_pool_map

    for d in $(target_disks); do
        cur="$(read_io "$d")"
        [ "$cur" = "-1" ] && continue                    # disk vanished

        if [ -z "${LAST_IO[$d]+x}" ]; then               # newly appeared disk
            LAST_IO[$d]="$cur"; LAST_ACTIVE[$d]="$(now)"; ASLEEP[$d]=0
            continue
        fi

        if [ "$cur" != "${LAST_IO[$d]}" ]; then
            # --- activity since last poll ---
            LAST_IO[$d]="$cur"
            LAST_ACTIVE[$d]="$(now)"
            if [ "${ASLEEP[$d]}" = "1" ]; then
                ASLEEP[$d]=0
                write_standby_file
                emit_event "$d" wake 0 active
                log "wake: $d (I/O detected)"
            fi
        else
            # --- no activity since last poll ---
            if [ "${ASLEEP[$d]}" != "1" ]; then
                idle=$(( $(now) - ${LAST_ACTIVE[$d]} ))
                if [ "$idle" -ge "$IDLE_TIMEOUT_SEC" ]; then
                    if spin_down "$d"; then
                        ps="$(power_state "$d")"
                        # Re-baseline so the standby command itself isn't read as activity.
                        LAST_IO[$d]="$(read_io "$d")"
                        ASLEEP[$d]=1
                        write_standby_file
                        emit_event "$d" sleep $(( idle / 60 )) "$ps"
                        log "sleep: $d after ${idle}s idle (hdparm state=$ps)"
                    fi
                fi
            fi
        fi
    done
done
