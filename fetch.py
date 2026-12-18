#!/usr/bin/env python3
"""Ambient Weather station readings and the NWS forecast as one JSON blob.

Everything user-specific (Ambient keys, station MAC/IP, location) lives in
config.json next to this script. That file is written by the panel's
settings view (--save-config), is gitignored, and is created owner-only.
The forecast comes from the National Weather Service, which needs no key.

Usage:
  fetch.py [--config PATH] [--layout PATH]   fetch station + forecast
  fetch.py --show-config                     non-secret config summary
  fetch.py --save-config < settings.json     merge settings (one JSON line)
  fetch.py --save-layout < layout.json       save dashboard layout & sensor names
  fetch.py --geocode QUERY                   place search for the settings view
  fetch.py --paste clipboard|primary         bounded clipboard read for the settings view

Every input is bounded: HTTP bodies, files and stdin by size, network
requests by an absolute deadline, and the strings passed on to the panel by
length, so the JSON this prints is always small.
"""

from __future__ import annotations

import argparse
import fcntl
import ipaddress
import json
import math
import os
import re
import selectors
import signal
import stat
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

PLUGIN_ID = "io.github.mattwolfgang.ambient-weather"
DEFAULT_CONFIG = Path(__file__).resolve().parent / "config.json"
_xdg_state = os.environ.get("XDG_STATE_HOME", "")
STATE_DIR = (Path(_xdg_state) if _xdg_state and Path(_xdg_state).is_absolute() else Path.home() / ".local" / "state") / PLUGIN_ID
DEFAULT_LAYOUT = STATE_DIR / "layout.json"
# Omarchy's shared weather location (set from the built-in weather panel).
OMARCHY_LOCATION = Path.home() / ".local" / "state" / "omarchy" / "settings" / "weather.json"

USER_AGENT = f"omarchy-ambient-weather-plugin ({PLUGIN_ID})"
CACHE_DIR = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache")) / PLUGIN_ID
AMBIENT_DEVICES_URL = "https://api.ambientweather.net/v1/devices"
NWS_POINTS_URL = "https://api.weather.gov/points/{lat},{lon}"
GEOCODE_URL = "https://geocoding-api.open-meteo.com/v1/search"

CONFIG_KEYS = ("apiKey", "applicationKey", "deviceMac", "stationIp", "locationName", "latitude", "longitude")
SECRET_KEYS = ("apiKey", "applicationKey")
MAC_RE = re.compile(r"^([0-9A-F]{2}:){5}[0-9A-F]{2}$")
CONTROL_RE = re.compile("[\x00-\x1f\x7f-\x9f]+")

# Built-in sensor tile IDs that can appear in sensorLayout. Extra console
# channels use "extra:1".."extra:10".
BUILTIN_SENSOR_IDS = (
    "feelsLike", "humidity", "dewPoint",
    "wind", "gust", "pressure",
    "rainDaily", "uv", "solar", "indoor",
    "rainRate", "rainEvent", "rainWeekly", "rainMonthly", "rainYearly",
    "maxDailyGust", "windAvg10m", "baromAbs",
    "indoorFeelsLike", "indoorDewPoint",
    "pm25", "pm25In", "co2", "lightningDay",
)
VALID_CHANNELS = frozenset(str(n) for n in range(1, 11))
VALID_SENSOR_IDS = frozenset(BUILTIN_SENSOR_IDS) | frozenset(f"extra:{ch}" for ch in VALID_CHANNELS)

# Size, time and length limits.
HTTP_LIMIT = 2 * 1024 * 1024     # bytes in one HTTP response body
FILE_LIMIT = 64 * 1024           # bytes in config.json, layout.json, the cache, Omarchy's location file
STDIN_LIMIT = 16 * 1024          # bytes of settings on stdin
OUTPUT_LIMIT = 256 * 1024        # bytes of JSON printed for the panel
PASTE_LIMIT = 4096               # bytes read from the clipboard
PASTE_TIMEOUT = 2.0              # seconds to wait for the clipboard
MAX_DEVICES = 50                 # Ambient stations looked at
MAX_PERIODS = 14                 # forecast periods shown (NWS returns a week)
MAX_PLACES = 6                   # place search results
KEY_MAX = 256                    # characters in an Ambient key
TEXT_MAX = 200                   # characters in any other string
SENSOR_NAME_MAX = 40             # characters in one extra-sensor label
NWS_HOST = "api.weather.gov"

