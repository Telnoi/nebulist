// Nebulist for Windows — the Processing step: the processed image with Undo / Redo and history, and the
// tool windows (NarrowbandNormalization, Curves, Vector Color Grading, Local Contrast & Texture, Green
// Cast Removal) with live previews. The image work is done by the engine (the Mac app's own code).
"use strict";

// ---------- a zoomable, pannable image ----------
class Viewer {
  constructor(el, { onFull, onClick } = {}) {
    this.el = el; this.img = el.querySelector(".vimg"); this.info = el.querySelector(".imginfo");
    this.ph = el.querySelector(".placeholder");
    this.zoom = null; this.pan = { x: 0, y: 0 }; this.full = null; this.onFull = onFull; this.onClick = onClick;
    this.picking = false;
    el.addEventListener("wheel", (e) => {
      if (!(e.ctrlKey || e.altKey)) { if (this.zoom !== null) { this.pan.x -= e.deltaX; this.pan.y -= e.deltaY; this.layout(); e.preventDefault(); } return; }
      e.preventDefault();
      const r = el.getBoundingClientRect();
      this.setZoom(this.current() * Math.exp(-e.deltaY * 0.0025), e.clientX - r.left, e.clientY - r.top);
    }, { passive: false });
    let drag = null, moved = false;
    el.addEventListener("pointerdown", (e) => {
      moved = false;
      if (this.zoom === null || this.picking) { drag = { x: e.clientX, y: e.clientY, click: true }; return; }
      drag = { x: e.clientX, y: e.clientY, px: this.pan.x, py: this.pan.y }; el.setPointerCapture(e.pointerId); el.classList.add("panning");
    });
    el.addEventListener("pointermove", (e) => {
      if (!drag) return;
      if (Math.abs(e.clientX - drag.x) + Math.abs(e.clientY - drag.y) > 3) moved = true;
      if (drag.click) return;
      this.pan.x = drag.px + e.clientX - drag.x; this.pan.y = drag.py + e.clientY - drag.y; this.layout();
    });
    el.addEventListener("pointerup", (e) => {
      const d = drag; drag = null; el.classList.remove("panning");
      if (d && !moved && this.onClick && this.img.naturalWidth) {
        const r = el.getBoundingClientRect(), s = this.scale();
        const x = (e.clientX - r.left - this.pan.x) / (this.img.naturalWidth * s), y = (e.clientY - r.top - this.pan.y) / (this.img.naturalHeight * s);
        if (x >= 0 && x <= 1 && y >= 0 && y <= 1) this.onClick(x, y);
      }
    });
    el.addEventListener("dblclick", () => { if (!this.picking) this.setZoom(this.zoom === null ? 1 : null); });
    new ResizeObserver(() => this.layout()).observe(el);
  }
  show(blob, size) {
    if (!blob) { this.img.style.display = "none"; if (this.ph) this.ph.style.display = "flex"; this.info.textContent = ""; return; }
    this.full = size;
    const url = URL.createObjectURL(blob);
    this.img.onload = () => { URL.revokeObjectURL(url); if (this.ph) this.ph.style.display = "none"; this.img.style.display = "block"; this.layout(); };
    this.img.src = url;
  }
  fw() { return this.full ? this.full[0] : this.img.naturalWidth; }
  scale() {
    if (!this.img.naturalWidth) return 1;
    if (this.zoom === null) return Math.min(this.el.clientWidth / this.img.naturalWidth, this.el.clientHeight / this.img.naturalHeight);
    return this.zoom * this.fw() / this.img.naturalWidth;
  }
  current() { return this.zoom !== null ? this.zoom : this.scale() * this.img.naturalWidth / this.fw(); }
  layout() {
    const v = this.el, img = this.img;
    if (!img.naturalWidth) return;
    const s = this.scale(), w = img.naturalWidth * s, h = img.naturalHeight * s;
    if (this.zoom === null) { this.pan.x = (v.clientWidth - w) / 2; this.pan.y = (v.clientHeight - h) / 2; }
    else {
      this.pan.x = w <= v.clientWidth ? (v.clientWidth - w) / 2 : Math.min(0, Math.max(v.clientWidth - w, this.pan.x));
      this.pan.y = h <= v.clientHeight ? (v.clientHeight - h) / 2 : Math.min(0, Math.max(v.clientHeight - h, this.pan.y));
    }
    img.style.transform = `translate(${this.pan.x}px, ${this.pan.y}px) scale(${s})`;
    img.style.imageRendering = s > 1.5 ? "pixelated" : "auto";
    v.classList.toggle("pannable", this.zoom !== null && !this.picking);
    v.classList.toggle("picking", this.picking);
    if (this.full) this.info.textContent = `${this.full[0]} × ${this.full[1]}`;
    if (this.label) this.label.textContent = this.zoom === null ? "Fit" : Math.round(this.zoom * 100) + " %";
  }
  setZoom(z, cx, cy) {
    if (!this.img.naturalWidth) return;
    const before = this.scale();
    if (cx === undefined) { cx = this.el.clientWidth / 2; cy = this.el.clientHeight / 2; }
    const ix = (cx - this.pan.x) / before, iy = (cy - this.pan.y) / before;
    const wasFull = this.zoom !== null && this.zoom >= 1;
    this.zoom = z === null ? null : Math.max(0.05, Math.min(8, z));
    const after = this.scale();
    if (this.zoom !== null) { this.pan.x = cx - ix * after; this.pan.y = cy - iy * after; }
    this.layout();
    const isFull = this.zoom !== null && this.zoom >= 1;
    if (this.onFull && isFull !== wasFull) this.onFull(isFull);
  }
}

const post = (path, body) => fetch(path, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body || {}) });
const postJSON = async (path, body) => { const r = await post(path, body); try { return await r.json(); } catch { return {}; } };
const sizeOf = (r) => { const s = (r.headers.get("X-Image-Size") || "").split("x").map(Number); return s.length === 2 ? s : null; };

