"""Open-catalog book search & download backend for kindle-hub.

Queries public-domain and open-access EPUB catalogs:
  1. Project Gutenberg OPDS (75,000+ clean EPUB 3 titles)
  2. Internet Archive open-access EPUB texts
"""

from __future__ import annotations

import hashlib
import html
import json
import logging
import re
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path

log = logging.getLogger("kindle-hub.search")

UA = "kindle-hub/2.0 (+https://github.com/sam-pich/kindle-os)"


def _fetch(url: str, timeout: int = 20) -> bytes:
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read()


def sanitize_filename(title: str, author: str = "") -> str:
    s = html.unescape(title or "").strip()
    if author:
        a = html.unescape(author).strip()
        if a and a.lower() not in s.lower():
            s = f"{s} - {a}"
    s = re.sub(r'[\\/:*?"<>|]+', " ", s)
    s = re.sub(r"\s+", " ", s).strip(" .-")
    return (s[:100] or "book").strip()


def _detect_ext(data: bytes, fallback: str = "epub") -> str:
    if data[:4] == b"PK\x03\x04":
        return "epub"
    if data[:5] == b"%PDF-":
        return "pdf"
    return fallback


def _search_gutenberg(query: str, limit: int = 12) -> list[dict]:
    url = f"https://m.gutenberg.org/ebooks/search.opds/?query={urllib.parse.quote(query)}"
    raw = _fetch(url, timeout=12)
    root = ET.fromstring(raw)
    out = []
    for elem in root.iter():
        if elem.tag.split("}")[-1].lower() != "entry":
            continue
        title, author, gid = "", "", ""
        for ch in elem:
            ct = ch.tag.split("}")[-1].lower()
            if ct == "title":
                title = (ch.text or "").strip()
            elif ct == "author":
                for ac in ch:
                    if ac.tag.split("}")[-1].lower() == "name":
                        author = (ac.text or "").strip()
            elif ct == "id":
                m = re.search(r"/ebooks/(\d+)", ch.text or "")
                if m:
                    gid = m.group(1)
            elif ct == "link" and not gid:
                m = re.search(r"/ebooks/(\d+)", ch.attrib.get("href") or "")
                if m:
                    gid = m.group(1)
        if title and gid:
            dl_url = f"https://www.gutenberg.org/ebooks/{gid}.epub3.images"
            out.append({
                "id": hashlib.md5(f"gutenberg:{gid}".encode()).hexdigest(),
                "title": html.unescape(title)[:140],
                "author": html.unescape(author)[:70],
                "year": "",
                "ext": "epub",
                "size": "Gutenberg",
                "download_url": dl_url,
                "source": "gutenberg",
            })
            if len(out) >= limit:
                break
    return out


def _search_internet_archive(query: str, limit: int = 8) -> list[dict]:
    q_expr = f"({query}) AND mediatype:texts AND format:(EPUB)"
    params = urllib.parse.urlencode({
        "q": q_expr,
        "fl[]": ["identifier", "title", "creator", "year"],
        "rows": str(limit),
        "output": "json",
    }, doseq=True)
    url = f"https://archive.org/advancedsearch.php?{params}"
    data = json.loads(_fetch(url, timeout=12).decode("utf-8", "replace"))
    out = []
    for doc in (data.get("response") or {}).get("docs") or []:
        ident = doc.get("identifier")
        title = doc.get("title")
        if isinstance(title, list):
            title = title[0] if title else ""
        creator = doc.get("creator") or ""
        if isinstance(creator, list):
            creator = ", ".join(str(x) for x in creator[:2])
        if ident and title:
            dl_url = f"https://archive.org/download/{urllib.parse.quote(ident)}/{urllib.parse.quote(ident)}.epub"
            out.append({
                "id": hashlib.md5(f"ia:{ident}".encode()).hexdigest(),
                "title": str(title)[:140],
                "author": str(creator)[:70],
                "year": str(doc.get("year") or "")[:4],
                "ext": "epub",
                "size": "Archive.org",
                "download_url": dl_url,
                "source": "archive",
            })
    return out


def search_books(query: str, limit: int = 18) -> list[dict]:
    q = (query or "").strip()
    if not q:
        return []
    results: list[dict] = []
    seen: set[str] = set()
    for fn in (_search_gutenberg, _search_internet_archive):
        try:
            for item in fn(q, limit=12):
                if item["id"] not in seen:
                    seen.add(item["id"])
                    results.append(item)
        except Exception as exc:
            log.warning("catalog search %s failed: %s", fn.__name__, exc)
    return results[:limit]


def download_book(download_url: str, out_dir: Path, title_hint: str = "", author_hint: str = "") -> dict:
    parsed = urllib.parse.urlparse(download_url or "")
    allowed_hosts = ("www.gutenberg.org", "gutenberg.org", "archive.org")
    if parsed.scheme != "https" or parsed.netloc not in allowed_hosts:
        raise ValueError("download_url must point to a supported open catalog host")

    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    raw = _fetch(download_url, timeout=120)
    if len(raw) < 4096 or raw[:64].lstrip().lower().startswith((b"<!doctype html", b"<html")):
        raise RuntimeError("Upstream did not return a valid EPUB/PDF file")

    ext = _detect_ext(raw)
    filename = f"{sanitize_filename(title_hint or 'book', author_hint)}.{ext}"
    out_path = out_dir / filename
    out_path.write_bytes(raw)
    return {
        "path": str(out_path),
        "filename": filename,
        "ext": ext,
        "size": len(raw),
        "source": parsed.netloc,
    }