# Nerd-font weather glyphs, matching the built-in omarchy.weather widget.
GLYPHS = {
    "clear": ("\ue30d", "\ue32b"),
    "partly": ("\ue302", "\ue32e"),
    "cloudy": ("\ue33d", "\ue33d"),
    "fog": ("\ue313", "\ue346"),
    "drizzle": ("\ue308", "\ue333"),
    "rain": ("\ue318", "\ue318"),
    "snow": ("\ue31a", "\ue31a"),
    "sleet": ("\ue3ad", "\ue3ad"),
    "storm": ("\ue31d", "\ue31d"),
    "wind": ("\ue34b", "\ue34b"),
    "hot": ("\ue30d", "\ue32b"),
    "cold": ("\ue33d", "\ue33d"),
}

# NWS icon code (from the icon URL path) -> glyph family.
NWS_ICON_FAMILY = {
    "skc": "clear", "few": "clear", "hot": "hot", "cold": "cold",
    "sct": "partly", "bkn": "partly",
    "ovc": "cloudy",
    "wind_skc": "wind", "wind_few": "wind", "wind_sct": "wind", "wind_bkn": "wind", "wind_ovc": "wind",
    "fog": "fog", "haze": "fog", "smoke": "fog", "dust": "fog",
    "rain": "rain", "rain_showers": "rain", "rain_showers_hi": "drizzle",
    "snow": "snow", "blizzard": "snow", "rain_snow": "sleet",
    "rain_sleet": "sleet", "snow_sleet": "sleet", "sleet": "sleet",
    "fzra": "sleet", "rain_fzra": "sleet", "snow_fzra": "sleet",
    "tsra": "storm", "tsra_sct": "storm", "tsra_hi": "storm",
    "tornado": "storm", "hurricane": "storm", "tropical_storm": "storm",
}


# ---------------------------------------------------------------- helpers

class TimedOut(Exception):
    pass


class TooLarge(Exception):
    pass


class RequestFailed(Exception):
    """A request that failed in the request child; carries the error's name."""