// ---------- the Processing view ----------
let PS = null;                       // processing state
let procViewer = null, procWhich = "result", procDisplay = "None", procFull = false, procImgKey = "";
const TOOLS = [
  { id: "nbn", title: "NarrowbandNormalization", detail: "Palette, channel balance and adjustments", icon: "≋" },
  { id: "curves", title: "Curves", detail: "Spline curves for RGB, channels, luminance, chroma and saturation", icon: "∿" },
  { id: "vectra", title: "Vector Color Grading", detail: "Hue and saturation per color vector, with vector scope", icon: "◔" },
  { id: "lct", title: "Local Contrast & Texture", detail: "Multiscale local contrast for fine texture and structure", icon: "⊞" },
  { id: "scnr", title: "Green Cast Removal", detail: "SCNR: takes out a green tint, keeps the other colors", icon: "❧" },
  { id: "residue", title: "Star Residue Removal", detail: "Heals the star cores left by star removal, and spots you click", icon: "✚" },
];

function procInit() {
  procViewer = new Viewer($("procViewer"), { onFull: (f) => { procFull = f; procImgKey = ""; procLoadImage(); } });
  procViewer.label = $("pzLabel");
  const d = $("procDisplay");
  for (const v of ["None", "Auto", "Autostretch (linked)", "Autostretch (unlinked)"]) { const o = document.createElement("option"); o.value = v; o.textContent = v; d.appendChild(o); }
  d.value = procDisplay;
  d.onchange = () => { procDisplay = d.value; procImgKey = ""; procLoadImage(); };
  for (const b of $("procWhich").querySelectorAll("button")) b.onclick = () => {
    procWhich = b.dataset.v; for (const x of $("procWhich").querySelectorAll("button")) x.classList.toggle("on", x === b); procImgKey = ""; procLoadImage();
  };
  $("pzFit").onclick = () => procViewer.setZoom(null);
  $("pz11").onclick = () => procViewer.setZoom(1);
  $("pzIn").onclick = () => procViewer.setZoom(procViewer.current() * 1.5);
  $("pzOut").onclick = () => procViewer.setZoom(procViewer.current() / 1.5);
  $("procUndo").onclick = () => procDo("/api/proc/undo");
  $("procRedo").onclick = () => procDo("/api/proc/redo");
  $("procHistoryBtn").onclick = (e) => { e.stopPropagation(); $("procHistory").classList.toggle("hidden"); };
  document.addEventListener("click", () => $("procHistory").classList.add("hidden"));
  $("procLoad").onclick = () => procDo("/api/proc/load-combined");
  $("procOpen").onclick = () => procDo("/api/proc/open");
  $("procSaveFits").onclick = () => procDo("/api/proc/save", { tiff: false });
  $("procSaveTiff").onclick = () => procDo("/api/proc/save", { tiff: true });
  const box = $("procTools");
  for (const t of TOOLS) {
    const d = document.createElement("div"); d.className = "toolbtn"; d.id = "tool-" + t.id;
    d.innerHTML = `<span class="ti">${t.icon}</span><div><div class="tt">${t.title}</div><div class="td">${t.detail}</div></div>`;
    d.onclick = () => openTool(t.id);
    box.appendChild(d);
  }
  // holding Space shows the original
  document.addEventListener("keydown", (e) => {
    if (e.code === "Space" && sel === LAST && !e.repeat && document.activeElement === document.body && $("toolWin").classList.contains("hidden")) {
      e.preventDefault(); procWhich = "original"; procImgKey = ""; procLoadImage();
    }
  });
  document.addEventListener("keyup", (e) => {
    if (e.code === "Space" && sel === LAST && $("toolWin").classList.contains("hidden")) {
      procWhich = $("procWhich").querySelector(".on").dataset.v; procImgKey = ""; procLoadImage();
    }
  });
}

async function procDo(path, body) { await post(path, body); procPoll(); }

function procEnter() { post("/api/proc/auto-load").then(procPoll); }

async function procPoll() {
  const s = await (await fetch("/api/proc/state")).json().catch(() => null);
  if (!s) return;
  PS = s;
  if (sel === LAST) procRender(true);
}

function procRender(active) {
  if (!active || !PS) return;
  $("procUndo").disabled = !PS.canUndo; $("procRedo").disabled = !PS.canRedo;
  $("procUndo").title = PS.steps.length ? `Undo: ${PS.steps[PS.steps.length - 1].summary} (Ctrl+Z)` : "Nothing to undo";
  $("procRedo").title = PS.redo.length ? `Redo: ${PS.redo[PS.redo.length - 1].summary} (Ctrl+Shift+Z)` : "Nothing to redo";
  $("procCount").textContent = PS.redo.length ? `${PS.steps.length}/${PS.steps.length + PS.redo.length}` : `${PS.steps.length}`;
  $("procHistoryBtn").disabled = !!PS.busy || (!PS.steps.length && !PS.redo.length);
  renderHistory();
  $("procSource").textContent = PS.source || "–";
  $("procSize").textContent = PS.width ? `${PS.width} × ${PS.height}` : "–";
  $("procLoad").disabled = !PS.canLoadCombined || !!PS.busy;
  $("procLineSource").textContent = PS.hasImage && !PS.colourImage ? "NarrowbandNormalization: " + PS.lineSource : "";
  $("procStatus").textContent = PS.status || "";
  for (const t of TOOLS) {
    const el = $("tool-" + t.id);
    el.classList.toggle("disabled", !PS.hasImage || !!PS.busy || (t.id === "nbn" && PS.colourImage));
    if (t.id === "nbn") el.querySelector(".td").textContent = PS.colourImage ? "Not for broadband color (no S, H, O lines)" : t.detail;
  }
  for (const id of ["procSaveFits", "procSaveTiff"]) $(id).disabled = !PS.hasImage || !!PS.busy;
  const busy = $("procBusy");
  busy.classList.toggle("hidden", !PS.busy && !PS.pending);
  busy.textContent = PS.busy || (PS.pending ? "Finishing at full resolution…" : "");
  procLoadImage();
}

