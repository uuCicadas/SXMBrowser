(function () {
  "use strict";

  const DATA = window.SXM_PREVIEW_DATA;
  if (!DATA || !Array.isArray(DATA.files)) {
    throw new Error("Missing window.SXM_PREVIEW_DATA");
  }

  // =========================================================================
  // 1. State & URL Params
  // =========================================================================
  const params = new URLSearchParams(window.location.search);
  function validParam(key, allowed, fallback) {
    const v = params.get(key);
    return allowed.includes(v) ? v : fallback;
  }

  const defaultSelected =
    DATA.files.find((f) => f.name === "Au1110365.sxm") || DATA.files[0];

  const state = {
    scheme: validParam("scheme", ["current", "proposed"], "proposed"),
    theme: validParam("theme", ["light", "dark"], "dark"),
    view: validParam("view", ["grid", "single"], "grid"),
    annotate: params.get("annotate") === "1",
    selectedId: defaultSelected ? defaultSelected.id : null,
    selectedIds: new Set(defaultSelected ? [defaultSelected.id] : []),
    sidebarScope: "all", // all | tag
    activeTag: "all",
    searchQuery: "",
    sortKey: "recorded", // recorded | name | modified
    sortAsc: false,
    gridColumns: 3,

    // Palette & scale controls
    stmGlobalPalette: "duskViolet",
    inspectorPalette: "duskViolet",
    paletteScope: "channel", // current | channel
    invertPalette: false,
    rangePreset: "percentile", // full | percentile | sigma | manual
    customMin: null,
    customMax: null,
    histLogY: false,

    // Proposed UI controls
    inspectorTab: "display", // display | info | spectra
    paletteMenuOpen: false,
    showColorbar: true,
    showReadout: false, // default OFF per U-17 / plan
    drawerExpanded: true,
    focusedSpectrumIdx: 0,
    rawHeaderFilter: "",
    sidebarFocused: true,

    // Single viewer zoom/pan
    zoomMode: "fit", // fit | custom
    zoomScale: 1.0,
    panX: 0,
    panY: 0,

    // Pinned annotation index
    pinnedAnnot: null,
  };

  // =========================================================================
  // 2. Decode LUTs & Quantized Grids
  // =========================================================================
  function b64ToBytes(b64) {
    const bin = atob(b64);
    const out = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) {
      out[i] = bin.charCodeAt(i);
    }
    return out;
  }

  const PALETTES = {};
  for (const p of DATA.palettes) {
    PALETTES[p.id] = {
      id: p.id,
      label: p.label,
      proposed: !!p.proposed,
      lut: b64ToBytes(p.lut),
    };
  }

  const DECODED_GRIDS = new Map();
  function getGrid(file) {
    if (!DECODED_GRIDS.has(file.id)) {
      const bytes = b64ToBytes(file.grid);
      const u16 = new Uint16Array(bytes.buffer, bytes.byteOffset, bytes.byteLength / 2);
      DECODED_GRIDS.set(file.id, u16);
    }
    return DECODED_GRIDS.get(file.id);
  }

  // Assign deterministic demo tags to files for Sidebar "标签" view
  const TAG_DEFS = [
    { id: "au111", name: "Au(111) STM", color: "#E69F00" },
    { id: "afm", name: "恒高 nc-AFM", color: "#0072B2" },
    { id: "partial", name: "停扫含 NaN", color: "#D55E00" },
  ];
  function tagsForFile(file) {
    const out = [];
    if (file.channelKind === "topography") out.push("au111");
    else out.push("afm");
    if (file.stats.nanCount > 0) out.push("partial");
    return out;
  }

  // =========================================================================
  // 3. Physical Formatting & WCAG Contrast Helpers
  // =========================================================================
  const SI_PREFIXES = [
    [1e9, "G"],
    [1e6, "M"],
    [1e3, "k"],
    [1.0, ""],
    [1e-3, "m"],
    [1e-6, "µ"],
    [1e-9, "n"],
    [1e-12, "p"],
    [1e-15, "f"],
  ];

  function formatScalar(val, maxDigits = 2) {
    const mag = Math.abs(val);
    let digits = maxDigits;
    if (mag >= 100) digits = 0;
    else if (mag >= 10) digits = Math.min(maxDigits, 1);
    let txt = val.toFixed(digits);
    if (txt.includes(".")) {
      txt = txt.replace(/0+$/, "").replace(/\.$/, "");
    }
    return txt === "-0" ? "0" : txt;
  }

  function formatSI(val, unit, maxDigits = 2) {
    if (val === null || val === undefined || !Number.isFinite(val)) return "—";
    const suffix = unit ? " " + unit : "";
    if (val === 0 || Math.abs(val) < 1e-18) return "0" + suffix;
    const abs = Math.abs(val);
    for (const [scale, sym] of SI_PREFIXES) {
      if (abs >= scale * 0.9995) {
        const scaled = val / scale;
        const num = formatScalar(scaled, maxDigits);
        const u = sym + unit;
        return u ? num + " " + u : num;
      }
    }
    return val.toExponential(2) + suffix;
  }

  function formatFootprint(file) {
    const rx = file.rangeX, ry = file.rangeY;
    if (!(rx > 0 && ry > 0)) return "—";
    const dom = Math.max(rx, ry);
    for (const [scale, sym] of SI_PREFIXES) {
      if (dom >= scale * 0.9995) {
        return formatScalar(rx / scale, 2) + " × " + formatScalar(ry / scale, 2) + " " + sym + "m";
      }
    }
    return formatSI(rx, "m") + " × " + formatSI(ry, "m");
  }

  function formatDuration(sec) {
    if (!Number.isFinite(sec) || sec <= 0) return "—";
    if (sec < 60) return formatScalar(sec, 1) + " s";
    const r = Math.round(sec);
    const m = Math.floor(r / 60);
    const s = r % 60;
    return m + "m " + s + "s";
  }

  function formatCompactCurrentBug(val) {
    // Reproduces AppTheme.compact() ("u" instead of "µ", %.2g -> 1e+02)
    if (!Number.isFinite(val)) return "—";
    if (val === 0) return "0";
    const abs = Math.abs(val);
    const prefs = [
      [1e9, "G"], [1e6, "M"], [1e3, "k"], [1, ""],
      [1e-3, "m"], [1e-6, "u"], [1e-9, "n"], [1e-12, "p"],
    ];
    for (const [s, sym] of prefs) {
      if (abs >= s) {
        const sc = val / s;
        if (Math.abs(sc) >= 100) return sc.toFixed(0) + sym;
        if (Math.abs(sc) >= 10) return Number(sc.toPrecision(2)).toString() + sym;
        return Number(sc.toPrecision(3)).toString() + sym;
      }
    }
    return val.toExponential(2);
  }

  function parseHexRgb(hex) {
    const m = /^#?([0-9a-f]{6})$/i.exec(hex.trim());
    if (!m) return [0, 0, 0];
    const n = parseInt(m[1], 16);
    return [(n >> 16) & 255, (n >> 8) & 255, n & 255];
  }

  function blendRgbaOver(fgRgba, bgRgb) {
    const a = fgRgba[3];
    return [
      fgRgba[0] * a + bgRgb[0] * (1 - a),
      fgRgba[1] * a + bgRgb[1] * (1 - a),
      fgRgba[2] * a + bgRgb[2] * (1 - a),
    ];
  }

  function relLuminance(rgb) {
    const lin = rgb.map((c) => {
      const s = c / 255;
      return s <= 0.03928 ? s / 12.92 : Math.pow((s + 0.055) / 1.055, 2.4);
    });
    return 0.2126 * lin[0] + 0.7152 * lin[1] + 0.0722 * lin[2];
  }

  function contrastRatio(rgbA, rgbB) {
    const l1 = relLuminance(rgbA);
    const l2 = relLuminance(rgbB);
    const hi = Math.max(l1, l2);
    const lo = Math.min(l1, l2);
    return (hi + 0.05) / (lo + 0.05);
  }

  // Spectrum Curve Palettes & Patterns
  const CURVE_COLORS_CURRENT = [
    "#0072B2", "#D55E00", "#009E73", "#CC79A7", "#E69F00", "#56B4E9", "#000000"
  ];
  const CURVE_COLORS_CURRENT_DARK = [
    "#0072B2", "#D55E00", "#009E73", "#CC79A7", "#E69F00", "#56B4E9", "#E0E6F0"
  ];
  const CURVE_COLORS_PROPOSED_LIGHT = [
    "#0072B2", "#C24F00", "#007A5A", "#B04A8C", "#A86E00", "#2B8CC4", "#1D1F23"
  ];
  const CURVE_COLORS_PROPOSED_DARK = [
    "#56B4E9", "#E69F00", "#2BC59A", "#E08CC0", "#F0E442", "#4E9BDB", "#E6E9EE"
  ];
  const LINE_DASHES = [[], [8, 4], [1, 3], [8, 3, 1, 3]];

  function curveStyle(idx) {
    let cols;
    if (state.scheme === "current") {
      cols = state.theme === "dark" ? CURVE_COLORS_CURRENT_DARK : CURVE_COLORS_CURRENT;
    } else {
      cols = state.theme === "dark" ? CURVE_COLORS_PROPOSED_DARK : CURVE_COLORS_PROPOSED_LIGHT;
    }
    return {
      color: cols[idx % cols.length],
      dash: LINE_DASHES[idx % LINE_DASHES.length],
    };
  }

  // =========================================================================
  // 4. Scale, Palette & Canvas Colorization
  // =========================================================================
  function getSelectedFile() {
    return DATA.files.find((f) => f.id === state.selectedId) || DATA.files[0];
  }

  function defaultPaletteForFile(file, isProposed) {
    if (file.channelKind === "afm") {
      return isProposed ? "coolwarm" : "gray";
    }
    return "duskViolet";
  }

  function activeRangeForFile(file, useGlobal) {
    const st = file.stats;
    if (useGlobal || state.rangePreset === "percentile") {
      return { vmin: st.p1, vmax: st.p99 };
    }
    if (state.rangePreset === "full") {
      return { vmin: st.min, vmax: st.max };
    }
    if (state.rangePreset === "sigma") {
      return { vmin: st.sigmaLow, vmax: st.sigmaHigh };
    }
    const vmin = state.customMin !== null ? state.customMin : st.p1;
    const vmax = state.customMax !== null ? state.customMax : st.p99;
    return {
      vmin: Math.min(vmin, vmax),
      vmax: Math.max(vmin + 1e-30, vmax),
    };
  }

  function resolveFileRenderOptions(file) {
    const isCurrentFile = file.id === state.selectedId;
    if (state.scheme === "current") {
      if (isCurrentFile && state.view === "single") {
        const range = activeRangeForFile(file, false);
        return {
          paletteId: state.inspectorPalette,
          invert: state.invertPalette,
          vmin: range.vmin,
          vmax: range.vmax,
        };
      }
      if (isCurrentFile && state.view === "grid") {
        // Reproduces U-02: current thumbnail re-renders with Inspector state!
        const range = activeRangeForFile(file, false);
        return {
          paletteId: state.inspectorPalette,
          invert: state.invertPalette,
          vmin: range.vmin,
          vmax: range.vmax,
        };
      }
      return {
        paletteId: file.channelKind === "afm" ? "gray" : state.stmGlobalPalette,
        invert: false,
        vmin: file.stats.p1,
        vmax: file.stats.p99,
      };
    }

    // Proposed scheme
    if (isCurrentFile) {
      const range = activeRangeForFile(file, false);
      return {
        paletteId: state.inspectorPalette,
        invert: state.invertPalette,
        vmin: range.vmin,
        vmax: range.vmax,
      };
    }
    // Other thumbnails stay visually consistent; when scope == "channel", matching channel kind updates together
    const selected = getSelectedFile();
    const useShared =
      state.paletteScope === "channel" &&
      selected &&
      selected.channelKind === file.channelKind;
    return {
      paletteId: useShared
        ? state.inspectorPalette
        : defaultPaletteForFile(file, true),
      invert: useShared ? state.invertPalette : false,
      vmin: file.stats.p1,
      vmax: file.stats.p99,
    };
  }

  const offscreenCache = new Map();
  function drawFileToCanvas(canvas, file, opts, smooth) {
    const w = file.gw;
    const h = file.gh;
    const key = `${file.id}|${opts.paletteId}|${opts.invert ? 1 : 0}|${opts.vmin.toPrecision(6)}|${opts.vmax.toPrecision(6)}`;
    let off = offscreenCache.get(key);
    if (!off) {
      off = document.createElement("canvas");
      off.width = w;
      off.height = h;
      const octx = off.getContext("2d");
      const imgData = octx.createImageData(w, h);
      const dst = imgData.data;
      const grid = getGrid(file);
      const pal = (PALETTES[opts.paletteId] || PALETTES.duskViolet).lut;
      const zmin = file.stats.min;
      const zspan = file.stats.max - zmin;
      const vmin = opts.vmin;
      const vspan = Math.max(1e-30, opts.vmax - vmin);
      const invZ = zspan / 65534.0;
      const invSpan = 255.0 / vspan;
      const invert = opts.invert;

      for (let i = 0; i < grid.length; i++) {
        const q = grid[i];
        const p4 = i * 4;
        if (q === 0) {
          dst[p4] = 0;
          dst[p4 + 1] = 0;
          dst[p4 + 2] = 0;
          dst[p4 + 3] = 0;
          continue;
        }
        const z = zmin + (q - 1) * invZ;
        let t = (z - vmin) * invSpan;
        if (t < 0) t = 0;
        else if (t > 255) t = 255;
        let idx = t | 0;
        if (invert) idx = 255 - idx;
        const p3 = idx * 3;
        dst[p4] = pal[p3];
        dst[p4 + 1] = pal[p3 + 1];
        dst[p4 + 2] = pal[p3 + 2];
        dst[p4 + 3] = 255;
      }
      octx.putImageData(imgData, 0, 0);
      if (offscreenCache.size > 48) offscreenCache.clear();
      offscreenCache.set(key, off);
    }

    canvas.width = w;
    canvas.height = h;
    const ctx = canvas.getContext("2d");
    ctx.clearRect(0, 0, w, h);
    ctx.imageSmoothingEnabled = !!smooth;
    ctx.drawImage(off, 0, 0);
  }

  function paletteCssGradient(paletteId, invert, vertical) {
    const pal = (PALETTES[paletteId] || PALETTES.duskViolet).lut;
    const stops = [];
    for (let i = 0; i <= 16; i++) {
      const f = i / 16;
      const lutIdx = Math.round((invert ? 1 - f : f) * 255) * 3;
      stops.push(`rgb(${pal[lutIdx]},${pal[lutIdx + 1]},${pal[lutIdx + 2]}) ${(f * 100).toFixed(1)}%`);
    }
    const dir = vertical ? "to top" : "to right";
    return `linear-gradient(${dir}, ${stops.join(",")})`;
  }

  // =========================================================================
  // 5. Filtering, Sorting & Selection Helpers
  // =========================================================================
  function getVisibleFiles() {
    let list = DATA.files.slice();
    if (state.sidebarScope === "tag" && state.activeTag !== "all") {
      list = list.filter((f) => tagsForFile(f).includes(state.activeTag));
    }
    const q = state.searchQuery.trim().toLowerCase();
    if (q) {
      list = list.filter(
        (f) =>
          f.name.toLowerCase().includes(q) ||
          f.spectra.some((s) => s.name.toLowerCase().includes(q))
      );
    }
    list.sort((a, b) => {
      let cmp = 0;
      if (state.sortKey === "name") {
        cmp = a.name.localeCompare(b.name);
      } else {
        const ka = (a.date || "") + " " + (a.time || "");
        const kb = (b.date || "") + " " + (b.time || "");
        cmp = ka.localeCompare(kb);
      }
      return state.sortAsc ? cmp : -cmp;
    });
    return list;
  }

  function selectFile(file, opts = {}) {
    if (!file) return;
    const prev = state.selectedId;
    state.selectedId = file.id;
    state.selectedIds = new Set([file.id]);
    if (prev !== file.id) {
      state.focusedSpectrumIdx = 0;
      state.rangePreset = "percentile";
      state.customMin = null;
      state.customMax = null;
      state.zoomMode = "fit";
      state.zoomScale = 1.0;
      state.panX = 0;
      state.panY = 0;
      state.inspectorPalette = defaultPaletteForFile(
        file,
        state.scheme === "proposed"
      );
      if (state.scheme === "current") {
        state.stmGlobalPalette =
          file.channelKind === "topography"
            ? state.inspectorPalette
            : state.stmGlobalPalette;
      }
    }
    if (opts.openSingle) {
      state.view = "single";
    }
    renderApp({ scrollToSelected: opts.fromClick && state.scheme === "current" });
  }

  function stepSelection(delta) {
    const visible = getVisibleFiles();
    if (!visible.length) return;
    const idx = visible.findIndex((f) => f.id === state.selectedId);
    const nextIdx = Math.max(0, Math.min(visible.length - 1, (idx < 0 ? 0 : idx) + delta));
    selectFile(visible[nextIdx], { fromClick: state.scheme === "current" });
  }

  // =========================================================================
  // 6. ScaleBar & Plot Renderers
  // =========================================================================
  function niceTicks(minVal, maxVal, targetCount) {
    if (!Number.isFinite(minVal) || !Number.isFinite(maxVal) || maxVal <= minVal) {
      return [];
    }
    const span = maxVal - minVal;
    const rawStep = span / Math.max(1, targetCount);
    const mag = Math.pow(10, Math.floor(Math.log10(rawStep)));
    const norm = rawStep / mag;
    let niceNorm = 1;
    if (norm >= 7.5) niceNorm = 10;
    else if (norm >= 3.5) niceNorm = 5;
    else if (norm >= 1.5) niceNorm = 2;
    const step = niceNorm * mag;
    const first = Math.ceil(minVal / step) * step;
    const ticks = [];
    for (let v = first; v <= maxVal + step * 1e-6; v += step) {
      const val = Math.abs(v) < step * 1e-9 ? 0 : v;
      ticks.push({ value: val, fraction: (val - minVal) / span });
    }
    return ticks;
  }

  function resolveScaleBar(file, pixelWidthOnScreen) {
    if (!(file.rangeX > 0) || !(pixelWidthOnScreen > 40)) return null;
    const metersPerPt = file.rangeX / pixelWidthOnScreen;
    const targetMeters = 82 * metersPerPt;
    const mag = Math.pow(10, Math.floor(Math.log10(targetMeters)));
    const candidates = [1, 2, 5, 10];
    let bestMeters = mag;
    let bestScreen = bestMeters / metersPerPt;
    for (const m of candidates) {
      const val = m * mag;
      const px = val / metersPerPt;
      if (px >= 42 && px <= 130) {
        bestMeters = val;
        bestScreen = px;
        break;
      }
    }
    return {
      widthPx: Math.round(bestScreen),
      label: formatSI(bestMeters, "m", 0),
    };
  }

  function createScaleBarElement(bar) {
    const el = document.createElement("div");
    el.style.cssText =
      "position:absolute;right:14px;bottom:14px;display:flex;flex-direction:column;align-items:center;pointer-events:none;z-index:8;";
    const txt = document.createElement("div");
    txt.textContent = bar.label;
    txt.style.cssText =
      "font-size:13px;font-weight:600;color:#FFFFFF;margin-bottom:3px;" +
      "text-shadow:0 1px 2px rgba(0,0,0,0.9),0 0 4px rgba(0,0,0,0.85);font-variant-numeric:tabular-nums;";
    const lineWrap = document.createElement("div");
    lineWrap.style.cssText = `width:${bar.widthPx}px;height:8px;position:relative;display:flex;align-items:center;`;
    const outer = document.createElement("div");
    outer.style.cssText =
      "position:absolute;left:0;right:0;height:4.5px;background:rgba(0,0,0,0.72);border-radius:2px;";
    const inner = document.createElement("div");
    inner.style.cssText =
      "position:absolute;left:1px;right:1px;height:2.2px;background:#FFFFFF;border-radius:1px;";
    const capL = document.createElement("div");
    capL.style.cssText =
      "position:absolute;left:0;top:0;bottom:0;width:2px;background:#FFFFFF;box-shadow:0 0 2px rgba(0,0,0,0.9);";
    const capR = document.createElement("div");
    capR.style.cssText =
      "position:absolute;right:0;top:0;bottom:0;width:2px;background:#FFFFFF;box-shadow:0 0 2px rgba(0,0,0,0.9);";
    lineWrap.append(outer, inner, capL, capR);
    el.append(txt, lineWrap);
    return el;
  }

  // Draw Vertical Histogram (Current Scheme)
  function drawCurrentHistogram(canvas, file) {
    const rect = canvas.getBoundingClientRect();
    const w = Math.max(220, Math.round(rect.width || 274));
    const h = Math.max(200, Math.round(rect.height || 240));
    const dpr = window.devicePixelRatio || 1;
    canvas.width = w * dpr;
    canvas.height = h * dpr;
    const ctx = canvas.getContext("2d");
    ctx.scale(dpr, dpr);
    ctx.clearRect(0, 0, w, h);

    const isDark = state.theme === "dark";
    const plot = { x: 78, y: 12, w: Math.max(20, w - 90), h: Math.max(20, h - 38) };
    const st = file.stats;
    const range = activeRangeForFile(file, false);
    const fullMin = st.min;
    const fullMax = st.max;
    const span = Math.max(1e-30, fullMax - fullMin);
    const yForVal = (v) => plot.y + plot.h - ((v - fullMin) / span) * plot.h;

    const borderCol = isDark ? "rgba(255,255,255,0.20)" : "rgba(0,0,0,0.24)";
    const gridCol = isDark ? "rgba(255,255,255,0.09)" : "rgba(0,0,0,0.08)";
    const textCol = isDark ? "rgba(255,255,255,0.76)" : "rgba(0,0,0,0.72)";
    const clipCol = isDark ? "rgba(0,0,0,0.36)" : "rgba(0,0,0,0.09)";
    const handleCol = isDark ? "#5CBFFA" : "#2485D6";
    const barFill = isDark ? "rgba(224,184,87,0.30)" : "rgba(214,168,64,0.28)";
    const barStroke = isDark ? "#FCD166" : "#B88A24";

    ctx.strokeStyle = borderCol;
    ctx.lineWidth = 1;
    ctx.strokeRect(plot.x, plot.y, plot.w, plot.h);

    const yTicks = niceTicks(fullMin, fullMax, 4);
    for (const tk of yTicks) {
      const y = plot.y + plot.h - tk.fraction * plot.h;
      ctx.beginPath();
      ctx.moveTo(plot.x, y);
      ctx.lineTo(plot.x + plot.w, y);
      ctx.strokeStyle = gridCol;
      ctx.stroke();

      ctx.fillStyle = textCol;
      ctx.font = "9.5px ui-monospace, Menlo, monospace";
      ctx.textAlign = "right";
      ctx.textBaseline = "middle";
      ctx.fillText(formatCompactCurrentBug(tk.value), plot.x - 24, y);
    }

    // Palette rail on left
    const railX = plot.x - 18;
    const pal = (PALETTES[state.inspectorPalette] || PALETTES.duskViolet).lut;
    const grad = ctx.createLinearGradient(railX, plot.y + plot.h, railX, plot.y);
    for (let i = 0; i <= 16; i++) {
      const f = i / 16;
      const li = Math.round((state.invertPalette ? 1 - f : f) * 255) * 3;
      grad.addColorStop(f, `rgb(${pal[li]},${pal[li + 1]},${pal[li + 2]})`);
    }
    ctx.fillStyle = grad;
    ctx.fillRect(railX, plot.y, 7, plot.h);
    ctx.strokeStyle = borderCol;
    ctx.strokeRect(railX, plot.y, 7, plot.h);

    const yUpper = yForVal(range.vmax);
    const yLower = yForVal(range.vmin);
    ctx.fillStyle = clipCol;
    if (yUpper > plot.y) ctx.fillRect(plot.x, plot.y, plot.w, yUpper - plot.y);
    if (yLower < plot.y + plot.h) {
      ctx.fillRect(plot.x, yLower, plot.w, plot.y + plot.h - yLower);
    }

    // Histogram curve (sqrt count)
    const maxCnt = Math.max(1, ...st.hist);
    ctx.beginPath();
    ctx.moveTo(plot.x, plot.y + plot.h);
    for (let i = 0; i < st.hist.length; i++) {
      const mid = fullMin + ((i + 0.5) / st.hist.length) * span;
      const y = yForVal(mid);
      const frac = Math.sqrt(st.hist[i] / maxCnt);
      ctx.lineTo(plot.x + frac * plot.w, y);
    }
    ctx.lineTo(plot.x, plot.y);
    ctx.fillStyle = barFill;
    ctx.fill();
    ctx.strokeStyle = barStroke;
    ctx.lineWidth = 1.35;
    ctx.stroke();

    // Handles
    for (const [val, isUpper] of [[range.vmax, true], [range.vmin, false]]) {
      const y = yForVal(val);
      ctx.beginPath();
      ctx.moveTo(plot.x - 8, y);
      ctx.lineTo(plot.x + plot.w, y);
      ctx.strokeStyle = handleCol;
      ctx.lineWidth = 1.8;
      ctx.stroke();

      ctx.beginPath();
      ctx.arc(plot.x - 6.5, y, 5, 0, Math.PI * 2);
      ctx.fillStyle = handleCol;
      ctx.fill();

      const lbl = formatCompactCurrentBug(val);
      const bw = Math.min(92, Math.max(50, lbl.length * 7 + 12));
      const bx = plot.x + plot.w - bw - 6;
      const by = Math.min(plot.y + plot.h - 20, Math.max(plot.y + 3, y + (isUpper ? 4 : -21)));
      ctx.fillStyle = isDark ? "rgba(32,34,39,0.88)" : "rgba(249,250,252,0.90)";
      ctx.fillRect(bx, by, bw, 17);
      ctx.strokeStyle = handleCol;
      ctx.lineWidth = 0.8;
      ctx.strokeRect(bx, by, bw, 17);
      ctx.fillStyle = textCol;
      ctx.font = "9.5px ui-monospace, Menlo, monospace";
      ctx.textAlign = "center";
      ctx.textBaseline = "middle";
      ctx.fillText(lbl, bx + bw / 2, by + 8.5);
    }

    ctx.fillStyle = textCol;
    ctx.font = "9.5px ui-monospace, Menlo, monospace";
    ctx.textAlign = "left";
    ctx.textBaseline = "top";
    ctx.fillText("0", plot.x, plot.y + plot.h + 12);
    ctx.textAlign = "right";
    ctx.fillText("peak", plot.x + plot.w, plot.y + plot.h + 12);
  }

  // Draw Horizontal Histogram (Proposed Scheme)
  function drawProposedHistogram(canvas, file) {
    const rect = canvas.getBoundingClientRect();
    const w = Math.max(220, Math.round(rect.width || 276));
    const h = Math.max(110, Math.round(rect.height || 124));
    const dpr = window.devicePixelRatio || 1;
    canvas.width = w * dpr;
    canvas.height = h * dpr;
    const ctx = canvas.getContext("2d");
    ctx.scale(dpr, dpr);
    ctx.clearRect(0, 0, w, h);

    const isDark = state.theme === "dark";
    const plot = { x: 10, y: 12, w: Math.max(20, w - 20), h: Math.max(20, h - 34) };
    const st = file.stats;
    const range = activeRangeForFile(file, false);
    const fullMin = st.min;
    const fullMax = st.max;
    const span = Math.max(1e-30, fullMax - fullMin);
    const xForVal = (v) => plot.x + ((v - fullMin) / span) * plot.w;

    const pal = (PALETTES[state.inspectorPalette] || PALETTES.duskViolet).lut;
    const accent = isDark ? "#0A84FF" : "#007AFF";
    const textCol = isDark ? "#A8ABB1" : "#55585E";
    const gridCol = isDark ? "rgba(255,255,255,0.08)" : "rgba(0,0,0,0.07)";
    const clipCol = isDark ? "rgba(0,0,0,0.45)" : "rgba(0,0,0,0.10)";

    // Draw palette-colored histogram bars along X axis
    const maxCnt = Math.max(1, ...st.hist);
    const denom = state.histLogY ? Math.log10(maxCnt + 1) : maxCnt;
    const barW = plot.w / st.hist.length;

    for (let i = 0; i < st.hist.length; i++) {
      const cnt = st.hist[i];
      if (cnt <= 0) continue;
      const frac = state.histLogY
        ? Math.log10(cnt + 1) / Math.max(1e-9, denom)
        : cnt / maxCnt;
      const bh = Math.max(1.5, frac * (plot.h - 4));
      const bx = plot.x + i * barW;
      const mid = fullMin + ((i + 0.5) / st.hist.length) * span;
      let t = (mid - range.vmin) / Math.max(1e-30, range.vmax - range.vmin);
      t = Math.max(0, Math.min(1, t));
      if (state.invertPalette) t = 1 - t;
      const li = Math.round(t * 255) * 3;
      ctx.fillStyle = `rgb(${pal[li]},${pal[li + 1]},${pal[li + 2]})`;
      ctx.fillRect(bx, plot.y + plot.h - bh, Math.max(1, barW - 0.6), bh);
    }

    // Subtle baseline & grid
    ctx.strokeStyle = gridCol;
    ctx.beginPath();
    ctx.moveTo(plot.x, plot.y + plot.h);
    ctx.lineTo(plot.x + plot.w, plot.y + plot.h);
    ctx.stroke();

    // Clip overlays outside [vmin, vmax]
    const xLo = xForVal(range.vmin);
    const xHi = xForVal(range.vmax);
    ctx.fillStyle = clipCol;
    if (xLo > plot.x) ctx.fillRect(plot.x, plot.y, xLo - plot.x, plot.h);
    if (xHi < plot.x + plot.w) ctx.fillRect(xHi, plot.y, plot.x + plot.w - xHi, plot.h);

    // Palette strip aligned directly below X-axis
    const stripY = plot.y + plot.h + 3;
    const grad = ctx.createLinearGradient(xLo, stripY, xHi, stripY);
    for (let i = 0; i <= 16; i++) {
      const f = i / 16;
      const li = Math.round((state.invertPalette ? 1 - f : f) * 255) * 3;
      grad.addColorStop(f, `rgb(${pal[li]},${pal[li + 1]},${pal[li + 2]})`);
    }
    ctx.fillStyle = grad;
    ctx.fillRect(plot.x, stripY, plot.w, 4);

    // Draggable accent handles
    for (const xPos of [xLo, xHi]) {
      ctx.beginPath();
      ctx.moveTo(xPos, plot.y);
      ctx.lineTo(xPos, plot.y + plot.h + 8);
      ctx.strokeStyle = accent;
      ctx.lineWidth = 2;
      ctx.stroke();

      ctx.beginPath();
      ctx.arc(xPos, plot.y + 5, 4.5, 0, Math.PI * 2);
      ctx.fillStyle = accent;
      ctx.fill();
      ctx.strokeStyle = isDark ? "#18181A" : "#FFFFFF";
      ctx.lineWidth = 1.5;
      ctx.stroke();
    }

    // X ticks with unit
    ctx.fillStyle = textCol;
    ctx.font = "10px ui-monospace, Menlo, monospace";
    ctx.textBaseline = "top";
    ctx.textAlign = "left";
    ctx.fillText(formatSI(fullMin, file.defaultUnit, 1), plot.x, stripY + 7);
    ctx.textAlign = "right";
    ctx.fillText(formatSI(fullMax, file.defaultUnit, 1), plot.x + plot.w, stripY + 7);
  }

  // Draw Spectroscopy Plot (Current & Proposed)
  function drawSpectroscopyPlot(canvas, file, hoverPt) {
    const rect = canvas.getBoundingClientRect();
    const w = Math.max(260, Math.round(rect.width || 500));
    const h = Math.max(120, Math.round(rect.height || 160));
    const dpr = window.devicePixelRatio || 1;
    canvas.width = w * dpr;
    canvas.height = h * dpr;
    const ctx = canvas.getContext("2d");
    ctx.scale(dpr, dpr);
    ctx.clearRect(0, 0, w, h);

    const spectra = file.spectra || [];
    const isDark = state.theme === "dark";
    const isPro = state.scheme === "proposed";

    const axisText = isPro
      ? (isDark ? "#A8ABB1" : "#55585E")
      : (isDark ? "rgba(255,255,255,0.76)" : "rgba(0,0,0,0.72)");
    const borderCol = isPro
      ? (isDark ? "#6C6C70" : "#8E8E93")
      : (isDark ? "rgba(255,255,255,0.24)" : "rgba(0,0,0,0.28)");
    const gridCol = isDark ? "rgba(255,255,255,0.09)" : "rgba(0,0,0,0.08)";
    const zeroCol = isDark ? "rgba(255,255,255,0.24)" : "rgba(0,0,0,0.22)";

    if (!spectra.length) {
      ctx.fillStyle = axisText;
      ctx.font = "12px -apple-system, sans-serif";
      ctx.textAlign = "center";
      ctx.textBaseline = "middle";
      ctx.fillText("当前文件无关联点谱 (.dat)", w / 2, h / 2);
      return null;
    }

    const pad = { t: 12, l: 74, b: 36, r: 14 };
    const plot = {
      x: pad.l,
      y: pad.t,
      w: Math.max(20, w - pad.l - pad.r),
      h: Math.max(20, h - pad.t - pad.b),
    };

    let xMin = Infinity, xMax = -Infinity, yMin = Infinity, yMax = -Infinity;
    for (const sp of spectra) {
      for (const x of sp.xs) { if (x < xMin) xMin = x; if (x > xMax) xMax = x; }
      for (const y of sp.ys) { if (y < yMin) yMin = y; if (y > yMax) yMax = y; }
    }
    const yPad = (yMax - yMin) * 0.06 || 1e-12;
    yMin -= yPad;
    yMax += yPad;
    const xSpan = Math.max(1e-30, xMax - xMin);
    const ySpan = Math.max(1e-30, yMax - yMin);

    const xToPx = (x) => plot.x + ((x - xMin) / xSpan) * plot.w;
    const yToPx = (y) => plot.y + plot.h - ((y - yMin) / ySpan) * plot.h;

    const xTicks = niceTicks(xMin, xMax, 5);
    const yTicks = niceTicks(yMin, yMax, 4);

    for (const tk of xTicks) {
      const px = plot.x + tk.fraction * plot.w;
      ctx.beginPath();
      ctx.moveTo(px, plot.y);
      ctx.lineTo(px, plot.y + plot.h);
      ctx.strokeStyle = tk.value === 0 ? zeroCol : gridCol;
      ctx.lineWidth = tk.value === 0 ? 1.0 : 0.8;
      ctx.stroke();

      ctx.fillStyle = axisText;
      ctx.font = (isPro ? "10px" : "9.5px") + " ui-monospace, Menlo, monospace";
      ctx.textAlign = "center";
      ctx.textBaseline = "top";
      ctx.fillText(formatSI(tk.value, "", 2), px, plot.y + plot.h + 4);
    }

    for (const tk of yTicks) {
      const py = plot.y + plot.h - tk.fraction * plot.h;
      ctx.beginPath();
      ctx.moveTo(plot.x, py);
      ctx.lineTo(plot.x + plot.w, py);
      ctx.strokeStyle = tk.value === 0 ? zeroCol : gridCol;
      ctx.lineWidth = tk.value === 0 ? 1.0 : 0.8;
      ctx.stroke();

      ctx.fillStyle = axisText;
      ctx.font = (isPro ? "10px" : "9.5px") + " ui-monospace, Menlo, monospace";
      ctx.textAlign = "right";
      ctx.textBaseline = "middle";
      ctx.fillText(formatSI(tk.value, "", 1), plot.x - 6, py);
    }

    ctx.strokeStyle = borderCol;
    ctx.lineWidth = 1;
    ctx.strokeRect(plot.x, plot.y, plot.w, plot.h);

    // Axis titles
    const sp0 = spectra[0];
    ctx.fillStyle = axisText;
    ctx.font = "500 10.5px -apple-system, sans-serif";
    ctx.textAlign = "center";
    ctx.textBaseline = "bottom";
    ctx.fillText(sp0.xLabel, plot.x + plot.w / 2, h - 2);

    ctx.save();
    ctx.translate(12, plot.y + plot.h / 2);
    ctx.rotate(-Math.PI / 2);
    ctx.textAlign = "center";
    ctx.textBaseline = "top";
    ctx.fillText(sp0.yLabel, 0, -2);
    ctx.restore();

    // Curves (non-focused first, focused on top)
    const order = [];
    for (let i = 0; i < spectra.length; i++) {
      if (i !== state.focusedSpectrumIdx) order.push(i);
    }
    if (state.focusedSpectrumIdx < spectra.length) order.push(state.focusedSpectrumIdx);

    for (const idx of order) {
      const sp = spectra[idx];
      const st = curveStyle(idx);
      const isFocused = idx === state.focusedSpectrumIdx;
      ctx.save();
      ctx.beginPath();
      for (let j = 0; j < sp.xs.length; j++) {
        const px = xToPx(sp.xs[j]);
        const py = yToPx(sp.ys[j]);
        if (j === 0) ctx.moveTo(px, py);
        else ctx.lineTo(px, py);
      }
      ctx.setLineDash(st.dash);
      ctx.strokeStyle = st.color;
      ctx.lineWidth = isFocused ? 2.6 : 1.75;
      ctx.stroke();
      ctx.restore();
    }

    // Current mode: overlapping kind badge INSIDE plot area (U-12!)
    if (!isPro) {
      const title = sp0.experiment || "Spectroscopy";
      const bw = Math.min(plot.w - 14, title.length * 6.8 + 14);
      const bx = plot.x + 6;
      const by = plot.y + 6;
      ctx.fillStyle = isDark ? "rgba(32,34,39,0.88)" : "rgba(249,250,252,0.90)";
      ctx.fillRect(bx, by, bw, 18);
      ctx.strokeStyle = isDark ? "rgba(255,255,255,0.12)" : "rgba(0,0,0,0.12)";
      ctx.strokeRect(bx, by, bw, 18);
      ctx.fillStyle = axisText;
      ctx.font = "600 10.5px -apple-system, sans-serif";
      ctx.textAlign = "left";
      ctx.textBaseline = "middle";
      ctx.fillText(title, bx + 7, by + 9);
    }

    // Proposed mode: interactive crosshair readout
    if (isPro && hoverPt && hoverPt.x >= plot.x && hoverPt.x <= plot.x + plot.w && hoverPt.y >= plot.y && hoverPt.y <= plot.y + plot.h) {
      const targetX = xMin + ((hoverPt.x - plot.x) / plot.w) * xSpan;
      const activeSp = spectra[state.focusedSpectrumIdx] || sp0;
      let bestJ = 0;
      let bestDist = Infinity;
      for (let j = 0; j < activeSp.xs.length; j++) {
        const d = Math.abs(activeSp.xs[j] - targetX);
        if (d < bestDist) {
          bestDist = d;
          bestJ = j;
        }
      }
      const snapX = activeSp.xs[bestJ];
      const snapY = activeSp.ys[bestJ];
      const sx = xToPx(snapX);
      const sy = yToPx(snapY);

      ctx.save();
      ctx.setLineDash([3, 3]);
      ctx.strokeStyle = isDark ? "rgba(255,255,255,0.45)" : "rgba(0,0,0,0.40)";
      ctx.beginPath();
      ctx.moveTo(sx, plot.y);
      ctx.lineTo(sx, plot.y + plot.h);
      ctx.moveTo(plot.x, sy);
      ctx.lineTo(plot.x + plot.w, sy);
      ctx.stroke();
      ctx.restore();

      ctx.beginPath();
      ctx.arc(sx, sy, 4, 0, Math.PI * 2);
      ctx.fillStyle = curveStyle(state.focusedSpectrumIdx).color;
      ctx.fill();
      ctx.strokeStyle = "#FFFFFF";
      ctx.lineWidth = 1.5;
      ctx.stroke();

      const readout = `(${formatSI(snapX, "", 2)}, ${formatSI(snapY, "", 2)})`;
      const rw = readout.length * 6.4 + 14;
      const rx = Math.min(plot.x + plot.w - rw - 4, Math.max(plot.x + 4, sx + 8));
      const ry = Math.max(plot.y + 4, sy - 24);
      ctx.fillStyle = isDark ? "rgba(28,28,30,0.92)" : "rgba(255,255,255,0.94)";
      ctx.fillRect(rx, ry, rw, 18);
      ctx.strokeStyle = borderCol;
      ctx.strokeRect(rx, ry, rw, 18);
      ctx.fillStyle = isDark ? "#ECECEE" : "#1D1D1F";
      ctx.font = "10px ui-monospace, Menlo, monospace";
      ctx.textAlign = "left";
      ctx.textBaseline = "middle";
      ctx.fillText(readout, rx + 6, ry + 9);
    }

    return plot;
  }

  // =========================================================================
  // 7. Histogram Drag Helper
  // =========================================================================
  function attachHistogramDrag(canvas, file, horizontal) {
    let mode = null;
    function valueFromEvent(ev) {
      const rect = canvas.getBoundingClientRect();
      const st = file.stats;
      const span = Math.max(1e-30, st.max - st.min);
      if (horizontal) {
        const plotX = 10;
        const plotW = Math.max(20, rect.width - 20);
        const f = Math.max(0, Math.min(1, (ev.clientX - rect.left - plotX) / plotW));
        return st.min + f * span;
      } else {
        const plotY = 12;
        const plotH = Math.max(20, rect.height - 38);
        const f = Math.max(0, Math.min(1, 1 - (ev.clientY - rect.top - plotY) / plotH));
        return st.min + f * span;
      }
    }
    canvas.addEventListener("pointerdown", (ev) => {
      canvas.setPointerCapture(ev.pointerId);
      const val = valueFromEvent(ev);
      const cur = activeRangeForFile(file, false);
      const dLo = Math.abs(val - cur.vmin);
      const dHi = Math.abs(val - cur.vmax);
      const span = Math.max(1e-30, file.stats.max - file.stats.min);
      if (dLo < span * 0.10 || dLo <= dHi) {
        mode = dLo < dHi ? "min" : "max";
      } else {
        mode = "max";
      }
      state.rangePreset = "manual";
      state.customMin = cur.vmin;
      state.customMax = cur.vmax;
      updateFromVal(val);
    });
    function updateFromVal(val) {
      const st = file.stats;
      const eps = Math.max(1e-30, (st.max - st.min) * 0.01);
      if (mode === "min") {
        state.customMin = Math.min(val, (state.customMax ?? st.p99) - eps);
      } else if (mode === "max") {
        state.customMax = Math.max(val, (state.customMin ?? st.p1) + eps);
      }
      renderApp({ preserveScroll: true });
    }
    canvas.addEventListener("pointermove", (ev) => {
      if (!mode) return;
      updateFromVal(valueFromEvent(ev));
    });
    canvas.addEventListener("pointerup", () => { mode = null; });
    canvas.addEventListener("pointercancel", () => { mode = null; });
  }

  // =========================================================================
  // 8. DOM Utilities
  // =========================================================================
  function el(tag, attrs = {}, children = []) {
    const node = document.createElement(tag);
    for (const [k, v] of Object.entries(attrs)) {
      if (k === "class") node.className = v;
      else if (k === "text") node.textContent = v;
      else if (k === "style") node.style.cssText = v;
      else if (k.startsWith("on") && typeof v === "function") {
        node.addEventListener(k.slice(2).toLowerCase(), v);
      } else if (v !== null && v !== undefined && v !== false) {
        node.setAttribute(k, v === true ? "" : String(v));
      }
    }
    for (const c of children) {
      if (c === null || c === undefined) continue;
      node.appendChild(typeof c === "string" ? document.createTextNode(c) : c);
    }
    return node;
  }

  function buildMarkerElements(file, onFocusSpectrum, isProposed) {
    return file.spectra.map((sp, idx) => {
      const st = curveStyle(idx);
      const isFocused = idx === state.focusedSpectrumIdx;
      const size = isFocused ? 14 : 11;
      const m = el("button", {
        type: "button",
        class: "img-marker" + (isFocused ? " focused" : ""),
        title: `${sp.name} (${sp.experiment})`,
        style: `left:${(sp.u * 100).toFixed(2)}%;top:${(sp.v * 100).toFixed(2)}%;width:${isProposed ? 16 : size}px;height:${isProposed ? 16 : size}px;background:${st.color};`,
        text: isProposed ? String(idx + 1) : "",
        onClick: (ev) => {
          ev.stopPropagation();
          onFocusSpectrum(idx);
        },
      });
      return m;
    });
  }

  // =========================================================================
  // 9. CURRENT MODE DOM BUILDER
  // =========================================================================
  const ANNOTATIONS_GRID = [
    { id: "U-04", x: "86%", y: "3%", tip: "双套调色板：工具栏仅写 \"STM\"，不作用于 AFM，且与右侧 Palette 概念重叠", cls: "tip-left" },
    { id: "U-05", x: "14%", y: "26%", tip: "侧栏为自制控件 + 内嵌 r8 卡片，削弱系统材质；失焦后选中行仍是实心蓝", cls: "" },
    { id: "U-01", x: "16%", y: "48%", tip: "单击卡片或列表行会强制 scrollTo(center)，多选或快速点选时页面跳动", cls: "" },
    { id: "U-02", x: "45%", y: "32%", tip: "仅当前选中卡随右侧调色板重绘，且选择变更触发全卡失效重算", cls: "" },
    { id: "U-12", x: "53%", y: "25%", tip: "选中勾徽标压住缩略图右上角，遮挡实验数据", cls: "" },
    { id: "U-15", x: "32%", y: "88%", tip: "蓝灰舞台底偏色（#F1F3F4/#1A1B1D），且在空态/网格/抽屉间跳变", cls: "tip-up" },
    { id: "U-03", x: "94%", y: "8%", tip: "Inspector 将采集信息置顶，常用直方图与色阶被压在第3节；标签顶置浪费纵向空间", cls: "tip-left" },
    { id: "U-06", x: "89%", y: "19%", tip: "Feedback 徽标浅色对比度仅 1.9:1；侧栏选中副标题仅 3.4:1，低于 WCAG 标准", cls: "tip-left" },
    { id: "U-07", x: "66%", y: "9%", tip: "深浅色靠三元色对硬编码，不随增强对比度变化，且未接入系统材质体系", cls: "tip-left" },
  ];

  const ANNOTATIONS_SINGLE = [
    { id: "U-04", x: "86%", y: "3%", tip: "工具栏 \"STM\" 色块与右侧 Palette 形成两套调色板概念", cls: "tip-left" },
    { id: "U-05", x: "14%", y: "55%", tip: "非原生 List(selection:)：失焦仍实心蓝，缺乏 28px 小缩略图预览", cls: "" },
    { id: "U-08", x: "46%", y: "34%", tip: "缺少滚轮缩放、双击 Fit/100% 与屏幕可开关色标；侧栏收起后颜色无数值参考", cls: "" },
    { id: "U-15", x: "36%", y: "77%", tip: "绘图类型徽标压在曲线画布左上角（遮挡数据）；浅色 #E69F00 仅 2.2:1", cls: "tip-up" },
    { id: "U-03", x: "94%", y: "88%", tip: "竖向 240px 直方图使用 sqrt 计数和 0…peak 标注，且输入框与统计无物理单位", cls: "tip-left tip-up" },
    { id: "U-06", x: "89%", y: "19%", tip: "Feedback ON / Const. Height 徽标浅色对比度仅 1.9:1（需 ≥ 4.5:1）", cls: "tip-left" },
  ];

  function renderCurrentWindow(mount, opts) {
    const visibleFiles = getVisibleFiles();
    const sel = getSelectedFile();
    const isDark = state.theme === "dark";
    mount.className = "mac-window-frame win-current " + (isDark ? "theme-dark" : "theme-light");

    // 1. Unified Compact Toolbar
    const curIdx = visibleFiles.findIndex((f) => f.id === sel.id);
    const posText = visibleFiles.length ? `${curIdx >= 0 ? curIdx + 1 : 1} / ${visibleFiles.length}` : "0 / 0";
    const toolbar = el("div", { class: "cur-toolbar" }, [
      el("div", { class: "cur-tb-left" }, [
        el("div", { class: "traffic-lights" }, [
          el("span", { class: "tl tl-red" }),
          el("span", { class: "tl tl-yellow" }),
          el("span", { class: "tl tl-green" }),
        ]),
        el("button", { type: "button", class: "cur-tb-btn", title: "Toggle File List", text: "◧" }),
        el("span", { class: "cur-tb-title", text: sel.name }),
      ]),
      el("div", { class: "cur-tb-center" }, [
        el("div", { class: "cur-tb-seg" }, [
          el("button", {
            type: "button",
            class: state.view === "grid" ? "active" : "",
            title: "Grid",
            text: "⊞",
            onClick: () => { state.view = "grid"; renderApp(); },
          }),
          el("button", {
            type: "button",
            class: state.view === "single" ? "active" : "",
            title: "Single",
            text: "▢",
            onClick: () => { state.view = "single"; renderApp(); },
          }),
        ]),
        el("button", { type: "button", class: "cur-tb-btn", text: "‹", onClick: () => stepSelection(-1) }),
        el("button", { type: "button", class: "cur-tb-btn", text: "›", onClick: () => stepSelection(1) }),
        el("button", {
          type: "button",
          class: "cur-tb-btn mono",
          disabled: state.view !== "single",
          text: state.zoomMode === "fit" ? "Fit ▾" : `${Math.round(state.zoomScale * 100)}% ▾`,
        }),
        el("span", { class: "mono", style: "font-size:11.5px;color:var(--cur-text-2);margin-left:4px;", text: posText }),
      ]),
      el("div", { class: "cur-tb-right" }, [
        el("button", { type: "button", class: "cur-tb-btn", text: "⋯", title: "More browser actions" }),
        el("button", {
          type: "button",
          class: "cur-stm-chip-btn",
          title: "STM preview palette",
          onClick: () => {
            const curOrder = ["duskViolet", "blueViolet", "ember", "gray"];
            const next = curOrder[(curOrder.indexOf(state.stmGlobalPalette) + 1) % curOrder.length];
            state.stmGlobalPalette = next;
            if (sel.channelKind === "topography") state.inspectorPalette = next;
            renderApp({ preserveScroll: true });
          },
        }, [
          el("span", { class: "palette-chip-42", style: `background:${paletteCssGradient(state.stmGlobalPalette, false, false)};` }),
          el("span", { text: "STM" }),
        ]),
        el("button", { type: "button", class: "cur-tb-btn", text: "◨", title: "Toggle Inspector" }),
      ]),
    ]);

    // 2. Sidebar (non-full-height, inner rounded card, custom controls)
    const searchInput = el("input", {
      type: "text",
      placeholder: "Search file name",
      value: state.searchQuery,
      onInput: (e) => { state.searchQuery = e.target.value; renderApp({ preserveScroll: true }); },
    });
    const listWrap = el("div", { class: "cur-sb-card-list", id: "curSidebarList" });
    for (const f of visibleFiles) {
      const isSel = state.selectedIds.has(f.id);
      const row = el("button", {
        type: "button",
        class: "cur-file-row" + (isSel ? " selected" : ""),
        "data-file-id": f.id,
        onClick: () => selectFile(f, { fromClick: true }),
        onDblclick: () => selectFile(f, { openSingle: true }),
      }, [
        el("div", {}, [
          el("div", { class: "r1" }, [
            el("span", { text: f.name }),
            f.spectra.length > 0
              ? el("span", { class: "cur-spec-pill num", text: `∿ ${f.spectra.length}` })
              : null,
          ]),
          el("div", {
            class: "r2 num",
            text: `${formatFootprint(f)} · ${f.w}×${f.h} · ${f.channels.length} ch`,
          }),
        ]),
        isSel ? el("span", { style: "font-size:13px;font-weight:700;", text: "✓" }) : null,
      ]);
      listWrap.appendChild(row);
    }

    const sidebar = el("aside", { class: "cur-sidebar" }, [
      el("div", { class: "cur-sb-top-row" }, [
        el("button", { type: "button", class: "cur-open-btn", text: "📁 Open" }),
        el("span", { class: "cur-count-pill num", text: `${visibleFiles.length} / ${DATA.files.length}` }),
        el("span", { class: "cur-warn-btn", title: "示例对比度监测点", text: "⚠ 0" }),
      ]),
      el("div", { class: "cur-sort-row" }, [
        el("button", {
          type: "button",
          class: "cur-filled-menu",
          onClick: () => {
            state.sortKey = state.sortKey === "recorded" ? "name" : "recorded";
            renderApp({ preserveScroll: true });
          },
        }, [
          el("span", { text: state.sortKey === "recorded" ? "Recorded" : "Name" }),
          el("span", { style: "font-size:9px;opacity:0.7;", text: "⌄" }),
        ]),
        el("button", {
          type: "button",
          class: "cur-filled-menu",
          onClick: () => { state.sortAsc = !state.sortAsc; renderApp({ preserveScroll: true }); },
        }, [
          el("span", { text: state.sortAsc ? "Asc" : "Desc" }),
          el("span", { style: "font-size:9px;opacity:0.7;", text: "⌄" }),
        ]),
      ]),
      el("div", { class: "cur-search-box" }, [
        el("span", { style: "font-size:11px;opacity:0.6;", text: "🔍" }),
        searchInput,
      ]),
      el("div", { class: "cur-sb-seg" }, [
        el("button", {
          type: "button",
          class: state.sidebarScope === "all" ? "active" : "",
          text: "All",
          onClick: () => { state.sidebarScope = "all"; renderApp({ preserveScroll: true }); },
        }),
        el("button", {
          type: "button",
          class: state.sidebarScope === "tag" ? "active" : "",
          text: "Tag",
          onClick: () => { state.sidebarScope = "tag"; renderApp({ preserveScroll: true }); },
        }),
      ]),
      listWrap,
      el("div", {
        class: "cur-sb-footer",
        text: `Loaded ${DATA.files.length} SXM files and ${DATA.summary.spectrumCount} spectra.`,
      }),
    ]);

    // 3. Center Stage (Grid or Single)
    const center = el("section", { class: "cur-center" });
    if (state.view === "grid") {
      const grid = el("div", { class: "cur-grid-scroll", id: "curGridScroll" });
      for (const f of visibleFiles) {
        const isSel = state.selectedIds.has(f.id);
        const cvs = el("canvas", { style: "width:100%;height:100%;display:block;" });
        drawFileToCanvas(cvs, f, resolveFileRenderOptions(f), true);

        const cWrap = el("div", {
          class: "cur-card-canvas-wrap checker-bg " + (isDark ? "checker-dark" : "checker-light"),
        }, [cvs, ...buildMarkerElements(f, () => selectFile(f, { openSingle: true }), false)]);

        const well = el("div", { class: "cur-card-well" }, [cWrap]);
        const card = el("div", {
          class: "cur-card" + (isSel ? " selected" : ""),
          "data-file-id": f.id,
          onClick: () => selectFile(f, { fromClick: true }),
          onDblclick: () => selectFile(f, { openSingle: true }),
        }, [
          well,
          isSel ? el("div", { class: "cur-card-check", text: "✓" }) : null,
          el("div", { class: "cur-card-t1" }, [
            el("span", { text: f.name, style: "overflow:hidden;text-overflow:ellipsis;white-space:nowrap;" }),
            f.spectra.length > 0
              ? el("span", {
                  class: "cur-spec-pill num",
                  style: isSel ? "color:var(--cur-accent);background:rgba(0,122,255,0.16);" : "",
                  text: `∿ ${f.spectra.length}`,
                })
              : null,
          ]),
          el("div", { class: "cur-card-t2 num" }, [
            el("span", { text: formatFootprint(f) }),
            el("span", { text: `${f.w}×${f.h}` }),
          ]),
        ]);
        grid.appendChild(card);
      }
      center.appendChild(grid);
    } else {
      const boxSize = sel.spectra.length ? 390 : 540;
      const cvs = el("canvas", { style: "width:100%;height:100%;display:block;" });
      drawFileToCanvas(cvs, sel, resolveFileRenderOptions(sel), false);

      const singleBox = el("div", {
        class: "cur-single-box checker-bg " + (isDark ? "checker-dark" : "checker-light"),
        style: `width:${boxSize}px;height:${boxSize}px;`,
      }, [
        cvs,
        ...buildMarkerElements(sel, (idx) => {
          state.focusedSpectrumIdx = idx;
          renderApp({ preserveScroll: true });
        }, false),
      ]);
      const bar = resolveScaleBar(sel, boxSize);
      if (bar) singleBox.appendChild(createScaleBarElement(bar));

      const singleWrap = el("div", { class: "cur-single-wrap" }, [
        el("div", { class: "cur-single-stage" }, [singleBox]),
      ]);

      // Spectroscopy Drawer
      const plotCanvas = el("canvas", { style: "width:100%;height:100%;display:block;" });
      const legendBox = el("div", { class: "cur-legend-box" });
      sel.spectra.forEach((sp, idx) => {
        const st = curveStyle(idx);
        const leg = el("button", {
          type: "button",
          class: "legend-item" + (idx === state.focusedSpectrumIdx ? " focused" : ""),
          onClick: () => { state.focusedSpectrumIdx = idx; renderApp({ preserveScroll: true }); },
        }, [
          el("span", { style: `width:18px;height:2.5px;background:${st.color};flex-shrink:0;` }),
          el("span", { text: sp.name, style: "overflow:hidden;text-overflow:ellipsis;white-space:nowrap;" }),
        ]);
        legendBox.appendChild(leg);
      });
      if (!sel.spectra.length) {
        legendBox.appendChild(el("div", {
          style: "font-size:11px;color:var(--cur-text-2);padding:6px;",
          text: "无关联谱线",
        }));
      }
      const drawer = el("div", { class: "cur-drawer" }, [
        el("div", { class: "cur-drawer-handle" }, [el("span")]),
        el("div", { class: "cur-drawer-hdr" }, [
          el("span", { text: "▾ Spectroscopy" }),
          el("span", { class: "cur-count-pill num", text: `${sel.spectra.length}/${sel.spectra.length}` }),
        ]),
        el("div", { class: "cur-drawer-body" }, [
          el("div", { class: "cur-plot-box" }, [plotCanvas]),
          legendBox,
        ]),
      ]);
      singleWrap.appendChild(drawer);
      center.appendChild(singleWrap);
      requestAnimationFrame(() => drawSpectroscopyPlot(plotCanvas, sel, null));
    }

    // 4. Inspector (Acquisition -> Scan Display -> Color Scale & Histogram -> Spectroscopy)
    const insp = el("aside", { class: "cur-inspector" });
    // Section 1: Acquisition & File
    const fbBadge = el("span", {
      class: "cur-fb-badge " + (sel.feedbackOn ? "on" : "off"),
      text: sel.feedbackOn ? "Feedback ON" : "Const. Height",
    });
    const sec1 = el("div", {}, [
      el("div", { class: "cur-sec-title", text: "Acquisition & File" }),
      el("div", { style: "font-size:13px;font-weight:600;margin-bottom:6px;", text: sel.name }),
      el("div", { style: "display:flex;gap:6px;align-items:center;margin-bottom:10px;" }, [
        el("span", { class: "cur-count-pill", text: `${sel.defaultChannel} (${sel.defaultUnit})` }),
        fbBadge,
      ]),
      el("div", { class: "cur-metric-grid" }, [
        el("div", { class: "cur-metric-tile" }, [el("div", { class: "k", text: "Sample Bias" }), el("div", { class: "v num", text: formatSI(sel.bias, "V") })]),
        el("div", { class: "cur-metric-tile" }, [el("div", { class: "k", text: "Setpoint" }), el("div", { class: "v num", text: formatSI(sel.setpoint, "A") })]),
        el("div", { class: "cur-metric-tile" }, [el("div", { class: "k", text: "Scan Size" }), el("div", { class: "v num", text: formatFootprint(sel) })]),
        el("div", { class: "cur-metric-tile" }, [el("div", { class: "k", text: "Temperature" }), el("div", { class: "v num", text: sel.tempK ? sel.tempK.toFixed(2) + " K" : "—" })]),
        el("div", { class: "cur-metric-tile" }, [el("div", { class: "k", text: "Scan Speed" }), el("div", { class: "v num", text: formatSI(sel.scanSpeed, "m/s") })]),
        el("div", { class: "cur-metric-tile" }, [el("div", { class: "k", text: "Acq. Time" }), el("div", { class: "v num", text: formatDuration(sel.acqTime) })]),
      ]),
    ]);
    insp.appendChild(sec1);

    // Section 2: Scan Display (label stacked above control)
    const chSelect = el("select", { class: "cur-select" }, sel.channels.map((c) => {
      const op = el("option", { value: c.name, text: c.name });
      if (c.name === sel.defaultChannel) op.selected = true;
      return op;
    }));
    const sec2 = el("div", {}, [
      el("div", { class: "cur-sec-title", text: "Scan Display" }),
      el("div", { class: "cur-labeled-top" }, [
        el("span", { class: "lbl", text: "Channel" }),
        chSelect,
      ]),
      el("div", { class: "cur-labeled-top" }, [
        el("span", { class: "lbl", text: "Direction" }),
        el("div", { class: "cur-sb-seg" }, [
          el("button", { type: "button", class: "active", text: "Fwd" }),
          el("button", { type: "button", text: "Bwd" }),
        ]),
      ]),
      el("div", { class: "cur-labeled-top" }, [
        el("span", { class: "lbl", text: "Processing" }),
        el("select", { class: "cur-select" }, [
          el("option", { text: sel.defaultProcessing }),
          el("option", { text: "Raw" }),
          el("option", { text: "Subtract average" }),
        ]),
      ]),
    ]);
    insp.appendChild(sec2);

    // Section 3: Color Scale & Histogram (Single only; Grid shows collapsed notice card)
    const sec3 = el("div", {}, [
      el("div", { class: "cur-sec-title", text: "Color Scale & Histogram" }),
    ]);
    if (state.view === "single") {
      const palSel = el("select", {
        class: "cur-select",
        onChange: (e) => { state.inspectorPalette = e.target.value; renderApp({ preserveScroll: true }); },
      });
      for (const p of DATA.palettes.filter((x) => !x.proposed)) {
        const op = el("option", { value: p.id, text: p.label });
        if (p.id === state.inspectorPalette) op.selected = true;
        palSel.appendChild(op);
      }
      const range = activeRangeForFile(sel, false);
      const histCanvas = el("canvas", { style: "width:100%;height:100%;display:block;" });
      attachHistogramDrag(histCanvas, sel, false);

      sec3.append(
        el("div", { class: "cur-labeled-top" }, [el("span", { class: "lbl", text: "Palette" }), palSel]),
        el("div", { style: "display:flex;align-items:center;gap:8px;margin-bottom:8px;" }, [
          el("div", {
            style: `flex:1;height:22px;border-radius:4px;border:1px solid var(--cur-border-hair);background:${paletteCssGradient(state.inspectorPalette, state.invertPalette, false)};`,
          }),
          el("label", { style: "display:flex;align-items:center;gap:4px;font-size:11px;cursor:pointer;" }, [
            el("input", {
              type: "checkbox",
              checked: state.invertPalette,
              onChange: (e) => { state.invertPalette = e.target.checked; renderApp({ preserveScroll: true }); },
            }),
            el("span", { text: "Invert" }),
          ]),
        ]),
        el("div", { class: "cur-labeled-top" }, [
          el("span", { class: "lbl", text: "Range" }),
          el("div", { class: "cur-sb-seg" }, [
            ["full", "Full"], ["percentile", "1-99%"], ["sigma", "2.5σ"], ["manual", "Manual"],
          ].map(([k, lbl]) => el("button", {
            type: "button",
            class: state.rangePreset === k ? "active" : "",
            style: "font-size:10.5px;",
            text: lbl,
            onClick: () => {
              if (k !== "manual") { state.rangePreset = k; renderApp({ preserveScroll: true }); }
            },
          }))),
        ]),
        el("div", { class: "cur-minmax-row" }, [
          el("div", { class: "cur-scale-field" }, [el("div", { class: "k", text: "Min" }), el("div", { class: "v", text: formatCompactCurrentBug(range.vmin) })]),
          el("div", { class: "cur-scale-field" }, [el("div", { class: "k", text: "Max" }), el("div", { class: "v", text: formatCompactCurrentBug(range.vmax) })]),
        ]),
        el("div", { class: "cur-hist-card" }, [histCanvas]),
        el("div", { style: "display:flex;justify-content:space-between;margin-top:8px;" }, [
          el("button", {
            type: "button",
            class: "cur-open-btn",
            style: "flex:0 0 auto;padding:0 10px;",
            text: "Auto Scale",
            onClick: () => { state.rangePreset = "percentile"; renderApp({ preserveScroll: true }); },
          }),
          el("button", {
            type: "button",
            class: "cur-open-btn",
            style: "flex:0 0 auto;padding:0 10px;",
            text: "↓ Export PNG…",
          }),
        ])
      );
      requestAnimationFrame(() => drawCurrentHistogram(histCanvas, sel));
    } else {
      sec3.appendChild(
        el("div", {
          style: "padding:10px;border-radius:7px;background:var(--cur-bg-elevated);border:1px solid var(--cur-border-hair);",
        }, [
          el("div", {
            style: "font-size:11.5px;color:var(--cur-text-2);margin-bottom:8px;",
            text: "Switch to Single view to adjust color scale and inspect the channel histogram.",
          }),
          el("button", {
            type: "button",
            class: "cur-open-btn",
            style: "padding:0 10px;",
            text: "Open Single View",
            onClick: () => { state.view = "single"; renderApp(); },
          }),
        ])
      );
    }
    insp.appendChild(sec3);

    const split = el("div", { class: "cur-split" }, [sidebar, center, insp]);
    mount.replaceChildren(toolbar, split);

    // Annotate overlay
    if (state.annotate) {
      const pins = state.view === "grid" ? ANNOTATIONS_GRID : ANNOTATIONS_SINGLE;
      const layer = el("div", { class: "annot-layer" });
      pins.forEach((p, i) => {
        const pin = el("div", {
          class: `annot-pin ${p.cls || ""}` + (state.pinnedAnnot === i ? " pinned" : ""),
          style: `left:${p.x};top:${p.y};`,
          text: String(i + 1),
          onClick: (ev) => {
            ev.stopPropagation();
            state.pinnedAnnot = state.pinnedAnnot === i ? null : i;
            renderApp({ preserveScroll: true });
          },
        }, [
          el("div", { class: "annot-tip" }, [
            el("strong", { text: p.id }),
            document.createTextNode(p.tip),
          ]),
        ]);
        layer.appendChild(pin);
      });
      mount.appendChild(layer);
    }

    if (opts && opts.scrollToSelected) {
      requestAnimationFrame(() => {
        const card = mount.querySelector(`.cur-card[data-file-id="${sel.id}"]`);
        if (card) card.scrollIntoView({ block: "center", behavior: "instant" });
        const row = mount.querySelector(`.cur-file-row[data-file-id="${sel.id}"]`);
        if (row) row.scrollIntoView({ block: "center", behavior: "instant" });
      });
    }
  }

  // =========================================================================
  // 10. PROPOSED MODE DOM BUILDER (Design System Section 4 & 5)
  // =========================================================================
  function renderProposedWindow(mount) {
    const visibleFiles = getVisibleFiles();
    const sel = getSelectedFile();
    const isDark = state.theme === "dark";
    mount.className = "mac-window-frame win-proposed " + (isDark ? "theme-dark" : "theme-light");

    // 1. Full-Height Native Sidebar (Traffic lights + vibrancy + 28px live mini-thumbs)
    const searchInput = el("input", {
      type: "text",
      placeholder: "搜索文件 (⌘F)",
      value: state.searchQuery,
      onInput: (e) => { state.searchQuery = e.target.value; renderApp({ preserveScroll: true }); },
    });

    const listEl = el("div", { class: "pro-sb-list" });
    for (const f of visibleFiles) {
      const isSel = state.selectedIds.has(f.id);
      const thumbCvs = el("canvas", { style: "width:100%;height:100%;display:block;" });
      drawFileToCanvas(thumbCvs, f, resolveFileRenderOptions(f), true);

      const row = el("button", {
        type: "button",
        class: "pro-list-row" + (isSel ? " selected" : ""),
        "data-file-id": f.id,
        onClick: () => selectFile(f, { fromClick: true }),
        onDblclick: () => selectFile(f, { openSingle: true }),
      }, [
        el("div", {
          class: "pro-mini-thumb checker-bg " + (isDark ? "checker-dark" : "checker-light"),
        }, [thumbCvs]),
        el("div", { class: "pro-row-body" }, [
          el("div", { class: "pro-row-t1" }, [
            el("span", { class: "name", text: f.name }),
            f.spectra.length > 0
              ? el("span", { class: "pro-spec-badge num", text: `∿ ${f.spectra.length}` })
              : null,
          ]),
          el("div", {
            class: "pro-row-t2 num",
            text: `${f.defaultChannel === "OC_M1_Freq._Shift" ? "Δf" : f.defaultChannel} · ${formatFootprint(f)} · ${f.w}²`,
          }),
        ]),
      ]);
      listEl.appendChild(row);
    }

    const tagStrip = state.sidebarScope === "tag"
      ? el("div", { class: "pro-tag-strip" }, [
          el("button", {
            type: "button",
            class: "pro-tag-pill" + (state.activeTag === "all" ? " active" : ""),
            text: "全部",
            onClick: () => { state.activeTag = "all"; renderApp({ preserveScroll: true }); },
          }),
          ...TAG_DEFS.map((t) => el("button", {
            type: "button",
            class: "pro-tag-pill" + (state.activeTag === t.id ? " active" : ""),
            onClick: () => { state.activeTag = t.id; renderApp({ preserveScroll: true }); },
          }, [
            el("span", { class: "pro-tag-dot", style: `background:${t.color};` }),
            el("span", { text: t.name }),
          ])),
        ])
      : null;

    const sidebar = el("aside", { class: "pro-sidebar" }, [
      el("div", { class: "pro-sb-top" }, [
        el("div", { class: "traffic-lights" }, [
          el("span", { class: "tl tl-red" }),
          el("span", { class: "tl tl-yellow" }),
          el("span", { class: "tl tl-green" }),
        ]),
        el("button", { type: "button", class: "pro-icon-btn", title: "打开文件夹 (⌘O)", text: "📁 打开…" }),
      ]),
      el("div", { class: "pro-sb-controls" }, [
        el("div", { class: "pro-search-wrap" }, [
          el("div", { class: "pro-search-field" }, [
            el("span", { style: "font-size:11px;opacity:0.65;", text: "🔍" }),
            searchInput,
          ]),
          el("button", {
            type: "button",
            class: "pro-sort-btn",
            title: "点击切换排序方向",
            text: `${state.sortKey === "recorded" ? "记录时间" : "文件名"} ${state.sortAsc ? "↑" : "↓"}`,
            onClick: () => { state.sortAsc = !state.sortAsc; renderApp({ preserveScroll: true }); },
          }),
        ]),
        el("div", { class: "pro-scope-seg" }, [
          el("button", {
            type: "button",
            class: state.sidebarScope === "all" ? "active" : "",
            text: `全部 (${DATA.files.length})`,
            onClick: () => { state.sidebarScope = "all"; renderApp({ preserveScroll: true }); },
          }),
          el("button", {
            type: "button",
            class: state.sidebarScope === "tag" ? "active" : "",
            text: "标签",
            onClick: () => { state.sidebarScope = "tag"; renderApp({ preserveScroll: true }); },
          }),
        ]),
        tagStrip,
      ]),
      listEl,
      el("div", { class: "pro-sb-footer" }, [
        el("span", {}, [
          el("span", { class: "live-dot" }),
          document.createTextNode(`正在监听 · ${visibleFiles.length} 个文件`),
        ]),
        el("span", { class: "mono", text: "⌘R" }),
      ]),
    ]);

    // 2. Unified Toolbar (Main Area Top)
    const activePalObj = PALETTES[state.inspectorPalette] || PALETTES.duskViolet;
    const palMenuPop = state.paletteMenuOpen
      ? el("div", { class: "pro-dropdown-pop" }, [
          el("div", { class: "pop-sec", text: "调色板" }, []),
          ...DATA.palettes.map((p) => el("button", {
            type: "button",
            class: "pro-dropdown-item" + (p.id === state.inspectorPalette ? " active" : ""),
            onClick: (ev) => {
              ev.stopPropagation();
              state.inspectorPalette = p.id;
              state.paletteMenuOpen = false;
              renderApp({ preserveScroll: true });
            },
          }, [
            el("span", { text: p.label }),
            el("span", {
              class: "palette-chip-42",
              style: `background:${paletteCssGradient(p.id, state.invertPalette, false)};`,
            }),
          ])),
          el("div", { style: "height:1px;background:var(--pro-border-subtle);margin:4px 0;" }),
          el("div", { class: "pop-sec", text: "应用于" }),
          el("button", {
            type: "button",
            class: "pro-dropdown-item" + (state.paletteScope === "current" ? " active" : ""),
            text: (state.paletteScope === "current" ? "◉ " : "○ ") + "仅当前图像",
            onClick: (ev) => { ev.stopPropagation(); state.paletteScope = "current"; state.paletteMenuOpen = false; renderApp({ preserveScroll: true }); },
          }),
          el("button", {
            type: "button",
            class: "pro-dropdown-item" + (state.paletteScope === "channel" ? " active" : ""),
            text: (state.paletteScope === "channel" ? "◉ " : "○ ") + "所有同类通道",
            onClick: (ev) => { ev.stopPropagation(); state.paletteScope = "channel"; state.paletteMenuOpen = false; renderApp({ preserveScroll: true }); },
          }),
        ])
      : null;

    const toolbar = el("div", { class: "pro-toolbar" }, [
      el("div", { class: "pro-tb-group" }, [
        el("button", { type: "button", class: "pro-icon-btn", text: "◧", title: "切换侧栏 (⌃⌘S)" }),
        el("div", { class: "pro-title-stack" }, [
          el("span", { class: "t-main", text: state.view === "single" ? sel.name : "examples" }),
          el("span", {
            class: "t-sub num",
            text: `${DATA.summary.fileCount} SXM · ${DATA.summary.spectrumCount} DAT · 正在监听`,
          }),
        ]),
      ]),
      el("div", { class: "pro-tb-group" }, [
        el("div", { class: "pro-mode-seg" }, [
          el("button", {
            type: "button",
            class: state.view === "grid" ? "active" : "",
            text: "网格 (⌘1)",
            onClick: () => { state.view = "grid"; renderApp(); },
          }),
          el("button", {
            type: "button",
            class: state.view === "single" ? "active" : "",
            text: "单图 (⌘2)",
            onClick: () => { state.view = "single"; renderApp(); },
          }),
        ]),
        el("button", { type: "button", class: "pro-icon-btn", text: "‹", title: "上一张 (⌘[)", onClick: () => stepSelection(-1) }),
        el("button", { type: "button", class: "pro-icon-btn", text: "›", title: "下一张 (⌘])", onClick: () => stepSelection(1) }),
      ]),
      el("div", { class: "pro-tb-group" }, [
        el("div", { class: "pro-palette-menu-wrap" }, [
          el("button", {
            type: "button",
            class: "pro-icon-btn bordered",
            onClick: (ev) => {
              ev.stopPropagation();
              state.paletteMenuOpen = !state.paletteMenuOpen;
              renderApp({ preserveScroll: true });
            },
          }, [
            el("span", { class: "palette-chip-42", style: `background:${paletteCssGradient(state.inspectorPalette, state.invertPalette, false)};` }),
            el("span", { text: activePalObj.label }),
            el("span", { style: "font-size:9px;opacity:0.7;", text: "▾" }),
          ]),
          palMenuPop,
        ]),
        state.view === "single"
          ? el("button", {
              type: "button",
              class: "pro-icon-btn bordered mono",
              text: state.zoomMode === "fit" ? "Fit" : `${Math.round(state.zoomScale * 100)}%`,
              title: "切换 Fit / 100%",
              onClick: () => {
                if (state.zoomMode === "fit") { state.zoomMode = "custom"; state.zoomScale = 1.0; }
                else { state.zoomMode = "fit"; state.zoomScale = 1.0; state.panX = 0; state.panY = 0; }
                renderApp({ preserveScroll: true });
              },
            })
          : null,
        el("button", { type: "button", class: "pro-icon-btn", text: "↑ 导出", title: "导出纯 sRGB PNG (⇧⌘E)" }),
        el("button", { type: "button", class: "pro-icon-btn", text: "◨", title: "切换检查器 (⌥⌘I)" }),
      ]),
    ]);

    // 3. Stage (Neutral gray background)
    const stage = el("section", { class: "pro-stage" });
    if (state.view === "grid") {
      const grid = el("div", { class: "pro-grid-scroll", id: "proGridScroll" });
      for (const f of visibleFiles) {
        const isSel = state.selectedIds.has(f.id);
        const cvs = el("canvas", { style: "width:100%;height:100%;display:block;" });
        drawFileToCanvas(cvs, f, resolveFileRenderOptions(f), true);

        const media = el("div", {
          class: "pro-card-media checker-bg " + (isDark ? "checker-dark" : "checker-light"),
        }, [cvs, ...buildMarkerElements(f, () => selectFile(f, { openSingle: true }), true)]);

        const chShort = f.defaultChannel === "OC_M1_Freq._Shift" ? "Δf" : f.defaultChannel;
        const card = el("div", {
          class: "pro-card" + (isSel ? " selected" : ""),
          "data-file-id": f.id,
          onClick: () => selectFile(f, { fromClick: true }),
          onDblclick: () => selectFile(f, { openSingle: true }),
        }, [
          media,
          el("div", { class: "pro-card-meta" }, [
            el("div", { class: "pro-card-title-row" }, [
              el("span", { class: "pro-card-name", text: f.name }),
              f.spectra.length > 0
                ? el("span", { class: "pro-spec-badge num", text: `∿ ${f.spectra.length}` })
                : null,
            ]),
            el("div", { class: "pro-card-sub num" }, [
              el("span", { text: `${chShort} · ${formatFootprint(f)}` }),
              el("span", { text: `${f.w}²` }),
            ]),
            el("div", { class: "pro-card-sub2 num" }, [
              el("span", { text: `${formatSI(f.bias, "V")} · ${formatSI(f.setpoint, "A")}` }),
              el("span", { text: `${(f.date || "").slice(0, 5)} ${(f.time || "").slice(0, 5)}` }),
            ]),
          ]),
        ]);
        grid.appendChild(card);
      }
      stage.appendChild(grid);
    } else {
      const baseSize = sel.spectra.length && state.drawerExpanded ? 360 : 510;
      const effScale = state.zoomMode === "fit" ? 1.0 : state.zoomScale;
      const boxSize = Math.round(baseSize * effScale);

      const cvs = el("canvas", { style: "width:100%;height:100%;display:block;" });
      const rOpts = resolveFileRenderOptions(sel);
      drawFileToCanvas(cvs, sel, rOpts, false);

      const canvasStage = el("div", {
        class: "pro-canvas-stage checker-bg " + (isDark ? "checker-dark" : "checker-light"),
        style: `width:${boxSize}px;height:${boxSize}px;transform:translate(${state.panX}px,${state.panY}px);`,
      }, [
        cvs,
        ...buildMarkerElements(sel, (idx) => {
          state.focusedSpectrumIdx = idx;
          renderApp({ preserveScroll: true });
        }, true),
      ]);
      const bar = resolveScaleBar(sel, boxSize);
      if (bar) canvasStage.appendChild(createScaleBarElement(bar));

      // Double-click Fit / 100%
      canvasStage.addEventListener("dblclick", () => {
        if (state.zoomMode === "fit") { state.zoomMode = "custom"; state.zoomScale = 1.6; }
        else { state.zoomMode = "fit"; state.zoomScale = 1.0; state.panX = 0; state.panY = 0; }
        renderApp({ preserveScroll: true });
      });

      // Mouse wheel zoom centered around cursor
      canvasStage.addEventListener("wheel", (ev) => {
        ev.preventDefault();
        const factor = ev.deltaY < 0 ? 1.12 : 0.89;
        state.zoomMode = "custom";
        state.zoomScale = Math.max(0.5, Math.min(4.0, (state.zoomScale || 1.0) * factor));
        renderApp({ preserveScroll: true });
      }, { passive: false });

      // Live readout on hover (updates readout bar without full DOM rebuild)
      const readoutEl = el("div", {
        class: "pro-readout-bar mono",
        style: state.showReadout ? "" : "display:none;",
        text: "悬停图像显示 (x, y, 物理值) · 已默认关闭",
      });
      canvasStage.addEventListener("mousemove", (ev) => {
        if (!state.showReadout) return;
        const rect = canvasStage.getBoundingClientRect();
        const u = Math.max(0, Math.min(0.9999, (ev.clientX - rect.left) / rect.width));
        const v = Math.max(0, Math.min(0.9999, (ev.clientY - rect.top) / rect.height));
        const gx = Math.floor(u * sel.gw);
        const gy = Math.floor(v * sel.gh);
        const q = getGrid(sel)[gy * sel.gw + gx];
        const xNm = ((u - 0.5) * sel.rangeX * 1e9).toFixed(2);
        const yNm = ((0.5 - v) * sel.rangeY * 1e9).toFixed(2);
        if (q === 0) {
          readoutEl.textContent = `x: ${xNm} nm   y: ${yNm} nm   val: NaN (停扫像素)`;
        } else {
          const val = sel.stats.min + ((q - 1) / 65534) * (sel.stats.max - sel.stats.min);
          readoutEl.textContent = `x: ${xNm} nm   y: ${yNm} nm   ${sel.defaultChannel}: ${formatSI(val, sel.defaultUnit, 2)}`;
        }
      });

      // Toggleable Vertical Colorbar beside canvas
      const range = activeRangeForFile(sel, false);
      const colorbarEl = state.showColorbar
        ? el("div", { class: "pro-colorbar-rail", title: "屏幕辅助色标（不写入 PNG 导出）" }, [
            el("div", {
              class: "pro-cb-grad",
              style: `background:${paletteCssGradient(state.inspectorPalette, state.invertPalette, true)};`,
            }),
            el("div", { class: "pro-cb-labels mono" }, [
              el("span", { text: formatSI(range.vmax, sel.defaultUnit, 1) }),
              el("span", { text: formatSI((range.vmax + range.vmin) / 2, sel.defaultUnit, 1) }),
              el("span", { text: formatSI(range.vmin, sel.defaultUnit, 1) }),
            ]),
          ])
        : null;

      // Floating Zoom Pill
      const zoomPill = el("div", { class: "pro-zoom-pill" }, [
        el("button", {
          type: "button",
          text: "−",
          title: "缩小 (⌘−)",
          onClick: () => {
            state.zoomMode = "custom";
            state.zoomScale = Math.max(0.5, state.zoomScale / 1.25);
            renderApp({ preserveScroll: true });
          },
        }),
        el("button", {
          type: "button",
          class: "mono",
          text: state.zoomMode === "fit" ? "Fit" : `${Math.round(state.zoomScale * 100)}%`,
          onClick: () => {
            state.zoomMode = "fit"; state.zoomScale = 1.0; state.panX = 0; state.panY = 0;
            renderApp({ preserveScroll: true });
          },
        }),
        el("button", {
          type: "button",
          text: "+",
          title: "放大 (⌘=)",
          onClick: () => {
            state.zoomMode = "custom";
            state.zoomScale = Math.min(4.0, state.zoomScale * 1.25);
            renderApp({ preserveScroll: true });
          },
        }),
        el("button", {
          type: "button",
          text: "⤢",
          title: "适配窗口 (⌘9)",
          onClick: () => {
            state.zoomMode = "fit"; state.zoomScale = 1.0; state.panX = 0; state.panY = 0;
            renderApp({ preserveScroll: true });
          },
        }),
      ]);

      const singleMain = el("div", { class: "pro-single-main" }, [
        canvasStage,
        colorbarEl,
        zoomPill,
      ]);

      const singleWrap = el("div", { class: "pro-single-wrap" }, [singleMain, readoutEl]);

      // Proposed Spectroscopy Drawer (Kind badge moved to header, numbered legend, crosshair readout)
      const plotCanvas = el("canvas", { style: "width:100%;height:100%;display:block;" });
      const legendBox = el("div", { class: "pro-legend-box" });
      sel.spectra.forEach((sp, idx) => {
        const st = curveStyle(idx);
        const leg = el("button", {
          type: "button",
          class: "legend-item" + (idx === state.focusedSpectrumIdx ? " focused" : ""),
          onClick: () => { state.focusedSpectrumIdx = idx; renderApp({ preserveScroll: true }); },
        }, [
          el("span", {
            style: `width:15px;height:15px;border-radius:50%;background:${st.color};color:#fff;font-size:9px;font-weight:700;display:inline-flex;align-items:center;justify-content:center;flex-shrink:0;`,
            text: String(idx + 1),
          }),
          el("span", { text: sp.name, style: "overflow:hidden;text-overflow:ellipsis;white-space:nowrap;" }),
        ]);
        legendBox.appendChild(leg);
      });
      if (!sel.spectra.length) {
        legendBox.appendChild(el("div", {
          style: "font-size:11px;color:var(--pro-text-3);padding:6px;",
          text: "无关联谱线",
        }));
      }

      const drawer = el("div", {
        class: "pro-drawer" + (state.drawerExpanded ? "" : " collapsed"),
      }, [
        el("div", { class: "pro-drawer-hdr" }, [
          el("div", { style: "display:flex;align-items:center;gap:8px;" }, [
            el("button", {
              type: "button",
              class: "pro-icon-btn",
              style: "height:22px;padding:0 4px;font-weight:600;",
              text: (state.drawerExpanded ? "▾ " : "▸ ") + "点谱曲线",
              onClick: () => { state.drawerExpanded = !state.drawerExpanded; renderApp({ preserveScroll: true }); },
            }),
            sel.spectra.length
              ? el("span", { class: "pro-kind-pill", text: sel.spectra[0].experiment })
              : null,
          ]),
          el("span", { class: "pro-spec-badge num", text: `${sel.spectra.length} / ${sel.spectra.length}` }),
        ]),
        state.drawerExpanded
          ? el("div", { class: "pro-drawer-body" }, [
              el("div", { class: "pro-plot-box" }, [plotCanvas]),
              legendBox,
            ])
          : null,
      ]);
      singleWrap.appendChild(drawer);
      stage.appendChild(singleWrap);

      if (state.drawerExpanded) {
        requestAnimationFrame(() => {
          drawSpectroscopyPlot(plotCanvas, sel, null);
          plotCanvas.addEventListener("mousemove", (ev) => {
            const rect = plotCanvas.getBoundingClientRect();
            drawSpectroscopyPlot(plotCanvas, sel, {
              x: ev.clientX - rect.left,
              y: ev.clientY - rect.top,
            });
          });
          plotCanvas.addEventListener("mouseleave", () => {
            drawSpectroscopyPlot(plotCanvas, sel, null);
          });
        });
      }
    }

    // 4. Proposed Inspector (3 Tabs: 显示 | 信息 | 谱线, Form.grouped)
    const insp = el("aside", { class: "pro-inspector" }, [
      el("div", { class: "pro-insp-tabs" }, [
        el("div", { class: "pro-scope-seg" }, [
          ["display", "显示"],
          ["info", "信息"],
          ["spectra", "谱线"],
        ].map(([k, lbl]) => el("button", {
          type: "button",
          class: state.inspectorTab === k ? "active" : "",
          text: lbl,
          onClick: () => { state.inspectorTab = k; renderApp({ preserveScroll: true }); },
        }))),
      ]),
    ]);

    const inspScroll = el("div", { class: "pro-insp-scroll" });
    if (state.inspectorTab === "display") {
      const chSel = el("select", { class: "pro-form-select" }, sel.channels.map((c) => {
        const op = el("option", { value: c.name, text: c.name });
        if (c.name === sel.defaultChannel) op.selected = true;
        return op;
      }));
      const palSel = el("select", {
        class: "pro-form-select",
        onChange: (e) => { state.inspectorPalette = e.target.value; renderApp({ preserveScroll: true }); },
      }, DATA.palettes.map((p) => {
        const op = el("option", { value: p.id, text: p.label });
        if (p.id === state.inspectorPalette) op.selected = true;
        return op;
      }));

      const range = activeRangeForFile(sel, false);
      const histCanvas = el("canvas", { style: "width:100%;height:100%;display:block;" });
      attachHistogramDrag(histCanvas, sel, true);

      inspScroll.append(
        el("div", { class: "pro-form-group" }, [
          el("div", { class: "pro-form-row" }, [el("span", { class: "lbl", text: "通道" }), chSel]),
          el("div", { class: "pro-form-row" }, [
            el("span", { class: "lbl", text: "扫描方向" }),
            el("div", { class: "pro-scope-seg", style: "width:118px;" }, [
              el("button", { type: "button", class: "active", text: "Fwd" }),
              el("button", { type: "button", text: "Bwd" }),
            ]),
          ]),
          el("div", { class: "pro-form-row" }, [
            el("span", { class: "lbl", text: "平面处理" }),
            el("select", { class: "pro-form-select" }, [
              el("option", { text: sel.defaultProcessing }),
              el("option", { text: "Raw" }),
              el("option", { text: "Subtract average" }),
            ]),
          ]),
        ]),
        el("div", { class: "pro-form-group" }, [
          el("div", { class: "pro-form-row" }, [el("span", { class: "lbl", text: "调色板" }), palSel]),
          el("div", { class: "pro-form-row" }, [
            el("span", { class: "lbl", text: "反转色阶" }),
            el("input", {
              type: "checkbox",
              checked: state.invertPalette,
              onChange: (e) => { state.invertPalette = e.target.checked; renderApp({ preserveScroll: true }); },
            }),
          ]),
          el("div", { class: "pro-form-row" }, [
            el("span", { class: "lbl", text: "范围预设" }),
            el("div", { style: "display:flex;align-items:center;gap:6px;" }, [
              state.rangePreset === "manual"
                ? el("span", { class: "pro-spec-badge", style: "color:var(--pro-accent);border-color:var(--pro-accent);", text: "Custom" })
                : null,
              el("div", { class: "pro-scope-seg", style: "width:146px;" }, [
                ["full", "Full"], ["percentile", "1–99%"], ["sigma", "2.5σ"],
              ].map(([k, lbl]) => el("button", {
                type: "button",
                class: state.rangePreset === k ? "active" : "",
                style: "font-size:11px;padding:0 4px;",
                text: lbl,
                onClick: () => { state.rangePreset = k; renderApp({ preserveScroll: true }); },
              }))),
            ]),
          ]),
        ]),
        el("div", { class: "pro-hist-box" }, [
          el("div", { style: "display:flex;align-items:center;justify-content:space-between;" }, [
            el("span", { style: "font-size:12px;font-weight:600;", text: `直方图 (${sel.defaultUnit || "a.u."})` }),
            el("label", { style: "display:flex;align-items:center;gap:4px;font-size:11px;color:var(--pro-text-2);cursor:pointer;" }, [
              el("input", {
                type: "checkbox",
                checked: state.histLogY,
                onChange: (e) => { state.histLogY = e.target.checked; renderApp({ preserveScroll: true }); },
              }),
              el("span", { text: "Log Y" }),
            ]),
          ]),
          el("div", { class: "pro-hist-canvas-wrap" }, [histCanvas]),
          el("div", { style: "display:grid;grid-template-columns:1fr 1fr;gap:8px;" }, [
            el("div", { class: "pro-unit-input" }, [
              el("span", { class: "k", text: "Min" }),
              el("span", { class: "v", text: formatSI(range.vmin, sel.defaultUnit, 2) }),
            ]),
            el("div", { class: "pro-unit-input" }, [
              el("span", { class: "k", text: "Max" }),
              el("span", { class: "v", text: formatSI(range.vmax, sel.defaultUnit, 2) }),
            ]),
          ]),
          el("div", { style: "display:flex;justify-content:space-between;font-size:11px;color:var(--pro-text-2);" }, [
            el("span", { class: "mono", text: `μ ${formatSI(sel.stats.mean, sel.defaultUnit, 1)}` }),
            el("span", { class: "mono", text: `σ ${formatSI(sel.stats.std, sel.defaultUnit, 1)}` }),
          ]),
        ]),
        el("div", { class: "pro-form-group" }, [
          el("div", { class: "pro-form-row" }, [
            el("span", { class: "lbl", text: "显示屏幕色标" }),
            el("input", {
              type: "checkbox",
              checked: state.showColorbar,
              onChange: (e) => { state.showColorbar = e.target.checked; renderApp({ preserveScroll: true }); },
            }),
          ]),
          el("div", { class: "pro-form-row" }, [
            el("span", { class: "lbl", text: "悬停读数条" }),
            el("input", {
              type: "checkbox",
              checked: state.showReadout,
              onChange: (e) => { state.showReadout = e.target.checked; renderApp({ preserveScroll: true }); },
            }),
          ]),
        ])
      );
      requestAnimationFrame(() => drawProposedHistogram(histCanvas, sel));
    } else if (state.inspectorTab === "info") {
      const q = state.rawHeaderFilter.trim().toLowerCase();
      const hdrRows = sel.rawHeader.filter(([k, v]) => !q || k.toLowerCase().includes(q) || v.toLowerCase().includes(q)).slice(0, 18);
      inspScroll.append(
        el("div", { style: "display:flex;align-items:center;justify-content:space-between;gap:6px;" }, [
          el("span", { style: "font-size:13px;font-weight:600;", text: sel.name }),
          el("span", {
            class: "pro-status-badge " + (sel.feedbackOn ? "ok" : "warn"),
            text: sel.feedbackOn ? "● Feedback ON" : "◐ Const. Height",
          }),
        ]),
        el("div", { class: "pro-metric-grid" }, [
          el("div", { class: "pro-metric-tile" }, [el("div", { class: "k", text: "偏压 Bias" }), el("div", { class: "v num", text: formatSI(sel.bias, "V") })]),
          el("div", { class: "pro-metric-tile" }, [el("div", { class: "k", text: "设定点 Setpoint" }), el("div", { class: "v num", text: formatSI(sel.setpoint, "A") })]),
          el("div", { class: "pro-metric-tile" }, [el("div", { class: "k", text: "扫描范围" }), el("div", { class: "v num", text: formatFootprint(sel) })]),
          el("div", { class: "pro-metric-tile" }, [el("div", { class: "k", text: "温度" }), el("div", { class: "v num", text: sel.tempK ? sel.tempK.toFixed(2) + " K" : "—" })]),
          el("div", { class: "pro-metric-tile" }, [el("div", { class: "k", text: "扫速" }), el("div", { class: "v num", text: formatSI(sel.scanSpeed, "m/s") })]),
          el("div", { class: "pro-metric-tile" }, [el("div", { class: "k", text: "耗时" }), el("div", { class: "v num", text: formatDuration(sel.acqTime) })]),
        ]),
        el("div", { class: "pro-form-group" }, [
          el("div", { class: "pro-form-row" }, [el("span", { class: "lbl", text: "像素尺寸" }), el("span", { class: "mono", text: `${sel.w} × ${sel.h}` })]),
          el("div", { class: "pro-form-row" }, [el("span", { class: "lbl", text: "扫描角度" }), el("span", { class: "mono", text: `${sel.angle.toFixed(1)}°` })]),
          el("div", { class: "pro-form-row" }, [el("span", { class: "lbl", text: "采集时间" }), el("span", { class: "mono", text: `${sel.date} ${sel.time}` })]),
        ]),
        el("div", { class: "pro-hist-box" }, [
          el("div", { style: "font-size:12px;font-weight:600;", text: "Raw Header 搜索" }),
          el("div", { class: "pro-search-field" }, [
            el("input", {
              type: "text",
              placeholder: "过滤 Header 字段…",
              value: state.rawHeaderFilter,
              onInput: (e) => { state.rawHeaderFilter = e.target.value; renderApp({ preserveScroll: true }); },
            }),
          ]),
          ...hdrRows.map(([k, v]) => el("div", { style: "font-size:10.5px;display:flex;justify-content:space-between;gap:8px;border-bottom:1px solid var(--pro-border-subtle);padding:3px 0;" }, [
            el("span", { style: "color:var(--pro-text-3);", text: k }),
            el("span", { class: "mono", style: "overflow:hidden;text-overflow:ellipsis;white-space:nowrap;max-width:165px;", text: v }),
          ])),
        ])
      );
    } else {
      const cols = sel.spectra[0] ? sel.spectra[0].columns : ["Bias calc (V)", "Current (A)"];
      inspScroll.append(
        el("div", { class: "pro-form-group" }, [
          el("div", { class: "pro-form-row" }, [
            el("span", { class: "lbl", text: "关联点谱数" }),
            el("span", { class: "mono", text: `${sel.spectra.length} 条` }),
          ]),
          el("div", { class: "pro-form-row" }, [
            el("span", { class: "lbl", text: "X 轴列" }),
            el("select", { class: "pro-form-select" }, cols.map((c) => el("option", { text: c }))),
          ]),
          el("div", { class: "pro-form-row" }, [
            el("span", { class: "lbl", text: "Y 轴列" }),
            el("select", { class: "pro-form-select" }, cols.map((c, i) => {
              const op = el("option", { text: c });
              if (c === "Current (A)" || i === 1) op.selected = true;
              return op;
            })),
          ]),
        ]),
        el("div", { class: "pro-hist-box" }, [
          el("div", { style: "font-size:12px;font-weight:600;", text: "测点列表（颜色 + 序号双编码）" }),
          ...(sel.spectra.length
            ? sel.spectra.map((sp, i) => el("div", { style: "display:flex;align-items:center;gap:8px;font-size:11.5px;padding:3px 0;" }, [
                el("span", {
                  style: `width:16px;height:16px;border-radius:50%;background:${curveStyle(i).color};color:#fff;font-size:9.5px;font-weight:700;display:inline-flex;align-items:center;justify-content:center;flex-shrink:0;`,
                  text: String(i + 1),
                }),
                el("span", { text: sp.name, style: "overflow:hidden;text-overflow:ellipsis;white-space:nowrap;" }),
              ]))
            : [el("div", { style: "font-size:11.5px;color:var(--pro-text-3);", text: "该文件无关联 .dat 谱线" })]),
        ])
      );
    }
    insp.appendChild(inspScroll);

    const contentSplit = el("div", { class: "pro-content-split" }, [stage, insp]);
    const mainArea = el("div", { class: "pro-main-area" }, [toolbar, contentSplit]);
    const shell = el("div", { class: "pro-shell" }, [sidebar, mainArea]);
    mount.replaceChildren(shell);
  }

  // =========================================================================
  // 11. BOTTOM TOKEN & LIVE WCAG CONTRAST PANEL
  // =========================================================================
  function renderTokenPanel() {
    const panel = document.getElementById("tokenPanel");
    const isPro = state.scheme === "proposed";
    const isDark = state.theme === "dark";

    let tokens, checks;
    if (isPro) {
      const stage = isDark ? "#161617" : "#E9E9EA";
      const card = isDark ? "#222224" : "#FFFFFF";
      const raised = isDark ? "#1C1C1E" : "#F6F6F7";
      const t1 = isDark ? "#ECECEE" : "#1D1D1F";
      const t2 = isDark ? "#A8ABB1" : "#55585E";
      const t3 = isDark ? "#8A8D93" : "#6E7178";
      const ok = isDark ? "#4CD07D" : "#1E7B34";
      const warn = isDark ? "#FFB340" : "#9A5B00";
      const plotBg = isDark ? "#18181A" : "#FFFFFF";
      const c5 = isDark ? CURVE_COLORS_PROPOSED_DARK[4] : CURVE_COLORS_PROPOSED_LIGHT[4];
      const c6 = isDark ? CURVE_COLORS_PROPOSED_DARK[5] : CURVE_COLORS_PROPOSED_LIGHT[5];

      tokens = [
        ["bg.stage", stage], ["bg.card", card], ["bg.raised", raised],
        ["text.primary", t1], ["text.secondary", t2], ["status.ok", ok], ["status.warn", warn],
      ];
      const okBg = isDark
        ? blendRgbaOver([...parseHexRgb(ok), 0.16], parseHexRgb(raised))
        : parseHexRgb("#F3FAF5");
      const warnBg = isDark
        ? blendRgbaOver([...parseHexRgb(warn), 0.16], parseHexRgb(raised))
        : parseHexRgb("#FCF8F0");
      checks = [
        { label: "次级文字 / 卡片", r: contrastRatio(parseHexRgb(t2), parseHexRgb(card)), min: 4.5 },
        { label: "三级文字 / 卡片", r: contrastRatio(parseHexRgb(t3), parseHexRgb(card)), min: 4.5 },
        { label: "Feedback ON 徽标", r: contrastRatio(parseHexRgb(ok), okBg), min: 4.5 },
        { label: "Const. Height 徽标", r: contrastRatio(parseHexRgb(warn), warnBg), min: 4.5 },
        { label: "曲线 #5 / 画布", r: contrastRatio(parseHexRgb(c5), parseHexRgb(plotBg)), min: 3.0 },
        { label: "曲线 #6 / 画布", r: contrastRatio(parseHexRgb(c6), parseHexRgb(plotBg)), min: 3.0 },
      ];
    } else {
      const stage = isDark ? "#1A1B1D" : "#F1F3F4";
      const card = isDark ? "#28292C" : "#FBFCFC";
      const win = isDark ? "#262628" : "#ECECEC";
      const plotBg = isDark ? "#16181C" : "#FDFDFE";
      const accent = isDark ? "#0A84FF" : "#007AFF";
      const t2 = isDark
        ? blendRgbaOver([255, 255, 255, 0.56], parseHexRgb(card))
        : blendRgbaOver([0, 0, 0, 0.52], parseHexRgb(card));
      const fbOnFg = isDark ? "#30D158" : "#28CD41";
      const fbOnBg = blendRgbaOver([...parseHexRgb(fbOnFg), isDark ? 0.22 : 0.14], parseHexRgb(win));
      const fbOffFg = isDark ? "#FF9F0A" : "#FF9500";
      const fbOffBg = blendRgbaOver([...parseHexRgb(fbOffFg), isDark ? 0.22 : 0.14], parseHexRgb(win));
      const selSub = blendRgbaOver([255, 255, 255, 0.88], parseHexRgb(accent));
      const c5 = isDark ? CURVE_COLORS_CURRENT_DARK[4] : CURVE_COLORS_CURRENT[4];
      const c6 = isDark ? CURVE_COLORS_CURRENT_DARK[5] : CURVE_COLORS_CURRENT[5];

      tokens = [
        ["gridStage", stage], ["cardSurface", card], ["plotCanvas", plotBg],
        ["accent", accent], ["fb.on", fbOnFg], ["fb.off", fbOffFg],
      ];
      checks = [
        { label: "次级文字 / 卡片", r: contrastRatio(t2, parseHexRgb(card)), min: 4.5 },
        { label: "选中行第二行文字", r: contrastRatio(selSub, parseHexRgb(accent)), min: 4.5 },
        { label: "Feedback ON 徽标", r: contrastRatio(parseHexRgb(fbOnFg), fbOnBg), min: 4.5 },
        { label: "Const. Height 徽标", r: contrastRatio(parseHexRgb(fbOffFg), fbOffBg), min: 4.5 },
        { label: "曲线 #5 / 画布", r: contrastRatio(parseHexRgb(c5), parseHexRgb(plotBg)), min: 3.0 },
        { label: "曲线 #6 / 画布", r: contrastRatio(parseHexRgb(c6), parseHexRgb(plotBg)), min: 3.0 },
      ];
    }

    const header = el("div", { class: "token-panel-hdr" }, [
      el("h3", {
        text: `实时设计令牌与 WCAG 2.1 对比度检验 · ${isPro ? "优化方案（中性灰舞台 + 加深曲线 + 无障碍状态色）" : "现状复原（源码实值）"} · ${isDark ? "深色" : "浅色"}`,
      }),
      el("span", {
        style: "font-size:11px;opacity:0.72;",
        text: isPro
          ? "提示：Single 下支持滚轮缩放 / 双击 Fit·100% / 拖动直方图 / 谱图十字线读数"
          : "提示：点击左侧红点或开启上方「标注问题」查看逐项审查说明",
      }),
    ]);

    const swatches = el("div", { class: "swatch-row" }, [
      ...tokens.map(([name, hex]) => el("div", { class: "swatch-chip" }, [
        el("span", { class: "swatch-box", style: `background:${hex};` }),
        el("span", { text: name }),
        el("span", { class: "mono", style: "opacity:0.75;", text: hex }),
      ])),
      ...Array.from({ length: 7 }, (_, i) => {
        const col = curveStyle(i).color;
        return el("div", { class: "swatch-chip" }, [
          el("span", { class: "swatch-box", style: `background:${col};` }),
          el("span", { class: "mono", text: `C${i + 1}` }),
        ]);
      }),
    ]);

    const wcag = el("div", { class: "wcag-grid" }, checks.map((c) => {
      const ok = c.r >= c.min;
      return el("div", { class: "wcag-item" }, [
        el("span", { text: `${c.label} (≥${c.min}:1)` }),
        el("span", { class: "wcag-pill " + (ok ? "pass" : "fail"), text: `${c.r.toFixed(1)}:1 ${ok ? "PASS" : "FAIL"}` }),
      ]);
    }));

    const children = [header, el("div", { class: "token-grid" }, [swatches, wcag])];

    if (state.scheme === "current" && state.annotate) {
      const pins = state.view === "grid" ? ANNOTATIONS_GRID : ANNOTATIONS_SINGLE;
      const strip = el("div", {
        style: "display:flex;flex-wrap:wrap;gap:6px;padding-top:4px;border-top:1px solid rgba(128,128,136,0.22);",
      }, pins.map((p, i) => el("span", {
        style: "font-size:10.5px;padding:2px 7px;border-radius:5px;background:rgba(215,0,21,0.14);border:1px solid rgba(215,0,21,0.38);",
        text: `${i + 1}. [${p.id}] ${p.tip}`,
      })));
      children.push(strip);
    }

    panel.replaceChildren(...children);
  }

  // =========================================================================
  // 12. Top-Level Orchestration & Keyboard Wiring
  // =========================================================================
  function syncControlBar() {
    document.body.className = state.theme === "light" ? "page-light" : "";
    for (const [segId, val] of [
      ["segScheme", state.scheme],
      ["segTheme", state.theme],
      ["segView", state.view],
    ]) {
      const seg = document.getElementById(segId);
      if (!seg) continue;
      for (const btn of seg.querySelectorAll("button")) {
        btn.classList.toggle("active", btn.dataset.val === val);
      }
    }
    const btnAnnot = document.getElementById("btnAnnotate");
    if (btnAnnot) {
      btnAnnot.classList.toggle("active", state.annotate);
      btnAnnot.style.display = state.scheme === "current" ? "inline-flex" : "none";
    }
  }

  function renderApp(opts = {}) {
    syncControlBar();
    const mount = document.getElementById("windowMount");
    if (state.scheme === "current") {
      renderCurrentWindow(mount, opts);
    } else {
      renderProposedWindow(mount);
    }
    renderTokenPanel();
  }

  function bindControls() {
    for (const [segId, key] of [
      ["segScheme", "scheme"],
      ["segTheme", "theme"],
      ["segView", "view"],
    ]) {
      const seg = document.getElementById(segId);
      seg.addEventListener("click", (ev) => {
        const btn = ev.target.closest("button");
        if (!btn) return;
        state[key] = btn.dataset.val;
        if (key === "scheme") {
          const sel = getSelectedFile();
          state.inspectorPalette = defaultPaletteForFile(sel, state.scheme === "proposed");
          if (state.scheme === "current" && params.get("annotate") !== "0") {
            state.annotate = true;
          }
        }
        renderApp();
      });
    }
    document.getElementById("btnAnnotate").addEventListener("click", () => {
      state.annotate = !state.annotate;
      renderApp({ preserveScroll: true });
    });

    document.addEventListener("click", () => {
      if (state.paletteMenuOpen) {
        state.paletteMenuOpen = false;
        renderApp({ preserveScroll: true });
      }
    });

    // Keyboard navigation (2D grid + Single arrow stepping + Enter/Esc)
    document.addEventListener("keydown", (ev) => {
      if (ev.target && (ev.target.tagName === "INPUT" || ev.target.tagName === "SELECT")) {
        return;
      }
      if (ev.key === "ArrowRight") { ev.preventDefault(); stepSelection(1); }
      else if (ev.key === "ArrowLeft") { ev.preventDefault(); stepSelection(-1); }
      else if (ev.key === "ArrowDown") {
        ev.preventDefault();
        stepSelection(state.view === "grid" ? state.gridColumns : 1);
      } else if (ev.key === "ArrowUp") {
        ev.preventDefault();
        stepSelection(state.view === "grid" ? -state.gridColumns : -1);
      } else if (ev.key === "Enter" && state.view === "grid") {
        ev.preventDefault();
        state.view = "single";
        renderApp();
      } else if (ev.key === "Escape" && state.view === "single") {
        ev.preventDefault();
        state.view = "grid";
        renderApp();
      }
    });
  }

  bindControls();
  renderApp();
})();
