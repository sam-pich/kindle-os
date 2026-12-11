# `kindle-hub` Backend, Content Pipelines & CLI Reference

`kindle-hub` runs as a lightweight `systemd --user` Python 3 service (~20 MB RSS, 0% idle CPU) backed by SQLite in `WAL` mode. Outside of Pillow (optional, for grayscale EPUB image optimization and procedural cover generation), the entire server — including the RFC-6455 WebSocket LED client, HTML readability extractor, EPUB 3 packager, ICS RRULE expander, and OPDS 1.2 catalog — uses **Python's standard library only**.

---

## 1. HTTP & OPDS API Surface

All `/v1/*` endpoints (except `/v1/time`) enforce both a **private-network CIDR allowlist** and a **256-bit Bearer token** compared in constant time (`hmac.compare_digest`).

| Method & Path | Auth | Purpose |
|---|---|---|
| `GET /` | LAN/Tailscale | Mobile-friendly Web UI (Clip URL, Upload Book/PDF, Open Catalog Search, Sunday Feeds, Glow LEDs, Inbox, Anki TSV) |
| `GET /opds`, `/opds/<sec>`, `/opds/dl/<sec>/<file>` | LAN/Tailscale | OPDS 1.2 Atom catalog exposing Books, Clipped Articles, Sunday Magazine, and Inbox staging |
| `GET /v1/time` | LAN/Tailscale | Sub-second epoch & timezone reference for zero-drift RTC sync |
| `GET /v1/dashboard` | Bearer | Single-roundtrip aggregate payload: Weather, 7-day rolling Calendar, Goodreads summary, Inbox count/items, Streak/Stats, Daily Flashback quote, Glow availability |
| `GET /v1/status` | Bearer | Hub health, queue depth, stats summary |
| `POST /v1/snapshot`, `POST /v1/snapshots` | Bearer | Store-and-forward Goodreads receiver (JSON or NDJSON batch, coalesces non-`complete` updates) |
| `POST /v1/calendar/sync` | Bearer | Ingest JSON calendar events (in addition to built-in autonomous ICS poller with `RRULE`/`EXDATE`/`RECURRENCE-ID` expansion) |
| `GET /v1/inbox`, `GET /v1/inbox/file/<id>`, `POST /v1/inbox/ack`, `POST /v1/inbox/upload` | Bearer | Async Book/Article/Magazine pull queue + multipart/binary upload with optional PDF optimization (`autocrop`, `scan-boost`, `reflow`) |
| `POST /v1/clip` | Bearer | Web / Substack / ArXiv URL → clean EPUB 3 (or autocropped PDF) → queued to `Articles/` |
| `GET /v1/catalog/search`, `POST /v1/catalog/download` | Bearer | Open-catalog search (Project Gutenberg OPDS + Internet Archive EPUBs) → download & queue |
| `POST /v1/highlights/sync`, `GET /v1/highlights` | Bearer | Ingest Kindle highlights, vocab, and daily stats → auto-write Obsidian Markdown & Anki TSV |
| `GET /v1/vocab/anki.tsv` | Bearer / `?token=` | Download tab-separated Anki flashcard deck (`word \t context \t book`) |
| `POST /v1/backup/upload` | Bearer | Store incremental Kindle backup `.tar.gz` with 14-backup rotation |
| `GET /v1/glow`, `POST /v1/glow` | Bearer | Query or control bedroom BLE LED strip (`off`, `bedtime`, `reading`, `bright`, `toggle`) |
| `GET /v1/digest/feeds`, `POST /v1/digest/feeds`, `POST /v1/digest/generate` | Bearer | Manage RSS/Substack feeds and trigger Weekly Sunday Long-Read Magazine EPUB compilation |

---

## 2. Content Pipelines

### A. Pure-Python Web / Substack / ArXiv → EPUB 3 Clipper (`hub_clipper.py`)
- **DOM Readability Scorer:** Parses arbitrary HTML via stdlib `HTMLParser` into a lightweight tree, strips chrome/nav/promo/comment containers (`NOISE_RE`), scores candidate blocks by paragraph length, punctuation density, semantic tag boosts (`article`/`main`/Substack `available-content`/ArXiv `ltx_document`), and link-density penalties.
- **ArXiv Special-Casing:** Automatically rewrites `arxiv.org/abs/<id>` or `/pdf/<id>` to try `arxiv.org/html/<id>` and `ar5iv.labs.arxiv.org/html/<id>` first for clean reflowable EPUBs, falling back to Ghostscript margin-cropped PDF if no HTML rendition exists.
- **E-Ink Image Pipeline:** Fetches up to 24 inline images per article, skips tiny icons/trackers (<48 px), composites alpha onto white, converts to 8-bit grayscale, resizes to ≤1000 px wide, and encodes optimized JPEGs inside `OEBPS/images/`.
- **Valid EPUB 3 + NCX Packaging:** Stores `mimetype` uncompressed first, includes `nav.xhtml`, `toc.ncx`, editorial typography CSS (justified text, auto-hyphenation, crisp blockquote rules), and a procedurally rendered 900×1200 monochrome Pillow cover.

### B. Weekly Sunday Long-Read Magazine (`hub_digest.py`)
- Seeded with curated philosophy, psychology, science, and long-form essay feeds (*Aeon*, *Psyche*, *Works in Progress*, *Quanta Magazine*, *Astral Codex Ten*, *Paul Graham*, *Farnam Street*) editable at `~/.config/kindle-hub/digest_feeds.json` or via the Web UI.
- Background scheduler checks every minute and compiles once every **Sunday after 06:30 local time**, queuing `Sunday Long-Read YYYY-MM-DD.epub` into `Magazine/` and auto-pruning issues older than 28 days.

