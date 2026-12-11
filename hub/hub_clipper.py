"""URL / Substack / ArXiv / Web Article to E-Ink EPUB Clipper for kindle-hub.

Stdlib + Pillow only — zero fragile headless browser needed:
  - Smart readability extraction (HTMLParser DOM tree + content-density scoring)
  - Special handling for Substack, Paul Graham, Wikipedia, and ArXiv (prefers arXiv HTML/ar5iv, falls back to optimized PDF)
  - Downloads and optimizes inline images to crisp 8-bit grayscale JPEGs sized for Kindle PW6
  - Packages clean, valid EPUB 3 + NCX with editorial typography CSS & crisp generated cover
"""

from __future__ import annotations

import hashlib
import html
import io
import logging
import re
import time
import urllib.parse
import urllib.request
import uuid
import zipfile
from dataclasses import dataclass, field
from datetime import datetime
from html.parser import HTMLParser
from pathlib import Path
from zoneinfo import ZoneInfo

try:
    from PIL import Image, ImageDraw, ImageFont, ImageOps
except ImportError:
    Image = None

log = logging.getLogger("kindle-hub.clipper")

TZ = ZoneInfo("America/Toronto")
UA = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Safari/537.36"

VOID_TAGS = {"area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr"}
SKIP_TAGS = {"script", "style", "noscript", "iframe", "svg", "canvas", "form", "nav", "footer", "aside", "button", "select", "textarea", "dialog", "template"}
NOISE_RE = re.compile(
    r"(nav|menu|sidebar|footer|header|comment|share|social|subscribe|newsletter|promo|banner|cookie|popup|modal|related|recommend|advert|sponsor|breadcrumb|signup|paywall-prompt)",
    re.I,
)
KEEP_TAGS = {
    "p", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "pre", "code",
    "ul", "ol", "li", "em", "i", "strong", "b", "u", "s", "sup", "sub",
    "br", "hr", "a", "img", "figure", "figcaption", "table", "thead", "tbody", "tr", "th", "td",
    "dl", "dt", "dd", "section", "article", "div", "span",
}


@dataclass
class Node:
    tag: str
    attrs: dict[str, str] = field(default_factory=dict)
    children: list[Node | str] = field(default_factory=list)
    parent: Node | None = None

    def text_len(self) -> int:
        total = 0
        for c in self.children:
            if isinstance(c, str):
                total += len(c.strip())
            else:
                total += c.text_len()
        return total

    def link_text_len(self) -> int:
        if self.tag == "a":
            return self.text_len()
        total = 0
        for c in self.children:
            if isinstance(c, Node):
                total += c.link_text_len()
        return total

    def plain_text(self) -> str:
        parts = []
        for c in self.children:
            if isinstance(c, str):
                parts.append(c)
            else:
                parts.append(c.plain_text())
        return re.sub(r"\s+", " ", " ".join(parts)).strip()


