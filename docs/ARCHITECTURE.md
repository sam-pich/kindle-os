# System Architecture

`kindle-os` is structured around a strict **asymmetric compute and power boundary**: the Kindle Paperwhite 6 does only what e-ink excels at (ultra-low-power rendering, local SQLite reads, offline StarDict lookups, and fast touch input), while all network aggregation, HTML/EPUB parsing, PDF optimization, RSS compilation, and cloud relays are offloaded to an always-on low-power home hub (`kindle-hub`, ~20 MB RSS on a Raspberry Pi).

---

## Core Design Principles

1. **Zero UI-Thread Networking:** KOReader runs a single-threaded LuaJIT event loop (`UIManager`). Importing `socket.http` or calling blocking I/O on the UI thread freezes page turns and touch gestures whenever Wi-Fi or upstream servers stall. Every network action in `homescreen.koplugin`, `goodreadssync.koplugin`, and `booksearch.koplugin` runs inside `ffi/util.runInSubProcess` with bounded timeouts and non-blocking `UIManager` polling.
2. **Store-and-Forward Everywhere:** Neither the Kindle nor downstream machines (desktop Goodreads worker, upstream weather/calendar APIs) are assumed to be online simultaneously. Both sides queue locally (JSONL on Kindle, SQLite WAL on the hub) and coalesce idempotently on flush.
3. **Zero Idle Radio / VPN Drain:** Wi-Fi stays off during reading; Tailscale stays completely stopped when on LAN or sleeping. Sync bursts last ~2–5 seconds and tear down every temporary interface on `EXIT` trap.
4. **Defense-in-Depth & Brick-Proofing:** The Kindle root filesystem (`/`) remains mounted `ro` at runtime. All persistent auxiliary binaries (`dropbear`, `tailscale`, `tailscaled`) live on `/var/local` (ext4, unaffected by USB MTP). Boot customization uses an additive Upstart hook gated by `/mnt/us/NO_AUTOBOOT`.

---

## Pulse Sync Sequence

```mermaid
sequenceDiagram
    autonumber
    participant UI as KOReader UI (LuaJIT)
    participant HS as HubSync Singleton
    participant W as lan_sync.sh (Forked Subprocess)
    participant TS as ts_ondemand.sh (Tailscale)
    participant HUB as kindle-hub (:47770)

    UI->>HS: pulseSync() (tap / wake >45m / book close)
    alt Wi-Fi currently OFF
        HS->>UI: pulse_wifi_owned = true; NetworkMgr:enableWifi()
        UI-->>HS: NetworkConnected event (0.4s DHCP settle)
    end
    HS->>W: ffi.runInSubProcess("lan_sync.sh all")
    W->>W: Acquire atomic /tmp/lan_sync.lock (45s stale-lock guard)
    W->>HUB: GET /v1/time (LAN 1.2s connect timeout)
    alt LAN Unreachable (Off-Home Wi-Fi)
        W->>TS: ts_ondemand.sh up (native /dev/net/tun or userspace proxy)
        TS-->>W: READY:tun | READY:proxy
        W->>HUB: GET /v1/time (over Tailscale 100.x.y.z)
    end
    W->>W: Correct clock & RTC (date -u -s + hwclock -u -w)
    W->>HUB: POST /v1/snapshots (1-roundtrip Goodreads NDJSON batch)
    W->>HUB: GET /v1/inbox -> download queued EPUB/PDFs -> POST /v1/inbox/ack
    W->>W: extract_knowledge.lua (.sdr highlights + Vocab + Stats SQLite)
    W->>HUB: POST /v1/highlights/sync (updates Obsidian .md + Anki TSV + Streak)
    opt Last backup > 12h ago
        W->>HUB: POST /v1/backup/upload (tar.gz DBs & configs)
    end
    W->>HUB: GET /v1/dashboard -> atomic rename dashboard_cache.json
    opt Tailscale started by worker
        W->>TS: trap EXIT -> ts_ondemand.sh down (0 mW idle)
    end
    W-->>HS: Write /tmp/lan_sync_status.json & exit
    HS->>UI: Broadcast HubSyncUpdated + disable Wi-Fi if pulse_wifi_owned
```

---

## Desk Mode Sleep Sequence

Instead of duplicating dashboard typography in a server-side rasterizer, **Desk Mode** leverages KOReader's own rendered `1272×1696` e-ink framebuffer:

```mermaid
sequenceDiagram
    participant U as User
    participant HW as HomeScreen Widget
    participant HS as HubSync
    participant SS as KOReader Screensaver / powerd

    U->>HW: Tap "Desk" (or Top-Right Corner Hold)
    HW->>HW: Ensure Page 1 (Daily Brief) is rendered
    HW->>HS: enterDeskMode(Screen)
    HS->>HS: Screen.bb:writeToFile("/tmp/desk_dashboard.png", "png")
    HS->>HS: Save prior screensaver_type/image/message in memory
    HS->>SS: Set screensaver_type="image_file", image="/tmp/desk_dashboard.png"
    HS->>SS: UIManager:suspend() -> e-ink displays Daily Brief at 0 mW
    U->>SS: Wake Kindle (power button / magnetic cover)
    SS-->>HS: onResume()
    HS->>SS: restoreFromDeskMode() -> restores Book Cover + "%T · %p%" pill
```

---

## Security & Privacy Model

| Boundary | Mechanism |
|---|---|
| **Hub Network Perimeter** | `is_client_allowed()` restricts all HTTP endpoints strictly to configured RFC-1918 LAN CIDRs + Tailscale CGNAT (`100.64.0.0/10`) + loopback. No public internet exposure. |
| **API Authentication** | 256-bit random Bearer token (`~/.config/kindle-hub/token`, mode `0600`) verified with constant-time `hmac.compare_digest`. Only `/v1/time`, `/`, and `/opds` bypass Bearer auth while still enforcing the CIDR allowlist. |
| **Zero Cloud Secrets on Kindle** | The Kindle never stores Google Calendar ICS URLs, LED bridge credentials, or upstream tokens — it holds only the scoped local `hub_auth.env` (`chmod 600`). |
| **Kindle SSH Hardening** | Dropbear runs with `-s -g` (password authentication completely disabled, Ed25519 public-key only), with an explicit `iptables` rule on the Kindle's `INPUT DROP` firewall. |
| **Filesystem Isolation** | Rootfs (`/`) stays `ro`; runtime caches and locks live on `/tmp` tmpfs; persistent SSH & Tailscale binaries live on `/var/local` (ext4, independent of userstore FUSE/MTP). |
| **Catalog Download Guardrails** | `hub_search.py` validates HTTPS scheme and an explicit allowlist of open-catalog hosts before fetching, and verifies file magic bytes (`PK\x03\x04` / `%PDF-`) before staging. |
