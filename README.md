# truenas-hdd-spindown

Make the spinning HDDs in a **TrueNAS SCALE** box actually **sleep** — and stay
asleep.

Two independent pieces that cooperate:

1. **A spindown daemon** (`hdd-spindown.sh`) that spins idle HDDs down with
   `hdparm -y` after a configurable idle timeout — because some drives ignore the
   TrueNAS UI "HDD Standby" setting.
2. **A middleware patch** (`middleware-spindown.patch`) that stops TrueNAS's SMART
   and temperature polling from **waking** disks that are asleep.

They talk through one small file, `/var/run/middleware/standby_disks`: the daemon
writes the list of disks it has put to sleep; the patched middleware reads it and
skips the temperature read (which would otherwise issue an ATA command and spin
the drive back up).

Tested on TrueNAS SCALE **25.10** (Goldeye). The patch targets middleware source
files, so other versions may need a refreshed diff — `apply-patch.sh` detects
drift and refuses rather than corrupting anything.

> ⚠️ **Disclaimer**: this patches TrueNAS system files (in the current boot
> environment only) and issues ATA power commands to your drives. It works for
> me; review the code and use at your own risk. Frequent spin-up/down cycles can
> add wear — that's why the default idle timeout is conservative (20 min).

---

## Install

Clone onto a dataset that lives on an **always-on pool** (SSD/NVMe) — so the
scripts, config, and logs never wake the HDDs being managed, and everything
survives OS upgrades:

```bash
git clone https://github.com/dragosstoenica/truenas-hdd-spindown.git /mnt/apps/truenas-hdd-spindown
```

(If you grabbed a zip instead of cloning: `chmod +x /mnt/apps/truenas-hdd-spindown/*.sh`.)

### 1. Apply the middleware patch

```bash
cd /mnt/apps/truenas-hdd-spindown
sudo ./apply-patch.sh
```

Idempotent and safe: backs up the originals, refuses if the patch doesn't fit the
current middleware source, syntax-checks the result, then restarts `middlewared`.

### 2. Register the daemon to start on boot (POSTINIT)

```bash
sudo midclt call initshutdownscript.create \
  '{"type":"COMMAND","command":"/mnt/apps/truenas-hdd-spindown/bootstrap.sh","when":"POSTINIT","enabled":true,"timeout":120}'
```

(Or UI: **System → Advanced → Init/Shutdown Scripts → Add**, Type *Command*,
When *POST INIT*.)

### 3. Start the daemon now (without rebooting)

```bash
sudo /mnt/apps/truenas-hdd-spindown/bootstrap.sh
```

---

## Disks it manages

Every **rotational** whole-disk is auto-detected
(`/sys/block/*/queue/rotational == 1`). Boot SSDs, NVMe devices, and zvols are
non-rotational and automatically excluded. No device letters are hard-coded, so
it survives `sdX` reshuffles and drive swaps. Add names to `EXCLUDE_DISKS` in
the conf to opt a disk out.

Note: on RAIDZ/mirror pools any read/write hits all members, so a pool's disks
sleep and wake together — expected.

## What the middleware patch changes

Applied under `/usr/lib/python3/dist-packages/middlewared/`:

- **`utils/disks_/disk_class.py`**
  - `smartctl_info()` now runs `smartctl … -n standby`, so SMART reads never spin
    up a sleeping disk.
  - `temp()` skips the `hwmon/temp1_input` read for any disk listed in
    `standby_disks` (that read wakes the drive).
  - `__run_smartctl_cmd_impl()` treats the `-n standby` "device is in low-power
    mode, skipped" exit status as **benign** (no `OSError`, no alert spam).
- **`alert/source/smart.py`** — SMART alert poll interval 90 min → 300 min.
- **`plugins/pool_/dataset_encryption_info.py`** — disables the daily
  (`@periodic(86400)`) encryption key-sync job that touches pools.

