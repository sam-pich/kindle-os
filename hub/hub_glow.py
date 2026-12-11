"""Stdlib-only WebSocket client for home-hub glow-web (Keepsmile KS03 LED strip).

Speaks the exact binary wire protocol from ~/glow-web/proto/src/lib.rs over
ws://127.0.0.1:8796/ws using GLOW_SESSION_KEY from ~/.config/glow-web.env.
Zero external dependencies, <50ms roundtrip.
"""

from __future__ import annotations

import base64
import hashlib
import os
import socket
import struct
import time
from pathlib import Path

GLOW_ENV_PATH = Path.home() / ".config" / "glow-web.env"
GLOW_HOST = "127.0.0.1"
GLOW_PORT = 8796

QUERY_FRAME = bytes([0x5F, 0x01, 0x00, 0xF5])

PRESETS: dict[str, dict] = {
    "off": {"label": "Lights Off", "on": False},
    "bedtime": {"label": "Bedtime Dim", "on": True, "r": 255, "g": 95, "b": 15, "bri": 12},
    "reading": {"label": "Reading Warm", "on": True, "r": 255, "g": 185, "b": 95, "bri": 55},
    "bright": {"label": "Full Bright", "on": True, "r": 255, "g": 235, "b": 205, "bri": 100},
}


def enc_power(on: bool) -> bytes:
    return bytes([0x5B, 0xF0 if on else 0x0F, 0x00, 0xB5])


def enc_color(r: int, g: int, b: int, bri: int) -> bytes:
    bri = max(0, min(100, int(bri)))
    return bytes([0x5A, 0x00, 0x01, r & 0xFF, g & 0xFF, b & 0xFF, 0x00, bri, 0x01, 0xA5])


def parse_state(frame: bytes) -> dict | None:
    if len(frame) >= 9 and frame[0] == 0x5F and frame[1] in (0x03, 0x04, 0x06, 0x08):
        return {
            "on": frame[3] == 0xF0,
            "r": frame[4],
            "g": frame[5],
            "b": frame[6],
            "bri": frame[8],
        }
    return None


def _read_session_key() -> str | None:
    if not GLOW_ENV_PATH.is_file():
        return None
    for line in GLOW_ENV_PATH.read_text(encoding="utf-8", errors="ignore").splitlines():
        line = line.strip()
        if line.startswith("GLOW_SESSION_KEY="):
            return line.split("=", 1)[1].strip().strip('"').strip("'")
    return None


def _ws_send_binary(sock: socket.socket, payload: bytes) -> None:
    mask = os.urandom(4)
    n = len(payload)
    if n < 126:
        header = struct.pack("!BB", 0x82, 0x80 | n)
    elif n < 65536:
        header = struct.pack("!BBH", 0x82, 0x80 | 126, n)
    else:
        header = struct.pack("!BBQ", 0x82, 0x80 | 127, n)
    masked = bytes(b ^ mask[i & 3] for i, b in enumerate(payload))
    sock.sendall(header + mask + masked)


def _ws_recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError("ws closed")
        buf.extend(chunk)
    return bytes(buf)


def _ws_recv_frame(sock: socket.socket) -> tuple[int, bytes]:
    b0, b1 = _ws_recv_exact(sock, 2)
    opcode = b0 & 0x0F
    masked = bool(b1 & 0x80)
    length = b1 & 0x7F
    if length == 126:
        length = struct.unpack("!H", _ws_recv_exact(sock, 2))[0]
    elif length == 127:
        length = struct.unpack("!Q", _ws_recv_exact(sock, 8))[0]
    mask = _ws_recv_exact(sock, 4) if masked else b""
    payload = _ws_recv_exact(sock, length)
    if masked:
        payload = bytes(b ^ mask[i & 3] for i, b in enumerate(payload))
    return opcode, payload


def _ws_connect(timeout: float = 2.5) -> socket.socket:
    session_key = _read_session_key()
    if not session_key:
        raise RuntimeError("GLOW_SESSION_KEY missing")
    sock = socket.create_connection((GLOW_HOST, GLOW_PORT), timeout=timeout)
    sock.settimeout(timeout)
    ws_key = base64.b64encode(os.urandom(16)).decode("ascii")
    req = (
        f"GET /ws HTTP/1.1\r\n"
        f"Host: {GLOW_HOST}:{GLOW_PORT}\r\n"
        f"Upgrade: websocket\r\n"
        f"Connection: Upgrade\r\n"
        f"Sec-WebSocket-Key: {ws_key}\r\n"
        f"Sec-WebSocket-Version: 13\r\n"
        f"Cookie: glow_session={session_key}\r\n"
        f"\r\n"
    ).encode("ascii")
    sock.sendall(req)
    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = sock.recv(4096)
        if not chunk:
            sock.close()
            raise RuntimeError("glow-web handshake failed")
        buf += chunk
    status_line = buf.split(b"\r\n", 1)[0].decode("ascii", "replace")
    if " 101 " not in status_line:
        sock.close()
        raise RuntimeError(f"glow-web rejected handshake: {status_line}")
    return sock


def get_state(timeout: float = 1.5) -> dict:
    try:
        sock = _ws_connect(timeout=timeout)
    except Exception as exc:
        return {"available": False, "error": str(exc)}
    try:
        deadline = time.monotonic() + timeout
        state = None
        while time.monotonic() < deadline:
            sock.settimeout(max(0.15, deadline - time.monotonic()))
            try:
                opcode, payload = _ws_recv_frame(sock)
            except socket.timeout:
                break
            except EOFError:
                break
            if opcode == 0x02:
                parsed = parse_state(payload)
                if parsed:
                    state = parsed
                    break
            elif opcode == 0x09:  # ping -> pong
                sock.sendall(bytes([0x8A, 0x80]) + os.urandom(4))
        if state:
            return {"available": True, **state}
        return {"available": True, "on": None, "bri": None}
    finally:
        try:
            sock.close()
        except Exception:
            pass


def apply_preset(preset: str, custom: dict | None = None) -> dict:
    preset = (preset or "").strip().lower()
    if preset == "toggle":
        cur = get_state(timeout=1.2)
        preset = "off" if cur.get("on") else "reading"

    spec = dict(PRESETS[preset]) if preset in PRESETS else (custom or {})
    if not spec:
        raise ValueError(f"unknown glow preset: {preset}")

    sock = _ws_connect(timeout=2.5)
    try:
        want_on = bool(spec.get("on", True))
        _ws_send_binary(sock, enc_power(want_on))
        if want_on and "bri" in spec:
            time.sleep(0.05)
            _ws_send_binary(
                sock,
                enc_color(
                    int(spec.get("r", 255)),
                    int(spec.get("g", 185)),
                    int(spec.get("b", 95)),
                    int(spec.get("bri", 55)),
                ),
            )
        time.sleep(0.12)
        return {
            "ok": True,
            "preset": preset,
            "label": spec.get("label", preset.title()),
            "on": want_on,
            "bri": spec.get("bri", 0 if not want_on else None),
        }
    finally:
        try:
            sock.close()
        except Exception:
            pass
