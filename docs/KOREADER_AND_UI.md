# KOReader Editorial UX, Multi-Page Command Center & Library Migration

This layer transforms KOReader (`v2026.07.1`) on the 300 PPI Paperwhite 6 (`1272×1696` Carta 1300 panel) into a tailored editorial reader and zero-clutter e-ink dashboard.

---

## 1. Multi-Page Daily Brief & Command Center (`homescreen.koplugin`)

Designed around strict **measured zero-overflow layout** (every vertical section measures its exact pixel height before allocating remaining height to the schedule list, guaranteeing nothing ever clips or scrolls unexpectedly on e-ink):

### Page 1 — Editorial Daily Brief
1. **Header:** Day/Date + live offline **Reading Streak & Today's Minutes** (`3d · 24m` queried directly from `statistics.sqlite3`), Inbox badge (`↓ 2 Inbox` when items await pull), one-tap `↻ Sync` pill, Wi-Fi/Battery toggle, and synced serif clock.
2. **Weather Strip:** Current temperature, condition, feels-like, wind speed, high/low, bolded precipitation/snow outlook, and 3-day forecast columns.
3. **Offline Self-Advancing Schedule:** `kindle-hub` caches a full 7-day rolling window with Unix timestamps; `computeLiveSchedule()` in `homewidget.lua` advances days, hides finished events, and recomputes live `"NOW · 25M LEFT"` / `"NEXT IN 1H 15M"` countdown badges **100% offline**.
4. **Daily Highlight Flashback:** Compact hairline-bordered italic serif quote rotated deterministically once per day from your synced book highlights.
5. **Continue Reading Card:** Cached thumbnail cover, title/author, progress bar, page count, reading-pace ETA (computed from `page_stat_data`), and Goodreads sync status.
6. **Navigation Bar:** `Library` · `Tools ▸` · `Desk` (1-tap Desk Mode Sleep) · `History` · `Menu`.

### Page 2 — Command Center (Swipe Left or Tap `Tools ▸`)
- **Recent Reads Shelf:** 4-book visual cover row with % progress (tap to open immediately).
- **Bedroom Smart Lights (`glow-web`):** 4 tactile buttons (`Lights Off`, `Bedtime`, `Reading`, `Bright`) executing `lan_sync.sh glow <preset>` asynchronously (with automatic Pulse Wi-Fi if offline).
- **Quick Tools Grid:** `Book Catalog Search`, `Clipped Articles`, `Sunday Magazine`, `OPDS Library (Hub)`, `Vocab Flashcards`, and `Tailscale VPN Status`.
- **Reading & Knowledge Strip:** Streak days, Today's minutes, 7-day hours, total synced highlights, and vocabulary deck size.

### Engineering Note: LuaJIT `rapidjson.null` Gotcha
In KOReader's bundled `rapidjson` C module (`/mnt/us/koreader/common/rapidjson.so`), JSON `null` values decode to a sentinel **`userdata`** value (`rapidjson.null`), which is **truthy** in Lua. Checking `if fb and fb.quote` throws `attempt to index local 'fb' (a userdata value)` whenever an optional field (like `flashback` prior to first highlight sync) is `null`. All JSON table accesses in `homewidget.lua` and `booksearch.koplugin` strictly guard with `type(x) == "table"`.

---

## 2. Typography, Rendering, User Patches & Dictionaries

### Curated Static E-Ink Font Pack (24 TTFs in `/mnt/us/fonts/`)
Replaced a single variable font (`Literata-VariableFont_opsz,wght.ttf`, which triggers weight/hinting quirks in FreeType/CREngine) with 6 full static 4-weight families (Regular, Italic, Bold, BoldItalic):
- **Serif:** `Literata` (optical body build — primary), `Source Serif 4`, `Charis SIL v7` (fallback), plus stock `Bookerly`
- **Sans-Serif:** `Inter` (UI/footer/articles), `Atkinson Hyperlegible` (night/low-light reading)
- **Monospace:** `JetBrains Mono` (code/math/notes)

