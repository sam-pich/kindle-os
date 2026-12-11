"""Extended kindle-hub engine: Async Inbox, Highlights->Markdown, Vocab->Anki,
Reading Stats/Streaks, Daily Flashback, OPDS 1.2 Catalog, Auto-Backups,
Watch-Folder ingestion, and Sunday Long-Read scheduling.
"""

from __future__ import annotations

import hashlib
import html
import json
import logging
import mimetypes
import os
import re
import shutil
import sqlite3
import time
import urllib.parse
import uuid
from datetime import datetime, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo

from hub_search import download_book, sanitize_filename, search_books
from hub_clipper import clip_url_to_file
from hub_digest import generate_sunday_magazine, load_feeds, save_feeds
from hub_glow import apply_preset as glow_apply, get_state as glow_get_state
from hub_pdf import optimize_pdf

log = logging.getLogger("kindle-hub.features")

TZ = ZoneInfo("America/Toronto")
HOME = Path.home()
BASE_DIR = Path(os.environ.get("KINDLE_HUB_DIR", HOME / "kindle-hub"))
INBOX_STAGING = BASE_DIR / "inbox_staging"
ARTICLES_DIR = BASE_DIR / "articles"
MAGAZINE_DIR = BASE_DIR / "magazine"
WATCH_DIR = HOME / "kindle-inbox"
NOTES_DIR = HOME / "kindle-notes"
NOTES_BOOKS_DIR = NOTES_DIR / "books"
NOTES_VOCAB_DIR = NOTES_DIR / "vocab"
AUTO_BACKUP_DIR = HOME / "kindle-backup" / "auto"
USER_BOOKS_DIR = HOME / "books"

ALLOWED_BOOK_EXTS = {".epub", ".pdf", ".mobi", ".azw3", ".cbz", ".cbr", ".fb2", ".djvu", ".txt"}

EXTENDED_SCHEMA = """
CREATE TABLE IF NOT EXISTS inbox_items (
    id           TEXT PRIMARY KEY,
    filename     TEXT NOT NULL,
    dest_subdir  TEXT NOT NULL DEFAULT 'Books',
    local_path   TEXT NOT NULL,
    size         INTEGER NOT NULL DEFAULT 0,
    sha256       TEXT,
    source       TEXT DEFAULT 'manual',
    added_at     INTEGER NOT NULL,
    delivered_at INTEGER
);
CREATE INDEX IF NOT EXISTS idx_inbox_pending ON inbox_items(delivered_at, added_at);

CREATE TABLE IF NOT EXISTS highlights (
    id          TEXT PRIMARY KEY,
    book_title  TEXT NOT NULL,
    book_author TEXT,
    book_md5    TEXT,
    chapter     TEXT,
    quote       TEXT NOT NULL,
    note        TEXT,
    page        TEXT,
    created_at  INTEGER NOT NULL,
    synced_at   INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_hl_book ON highlights(book_title, created_at);

CREATE TABLE IF NOT EXISTS vocab_words (
    word         TEXT PRIMARY KEY,
    book_title   TEXT,
    context      TEXT,
    prev_context TEXT,
    next_context TEXT,
    created_at   INTEGER NOT NULL,
    review_count INTEGER NOT NULL DEFAULT 0,
    due_at       INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS reading_days (
    ymd        TEXT PRIMARY KEY,
    seconds    INTEGER NOT NULL DEFAULT 0,
    pages      INTEGER NOT NULL DEFAULT 0,
    updated_at INTEGER NOT NULL
);
"""


def ensure_dirs() -> None:
    for d in (
        INBOX_STAGING,
        ARTICLES_DIR,
        MAGAZINE_DIR,
        WATCH_DIR,
        WATCH_DIR / "Optimize",
        NOTES_BOOKS_DIR,
        NOTES_VOCAB_DIR,
        AUTO_BACKUP_DIR,
    ):
        d.mkdir(parents=True, exist_ok=True)


def init_extended_schema(conn: sqlite3.Connection) -> None:
    conn.executescript(EXTENDED_SCHEMA)


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


# --- Async Book / Article Inbox ---------------------------------------------