HEADER_MAX = 64                  # bytes in the request child's status line


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """Refuse redirects. None of the endpoints needs one, and urllib's own
    handler reads each redirect's body with no size limit."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None  # urllib then raises HTTPError without reading the body


_OPENER = urllib.request.build_opener(_NoRedirect)


def _http_get(url: str, timeout: float, limit: int) -> bytes:
    """The body of a GET, at most `limit` bytes. Runs in the request child."""
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, "Accept": "application/json"})
    with _OPENER.open(req, timeout=timeout) as resp:
        length = (resp.headers.get("Content-Length") or "").strip(" \t")
        if length.isdigit() and int(length) > limit:
            raise TooLarge()
        body = bytearray()
        while True:
            chunk = resp.read(min(65536, limit + 1 - len(body)))
            if not chunk:
                break
            body += chunk
            if len(body) > limit:
                raise TooLarge()
    if length.isdigit() and int(length) != len(body):
        raise ConnectionError("incomplete body")
    return bytes(body)


def _request_child(read_fd: int, write_fd: int, url: str, timeout: float, limit: int) -> None:
    """Body of the forked request child; never returns, whatever happens.

    It leaves the panel's stdin/stdout/stderr for /dev/null, so it can't
    hold the reply stream open, and its interval timer keeps SIGALRM's
    default action, so the kernel ends it at the deadline even inside a
    native call (a DNS lookup) that no Python handler could interrupt."""
    status = 1
    try:
        os.close(read_fd)
        os.setpgid(0, 0)
        # Above fd 2, so pointing stdin/stdout/stderr at /dev/null can't replace it.
        write_fd = fcntl.fcntl(write_fd, fcntl.F_DUPFD_CLOEXEC, 3)
        null = os.open(os.devnull, os.O_RDWR)
        for fd in (0, 1, 2):
            os.dup2(null, fd)
        signal.signal(signal.SIGTERM, signal.SIG_DFL)
        signal.signal(signal.SIGALRM, signal.SIG_DFL)
        signal.setitimer(signal.ITIMER_REAL, timeout)
        signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGTERM, signal.SIGALRM})
        try:
            body = _http_get(url, timeout, limit)
            reply = b"ok %d\n" % len(body) + body
        except urllib.error.HTTPError as exc:
            reply = b"http %d\n" % exc.code
        except TooLarge:
            reply = b"large\n"
        except Exception as exc:
            reply = b"failed " + type(exc).__name__.encode("ascii", "replace")[:40] + b"\n"
        view = memoryview(reply)
        while view:
            view = view[os.write(write_fd, view):]
        status = 0
    finally:
        os._exit(status)


def _kill_and_reap(pid: int, grace: float = 1.0) -> int:
    """SIGKILL the request child's group and reap it; its wait status.

    The child stays unreaped (its pid reserved) until this returns, since
    main keeps SIGCHLD at its default. A child stuck in uninterruptible
    kernel I/O is given `grace` seconds and then left to the kernel: it
    dies once the I/O ends, and this never waits without a bound."""
    for kill in (os.killpg, os.kill):
        try:
            kill(pid, signal.SIGKILL)
        except OSError:
            pass
    deadline = time.monotonic() + grace
    while True:
        try:
            done, status = os.waitpid(pid, os.WNOHANG)
        except ChildProcessError:
            return 0
        if done:
            return status
        if time.monotonic() >= deadline:
            return 0
        time.sleep(0.01)


def get_json(url: str, timeout: float = 10.0, limit: int = HTTP_LIMIT):
    """GET url as JSON within an absolute deadline and a body size limit.

    The request runs in a forked child in its own process group, so nothing
    it does can outlast the deadline: the child's own timer kills it (see
    _request_child), and this process kills its group on return, on the
    deadline, and on SIGTERM (which main turns into SystemExit). This side
    only waits in select(), where Python signal handlers always run.

    SIGTERM stays blocked from before the fork until the cleanup below is
    armed, and again while it runs, so a cancel can't land in between and
    leave the child behind."""
    previous_mask = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM})
    read_fd = write_fd = pid = -1
    reply = bytearray()
    wait_status = 0
    try:
        read_fd, write_fd = os.pipe()
        pid = os.fork()
        if pid == 0:
            _request_child(read_fd, write_fd, url, timeout, limit)
        os.close(write_fd)
        write_fd = -1
        try:
            os.setpgid(pid, pid)
        except OSError:
            pass  # the child already did it, or has already exited
        signal.pthread_sigmask(signal.SIG_SETMASK, previous_mask)

        deadline = time.monotonic() + timeout + 0.5
        with selectors.DefaultSelector() as sel:
            sel.register(read_fd, selectors.EVENT_READ)
            while True:
                left = deadline - time.monotonic()
                if left <= 0:
                    raise TimedOut()
                if not sel.select(left):
                    continue
                chunk = os.read(read_fd, 65536)
                if not chunk:
                    break
                reply += chunk
                if len(reply) > limit + HEADER_MAX:
                    raise TooLarge()
    finally:
        # Nested so a SIGTERM landing just before the block still runs cleanup.
        try:
            signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM})
        finally:
            try:
                if pid > 0:
                    wait_status = _kill_and_reap(pid)
            finally:
                for fd in (read_fd, write_fd):
                    if fd >= 0:
                        os.close(fd)
                signal.pthread_sigmask(signal.SIG_SETMASK, previous_mask)

    status, newline, body = bytes(reply).partition(b"\n")
    if not newline:  # the child died before answering
        if os.WIFSIGNALED(wait_status) and os.WTERMSIG(wait_status) == signal.SIGALRM:
            raise TimedOut()
        raise RequestFailed("")
    if status.startswith(b"ok ") and status[3:].isdigit():
        if int(status[3:]) != len(body):  # cut off mid-write by its deadline
            raise TimedOut()
        return json.loads(body)
    if status.startswith(b"http ") and status[5:].isdigit():
        raise urllib.error.HTTPError(url, int(status[5:]), "HTTP error", None, None)
    if status == b"large":
        raise TooLarge()
    raise RequestFailed(text(status[7:].decode("ascii", "replace"), 40) if status.startswith(b"failed ") else "")


def failure(exc: Exception) -> str:
    if isinstance(exc, TimedOut):
        return "timed out"
    if isinstance(exc, TooLarge):
        return "reply too large"
    if isinstance(exc, RequestFailed):
        return str(exc) or "failed"
    return type(exc).__name__


def num(value):
    if value is None or value == "" or isinstance(value, bool):
        return None
    try:
        value = float(value)
    except (TypeError, ValueError, OverflowError):
        return None
    return value if math.isfinite(value) else None


def text(value, limit: int = TEXT_MAX) -> str:
    """A display string: control characters flattened, length capped."""
    if not isinstance(value, (str, int, float)) or isinstance(value, bool):
        return ""
    return CONTROL_RE.sub(" ", str(value)[:limit * 2]).strip()[:limit]


def as_dict(value) -> dict:
    return value if isinstance(value, dict) else {}


def as_list(value) -> list:
    return value if isinstance(value, list) else []


def read_json_file(path: Path, limit: int = FILE_LIMIT) -> dict:
    """A JSON object from a regular file of at most `limit` bytes, else {}."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_CLOEXEC)
    except OSError:
        return {}
    try:
        with os.fdopen(fd, "rb") as fh:
            if not stat.S_ISREG(os.fstat(fh.fileno()).st_mode):
                return {}
            raw = fh.read(limit + 1)
    except OSError:
        return {}
    if len(raw) > limit:
        return {}
    try:
        data = json.loads(raw)
    except (ValueError, RecursionError):
        return {}
    return as_dict(data)