function renderHistory() {
  const m = $("procHistory");
  let h = '<div class="mh">Applied</div>';
  h += `<div class="mi ${PS.steps.length ? "" : "cur"}" data-to="0">Image as loaded</div>`;
  PS.steps.forEach((s, i) => { h += `<div class="mi ${i === PS.steps.length - 1 ? "cur" : ""}" data-to="${i + 1}">${i + 1}. ${esc(s.summary)}</div>`; });
  if (PS.redo.length) {
    h += '<div class="mh">Undone (redo)</div>';
    [...PS.redo].reverse().forEach((s, i) => { h += `<div class="mi undone" data-redo="${i + 1}">${PS.steps.length + i + 1}. ${esc(s.summary)}</div>`; });
  }
  h += `<div class="mf">History memory: ${(PS.historyBytes / 1048576).toFixed(1)} MB</div>`;
  if (m._html === h) return;
  m._html = h; m.innerHTML = h;
  for (const el of m.querySelectorAll(".mi")) el.onclick = () => {
    m.classList.add("hidden");
    if (el.dataset.to !== undefined) procDo("/api/proc/history", { toCount: +el.dataset.to });
    else procDo("/api/proc/history", { redo: +el.dataset.redo });
  };
}

function procLoadImage() {
  if (!PS) return;
  if (!PS.hasImage) { procViewer.show(null); procImgKey = ""; return; }
  const key = `${procWhich}|${procDisplay}|${procFull}|${PS.revision}`;
  if (key === procImgKey) return;
  procImgKey = key;
  fetch(`/api/proc/preview?which=${procWhich}&display=${encodeURIComponent(procDisplay)}${procFull ? "&full=1" : ""}&rev=${PS.revision}`).then(async (r) => {
    if (key !== procImgKey) return;
    if (!r.ok) return;
    procViewer.show(await r.blob(), sizeOf(r));
  });
}

// ---------- tool windows ----------
let TW = null;          // { tool, params, defaults, options, state, … }
let twViewer = null, twTimer = null, twSeq = 0;

const TT = (label, path, more = {}) => ({ type: "toggle", label, path, ...more });
const TP = (label, path, opt, more = {}) => ({ type: "picker", label, path, opt, ...more });
const TR = (label, path, min, max, digits = 3, more = {}) => ({ type: "slider", label, path, min, max, digits, ...more });
const SEC = (title, items, more = {}) => ({ title, items, ...more });
const tget = (path) => path.split(".").reduce((o, k) => (o == null ? undefined : o[k]), TW.params);
const tset = (path, v) => {
  const keys = path.split("."); let o = TW.params;
  for (let i = 0; i < keys.length - 1; i++) { if (o[keys[i]] == null) o[keys[i]] = isNaN(+keys[i + 1]) ? {} : []; o = o[keys[i]]; }
  o[keys[keys.length - 1]] = v;
  twChanged();
};

const RANGE = [TT("Enable Range Limiting", "rangeEnabled"),
  TR("Range Min", "rangeMin", 0, 1, 3, { when: () => tget("rangeEnabled") }),
  TR("Range Max", "rangeMax", 0, 1, 3, { when: () => tget("rangeEnabled") }),
  TR("Feather", "feather", 0, 1, 3, { when: () => tget("rangeEnabled") })];
const COLOUR_RANGE = [TT("Enable Color Range", "colourRange.enabled"),
  TR("Hue", "colourRange.center", 0, 360, 0, { when: () => tget("colourRange.enabled"), swatch: true }),
  TR("Width", "colourRange.width", 1, 180, 0, { when: () => tget("colourRange.enabled") }),
  TR("Feather", "colourRange.feather", 0, 90, 0, { when: () => tget("colourRange.enabled") })];

