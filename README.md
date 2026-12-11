# kindle-os

**Turn a jailbroken Kindle Paperwhite 6 (12th Gen, Linux 5.15 / ARMv7l) into a hardened, dedicated Linux e-reader, personal e-ink command center, and zero-idle-drain self-hosted reading platform.**

This project documents and packages a full-stack embedded Linux + LuaJIT + Python systems engineering overhaul spanning four layers:
1. **Embedded OS Hardening & Diagnostics:** Upstart `0.6.6` dependency-graph auditing, root-causing and eliminating a nightly `04:58 AM` kernel core-dump crash loop, stripping 43 verified leaf Amazon daemons, kernel CPU/VM tuning, DNS sinkholing, persistent port-22 Dropbear SSH, and brick-proof KOReader autoboot.
2. **Zero-Idle-Drain Networking & Power:** Non-blocking **Pulse Sync** (wakes Wi-Fi → syncs everything in one burst → powers radio off), **on-demand Tailscale VPN** (native `/dev/net/tun` with automatic userspace proxy fallback, spun down immediately after sync), and circadian sunrise/sunset frontlight warmth.
3. **E-Ink UI & Editorial Reading System:** A custom multi-page **Daily Brief & Command Center** KOReader plugin (Weather, offline 7-day rolling Calendar, Daily Highlight Flashback, one-tap framebuffer **Desk Mode** sleep screen, bedroom BLE LED controls, on-device Open Catalog search), curated static optical-size fonts, 145 MB offline StarDict dictionaries, user patches, one-handed ergonomics, and zero-loss SQLite/sidecar library migration.
4. **Self-Hosted Reading Hub (`kindle-hub`) & CLI:** A lightweight, stdlib-first Python server (~20 MB RSS, SQLite WAL) providing an Async Book Inbox, Web/Substack/ArXiv-to-EPUB 3 Clipper, Weekly Sunday Long-Read Magazine compiler, Smart PDF Optimizer (Ghostscript lossless autocrop + `k2pdfopt` PW6 reflow), OPDS 1.2 catalog, Obsidian Markdown highlight & Anki vocabulary exporters, raw RFC-6455 WebSocket BLE LED control, automated incremental backups, mobile Web UI, and a unified `kindle` CLI.

---

## Measured Before / After Impact

Verified directly on a **Kindle Paperwhite 6 (12th Gen, MediaTek dual-core Cortex-A7, 956 MB RAM, 16 GB eMMC, FW `5.17.1.0.4`, KOReader `v2026.07.1`)**:

| Metric | Stock + Standard KOReader | After `kindle-os` | Delta |
|---|---:|---:|---:|
| **Active RAM (excl. buffers/cache)** | `300 MB` (`656 MB` free) | **`116 MB`** (`840 MB` free) | **−61% RAM used** |
| **Background Amazon Daemons Parked** | 0 disabled | **43 verified leaf Upstart jobs** | Zero broken boot deps |
| **Userstore Storage Reclaimed** | `8.9 GB` free | **`9.4 GB` free** | **~500 MB reclaimed** |
| **Nightly `04:58 AM` Wakeups & Crash Dumps** | 9 × 29 MB `.core` + 4 MB `.tgz` nightly | **0** (`phd` + `stackdumpd` stopped, `core_pattern=/dev/null`) | **Eliminated** |
| **CPU Frequency Governor** | `ondemand` | **`schedutil`** (Linux 5.15 scheduler-driven) | Snappier bursts + faster idle |
| **Off-LAN VPN Idle Battery Draw** | N/A (LAN-only) | **`0 mW` idle** (on-demand `tailscaled` teardown) | Private tailnet anywhere |
| **UI-Thread Network Blocking** | Synchronous HTTP stalls | **0 ms** (strictly forked subprocess + async poll) | Instant touch/page turns |
| **Knowledge Sync** | Trapped in local `.sdr` / SQLite | **75 highlights → 12 Obsidian `.md` files + Anki TSV** | Automated on Pulse Sync |

---

## System Architecture

