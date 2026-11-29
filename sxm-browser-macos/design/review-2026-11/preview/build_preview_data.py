#!/usr/bin/env python3
"""Generate real SXM/DAT preview payload and assemble self-contained preview.html.

Uses only Python 3.9+ standard library modules.
"""

from __future__ import annotations

import array
import base64
import glob
import json
import math
import sys
from pathlib import Path
from typing import Any


ROOT = Path("/Users/wuziyou/Documents/Project/SXMBrowser")
EXAMPLES_DIR = ROOT / "examples"
EXAMPLE_GRAPH_DIR = EXAMPLES_DIR / "example-graph"
MAC_PALETTES_PATH = (
    ROOT
    / "sxm-browser-macos/native/SXMBrowserNative/Sources/SXMBrowserCore/Resources/palettes.json"
)
WIN_PALETTES_PATH = (
    ROOT / "sxm-browser-windows/src/SXMBrowser.Core/Resources/palettes.json"
)

PREVIEW_DIR = Path(__file__).resolve().parent
REVIEW_DIR = PREVIEW_DIR.parent
SRC_HTML = PREVIEW_DIR / "preview.src.html"
SRC_CSS = PREVIEW_DIR / "preview.src.css"
SRC_JS = PREVIEW_DIR / "preview.src.js"
OUT_HTML = REVIEW_DIR / "preview.html"


def parse_engineering_float(text: str | None) -> float | None:
    if not text:
        return None
    s = text.strip()
    if not s:
        return None
    token = s.split()[0]
    multipliers = {
        "G": 1e9,
        "M": 1e6,
        "k": 1e3,
        "m": 1e-3,
        "u": 1e-6,
        "µ": 1e-6,
        "μ": 1e-6,
        "n": 1e-9,
        "p": 1e-12,
        "f": 1e-15,
    }
    try:
        return float(token)
    except ValueError:
        pass
    if len(token) >= 2 and token[-1] in multipliers:
        try:
            val = float(token[:-1])
            return val * multipliers[token[-1]]
        except ValueError:
            return None
    return None


def decode_header_text(raw: bytes) -> str:
    try:
        return raw.decode("utf-8")
    except UnicodeDecodeError:
        return raw.decode("latin1")


def parse_sxm_header(header_text: str) -> dict[str, str]:
    header: dict[str, str] = {}
    current_key: str | None = None
    lines: list[str] = []
    for line in header_text.splitlines():
        stripped = line.strip()
        if stripped.startswith(":") and stripped.endswith(":") and len(stripped) > 2:
            if current_key is not None:
                header[current_key] = "\n".join(lines).strip()
            current_key = stripped[1:-1].strip()
            lines = []
        else:
            lines.append(line)
    if current_key is not None:
        header[current_key] = "\n".join(lines).strip()
    return header


def parse_data_info(block: str) -> list[dict[str, str]]:
    channels: list[dict[str, str]] = []
    for raw_line in block.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        parts = [p.strip() for p in raw_line.strip("\r\n").split("\t") if p.strip()]
        if not parts or parts[0].lower() == "channel":
            continue
        if len(parts) >= 4:
            channels.append(
                {
                    "id": parts[0],
                    "name": parts[1],
                    "unit": parts[2],
                    "direction": parts[3].lower(),
                }
            )
    return channels


def is_freq_shift_name(name: str) -> bool:
    folded = name.lower()
    return any(k in folded for k in ("frequency shift", "freq", "df", "delta f")) or "Δf" in name


def classify_channel(name: str) -> str:
    folded = name.lower()
    afm_keywords = ("frequency shift", "freq", "df", "delta f", "amplitude", "excitation", "pll", "oc_")
    if any(k in folded for k in afm_keywords) or "Δf" in name:
        return "afm"
    tokens = [t for t in "".join(c if c.isalnum() else " " for c in folded).split() if t]
    if "z" in tokens or "topograph" in folded or "height" in folded:
        return "topography"
    return "conductanceOrCurrent"