const TOOL_UI = {
  scnr: () => [SEC("Green cast", [TR("Amount", "amount", 0, 1, 2), TP("Method", "method", "method"), TT("Preserve lightness", "preserveLightness")])],
  lct: () => [
    SEC("Enhancement", [TR("Texture", "texture", 0, 1, 2), TR("Structure", "structure", 0, 1, 2), TR("Large scale", "largeScale", 0, 1, 2)]),
    SEC("Protection", [TR("Shadow Authority", "shadowAuthority", 0, 100, 0), TT("Isolate Stars", "isolateStars"), ...RANGE]),
  ],
  curves: () => [
    SEC("Curve Domain", [TP("Domain", "_domain", "domain")]),
    SEC("Curve", [{ type: "curve" }]),
    SEC("Luminance Range", RANGE),
    SEC("Color Range", COLOUR_RANGE),
  ],
  nbn: () => [
    SEC("Palette", [TP("Palette", "palette", "palette")]),
    SEC("Custom mix", [0, 1, 2].flatMap((r) => [0, 1, 2].map((c) =>
      TR(`${["Red", "Green", "Blue"][r]} ← ${["SII", "Hα", "OIII"][c]}`, `mix.${r * 3 + c}`, -1.5, 4, 2))).concat(
      [0, 1, 2].map((c) => TR(`${["Red", "Green", "Blue"][c]} offset`, `mixOffset.${c}`, -0.5, 0.5, 3))),
      { when: () => tget("palette") === "Custom mix" }),
    SEC("Lightness", [TP("Lightness", "lightness", "lightness"),
      ...[0, 1, 2].map((k) => TR(["SII", "Hα", "OIII"][k], `lightMix.${k}`, 0, 1.5, 2, { when: () => tget("lightness") === "Line mix" }))]),
    SEC("Blend", [TP("Blend mode", "blendMode", "blendMode"), TR("Blend amount", "blendAmount", 0, 1, 2)]),
    SEC("Colour", [TR("SCNR", "scnr", 0, 1, 2), TR("OIII boost", "oiiiBoost", 0.25, 4, 2), TR("SII boost", "siiBoost", 0.25, 4, 2)]),
    SEC("Tone", [TR("Shadow point", "shadowPoint", 0, 1, 3), TR("Highlight reduction", "highlightReduction", 0.5, 4, 2), TR("Brightness", "brightness", 0.5, 4, 2)]),
    SEC("Bright colours", [TP("Protection", "protection", "protection"), TR("Shoulder knee", "knee", 0.5, 0.98, 2)]),
  ],
  residue: () => {
    const auto = () => !!tget("automatic");
    return [
      SEC("Automatic", [TT("Find residues automatically", "automatic"),
        TR("Threshold", "threshold", 2, 20, 1, { when: auto }), TR("Max size", "maxSize", 1, 40, 0, { when: auto }),
        TR("Roundness", "roundness", 0, 1, 2, { when: auto }), TR("Grow", "grow", 0, 3, 2, { when: auto })]),
      SEC("Healing", [TP("Fill", "fill", "fill"), TT("Thorough", "thorough", { when: () => tget("fill") !== "Smooth" }), TR("Noise", "noise", 0, 1.5, 2, { when: () => tget("fill") === "Smooth" }),
        TR("Feather", "feather", 0, 10, 1)]),
      SEC("Heal by hand", [TR("Brush", "brush", 2, 60, 0), { type: "spots" }]),
      SEC("Limits", [TT("Enable Range Limiting", "rangeEnabled", { when: auto }),
        TR("Range Min", "rangeMin", 0, 1, 3, { when: () => auto() && tget("rangeEnabled") }),
        TR("Range Max", "rangeMax", 0, 1, 3, { when: () => auto() && tget("rangeEnabled") }),
        TR("Feather", "rangeFeather", 0, 1, 3, { when: () => auto() && tget("rangeEnabled") })]),
    ];
  },
  vectra: () => [
    SEC("", [{ type: "vtoggles" }]),
    SEC("Dark & bright areas", [TR("Recovery", "recovery", -100, 100, 0)]),
    SEC("Vectors", [{ type: "vectors" }]),
    SEC("Protection (Neutrality Lock)", [TR("Shadow Authority", "shadowAuthority", 0, 100, 0),
      TR("Shadows", "protectShadows", 0, 100, 0), TR("Highlights", "protectHighlights", 0, 100, 0)]),
    SEC("Luminance Range", RANGE),
    SEC("Color Range", COLOUR_RANGE),
  ],
};
const VNAMES = ["Red", "Yellow", "Green", "Cyan", "Blue", "Magenta"];
const VCOL = ["#ef5a5a", "#e8d24a", "#5fc46a", "#4ad3e0", "#4a8cf0", "#d65ad6"];

function twInit() {
  twViewer = new Viewer($("twViewer"), { onClick: (x, y) => {
    if (!TW || !TW.picking) return;
    if (TW.tool === "vectra") vectraPick(x, y);
    else if (TW.tool === "residue") {
      // each click heals a spot of the brush size; healing stays on for the next click
      TW.params.spots = (TW.params.spots || []).concat([{ x, y, r: TW.params.brush || 8 }]);
      twChanged();
    }
  } });
  $("twClose").onclick = closeTool;
  $("twApply").onclick = applyTool;
  $("twUndo").onclick = async () => { twSetState(await postJSON("/api/tool/undo", { tool: TW.tool })); twAfterHistory(); };
  $("twRedo").onclick = async () => { twSetState(await postJSON("/api/tool/redo", { tool: TW.tool })); twAfterHistory(); };
  $("twReset").onclick = resetTool;
  $("twOriginal").onchange = twPreview;
  $("twKeys").innerHTML = [["Return", "Apply"], ["Ctrl+Z", "Undo"], ["Ctrl+Shift+Z", "Redo"], ["Hold Space", "Show original"],
    ["M", "Show mask"], ["Ctrl + scroll", "Zoom"], ["Esc", "Close"]].map(([k, t]) => `<span><span class="k">${k}</span>${t}</span>`).join("");
}

async function openTool(id) {
  const s = await postJSON("/api/tool/open", { tool: id });
  TW = { tool: id, params: s.params, defaults: s.defaults, options: s.options, state: s, mask: false, picking: false,
         domain: "RGB/K", autoLink: localStorage.getItem("vectraAutoLink") !== "false", autoMask: localStorage.getItem("vectraAutoMask") === "true",
         keptLinks: null, primary: true, note: "", sel: -1 };
  if (id === "curves") TW.params.curves = curvesToMap(TW.params.curves);
  $("twTitle").textContent = s.title;
  $("twSub").textContent = TOOLS.find((t) => t.id === id).detail;
  $("toolWin").classList.remove("hidden");
  twViewer.zoom = null;
  twBuildBar(); twBuild(); twSetState(s); twPreview();
}

function closeTool() {
  if (!TW) return;
  post("/api/tool/close", { tool: TW.tool }).then(procPoll);
  TW = null;
  $("toolWin").classList.add("hidden");
}

async function applyTool() {
  if (!TW) return;
  const r = await postJSON("/api/tool/apply", { tool: TW.tool, params: twParams() });
  if (r.state) twSetState(r.state);
  // after Apply every setting starts fresh (the applied step is in the image now)
  TW.params = clone(TW.defaults);
  if (TW.tool === "curves") TW.params.curves = curvesToMap(TW.params.curves);
  TW.keptLinks = null; TW.note = ""; TW.mask = false;
  twBuild(); twPreview(); procPoll();
}