def queue_file_to_inbox(
    conn: sqlite3.Connection,
    src_path: Path,
    dest_subdir: str = "Books",
    filename_override: str | None = None,
    source: str = "manual",
    copy_file: bool = True,
) -> dict:
    ensure_dirs()
    src_path = Path(src_path)
    if not src_path.is_file():
        raise FileNotFoundError(f"missing file: {src_path}")

    safe_sub = re.sub(r"[^A-Za-z0-9._-]", "", (dest_subdir or "Books").strip("/")) or "Books"
    fname = filename_override or src_path.name
    fname = re.sub(r'[\\/:*?"<>|]+', " ", fname).strip()
    if not fname:
        fname = f"book-{int(time.time())}.epub"

    item_id = uuid.uuid4().hex[:14]
    staged = INBOX_STAGING / f"{item_id}_{fname}"
    if copy_file:
        shutil.copy2(src_path, staged)
    else:
        shutil.move(str(src_path), str(staged))

    size = staged.stat().st_size
    digest = _sha256_file(staged)
    now_ts = int(time.time())

    conn.execute(
        "INSERT INTO inbox_items (id, filename, dest_subdir, local_path, size, sha256, source, added_at, delivered_at) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL)",
        (item_id, fname, safe_sub, str(staged), size, digest, source, now_ts),
    )
    return {
        "id": item_id,
        "filename": fname,
        "dest_subdir": safe_sub,
        "size": size,
        "sha256": digest,
        "source": source,
        "added_at": now_ts,
    }


def list_pending_inbox(conn: sqlite3.Connection) -> list[dict]:
    rows = conn.execute(
        "SELECT id, filename, dest_subdir, local_path, size, sha256, source, added_at "
        "FROM inbox_items WHERE delivered_at IS NULL ORDER BY added_at ASC"
    ).fetchall()
    out = []
    for r in rows:
        if Path(r["local_path"]).is_file():
            out.append({
                "id": r["id"],
                "filename": r["filename"],
                "dest_subdir": r["dest_subdir"],
                "size": r["size"],
                "sha256": r["sha256"],
                "source": r["source"],
                "added_at": r["added_at"],
            })
    return out


def get_inbox_item(conn: sqlite3.Connection, item_id: str) -> dict | None:
    r = conn.execute("SELECT * FROM inbox_items WHERE id = ?", (item_id,)).fetchone()
    return dict(r) if r else None


def ack_inbox_items(conn: sqlite3.Connection, item_ids: list[str]) -> int:
    now_ts = int(time.time())
    count = 0
    for iid in item_ids:
        r = conn.execute("SELECT local_path FROM inbox_items WHERE id = ? AND delivered_at IS NULL", (iid,)).fetchone()
        if r:
            conn.execute("UPDATE inbox_items SET delivered_at = ? WHERE id = ?", (now_ts, iid))
            # Keep staged file for 7 days for OPDS/re-download, clean older delivered files lazily
            count += 1
    # Prune delivered staged files older than 7 days
    old_rows = conn.execute(
        "SELECT id, local_path FROM inbox_items WHERE delivered_at IS NOT NULL AND delivered_at < ?",
        (now_ts - 7 * 86400,),
    ).fetchall()
    for r in old_rows:
        Path(r["local_path"]).unlink(missing_ok=True)
    return count


def scan_watch_folder(conn: sqlite3.Connection) -> int:
    """Ingest any book dropped into ~/kindle-inbox/ (or subfolders)."""
    ensure_dirs()
    added = 0
    now = time.time()
    for p in sorted(WATCH_DIR.rglob("*")):
        if not p.is_file() or p.name.startswith("."):
            continue
        if p.suffix.lower() not in ALLOWED_BOOK_EXTS:
            continue
        # Skip files still being written (mtime < 3s ago)
        if now - p.stat().st_mtime < 3.0:
            continue
        rel = p.relative_to(WATCH_DIR)
        parent = rel.parent.name if len(rel.parts) > 1 else ""
        dest_subdir = "Books"
        opt_pdf = False
        if parent.lower() == "optimize":
            dest_subdir = "Academic-PDFs"
            opt_pdf = p.suffix.lower() == ".pdf"
        elif parent in ("Books", "Philosophy", "Academic-PDFs", "Articles", "Magazine"):
            dest_subdir = parent
        elif p.suffix.lower() == ".pdf":
            dest_subdir = "Academic-PDFs"

        try:
            if opt_pdf:
                opt_tmp = INBOX_STAGING / f"opt_{p.name}"
                optimize_pdf(p, opt_tmp, mode="autocrop")
                p.unlink(missing_ok=True)
                queue_file_to_inbox(conn, opt_tmp, dest_subdir=dest_subdir, filename_override=p.name, source="watch-opt", copy_file=False)
            else:
                queue_file_to_inbox(conn, p, dest_subdir=dest_subdir, source="watch", copy_file=False)
            added += 1
            log.info("watch-folder ingested %s -> %s/", p.name, dest_subdir)
        except Exception as exc:
            log.warning("watch-folder failed on %s: %s", p, exc)
    return added


