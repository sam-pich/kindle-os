#!/usr/bin/env python3
"""Kindle Hub on home-hub: ultra-lightweight LAN service for Kindle Paperwhite 6.

Provides:
  - GET  /v1/time           Sub-second LAN clock reference for zero-drift RTC sync
  - GET  /v1/dashboard      Pre-cached Ottawa weather + Google Calendar agenda + sync health
  - POST /v1/snapshot       Compatible single-snapshot Goodreads receiver (store-and-forward)
  - POST /v1/snapshots      Batch JSON / JSONL Goodreads receiver (1-roundtrip flush from Kindle)
  - POST /v1/calendar/sync  Seed/update Google Calendar events (JSON array from gcalendar CLI)
  - GET  /v1/status         Hub health, queue depth, weather/calendar freshness, PC relay state

Stdlib-only Python 3 (~12 MB RSS, 0% idle CPU). Never blocks the Kindle on upstream internet or PC.
"""

from __future__ import annotations

import hmac
import ipaddress
import json
import logging
import os
import re
import socket
import sqlite3
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from zoneinfo import ZoneInfo

import hub_features as hf
from hub_webui import WEBUI_HTML

log = logging.getLogger("kindle-hub")

TZ_NAME = os.environ.get("KINDLE_HUB_TZ", "America/Toronto")
TZ = ZoneInfo(TZ_NAME)

LAT = float(os.environ.get("KINDLE_HUB_LAT", "45.43"))
LON = float(os.environ.get("KINDLE_HUB_LON", "-75.66"))
CITY = os.environ.get("KINDLE_HUB_CITY", "Ottawa")

BIND_HOST = os.environ.get("KINDLE_HUB_BIND", "0.0.0.0")
BIND_PORT = int(os.environ.get("KINDLE_HUB_PORT", "47770"))

BASE_DIR = Path(os.environ.get("KINDLE_HUB_DIR", Path.home() / "kindle-hub"))
CONFIG_DIR = Path(os.environ.get("KINDLE_HUB_CONFIG", Path.home() / ".config" / "kindle-hub"))
DB_PATH = BASE_DIR / "hub.sqlite3"
TOKEN_PATH = CONFIG_DIR / "token"
ICS_URLS_PATH = CONFIG_DIR / "ics_urls"

PC_HOST = os.environ.get("KINDLE_HUB_PC_HOST", "192.168.1.93")
PC_GRSYNC_URL = os.environ.get("PC_GRSYNC_URL", f"http://{PC_HOST}:47770")
SELF_EMAIL = os.environ.get("KINDLE_HUB_SELF_EMAIL", "").strip().lower()
PC_PORT = 47770

WEATHER_TTL_S = 15 * 60
RELAY_INTERVAL_S = 60
MAX_BODY = 128 * 1024 * 1024  # allow PDF/EPUB/backup uploads up to 128 MB

ALLOWED_NETWORKS = (
    ipaddress.ip_network("127.0.0.0/8"),
    ipaddress.ip_network("192.168.0.0/16"),
    ipaddress.ip_network("10.0.0.0/8"),
    ipaddress.ip_network("100.64.0.0/10"),  # Tailscale
)

WMO_LABELS = {
    0: ("Clear", "sun"),
    1: ("Mostly clear", "sun"),
    2: ("Partly cloudy", "cloud-sun"),
    3: ("Overcast", "cloud"),
    45: ("Fog", "fog"),
    48: ("Rime fog", "fog"),
    51: ("Light drizzle", "rain"),
    53: ("Drizzle", "rain"),
    55: ("Heavy drizzle", "rain"),
    56: ("Freezing drizzle", "sleet"),
    57: ("Freezing drizzle", "sleet"),
    61: ("Light rain", "rain"),
    63: ("Rain", "rain"),
    65: ("Heavy rain", "rain"),
    66: ("Freezing rain", "sleet"),
    67: ("Freezing rain", "sleet"),
    71: ("Light snow", "snow"),
    73: ("Snow", "snow"),
    75: ("Heavy snow", "snow"),
    77: ("Flurries", "snow"),
    80: ("Rain showers", "rain"),
    81: ("Showers", "rain"),
    82: ("Heavy showers", "rain"),
    85: ("Snow showers", "snow"),
    86: ("Heavy snow", "snow"),
    95: ("Thunderstorm", "storm"),
    96: ("Hail storm", "storm"),
    99: ("Thunderstorm", "storm"),
}
SNOW_CODES = {71, 73, 75, 77, 85, 86}
RAIN_CODES = {51, 53, 55, 56, 57, 61, 63, 65, 66, 67, 80, 81, 82, 95, 96, 99}

SCHEMA = """
CREATE TABLE IF NOT EXISTS kv (
    key        TEXT PRIMARY KEY,
    value      TEXT NOT NULL,
    updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS calendar_events (
    uid        TEXT PRIMARY KEY,
    cal_name   TEXT NOT NULL,
    summary    TEXT NOT NULL,
    location   TEXT,
    start_ts   INTEGER NOT NULL,
    end_ts     INTEGER NOT NULL,
    all_day    INTEGER NOT NULL DEFAULT 0,
    start_date TEXT,
    end_date   TEXT,
    updated_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_cal_time ON calendar_events(start_ts, end_ts);

CREATE TABLE IF NOT EXISTS gr_events (
    event_id     TEXT PRIMARY KEY,
    md5          TEXT NOT NULL,
    title        TEXT,
    percent      REAL NOT NULL DEFAULT 0,
    status       TEXT,
    payload      TEXT NOT NULL,
    received_at  INTEGER NOT NULL,
    forwarded_at INTEGER
);
CREATE INDEX IF NOT EXISTS idx_gr_pending ON gr_events(forwarded_at, received_at);
"""

_db_lock = threading.Lock()


@contextmanager
def db_conn():
    BASE_DIR.mkdir(parents=True, exist_ok=True)
    with _db_lock:
        conn = sqlite3.connect(str(DB_PATH), timeout=30)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA journal_mode=WAL")
        conn.executescript(SCHEMA)
        hf.init_extended_schema(conn)
        try:
            yield conn
            conn.commit()
        finally:
            conn.close()


def kv_get(conn: sqlite3.Connection, key: str):
    row = conn.execute("SELECT value, updated_at FROM kv WHERE key = ?", (key,)).fetchone()
    if not row:
        return None, 0
    try:
        return json.loads(row["value"]), int(row["updated_at"])
    except Exception:
        return None, 0


def kv_set(conn: sqlite3.Connection, key: str, value, now: int | None = None):
    conn.execute(
        "INSERT INTO kv (key, value, updated_at) VALUES (?, ?, ?) "
        "ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at",
        (key, json.dumps(value), int(now if now is not None else time.time())),
    )


def read_token() -> str:
    try:
        return TOKEN_PATH.read_text().strip()
    except OSError:
        return ""


def is_client_allowed(ip_str: str) -> bool:
    try:
        ip = ipaddress.ip_address(ip_str)
    except ValueError:
        return False
    if ip.version == 6 and ip.ipv4_mapped:
        ip = ip.ipv4_mapped
    return any(ip in net for net in ALLOWED_NETWORKS)


def fmt_temp(val: float | int | None) -> str:
    if val is None:
        return "--"
    n = int(round(float(val)))
    if n < 0:
        return f"\u2212{abs(n)}\u00b0"
    return f"{n}\u00b0"


# --- Weather Engine ---------------------------------------------------------