# ---------------------------------------------------------------- config

def parse_sensor_names(raw, *, strict: bool = True) -> dict[str, str]:
    """Validate a JSON object {"1": "Greenhouse", ...} for multi-channel sensors 1..10."""
    labels: dict[str, str] = {}
    if raw is None:
        return labels
    if not isinstance(raw, dict):
        if strict:
            raise ValueError("sensorNames must be a JSON object")
        return labels
    for ch, raw_name in raw.items():
        ch_s = ch.strip() if isinstance(ch, str) else str(ch).strip()
        if ch_s not in VALID_CHANNELS:
            if strict:
                raise ValueError("Multi-channel sensor numbers run from 1 to 10")
            continue
        name = re.sub(r"\s+", " ", text(raw_name, SENSOR_NAME_MAX)).strip()[:SENSOR_NAME_MAX]
        if name and name != f"Sensor {ch_s}":
            labels[ch_s] = name
    return labels


def parse_sensor_layout(raw, *, strict: bool = True) -> list[str]:
    """Parse an ordered list of sensor IDs, deduplicating while preserving order."""
    if not isinstance(raw, list):
        if strict:
            raise ValueError("Sensor layout must be a list of sensor IDs")
        return []
    seen: set[str] = set()
    ordered: list[str] = []
    for entry in raw[:len(VALID_SENSOR_IDS) * 2]:
        if not isinstance(entry, str):
            continue
        sid = entry.strip()
        if sid in VALID_SENSOR_IDS and sid not in seen:
            seen.add(sid)
            ordered.append(sid)
    return ordered


def write_json_file(path: Path, data: dict) -> None:
    """Atomically write a JSON file, readable only by its owner."""
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, tmp_name = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            os.fchmod(fh.fileno(), 0o600)
            json.dump(data, fh, indent=2, ensure_ascii=True)
            fh.write("\n")
        os.replace(tmp_name, path)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def load_layout(layout_path: Path) -> dict:
    """Load sensor layout and custom names from XDG state (~/.local/state/...).

    Stored outside ~/.config/omarchy/plugins/ so saving layout edits never
    triggers Omarchy's plugin hot-reload watcher.
    """
    data = read_json_file(layout_path)
    raw_layout = data.get("sensorLayout")
    sensor_layout = parse_sensor_layout(raw_layout, strict=False) if isinstance(raw_layout, list) else None
    sensor_names = parse_sensor_names(data.get("sensorNames"), strict=False)
    return {"sensorLayout": sensor_layout, "sensorNames": sensor_names}


def save_layout(layout_path: Path, incoming: dict) -> dict:
    current = load_layout(layout_path)
    if "sensorLayout" in incoming:
        raw_layout = incoming.get("sensorLayout")
        current["sensorLayout"] = None if raw_layout is None else parse_sensor_layout(raw_layout, strict=True)
    if "sensorNames" in incoming:
        current["sensorNames"] = parse_sensor_names(incoming.get("sensorNames"), strict=True)

    stored: dict = {}
    if current["sensorLayout"] is not None:
        stored["sensorLayout"] = current["sensorLayout"]
    if current["sensorNames"]:
        stored["sensorNames"] = current["sensorNames"]
    write_json_file(layout_path, stored)
    return {"ok": True, "message": "Saved", "layout": current}


def load_config(path: Path) -> dict:
    data = read_json_file(path)
    config = {}
    for key in CONFIG_KEYS:
        value = data.get(key)
        if key in ("latitude", "longitude"):
            value = num(value)
        elif isinstance(value, str):
            value = value.strip()[:KEY_MAX if key in SECRET_KEYS else TEXT_MAX]
        else:
            value = None
        if value not in (None, ""):
            config[key] = value
    return config


def write_config(path: Path, config: dict) -> None:
    """Atomically write config.json, readable only by its owner."""
    write_json_file(path, config)


def config_summary(config: dict) -> dict:
    """What the settings view may see: everything except the key values."""
    summary = {k: config.get(k, "") for k in CONFIG_KEYS if k not in SECRET_KEYS}
    for k in ("latitude", "longitude"):
        summary[k] = "" if config.get(k) is None else str(config[k])
    summary["hasApiKey"] = bool(config.get("apiKey"))
    summary["hasApplicationKey"] = bool(config.get("applicationKey"))
    return summary


def normalize_mac(raw: str) -> str:
    mac = re.sub(r"[^0-9A-Fa-f]", "", raw or "").upper()
    if len(mac) != 12:
        raise ValueError("Station MAC must look like AA:BB:CC:DD:EE:FF")
    return ":".join(mac[i:i + 2] for i in range(0, 12, 2))