# --- Highlights -> Obsidian Markdown & Vocab -> Anki TSV --------------------

def _safe_md_name(title: str) -> str:
    s = re.sub(r'[\\/:*?"<>|]+', " ", (title or "Untitled")).strip()
    s = re.sub(r"\s+", " ", s)[:100]
    return (s or "Untitled") + ".md"


def sync_knowledge_payload(conn: sqlite3.Connection, payload: dict) -> dict:
    """Ingest highlights, vocabulary builder words, and daily reading stats from Kindle."""
    ensure_dirs()
    now_ts = int(time.time())

    # 1. Highlights
    hl_in = payload.get("highlights") or []
    hl_new = 0
    touched_books: set[str] = set()
    for h in hl_in:
        quote = (h.get("quote") or h.get("text") or "").strip()
        if not quote:
            continue
        book = (h.get("book_title") or h.get("book") or "Unknown Book").strip()
        author = (h.get("book_author") or h.get("author") or "").strip()
        md5 = (h.get("book_md5") or h.get("md5") or "").strip()
        chapter = (h.get("chapter") or "").strip()
        note = (h.get("note") or "").strip()
        page = str(h.get("page") or "")
        created_at = int(h.get("created_at") or now_ts)
        hid = hashlib.sha1(f"{book}|{quote}".encode("utf-8")).hexdigest()[:20]
        cur = conn.execute(
            "INSERT INTO highlights (id, book_title, book_author, book_md5, chapter, quote, note, page, created_at, synced_at) "
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?) "
            "ON CONFLICT(id) DO UPDATE SET note = CASE WHEN excluded.note != '' THEN excluded.note ELSE highlights.note END, "
            "chapter = CASE WHEN excluded.chapter != '' THEN excluded.chapter ELSE highlights.chapter END, "
            "synced_at = excluded.synced_at",
            (hid, book, author, md5, chapter, quote, note, page, created_at, now_ts),
        )
        if cur.rowcount > 0:
            hl_new += 1
        touched_books.add(book)

    # Regenerate clean per-book Markdown files for touched books
    for book in touched_books:
        rows = conn.execute(
            "SELECT book_author, chapter, quote, note, page, created_at FROM highlights "
            "WHERE book_title = ? ORDER BY created_at ASC",
            (book,),
        ).fetchall()
        if not rows:
            continue
        author = next((r["book_author"] for r in rows if r["book_author"]), "")
        md_lines = [
            "---",
            f'title: "{book.replace(chr(34), chr(39))}"',
            f'author: "{author.replace(chr(34), chr(39))}"',
            "source: kindle-koreader",
            f"highlights: {len(rows)}",
            f"updated: {datetime.now(TZ).strftime('%Y-%m-%d %H:%M')}",
            "---",
            "",
            f"# {book}",
        ]
        if author:
            md_lines.append(f"*{author}*")
        md_lines.append("")
        cur_ch = None
        for r in rows:
            ch = r["chapter"] or ""
            if ch and ch != cur_ch:
                md_lines.extend([f"## {ch}", ""])
                cur_ch = ch
            dt_s = datetime.fromtimestamp(r["created_at"], TZ).strftime("%Y-%m-%d")
            pg_s = f" · p. {r['page']}" if r["page"] else ""
            for ql in r["quote"].splitlines():
                md_lines.append(f"> {ql}")
            md_lines.append(f"— *{dt_s}{pg_s}*")
            if r["note"]:
                md_lines.append("")
                md_lines.append(f"**Note:** {r['note']}")
            md_lines.append("")
        (NOTES_BOOKS_DIR / _safe_md_name(book)).write_text("\n".join(md_lines), encoding="utf-8")

    # 2. Vocabulary Builder words -> SQLite + Anki TSV + Markdown
    vocab_in = payload.get("vocab") or []
    vocab_count = 0
    for v in vocab_in:
        word = (v.get("word") or "").strip()
        if not word:
            continue
        book = (v.get("book_title") or v.get("title") or "").strip()
        prev_c = (v.get("prev_context") or "").strip()
        next_c = (v.get("next_context") or "").strip()
        ctx = (v.get("context") or f"{prev_c} **{word}** {next_c}").strip()
        created_at = int(v.get("created_at") or now_ts)
        review_count = int(v.get("review_count") or 0)
        due_at = int(v.get("due_at") or 0)
        conn.execute(
            "INSERT INTO vocab_words (word, book_title, context, prev_context, next_context, created_at, review_count, due_at) "
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?) "
            "ON CONFLICT(word) DO UPDATE SET "
            "context = CASE WHEN excluded.context != '' THEN excluded.context ELSE vocab_words.context END, "
            "book_title = CASE WHEN excluded.book_title != '' THEN excluded.book_title ELSE vocab_words.book_title END, "
            "review_count = MAX(vocab_words.review_count, excluded.review_count), "
            "due_at = MAX(vocab_words.due_at, excluded.due_at)",
            (word, book, ctx, prev_c, next_c, created_at, review_count, due_at),
        )
        vocab_count += 1

    if vocab_count > 0 or not (NOTES_VOCAB_DIR / "anki_deck.tsv").is_file():
        export_vocab_files(conn)

    # 3. Daily Reading Stats
    days_in = payload.get("reading_days") or []
    for d in days_in:
        ymd = str(d.get("ymd") or "").strip()
        if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", ymd):
            continue
        secs = max(0, int(d.get("seconds") or 0))
        pages = max(0, int(d.get("pages") or 0))
        conn.execute(
            "INSERT INTO reading_days (ymd, seconds, pages, updated_at) VALUES (?, ?, ?, ?) "
            "ON CONFLICT(ymd) DO UPDATE SET seconds = MAX(reading_days.seconds, excluded.seconds), "
            "pages = MAX(reading_days.pages, excluded.pages), updated_at = excluded.updated_at",
            (ymd, secs, pages, now_ts),
        )

    return {
        "ok": True,
        "highlights_processed": len(hl_in),
        "books_updated": len(touched_books),
        "vocab_processed": vocab_count,
        "reading_days_processed": len(days_in),
    }