The daemon is the single, *dynamic* writer of `standby_disks` (a disk is listed
only while it's truly asleep), so temperature monitoring resumes the moment a
disk wakes up on its own.

---

## Tuning

Edit `hdd-spindown.conf`, then `sudo systemctl restart hdd-spindown`:

| Setting | Default | Meaning |
|---------|---------|---------|
| `IDLE_TIMEOUT_MIN` | `20` | Minutes with no I/O before spindown. |
| `POLL_INTERVAL_SEC` | `60` | How often idleness is sampled. |
| `EXCLUDE_DISKS` | `""` | Space-separated disks to never spin down, e.g. `"sdi"`. |
| `ENABLE_SPINDOWN` | `1` | `0` = monitor + log only (dry run), no `hdparm -y`. |

**Tip:** to watch it work quickly, set `IDLE_TIMEOUT_MIN=2`, restart, observe,
then put it back.

## Watching it

```bash
journalctl -u hdd-spindown -f                      # live daemon log
tail -f /mnt/apps/truenas-hdd-spindown/events.log          # sleep/wake history (JSON lines)
cat /var/run/middleware/standby_disks; echo        # disks middleware believes are asleep
sudo hdparm -C /dev/sda                            # actual power state (does NOT wake it)
```

Each `events.log` line is Grafana/Loki-ready:

```json
{"ts":"2026-07-11T21:05:03Z","disk":"sda","event":"sleep","idle_min":20,"pool":"storage","power_state":"standby"}
```

## Keeping a pool awake on purpose

Working on a pool but idling longer than the timeout? Run `keep-awake.sh` in a
tmux session on the NAS; Ctrl-C releases it:

```bash
./keep-awake.sh                    # help: lists spinning pools + timeout from conf
./keep-awake.sh storage            # poke storage every IDLE_TIMEOUT/2 minutes
./keep-awake.sh storage backup 5   # poke both every 5 minutes
```

Every interval it rewrites a small `.keep-awake` file on the pool (in an
auto-detected writable dataset) and `sync -f`s it, forcing a ZFS transaction
commit — real disk I/O the daemon sees as activity. On Ctrl-C the file is
removed and the pool spins down normally after the idle timeout.

## Checklist: other things that keep HDDs awake

This project only fixes TrueNAS's own SMART/temperature polling. Anything else
that touches a pool still wakes it — go through this list before blaming the
daemon:

- **System dataset on an HDD pool** — it receives constant small writes (logs,
  config, middleware state). Move it to an SSD pool or the boot pool:
  **System → Advanced Settings → Storage → System Dataset Pool**.
- **Apps / ix-applications on an HDD pool** — containers log and write state
  continuously. Keep the apps pool on SSD/NVMe.
- **VM zvols on an HDD pool** — a running VM never lets the pool sleep.
- **Monitoring apps that poll SMART directly** — Scrutiny, netdata, Prometheus
  smartctl exporters etc. bypass the patched middleware and spin drives up.
  Configure them to skip sleeping disks (smartctl's `-n standby` flag) or poll
  rarely; Scrutiny supports this via its collector config.
- **Scheduled S.M.A.R.T. tests** (**Data Protection → S.M.A.R.T. Tests**) — a
  scheduled test wakes the drive by design. Space them out; don't schedule
  hourly shorts.
- **The web UI itself** — opening **Storage** / **Disks** pages triggers disk
  queries. With the patch applied, temperature reads skip disks in standby,
  but unpatched systems wake everything on every page visit.
- **Snapshot / replication / cloud sync / rsync schedules** — each run writes
  (or reads) pool metadata and wakes it. Consolidate them into one nightly
  window rather than spreading them across the day.
- **Clients holding mounts open** — the classic: macOS keeping a Time Machine
  sparsebundle or SMB share mounted all day trickles reads that reset the
  idle timer. Eject/unmount when done (or automate it).
- **`atime` on datasets** — with atime on, even pure *reads* cause metadata
  *writes*. Set `atime=off` on datasets of sleepy pools.
- **Scrubs** wake pools for hours — expected and necessary; just know when
  they're scheduled before wondering why a pool is up at 3 AM.

Diagnose what's actually touching a pool:

```bash
sudo midclt call smb.status LOCKS                  # open files per SMB session
cat /proc/spl/kstat/zfs/<pool>/objset-*            # per-dataset read/write counters (in-memory, safe)
sudo zpool iostat -v <pool> 5                      # live I/O per vdev/disk
```

Watch the objset counters twice a few minutes apart — whichever dataset's
`nread`/`nwritten` moved is your culprit.

---

## Reboots vs. OS upgrades

- **Normal reboot:** nothing to do. The patch persists in the current boot
  environment; the daemon auto-starts via POSTINIT.
- **After a TrueNAS OS upgrade:** the upgrade creates a fresh boot environment
  with **pristine** middleware files — re-apply by hand:

  ```bash
  cd /mnt/apps/truenas-hdd-spindown && sudo ./apply-patch.sh
  ```

  If the upgrade changed the code the patch targets, `apply-patch.sh` refuses
  and shows the mismatch (`--dry-run`). Refresh the diff against the new
  source, then apply again.

## Uninstall / revert

```bash
sudo ./apply-patch.sh --revert                     # restore middleware + restart it
sudo systemctl stop hdd-spindown
sudo midclt call initshutdownscript.query          # find the id ...
sudo midclt call initshutdownscript.delete <id>    # ... then delete it
```

## How idleness is detected (safe by design)

The daemon reads `/proc/diskstats` — an **in-memory** kernel counter of
completed reads/writes. Sampling it never issues a command to any disk, so
checking activity can't wake a drive. Only two things ever touch a disk:
`hdparm -y` (the intended spindown) and `hdparm -C` (CHECK POWER MODE, defined
not to wake the drive).

## License

MIT — see [LICENSE](LICENSE).