def choose_default_channel(channels: list[dict[str, str]], z_controller_on: bool | None) -> str:
    freq = next((c["name"] for c in channels if is_freq_shift_name(c["name"])), None)
    if z_controller_on is False and freq:
        return freq
    for c in channels:
        folded = c["name"].lower()
        if any(k in folded for k in ("z", "height", "topography")):
            return c["name"]
    if freq:
        return freq
    return channels[0]["name"]


def parse_z_controller(block: str | None) -> tuple[str | None, bool | None, str | None, float | None]:
    if not block:
        return None, None, None, None
    rows = [ln.strip("\r\n") for ln in block.splitlines() if ln.strip()]
    if len(rows) < 2:
        return None, None, None, None
    cols = [c.strip().lower() for c in rows[0].split("\t") if c.strip()]
    vals = [v.strip() for v in rows[1].split("\t") if v.strip()]
    if not vals:
        return None, None, None, None
    name = vals[0] if len(vals) > 0 else None
    on_idx = cols.index("on") if "on" in cols else 1
    sp_idx = cols.index("setpoint") if "setpoint" in cols else 2
    on_val: bool | None = None
    if on_idx < len(vals):
        tok = vals[on_idx].strip().lower()
        if tok in ("1", "true", "on", "yes"):
            on_val = True
        elif tok in ("0", "false", "off", "no"):
            on_val = False
    sp_raw = vals[sp_idx] if sp_idx < len(vals) else None
    sp_num = parse_engineering_float(sp_raw)
    return name, on_val, sp_raw, sp_num


def plane_linear_fit(values: list[float], width: int, height: int) -> list[float]:
    """Match SXMRender.swift planeLinearFit (least-squares z = ax + by + c in double)."""
    x_scale = float(max(1, width - 1))
    y_scale = float(max(1, height - 1))
    ref_h: float | None = None
    count = 0.0
    sum_x = 0.0
    sum_y = 0.0
    sum_z = 0.0

    for y in range(height):
        yn = y / y_scale
        row_off = y * width
        for x in range(width):
            v = values[row_off + x]
            if not math.isfinite(v):
                continue
            if ref_h is None:
                ref_h = v
            count += 1.0
            sum_x += x / x_scale
            sum_y += yn
            sum_z += v - ref_h

    if count < 3 or ref_h is None:
        return list(values)

    mean_x = sum_x / count
    mean_y = sum_y / count
    mean_z = sum_z / count

    xx = xy = yy = xz = yz = 0.0
    for y in range(height):
        dy = y / y_scale - mean_y
        row_off = y * width
        for x in range(width):
            v = values[row_off + x]
            if not math.isfinite(v):
                continue
            dx = x / x_scale - mean_x
            dz = (v - ref_h) - mean_z
            xx += dx * dx
            xy += dx * dy
            yy += dy * dy
            xz += dx * dz
            yz += dy * dz

    det = xx * yy - xy * xy
    if xx <= 0.0 or yy <= 0.0 or det <= 64.0 * sys.float_info.epsilon * xx * yy:
        return list(values)

    slope_x = (xz * yy - yz * xy) / det
    slope_y = (yz * xx - xz * xy) / det

    out = [math.nan] * (width * height)
    for y in range(height):
        dy = y / y_scale - mean_y
        row_off = y * width
        for x in range(width):
            v = values[row_off + x]
            if not math.isfinite(v):
                continue
            dx = x / x_scale - mean_x
            fitted = mean_z + slope_x * dx + slope_y * dy
            out[row_off + x] = (v - ref_h) - fitted
    return out


