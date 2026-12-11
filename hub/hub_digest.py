"""Weekly Sunday Long-Read Magazine EPUB generator for kindle-hub.

Curated philosophy, psychology, essays & deep-dive RSS/Atom/Substack feeds
stored in ~/.config/kindle-hub/digest_feeds.json (editable via Web UI or file).
Generates a clean Sunday Magazine EPUB with TOC + Cover, auto-prunes old issues > 28 days.
"""

from __future__ import annotations

import email.utils
import html
import json
import logging
import re
import time
import urllib.request
import xml.etree.ElementTree as ET
from datetime import datetime, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo

from hub_clipper import UA, build_epub, extract_article

log = logging.getLogger("kindle-hub.digest")

TZ = ZoneInfo("America/Toronto")
CONFIG_DIR = Path.home() / ".config" / "kindle-hub"
FEEDS_PATH = CONFIG_DIR / "digest_feeds.json"

DEFAULT_FEEDS = [
    {"name": "Aeon Essays", "url": "https://aeon.co/feed.rss", "category": "Philosophy & Ideas", "max_items": 3, "enabled": True},
    {"name": "Psyche", "url": "https://psyche.co/feed", "category": "Psychology", "max_items": 2, "enabled": True},
    {"name": "Works in Progress", "url": "https://worksinprogress.substack.com/feed", "category": "Deep Dives", "max_items": 2, "enabled": True},
    {"name": "Quanta Magazine", "url": "https://api.quantamagazine.org/feed/", "category": "Science & Math", "max_items": 2, "enabled": True},
    {"name": "Astral Codex Ten", "url": "https://www.astralcodexten.com/feed", "category": "Essays", "max_items": 2, "enabled": True},
    {"name": "Paul Graham Essays", "url": "http://www.aaronsw.com/2002/feeds/pgessays.rss", "category": "Essays", "max_items": 1, "enabled": True},
    {"name": "Farnam Street", "url": "https://fs.blog/feed/", "category": "Mental Models", "max_items": 2, "enabled": True},
]


def load_feeds() -> list[dict]:
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    if not FEEDS_PATH.is_file():
        save_feeds(DEFAULT_FEEDS)
        return list(DEFAULT_FEEDS)
    try:
        data = json.loads(FEEDS_PATH.read_text(encoding="utf-8"))
        if isinstance(data, list):
            return data
    except Exception as exc:
        log.warning("failed reading digest_feeds.json: %s", exc)
    return list(DEFAULT_FEEDS)


def save_feeds(feeds: list[dict]) -> None:
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    FEEDS_PATH.write_text(json.dumps(feeds, indent=2), encoding="utf-8")


def _strip_ns(tag: str) -> str:
    return tag.split("}", 1)[-1].lower() if "}" in tag else tag.lower()


def _parse_date(val: str | None) -> float | None:
    if not val:
        return None
    val = val.strip()
    try:
        return email.utils.parsedate_to_datetime(val).timestamp()
    except Exception:
        pass
    try:
        return datetime.fromisoformat(val.replace("Z", "+00:00")).timestamp()
    except Exception:
        return None


def _parse_feed_entries(xml_bytes: bytes) -> list[dict]:
    root = ET.fromstring(xml_bytes)
    entries = []
    for elem in root.iter():
        t = _strip_ns(elem.tag)
        if t not in ("item", "entry"):
            continue
        title = ""
        link = ""
        pub_ts = None
        content_html = ""
        for ch in elem:
            ct = _strip_ns(ch.tag)
            if ct == "title" and not title:
                title = (ch.text or "").strip()
            elif ct == "link":
                href = ch.attrib.get("href")
                rel = ch.attrib.get("rel", "alternate")
                if href and rel in ("alternate", ""):
                    link = href.strip()
                elif not link and (ch.text or "").strip().startswith("http"):
                    link = ch.text.strip()
            elif ct in ("pubdate", "published", "updated", "date") and pub_ts is None:
                pub_ts = _parse_date(ch.text)
            elif ct in ("encoded", "content") and len(ch.text or "") > len(content_html):
                content_html = ch.text or ""
            elif ct in ("description", "summary") and not content_html:
                content_html = ch.text or ""
        if title and link:
            entries.append({
                "title": html.unescape(re.sub(r"\s+", " ", title)),
                "link": link,
                "pub_ts": pub_ts,
                "content_html": content_html,
            })
    return entries


def generate_sunday_magazine(out_dir: Path, lookback_days: int = 10, max_articles: int = 12) -> dict:
    """Compile recent long-read articles from configured feeds into a Magazine EPUB."""
    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    feeds = [f for f in load_feeds() if f.get("enabled", True) and f.get("url")]

    now_dt = datetime.now(TZ)
    cutoff_ts = (now_dt - timedelta(days=lookback_days)).timestamp()

    chapters = []
    seen_urls: set[str] = set()

    for feed in feeds:
        if len(chapters) >= max_articles:
            break
        fname = feed.get("name") or "Feed"
        furl = feed["url"]
        per_feed_max = int(feed.get("max_items") or 2)
        try:
            req = urllib.request.Request(furl, headers={"User-Agent": UA})
            with urllib.request.urlopen(req, timeout=15) as resp:
                xml_bytes = resp.read()
            entries = _parse_feed_entries(xml_bytes)
        except Exception as exc:
            log.warning("digest feed %s failed: %s", fname, exc)
            continue

        # Sort newest first; prefer entries inside lookback window, else take latest 1
        fresh = [e for e in entries if e["pub_ts"] is None or e["pub_ts"] >= cutoff_ts]
        candidates = fresh[:per_feed_max] if fresh else entries[:1]

        added_here = 0
        for ent in candidates:
            if len(chapters) >= max_articles or added_here >= per_feed_max:
                break
            link = ent["link"]
            if link in seen_urls:
                continue
            seen_urls.add(link)
            try:
                art = extract_article(link)
                if art.get("is_pdf"):
                    continue
                plain_len = len(re.sub(r"<[^>]+>", "", art.get("body_xhtml") or "").strip())
                if plain_len < 600 and len(ent["content_html"]) > 600:
                    # Fallback to RSS full HTML payload
                    art["body_xhtml"] = ent["content_html"]
                elif plain_len < 400:
                    continue
                art["author"] = f"{fname} · {art.get('author') or ''}".strip(" ·")
                chapters.append(art)
                added_here += 1
            except Exception as exc:
                log.warning("digest article %s failed: %s", link, exc)

    if not chapters:
        raise RuntimeError("No digest articles could be fetched from configured feeds")

    date_str = now_dt.strftime("%Y-%m-%d")
    title = f"Sunday Long-Read — {now_dt.strftime('%b %d, %Y')}"
    filename = f"Sunday Long-Read {date_str}.epub"
    out_path = out_dir / filename
    build_epub(
        out_path=out_path,
        book_title=title,
        book_author="Curated Weekly Magazine",
        chapters=chapters,
        kicker="SUNDAY LONG-READ",
        description=f"{len(chapters)} curated long-form essays for {date_str}",
    )

    # Auto-prune local issues older than 28 days
    prune_cutoff = time.time() - 28 * 86400
    for old in out_dir.glob("Sunday Long-Read *.epub"):
        if old != out_path and old.stat().st_mtime < prune_cutoff:
            old.unlink(missing_ok=True)

    return {
        "title": title,
        "filename": filename,
        "path": str(out_path),
        "articles": len(chapters),
        "titles": [c["title"] for c in chapters],
        "size": out_path.stat().st_size,
        "generated_at": int(time.time()),
    }