### C. Smart PDF Optimizer (`hub_pdf.py`)
Tailored to Paperwhite 6 geometry (`1272×1696 @ 300 DPI`):
- **`autocrop` (default):** Samples up to 16 pages with Ghostscript `-sDEVICE=bbox`, computes a robust 10th/90th-percentile union bounding box (+10 pt padding so stray page numbers don't ruin margins), and applies a lossless `/CropBox` `pdfmark` keeping crisp native vector text.
- **`scan-boost`:** Invokes `k2pdfopt` in `fitwidth` mode (`-ac -cmax 2.0 -g 0.55 -s`) for deskewed, high-contrast scanned textbooks.
- **`reflow`:** Invokes `k2pdfopt` with full text reflow tuned for `1272×1696 @ 300 DPI`.

### D. Async Watch Folder (`~/kindle-inbox/`)
Scanned every 60s by `background_loop()` (skipping files with `mtime < 3s` to avoid partial-copy races):
- Drop files into `~/kindle-inbox/` → queued to `Books/` (or `Academic-PDFs/` for `.pdf`)
- Drop files into `~/kindle-inbox/Philosophy/`, `Books/`, `Articles/`, `Academic-PDFs/` → routed to matching Kindle folder
- Drop PDFs into `~/kindle-inbox/Optimize/` → automatically runs `autocrop` before queuing!

---

## 3. Knowledge Capture & Auto-Backup Pipeline

1. On Kindle, [`extract_knowledge.lua`](../kindle/bin/extract_knowledge.lua) runs inside `lan_sync.sh` using KOReader's standalone `luajit` + `common/rapidjson.so` + `lua-ljsqlite3` — zero UI overhead:
   - Walks `/mnt/us/books/**/*.sdr/metadata.*.lua` for `annotations` (and legacy `bookmarks`)
   - Queries `vocabulary_builder.sqlite3` (`vocabulary JOIN title`) for words, surrounding context sentences, and review counts
   - Queries `statistics.sqlite3` (`page_stat_data`) for the last 90 days of daily reading duration & pages
2. `hub_features.py` upserts everything into `hub.sqlite3` (`highlights`, `vocab_words`, `reading_days`) and deterministically regenerates:
   - **Per-book Obsidian Markdown** (`~/kindle-notes/books/<Book>.md`) with YAML frontmatter, chapter headings, blockquotes, page numbers, dates, and margin notes
   - **Anki Flashcard TSV** (`~/kindle-notes/vocab/anki_deck.tsv`) and readable `vocab.md`
   - **Daily Highlight Flashback** (deterministic `YYYYMMDD % len(highlights)` rotation surfaced on Page 1 of the Kindle Daily Brief)
3. Every 12 hours, `lan_sync.sh` streams an incremental backup tarball of KOReader DBs and configs to `POST /v1/backup/upload`, stored in `~/kindle-backup/auto/` with automatic 14-backup rotation.

---

## 4. Raw RFC-6455 WebSocket LED Bridge (`hub_glow.py`)

Controls a local Keepsmile KS03 BLE LED strip bridged via `glow-web` (`ws://127.0.0.1:8796/ws`) in **<50 ms with zero third-party WebSocket dependencies**:
- Performs a raw RFC-6455 HTTP `101 Switching Protocols` handshake carrying `Cookie: glow_session=<GLOW_SESSION_KEY>`
- Encodes masked binary WebSocket frames (`opcode 0x02`) matching the verified Keepsmile wire protocol:
  - Power: `[0x5B, 0xF0|0x0F, 0x00, 0xB5]`
  - Static RGB + Brightness (`0..100`): `[0x5A, 0x00, 0x01, R, G, B, 0x00, BRI, 0x01, 0xA5]`
  - State Reply (`0x5F`): `[0x5F, len, _, on, R, G, B, W, BRI, ...]`
- Exposes one-tap presets (`off`, `bedtime` warm amber 12%, `reading` warm white 55%, `bright` 100%, `toggle`) directly to Page 2 of the Kindle Command Center, the Web UI, and `kindle glow`.

---

## 5. Unified `kindle` CLI ([`cli/kindle`](../cli/kindle))

| Command | Action |
|---|---|
| `kindle status` | Hub health, Kindle online/asleep state, battery %, CPU governor, Tailscale state, inbox queue, streak, Goodreads |
| `kindle push <file> [--dir ...] [--pdf autocrop\|scan-boost\|reflow]` | Stage/optimize book into Async Inbox (triggers instant pull if Kindle is awake) |
| `kindle clip <url> [--title "..."]` | Clip Web / Substack / ArXiv URL → EPUB 3 → `Articles/` |
| `kindle search "<query>"` / `kindle get "<query>"` | Search & queue open-catalog EPUBs (Project Gutenberg & Internet Archive) |
| `kindle digest` | Compile & queue Weekly Sunday Long-Read Magazine EPUB immediately |
| `kindle glow <off\|bedtime\|reading\|bright\|toggle\|status>` | Control bedroom LEDs |
| `kindle sync` | Trigger full `lan_sync.sh all` on an awake Kindle over SSH |
| `kindle notes` | List synced Obsidian Markdown book notes & Anki vocabulary deck count |
| `kindle backup` / `kindle restore <archive.tar.gz>` | Manual snapshot/restore of KOReader state |
| `kindle tailscale-login [authkey]` | One-time Tailscale auth on the Kindle |
| `kindle ssh [cmd...]` | Open SSH session via persistent OS-level port 22 |