def normalize_host(raw: str) -> str:
    host = re.sub(r"^https?://", "", (raw or "").strip()).split("/")[0]
    try:
        ipaddress.ip_address(host)
    except ValueError:
        if not re.fullmatch(r"[A-Za-z0-9.-]+", host):
            raise ValueError("Station IP must be an address like 192.168.1.50")
    return host


def station_mac_from_ip(host: str) -> str | None:
    """Ask the console for its MAC. AMBWeatherPro-firmware consoles (e.g. the
    WS-2902) answer /get_network_info on the LAN; others simply don't."""
    try:
        data = as_dict(get_json(f"http://{host}/get_network_info", timeout=3, limit=FILE_LIMIT))
        return normalize_mac(text(data.get("mac", ""), 64))
    except Exception:
        return None


def save_config(path: Path, incoming: dict) -> dict:
    config = load_config(path)
    notes = []

    for key in SECRET_KEYS:  # blank or omitted means "keep the saved key"
        if key not in incoming:
            continue
        value = str(incoming.get(key) or "").strip()
        if value:
            if len(value) > KEY_MAX or not re.fullmatch(r"[\x21-\x7e]+", value):
                raise ValueError("Keys are single words of printable characters")
            config[key] = value

    for key, normalize in (("deviceMac", normalize_mac), ("stationIp", normalize_host)):
        if key not in incoming:
            continue
        value = str(incoming.get(key) or "").strip()[:TEXT_MAX]
        if value:
            config[key] = normalize(value)
        else:
            config.pop(key, None)

    if ("stationIp" in incoming or "deviceMac" in incoming) and config.get("stationIp") and not config.get("deviceMac"):
        mac = station_mac_from_ip(config["stationIp"])
        if mac:
            config["deviceMac"] = mac
            notes.append(f"Found station MAC {mac}")
        else:
            notes.append(f"Couldn't read a MAC from {config['stationIp']}; using the first station on the account")

    if "latitude" in incoming or "longitude" in incoming or "locationName" in incoming:
        lat = str(incoming.get("latitude") or "").strip()[:64]
        lon = str(incoming.get("longitude") or "").strip()[:64]
        if lat or lon:
            try:
                lat_f, lon_f = float(lat), float(lon)
            except (ValueError, OverflowError):
                raise ValueError("Latitude and longitude must both be numbers")
            if not (-90 <= lat_f <= 90 and -180 <= lon_f <= 180):
                raise ValueError("Latitude must be -90…90 and longitude -180…180")
            config["latitude"], config["longitude"] = round(lat_f, 4), round(lon_f, 4)
        else:
            config.pop("latitude", None)
            config.pop("longitude", None)

        name = text(incoming.get("locationName"))
        if name and "latitude" in config:
            config["locationName"] = name
        else:
            config.pop("locationName", None)

    write_config(path, config)
    return {"ok": True, "message": "; ".join(notes) or "Saved", "config": config_summary(config)}


# ---------------------------------------------------------------- station