```mermaid
flowchart LR
    subgraph Kindle["Kindle Paperwhite 6 (ARMv7l · Linux 5.15 · Upstart 0.6.6)"]
        OS["Hardened OS Layer\n• 43 leaf daemons parked\n• schedutil + core_pattern=/dev/null\n• /etc/hosts 36-domain sinkhole\n• Persistent Dropbear SSH (:22 on /var/local)"]
        KO["KOReader (--framework_stop)\n• Multi-page Daily Brief & Command Center\n• Framebuffer Desk Mode Sleep\n• Editorial Patches, Fonts & 145MB StarDicts\n• Book Search + Goodreads Sync Plugins"]
        SYNC["Background Worker (lan_sync.sh)\n• Atomic lock + zero UI blocking\n• extract_knowledge.lua (LuaJIT)\n• ts_ondemand.sh (Tailscale /dev/net/tun)"]
        KO -- "ffi.runInSubProcess\n(Pulse Wi-Fi)" --> SYNC
    end

    subgraph Net["Transport"]
        LAN["Home LAN (<1.2s fast-path)\nhttp://hub:47770"]
        TS["On-Demand Tailscale VPN\n(auto-up off-LAN, auto-down on EXIT)"]
    end

    subgraph Hub["Self-Hosted Hub (Raspberry Pi / Linux · Python 3 + SQLite WAL)"]
        API["kindle_hub.py (:47770)\n• Bearer Auth + CIDR Allowlist\n• Mobile Web UI (/)\n• OPDS 1.2 Catalog (/opds)"]
        PIPE["Content Pipelines\n• Web/ArXiv → EPUB 3 Clipper\n• Weekly Sunday Magazine Compiler\n• Smart PDF Optimizer (gs + k2pdfopt)\n• Watch-Folder Async Inbox"]
        KNOW["Knowledge & Backups\n• ~/kindle-notes/books/*.md\n• ~/kindle-notes/vocab/anki_deck.tsv\n• 14-day rotating .tar.gz backups"]
        CLI["Unified `kindle` CLI\nstatus · push · clip · search · digest · glow"]
        API --- PIPE
        API --- KNOW
        CLI --> API
    end

    subgraph Ext["Integrations"]
        WX["Open-Meteo Weather & ICS Calendars"]
        CAT["Project Gutenberg OPDS & Internet Archive"]
        GLOW["glow-web BLE LED Bridge\n(raw RFC-6455 WebSocket :8796)"]
        GR["Goodreads Relay (store-and-forward)"]
    end

    SYNC --> LAN --> API
    SYNC -. "off-LAN fallback" .-> TS -.-> API
    API --> WX
    API --> CAT
    API --> GLOW
    API --> GR
```

---

## What Was Built (End-to-End Highlights)

### 1. Embedded Linux OS Optimization & Safety Engineering
- **Root-caused nightly `04:58 AM` crash loop:** Correlated KOReader's `crash.log` unscheduled wakeups (`04:58:42`), `/var/local/system/sph_schedule.xml` (`09:58:36 UTC`), `volumd` being SIGSTOP'd during reading, and `stackdumpd` dumping 29 MB `.core` files every night. Stopping `phd` (Phone Home Daemon), neutering `sph_schedule.xml`, stopping `stackdumpd`, and setting `/proc/sys/kernel/core_pattern = /dev/null` eliminated both nightly battery wakeups and storage bleed.
- **Dependency-graph-verified daemon strip:** Audited every `start on` and `emits` directive across `/etc/upstart/*.conf` before touching a single job — preserving critical boot dependencies (`demd`, `dynconfig`, `cmd`, `contentpack_fonts_dependency`, `powerd`, `wifid`, `volumd`, `tizen-mtp`) while parking **43 true leaf jobs** in `/etc/upstart-disabled/`.
- **Brick-proof KOReader autoboot & recovery:** `/etc/upstart/koreader-autoboot.conf` hooks `framework_ready`, checks for `/mnt/us/NO_AUTOBOOT` (droppable over USB MTP anytime to boot stock UI/KUAL), applies kernel tuning, and launches `koreader.sh --framework_stop`. One-command rollback via [`restore_stock_os.sh`](kindle/os/scripts/restore_stock_os.sh).
- **Resilient SSH:** Deployed an independent Dropbear SSH daemon on port `22` (key-only) stored on `/var/local/koreader-ssh/` (ext4, never unmounted by USB MTP, survives KOReader crashes/restarts).