def _build_outlook(now_dt: datetime, cur_code: int, hourly: dict, today_low: float | None, today_high: float | None) -> str:
    times = hourly.get("time") or []
    codes = hourly.get("weather_code") or []
    pops = hourly.get("precipitation_probability") or []
    precips = hourly.get("precipitation") or []
    snows = hourly.get("snowfall") or []

    now_hour_iso = now_dt.strftime("%Y-%m-%dT%H:00")
    start_idx = 0
    for idx, t_str in enumerate(times):
        if t_str >= now_hour_iso:
            start_idx = idx
            break

    window = range(start_idx, min(start_idx + 12, len(times)))
    if cur_code in SNOW_CODES:
        clear_hr = None
        for i in window:
            if (codes[i] if i < len(codes) else 0) not in SNOW_CODES and (snows[i] if i < len(snows) else 0) < 0.05:
                clear_hr = times[i][11:16]
                break
        total_snow = sum(float(snows[i] or 0) for i in window if i < len(snows))
        if clear_hr:
            return f"Snowing now \u00b7 tapers around {clear_hr}"
        if total_snow >= 0.5:
            return f"Snow continuing ({total_snow:.1f} cm next 12h)"
        return "Light flurries continuing"

    if cur_code in RAIN_CODES:
        clear_hr = None
        for i in window:
            if (codes[i] if i < len(codes) else 0) not in RAIN_CODES and (precips[i] if i < len(precips) else 0) < 0.1:
                clear_hr = times[i][11:16]
                break
        return f"Raining now \u00b7 tapers around {clear_hr}" if clear_hr else "Rain continuing next several hours"

    first_snow = None
    total_snow = 0.0
    first_rain = None
    max_pop = 0
    for i in window:
        c = int(codes[i] or 0) if i < len(codes) else 0
        sn = float(snows[i] or 0) if i < len(snows) else 0.0
        pr = float(precips[i] or 0) if i < len(precips) else 0.0
        pop = int(pops[i] or 0) if i < len(pops) else 0
        max_pop = max(max_pop, pop)
        total_snow += sn
        if first_snow is None and (sn >= 0.1 or (c in SNOW_CODES and pop >= 40)):
            first_snow = times[i][11:16]
        if first_rain is None and (pr >= 0.2 or (c in RAIN_CODES and pop >= 50)):
            first_rain = (times[i][11:16], pop)

    if first_snow:
        if total_snow >= 0.5:
            return f"Snow starting ~{first_snow} ({total_snow:.1f} cm expected)"
        return f"Flurries possible around {first_snow}"
    if first_rain:
        return f"Rain likely around {first_rain[0]} ({first_rain[1]}%)"

    if now_dt.hour >= 17 and today_low is not None:
        return f"Dry next 12h \u00b7 Low {fmt_temp(today_low)}C overnight"
    if today_high is not None and today_low is not None:
        return f"Dry next 12h \u00b7 High {fmt_temp(today_high)} / Low {fmt_temp(today_low)}"
    return "Dry and calm over the next 12 hours"


def fetch_weather_live() -> dict:
    url = (
        f"https://api.open-meteo.com/v1/forecast"
        f"?latitude={LAT}&longitude={LON}"
        f"&current=temperature_2m,apparent_temperature,weather_code,wind_speed_10m,is_day"
        f"&hourly=temperature_2m,precipitation_probability,precipitation,snowfall,weather_code"
        f"&daily=weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max,snowfall_sum"
        f"&timezone=America%2FToronto&forecast_days=4"
    )
    req = urllib.request.Request(url, headers={"User-Agent": "kindle-hub/1.0"})
    with urllib.request.urlopen(req, timeout=8) as resp:
        raw = json.loads(resp.read().decode("utf-8"))

    now_dt = datetime.now(TZ)
    cur = raw.get("current") or {}
    daily = raw.get("daily") or {}
    hourly = raw.get("hourly") or {}

    cur_code = int(cur.get("weather_code") or 0)
    cond_label, cond_icon = WMO_LABELS.get(cur_code, ("Cloudy", "cloud"))

    d_times = daily.get("time") or []
    d_max = daily.get("temperature_2m_max") or []
    d_min = daily.get("temperature_2m_min") or []
    d_code = daily.get("weather_code") or []
    d_pop = daily.get("precipitation_probability_max") or []

    today_high = d_max[0] if d_max else None
    today_low = d_min[0] if d_min else None
    tonight_low = d_min[1] if (now_dt.hour >= 17 and len(d_min) > 1) else today_low

    forecast = []
    for i in range(1, min(4, len(d_times))):
        dt_day = datetime.strptime(d_times[i], "%Y-%m-%d")
        f_code = int(d_code[i] or 0) if i < len(d_code) else 0
        f_label, f_icon = WMO_LABELS.get(f_code, ("Cloudy", "cloud"))
        short_cond = (
            "Snow" if f_code in SNOW_CODES else
            "Rain" if f_code in RAIN_CODES else
            "Clear" if f_code in (0, 1) else
            "Pt cldy" if f_code == 2 else
            "Cloudy"
        )
        forecast.append({
            "day": dt_day.strftime("%a").upper(),
            "cond": short_cond,
            "icon": f_icon,
            "high": fmt_temp(d_max[i] if i < len(d_max) else None),
            "low": fmt_temp(d_min[i] if i < len(d_min) else None),
            "pop": int(d_pop[i] or 0) if i < len(d_pop) else 0,
        })

    outlook = _build_outlook(now_dt, cur_code, hourly, tonight_low, today_high)
    payload = {
        "city": CITY,
        "temp": fmt_temp(cur.get("temperature_2m")),
        "temp_num": round(float(cur.get("temperature_2m") or 0)),
        "feels_like": fmt_temp(cur.get("apparent_temperature")),
        "condition": cond_label,
        "icon": cond_icon,
        "wind_kmh": int(round(float(cur.get("wind_speed_10m") or 0))),
        "high": fmt_temp(today_high),
        "low": fmt_temp(today_low),
        "outlook": outlook,
        "forecast": forecast,
        "fetched_at": int(time.time()),
    }
    with db_conn() as conn:
        kv_set(conn, "weather", payload, payload["fetched_at"])
    return payload


def get_weather_cached() -> dict | None:
    with db_conn() as conn:
        data, updated = kv_get(conn, "weather")
    if data and (time.time() - updated) < WEATHER_TTL_S * 4:
        return data
    try:
        return fetch_weather_live()
    except Exception as exc:
        log.warning("live weather fallback failed: %s", exc)
        return data


# --- Calendar Engine --------------------------------------------------------

def compact_location(loc: str | None) -> str | None:
    if not loc:
        return None
    s = loc.strip()
    if not s or s.startswith("http://") or s.startswith("https://"):
        return "Online" if s.startswith("http") else None
    # uOttawa building + street + room: "STEM -150 Louis Pasteur 224" -> "STEM 224"
    m = re.match(r"^([A-Z]{2,6})\s*-\s*\d+\s+[A-Za-z][A-Za-z\s.-]+?\s+(\d+[A-Z]?)$", s)
    if m:
        return f"{m.group(1)} {m.group(2)}"
    # Direct building-room: "FSS-4015" -> "FSS 4015"
    m2 = re.match(r"^([A-Z]{2,6})-(\d+[A-Z]?)$", s)
    if m2:
        return f"{m2.group(1)} {m2.group(2)}"
    s = re.sub(r"\bHall\b", "", s)
    s = re.sub(r"[,\s]+Ottawa\b.*$", "", s, flags=re.IGNORECASE)
    s = re.sub(r"\s+", " ", s).strip(" ,-")
    if len(s) > 28:
        s = s[:26].rstrip() + "\u2026"
    return s or None