def fetch_station(config: dict, layout: dict | None = None) -> tuple[dict, tuple[float, float] | None]:
    """Return (station readings, station coordinates if Ambient knows them)."""
    api_key = config.get("apiKey", "")
    app_key = config.get("applicationKey", "")
    if not api_key or not app_key:
        return {"error": "Add your Ambient Weather keys in settings", "needsSetup": True}, None

    query = urllib.parse.urlencode({"apiKey": api_key, "applicationKey": app_key})
    try:
        devices = get_json(f"{AMBIENT_DEVICES_URL}?{query}", timeout=15)
    except urllib.error.HTTPError as exc:  # the message embeds the URL; never surface the keys
        if exc.code in (401, 403):
            return {"error": "Ambient rejected the keys; check them in settings", "needsSetup": True}, None
        return {"error": f"Ambient request failed (HTTP {exc.code})"}, None
    except Exception as exc:
        return {"error": f"Ambient request failed ({failure(exc)})"}, None
    devices = [d for d in as_list(devices)[:MAX_DEVICES] if isinstance(d, dict)]
    if not devices:
        return {"error": "No stations on this Ambient account"}, None

    wanted_mac = str(config.get("deviceMac", "")).lower()
    device = devices[0]
    if wanted_mac:
        device = next((d for d in devices if text(d.get("macAddress"), 64).lower() == wanted_mac), device)

    data = as_dict(device.get("lastData"))
    info = as_dict(device.get("info"))
    coords = as_dict(as_dict(info.get("coords")).get("coords"))
    lat, lon = num(coords.get("lat")), num(coords.get("lon"))
    if lat is None or lon is None or not (-90 <= lat <= 90 and -180 <= lon <= 180):
        lat = lon = None
    observed = num(data.get("dateutc"))
    station = {
        "name": text(info.get("name"), 80) or text(info.get("location"), 80) or "Weather Station",
        "observedAt": int(observed) if observed is not None and 0 < observed < 1e14 else None,
        "tempF": num(data.get("tempf")),
        "feelsLikeF": num(data.get("feelsLike")),
        "dewPointF": num(data.get("dewPoint")),
        "humidity": num(data.get("humidity")),
        "windMph": num(data.get("windspeedmph")),
        "gustMph": num(data.get("windgustmph")),
        "windDir": num(data.get("winddir")),
        "maxDailyGustMph": num(data.get("maxdailygust")),
        "windAvg10mMph": num(data.get("windspdmph_avg10m")),
        "windDirAvg10m": num(data.get("winddir_avg10m")),
        "pressureInHg": num(data.get("baromrelin")),
        "baromAbsInHg": num(data.get("baromabsin")),
        "rainDailyIn": num(data.get("dailyrainin")),
        "rainRateInHr": num(data.get("hourlyrainin")),
        "rainEventIn": num(data.get("eventrainin")),
        "rainWeeklyIn": num(data.get("weeklyrainin")),
        "rainMonthlyIn": num(data.get("monthlyrainin")),
        "rainYearlyIn": num(data.get("yearlyrainin")),
        "uv": num(data.get("uv")),
        "solarWm2": num(data.get("solarradiation")),
        "indoorTempF": num(data.get("tempinf")),
        "indoorHumidity": num(data.get("humidityin")),
        "indoorFeelsLikeF": num(data.get("feelsLikein")),
        "indoorDewPointF": num(data.get("dewPointin")),
        "pm25": num(data.get("pm25")),
        "pm25In": num(data.get("pm25_in")),
        "co2": num(data.get("co2")),
        "lightningDay": num(data.get("lightning_day")),
    }

    # Extra console channels (temp1f..temp10f, humidity1..humidity10). Emit
    # every channel that is currently reporting, has a custom name, or is
    # referenced in sensorLayout so offline probes stay visible as "—".
    layout = layout or {}
    raw_names = layout.get("sensorNames") or {}
    labels = {int(k): v for k, v in raw_names.items() if isinstance(k, str) and k in VALID_CHANNELS}
    layout_extras = {
        int(sid.split(":", 1)[1])
        for sid in (layout.get("sensorLayout") or [])
        if isinstance(sid, str) and sid.startswith("extra:") and sid.split(":", 1)[1] in VALID_CHANNELS
    }
    reporting = {
        n for n in range(1, 11)
        if num(data.get(f"temp{n}f")) is not None or num(data.get(f"humidity{n}")) is not None
    }
    ordered_channels = sorted(reporting | set(labels) | layout_extras)
    station["extras"] = [
        {
            "channel": n,
            "label": labels.get(n) or f"Sensor {n}",
            "tempF": num(data.get(f"temp{n}f")),
            "humidity": num(data.get(f"humidity{n}")),
            "reporting": n in reporting,
        }
        for n in ordered_channels
    ]
    return station, ((lat, lon) if lat is not None and lon is not None else None)


# ---------------------------------------------------------------- forecast

def resolve_location(config: dict, station_coords) -> tuple[float, float, str] | None:
    """Plugin settings, then Omarchy's weather location, then the station's own coordinates."""
    if num(config.get("latitude")) is not None and num(config.get("longitude")) is not None:
        return float(config["latitude"]), float(config["longitude"]), text(config.get("locationName"), 120)
    shared = read_json_file(OMARCHY_LOCATION)
    if num(shared.get("latitude")) is not None and num(shared.get("longitude")) is not None:
        return float(shared["latitude"]), float(shared["longitude"]), text(shared.get("name"), 120)
    if station_coords:
        return station_coords[0], station_coords[1], ""
    return None