### 2. Zero-Idle-Drain Networking & On-Demand Tailscale
- **Pulse Sync (`hubsync.lua` + `lan_sync.sh`):** Wi-Fi stays off while reading. On wake (if stale >45m), book close, or tap, KOReader wakes Wi-Fi, runs `lan_sync.sh` strictly in a forked subprocess, completes clock/RTC sync, Goodreads flush, Inbox pull, Highlights/Vocab/Stats export, 12-hour backup, and Dashboard refresh in one burst, then powers Wi-Fi back off.
- **On-Demand Off-LAN Tailscale (`ts_ondemand.sh`):** Static ARM Tailscale `1.106.4` binary on `/var/local/tailscale/`. When LAN times out in 1.2s, `lan_sync.sh` brings up `tailscaled` (native `/dev/net/tun` with automatic userspace HTTP proxy fallback), syncs against the private tailnet hub IP, and terminates `tailscaled` via a shell `EXIT` trap.

### 3. Editorial Reading Experience & Multi-Page E-Ink Command Center
- **Multi-Page Daily Brief (`homescreen.koplugin`):**
  - **Page 1 (Daily Brief):** Zero-overflow measured editorial layout with Date/Greeting, live Reading Streak & Today's Minutes (computed offline from `statistics.sqlite3`), Inbox badge, Ottawa Weather + 3-day forecast, self-advancing 7-day offline Google Calendar countdown, **Daily Highlight Flashback**, Continue Reading hero card, and a one-tap **Desk Mode** sleep button.
  - **Page 2 (Command Center — swipe left):** 4-book Recent Reads cover shelf, one-tap **Bedroom BLE LED Controls** (`Lights Off` / `Bedtime` / `Reading` / `Bright`), Quick Tools (**Open Catalog Search**, **Clipped Articles**, **Sunday Magazine**, **OPDS**, **Vocab Flashcards**, **Tailscale Status**), and reading/knowledge metrics.
- **Pixel-Perfect Desk Mode Sleep:** Captures KOReader's live `1272×1696` framebuffer (`Screen.bb:writeToFile`) to `/tmp/desk_dashboard.png`, swaps `screensaver_type` to `image_file`, suspends immediately, and automatically restores your **Book Cover + `"%T · %p%"` progress pill** screensaver on wake.
- **Typography, Patches, Gestures & Dictionaries:** 24 static optical-size TTFs (`Literata`, `Source Serif 4`, `Charis`, `Atkinson Hyperlegible`, `Inter`, `JetBrains Mono`), 145 MB offline StarDicts (Wiktionary + WordNet 3.0, Etymonline, EN↔FR), Carta 1300 gamma/hyphenation tuning, one-handed 80/20 tap zones, edge brightness/warmth swipes, and 4 Reading Profiles (`Daylight`, `Bedtime Dark`, `Academic PDF`, `Academic PDF Reflow`).
- **Zero-Loss Library Reorganization:** Automated LuaJIT migration script ([`update_settings_and_migrate.lua`](kindle/scripts/update_settings_and_migrate.lua)) reorganizes flat books into `Books/`, `Philosophy/`, `Academic-PDFs/`, `Articles/`, and `Magazine/` while migrating `.sdr` sidecars, `history.lua`, `lastfile`, and `bookinfo_cache.sqlite3` without breaking MD5-keyed `statistics.sqlite3` or Goodreads progress.

### 4. Self-Hosted Hub (`kindle-hub`) & Content/Knowledge Pipelines
- **Async Book Inbox + Watch Folder:** Drop files into `~/kindle-inbox/` (or `~/kindle-inbox/Optimize/` for auto-cropped PDFs), upload from phone via mobile Web UI, or run `kindle push` — Kindle pulls everything automatically on next Pulse Sync even if it was asleep when queued.
- **Pure-Python Web / Substack / ArXiv → EPUB 3 Clipper (`hub_clipper.py`):** Custom DOM readability scorer, Pillow grayscale image bundler, procedural monochrome cover renderer, ArXiv HTML/ar5iv support, and direct PDF autocrop fallback.
- **Weekly Sunday Long-Read Magazine (`hub_digest.py`):** Compiles top long-form essays from editable RSS/Substack feeds every Sunday at 06:30 into a magazine EPUB with TOC & cover, auto-pruning issues older than 28 days.
- **Smart PDF Optimizer (`hub_pdf.py`):** Ghostscript 10th/90th-percentile lossless `CropBox` trimming (`autocrop`), high-contrast scan enhancement (`scan-boost`), and `k2pdfopt` Paperwhite 6 (`1272×1696 @ 300 DPI`) reflow (`reflow`).
- **Knowledge Capture (`extract_knowledge.lua` + `hub_features.py`):** Extracts all `.sdr` highlights/notes, Vocabulary Builder words, and daily reading stats → auto-generates clean Obsidian-ready Markdown (`~/kindle-notes/books/*.md`) and Anki-importable decks (`~/kindle-notes/vocab/anki_deck.tsv`).
- **Raw RFC-6455 WebSocket LED Bridge (`hub_glow.py`):** Stdlib-only WebSocket client encoding Keepsmile KS03 binary frames (`0x5A`/`0x5B`/`0x5F`) to control bedroom lighting straight from e-ink in <50ms.