def downsample_box(values: list[float], width: int, height: int, max_side: int = 256) -> tuple[list[float], int, int]:
    if max(width, height) <= max_side:
        return values, width, height
    scale = max_side / float(max(width, height))
    out_w = max(1, int(round(width * scale)))
    out_h = max(1, int(round(height * scale)))
    out = [math.nan] * (out_w * out_h)
    for oy in range(out_h):
        y0 = int(math.floor(oy * height / out_h))
        y1 = min(height, max(y0 + 1, int(math.ceil((oy + 1) * height / out_h))))
        for ox in range(out_w):
            x0 = int(math.floor(ox * width / out_w))
            x1 = min(width, max(x0 + 1, int(math.ceil((ox + 1) * width / out_w))))
            total = 0.0
            cnt = 0
            for sy in range(y0, y1):
                row_off = sy * width
                for sx in range(x0, x1):
                    v = values[row_off + sx]
                    if math.isfinite(v):
                        total += v
                        cnt += 1
            if cnt > 0:
                out[oy * out_w + ox] = total / cnt
    return out, out_w, out_h


def compute_stats_and_hist(values: list[float], bins: int = 64) -> dict[str, Any]:
    finite = [v for v in values if math.isfinite(v)]
    if not finite:
        return {
            "count": 0,
            "nanCount": len(values),
            "min": 0.0,
            "max": 1.0,
            "p1": 0.0,
            "p99": 1.0,
            "mean": 0.0,
            "std": 0.0,
            "sigmaLow": 0.0,
            "sigmaHigh": 1.0,
            "hist": [0] * bins,
        }
    finite.sort()
    n = len(finite)
    vmin = finite[0]
    vmax = finite[-1]

    def pct(p: float) -> float:
        if n == 1:
            return finite[0]
        idx = p * (n - 1)
        lo = int(math.floor(idx))
        hi = min(n - 1, lo + 1)
        frac = idx - lo
        return finite[lo] * (1.0 - frac) + finite[hi] * frac

    p1 = pct(0.01)
    p99 = pct(0.99)
    mean = sum(finite) / n
    var = sum((v - mean) ** 2 for v in finite) / n
    std = math.sqrt(max(0.0, var))
    sigma_low = max(vmin, mean - 2.5 * std)
    sigma_high = min(vmax, mean + 2.5 * std)
    if sigma_high <= sigma_low:
        sigma_low, sigma_high = vmin, vmax

    span = vmax - vmin
    hist = [0] * bins
    if span > 0:
        inv_w = bins / span
        for v in finite:
            idx = int((v - vmin) * inv_w)
            if idx < 0:
                idx = 0
            elif idx >= bins:
                idx = bins - 1
            hist[idx] += 1
    else:
        hist[0] = n

    return {
        "count": n,
        "nanCount": len(values) - n,
        "min": vmin,
        "max": vmax,
        "p1": p1,
        "p99": p99,
        "mean": mean,
        "std": std,
        "sigmaLow": sigma_low,
        "sigmaHigh": sigma_high,
        "hist": hist,
    }


def quantize_uint16_base64(values: list[float], vmin: float, vmax: float) -> str:
    span = vmax - vmin
    arr = array.array("H")
    if span <= 0:
        for v in values:
            arr.append(0 if not math.isfinite(v) else 32768)
    else:
        inv_span = 65534.0 / span
        for v in values:
            if not math.isfinite(v):
                arr.append(0)
            else:
                q = 1 + int(round((v - vmin) * inv_span))
                if q < 1:
                    q = 1
                elif q > 65535:
                    q = 65535
                arr.append(q)
    if sys.byteorder != "little":
        arr.byteswap()
    return base64.b64encode(arr.tobytes()).decode("ascii")