def export_vocab_files(conn: sqlite3.Connection) -> Path:
    ensure_dirs()
    rows = conn.execute(
        "SELECT word, book_title, context, created_at, review_count FROM vocab_words ORDER BY created_at DESC"
    ).fetchall()
    tsv_lines = []
    md_lines = ["# Kindle Vocabulary Deck", "", f"*Total words: {len(rows)}*", ""]
    for r in rows:
        w = r["word"].replace("\t", " ").replace("\n", " ")
        ctx = (r["context"] or "").replace("\t", " ").replace("\n", " ")
        bk = (r["book_title"] or "").replace("\t", " ").replace("\n", " ")
        tsv_lines.append(f"{w}\t{ctx}\t{bk}")
        md_lines.append(f"- **{r['word']}** — {r['context'] or ''} *({r['book_title'] or ''})*")
    tsv_path = NOTES_VOCAB_DIR / "anki_deck.tsv"
    tsv_path.write_text("\n".join(tsv_lines) + ("\n" if tsv_lines else ""), encoding="utf-8")
    (NOTES_VOCAB_DIR / "vocab.md").write_text("\n".join(md_lines) + "\n", encoding="utf-8")
    return tsv_path


def get_reading_stats_summary(conn: sqlite3.Connection) -> dict:
    today = datetime.now(TZ).date()
    today_ymd = today.strftime("%Y-%m-%d")
    week_ago = (today - timedelta(days=6)).strftime("%Y-%m-%d")

    rows = conn.execute(
        "SELECT ymd, seconds, pages FROM reading_days WHERE seconds >= 60 ORDER BY ymd DESC LIMIT 365"
    ).fetchall()
    day_map = {r["ymd"]: (int(r["seconds"]), int(r["pages"])) for r in rows}

    today_secs = day_map.get(today_ymd, (0, 0))[0]
    week_secs = sum(s for ymd, (s, _) in day_map.items() if ymd >= week_ago)

    # Calculate active reading streak (today OR yesterday starts streak)
    streak = 0
    cursor = today if today_ymd in day_map else (today - timedelta(days=1))
    while cursor.strftime("%Y-%m-%d") in day_map:
        streak += 1
        cursor -= timedelta(days=1)

    total_hl = conn.execute("SELECT count(*) AS n FROM highlights").fetchone()["n"]
    total_vocab = conn.execute("SELECT count(*) AS n FROM vocab_words").fetchone()["n"]

    return {
        "streak_days": streak,
        "today_mins": round(today_secs / 60),
        "week_mins": round(week_secs / 60),
        "highlights_total": total_hl,
        "vocab_total": total_vocab,
    }