### Carta 1300 Rendering & User Patches
- **Micro-typography:** `copt_font_gamma = 18` (rich black ink density on 300 PPI Carta 1300), `copt_font_hinting = 2`, `copt_font_kerning = 3`, `copt_smooth_scaling = 1`, `copt_line_spacing = 108`, margins `24/24` H, `18` T, `16` B, `English_US.pattern` hyphenation enabled.
- **Editorial Bottom Bar:** `Inter-Regular.ttf` 13pt, thin 4px progress bar with chapter TOC tick marks (`toc_markers = true`), chapter/book time remaining, clock, and conditional battery indicator (`battery_hide_threshold = 40`).
- **Persistent Custom Defaults ([`defaults.custom.lua`](../kindle/koreader/defaults.custom.lua)):** One-handed 80% forward / 20% backward tap zones + widened 40% left/right vertical side-swipe zones for brightness and warmth (with a clean 20% center band for top/bottom menu swipes).
- **Non-Destructive User Patches:**
  - [`2-editorial-coverbrowser.lua`](../kindle/koreader/patches/2-editorial-coverbrowser.lua): subtle rounded progress bars in Mosaic Cover Browser (`3×3` grid with % badges).
  - [`2-editorial-popup-polish.lua`](../kindle/koreader/patches/2-editorial-popup-polish.lua): clean 90%/88% width framing for Dictionary and Footnote popups.

### Modern Offline StarDict Pack (145 MB in `/mnt/us/koreader/data/dict/`)
Replaced outdated 1913 GCIDE and 2014 CIA Factbook with 4 prioritized StarDict databases:
1. **`English (Wiktionary + WordNet)`** — 815,066 headwords + 1,523,450 inflected forms (WordNet 3.0 + English Wiktionary, `113.6 MB`)
2. **`Etymology (Etymonline)`** — 59,035 deep etymological entries (`17.5 MB`)
3. **`French -> English`** — 55,323 entries (`5.2 MB`)
4. **`English -> French`** — 84,803 entries + 127,717 inflected forms (`8.7 MB`)

---

## 3. Ergonomics: Gestures & Reading Profiles

### Reader Gestures ([`gestures.lua`](../kindle/koreader/settings/gestures.lua))

| Input | Action |
|---|---|
| **Tap Right 80% / Left 20%** | Next page / Previous page (comfortable one-handed) |
| **Left Side (40%) Swipe Up / Down** | Frontlight Brightness + / − (proportional to swipe distance) |
| **Right Side (40%) Swipe Up / Down** | Frontlight Warmth + / − (proportional to swipe distance) |
| **Top Edge Swipe Right / Left** | Next Chapter / Previous Chapter |
| **Bottom Edge Swipe Right / Left** | Skim Widget / Jump to Previous Location |
| **Corner Taps (TL / TR / BL / BR)** | Daily Brief / Toggle Bookmark / Night Mode / Frontlight Dialog |
| **Corner Holds (TL / TR / BL / BR)** | Pulse Sync / **Desk Mode Sleep** / Toggle Frontlight / Book Search |
| **Short Diagonal Swipe** | Full E-Ink Refresh |
| **Pinch / Spread** | Decrease / Increase Font Size |
| **Two-Finger Swipe East / West** | Table of Contents / Bookmarks |

### Reading Profiles ([`profiles.lua`](../kindle/koreader/settings/profiles.lua))
- **`Daylight`:** Light mode, static `Literata` 21pt, gamma `18`, airy margins.
- **`Bedtime Dark`:** Night mode, `Atkinson Hyperlegible` 22pt, softer gamma `14`, inverted images enabled.
- **`Academic PDF`:** Auto-crop margins (`kopt_trim_page = 1`), contrast boost `1.4`, fit content width.
- **`Academic PDF Reflow`:** Auto-crop + `k2pdfopt`-style text reflow (`kopt_text_wrap = 1`), contrast `1.4`.

---

## 4. Zero-Loss Library Reorganization & DB Migration

[`update_settings_and_migrate.lua`](../kindle/scripts/update_settings_and_migrate.lua) runs **while KOReader is cleanly stopped** (reachable via our persistent OS-level port-22 SSH, preventing KOReader's in-memory settings flush from clobbering disk changes):

1. Classifies flat `/mnt/us/books/` files into `Books/`, `Philosophy/`, and `Academic-PDFs/` (and creates `Articles/` & `Magazine/`).
2. Moves each book file **atomically paired with its `.sdr/` metadata directory** (preserving every highlight, note, bookmark, and reading position).
3. Rewrites every moved filepath inside `/mnt/us/koreader/history.lua` (54 entries migrated cleanly) and `settings.reader.lua` (`lastfile`).
4. Updates the `directory` column in `settings/bookinfo_cache.sqlite3` so Cover Browser thumbnails remain instant without re-scanning 138 books.
5. Leaves `statistics.sqlite3` and `goodreadssync` untouched — both key strictly by `partial_md5_checksum`, preserving 100% of historical reading time, streaks, and Goodreads mappings.