function resetTool() {
  // every setting back to its start, the switches off, the masks off (the selection is not used here)
  TW.params = clone(TW.defaults);
  if (TW.tool === "curves") TW.params.curves = curvesToMap(TW.params.curves);
  TW.keptLinks = null; TW.note = ""; TW.mask = false; TW.picking = false;
  if (TW.tool === "vectra") { TW.autoLink = false; TW.autoMask = false; localStorage.setItem("vectraAutoLink", "false"); localStorage.setItem("vectraAutoMask", "false"); }
  twBuildBar(); twBuild(); twPreview();
}

function twAfterHistory() { procPoll(); twPreview(); }

function twSetState(s) {
  if (!s || !TW) return;
  TW.state = s;
  $("twUndo").disabled = !s.canUndo; $("twRedo").disabled = !s.canRedo;
  $("twUndo").title = s.applied.length ? "Undo: " + s.applied[s.applied.length - 1] : "Nothing applied in this window yet";
  $("twRedo").title = s.redoable.length ? "Redo: " + s.redoable[s.redoable.length - 1] : "Nothing to redo";
}

function twParams() {
  const p = clone(TW.params);
  delete p._domain;
  if (TW.tool === "curves") p.curves = curvesFromMap(p.curves);
  return p;
}

function twChanged() { updateControls(); clearTimeout(twTimer); twTimer = setTimeout(twPreview, 120); }

async function twPreview() {
  if (!TW) return;
  const seq = ++twSeq;
  $("twBusy").classList.remove("hidden");
  const orig = $("twOriginal").checked;
  const path = orig ? "/api/tool/before" : TW.mask ? "/api/tool/mask" : "/api/tool/preview";
  $("twLabel").textContent = orig ? "Original" : TW.mask ? (TW.tool === "residue" ? "Mask (white = healed)" : "Mask (white = applied)") : "Preview";
  const r = await post(path, { tool: TW.tool, params: twParams() });
  if (seq !== twSeq) return;
  $("twBusy").classList.add("hidden");
  if (!r.ok) { twViewer.show(null); return; }
  if (TW.tool === "residue" && !orig && !TW.mask) {
    const f = r.headers.get("X-Found");
    if (f !== null) note(TW.params.automatic ? (f === "1" ? "1 residue found in the preview." : `${f} residues found in the preview.`) : "");
  }
  twViewer.show(await r.blob(), null);
}

function twBuildBar() {
  const bar = $("twBar"); bar.innerHTML = "";
  const hasMask = ["curves", "vectra", "lct", "residue"].includes(TW.tool);
  if (TW.tool === "residue") {
    const b = document.createElement("button"); b.className = "btn small"; b.id = "twPick"; b.textContent = "✚ Heal spots by clicking";
    b.title = "While on, every click in the preview heals a spot of the brush size. Click again to stop, or press Esc.";
    b.onclick = () => {
      TW.picking = !TW.picking; twViewer.picking = TW.picking; b.classList.toggle("primary", TW.picking);
      b.textContent = TW.picking ? "✚ Click spots in the image…" : "✚ Heal spots by clicking"; twViewer.layout();
    };
    bar.appendChild(b);
  }
  if (TW.tool === "vectra") {
    const b = document.createElement("button"); b.className = "btn small"; b.id = "twPick"; b.textContent = "✎ Pick color";
    b.title = "Click a spot in the preview: the vector that controls its color is shown (and linked / masked when those switches are on)";
    b.onclick = () => { TW.picking = !TW.picking; twViewer.picking = TW.picking; b.classList.toggle("primary", TW.picking); twViewer.layout(); };
    bar.appendChild(b);
  }
  if (hasMask) {
    const l = document.createElement("label"); l.className = "chk";
    l.innerHTML = `<input type="checkbox" id="twMask"> ${TW.tool === "lct" ? "Show protection mask (M)" : "Show mask (M)"}`;
    bar.appendChild(l);
    l.querySelector("input").checked = TW.mask;
    l.querySelector("input").onchange = (e) => { TW.mask = e.target.checked; twPreview(); };
  }
  const n = document.createElement("div"); n.className = "footnote"; n.id = "twNote"; n.style.flexBasis = "100%"; bar.appendChild(n);
}

function twBuild() {
  const side = $("twSide"); side.innerHTML = "";
  if (TW.tool === "curves") TW.params._domain = TW.domain;
  for (const sec of TOOL_UI[TW.tool]()) {
    const g = document.createElement("div"); g.className = "group"; g._when = sec.when;
    if (sec.title) g.innerHTML = `<div class="group-title">${esc(sec.title)}</div>`;
    const box = document.createElement("div"); box.className = "group-box";
    for (const it of sec.items) box.appendChild(twControl(it));
    g.appendChild(box); side.appendChild(g);
  }
  updateControls();
}