class _MiniDOMParser(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.root = Node("document")
        self.cur = self.root
        self.skip_depth = 0
        self.title = ""
        self.meta: dict[str, str] = {}
        self._in_title = False

    def handle_starttag(self, tag, attrs):
        tag = tag.lower()
        ad = {k.lower(): (v or "") for k, v in attrs}
        if tag == "title":
            self._in_title = True
        elif tag == "meta":
            k = (ad.get("property") or ad.get("name") or "").lower()
            v = ad.get("content") or ""
            if k and v and k not in self.meta:
                self.meta[k] = v.strip()
        if self.skip_depth > 0:
            if tag not in VOID_TAGS:
                self.skip_depth += 1
            return
        if tag in SKIP_TAGS:
            if tag not in VOID_TAGS:
                self.skip_depth = 1
            return
        node = Node(tag=tag, attrs=ad, parent=self.cur)
        self.cur.children.append(node)
        if tag not in VOID_TAGS:
            self.cur = node

    def handle_endtag(self, tag):
        tag = tag.lower()
        if tag == "title":
            self._in_title = False
        if self.skip_depth > 0:
            self.skip_depth -= 1
            return
        p = self.cur
        while p is not None and p is not self.root:
            if p.tag == tag:
                self.cur = p.parent or self.root
                return
            p = p.parent

    def handle_data(self, data):
        if self._in_title:
            self.title += data
        if self.skip_depth > 0:
            return
        if data:
            self.cur.children.append(data)


def _walk(node: Node):
    yield node
    for c in node.children:
        if isinstance(c, Node):
            yield from _walk(c)


def _is_noisy(node: Node) -> bool:
    cls_id = f"{node.attrs.get('class', '')} {node.attrs.get('id', '')} {node.attrs.get('role', '')}"
    if not cls_id.strip():
        return False
    # Never drop primary article/post containers
    if re.search(r"\b(article|post-content|entry-content|available-content|body-markup|story-body|main-content|prose|content)\b", cls_id, re.I):
        return False
    return bool(NOISE_RE.search(cls_id))


def _score_node(node: Node) -> float:
    if node.tag not in ("article", "main", "div", "section", "td", "body"):
        return -1.0
    if _is_noisy(node):
        return -500.0
    p_count = 0
    p_chars = 0
    commas = 0
    for c in node.children:
        if isinstance(c, Node):
            if c.tag in ("p", "blockquote", "pre", "li"):
                t = c.plain_text()
                if len(t) >= 30:
                    p_count += 1
                    p_chars += len(t)
                    commas += t.count(",")
            elif c.tag in ("div", "section"):
                # shallow nested paragraphs
                for gc in c.children:
                    if isinstance(gc, Node) and gc.tag == "p":
                        t = gc.plain_text()
                        if len(t) >= 30:
                            p_count += 1
                            p_chars += len(t) * 0.7
    total_len = max(1, node.text_len())
    link_ratio = node.link_text_len() / total_len
    if link_ratio > 0.55 and p_chars < 600:
        return -100.0
    bonus = 1.0
    if node.tag in ("article", "main"):
        bonus = 1.45
    cls_id = f"{node.attrs.get('class', '')} {node.attrs.get('id', '')}"
    if re.search(r"(article|entry|post|body|content|prose|available-content|ltx_document)", cls_id, re.I):
        bonus *= 1.35
    score = (p_chars + p_count * 45 + commas * 12) * bonus * (1.0 - min(0.7, link_ratio))
    return score


def _fetch_bytes(url: str, timeout: int = 20) -> tuple[bytes, str]:
    req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept": "text/html,application/xhtml+xml,*/*;q=0.8"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        ctype = resp.headers.get("Content-Type", "")
        return resp.read(), ctype


def _optimize_image(raw: bytes, max_w: int = 1000) -> tuple[bytes, str] | None:
    if not raw or len(raw) < 256:
        return None
    if Image is None:
        return (raw, "image/jpeg") if raw[:2] == b"\xff\xd8" else None
    try:
        im = Image.open(io.BytesIO(raw))
        if im.width < 48 or im.height < 48:
            return None  # skip tiny icons/trackers
        if im.mode in ("RGBA", "LA", "P"):
            bg = Image.new("RGB", im.size, (255, 255, 255))
            im_rgba = im.convert("RGBA")
            bg.paste(im_rgba, mask=im_rgba.split()[-1])
            im = bg
        im = ImageOps.grayscale(im)
        if im.width > max_w:
            nh = max(1, int(im.height * (max_w / im.width)))
            im = im.resize((max_w, nh), Image.Resampling.LANCZOS)
        out = io.BytesIO()
        im.save(out, format="JPEG", quality=82, optimize=True)
        return out.getvalue(), "image/jpeg"
    except Exception:
        return None


def _render_clean_xhtml(node: Node, base_url: str, images: dict[str, tuple[bytes, str]], max_imgs: int = 24) -> str:
    if isinstance(node, str):
        return html.escape(node)
    if node.tag in SKIP_TAGS or _is_noisy(node):
        return ""
    tag = node.tag
    if tag == "img":
        if len(images) >= max_imgs:
            return ""
        src = (
            node.attrs.get("src")
            or node.attrs.get("data-src")
            or node.attrs.get("data-original")
            or ""
        ).strip()
        if not src or src.startswith("data:"):
            return ""
        abs_url = urllib.parse.urljoin(base_url, src)
        img_id = "img_" + hashlib.md5(abs_url.encode("utf-8")).hexdigest()[:12] + ".jpg"
        if img_id not in images:
            try:
                raw, _ = _fetch_bytes(abs_url, timeout=10)
                opt = _optimize_image(raw)
                if not opt:
                    return ""
                images[img_id] = opt
            except Exception:
                return ""
        alt = html.escape(node.attrs.get("alt") or "")
        return f'<p class="imgwrap"><img src="images/{img_id}" alt="{alt}"/></p>'

    if tag in ("br", "hr"):
        return f"<{tag}/>"

    inner = "".join(_render_clean_xhtml(c, base_url, images, max_imgs) for c in node.children)
    if tag not in KEEP_TAGS:
        return inner
    if tag in ("div", "section", "article", "span"):
        # Unwrap redundant containers cleanly
        if not inner.strip():
            return ""
        return f"<{tag}>{inner}</{tag}>" if tag in ("section", "article") else inner
    if tag == "a":
        href = (node.attrs.get("href") or "").strip()
        if href.startswith(("http://", "https://")):
            return f'<a href="{html.escape(href)}">{inner}</a>'
        return inner
    if tag in ("p", "li", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6") and not inner.strip():
        return ""
    return f"<{tag}>{inner}</{tag}>"


def extract_article(url: str) -> dict:
    """Fetch a URL and extract clean title, author, domain, date, XHTML body, and bundled images."""
    orig_url = url.strip()
    # Special ArXiv handling: convert /abs/ID or /pdf/ID -> /html/ID (or ar5iv fallback)
    arxiv_m = re.match(r"https?://(?:www\.)?arxiv\.org/(?:abs|pdf|html)/([0-9]{4}\.[0-9]{4,5}(?:v\d+)?)", orig_url)
    fetch_urls = [orig_url]
    if arxiv_m:
        aid = arxiv_m.group(1)
        fetch_urls = [f"https://arxiv.org/html/{aid}", f"https://ar5iv.labs.arxiv.org/html/{aid}", orig_url]

    raw_bytes = b""
    ctype = ""
    used_url = orig_url
    for candidate in fetch_urls:
        try:
            b, ct = _fetch_bytes(candidate, timeout=22)
            if len(b) > 1024:
                raw_bytes, ctype, used_url = b, ct, candidate
                break
        except Exception as exc:
            log.warning("clip fetch %s failed: %s", candidate, exc)

    if not raw_bytes:
        raise RuntimeError(f"Failed to fetch URL: {orig_url}")

    # Direct PDF URL?
    if raw_bytes[:5] == b"%PDF-" or "application/pdf" in ctype.lower():
        return {"is_pdf": True, "pdf_bytes": raw_bytes, "url": used_url}

    text = raw_bytes.decode("utf-8", errors="replace")
    parser = _MiniDOMParser()
    parser.feed(text)

    title = (
        parser.meta.get("og:title")
        or parser.meta.get("twitter:title")
        or parser.meta.get("citation_title")
        or parser.title
        or urllib.parse.urlparse(used_url).netloc
    ).strip()
    title = re.sub(r"\s+", " ", html.unescape(title))
    # Strip trailing " | Site Name" if super long
    if " | " in title and len(title) > 50:
        title = title.split(" | ", 1)[0].strip()

    author = (
        parser.meta.get("author")
        or parser.meta.get("article:author")
        or parser.meta.get("citation_author")
        or parser.meta.get("og:site_name")
        or urllib.parse.urlparse(used_url).netloc.replace("www.", "")
    ).strip()
    author = re.sub(r"\s+", " ", html.unescape(author))

    domain = urllib.parse.urlparse(used_url).netloc.replace("www.", "")

    best_node = None
    best_score = -1e9
    for n in _walk(parser.root):
        sc = _score_node(n)
        if sc > best_score:
            best_score = sc
            best_node = n

    if best_node is None or best_node.text_len() < 150:
        # Fallback to <body>
        for n in _walk(parser.root):
            if n.tag == "body":
                best_node = n
                break
        if best_node is None:
            best_node = parser.root

    images: dict[str, tuple[bytes, str]] = {}
    body_xhtml = _render_clean_xhtml(best_node, used_url, images)
    if len(re.sub(r"<[^>]+>", "", body_xhtml).strip()) < 80:
        # Plain paragraph fallback
        plain = best_node.plain_text()
        body_xhtml = f"<p>{html.escape(plain)}</p>"

    return {
        "is_pdf": False,
        "title": title[:160],
        "author": author[:90],
        "domain": domain,
        "url": orig_url,
        "body_xhtml": body_xhtml,
        "images": images,
        "date": datetime.now(TZ).strftime("%Y-%m-%d"),
    }


EPUB_CSS = """
body {
    font-family: serif;
    line-height: 1.48;
    margin: 0 0.4em;
    color: #000;
}
h1, h2, h3, h4 {
    font-family: sans-serif;
    line-height: 1.2;
    margin-top: 1.2em;
    margin-bottom: 0.45em;
    page-break-after: avoid;
}
h1.art-title {
    font-size: 1.55em;
    margin-top: 0.2em;
    margin-bottom: 0.25em;
}
.art-meta {
    font-family: sans-serif;
    font-size: 0.82em;
    color: #444;
    border-bottom: 1px solid #999;
    padding-bottom: 0.55em;
    margin-bottom: 1.1em;
}
p {
    margin: 0.55em 0;
    text-align: justify;
    hyphens: auto;
}
blockquote {
    margin: 0.8em 0 0.8em 1em;
    padding-left: 0.8em;
    border-left: 2px solid #555;
    font-style: italic;
}
pre, code {
    font-family: monospace;
    font-size: 0.86em;
}
pre {
    white-space: pre-wrap;
    background: #f2f2f2;
    padding: 0.55em;
    border-left: 2px solid #888;
}
p.imgwrap {
    text-align: center;
    margin: 0.9em 0;
}
img {
    max-width: 100%;
    height: auto;
}
hr {
    border: none;
    border-top: 1px solid #888;
    margin: 1.2em 25%;
}
a { color: #000; text-decoration: underline; }
"""


def _make_cover_jpeg(title: str, subtitle: str, kicker: str = "KINDLE CLIPPER") -> bytes | None:
    if Image is None:
        return None
    W, H = 900, 1200
    im = Image.new("L", (W, H), 252)
    draw = ImageDraw.Draw(im)
    # Minimal editorial border & top accent rule
    draw.rectangle([44, 44, W - 44, H - 44], outline=40, width=3)
    draw.rectangle([58, 58, W - 58, H - 58], outline=170, width=1)
    draw.rectangle([90, 130, 260, 138], fill=20)

    def load_font(size: int, bold: bool = False):
        candidates = (
            [
                "/usr/share/fonts/truetype/dejavu/DejaVuSerif-Bold.ttf",
                "/usr/share/fonts/truetype/liberation/LiberationSerif-Bold.ttf",
                "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
            ]
            if bold
            else [
                "/usr/share/fonts/truetype/dejavu/DejaVuSerif.ttf",
                "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
            ]
        )
        for p in candidates:
            if Path(p).is_file():
                try:
                    return ImageFont.truetype(p, size)
                except Exception:
                    pass
        return ImageFont.load_default()

    f_kicker = load_font(26, bold=True)
    f_title = load_font(56, bold=True)
    f_sub = load_font(30, bold=False)

    draw.text((90, 165), kicker.upper(), fill=80, font=f_kicker)

    # Word-wrap title
    words = (title or "Untitled").split()
    lines = []
    cur = ""
    for w in words:
        test = (cur + " " + w).strip()
        bbox = draw.textbbox((0, 0), test, font=f_title)
        if bbox[2] - bbox[0] <= W - 180 or not cur:
            cur = test
        else:
            lines.append(cur)
            cur = w
        if len(lines) >= 7:
            break
    if cur and len(lines) < 7:
        lines.append(cur)

    y = 260
    for ln in lines:
        draw.text((90, y), ln, fill=10, font=f_title)
        y += 74

    draw.line([(90, H - 230), (W - 90, H - 230)], fill=150, width=2)
    draw.text((90, H - 195), (subtitle or "")[:55], fill=70, font=f_sub)

    out = io.BytesIO()
    im.save(out, format="JPEG", quality=88)
    return out.getvalue()


def build_epub(
    out_path: Path,
    book_title: str,
    book_author: str,
    chapters: list[dict],
    kicker: str = "ARTICLE",
    description: str = "",
) -> Path:
    """Package one or more chapters into a clean valid EPUB 3 file."""
    out_path = Path(out_path)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    book_id = f"urn:uuid:{uuid.uuid4()}"
    now_iso = datetime.now(TZ).strftime("%Y-%m-%dT%H:%M:%SZ")

    all_images: dict[str, tuple[bytes, str]] = {}
    for ch in chapters:
        for img_name, payload in (ch.get("images") or {}).items():
            all_images[img_name] = payload

    cover_bytes = _make_cover_jpeg(book_title, f"{book_author}  ·  {datetime.now(TZ).strftime('%b %d, %Y')}", kicker=kicker)

    manifest_items = [
        '<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>',
        '<item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>',
        '<item id="css" href="style.css" media-type="text/css"/>',
    ]
    spine_items = []
    nav_links = []
    ncx_points = []

    if cover_bytes:
        manifest_items.append('<item id="cover-img" href="images/cover.jpg" media-type="image/jpeg" properties="cover-image"/>')
        manifest_items.append('<item id="cover" href="cover.xhtml" media-type="application/xhtml+xml"/>')
        spine_items.append('<itemref idref="cover"/>')

    for idx, ch in enumerate(chapters, 1):
        cid = f"ch{idx:02d}"
        fname = f"{cid}.xhtml"
        manifest_items.append(f'<item id="{cid}" href="{fname}" media-type="application/xhtml+xml"/>')
        spine_items.append(f'<itemref idref="{cid}"/>')
        ctitle = html.escape(ch.get("title") or f"Article {idx}")
        nav_links.append(f'<li><a href="{fname}">{ctitle}</a></li>')
        ncx_points.append(
            f'<navPoint id="np-{idx}" playOrder="{idx}">'
            f'<navLabel><text>{ctitle}</text></navLabel>'
            f'<content src="{fname}"/></navPoint>'
        )

    for idx, (img_name, (_, mime)) in enumerate(all_images.items(), 1):
        manifest_items.append(f'<item id="img{idx}" href="images/{img_name}" media-type="{mime}"/>')

    opf = f"""<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:identifier id="uid">{book_id}</dc:identifier>
    <dc:title>{html.escape(book_title)}</dc:title>
    <dc:creator>{html.escape(book_author)}</dc:creator>
    <dc:language>en</dc:language>
    <dc:description>{html.escape(description or book_title)}</dc:description>
    <meta property="dcterms:modified">{now_iso}</meta>
    {'<meta name="cover" content="cover-img"/>' if cover_bytes else ''}
  </metadata>
  <manifest>
    {'    '.join(manifest_items)}
  </manifest>
  <spine toc="ncx">
    {'    '.join(spine_items)}
  </spine>
</package>
"""

    nav_xhtml = f"""<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE html>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
<head><title>Contents</title><link rel="stylesheet" href="style.css"/></head>
<body>
  <nav epub:type="toc" id="toc">
    <h1>Contents</h1>
    <ol>{''.join(nav_links)}</ol>
  </nav>
</body>
</html>
"""

    toc_ncx = f"""<?xml version="1.0" encoding="UTF-8"?>
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
  <head><meta name="dtb:uid" content="{book_id}"/></head>
  <docTitle><text>{html.escape(book_title)}</text></docTitle>
  <navMap>{''.join(ncx_points)}</navMap>
</ncx>
"""

    container_xml = """<?xml version="1.0" encoding="UTF-8"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>
"""

    with zipfile.ZipFile(out_path, "w") as zf:
        zf.writestr("mimetype", "application/epub+zip", compress_type=zipfile.ZIP_STORED)
        zf.writestr("META-INF/container.xml", container_xml, compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/content.opf", opf, compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/nav.xhtml", nav_xhtml, compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/toc.ncx", toc_ncx, compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/style.css", EPUB_CSS, compress_type=zipfile.ZIP_DEFLATED)

        if cover_bytes:
            zf.writestr("OEBPS/images/cover.jpg", cover_bytes, compress_type=zipfile.ZIP_DEFLATED)
            cover_xhtml = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE html>
<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Cover</title>
<style>body{margin:0;padding:0;text-align:center;}img{max-width:100%;max-height:100vh;}</style></head>
<body><img src="images/cover.jpg" alt="Cover"/></body></html>"""
            zf.writestr("OEBPS/cover.xhtml", cover_xhtml, compress_type=zipfile.ZIP_DEFLATED)

        for idx, ch in enumerate(chapters, 1):
            ctitle = html.escape(ch.get("title") or f"Article {idx}")
            meta_bits = [b for b in [ch.get("author"), ch.get("domain"), ch.get("date")] if b]
            meta_line = html.escape("  ·  ".join(meta_bits))
            body = ch.get("body_xhtml") or ""
            ch_xhtml = f"""<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE html>
<html xmlns="http://www.w3.org/1999/xhtml">
<head><title>{ctitle}</title><link rel="stylesheet" href="style.css"/></head>
<body>
  <h1 class="art-title">{ctitle}</h1>
  <div class="art-meta">{meta_line}</div>
  {body}
</body>
</html>
"""
            zf.writestr(f"OEBPS/ch{idx:02d}.xhtml", ch_xhtml, compress_type=zipfile.ZIP_DEFLATED)

        for img_name, (img_bytes, _) in all_images.items():
            zf.writestr(f"OEBPS/images/{img_name}", img_bytes, compress_type=zipfile.ZIP_DEFLATED)

    return out_path


def clip_url_to_file(url: str, out_dir: Path, title_override: str = "") -> dict:
    """Clip a web article / Substack / ArXiv URL into a crisp EPUB (or optimized PDF) in out_dir."""
    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    art = extract_article(url)

    if art.get("is_pdf"):
        from hub_pdf import optimize_pdf
        slug = re.sub(r"[^\w\s-]", "", title_override or Path(urllib.parse.urlparse(url).path).stem or "document")
        slug = re.sub(r"\s+", " ", slug).strip()[:80] or "clipped-paper"
        raw_pdf = out_dir / f"{slug}.raw.pdf"
        final_pdf = out_dir / f"{slug}.pdf"
        raw_pdf.write_bytes(art["pdf_bytes"])
        try:
            optimize_pdf(raw_pdf, final_pdf, mode="autocrop")
        finally:
            raw_pdf.unlink(missing_ok=True)
        return {
            "title": slug,
            "filename": final_pdf.name,
            "path": str(final_pdf),
            "size": final_pdf.stat().st_size,
            "format": "pdf",
        }

    title = (title_override or art["title"]).strip()
    safe = re.sub(r'[\\/:*?"<>|]+', " ", title)
    safe = re.sub(r"\s+", " ", safe).strip(" .-")[:85] or "article"
    out_path = out_dir / f"{safe}.epub"
    build_epub(
        out_path=out_path,
        book_title=title,
        book_author=art["author"],
        chapters=[art],
        kicker=art["domain"] or "ARTICLE",
        description=f"Clipped from {url}",
    )
    return {
        "title": title,
        "author": art["author"],
        "domain": art["domain"],
        "filename": out_path.name,
        "path": str(out_path),
        "size": out_path.stat().st_size,
        "format": "epub",
    }