def clean_title(summary: str | None) -> str:
    s = (summary or "Untitled").strip()
    s = re.sub(r"\s+-\s+Lecture\s*(\([A-Z0-9]+\))?", lambda m: f" \u00b7 Lec {m.group(1)}" if m.group(1) else " \u00b7 Lecture", s)
    s = re.sub(r"\s+", " ", s)
    return s


def should_skip_gcal_event(ev: dict) -> bool:
    if ev.get("status") == "cancelled":
        return True
    desc = (ev.get("description") or "").upper()
    if "NOT ENROLLED" in desc or "WAITLISTED" in desc:
        return True
    for att in ev.get("attendees") or []:
        if (att.get("self") or (SELF_EMAIL and (att.get("email") or "").lower() == SELF_EMAIL)):
            if att.get("responseStatus") == "declined":
                return True
    return False


def ingest_gcal_events(cal_name: str, items: list[dict] | None, replace_cal: bool = True) -> int:
    now_ts = int(time.time())
    rows = []
    for ev in (items or []):
        if not isinstance(ev, dict) or should_skip_gcal_event(ev):
            continue
        uid = str(ev.get("id") or ev.get("iCalUID") or uuid.uuid4())
        uid_key = f"{cal_name}:{uid}"
        start_obj = ev.get("start") or {}
        end_obj = ev.get("end") or {}
        summary = clean_title(ev.get("summary"))
        location = compact_location(ev.get("location"))

        if "date" in start_obj and "dateTime" not in start_obj:
            s_date = start_obj["date"]
            e_date = end_obj.get("date") or s_date
            s_dt = datetime.strptime(s_date, "%Y-%m-%d").replace(tzinfo=TZ)
            e_dt = datetime.strptime(e_date, "%Y-%m-%d").replace(tzinfo=TZ)
            rows.append((uid_key, cal_name, summary, location, int(s_dt.timestamp()), int(e_dt.timestamp()), 1, s_date, e_date, now_ts))
        elif "dateTime" in start_obj:
            s_dt = datetime.fromisoformat(start_obj["dateTime"]).astimezone(TZ)
            e_dt = datetime.fromisoformat(end_obj.get("dateTime") or start_obj["dateTime"]).astimezone(TZ)
            rows.append((uid_key, cal_name, summary, location, int(s_dt.timestamp()), int(e_dt.timestamp()), 0, s_dt.strftime("%Y-%m-%d"), e_dt.strftime("%Y-%m-%d"), now_ts))

    with db_conn() as conn:
        if replace_cal:
            conn.execute("DELETE FROM calendar_events WHERE cal_name = ?", (cal_name,))
        conn.executemany(
            "INSERT OR REPLACE INTO calendar_events "
            "(uid, cal_name, summary, location, start_ts, end_ts, all_day, start_date, end_date, updated_at) "
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            rows,
        )
        kv_set(conn, "calendar_synced_at", now_ts, now_ts)
    return len(rows)


def _fmt_hhmm(ts: int) -> str:
    return datetime.fromtimestamp(ts, TZ).strftime("%H:%M")


def _format_day_events(rows: list[sqlite3.Row], day_start_ts: int, day_end_ts: int, now_ts: int, hide_ended: bool, next_uid: str | None) -> tuple[list[dict], int]:
    done_count = 0
    out = []
    prev_end_ts = None

    for r in rows:
        all_day = bool(r["all_day"])
        s_ts = int(r["start_ts"])
        e_ts = int(r["end_ts"])
        if not all_day and e_ts <= now_ts and hide_ended:
            done_count += 1
            continue
        is_now = (not all_day) and (s_ts <= now_ts < e_ts)
        is_next = (r["uid"] == next_uid)
        if all_day:
            time_label = "ALL DAY"
        elif s_ts == e_ts:
            time_label = _fmt_hhmm(max(s_ts, day_start_ts))
        else:
            time_label = f"{_fmt_hhmm(max(s_ts, day_start_ts))}\u2013{_fmt_hhmm(min(e_ts, day_end_ts))}"

        gap_min = 0
        if not all_day and prev_end_ts is not None and s_ts - prev_end_ts >= 90 * 60:
            gap_min = (s_ts - prev_end_ts) // 60
        if not all_day:
            prev_end_ts = max(prev_end_ts or 0, e_ts)

        out.append({
            "time": time_label,
            "title": r["summary"],
            "location": r["location"],
            "all_day": all_day,
            "is_now": is_now,
            "is_next": is_next,
            "cal": r["cal_name"],
            "gap_min": gap_min,
        })
    return out, done_count


