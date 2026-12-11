# Power Management, Networking & On-Demand VPN

E-ink displays draw zero static power — meaning nearly 100% of battery consumption on a modern Kindle comes from **unscheduled wakeups, Wi-Fi radio duty cycle, always-on background daemons, and frontlight LEDs**. This layer eliminates idle radio drain while preserving seamless LAN, off-LAN, and SSH workflows.

---

## 1. Persistent OS-Level Dropbear SSH (Port 22 on `/var/local`)

Stock KOReader provides SSH only via `SSH.koplugin` on port `2222` while KOReader is actively running. That creates an operational trap: stopping KOReader to update `settings.reader.lua` or migrate SQLite databases (to avoid in-memory `G_reader_settings:flush()` overwrites) immediately severs SSH if `SSH.koplugin` was the only server.

### Solution ([`kindle-ssh-fallback.conf`](../kindle/os/upstart/kindle-ssh-fallback.conf))
- Copied KOReader's self-contained Dropbear `v2026.92` binary (which supports `-D <dir>` for custom `authorized_keys` paths), Ed25519 host key, and `authorized_keys` onto **`/var/local/koreader-ssh/`** (ext4, 415 MB partition — mounted executable and **never unmounted during USB MTP**).
- Installed an Upstart job `start on started wifid` running key-only Dropbear (`-F -E -s -g -p 22`).
- Added idempotent `pre-start` `iptables` rules opening `tcp/22` against Kindle's default `INPUT DROP` firewall policy.
- Leaves KOReader's `SSH.koplugin` intact on port `2222` for dual redundancy.

---

## 2. On-Demand Tailscale VPN (Zero Idle Battery Drain)

To sync weather, calendar, Async Inbox books, highlights, Goodreads, and Open Catalog searches from campus, cafés, or travel **without exposing any public HTTPS port**, we installed Tailscale's official static ARM Go binaries (`1.106.4`) directly on `/var/local/tailscale/` (~68 MB on ext4).

### Kernel Verification
Checking the Kindle's `5.15.41-lab126` kernel confirmed native TUN & Netfilter support:
- `/dev/net/tun` (`crw-rw-rw- 10, 200`) present natively
- `CONFIG_NETFILTER=y`, `CONFIG_NETFILTER_XT_NAT=y`, `CONFIG_NETFILTER_XT_MATCH_CONNTRACK=y`

### Dual-Mode Zero-Drain Helper ([`ts_ondemand.sh`](../kindle/bin/ts_ondemand.sh))
`tailscaled` **never runs at boot, at home, or while sleeping**. Instead:
1. `lan_sync.sh` probes the home LAN hub (`GET /v1/time`) with a strict `1.2s` connect timeout.
2. Only if LAN is unreachable **and** `/var/local/tailscale/tailscaled.state` exists (meaning the user completed one-time `kindle tailscale-login`), `lan_sync.sh` calls `ts_ondemand.sh up`.
3. `ts_ondemand.sh` starts `tailscaled --tun=tailscale0 --no-logs-no-support` and polls `tailscale status --json` for `"BackendState":"Running"`. If native TUN bringup ever fails on a restrictive firmware/network, it automatically falls back to `--tun=userspace-networking --outbound-http-proxy-listen=127.0.0.1:1055` and returns `READY:proxy` so `curl` routes transparently via `--proxy http://127.0.0.1:1055`.
4. A shell `trap cleanup EXIT INT TERM` guarantees `ts_ondemand.sh down` kills `tailscaled` cleanly whether the sync succeeds, errors, or times out — guaranteeing **0% CPU and 0 mW idle battery draw**.

---

## 3. Non-Blocking Pulse Sync State Machine

Implemented across [`hubsync.lua`](../kindle/koreader/plugins/homescreen.koplugin/hubsync.lua) and [`lan_sync.sh`](../kindle/bin/lan_sync.sh):

- **Atomic Concurrency Lock:** Uses POSIX `mkdir /tmp/lan_sync.lock` (atomic on Linux) with a 45-second stale-lock timestamp reaper so rapid taps or overlapping `NetworkConnected` events never spawn duplicate workers.
- **Wi-Fi Ownership Tracking (`pulse_wifi_owned`):**
  - If Wi-Fi was already ON when sync started, Pulse Sync leaves Wi-Fi ON afterward.
  - If Pulse Sync woke Wi-Fi itself, it disables Wi-Fi `0.6s` after completion (or on 20s Wi-Fi connect timeout).
- **Batched Multi-Stage Sync Burst (single Wi-Fi wake):**
  1. **Zero-drift Clock & Hardware RTC Sync:** Adjusts system clock (`date -u -s` + `/usr/sbin/setdate`) and writes hardware RTC (`hwclock -u -w`) whenever drift ≥ 2s or >1h elapsed; falls back to `ntpdate pool.ntp.org` if completely off-LAN without Tailscale.
  2. **Goodreads NDJSON Batch Flush:** Single HTTP roundtrip (`POST /v1/snapshots`) with safe line-offset truncation if new snapshots append mid-flight.
  3. **Async Book / Article / Magazine Inbox Pull:** Queries `GET /v1/inbox`, parses JSON safely via KOReader's `luajit` + `/mnt/us/koreader/common/rapidjson.so`, downloads each file to `.part` before atomic `mv` into `/mnt/us/books/<dest_subdir>/`, and acknowledges delivered IDs via `POST /v1/inbox/ack`.
  4. **Knowledge & Stats Export (15-min rate limit):** Invokes `extract_knowledge.lua` to push highlights, notes, vocabulary words, and 90-day daily reading totals to `POST /v1/highlights/sync`.
  5. **Incremental State Backup (12-hour rate limit):** Streams a ~100 KB `.tar.gz` of `settings.reader.lua`, `history.lua`, `statistics.sqlite3`, `vocabulary_builder.sqlite3`, `gestures.lua`, `profiles.lua`, and `opds.lua` to `POST /v1/backup/upload`.
  6. **Dashboard Cache Refresh:** Atomic download to `dashboard_cache.json.tmp` → JSON sanity check → `mv -f dashboard_cache.json`.
- **Stale-on-Wake Auto-Pulse:** On device resume at the Daily Brief, if `os.time() - hubsync_last_ok >= 2700` (45 min), triggers a silent background Pulse Sync automatically.

---

## 4. Circadian Lighting & Sleep Timeouts

Configured cleanly in `settings.reader.lua`:
- **Ottawa Circadian `AutoWarmth`:** `autowarmth_activate = 1` (solar elevation mode for `45.43, -75.66`), `autowarmth_easy_mode = true`, `autowarmth_fl_off_during_day = true` — frontlight stays off/cool in daylight and ramps smoothly warm after sunset.
- **`AutoDim`:** Dims frontlight to 25% over 5s after 3 minutes of inactivity (`autodim_starttime_minutes = 3`).
- **`AutoSuspend`:** Enters deep sleep after 10 minutes idle (`auto_suspend_timeout_seconds = 600`).
- **Wi-Fi Policy:** `auto_disable_wifi = true` while reading; Wi-Fi wakes only on demand.
