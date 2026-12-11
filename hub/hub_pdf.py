"""Smart PDF Optimizer for Kindle Paperwhite 6 (1272x1696 @ 300 DPI).

Modes:
  - autocrop   : Lossless vector/text-preserving margin auto-crop via Ghostscript bbox + Ghostscript crop
  - scan-boost : High-contrast grayscale + white-margin crop + contrast stretch for scanned textbooks
  - reflow     : k2pdfopt reflow tuned specifically to Paperwhite 6 screen geometry (1272x1696, 300dpi)
"""

from __future__ import annotations

import logging
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

log = logging.getLogger("kindle-hub.pdf")

PW6_W = 1272
PW6_H = 1696
PW6_DPI = 300


def _detect_bbox_gs(pdf_path: Path, max_sample_pages: int = 16) -> tuple[float, float, float, float] | None:
    """Use Ghostscript bbox device on sampled pages to find the union content bounding box."""
    cmd = [
        "gs", "-q", "-dNOPAUSE", "-dBATCH", "-sDEVICE=bbox",
        f"-dLastPage={max_sample_pages}",
        str(pdf_path),
    ]
    res = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
    boxes = []
    for line in (res.stderr or "").splitlines():
        m = re.match(r"%%BoundingBox:\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)", line.strip())
        if m:
            x0, y0, x1, y1 = map(float, m.groups())
            if x1 > x0 + 20 and y1 > y0 + 20:
                boxes.append((x0, y0, x1, y1))
    if not boxes:
        return None
    # Use 10th/90th percentile-like trim if enough pages so a stray page number doesn't ruin crop
    xs0 = sorted(b[0] for b in boxes)
    ys0 = sorted(b[1] for b in boxes)
    xs1 = sorted(b[2] for b in boxes)
    ys1 = sorted(b[3] for b in boxes)
    pad = 10.0  # 10 pt breathing margin
    lo = max(0, len(boxes) // 10)
    hi = min(len(boxes) - 1, len(boxes) - 1 - lo)
    return (max(0.0, xs0[lo] - pad), max(0.0, ys0[lo] - pad), xs1[hi] + pad, ys1[hi] + pad)


def optimize_pdf(src: Path, dst: Path, mode: str = "autocrop") -> dict:
    """Optimize a PDF for Kindle Paperwhite 6. Returns metadata dict."""
    src = Path(src)
    dst = Path(dst)
    dst.parent.mkdir(parents=True, exist_ok=True)
    mode = (mode or "autocrop").lower().strip()
    orig_size = src.stat().st_size

    if mode == "reflow" and shutil.which("k2pdfopt"):
        cmd = [
            "k2pdfopt", "-x", "-ui-",
            "-w", str(PW6_W), "-h", str(PW6_H), "-dpi", str(PW6_DPI),
            "-dev", "kpw", "-wrap+", "-ws", "0.2", "-cmax", "1.5", "-g", "0.6",
            "-o", str(dst), str(src),
        ]
        subprocess.run(cmd, check=True, capture_output=True, timeout=300)
        return {
            "mode": "reflow",
            "orig_bytes": orig_size,
            "out_bytes": dst.stat().st_size,
        }

    if mode == "scan-boost" and shutil.which("k2pdfopt"):
        # Native-layout (no reflow) deskew + auto-crop + contrast/gamma boost for scanned books
        cmd = [
            "k2pdfopt", "-x", "-ui-", "-mode", "fitwidth",
            "-w", str(PW6_W), "-h", str(PW6_H), "-dpi", "240",
            "-n-", "-wrap-", "-ac", "-cmax", "2.0", "-g", "0.55", "-s",
            "-o", str(dst), str(src),
        ]
        subprocess.run(cmd, check=True, capture_output=True, timeout=300)
        return {
            "mode": "scan-boost",
            "orig_bytes": orig_size,
            "out_bytes": dst.stat().st_size,
        }

    # Default: fast lossless vector/text margin autocrop via Ghostscript
    bbox = _detect_bbox_gs(src)
    if bbox and shutil.which("gs"):
        x0, y0, x1, y1 = bbox
        w = max(100.0, x1 - x0)
        h = max(100.0, y1 - y0)
        with tempfile.TemporaryDirectory() as td:
            tmp_out = Path(td) / "cropped.pdf"
            ps_crop = f"[/CropBox [{x0:.1f} {y0:.1f} {x1:.1f} {y1:.1f}] /PAGES pdfmark"
            cmd = [
                "gs", "-q", "-o", str(tmp_out),
                "-sDEVICE=pdfwrite",
                "-dCompatibilityLevel=1.5",
                "-dPDFSETTINGS=/ebook",
                "-c", ps_crop,
                "-f", str(src),
            ]
            r = subprocess.run(cmd, capture_output=True, text=True, timeout=180)
            if r.returncode == 0 and tmp_out.is_file() and tmp_out.stat().st_size > 1024:
                shutil.move(str(tmp_out), str(dst))
                return {
                    "mode": "autocrop",
                    "bbox": [round(x0, 1), round(y0, 1), round(x1, 1), round(y1, 1)],
                    "orig_bytes": orig_size,
                    "out_bytes": dst.stat().st_size,
                }

    # Fallback: linearize/optimize via qpdf or plain copy
    if shutil.which("qpdf"):
        r = subprocess.run(["qpdf", "--linearize", str(src), str(dst)], capture_output=True, timeout=120)
        if r.returncode == 0 and dst.is_file():
            return {"mode": "linearize", "orig_bytes": orig_size, "out_bytes": dst.stat().st_size}

    shutil.copy2(src, dst)
    return {"mode": "passthrough", "orig_bytes": orig_size, "out_bytes": dst.stat().st_size}