def build_calendar_view(now_ts: int | None = None) -> dict:
    now_ts = int(now_ts if now_ts is not None else time.time())
    now_dt = datetime.fromtimestamp(now_ts, TZ)
    today_start = now_dt.replace(hour=0, minute=0, second=0, microsecond=0)
    tomorrow_start = today_start + timedelta(days=1)
    day2_start = today_start + timedelta(days=2)
    week_end = today_start + timedelta(days=8)

    t0 = int(today_start.timestamp())
    t1 = int(tomorrow_start.timestamp())
    t2 = int(day2_start.timestamp())
    t_week = int(week_end.timestamp())

    with db_conn() as conn:
        rows = conn.execute(
            "SELECT * FROM calendar_events WHERE end_ts > ? AND start_ts < ? "
            "ORDER BY all_day DESC, start_ts ASC, summary ASC",
            (t0, t_week),
        ).fetchall()
        _, cal_synced_at = kv_get(conn, "calendar_synced_at")

    # Find active or next timed event
    active_row = None
    next_row = None
    for r in rows:
        if r["all_day"]:
            continue
        if r["start_ts"] <= now_ts < r["end_ts"]:
            active_row = r
            break
        if r["start_ts"] > now_ts:
            next_row = r
            break

    highlight_uid = (active_row or next_row)["uid"] if (active_row or next_row) else None

    if active_row:
        mins_left = max(1, (int(active_row["end_ts"]) - now_ts + 30) // 60)
        next_badge = f"NOW \u00b7 {mins_left}M LEFT" if mins_left < 90 else f"NOW \u00b7 UNTIL {_fmt_hhmm(active_row['end_ts'])}"
    elif next_row:
        delta_m = max(1, (int(next_row["start_ts"]) - now_ts + 30) // 60)
        if delta_m < 60:
            next_badge = f"NEXT IN {delta_m}M"
        elif delta_m < 18 * 60:
            h, m = divmod(delta_m, 60)
            next_badge = f"NEXT IN {h}H {m:02d}M" if m else f"NEXT IN {h}H"
        else:
            nd = datetime.fromtimestamp(next_row["start_ts"], TZ)
            next_badge = f"NEXT \u00b7 {nd.strftime('%a').upper()} {nd.strftime('%H:%M')}"
    else:
        next_badge = "CLEAR AHEAD"

    today_rows = [r for r in rows if r["start_ts"] < t1 and r["end_ts"] > t0]
    tmrw_rows = [r for r in rows if r["start_ts"] < t2 and r["end_ts"] > t1]

    today_events, today_done = _format_day_events(today_rows, t0, t1, now_ts, hide_ended=True, next_uid=highlight_uid)
    tmrw_events, _ = _format_day_events(tmrw_rows, t1, t2, now_ts, hide_ended=False, next_uid=highlight_uid)

    sections = [
        {
            "heading": f"TODAY \u00b7 {today_start.strftime('%a %b').upper()} {today_start.day}",
            "is_today": True,
            "done_count": today_done,
            "events": today_events[:5],
        },
        {
            "heading": f"TOMORROW \u00b7 {tomorrow_start.strftime('%a %b').upper()} {tomorrow_start.day}",
            "is_today": False,
            "done_count": 0,
            "events": tmrw_events[:5],
        },
    ]

    # If Today + Tomorrow has <= 2 events total, show the next day with events so you can plan ahead
    if len(today_events) + len(tmrw_events) <= 2:
        for extra_d in range(2, 7):
            ds = today_start + timedelta(days=extra_d)
            de = ds + timedelta(days=1)
            ds_t, de_t = int(ds.timestamp()), int(de.timestamp())
            d_rows = [r for r in rows if r["start_ts"] < de_t and r["end_ts"] > ds_t]
            if d_rows:
                d_evs, _ = _format_day_events(d_rows, ds_t, de_t, now_ts, hide_ended=False, next_uid=highlight_uid)
                if d_evs:
                    sections.append({
                        "heading": f"{ds.strftime('%A \u00b7 %b').upper()} {ds.day}",
                        "is_today": False,
                        "done_count": 0,
                        "events": d_evs[:3],
                    })
                    break

    # Also include 7 full days with epoch timestamps so the Kindle can advance days
    # and live-countdown offline for a full week without turning Wi-Fi on!
    rolling_days = []
    for d_off in range(0, 7):
        ds = today_start + timedelta(days=d_off)
        de = ds + timedelta(days=1)
        ds_t, de_t = int(ds.timestamp()), int(de.timestamp())
        d_rows = [r for r in rows if r["start_ts"] < de_t and r["end_ts"] > ds_t]
        day_evs = []
        for r in d_rows:
            all_day = bool(r["all_day"])
            s_ts, e_ts = int(r["start_ts"]), int(r["end_ts"])
            if all_day:
                t_lbl = "ALL DAY"
            elif s_ts == e_ts:
                t_lbl = _fmt_hhmm(max(s_ts, ds_t))
            else:
                t_lbl = f"{_fmt_hhmm(max(s_ts, ds_t))}\u2013{_fmt_hhmm(min(e_ts, de_t))}"
            day_evs.append({
                "uid": r["uid"],
                "start_ts": s_ts,
                "end_ts": e_ts,
                "time": t_lbl,
                "title": r["summary"],
                "location": r["location"],
                "all_day": all_day,
            })
        rolling_days.append({
            "date": ds.strftime("%Y-%m-%d"),
            "short_date": f"{ds.strftime('%a %b').upper()} {ds.day}",
            "full_date": f"{ds.strftime('%A \u00b7 %b').upper()} {ds.day}",
            "events": day_evs,
        })

    return {
        "next_badge": next_badge,
        "sections": sections,
        "days": rolling_days,
        "synced_at": cal_synced_at,
    }


# --- Goodreads Store-and-Forward Engine -------------------------------------

def normalize_snapshot(raw: dict) -> dict:
    if not isinstance(raw, dict):
        raise ValueError("snapshot must be a JSON object")
    md5 = str(raw.get("md5") or "").strip()
    if not md5:
        raise ValueError("md5 is required")
    try:
        percent = float(raw.get("percent") or 0.0)
    except (TypeError, ValueError):
        percent = 0.0
    percent = min(max(percent, 0.0), 1.0)
    data = dict(raw)
    data["md5"] = md5
    data["percent"] = percent
    data["title"] = (str(raw.get("title") or "").strip()) or None
    authors = raw.get("authors")
    if isinstance(authors, list):
        authors = "\n".join(str(a) for a in authors)
    data["authors"] = (str(authors or "").strip()) or None
    sent_at = int(raw.get("sent_at") or time.time())
    data["sent_at"] = sent_at
    event_id = str(raw.get("event_id") or "").strip()
    if not event_id:
        seed = f"{md5}|{sent_at}|{percent:.5f}|{data.get('status') or ''}"
        event_id = str(uuid.uuid5(uuid.NAMESPACE_URL, seed))
    data["event_id"] = event_id
    return data


def store_snapshots(items: list[dict]) -> dict:
    now_ts = int(time.time())
    stored = 0
    with db_conn() as conn:
        for raw in items:
            snap = normalize_snapshot(raw)
            # Coalesce redundant unfowarded non-complete snapshots for the same book
            if snap.get("status") != "complete":
                conn.execute(
                    "DELETE FROM gr_events WHERE md5 = ? AND forwarded_at IS NULL "
                    "AND COALESCE(status, '') != 'complete' AND event_id != ? AND percent <= ?",
                    (snap["md5"], snap["event_id"], snap["percent"]),
                )
            cur = conn.execute(
                "INSERT OR IGNORE INTO gr_events "
                "(event_id, md5, title, percent, status, payload, received_at, forwarded_at) "
                "VALUES (?, ?, ?, ?, ?, ?, ?, NULL)",
                (
                    snap["event_id"],
                    snap["md5"],
                    snap["title"],
                    snap["percent"],
                    snap.get("status"),
                    json.dumps(snap),
                    now_ts,
                ),
            )
            if cur.rowcount > 0:
                stored += 1
        pending = conn.execute("SELECT count(*) AS n FROM gr_events WHERE forwarded_at IS NULL").fetchone()["n"]
    # Trigger non-blocking relay attempt in background
    threading.Thread(target=relay_to_pc_once, daemon=True).start()
    return {"accepted": len(items), "stored": stored, "hub_pending": pending}


def _pc_tcp_alive(timeout: float = 1.2) -> bool:
    try:
        with socket.create_connection((PC_HOST, PC_PORT), timeout=timeout):
            return True
    except OSError:
        return False


_relay_lock = threading.Lock()


def relay_to_pc_once() -> int:
    if not _relay_lock.acquire(blocking=False):
        return 0
    try:
        token = read_token()
        if not token:
            return 0
        with db_conn() as conn:
            pending = conn.execute(
                "SELECT event_id, payload FROM gr_events WHERE forwarded_at IS NULL ORDER BY received_at ASC LIMIT 50"
            ).fetchall()
        if not pending and not _pc_tcp_alive(0.8):
            return 0
        if not _pc_tcp_alive(1.2):
            return 0

        forwarded = 0
        now_ts = int(time.time())
        for row in pending:
            body = row["payload"].encode("utf-8")
            req = urllib.request.Request(
                f"{PC_GRSYNC_URL}/v1/snapshot",
                data=body,
                method="POST",
                headers={
                    "Authorization": f"Bearer {token}",
                    "Content-Type": "application/json",
                    "Content-Length": str(len(body)),
                },
            )
            try:
                with urllib.request.urlopen(req, timeout=4) as resp:
                    if 200 <= resp.status < 300:
                        with db_conn() as conn:
                            conn.execute(
                                "UPDATE gr_events SET forwarded_at = ? WHERE event_id = ?",
                                (now_ts, row["event_id"]),
                            )
                        forwarded += 1
                    else:
                        break
            except Exception as exc:
                log.warning("relay to PC stopped: %s", exc)
                break

        # Refresh PC status when PC is awake
        try:
            sreq = urllib.request.Request(
                f"{PC_GRSYNC_URL}/v1/status",
                headers={"Authorization": f"Bearer {token}"},
            )
            with urllib.request.urlopen(sreq, timeout=3) as sresp:
                pc_status = json.loads(sresp.read().decode("utf-8"))
                with db_conn() as conn:
                    kv_set(conn, "pc_grsync_status", pc_status, now_ts)
        except Exception:
            pass

        if forwarded:
            log.info("relayed %d Goodreads snapshot(s) to PC", forwarded)
        return forwarded
    finally:
        _relay_lock.release()


def get_goodreads_summary() -> dict:
    with db_conn() as conn:
        pending = conn.execute("SELECT count(*) AS n FROM gr_events WHERE forwarded_at IS NULL").fetchone()["n"]
        total = conn.execute("SELECT count(*) AS n FROM gr_events").fetchone()["n"]
        last_row = conn.execute(
            "SELECT title, percent, status, received_at, forwarded_at FROM gr_events ORDER BY received_at DESC LIMIT 1"
        ).fetchone()
        pc_status, pc_updated = kv_get(conn, "pc_grsync_status")

    session = (pc_status or {}).get("session", "unknown")
    label = "Synced"
    if session == "logged_out":
        label = "Sign-in needed"
    elif pending > 0:
        label = f"Saved on Hub ({pending})"
    elif total == 0:
        label = "Ready"

    return {
        "label": label,
        "hub_pending": pending,
        "total": total,
        "pc_session": session,
        "pc_checked_at": pc_updated,
        "last_book": dict(last_row) if last_row else None,
    }


# --- Optional Autonomous ICS Feed Poller ------------------------------------

_ICS_WEEKDAYS = {"MO": 0, "TU": 1, "WE": 2, "TH": 3, "FR": 4, "SA": 5, "SU": 6}


def _parse_ics_dt(raw_val: str, tzid: str | None) -> tuple[int, bool, str]:
    val = raw_val.strip()
    if re.fullmatch(r"\d{8}", val):
        dt = datetime.strptime(val, "%Y%m%d").replace(tzinfo=TZ)
        return int(dt.timestamp()), True, dt.strftime("%Y-%m-%d")
    try:
        z_tz = timezone.utc if val.endswith("Z") else (ZoneInfo(tzid) if tzid else TZ)
    except Exception:
        z_tz = TZ
    clean = val.rstrip("Z")
    dt = datetime.strptime(clean[:15], "%Y%m%dT%H%M%S").replace(tzinfo=z_tz).astimezone(TZ)
    return int(dt.timestamp()), False, dt.strftime("%Y-%m-%d")


def _unescape_ics(s: str) -> str:
    return (
        s.replace("\\n", "\n")
        .replace("\\N", "\n")
        .replace("\\,", ",")
        .replace("\\;", ";")
        .replace("\\\\", "\\")
    )


def _expand_rrule(s_ts: int, dur: int, all_day: bool, rrule: str, exdates: set[int], horizon_start: int, horizon_end: int) -> list[tuple[int, int, str, str]]:
    params: dict[str, str] = {}
    for part in rrule.split(";"):
        if "=" in part:
            k, v = part.split("=", 1)
            params[k.upper()] = v.upper()

    freq = params.get("FREQ", "")
    interval = max(1, int(params.get("INTERVAL", "1") or "1"))
    max_count = int(params["COUNT"]) if "COUNT" in params and params["COUNT"].isdigit() else 2000
    until_ts = horizon_end
    if "UNTIL" in params:
        try:
            u_ts, u_all_day, _ = _parse_ics_dt(params["UNTIL"], None)
            until_ts = (u_ts + 86399) if u_all_day else u_ts
        except Exception:
            pass
    stop_ts = min(until_ts, horizon_end)

    start_dt = datetime.fromtimestamp(s_ts, TZ)
    raw_starts: list[datetime] = []

    if freq == "DAILY":
        cur = start_dt
        while len(raw_starts) < max_count and int(cur.timestamp()) <= stop_ts:
            raw_starts.append(cur)
            cur = cur + timedelta(days=interval)
    elif freq == "WEEKLY":
        byday_raw = params.get("BYDAY", "")
        bydays = [_ICS_WEEKDAYS[d[-2:]] for d in byday_raw.split(",") if len(d) >= 2 and d[-2:] in _ICS_WEEKDAYS]
        if not bydays:
            bydays = [start_dt.weekday()]
        bydays = sorted(set(bydays))
        # Align to Monday of start_dt's week
        week_monday = start_dt - timedelta(days=start_dt.weekday())
        w_idx = 0
        while len(raw_starts) < max_count:
            base_monday = week_monday + timedelta(weeks=w_idx * interval)
            if int(base_monday.timestamp()) > stop_ts + 7 * 86400:
                break
            for wd in bydays:
                cand = (base_monday + timedelta(days=wd)).replace(
                    hour=start_dt.hour, minute=start_dt.minute, second=start_dt.second, tzinfo=TZ
                )
                cand_ts = int(cand.timestamp())
                if cand_ts < s_ts:
                    continue
                if cand_ts > stop_ts or len(raw_starts) >= max_count:
                    break
                raw_starts.append(cand)
            w_idx += 1
            if w_idx > 600:
                break
    elif freq == "YEARLY":
        yr = start_dt.year
        while len(raw_starts) < max_count:
            try:
                cand = start_dt.replace(year=yr)
            except ValueError:
                yr += interval
                continue
            if int(cand.timestamp()) > stop_ts:
                break
            raw_starts.append(cand)
            yr += interval
    elif freq == "MONTHLY":
        yr, mo = start_dt.year, start_dt.month
        while len(raw_starts) < max_count:
            try:
                cand = start_dt.replace(year=yr, month=mo)
                if int(cand.timestamp()) > stop_ts:
                    break
                raw_starts.append(cand)
            except ValueError:
                pass
            mo += interval
            while mo > 12:
                mo -= 12
                yr += 1
    else:
        raw_starts = [start_dt]

    out = []
    for dt in raw_starts:
        occ_s = int(dt.timestamp())
        if occ_s in exdates:
            continue
        occ_e = occ_s + dur
        if occ_e >= horizon_start and occ_s <= horizon_end:
            sd = dt.strftime("%Y-%m-%d")
            ed = datetime.fromtimestamp(occ_e, TZ).strftime("%Y-%m-%d")
            out.append((occ_s, occ_e, sd, ed))
    return out


def refresh_ics_feeds_if_configured() -> int:
    if not ICS_URLS_PATH.is_file():
        return 0
    urls = [ln.strip() for ln in ICS_URLS_PATH.read_text().splitlines() if ln.strip() and not ln.strip().startswith("#")]
    if not urls:
        return 0
    now_ts = int(time.time())
    horizon_start = now_ts - 2 * 86400
    horizon_end = now_ts + 60 * 86400
    total_rows = 0
    any_ok = False

    for idx, url in enumerate(urls):
        cal_name = f"ics_{idx}"
        req = urllib.request.Request(url, headers={"User-Agent": "kindle-hub/1.0"})
        with urllib.request.urlopen(req, timeout=12) as resp:
            raw_ics = resp.read().decode("utf-8", errors="replace")

        unfolded = re.sub(r"\r?\n[ \t]", "", raw_ics)
        blocks = unfolded.split("BEGIN:VEVENT")[1:]

        # Track RECURRENCE-ID overrides so overridden base slots don't duplicate
        overrides: set[tuple[str, int]] = set()
        parsed_events = []

        for blk in blocks:
            body = blk.split("END:VEVENT", 1)[0]
            props: dict[str, tuple[str, str | None]] = {}
            multi_lines: dict[str, list[tuple[str, str, str | None]]] = {}

            for line in body.splitlines():
                if ":" not in line:
                    continue
                k_part, v_part = line.split(":", 1)
                parts = k_part.split(";")
                key = parts[0].upper()
                tzid = None
                for p in parts[1:]:
                    if p.upper().startswith("TZID="):
                        tzid = p.split("=", 1)[1]
                val_s = v_part.strip()
                props[key] = (val_s, tzid)
                multi_lines.setdefault(key, []).append((k_part, val_s, tzid))

            if (props.get("STATUS") or ("", None))[0].upper() == "CANCELLED":
                # Still record RECURRENCE-ID if a single occurrence of a series was cancelled!
                if "UID" in props and "RECURRENCE-ID" in props:
                    try:
                        rec_ts, _, _ = _parse_ics_dt(*props["RECURRENCE-ID"])
                        overrides.add((props["UID"][0], rec_ts))
                    except Exception:
                        pass
                continue

            # Skip events declined by the configured calendar owner
            declined = False
            for k_raw, v_raw, _ in multi_lines.get("ATTENDEE", []):
                if SELF_EMAIL and SELF_EMAIL in v_raw.lower() and "PARTSTAT=DECLINED" in k_raw.upper():
                    declined = True
                    break
            if declined:
                if "UID" in props and "RECURRENCE-ID" in props:
                    try:
                        rec_ts, _, _ = _parse_ics_dt(*props["RECURRENCE-ID"])
                        overrides.add((props["UID"][0], rec_ts))
                    except Exception:
                        pass
                continue

            desc_txt = _unescape_ics((props.get("DESCRIPTION") or ("", None))[0]).upper()
            if "NOT ENROLLED" in desc_txt or "WAITLISTED" in desc_txt:
                continue
            if "DTSTART" not in props:
                continue

            try:
                s_ts, all_day, s_date = _parse_ics_dt(*props["DTSTART"])
                if "DTEND" in props:
                    e_ts, _, e_date = _parse_ics_dt(*props["DTEND"])
                else:
                    e_ts, e_date = (s_ts + 86400 if all_day else s_ts), s_date
            except Exception:
                continue

            uid_base = (props.get("UID") or (str(uuid.uuid4()), None))[0]
            rec_ts = None
            if "RECURRENCE-ID" in props:
                try:
                    rec_ts, _, _ = _parse_ics_dt(*props["RECURRENCE-ID"])
                    overrides.add((uid_base, rec_ts))
                except Exception:
                    pass

            exdates: set[int] = set()
            for _, ex_val, ex_tz in multi_lines.get("EXDATE", []):
                for token in ex_val.split(","):
                    token = token.strip()
                    if token:
                        try:
                            ex_t, _, _ = _parse_ics_dt(token, ex_tz)
                            exdates.add(ex_t)
                        except Exception:
                            pass

            summary = clean_title(_unescape_ics((props.get("SUMMARY") or ("Untitled", None))[0]).replace("\n", " "))
            location = compact_location(_unescape_ics((props.get("LOCATION") or ("", None))[0]).replace("\n", " "))
            rrule = (props.get("RRULE") or ("", None))[0]
            parsed_events.append((uid_base, rec_ts, s_ts, max(0, e_ts - s_ts), all_day, s_date, e_date, summary, location, rrule, exdates))

        rows = []
        for uid_base, rec_ts, s_ts, dur, all_day, s_date, e_date, summary, location, rrule, exdates in parsed_events:
            if rrule and rec_ts is None:
                occs = _expand_rrule(s_ts, dur, all_day, rrule, exdates, horizon_start, horizon_end)
                for occ_s, occ_e, sd, ed in occcs if False else occs:
                    if (uid_base, occ_s) in overrides:
                        continue
                    rows.append((f"{cal_name}:{uid_base}:{occ_s}", cal_name, summary, location, occ_s, occ_e, int(all_day), sd, ed, now_ts))
            else:
                occ_e = s_ts + dur
                if occ_e >= horizon_start and s_ts <= horizon_end:
                    tag = rec_ts if rec_ts is not None else s_ts
                    rows.append((f"{cal_name}:{uid_base}:ov:{tag}", cal_name, summary, location, s_ts, occ_e, int(all_day), s_date, e_date, now_ts))

        with db_conn() as conn:
            conn.execute("DELETE FROM calendar_events WHERE cal_name = ?", (cal_name,))
            conn.executemany(
                "INSERT OR REPLACE INTO calendar_events "
                "(uid, cal_name, summary, location, start_ts, end_ts, all_day, start_date, end_date, updated_at) "
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                rows,
            )
            kv_set(conn, "calendar_synced_at", now_ts, now_ts)
        any_ok = True
        total_rows += len(rows)

    if any_ok:
        # Remove any legacy manual-seed calendar rows so ICS feeds are the single source of truth
        with db_conn() as conn:
            conn.execute("DELETE FROM calendar_events WHERE cal_name NOT LIKE 'ics_%'")
            # Also prune stale ics_N calendars if lines were removed from ics_urls
            valid_cals = [f"ics_{i}" for i in range(len(urls))]
            placeholders = ",".join("?" for _ in valid_cals)
            conn.execute(f"DELETE FROM calendar_events WHERE cal_name NOT IN ({placeholders})", valid_cals)
    return total_rows


# --- Background Worker Loop -------------------------------------------------

def background_loop():
    last_refresh = 0.0
    while True:
        now = time.time()
        if now - last_refresh >= WEATHER_TTL_S:
            try:
                fetch_weather_live()
                log.info("refreshed %s weather", CITY)
            except Exception as exc:
                log.warning("weather refresh error: %s", exc)
            try:
                n_ics = refresh_ics_feeds_if_configured()
                if n_ics:
                    log.info("refreshed %d events from ICS feed(s)", n_ics)
            except Exception as exc:
                log.warning("ICS refresh error: %s", exc)
            last_refresh = now
        try:
            relay_to_pc_once()
        except Exception as exc:
            log.warning("PC relay check error: %s", exc)
        try:
            with db_conn() as conn:
                hf.scan_watch_folder(conn)
                hf.maybe_run_sunday_digest(conn, kv_get, kv_set)
        except Exception as exc:
            log.warning("hub background features error: %s", exc)
        time.sleep(RELAY_INTERVAL_S)


# --- HTTP Server ------------------------------------------------------------

class HubHandler(BaseHTTPRequestHandler):
    server_version = "kindle-hub/1"

    def log_message(self, fmt, *args):
        log.info("%s %s", self.client_address[0], fmt % args)

    def _send_json(self, code: int, payload: dict):
        body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Server-Epoch", str(int(time.time())))
        self.end_headers()
        self.wfile.write(body)

    def _require_client(self) -> bool:
        peer = self.client_address[0]
        if not is_client_allowed(peer):
            log.warning("blocked non-LAN client %s", peer)
            self._send_json(403, {"error": "forbidden client"})
            return False
        return True

    def _require_auth(self) -> bool:
        if not self._require_client():
            return False
        expected = read_token()
        if not expected:
            self._send_json(500, {"error": "server token not configured"})
            return False
        auth = self.headers.get("Authorization") or ""
        given = auth[7:].strip() if auth.startswith("Bearer ") else ""
        if not given or not hmac.compare_digest(given, expected):
            self._send_json(401, {"error": "unauthorized"})
            return False
        return True

    def _send_bytes(self, code: int, data: bytes, content_type: str, extra_headers: dict | None = None):
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("X-Server-Epoch", str(int(time.time())))
        for k, v in (extra_headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def _send_file(self, path: Path, content_type: str, download_name: str | None = None):
        size = path.stat().st_size
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(size))
        if download_name:
            safe_name = download_name.replace('"', "")
            self.send_header("Content-Disposition", f'attachment; filename="{safe_name}"')
        self.end_headers()
        with path.open("rb") as f:
            while True:
                chunk = f.read(65536)
                if not chunk:
                    break
                self.wfile.write(chunk)

    def _read_raw_body(self) -> bytes:
        length = int(self.headers.get("Content-Length") or 0)
        if length < 0 or length > MAX_BODY:
            raise ValueError("invalid Content-Length")
        return self.rfile.read(length) if length > 0 else b""

    def _read_body(self) -> str:
        return self._read_raw_body().decode("utf-8")

    def _require_auth_or_query_token(self) -> bool:
        if not self._require_client():
            return False
        expected = read_token()
        if not expected:
            self._send_json(500, {"error": "server token not configured"})
            return False
        auth = self.headers.get("Authorization") or ""
        given = auth[7:].strip() if auth.startswith("Bearer ") else ""
        if not given:
            qs = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
            given = (qs.get("token") or [""])[0].strip()
        if not given or not hmac.compare_digest(given, expected):
            self._send_json(401, {"error": "unauthorized"})
            return False
        return True

    def do_HEAD(self):
        if not self._require_client():
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.end_headers()

    def do_GET(self):
        try:
            parsed = urllib.parse.urlsplit(self.path)
            path = parsed.path
            qs = urllib.parse.parse_qs(parsed.query)

            # Web UI & OPDS catalog (LAN/Tailscale IP allowlisted)
            if path in ("/", "/ui", "/index.html"):
                if not self._require_client():
                    return
                self._send_bytes(200, WEBUI_HTML.encode("utf-8"), "text/html; charset=utf-8")
                return

            if path == "/opds" or path == "/opds/":
                if not self._require_client():
                    return
                host = self.headers.get("Host") or f"192.168.1.50:{BIND_PORT}"
                xml_str = hf.build_opds_root(f"http://{host}")
                self._send_bytes(200, xml_str.encode("utf-8"), "application/atom+xml; charset=utf-8")
                return

            if path.startswith("/opds/dl/"):
                if not self._require_client():
                    return
                parts = path[len("/opds/dl/"):].split("/", 1)
                if len(parts) != 2:
                    self._send_json(404, {"error": "not found"})
                    return
                fpath = hf.resolve_opds_file(parts[0], urllib.parse.unquote(parts[1]))
                if not fpath:
                    self._send_json(404, {"error": "file not found"})
                    return
                mime = "application/epub+zip" if fpath.suffix.lower() == ".epub" else (
                    "application/pdf" if fpath.suffix.lower() == ".pdf" else "application/octet-stream"
                )
                self._send_file(fpath, mime, fpath.name)
                return

            if path.startswith("/opds/"):
                if not self._require_client():
                    return
                section = path[len("/opds/"):].strip("/")
                host = self.headers.get("Host") or f"192.168.1.50:{BIND_PORT}"
                xml_str = hf.build_opds_section(f"http://{host}", section)
                if not xml_str:
                    self._send_json(404, {"error": "section not found"})
                    return
                self._send_bytes(200, xml_str.encode("utf-8"), "application/atom+xml; charset=utf-8")
                return

            if path == "/v1/time":
                if not self._require_client():
                    return
                now_f = time.time()
                now_i = int(now_f)
                dt = datetime.fromtimestamp(now_f, TZ)
                self._send_json(200, {
                    "epoch": now_i,
                    "epoch_ms": int(now_f * 1000),
                    "iso": dt.isoformat(),
                    "tz": TZ_NAME,
                    "utc_offset_sec": int(dt.utcoffset().total_seconds()),
                })
                return

            if path == "/v1/vocab/anki.tsv":
                if not self._require_auth_or_query_token():
                    return
                with db_conn() as conn:
                    tsv_path = hf.export_vocab_files(conn)
                self._send_file(tsv_path, "text/tab-separated-values; charset=utf-8", "kindle_vocab_anki.tsv")
                return

            if not self._require_auth():
                return

            if path == "/v1/dashboard":
                now_f = time.time()
                now_i = int(now_f)
                dt = datetime.fromtimestamp(now_f, TZ)
                with db_conn() as conn:
                    inbox_items = hf.list_pending_inbox(conn)
                    stats_sum = hf.get_reading_stats_summary(conn)
                    flashback = hf.get_daily_flashback(conn)
                    digest_info, _ = kv_get(conn, "last_sunday_digest_info")
                self._send_json(200, {
                    "server_epoch": now_i,
                    "server_iso": dt.isoformat(),
                    "tz": TZ_NAME,
                    "weather": get_weather_cached(),
                    "calendar": build_calendar_view(now_i),
                    "goodreads": get_goodreads_summary(),
                    "inbox": {
                        "pending_count": len(inbox_items),
                        "items": inbox_items[:12],
                    },
                    "stats": stats_sum,
                    "flashback": flashback,
                    "digest": digest_info,
                    "glow_available": hf.glow_get_state(timeout=0.35).get("available", False),
                })
                return

            if path == "/v1/status":
                with db_conn() as conn:
                    inbox_items = hf.list_pending_inbox(conn)
                    stats_sum = hf.get_reading_stats_summary(conn)
                self._send_json(200, {
                    "ok": True,
                    "server_epoch": int(time.time()),
                    "goodreads": get_goodreads_summary(),
                    "inbox_pending": len(inbox_items),
                    "stats": stats_sum,
                })
                return

            if path == "/v1/inbox":
                with db_conn() as conn:
                    hf.scan_watch_folder(conn)
                    items = hf.list_pending_inbox(conn)
                self._send_json(200, {"count": len(items), "items": items})
                return

            if path.startswith("/v1/inbox/file/"):
                item_id = path[len("/v1/inbox/file/"):].strip("/")
                with db_conn() as conn:
                    item = hf.get_inbox_item(conn, item_id)
                if not item or not Path(item["local_path"]).is_file():
                    self._send_json(404, {"error": "inbox item not found"})
                    return
                p = Path(item["local_path"])
                mime = "application/epub+zip" if p.suffix.lower() == ".epub" else (
                    "application/pdf" if p.suffix.lower() == ".pdf" else "application/octet-stream"
                )
                self._send_file(p, mime, item["filename"])
                return

            if path == "/v1/catalog/search":
                q = (qs.get("q") or [""])[0].strip()
                if not q:
                    self._send_json(400, {"error": "missing q"})
                    return
                res = hf.search_books(q, limit=18)
                self._send_json(200, {"query": q, "results": res})
                return

            if path == "/v1/glow":
                self._send_json(200, hf.glow_get_state(timeout=1.5))
                return

            if path == "/v1/digest/feeds":
                self._send_json(200, {"feeds": hf.load_feeds()})
                return

            if path == "/v1/highlights":
                with db_conn() as conn:
                    rows = conn.execute(
                        "SELECT id, book_title, book_author, chapter, quote, note, page, created_at "
                        "FROM highlights ORDER BY created_at DESC LIMIT 100"
                    ).fetchall()
                self._send_json(200, {"highlights": [dict(r) for r in rows]})
                return

            self._send_json(404, {"error": "not found"})
        except Exception as exc:
            log.exception("GET %s failed: %s", self.path, exc)
            self._send_json(500, {"error": "internal error"})

    def do_POST(self):
        try:
            if not self._require_auth():
                return
            parsed = urllib.parse.urlsplit(self.path)
            path = parsed.path
            qs = urllib.parse.parse_qs(parsed.query)

            # Binary upload endpoints
            if path == "/v1/inbox/upload":
                raw_bytes = self._read_raw_body()
                if not raw_bytes:
                    self._send_json(400, {"error": "empty body"})
                    return
                fname = urllib.parse.unquote((qs.get("filename") or ["book.epub"])[0])
                dest_subdir = (qs.get("dest_subdir") or ["Books"])[0]
                pdf_mode = (qs.get("pdf_mode") or ["none"])[0]
                hf.ensure_dirs()
                tmp = hf.INBOX_STAGING / f"up_{uuid.uuid4().hex[:8]}_{Path(fname).name}"
                tmp.write_bytes(raw_bytes)
                if tmp.suffix.lower() == ".pdf" and pdf_mode in ("autocrop", "scan-boost", "reflow"):
                    opt_out = hf.INBOX_STAGING / f"opt_{uuid.uuid4().hex[:8]}_{Path(fname).name}"
                    try:
                        hf.optimize_pdf(tmp, opt_out, mode=pdf_mode)
                        tmp.unlink(missing_ok=True)
                        tmp = opt_out
                    except Exception as exc:
                        log.warning("pdf optimize failed, queuing original: %s", exc)
                with db_conn() as conn:
                    item = hf.queue_file_to_inbox(conn, tmp, dest_subdir=dest_subdir, filename_override=Path(fname).name, source="upload", copy_file=False)
                self._send_json(200, item)
                return

            if path == "/v1/backup/upload":
                raw_bytes = self._read_raw_body()
                if not raw_bytes:
                    self._send_json(400, {"error": "empty backup"})
                    return
                label = (qs.get("label") or ["pulse"])[0]
                res = hf.save_kindle_backup(raw_bytes, label=label)
                self._send_json(200, res)
                return

            raw_body = self._read_body()

            if path == "/v1/snapshot":
                snap = json.loads(raw_body)
                res = store_snapshots([snap])
                self._send_json(200, {"stored": res["stored"] > 0, "hub_pending": res["hub_pending"]})
                return

            if path == "/v1/snapshots":
                stripped = raw_body.strip()
                items = []
                if stripped.startswith("["):
                    items = json.loads(stripped)
                elif stripped.startswith("{") and "\n" not in stripped:
                    parsed_j = json.loads(stripped)
                    items = parsed_j["snapshots"] if isinstance(parsed_j.get("snapshots"), list) else [parsed_j]
                else:
                    for line in stripped.splitlines():
                        line = line.strip()
                        if line:
                            items.append(json.loads(line))
                res = store_snapshots(items)
                self._send_json(200, res)
                return

            if path == "/v1/calendar/sync":
                payload = json.loads(raw_body)
                if isinstance(payload, dict) and "calendars" in payload:
                    total = 0
                    for cal_name, evs in payload["calendars"].items():
                        total += ingest_gcal_events(cal_name, evs, replace_cal=True)
                    self._send_json(200, {"ingested": total})
                    return
                cal_name = payload.get("calendar", "primary") if isinstance(payload, dict) else "primary"
                evs = payload.get("events", []) if isinstance(payload, dict) else payload
                n = ingest_gcal_events(cal_name, evs, replace_cal=True)
                self._send_json(200, {"ingested": n})
                return

            if path == "/v1/inbox/ack":
                payload = json.loads(raw_body)
                ids = payload.get("ids") if isinstance(payload, dict) else []
                if isinstance(payload, dict) and payload.get("id"):
                    ids = [payload["id"]]
                with db_conn() as conn:
                    acked = hf.ack_inbox_items(conn, list(ids or []))
                self._send_json(200, {"ok": True, "acked": acked})
                return

            if path == "/v1/clip":
                payload = json.loads(raw_body)
                url = (payload.get("url") or "").strip()
                title = (payload.get("title") or "").strip()
                if not url:
                    self._send_json(400, {"error": "url is required"})
                    return
                res = hf.clip_url_to_file(url, hf.ARTICLES_DIR, title_override=title)
                with db_conn() as conn:
                    item = hf.queue_file_to_inbox(conn, Path(res["path"]), dest_subdir="Articles", filename_override=res["filename"], source="clip")
                self._send_json(200, {**res, "inbox_id": item["id"]})
                return

            if path == "/v1/catalog/download":
                payload = json.loads(raw_body)
                dl_url = (payload.get("download_url") or "").strip()
                title = (payload.get("title") or "").strip()
                author = (payload.get("author") or "").strip()
                dest_subdir = (payload.get("dest_subdir") or "Books").strip()
                hf.ensure_dirs()
                dl = hf.download_book(dl_url, hf.USER_BOOKS_DIR, title_hint=title, author_hint=author)
                with db_conn() as conn:
                    item = hf.queue_file_to_inbox(conn, Path(dl["path"]), dest_subdir=dest_subdir, filename_override=dl["filename"], source="catalog")
                self._send_json(200, {**dl, "inbox_id": item["id"], "dest_subdir": dest_subdir})
                return

            if path == "/v1/highlights/sync":
                payload = json.loads(raw_body)
                with db_conn() as conn:
                    res = hf.sync_knowledge_payload(conn, payload)
                self._send_json(200, res)
                return

            if path == "/v1/glow":
                payload = json.loads(raw_body)
                res = hf.glow_apply(payload.get("preset", "toggle"), custom=payload)
                self._send_json(200, res)
                return

            if path == "/v1/digest/feeds":
                payload = json.loads(raw_body)
                feeds = payload.get("feeds")
                if not isinstance(feeds, list):
                    self._send_json(400, {"error": "feeds must be a list"})
                    return
                hf.save_feeds(feeds)
                self._send_json(200, {"ok": True, "count": len(feeds)})
                return

            if path == "/v1/digest/generate":
                res = hf.generate_sunday_magazine(hf.MAGAZINE_DIR)
                with db_conn() as conn:
                    item = hf.queue_file_to_inbox(conn, Path(res["path"]), dest_subdir="Magazine", filename_override=res["filename"], source="sunday-digest")
                    kv_set(conn, "last_sunday_digest_ymd", datetime.now(TZ).strftime("%Y-%m-%d"))
                    kv_set(conn, "last_sunday_digest_info", res)
                self._send_json(200, {**res, "inbox_id": item["id"]})
                return

            self._send_json(404, {"error": "not found"})
        except (ValueError, json.JSONDecodeError) as exc:
            self._send_json(400, {"error": str(exc)})
        except Exception as exc:
            log.exception("POST %s failed: %s", self.path, exc)
            self._send_json(500, {"error": str(exc)[:240]})


def main():
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    BASE_DIR.mkdir(parents=True, exist_ok=True)
    hf.ensure_dirs()
    with db_conn():
        pass
    t = threading.Thread(target=background_loop, daemon=True)
    t.start()
    server = ThreadingHTTPServer((BIND_HOST, BIND_PORT), HubHandler)
    log.info("kindle-hub listening on %s:%s", BIND_HOST, BIND_PORT)
    server.serve_forever()


if __name__ == "__main__":
    main()