def nws_forecast_url(lat: float, lon: float) -> tuple[str, str]:
    """Resolve (and cache) the NWS gridpoint forecast URL for a coordinate."""
    cache_file = CACHE_DIR / f"nws-point-{lat:.4f},{lon:.4f}.json"
    cached = read_json_file(cache_file)
    saved_at = num(cached.get("savedAt")) or 0
    if 0 <= time.time() - saved_at < 7 * 86400 and is_nws_url(cached.get("forecast")):
        return cached["forecast"], text(cached.get("place"), 120)

    props = as_dict(as_dict(get_json(NWS_POINTS_URL.format(lat=f"{lat:.4f}", lon=f"{lon:.4f}"))).get("properties"))
    rel = as_dict(as_dict(props.get("relativeLocation")).get("properties"))
    place = ", ".join(p for p in (text(rel.get("city"), 80), text(rel.get("state"), 40)) if p) or f"{lat:.2f}, {lon:.2f}"
    forecast = props.get("forecast")
    if not is_nws_url(forecast):
        raise ValueError("unexpected forecast URL")
    try:
        CACHE_DIR.mkdir(parents=True, exist_ok=True)
        cache_file.write_text(json.dumps({"forecast": forecast, "place": place, "savedAt": time.time()}))
    except OSError:
        pass
    return forecast, place


def is_nws_url(url) -> bool:
    """Only follow forecast links that stay on the NWS API over HTTPS."""
    if not isinstance(url, str) or len(url) > 512:
        return False
    parsed = urllib.parse.urlparse(url)
    return parsed.scheme == "https" and parsed.hostname == NWS_HOST


def glyph_for(icon_url: str, is_day: bool) -> str:
    # e.g. https://api.weather.gov/icons/land/day/tsra_sct,40/sct?size=medium
    # path parts: ["", "icons", "land", "day", "tsra_sct,40", "sct"]; the
    # first code describes the start of the period.
    path = urllib.parse.urlparse(text(icon_url, 512)).path.split("/")
    code = path[4].split(",")[0] if len(path) > 4 else ""
    day_glyph, night_glyph = GLYPHS[NWS_ICON_FAMILY.get(code, "cloudy")]
    return day_glyph if is_day else night_glyph


def fetch_forecast(location) -> dict:
    if not location:
        return {"error": "Set a location in settings"}
    lat, lon, name = location
    try:
        url, place = nws_forecast_url(lat, lon)
        props = as_dict(as_dict(get_json(url, timeout=15)).get("properties"))
    except urllib.error.HTTPError as exc:
        if exc.code == 404:
            return {"error": "The NWS forecast only covers US locations"}
        return {"error": f"NWS forecast unavailable (HTTP {exc.code})"}
    except Exception as exc:
        return {"error": f"NWS forecast unavailable ({failure(exc)})"}

    periods = []
    for p in as_list(props.get("periods"))[:MAX_PERIODS]:
        p = as_dict(p)
        temp = num(p.get("temperature"))
        if temp is None:
            continue
        pop = num(as_dict(p.get("probabilityOfPrecipitation")).get("value"))
        is_day = p.get("isDaytime") is True
        periods.append({
            "name": text(p.get("name"), 40),
            "isDaytime": is_day,
            "temp": round(temp),
            "short": text(p.get("shortForecast"), 120),
            "precip": round(max(0, min(100, pop))) if pop is not None else 0,
            "icon": glyph_for(p.get("icon"), is_day),
        })
    updated = text(props.get("updateTime"), 40) or text(props.get("generatedAt"), 40)
    return {"place": text(name, 120) or place, "updated": updated, "periods": periods}


# ---------------------------------------------------------------- geocoding

def geocode(query: str) -> dict:
    query = text(query, 100)
    if len(query) < 2:
        return {"error": "Type at least two characters", "results": []}
    url = GEOCODE_URL + "?" + urllib.parse.urlencode({"name": query, "count": MAX_PLACES, "language": "en", "format": "json"})
    try:
        results = as_list(as_dict(get_json(url, timeout=8)).get("results"))
    except Exception as exc:
        return {"error": f"Location search failed ({failure(exc)})", "results": []}
    out = []
    for r in results[:MAX_PLACES]:
        r = as_dict(r)
        lat, lon = num(r.get("latitude")), num(r.get("longitude"))
        if lat is None or lon is None or not (-90 <= lat <= 90 and -180 <= lon <= 180):
            continue
        country = None if r.get("country_code") == "US" else text(r.get("country"), 60)
        parts = [text(r.get("name"), 80), text(r.get("admin1"), 60), country]
        out.append({
            "name": ", ".join(p for p in parts if p),
            "latitude": round(lat, 4),
            "longitude": round(lon, 4),
        })
    return {"results": out}


# ---------------------------------------------------------------- clipboard