function twControl(it) {
  const d = document.createElement("div"); d.className = "item kind-" + it.type; d._it = it;
  const name = `<span class="name">${esc(it.label || "")}</span>`;
  if (it.type === "toggle") {
    d.innerHTML = `${name}<label class="toggle"><input type="checkbox"><span></span></label>`;
    const cb = d.querySelector("input"); cb.onchange = () => tset(it.path, cb.checked);
    d._upd = () => { cb.checked = !!tget(it.path); };
  } else if (it.type === "picker") {
    d.innerHTML = name; const s = document.createElement("select"); d.appendChild(s);
    for (const c of TW.options[it.opt] || []) { const o = document.createElement("option"); o.value = c; o.textContent = c; s.appendChild(o); }
    s.onchange = () => {
      if (it.path === "_domain") { TW.domain = s.value; TW.params._domain = s.value; TW.sel = -1; updateControls(); return; }
      tset(it.path, s.value);
    };
    d._upd = () => { s.value = tget(it.path); };
  } else if (it.type === "slider") {
    d.innerHTML = `${name}<input type="number" class="num" style="width:76px"><span class="sw"></span><input type="range">`;
    const r = d.querySelector('input[type=range]'), num = d.querySelector(".num"), sw = d.querySelector(".sw");
    r.min = it.min; r.max = it.max; r.step = it.digits === 0 ? 1 : Math.pow(10, -it.digits);
    num.step = r.step;
    const set = (v) => { v = Math.max(it.min, Math.min(it.max, +v)); tset(it.path, it.digits === 0 ? Math.round(v) : +v.toFixed(it.digits)); };
    r.oninput = () => set(r.value);
    num.onchange = () => set(num.value);
    d._upd = () => {
      const v = tget(it.path) ?? 0;
      if (document.activeElement !== r) r.value = v;
      if (document.activeElement !== num) num.value = (+v).toFixed(it.digits);
      if (it.swatch) sw.innerHTML = `<span class="swatch" style="display:inline-block;background:hsl(${(360 - v + 30) % 360},55%,55%)"></span>`;
    };
  } else if (it.type === "curve") {
    d.innerHTML = ""; d.style.flexDirection = "column"; d.style.alignItems = "stretch";
    const c = document.createElement("canvas"); c.className = "curve"; d.appendChild(c);
    const hint = document.createElement("div"); hint.className = "footnote";
    hint.textContent = "Drag the curve to add or move points. Right-click a middle point to remove it.";
    d.appendChild(hint);
    const row = document.createElement("div"); row.style.display = "flex"; row.style.gap = "8px"; row.style.marginTop = "6px";
    row.innerHTML = '<button class="btn small">Reset curve</button><button class="btn small">Reset all curves</button>';
    row.children[0].onclick = () => { delete TW.params.curves[TW.domain]; TW.sel = -1; twChanged(); };
    row.children[1].onclick = () => { TW.params.curves = {}; TW.sel = -1; twChanged(); };
    d.appendChild(row);
    curveEditor(c);
    d._upd = () => drawCurve(c);
  } else if (it.type === "vtoggles") {
    d.style.flexDirection = "column"; d.style.alignItems = "stretch"; d.style.gap = "6px";
    d.innerHTML = `<div class="item kind-toggle" style="border:0;padding:0"><span class="name">Link neighboring colors</span><label class="toggle"><input type="checkbox" id="vLink"><span></span></label></div>
      <div class="item kind-toggle" style="border:0;padding:0"><span class="name">Automatic masking</span><label class="toggle"><input type="checkbox" id="vMask"><span></span></label></div>
      <div class="item kind-toggle" style="border:0;padding:0"><span class="name">Enable Color Range</span><label class="toggle"><input type="checkbox" id="vRange"><span></span></label></div>`;
    const L = d.querySelector("#vLink"), M = d.querySelector("#vMask"), C = d.querySelector("#vRange");
    L.onchange = () => setAutoLink(L.checked);
    M.onchange = () => { TW.autoMask = M.checked; localStorage.setItem("vectraAutoMask", M.checked); if (!M.checked) tset("rangeEnabled", false); else note("Automatic masking: pick a spot in the preview (Pick color)."); };
    C.onchange = () => { tset("colourRange.enabled", C.checked); if (C.checked && TW.rangeHue != null) tset("colourRange.center", Math.round(TW.rangeHue)); };
    d._upd = () => { L.checked = TW.autoLink; M.checked = TW.autoMask; C.checked = !!tget("colourRange.enabled"); };
  } else if (it.type === "spots") {
    d.style.gap = "8px";
    d.innerHTML = '<span class="name"></span><button class="btn small">Remove last</button><button class="btn small">Clear</button>';
    const [lbl, last, clear] = [d.children[0], d.children[1], d.children[2]];
    last.onclick = () => { TW.params.spots = (TW.params.spots || []).slice(0, -1); twChanged(); };
    clear.onclick = () => { TW.params.spots = []; twChanged(); };
    d._upd = () => {
      const n = (TW.params.spots || []).length;
      lbl.textContent = `Spots by hand: ${n}`; last.disabled = !n; clear.disabled = !n;
    };
  } else if (it.type === "vectors") {
    d.style.flexDirection = "column"; d.style.alignItems = "stretch"; d.style.padding = "0";
    vectorPanel(d);
  }
  return d;
}

function updateControls() {
  if (!TW) return;
  for (const g of $("twSide").querySelectorAll(".group")) g.classList.toggle("hidden", g._when ? !g._when() : false);
  for (const d of $("twSide").querySelectorAll(".item")) {
    d._upd && d._upd();
    if (d._it && d._it.when) d.classList.toggle("disabled", !d._it.when());
  }
  const n = $("twNote"); if (n) n.textContent = TW.note || "";
}

function note(t) { TW.note = t; const n = $("twNote"); if (n) n.textContent = t; }

// ---------- Vector Color Grading ----------
function linked() { return TW.params.linked || [false, false, false, false, false, false]; }
function setLinked(l) { TW.params.linked = l; if (TW.autoLink && l.some((x) => x)) TW.keptLinks = { linked: [...l], limitEnabled: TW.params.limitEnabled, limitStart: TW.params.limitStart, limitLength: TW.params.limitLength }; }
function groupLead() { const l = linked(); for (let k = 0; k < 6; k++) if (l[k]) return k; return null; }
function copyValues(a, b) { for (const f of ["hue", "saturation", "brightness", "contrast"]) TW.params[f][b] = TW.params[f][a]; }

