# Embedded Linux OS Optimization & Root-Cause Forensics

Target platform: **Kindle Paperwhite 6 (12th Gen, codename `bellatrix4` / `sangria`)**
- **SoC:** MediaTek dual-core ARMv7l Cortex-A7 (`armv7l`, `armhf` glibc `ld-2.20`)
- **Kernel:** `Linux 5.15.41-lab126 #1 SMP PREEMPT`
- **Init:** Upstart `0.6.6` (important: `.override` files are **not** supported until Upstart 1.3!)
- **RAM / Storage:** `956 MB` RAM (0 swap), `748 MB` ext3 rootfs (`ro`), `487 MB` ext4 `/var/local`, `11.6 GB` userstore (`/mnt/us` FUSE overlay over `/dev/loop/0`)
- **Firmware:** `5.17.1.0.4` (OTA binaries previously parked as `otaupd.bck` / `otav3.bck`)

---

## 1. Forensic Root-Cause Analysis: The Nightly `04:58 AM` Crash Loop

During initial read-only inspection over SSH, three seemingly unrelated anomalies appeared:
1. `/mnt/us/` contained **nine `29 MB` `.core` files (`261 MB`)** (`cmd_<pid>_007-juno_...core`).
2. `/mnt/us/documents/` contained **nine `3.5 MB` `.tgz` + `.txt` crash bundles (~35 MB)**, all stamped between `04:58:12` and `05:02:05` local time on consecutive nights.
3. KOReader's `crash.log` recorded repeated unscheduled sleep wakeups:
   ```text
   12/10/26-00:18:39 INFO  Kindle unscheduled wakeup
   12/10/26-04:58:42 INFO  Kindle unscheduled wakeup
   12/10/26-05:00:43 INFO  Kindle unscheduled wakeup
   ```

### Tracing the Exact Failure Chain
Inspecting `/var/local/system/sph_schedule.xml` revealed the smoking gun:
```xml
<?xml version="1.0"?><SPH_Schedule version="1.0"><i><d>All</d><t>09:58:36</t></i></SPH_Schedule>
```
`09:58:36 UTC` = **`04:58:36 EST` (Ottawa local time)**.

Cross-referencing the Upstart jobs, process states (`ps aux`), and the crash dump syslog exposed the full causal chain:
1. Amazon's **Phone Home Daemon (`phd`)** schedules a daily RTC wake alarm from `sph_schedule.xml` for `04:58:36 EST`.
2. When the Kindle wakes out of deep sleep at `04:58:36`, KOReader is running in standard mode — meaning `volumd` is held in `Tsl` (`SIGSTOP`) to prevent USB unmount races, while Amazon's Java `framework` (`cvm`), `cmd`, and `stackdumpd` remain alive.
3. The phone-home wakeup triggers `cmd` / `cvm` background sync checks. `cvm` queries `com.lab126.volumd` (`userstoreFreeSpace`), hitting a hard 10-second LIPC timeout (`LipcException:err-code=15`), while `cmd` crashes attempting to coordinate with stopped transfer daemons (`tmd`).
4. `stackdumpd` catches the crash, writes a **29 MB core dump** to `/mnt/us/`, archives a **3.5 MB `.tgz` bundle** to `/mnt/us/documents/`, and leaves the device awake across multiple retry ticks — draining battery and leaking ~33 MB of eMMC flash every single night.

### Permanent Fix
- Parked both `phd.conf` and `stackdumpd.conf` in `/etc/upstart-disabled/`.
- Cleared `/var/local/system/sph_schedule.xml` to `<SPH_Schedule version="1.0"/>` and zeroed `/sys/class/rtc/rtc0/wakealarm`.
- Disabled kernel core dumps at boot (`echo "/dev/null" > /proc/sys/kernel/core_pattern` + `ulimit -c 0`).
- Switched KOReader to launch exclusively with `--framework_stop`, shutting down `lab126_gui` / `framework` (`cvm`) / `awesome` / `pillow` cleanly.

---

## 2. Upstart `0.6.6` Dependency-Graph Audit

A common mistake when debloating embedded Linux devices is disabling services by guesswork. Because Upstart `0.6.6` uses an event-driven DAG (`start on ...` / `emits ...`), removing a single intermediate node can deadlock boot indefinitely.

Before parking any job, we extracted the complete dependency graph (`grep -rnE "^(start on|emits)" /etc/upstart/*.conf`) and identified **critical non-obvious hubs that MUST stay untouched**:

| Service | Why It Must NEVER Be Disabled |
|---|---|
| `demd.conf` | `lab126.conf` requires `start on started system_setup_after_shpm and started demd` |
| `dynconfig.conf` | `wi.conf` and `x_prelaunch.conf` require `started dynconfig and started dbus` to emit `x_should_start` |
| `cmd.conf` | Connection Manager Daemon; `kindle.conf` and `wifid` Wi-Fi bringup depend on `started cmd` |
| `contentpack_fonts_dependency.conf` | Emits `contentpack_font_ready`, which `framework.conf` waits on (safe to disable `contentpackd.conf`, NOT this dependency emitter) |
| `powerd`, `wifid`, `volumd`, `deviced`, `dbus`, `lipcd`, `mtp`, `display`, `touch`, `kb`, `filesystems*` | Core hardware, power state, Wi-Fi, userstore, and USB MTP safety net |
| `kmc.conf` | Jailbreak hotfix bridge (`start on framework_ready`) |