---

## Documentation Deep Dives

| Document | Contents |
|---|---|
| [**`docs/ARCHITECTURE.md`**](docs/ARCHITECTURE.md) | End-to-end architecture, Pulse Sync & Desk Mode sequence diagrams, process isolation, and security model |
| [**`docs/OS_OPTIMIZATION.md`**](docs/OS_OPTIMIZATION.md) | Nightly `04:58 AM` crash-loop root-cause analysis, Upstart `0.6.6` dependency graph audit (43 parked leaf jobs), kernel tuning, and failsafe recovery |
| [**`docs/POWER_AND_NETWORKING.md`**](docs/POWER_AND_NETWORKING.md) | Pulse Sync Wi-Fi ownership state machine, on-demand Tailscale VPN (`tun` + userspace fallback), persistent `/var/local` Dropbear SSH, and circadian lighting |
| [**`docs/KOREADER_AND_UI.md`**](docs/KOREADER_AND_UI.md) | Multi-page Daily Brief & Command Center, LuaJIT `rapidjson.null` pitfall, framebuffer Desk Mode, typography/patches, gestures/profiles, StarDicts, and library migration |
| [**`docs/HUB_AND_PIPELINES.md`**](docs/HUB_AND_PIPELINES.md) | `kindle-hub` REST & OPDS 1.2 API reference, SQLite WAL schema, EPUB 3 Clipper, Sunday Magazine compiler, Smart PDF Optimizer, Markdown/Anki pipeline, and raw WebSocket LED bridge |

---

## Quickstart

### 1. Configure & Start `kindle-hub` on Your Home Server (Linux / Raspberry Pi)
```bash
# Generate a 256-bit Bearer token
mkdir -p ~/.config/kindle-hub
python3 -c "import secrets; print(secrets.token_hex(32))" > ~/.config/kindle-hub/token
chmod 600 ~/.config/kindle-hub/token

# Optional: seed editable Weekly Sunday Magazine feeds
cp hub/digest_feeds.example.json ~/.config/kindle-hub/digest_feeds.json

# Install systemd user service (edit TZ/city/coords as needed)
mkdir -p ~/.config/systemd/user
cp hub/kindle-hub.service.example ~/.config/systemd/user/kindle-hub.service
systemctl --user daemon-reload
systemctl --user enable --now kindle-hub.service

# Install unified CLI
install -m 755 cli/kindle ~/.local/bin/kindle
```

### 2. Harden the Jailbroken Kindle OS (Run Over SSH)
```bash
# Always take a full backup of /etc/upstart, /etc/crontab, /etc/hosts, and KOReader first!
# Copy kindle/os/ to the Kindle and run:
HUB_IP=192.168.1.50 sh /tmp/os/scripts/apply_os_strip.sh
```

### 3. Deploy KOReader Plugins, Patches, Gestures, Profiles & Migration
```bash
# Configure ~/.ssh/config using cli/ssh_config.example (`Host kindle`)
./kindle/scripts/deploy_to_kindle.sh
```

### 4. Daily CLI Usage
```bash
kindle status                                        # Live hub, Kindle battery, governor, streak & inbox
kindle clip "https://paulgraham.com/read.html"       # Clip web/Substack/ArXiv -> EPUB -> Articles/
kindle push textbook.pdf --pdf autocrop              # Lossless margin crop -> Academic-PDFs/
kindle search "Meditations Marcus Aurelius"          # Search Project Gutenberg & Internet Archive
kindle digest                                        # Build & queue Weekly Sunday Long-Read Magazine
kindle glow bedtime                                  # Set bedroom LEDs to warm 12% amber
kindle notes                                         # List synced Obsidian Markdown notes & Anki deck
kindle tailscale-login                               # One-time Tailscale auth for off-LAN sync
```

---

## License

MIT — see [`LICENSE`](LICENSE).