def parse_sxm_file(path: Path) -> dict[str, Any]:
    raw = path.read_bytes()
    end_idx = raw.find(b":SCANIT_END:")
    if end_idx < 0:
        raise ValueError(f":SCANIT_END: not found in {path}")
    marker_idx = raw.find(b"\x1a\x04", end_idx)
    if marker_idx < 0:
        raise ValueError(f"0x1a04 marker not found in {path}")
    data_start = marker_idx + 2

    header_text = decode_header_text(raw[:end_idx])
    header = parse_sxm_header(header_text)

    px_tokens = header.get("SCAN_PIXELS", "").split()
    if len(px_tokens) < 2:
        raise ValueError(f"Missing SCAN_PIXELS in {path}")
    width, height = int(px_tokens[0]), int(px_tokens[1])

    range_tokens = header.get("SCAN_RANGE", "").split()
    range_x = float(range_tokens[0]) if len(range_tokens) >= 1 else 0.0
    range_y = float(range_tokens[1]) if len(range_tokens) >= 2 else range_x

    offset_tokens = header.get("SCAN_OFFSET", "").split()
    offset_x = float(offset_tokens[0]) if len(offset_tokens) >= 1 else 0.0
    offset_y = float(offset_tokens[1]) if len(offset_tokens) >= 2 else 0.0

    angle = float(header["SCAN_ANGLE"].split()[0]) if header.get("SCAN_ANGLE") else 0.0
    scan_dir = header.get("SCAN_DIR", "down").strip().lower()
    bias = parse_engineering_float(header.get("BIAS"))
    rec_date = header.get("REC_DATE", "").strip()
    rec_time = header.get("REC_TIME", "").strip()
    acq_time = parse_engineering_float(header.get("ACQ_TIME"))
    temp_k = (
        parse_engineering_float(header.get("Temperature 2>Temperature 2 (K)"))
        or parse_engineering_float(header.get("Temperature 1>Temperature 1 (K)"))
        or parse_engineering_float(header.get("REC_TEMP"))
    )
    if temp_k is not None and temp_k >= 10000:
        temp_k = None
    scan_speed = (
        parse_engineering_float(header.get("Scan>speed forw. (m/s)"))
        or parse_engineering_float(header.get("Scan>Speed forw. (m/s)"))
        or parse_engineering_float(header.get("Scan>speed (m/s)"))
    )
    comment = header.get("COMMENT", "").strip()

    ctrl_name, feedback_on, setpoint_raw, setpoint_val = parse_z_controller(
        header.get("Z-CONTROLLER")
    )

    channels = parse_data_info(header.get("DATA_INFO", ""))
    if not channels:
        raise ValueError(f"No DATA_INFO channels in {path}")

    default_channel = choose_default_channel(channels, feedback_on)
    default_kind = classify_channel(default_channel)
    default_unit = next((c["unit"] for c in channels if c["name"] == default_channel), "")
    default_processing = "Plane linear fit" if default_kind == "topography" else "Raw"

    plane_offsets: dict[str, int] = {}
    plane_index = 0
    for ch in channels:
        plane_offsets[ch["name"]] = plane_index
        plane_index += 2 if ch["direction"] == "both" else 1
    total_planes = plane_index

    n_pixels = width * height
    plane_bytes = n_pixels * 4
    expected_len = data_start + total_planes * plane_bytes
    if len(raw) != expected_len:
        raise ValueError(
            f"Size mismatch in {path}: got {len(raw)}, expected {expected_len}"
        )

    target_plane_idx = plane_offsets[default_channel]
    offset_bytes = data_start + target_plane_idx * plane_bytes
    f_arr = array.array("f")
    f_arr.frombytes(raw[offset_bytes : offset_bytes + plane_bytes])
    if sys.byteorder == "little":
        f_arr.byteswap()
    raw_values = [float(x) for x in f_arr]

    if scan_dir == "up":
        flipped = [0.0] * n_pixels
        for y in range(height):
            src_row = (height - 1 - y) * width
            dst_row = y * width
            flipped[dst_row : dst_row + width] = raw_values[src_row : src_row + width]
        raw_values = flipped

    processed = (
        plane_linear_fit(raw_values, width, height)
        if default_kind == "topography"
        else raw_values
    )

    stats = compute_stats_and_hist(processed, bins=64)
    grid_vals, gw, gh = downsample_box(processed, width, height, max_side=256)
    grid_b64 = quantize_uint16_base64(grid_vals, stats["min"], stats["max"])

    raw_header_preview: list[list[str]] = []
    for k in sorted(header.keys()):
        v = header[k].replace("\r\n", " ").replace("\n", " | ").strip()
        if not v:
            continue
        if len(v) > 140:
            v = v[:137] + "..."
        raw_header_preview.append([k, v])

    return {
        "id": path.stem,
        "name": path.name,
        "folder": path.parent.name,
        "w": width,
        "h": height,
        "gw": gw,
        "gh": gh,
        "defaultChannel": default_channel,
        "defaultUnit": default_unit,
        "channelKind": default_kind,
        "defaultProcessing": default_processing,
        "rangeX": range_x,
        "rangeY": range_y,
        "offsetX": offset_x,
        "offsetY": offset_y,
        "angle": angle,
        "scanDir": scan_dir,
        "bias": bias,
        "setpoint": setpoint_val,
        "setpointRaw": setpoint_raw,
        "feedbackOn": feedback_on,
        "controller": ctrl_name,
        "tempK": temp_k,
        "scanSpeed": scan_speed,
        "acqTime": acq_time,
        "comment": comment,
        "date": rec_date,
        "time": rec_time,
        "channels": [{"name": c["name"], "unit": c["unit"], "direction": c["direction"]} for c in channels],
        "grid": grid_b64,
        "stats": stats,
        "rawHeader": raw_header_preview,
        "spectra": [],
    }