def read_clipboard(selection: str) -> dict:
    """At most PASTE_LIMIT bytes of clipboard text within PASTE_TIMEOUT seconds.

    The panel's text fields paste through this instead of letting Qt read the
    clipboard itself, which has no size or time limit. wl-paste runs in its
    own process group, killed when this returns (including on SIGTERM, see
    main). It also runs under coreutils `timeout -s KILL`, which kills the
    whole group on its own (wl-paste and the `cat` it forks to read the
    transfer) shortly after the deadline, even if this process was killed
    outright, so a clipboard owner that holds the transfer open can't leave
    anything waiting behind."""
    cmd = ["timeout", "--signal=KILL", str(PASTE_TIMEOUT + 1),
           "wl-paste", "--no-newline", "--type", "text"] + (["--primary"] if selection == "primary" else [])
    try:
        proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, start_new_session=True)
    except OSError:
        return {"ok": False, "error": "Couldn't read the clipboard; wl-paste (wl-clipboard) is needed"}
    deadline = time.monotonic() + PASTE_TIMEOUT
    out = bytearray()
    error = None
    try:
        fd = proc.stdout.fileno()
        with selectors.DefaultSelector() as sel:
            sel.register(fd, selectors.EVENT_READ)
            while True:
                left = deadline - time.monotonic()
                if left <= 0:
                    error = "The clipboard didn't answer in time"
                    break
                if not sel.select(left):
                    continue
                chunk = os.read(fd, 65536)
                if not chunk:
                    break
                out += chunk
                if len(out) > PASTE_LIMIT:
                    error = f"The clipboard holds more than {PASTE_LIMIT} bytes, too much for this field"
                    break
        if error is None:
            try:
                code = proc.wait(timeout=max(0.05, deadline - time.monotonic()))
                if code in (126, 127):  # timeout couldn't run wl-paste
                    error = "Couldn't read the clipboard; wl-paste (wl-clipboard) is needed"
                elif code != 0:
                    error = "The clipboard has no text"
            except subprocess.TimeoutExpired:
                error = "The clipboard didn't answer in time"
    finally:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            pass
        proc.stdout.close()
        proc.wait()
    if error:
        return {"ok": False, "error": error}
    return {"ok": True, "text": CONTROL_RE.sub(" ", out.decode("utf-8", "replace")).strip()}


# ---------------------------------------------------------------- main

def _on_term(signum, frame):
    raise SystemExit(128 + signum)


def main() -> int:
    # The panel stops a helper with SIGTERM (a cancelled paste, a deadline).
    # Exit through Python so `finally` blocks run, e.g. read_clipboard's
    # process-group kill, instead of dying at once.
    signal.signal(signal.SIGTERM, _on_term)
    # Keep request children waitable (an inherited SIG_IGN would have the
    # kernel reap them, and free their pids, behind get_json's back).
    signal.signal(signal.SIGCHLD, signal.SIG_DFL)
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", default=str(DEFAULT_CONFIG))
    parser.add_argument("--layout", default=str(DEFAULT_LAYOUT))
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--show-config", action="store_true")
    mode.add_argument("--save-config", action="store_true")
    mode.add_argument("--save-layout", action="store_true")
    mode.add_argument("--geocode", metavar="QUERY")
    mode.add_argument("--paste", choices=("clipboard", "primary"))
    args = parser.parse_args()
    config_path = Path(os.path.expanduser(args.config))
    layout_path = Path(os.path.expanduser(args.layout))

    def read_json_stdin(label: str) -> dict:
        line = sys.stdin.readline(STDIN_LIMIT + 1)
        if len(line) > STDIN_LIMIT:
            raise ValueError(f"{label} is too long")
        try:
            incoming = json.loads(line or "{}")
        except RecursionError:
            raise ValueError(f"{label} must be a JSON object")
        if not isinstance(incoming, dict):
            raise ValueError(f"{label} must be a JSON object")
        return incoming

    if args.show_config:
        out = {"config": config_summary(load_config(config_path))}
    elif args.save_config:
        try:
            out = save_config(config_path, read_json_stdin("Settings"))
        except (ValueError, OSError) as exc:
            out = {"ok": False, "message": str(exc)}
    elif args.save_layout:
        try:
            out = save_layout(layout_path, read_json_stdin("Layout"))
        except (ValueError, OSError) as exc:
            out = {"ok": False, "message": str(exc)}
    elif args.geocode is not None:
        out = geocode(args.geocode)
    elif args.paste:
        out = read_clipboard(args.paste)
    else:
        config = load_config(config_path)
        layout = load_layout(layout_path)
        station, station_coords = fetch_station(config, layout)
        out = {
            "station": station,
            "forecast": fetch_forecast(resolve_location(config, station_coords)),
            "layout": layout,
            "fetchedAt": int(time.time()),
        }
    encoded = json.dumps(out, ensure_ascii=True, allow_nan=False)
    if len(encoded.encode("utf-8")) > OUTPUT_LIMIT:  # can't happen with the limits above; a backstop
        encoded = json.dumps({"error": "Result too large"})
    sys.stdout.write(encoded)
    return 0


if __name__ == "__main__":
    sys.exit(main())