function setAutoLink(on) {
  TW.autoLink = on; localStorage.setItem("vectraAutoLink", on);
  const l = linked();
  if (on) {
    if (!l.some((x) => x) && TW.keptLinks && TW.keptLinks.linked.some((x) => x)) {
      TW.params.linked = [...TW.keptLinks.linked];
      TW.params.limitEnabled = TW.keptLinks.limitEnabled; TW.params.limitStart = TW.keptLinks.limitStart; TW.params.limitLength = TW.keptLinks.limitLength;
      const lead = groupLead(); if (lead !== null) for (let j = 0; j < 6; j++) if (TW.params.linked[j]) copyValues(lead, j);
      note(`Linked ${VNAMES.filter((_, j) => TW.params.linked[j]).join(" + ")} again.`);
    } else if (!l.some((x) => x) && TW.pickedAt) {
      vectraPick(TW.pickedAt[0], TW.pickedAt[1], true);
      return;
    }
  } else if (l.some((x) => x)) {
    TW.keptLinks = { linked: [...l], limitEnabled: TW.params.limitEnabled, limitStart: TW.params.limitStart, limitLength: TW.params.limitLength };
    TW.params.linked = [false, false, false, false, false, false];
    TW.params.limitEnabled = false;
    note("Vectors unlinked; switch Link neighboring colors on to link them again.");
  }
  twBuild(); twChanged();
}

async function vectraPick(x, y, linkOnly) {
  TW.picking = false; twViewer.picking = false; const b = $("twPick"); if (b) b.classList.remove("primary"); twViewer.layout();
  const r = await postJSON("/api/tool/pick", { x, y, params: twParams(), autoLink: TW.autoLink, autoMask: TW.autoMask && !linkOnly });
  if (!r.params) { note("The image is still loading; try again in a moment."); return; }
  TW.params = r.params; TW.pickedAt = [x, y]; TW.rangeHue = r.rangeHue; TW.primary = r.vector % 2 === 0; TW.picked = r.vector;
  if (TW.autoLink && linked().some((v) => v)) setLinked(linked());
  note(r.note);
  twBuild(); twChanged();
}

function vectorPanel(d) {
  const tabs = document.createElement("div"); tabs.className = "seg"; tabs.style.margin = "10px 14px";
  tabs.innerHTML = `<button class="${TW.primary ? "on" : ""}">Primary vectors</button><button class="${TW.primary ? "" : "on"}">Secondary vectors</button>`;
  tabs.children[0].onclick = () => { TW.primary = true; twBuild(); };
  tabs.children[1].onclick = () => { TW.primary = false; twBuild(); };
  d.appendChild(tabs);
  const l = linked();
  const ks = TW.primary ? [0, 2, 4] : [1, 3, 5];
  for (const k of ks) {
    const h = document.createElement("div"); h.className = "vec-head";
    h.innerHTML = `<span class="dot" style="background:${VCOL[k]}"></span>Vector ${VNAMES[k]} (${k * 60}°)${TW.picked === k ? " ●" : ""}<button class="link ${l[k] ? "on" : ""}" title="${l[k] ? "Linked: moves together with the other linked vectors. Click to unlink." : "Link this vector to the others, so they act as one color band"}">⛓</button>`;
    h.querySelector(".link").onclick = () => {
      const ll = [...linked()];
      if (ll[k]) ll[k] = false; else { const lead = groupLead(); ll[k] = true; if (lead !== null) copyValues(lead, k); }
      setLinked(ll); twBuild(); twChanged();
    };
    d.appendChild(h);
    if (l[k] && groupLead() !== k) {
      const n = document.createElement("div"); n.className = "footnote"; n.style.padding = "0 14px 8px";
      n.textContent = `Linked: set with the ${VNAMES[groupLead()]} vector's sliders.`; d.appendChild(n); continue;
    }
    const rows = [["Hue Shift", "hue", -60, 60], ["Spread", "spread", 0, 100], ["Saturation", "saturation", -100, 500], ["Brightness", "brightness", -100, 100], ["Contrast", "contrast", -100, 100]];
    for (const [label, f, mn, mx] of rows) {
      if (l[k] && f === "spread") {
        d.appendChild(twControl(TR("Spread (band)", "groupSpread", 0, 100, 0)));
        d.appendChild(twControl(TR("Feather", "groupFeather", 0, 5, 1)));
        continue;
      }
      const c = twControl(TR(label, `${f}.${k}`, mn, mx, 0));
      if (l[k] && f !== "spread") {          // a linked vector's value sets every linked vector
        const r = c.querySelector('input[type=range]'), num = c.querySelector(".num");
        const all = (v) => { const ll = linked(); for (let j = 0; j < 6; j++) if (ll[j]) TW.params[f][j] = Math.round(+v); twChanged(); };
        r.oninput = () => all(r.value); num.onchange = () => all(num.value);
      }
      d.appendChild(c);
    }
    if (l[k]) {
      d.appendChild(twControl(TT("Limit to similar colors", "limitEnabled")));
      d.appendChild(twControl(TR("From", "limitStart", 0, 360, 0, { when: () => tget("limitEnabled") })));
      d.appendChild(twControl(TR("Length", "limitLength", 0, 360, 0, { when: () => tget("limitEnabled") })));
      d.appendChild(twControl(TT("Match saturation", "matchChroma")));
      d.appendChild(twControl(TR("Tolerance", "chromaTolerance", 1, 40, 1, { when: () => tget("matchChroma") })));
    }
  }
}

// ---------- Curves ----------
function curvesToMap(c) {
  if (!c) return {};
  if (Array.isArray(c)) { const m = {}; for (let i = 0; i + 1 < c.length; i += 2) m[c[i]] = c[i + 1]; return m; }
  return c;
}
function curvesFromMap(m) { const a = []; for (const k of Object.keys(m || {})) { a.push(k, m[k]); } return a; }
function points() { return (TW.params.curves[TW.domain] || [{ x: 0, y: 0 }, { x: 1, y: 1 }]).map((p) => ({ ...p })); }
function setPoints(p) { p.sort((a, b) => a.x - b.x); TW.params.curves[TW.domain] = p; twChanged(); }