def scan_coord_to_uv(
    px: float,
    py: float,
    range_x: float,
    range_y: float,
    offset_x: float,
    offset_y: float,
    angle_deg: float,
) -> tuple[float, float] | None:
    if not (range_x > 0 and range_y > 0):
        return None
    dx = px - offset_x
    dy = py - offset_y
    rad = angle_deg * math.pi / 180.0
    c = math.cos(rad)
    s = math.sin(rad)
    scan_x = c * dx - s * dy
    scan_y = s * dx + c * dy
    u = 0.5 + scan_x / range_x
    v = 0.5 - scan_y / range_y
    return u, v


def parse_dat_file(path: Path) -> dict[str, Any] | None:
    raw = path.read_bytes()
    text = decode_header_text(raw)
    lines = text.splitlines()
    hdr: dict[str, str] = {}
    data_idx: int | None = None
    for idx, line in enumerate(lines):
        if line.strip() == "[DATA]":
            data_idx = idx
            break
        parts = line.split("\t")
        if len(parts) >= 2:
            hdr[parts[0].strip()] = parts[1].strip()
    if data_idx is None or data_idx + 1 >= len(lines):
        return None

    cols = [c.strip() for c in lines[data_idx + 1].split("\t") if c.strip()]
    if len(cols) < 2:
        return None

    x_idx = 0
    if "Current (A)" in cols:
        y_idx = cols.index("Current (A)")
    else:
        y_idx = 1

    xs_all: list[float] = []
    ys_all: list[float] = []
    for row_line in lines[data_idx + 2 :]:
        if not row_line.strip():
            continue
        cells = row_line.split("\t")
        if max(x_idx, y_idx) >= len(cells):
            continue
        xv = parse_engineering_float(cells[x_idx])
        yv = parse_engineering_float(cells[y_idx])
        if xv is None or yv is None or not (math.isfinite(xv) and math.isfinite(yv)):
            continue
        xs_all.append(xv)
        ys_all.append(yv)

    if len(xs_all) < 2:
        return None

    max_pts = 200
    if len(xs_all) > max_pts:
        step = (len(xs_all) - 1) / float(max_pts - 1)
        indices = [int(round(i * step)) for i in range(max_pts)]
        xs = [xs_all[i] for i in indices]
        ys = [ys_all[i] for i in indices]
    else:
        xs = xs_all
        ys = ys_all

    px = parse_engineering_float(hdr.get("X (m)"))
    py = parse_engineering_float(hdr.get("Y (m)"))
    return {
        "name": path.name,
        "experiment": hdr.get("Experiment", "Spectroscopy"),
        "px": px,
        "py": py,
        "xLabel": cols[x_idx],
        "yLabel": cols[y_idx],
        "columns": cols,
        "xs": xs,
        "ys": ys,
    }