### The 43 Verified Leaf Jobs Parked in `/etc/upstart-disabled/`
Every job below was verified to have zero external boot dependents (or dependents exclusively within this same leaf set):

- **Nightly Wakeup & Crash Dumpers (2):** `phd`, `stackdumpd`
- **Telemetry, Metrics & Logging (13):** `battstressd`, `minervad`, `minerva_service`, `minervaproxy`, `fastmetrics`, `clickstream_logging`, `juno-acs-helper`, `dmld`, `perfd`, `acedropboxd`, `ace_eventmgr`, `ace_messaging_service`, `logmgr`
- **Bluetooth, Audio & VoiceView TTS (12):** `btmanagerd`, `acsbtfd`, `audiomgrd`, `playermgr`, `playermgr_limit`, `ivona_ttsd`, `ttsorchestrator`, `asr`, `asr_bt_reboot`, `asr_bt_userstore`, `asr_setup`, `xasr` *(Note: `wmt.conf` starts on `starting acsbtfd or starting wifim`, so Wi-Fi bringup via `wifim` remains unaffected)*
- **Amazon Store, Sync, Indexer, DRM & OTA (16):** `todo`, `tmd`, `archive`, `scanner`, `stored`, `whisperstore`, `contentpackd`, `progressivedownloads`, `kindlesyncservice`, `ffsd`, `otaupd`, `otav3`, `kfxreader`, `kfxview`, `webreader`, `dpmd`

Because Upstart `0.6.6` lacks `.override` support, jobs are cleanly moved out of `/etc/upstart/` into `/etc/upstart-disabled/` and restored atomically by [`restore_stock_os.sh`](../kindle/os/scripts/restore_stock_os.sh).

---

## 3. Kernel, Crontab, Storage & Network Hardening

### Kernel & CPU Tuning ([`kindle-optimize-boot.sh`](../kindle/os/scripts/kindle-optimize-boot.sh))
- **CPU Governor:** Switched `cpu0` & `cpu1` from `ondemand` to **`schedutil`** (Linux 5.15 native scheduler-integrated governor: ramps immediately on page turn/PDF render and drops straight to minimum frequency on idle).
- **VM Writeback Batching:**
  - `vm.dirty_writeback_centisecs = 1500` (15 s)
  - `vm.dirty_expire_centisecs = 3000` (30 s)
  - `vm.swappiness = 10`
- **Core Dumps:** `/proc/sys/kernel/core_pattern = /dev/null`.

### Crontab Trimming (`/etc/crontab/root`)
Stock Kindle cron runs `tinyrot` and `loginfo powerdcheck` every 15 minutes, `tmpfs_scan` every 30 minutes, five `loginfo` probes every 60 minutes, and `record_dem_heartbeat_cronjob.sh` daily. We trimmed `/etc/crontab/root` to a single daily `0 4 * * * /usr/sbin/tinyrot` so the 64 MB `/var` tmpfs never fills while eliminating ~250 unnecessary daily CPU wakeups.

### Telemetry Domain Sinkhole (`/etc/hosts`)
Added 36 Amazon Kindle telemetry, metrics, OTA, WhisperSync, and ad hostnames mapped to `0.0.0.0` (see [`hosts.sinkhole`](../kindle/os/hosts.sinkhole)), while avoiding generic CDN/S3 wildcards so public RSS feeds, OPDS, and NTP continue working cleanly.

### Storage Reclaimed (~500 MB)
- `261 MB`: `/mnt/us/cmd_*.core` (9 × 29 MB core dumps)
- `~35 MB`: `/mnt/us/documents/cmd_*crash*` (`.tgz`, `.txt`, `.sdr` bundles)
- `148 MB`: `/mnt/us/voice` (unused VoiceView TTS assets)
- `~30 MB`: leftover dictionary `.tar.gz` archives

---

## 4. Brick-Proof Auto-Boot & Fail-Safes

Rather than deleting `framework.conf` or `lab126_gui.conf` (which risks tripping `lab126_gui_monitor` reboot loops or breaking early `volumd`/`kmc.conf` initialization), [`koreader-autoboot.conf`](../kindle/os/upstart/koreader-autoboot.conf) hooks **`start on framework_ready`**:
1. Waits up to 20s for `/mnt/us/koreader/koreader.sh` to mount.
2. Checks for `/mnt/us/NO_AUTOBOOT`. Plugging the Kindle into any computer over USB MTP and creating an empty `NO_AUTOBOOT` file cleanly bypasses autoboot and restores stock UI + KUAL.
3. Sleeps 3s so `kmc.conf` finishes hotfix permission setup.
4. Launches `/mnt/us/koreader/koreader.sh --framework_stop`, which issues a clean Upstart `stop lab126_gui` (`RESULT=ok`, so `lab126_gui_monitor` never triggers a watchdog reboot) and frees ~184 MB of RAM immediately.
5. Full rollback at any time via `sh /mnt/us/restore_stock_os.sh` (restores all 43 Upstart configs, stock crontab, stock hosts, and `sph_schedule.xml`).