// Akima-like smooth curve through the points (display only; the engine uses its own spline)
function curveAt(p, x) {
  if (p.length === 1) return p[0].y;
  let i = 0; while (i < p.length - 2 && x > p[i + 1].x) i++;
  const n = p.length, xs = p.map((q) => q.x), ys = p.map((q) => q.y);
  const sl = (j) => (ys[j + 1] - ys[j]) / Math.max(1e-9, xs[j + 1] - xs[j]);
  const tan = (j) => j === 0 ? sl(0) : j === n - 1 ? sl(n - 2) : (sl(j - 1) + sl(j)) / 2;
  const h = xs[i + 1] - xs[i], t = h > 0 ? (x - xs[i]) / h : 0;
  const t2 = t * t, t3 = t2 * t;
  return (2 * t3 - 3 * t2 + 1) * ys[i] + (t3 - 2 * t2 + t) * h * tan(i) + (-2 * t3 + 3 * t2) * ys[i + 1] + (t3 - t2) * h * tan(i + 1);
}

function drawCurve(c) {
  const r = c.getBoundingClientRect(), dpr = window.devicePixelRatio || 1;
  if (!r.width) return;
  c.width = r.width * dpr; c.height = r.width * dpr;
  const g = c.getContext("2d"), S = r.width; g.setTransform(dpr, 0, 0, dpr, 0, 0);
  g.clearRect(0, 0, S, S);
  g.strokeStyle = "#ffffff1a"; g.lineWidth = 1;
  for (let i = 1; i < 4; i++) { g.beginPath(); g.moveTo(i * S / 4, 0); g.lineTo(i * S / 4, S); g.moveTo(0, i * S / 4); g.lineTo(S, i * S / 4); g.stroke(); }
  const col = { "Red": "#ef6a6a", "Green": "#6ad46a", "Blue": "#6a9cf0" }[TW.domain] || "#f0f0f0";
  const p = points();
  g.strokeStyle = col; g.lineWidth = 2; g.beginPath();
  for (let i = 0; i <= 200; i++) { const x = i / 200, y = Math.max(0, Math.min(1, curveAt(p, x))); i ? g.lineTo(x * S, (1 - y) * S) : g.moveTo(x * S, (1 - y) * S); }
  g.stroke();
  p.forEach((q, i) => { g.beginPath(); g.arc(q.x * S, (1 - q.y) * S, 5, 0, 7); g.fillStyle = i === TW.sel ? col : "#1b1b1b"; g.fill(); g.strokeStyle = col; g.lineWidth = 1.5; g.stroke(); });
}

function curveEditor(c) {
  let drag = -1;
  const pos = (e) => { const r = c.getBoundingClientRect(); return { x: Math.max(0, Math.min(1, (e.clientX - r.left) / r.width)), y: Math.max(0, Math.min(1, 1 - (e.clientY - r.top) / r.height)) }; };
  const near = (p, q) => { let best = -1, bd = 0.03; p.forEach((a, i) => { const d = Math.hypot(a.x - q.x, a.y - q.y); if (d < bd) { bd = d; best = i; } }); return best; };
  c.addEventListener("pointerdown", (e) => {
    if (e.button !== 0) return;
    const q = pos(e), p = points();
    let i = near(p, q);
    if (i < 0) { p.push(q); p.sort((a, b) => a.x - b.x); i = p.findIndex((a) => a === q); setPoints(p); }
    drag = i; TW.sel = i; c.setPointerCapture(e.pointerId); drawCurve(c);
  });
  c.addEventListener("pointermove", (e) => {
    if (drag < 0) return;
    const p = points(), q = pos(e);
    const lo = drag > 0 ? p[drag - 1].x + 0.005 : 0, hi = drag < p.length - 1 ? p[drag + 1].x - 0.005 : 1;
    p[drag] = { x: drag === 0 ? (p.length > 1 ? Math.min(q.x, hi) : q.x) : drag === p.length - 1 ? Math.max(q.x, lo) : Math.max(lo, Math.min(hi, q.x)), y: q.y };
    TW.params.curves[TW.domain] = p; twChanged(); drawCurve(c);
  });
  c.addEventListener("pointerup", () => { drag = -1; });
  c.addEventListener("contextmenu", (e) => {
    e.preventDefault();
    const p = points(), i = near(p, pos(e));
    if (i > 0 && i < p.length - 1) { p.splice(i, 1); TW.sel = -1; setPoints(p); drawCurve(c); }
  });
  new ResizeObserver(() => drawCurve(c)).observe(c);
}

// ---------- keys ----------
function procKey(e) {
  const ctrl = e.ctrlKey || e.metaKey;
  if (TW) {
    if (e.key === "Escape") { e.preventDefault(); if (TW.picking) { TW.picking = false; twViewer.picking = false; twViewer.layout(); } else closeTool(); return true; }
    if (e.key === "Enter" && document.activeElement.tagName !== "INPUT") { e.preventDefault(); applyTool(); return true; }
    if (ctrl && e.key.toLowerCase() === "z") { e.preventDefault(); (e.shiftKey ? $("twRedo") : $("twUndo")).click(); return true; }
    if (!ctrl && e.key.toLowerCase() === "m" && document.activeElement.tagName !== "INPUT") {
      const m = $("twMask"); if (m) { m.checked = !m.checked; m.onchange({ target: m }); } return true;
    }
    if (e.code === "Space" && !e.repeat && document.activeElement.tagName !== "INPUT") { e.preventDefault(); $("twOriginal").checked = true; twPreview(); return true; }
    return false;
  }
  if (sel === LAST && ctrl && e.key.toLowerCase() === "z") {
    e.preventDefault(); procDo(e.shiftKey ? "/api/proc/redo" : "/api/proc/undo"); return true;
  }
  return false;
}
document.addEventListener("keyup", (e) => { if (TW && e.code === "Space") { $("twOriginal").checked = false; twPreview(); } });

function clone(o) { return JSON.parse(JSON.stringify(o)); }

procInit(); twInit();
setInterval(() => { if (sel === LAST || TW) procPoll(); }, 700);
if (sel === LAST) procEnter();