def resample_palette(stops: list[dict[str, float]]) -> list[int]:
    sorted_stops = sorted(stops, key=lambda s: float(s["position"]))
    out: list[int] = []
    for i in range(256):
        t = i / 255.0
        if t <= sorted_stops[0]["position"]:
            s = sorted_stops[0]
            r, g, b = s["r"], s["g"], s["b"]
        elif t >= sorted_stops[-1]["position"]:
            s = sorted_stops[-1]
            r, g, b = s["r"], s["g"], s["b"]
        else:
            r = g = b = 0.0
            for j in range(len(sorted_stops) - 1):
                s0 = sorted_stops[j]
                s1 = sorted_stops[j + 1]
                p0 = float(s0["position"])
                p1 = float(s1["position"])
                if p0 <= t <= p1:
                    f = 0.0 if p1 == p0 else (t - p0) / (p1 - p0)
                    r = s0["r"] * (1.0 - f) + s1["r"] * f
                    g = s0["g"] * (1.0 - f) + s1["g"] * f
                    b = s0["b"] * (1.0 - f) + s1["b"] * f
                    break
        out.append(max(0, min(255, int(round(r * 255.0)))))
        out.append(max(0, min(255, int(round(g * 255.0)))))
        out.append(max(0, min(255, int(round(b * 255.0)))))
    return out


def load_palettes() -> list[dict[str, Any]]:
    mac_data = json.loads(MAC_PALETTES_PATH.read_text(encoding="utf-8"))
    win_data = json.loads(WIN_PALETTES_PATH.read_text(encoding="utf-8"))

    label_map = {
        "blueViolet": "Ink Violet",
        "duskViolet": "Dusk Violet",
        "ember": "Ember",
        "gray": "Basic gray",
    }
    order = ["duskViolet", "blueViolet", "ember", "gray"]
    mac_by_name = {p["name"]: p for p in mac_data["palettes"]}

    palettes: list[dict[str, Any]] = []
    for name in order:
        p = mac_by_name[name]
        rgb = resample_palette(p["stops"])
        palettes.append(
            {
                "id": name,
                "label": label_map[name],
                "proposed": False,
                "lut": base64.b64encode(bytes(rgb)).decode("ascii"),
            }
        )

    win_by_name = {p["name"]: p for p in win_data["palettes"]}
    if "gwyddion" in win_by_name:
        rgb = resample_palette(win_by_name["gwyddion"]["stops"])
        palettes.append(
            {
                "id": "gwyddion",
                "label": "Gwyddion（新增）",
                "proposed": True,
                "lut": base64.b64encode(bytes(rgb)).decode("ascii"),
            }
        )

    coolwarm_stops = [
        {"position": 0.0, "r": 59.0 / 255.0, "g": 76.0 / 255.0, "b": 192.0 / 255.0},
        {"position": 0.5, "r": 221.0 / 255.0, "g": 221.0 / 255.0, "b": 221.0 / 255.0},
        {"position": 1.0, "r": 180.0 / 255.0, "g": 4.0 / 255.0, "b": 38.0 / 255.0},
    ]
    palettes.append(
        {
            "id": "coolwarm",
            "label": "Coolwarm 发散（新增）",
            "proposed": True,
            "lut": base64.b64encode(bytes(resample_palette(coolwarm_stops))).decode("ascii"),
        }
    )
    return palettes