def get_daily_flashback(conn: sqlite3.Connection) -> dict | None:
    """Deterministic daily highlight flashback (rotates once per day)."""
    rows = conn.execute(
        "SELECT id, book_title, book_author, chapter, quote, created_at FROM highlights "
        "WHERE length(quote) BETWEEN 25 AND 360 ORDER BY id ASC"
    ).fetchall()
    if not rows:
        return None
    day_seed = int(datetime.now(TZ).strftime("%Y%m%d"))
    pick = rows[day_seed % len(rows)]
    return {
        "quote": pick["quote"],
        "book": pick["book_title"],
        "author": pick["book_author"] or "",
        "chapter": pick["chapter"] or "",
        "date": datetime.fromtimestamp(pick["created_at"], TZ).strftime("%b %Y"),
    }


# --- Auto Backups -----------------------------------------------------------

def save_kindle_backup(raw_bytes: bytes, label: str = "pulse") -> dict:
    ensure_dirs()
    stamp = datetime.now(TZ).strftime("%Y-%m-%d_%H%M")
    safe_lbl = re.sub(r"[^a-zA-Z0-9_-]", "", label)[:20] or "pulse"
    out = AUTO_BACKUP_DIR / f"kindle-{safe_lbl}-{stamp}.tar.gz"
    out.write_bytes(raw_bytes)
    # Keep latest 14 backups
    backups = sorted(AUTO_BACKUP_DIR.glob("kindle-*.tar.gz"), key=lambda p: p.stat().st_mtime, reverse=True)
    for old in backups[14:]:
        old.unlink(missing_ok=True)
    return {"ok": True, "file": out.name, "size": len(raw_bytes), "kept": min(len(backups), 14)}


# --- OPDS 1.2 Catalog -------------------------------------------------------

def _opds_dirs() -> dict[str, tuple[str, Path]]:
    return {
        "books": ("Home Hub Books", USER_BOOKS_DIR),
        "articles": ("Clipped Articles", ARTICLES_DIR),
        "magazine": ("Sunday Long-Read Magazine", MAGAZINE_DIR),
        "inbox": ("Kindle Inbox Staging", INBOX_STAGING),
    }


def build_opds_root(base_url: str) -> str:
    now_iso = datetime.now(TZ).strftime("%Y-%m-%dT%H:%M:%SZ")
    entries = []
    for key, (title, dpath) in _opds_dirs().items():
        cnt = sum(1 for p in dpath.glob("*") if p.is_file() and p.suffix.lower() in ALLOWED_BOOK_EXTS) if dpath.is_dir() else 0
        entries.append(f"""  <entry>
    <title>{html.escape(title)} ({cnt})</title>
    <id>urn:kindle-hub:opds:{key}</id>
    <updated>{now_iso}</updated>
    <link rel="subsection" href="{base_url}/opds/{key}" type="application/atom+xml;profile=opds-catalog;kind=acquisition"/>
  </entry>""")
    return f"""<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <id>urn:kindle-hub:opds:root</id>
  <title>Kindle Hub Library</title>
  <updated>{now_iso}</updated>
  <author><name>kindle-hub</name></author>
  <link rel="self" href="{base_url}/opds" type="application/atom+xml;profile=opds-catalog;kind=navigation"/>
  <link rel="start" href="{base_url}/opds" type="application/atom+xml;profile=opds-catalog;kind=navigation"/>
{chr(10).join(entries)}
</feed>
"""