def collect_dataset() -> dict[str, Any]:
    sxm_paths = sorted(
        [Path(p) for p in glob.glob(str(EXAMPLES_DIR / "*.sxm"))]
        + [Path(p) for p in glob.glob(str(EXAMPLE_GRAPH_DIR / "*.sxm"))],
        key=lambda p: p.name,
    )
    dat_paths_by_dir: dict[Path, list[Path]] = {}
    for d in sorted(
        [Path(p) for p in glob.glob(str(EXAMPLE_GRAPH_DIR / "*.dat"))],
        key=lambda p: p.name,
    ):
        dat_paths_by_dir.setdefault(d.parent, []).append(d)

    parsed_dats: dict[Path, dict[str, Any]] = {}
    for d_list in dat_paths_by_dir.values():
        for dp in d_list:
            parsed = parse_dat_file(dp)
            if parsed is not None:
                parsed_dats[dp] = parsed

    files: list[dict[str, Any]] = []
    total_spectra = 0
    for sxm_path in sxm_paths:
        item = parse_sxm_file(sxm_path)
        stem = sxm_path.stem
        for dp in dat_paths_by_dir.get(sxm_path.parent, []):
            if dp.name.startswith(stem) and dp in parsed_dats:
                dat = parsed_dats[dp]
                uv = (
                    scan_coord_to_uv(
                        dat["px"],
                        dat["py"],
                        item["rangeX"],
                        item["rangeY"],
                        item["offsetX"],
                        item["offsetY"],
                        item["angle"],
                    )
                    if dat["px"] is not None and dat["py"] is not None
                    else None
                )
                u, v = uv if uv is not None else (0.5, 0.5)
                item["spectra"].append(
                    {
                        "name": dat["name"],
                        "experiment": dat["experiment"],
                        "u": round(u, 5),
                        "v": round(v, 5),
                        "xLabel": dat["xLabel"],
                        "yLabel": dat["yLabel"],
                        "columns": dat["columns"],
                        "xs": [float(f"{x:.5g}") for x in dat["xs"]],
                        "ys": [float(f"{y:.5g}") for y in dat["ys"]],
                    }
                )
                total_spectra += 1
        files.append(item)

    return {
        "datasetName": "examples (Au(111) · STM/AFM)",
        "palettes": load_palettes(),
        "files": files,
        "summary": {
            "fileCount": len(files),
            "spectrumCount": total_spectra,
        },
    }


def build_html(payload: dict[str, Any]) -> None:
    if not SRC_HTML.exists():
        raise FileNotFoundError(f"Missing template {SRC_HTML}")
    html = SRC_HTML.read_text(encoding="utf-8")
    css = SRC_CSS.read_text(encoding="utf-8") if SRC_CSS.exists() else ""
    js = SRC_JS.read_text(encoding="utf-8") if SRC_JS.exists() else ""

    data_js = "window.SXM_PREVIEW_DATA = " + json.dumps(
        payload, ensure_ascii=False, separators=(",", ":")
    ) + ";"

    html = html.replace("/*__SXM_PREVIEW_CSS__*/", css)
    html = html.replace("/*__SXM_PREVIEW_DATA__*/", data_js)
    html = html.replace("/*__SXM_PREVIEW_SCRIPT__*/", js)
    OUT_HTML.write_text(html, encoding="utf-8")


def main() -> int:
    payload = collect_dataset()
    if SRC_HTML.exists():
        build_html(payload)
        size_kb = OUT_HTML.stat().st_size / 1024.0
        print(
            f"Built preview.html: {payload['summary']['fileCount']} files, "
            f"{payload['summary']['spectrumCount']} spectra, "
            f"{len(payload['palettes'])} palettes, size={size_kb:.1f} KB"
        )
    else:
        print(
            f"Parsed dataset only (template pending): {payload['summary']['fileCount']} files, "
            f"{payload['summary']['spectrumCount']} spectra, "
            f"{len(payload['palettes'])} palettes"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