def build_opds_section(base_url: str, section: str) -> str | None:
    sections = _opds_dirs()
    if section not in sections:
        return None
    title, dpath = sections[section]
    now_iso = datetime.now(TZ).strftime("%Y-%m-%dT%H:%M:%SZ")
    files = sorted(
        [p for p in dpath.glob("*") if p.is_file() and p.suffix.lower() in ALLOWED_BOOK_EXTS],
        key=lambda p: p.stat().st_mtime,
        reverse=True,
    ) if dpath.is_dir() else []

    entries = []
    for p in files[:200]:
        mime = (
            "application/epub+zip" if p.suffix.lower() == ".epub" else
            "application/pdf" if p.suffix.lower() == ".pdf" else
            mimetypes.guess_type(p.name)[0] or "application/octet-stream"
        )
        dl_url = f"{base_url}/opds/dl/{section}/{urllib.parse.quote(p.name)}"
        upd = datetime.fromtimestamp(p.stat().st_mtime, TZ).strftime("%Y-%m-%dT%H:%M:%SZ")
        disp = p.stem
        if section == "inbox" and "_" in disp and len(disp.split("_", 1)[0]) == 14:
            disp = disp.split("_", 1)[1]
        entries.append(f"""  <entry>
    <title>{html.escape(disp)}</title>
    <id>urn:kindle-hub:file:{section}:{urllib.parse.quote(p.name)}</id>
    <updated>{upd}</updated>
    <summary>{p.suffix.lstrip('.').upper()} · {round(p.stat().st_size / 1024)} KB</summary>
    <link rel="http://opds-spec.org/acquisition" href="{dl_url}" type="{mime}"/>
  </entry>""")

    return f"""<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <id>urn:kindle-hub:opds:{section}</id>
  <title>{html.escape(title)}</title>
  <updated>{now_iso}</updated>
  <link rel="start" href="{base_url}/opds" type="application/atom+xml;profile=opds-catalog;kind=navigation"/>
  <link rel="self" href="{base_url}/opds/{section}" type="application/atom+xml;profile=opds-catalog;kind=acquisition"/>
{chr(10).join(entries)}
</feed>
"""


def resolve_opds_file(section: str, filename: str) -> Path | None:
    sections = _opds_dirs()
    if section not in sections:
        return None
    base = sections[section][1].resolve()
    cand = (base / Path(filename).name).resolve()
    if cand.parent == base and cand.is_file():
        return cand
    return None


# --- Sunday Long-Read Auto-Scheduler ----------------------------------------

def maybe_run_sunday_digest(conn: sqlite3.Connection, kv_get_fn, kv_set_fn) -> dict | None:
    """Every Sunday after 06:30 Ottawa time, generate & queue the Sunday Long-Read EPUB once."""
    now_dt = datetime.now(TZ)
    if now_dt.weekday() != 6 or (now_dt.hour, now_dt.minute) < (6, 30):
        return None
    ymd = now_dt.strftime("%Y-%m-%d")
    last_ymd, _ = kv_get_fn(conn, "last_sunday_digest_ymd")
    if last_ymd == ymd:
        return None
    log.info("Generating scheduled Weekly Sunday Long-Read Magazine (%s)...", ymd)
    res = generate_sunday_magazine(MAGAZINE_DIR)
    queue_file_to_inbox(conn, Path(res["path"]), dest_subdir="Magazine", filename_override=res["filename"], source="sunday-digest")
    kv_set_fn(conn, "last_sunday_digest_ymd", ymd)
    kv_set_fn(conn, "last_sunday_digest_info", res)
    return res
