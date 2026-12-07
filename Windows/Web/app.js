// Nebulist for Windows — the interface. Talks to the engine on this computer (see AppServer.swift).
"use strict";

const $ = (id) => document.getElementById(id);
const api = async (path, body) => {
  const r = await fetch(path, body === undefined ? {} : { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) });
  const t = await r.text();
  try { return JSON.parse(t); } catch { return {}; }
};

// ---------- state ----------
let S = null;               // last state from the engine
let settings = null;        // working copy of the settings
let options = {};           // choices of list settings
let sel = 0;                // selected step
let runThrough = 9;         // "Run through" (LRGB combination)
let item = "";              // image shown
let display = "Auto", channel = "RGB";
let zoom = null;            // null = fit; else scale (1 = 1:1 of the full image)
let pan = { x: 0, y: 0 };
let imgKey = "";
let fullSize = null;        // [w, h] of the image at full size
let lastLogCount = -1;
const LAST = 10;            // steps available here: 1–11 (11 = Processing)
const LAST_RUN = 9;         // the default "Run through": LRGB combination (11. Processing applies the recipe)

const ICONS = [
  '<path d="M4 14v4.5h16V14M8 9.5l4 4 4-4M12 4v9.5"/>',
  '<path d="M7 3v14h14M3 7h14v14"/>',
  '<path d="M12 4 3.5 8.5 12 13l8.5-4.5L12 4ZM3.5 12.5 12 17l8.5-4.5M3.5 16.5 12 21l8.5-4.5"/>',
  '<circle cx="12" cy="12" r="8"/><path d="M12 4a8 8 0 0 1 0 16Z" fill="currentColor"/>',
  '<path d="m14.5 5.5 4 4M5 19l1-4 9-9 3 3-9 9-4 1Z"/>',
  '<circle cx="12" cy="12" r="7.5"/><path d="M12 2v5M12 17v5M2 12h5M17 12h5"/>',
  '<path d="M4 20 14 10M15 4v3M18 6l-2 2M20 9h-3M13 6l1 1"/>',
  '<path d="M4 19h16M4 19V5M6 16c3-1 5-4 7-7s4-4 6-4"/>',
  '<path d="M12 3l1.6 4.4L18 9l-4.4 1.6L12 15l-1.6-4.4L6 9l4.4-1.6ZM18 15l.8 2.2L21 18l-2.2.8L18 21l-.8-2.2L15 18l2.2-.8Z"/>',
  '<circle cx="12" cy="12" r="8.5"/><circle cx="8.5" cy="10" r="1.3"/><circle cx="12" cy="7.5" r="1.3"/><circle cx="15.5" cy="10" r="1.3"/><path d="M12 20.5c-1-1.5 0-3 1.5-3H16"/>',
  '<path d="M4 7h10M18 7h2M4 12h4M12 12h8M4 17h12M20 17h0"/><circle cx="16" cy="7" r="2"/><circle cx="10" cy="12" r="2"/><circle cx="18" cy="17" r="2"/>',
  '<path d="M12 3l2.4 5.6 6.1.5-4.6 4 1.4 6-5.3-3.2-5.3 3.2 1.4-6-4.6-4 6.1-.5Z"/>',
  '<path d="M3 17c3 0 4-8 7-8s2 6 5 6 3-4 6-4M3 21h18"/>',
  '<path d="M6 12a2.5 2.5 0 1 0 0 .1M18 6a2.5 2.5 0 1 0 0 .1M18 18a2.5 2.5 0 1 0 0 .1M8.2 10.8l7.6-3.6M8.2 13.2l7.6 3.6"/>',
];

// small icons for buttons
const I = {
  play: '<svg class="bi" viewBox="0 0 16 16"><path d="M5 3.2v9.6L12.6 8Z" fill="currentColor"/></svg>',
  forward: '<svg class="bi" viewBox="0 0 16 16"><path d="M2.5 3.5v9L8 8ZM8.5 3.5v9L14 8Z" fill="currentColor"/></svg>',
  next: '<svg class="bi" viewBox="0 0 16 16"><path d="M3 8h9M8.5 4.5 12 8l-3.5 3.5" stroke="currentColor" stroke-width="1.5" fill="none" stroke-linecap="round" stroke-linejoin="round"/></svg>',
  stop: '<svg class="bi" viewBox="0 0 16 16"><rect x="4" y="4" width="8" height="8" rx="1" fill="currentColor"/></svg>',
};

// ---------- the settings of each step (as in the Mac app) ----------
const T = (label, path, more = {}) => ({ type: "toggle", label, path, ...more });
const P = (label, path, more = {}) => ({ type: "picker", label, path, ...more });
const R = (label, path, min, max, fmt, more = {}) => ({ type: "slider", label, path, min, max, fmt, ...more });
const N = (label, path, min, max, step, unit = "", more = {}) => ({ type: "stepper", label, path, min, max, step, unit, ...more });
const X = (label, path, more = {}) => ({ type: "text", label, path, ...more });
const is = (path, v) => () => get(path) === v;
const not = (path) => () => !get(path);

const SETTINGS = {
  0: [{ title: "Checks", items: [
        T("Align the stacks on their stars", "alignInputs"),
        T("Treat as linear", "forceLinear", { hint: "For stacks that are linear but look stretched to the automatic check." }) ] }],
  1: [{ title: "DynamicCrop", items: [
        T("Crop the stacking edges", "cropEnabled"),
        N("Detection margin", "cropMargin", 0, 100, 2, "px", { when: () => get("cropEnabled") }),
        P("Detect from", "cropSource", { when: () => get("cropEnabled") }),
        R("Min. frame coverage (%)", "cropMinCoverage", 30, 95, 0, { when: () => get("cropEnabled") }),
        T("Find low-overlap band by noise", "cropNoiseProfile", { when: () => get("cropEnabled") }),
        T("Also check each color channel", "cropCheckChannels", { when: () => get("cropEnabled") }),
        N("Search depth", "cropSearchDepth", 100, 1000, 50, "px", { when: () => get("cropEnabled") }) ] }],
  2: [{ title: "Line weights", items: [
        T("Weight green and blue by noise", "autoGreenBlue"),
        R("Green weight", "greenWeight", 0, 1, 2, { when: not("autoGreenBlue") }),
        R("Blue weight", "blueWeight", 0, 1, 2, { when: not("autoGreenBlue") }),
        P("Combine OIII", "oCombine"),
        R("O from SO weight", "o1Weight", 0, 1, 2) ] }],
  3: [{ title: "Background extraction", items: [
        T("Run background extraction", "backgroundEnabled"),
        P("Method", "backgroundMethod", { when: () => get("backgroundEnabled"), outside: true }) ] },
      { title: "Built-in", when: () => get("backgroundEnabled") && get("backgroundMethod") === "Nebulist (built-in, samples)", items: [
        P("Sample placement", "nativeBG.placement", { only: ["Automatic"] }),
        R("Samples per row", "nativeBG.samplesPerRow", 6, 40, 0, { int: true }),
        R("Sample tolerance", "nativeBG.tolerance", 0.2, 4, 1),
        R("Sample size", "nativeBG.sampleSize", 0.3, 4, 1, { unit: " %" }),
        T("Same samples for all lines", "nativeBG.shared"),
        P("Model", "nativeBG.model"),
        R("Model smoothing", "nativeBG.smoothing", 0, 1, 2),
        R("Polynomial degree", "nativeBG.degree", 1, 4, 0, { int: true, when: is("nativeBG.model", "Polynomial") }),
        P("Correction", "nativeBG.correction", { choices: ["Subtraction", "Division"] }),
        T("Neutral background", "nativeBG.neutralize") ] },
      { title: "GraXpert", when: () => get("backgroundEnabled") && get("backgroundMethod") === "GraXpert (AI)", items: [
        R("Smoothing", "graxpertSmoothing", 0, 1, 2),
        P("Correction", "graxpertCorrection", { choices: ["Subtraction", "Division"] }),
        T("Use the graphics chip (GPU)", "graxpertGPU") ] }],
  4: [{ title: "Color", items: [
        T("Color calibration", "colourCalibration"),
        P("White reference", "colourWhite", { when: () => get("colourCalibration") }),
        T("Add Hα to the RGB image (HaRGB)", "haIntoRGB"),
        R("Hα strength", "haStrength", 0, 6, 1, { when: () => get("haIntoRGB") }) ] }],
  5: [{ title: "Deconvolution", items: [
        T("Run deconvolution", "bxtEnabled"),
        P("Method", "deconvMethod", { when: () => get("bxtEnabled"), outside: true }),
        R("Deconvolution strength", "graxpertDeconvStrength", 0, 1, 2, { when: () => get("bxtEnabled") && get("deconvMethod") === "GraXpert (AI)" }),
        R("Image FWHM (seeing)", "graxpertDeconvPSF", 0, 14, 1, { when: () => get("bxtEnabled") && get("deconvMethod") === "GraXpert (AI)" }) ] }],
  6: [{ title: "Noise reduction", items: [
        T("Run noise reduction", "nxtEnabled"),
        P("Method", "denoiseMethod", { when: () => get("nxtEnabled"), outside: true }),
        R("Denoise strength", "graxpertDenoiseStrength", 0, 1, 2, { when: () => get("nxtEnabled") && get("denoiseMethod") === "GraXpert (AI)" }),
        R("Application", "prismApplication", 0, 1, 2, { when: () => get("nxtEnabled") && get("denoiseMethod") === "SyQon Prism" }) ] }],
  7: [{ title: "HyperMetric stretch", when: () => S && S.colourWorkflow, items: [
        R("Log D", "stretch.logD", 0, 7, 2),
        R("Target background", "stretch.targetBackground", 0.02, 0.5, 3),
        R("Protect b", "stretch.protectB", 0.5, 15, 1),
        R("Color grip", "stretch.colorGrip", 0, 1, 2),
        R("Linear expansion", "stretch.linearExpansion", 1, 3, 2),
        T("Neutral background", "stretch.neutralBackground"),
        P("Green cast removal", "greenRemoval") ] },
      { title: "Adaptive stretch", when: () => S && !S.colourWorkflow, items: [
        T("Link lines", "stretch.linkLines"),
        T("Automatic background", "stretch.autoBackground"),
        R("Target background", "stretch.targetBackground", 0.02, 0.5, 3),
        T("Automatic black point", "stretch.autoBlack"),
        R("Shadows clipping (σ)", "stretch.shadowsClipping", -6, 0, 2),
        T("Protect bright areas", "stretch.protectHighlights"),
        R("Highlight ceiling", "stretch.ceiling", 0.6, 0.98, 2, { when: () => get("stretch.protectHighlights") }),
        R("Background contrast", "stretch.bgContrast", 0, 1, 2) ] }],
  8: [{ title: "Star removal", items: [
        P("Method", "starMethod", { outside: true }),
        N("Stride", "starnetStride", 64, 512, 64, "", { when: is("starMethod", "StarNet2") }),
        T("2× upsampling (tight stars)", "starnetUpsample", { when: is("starMethod", "StarNet2") }) ] }],
  9: [{ title: "LRGB combination", items: [
        T("Use H as luminance (L = H)", "lrgb.useLuminance"),
        T("Chrominance noise reduction", "lrgb.chrominanceNoiseReduction"),
        R("Strength (blur σ)", "lrgb.chromaSigma", 0.5, 5, 1, { when: () => get("lrgb.chrominanceNoiseReduction") }),
        P("Bright colors", "lrgb.protection"),
        R("Shoulder knee", "lrgb.knee", 0.5, 0.98, 2),
        X("File name", "outputName") ] }],
};
const BUILT_IN = ["Nebulist (built-in, samples)", "Keep stars"];

function get(path) { return path.split(".").reduce((o, k) => (o == null ? undefined : o[k]), settings); }
function set(path, v) {
  const keys = path.split("."); let o = settings;
  for (let i = 0; i < keys.length - 1; i++) { if (o[keys[i]] == null) o[keys[i]] = {}; o = o[keys[i]]; }
  o[keys[keys.length - 1]] = v;
  saveSettings();
}
let saveTimer = null;
function saveSettings() {
  clearTimeout(saveTimer);
  saveTimer = setTimeout(() => api("/api/settings", settings), 150);
  renderSettings(false);
}

// ---------- rendering ----------
function stepState(i) { return S ? S.stages[i] : { title: "", tool: "", state: "pending" }; }

function renderSteps() {
  const ul = $("steps");
  ul.innerHTML = "";
  S.stages.forEach((st, i) => {
    const li = document.createElement("li");
    if (i === sel) li.className = "sel";
    if (!st.available) li.classList.add("unavailable");
    else if (st.notApplicable && S.inputsReady) li.classList.add("na");
    li.title = st.available ? "" : "In the Mac app (coming to Windows later)";
    const badge = { done: "✓", failed: "✕", skipped: "–", running: "" }[st.state] || "";
    li.innerHTML = `<span class="ico"><svg viewBox="0 0 24 24">${ICONS[i] || ""}</svg></span>
      <div><div class="t">${i + 1}. ${esc(st.title)}</div><div class="s">${esc(st.tool)}</div></div>
      <span class="badge ${st.state}">${badge}</span>` +
      (st.state === "running" ? `<div class="bar"><i style="width:${Math.round((st.progress || 0) * 100)}%"></i></div>` : "");
    li.onclick = () => select(i);
    ul.appendChild(li);
  });
  $("runSteps").innerHTML = `${I.play} Run steps 1–${runThrough + 1}`;
  $("runFromSel").innerHTML = `${I.forward} Run from “${esc(S.stages[sel].title)}”`;
  const busy = S.running || !S.canRun;
  $("runSteps").disabled = busy; $("runFromSel").disabled = busy || sel > runThrough || !S.stages[sel].available;
  $("runAuto").disabled = busy;
  renderSession();
}

// projects and recipes (the same files as the Mac app)
function renderSession() {
  const ss = (S && S.session) || {};
  $("projectName").textContent = ss.project || "";
  const rn = $("recipeName");
  rn.textContent = ss.recipe || "No recipe";
  rn.classList.toggle("set", !!ss.recipe);
  $("recipeRow").title = ss.recipeSummary || "A recipe holds the Processing actions to apply (and the Star composer settings of the Mac app)";
  $("miClearRecipe").classList.toggle("disabled", !ss.recipe);
  $("miSaveRecipe").classList.toggle("disabled", !(typeof PS !== "undefined" && PS && PS.steps && PS.steps.length));
  $("autoStatus").textContent = ss.busy || ss.status || "";
  $("runAuto").innerHTML = ss.autoRunning ? `${I.play} Running…` : `${I.play} Run automatically`;
}

function renderRunThrough() {
  const s = $("runThrough");
  if (s.options.length) return;
  for (let i = 0; i <= LAST; i++) {
    const o = document.createElement("option"); o.value = i; o.textContent = `${i + 1}. ${S.stages[i].title}`; s.appendChild(o);
  }
  s.value = runThrough;
  s.onchange = () => { runThrough = +s.value; localStorage.setItem("runThrough", runThrough); renderSteps(); };
}

function renderStacks() {
  const list = $("stackList");
  list.innerHTML = "";
  for (const src of S.sources) {
    const d = document.createElement("div"); d.className = "stack";
    d.innerHTML = `<div class="name"><span>${esc(src.name)}</span><button class="x" title="Remove">✕</button></div>
      <div class="meta">${src.width}×${src.height}, ${src.planes} plane${src.planes === 1 ? "" : "s"}${src.filter ? " · " + esc(src.filter) : ""}</div>`;
    const sel = document.createElement("select");
    for (const k of S.sourceKinds) { const o = document.createElement("option"); o.value = k.raw; o.textContent = k.title; sel.appendChild(o); }
    sel.value = src.kind;
    sel.onchange = () => api("/api/source-kind", { id: src.id, kind: sel.value }).then(poll);
    d.appendChild(sel);
    d.querySelector(".x").onclick = () => api("/api/remove-source", { id: src.id }).then(poll);
    list.appendChild(d);
  }
  $("sourceMessage").textContent = S.analysing ? "Recognizing the stacks…" : (S.sourceMessage || (S.sources.length ? `Palette: ${S.palette}` : ""));
  $("outputFolder").textContent = S.outputFolder || "The folder of your stacks";
  $("resetOutput").classList.toggle("hidden", !S.outputFolder);
}

function renderInspector() {
  const st = stepState(sel);
  $("stepTitle").textContent = st.title;
  $("stepTool").textContent = st.tool;
  const stat = $("stepStatus");
  stat.className = "status " + st.state;
  stat.textContent = sel === LAST ? "Apply tools one after another; Undo / Redo take back any step."
    : !st.available ? "This step is in the Mac app; on Windows it follows in a later version."
    : st.state === "done" ? "Done." : st.state === "failed" ? "Failed: " + (st.message || "")
    : st.state === "running" ? `Running… ${Math.round((st.progress || 0) * 100)} %`
    : st.state === "skipped" ? "Skipped." : (st.notApplicable && S.inputsReady ? "Not needed for these stacks." : "");
  const running = S.running;
  $("runThis").classList.toggle("hidden", running); $("nextStep").classList.toggle("hidden", running);
  $("runFromHere").classList.toggle("hidden", running); $("stopRun").classList.toggle("hidden", !running);
  const can = S.canRun && st.available;
  $("runThis").disabled = !can; $("runFromHere").disabled = !can || sel > runThrough;
  $("nextStep").disabled = sel >= LAST;
}

let settingsKey = "";
function renderSettings(rebuild = true) {
  if (!settings) return;
  const key = sel + "|" + (S && S.colourWorkflow);
  const box = $("settings");
  if (rebuild || key !== settingsKey) { box.innerHTML = ""; settingsKey = key; buildSettings(box); }
  else updateSettings(box);
}

function buildSettings(box) {
  const groups = SETTINGS[sel] || [];
  for (const g of groups) {
    const gd = document.createElement("div"); gd.className = "group"; gd._when = g.when;
    gd.innerHTML = `<div class="group-title">${esc(g.title)}</div>`;
    const b = document.createElement("div"); b.className = "group-box";
    for (const it of g.items) b.appendChild(control(it));
    gd.appendChild(b); box.appendChild(gd);
  }
  if (!groups.length) box.innerHTML = '<div class="footnote">No settings for this step.</div>';
  const note = document.createElement("div"); note.className = "footnote";
  note.textContent = "Outside programs (GraXpert, RC Astro, SyQon, StarNet) are set up for the Mac; on Windows, choose the built-in methods for now.";
  if ([3, 5, 6, 8].includes(sel)) box.appendChild(note);
  updateSettings(box);
}

function control(it) {
  const d = document.createElement("div"); d.className = "item kind-" + it.type; d._it = it;
  const name = `<span class="name">${esc(it.label)}</span>`;
  if (it.type === "toggle") {
    d.innerHTML = `${name}<label class="toggle"><input type="checkbox"><span></span></label>`;
    const cb = d.querySelector("input"); cb.onchange = () => set(it.path, cb.checked);
    d._upd = () => { cb.checked = !!get(it.path); };
  } else if (it.type === "picker") {
    d.innerHTML = name; const s = document.createElement("select"); d.appendChild(s);
    const choices = it.only || it.choices || options[it.path] || [];
    for (const c of choices) {
      const o = document.createElement("option"); o.value = c;
      o.textContent = c + (it.outside && !BUILT_IN.includes(c) ? "  (outside program)" : ""); s.appendChild(o);
    }
    s.onchange = () => set(it.path, s.value);
    d._upd = () => { s.value = get(it.path); };
  } else if (it.type === "slider") {
    d.innerHTML = `${name}<span class="val"></span><input type="range">`;
    const r = d.querySelector("input"), v = d.querySelector(".val");
    r.min = it.min; r.max = it.max; r.step = it.int ? 1 : (it.max - it.min) / 400;
    const show = (x) => { v.textContent = (+x).toFixed(it.fmt) + (it.unit || ""); };
    r.oninput = () => { show(r.value); set(it.path, it.int ? Math.round(+r.value) : +r.value); };
    d._upd = () => { if (document.activeElement !== r) { r.value = get(it.path); show(get(it.path)); } };
  } else if (it.type === "stepper") {
    d.innerHTML = `${name}<span class="stepper"><button class="btn small icon">−</button><input type="number"><button class="btn small icon">+</button><span class="unit">${it.unit}</span></span>`;
    const [minus, plus] = d.querySelectorAll("button"), inp = d.querySelector("input");
    const clamp = (x) => Math.max(it.min, Math.min(it.max, x));
    minus.onclick = () => set(it.path, clamp(get(it.path) - it.step));
    plus.onclick = () => set(it.path, clamp(get(it.path) + it.step));
    inp.onchange = () => set(it.path, clamp(Math.round(+inp.value)));
    d._upd = () => { if (document.activeElement !== inp) inp.value = get(it.path); };
  } else if (it.type === "text") {
    d.innerHTML = `${name}<input type="text" style="width:160px">`;
    const t = d.querySelector("input"); t.onchange = () => set(it.path, t.value);
    d._upd = () => { if (document.activeElement !== t) t.value = get(it.path) ?? ""; };
  }
  if (it.hint) { const h = document.createElement("div"); h.className = "hint"; h.textContent = it.hint; d.appendChild(h); }
  return d;
}

function updateSettings(box) {
  for (const g of box.querySelectorAll(".group")) g.classList.toggle("hidden", g._when ? !g._when() : false);
  for (const d of box.querySelectorAll(".item")) {
    const it = d._it; d._upd && d._upd();
    d.classList.toggle("disabled", it.when ? !it.when() : false);
  }
}

function renderImageBar() {
  const st = stepState(sel);
  const items = st.items || [];
  const s = $("imageItem");
  const cur = Array.from(s.options).map((o) => o.value).join("|");
  if (cur !== items.join("|")) {
    s.innerHTML = "";
    for (const it of items) { const o = document.createElement("option"); o.value = it; o.textContent = it; s.appendChild(o); }
  }
  if (!items.includes(item)) item = items[0] || "";
  s.value = item;
  s.disabled = !items.length;
}

function renderLog() {
  if (S.logCount === lastLogCount) return;
  lastLogCount = S.logCount;
  const pre = $("log");
  const atEnd = pre.scrollTop + pre.clientHeight >= pre.scrollHeight - 4;
  pre.textContent = S.log.join("\n");
  if (atEnd) pre.scrollTop = pre.scrollHeight;
}

function renderRerun() {
  const m = $("modal");
  if (!S.rerun) { m.classList.add("hidden"); return; }
  if (!m.classList.contains("hidden")) return;
  $("dlgTitle").textContent = "Run these steps again?";
  let t = "Already done: " + S.rerun.steps.join(", ") + ".";
  if (S.rerun.later.length) t += "\n\nThe results of the later steps are removed: " + S.rerun.later.join(", ") + ".";
  $("dlgText").textContent = t;
  m.classList.remove("hidden");
}

// ---------- the image ----------
function previewURL(full) {
  return `/api/preview?stage=${sel}&item=${encodeURIComponent(item)}&display=${encodeURIComponent(display)}&channel=${channel}` +
    (full ? "&full=1" : "") + `&rev=${S.revision}`;
}

function loadImage() {
  const st = stepState(sel);
  const want = item && (st.items || []).includes(item) ? previewURL(zoom !== null && zoom >= 1) : "";
  if (want === imgKey) return;
  imgKey = want;
  const img = $("preview");
  if (!want) {
    img.style.display = "none"; $("imgInfo").textContent = "";
    $("placeholder").textContent = !S.sources.length ? "Open your stacks to begin." :
      (st.available ? "This step has not run yet." : "This step is in the Mac app.");
    $("placeholder").style.display = "flex";
    return;
  }
  $("placeholder").textContent = "Loading…";
  fetch(want).then(async (r) => {
    if (want !== imgKey) return;
    if (!r.ok) { $("placeholder").textContent = "This step has not run yet."; img.style.display = "none"; return; }
    const size = (r.headers.get("X-Image-Size") || "").split("x").map(Number);
    fullSize = size.length === 2 ? size : null;
    const blob = await r.blob();
    const url = URL.createObjectURL(blob);
    img.onload = () => { URL.revokeObjectURL(url); $("placeholder").style.display = "none"; img.style.display = "block"; layout(); };
    img.src = url;
  });
}

function scaleNow() {
  const v = $("viewer"), img = $("preview");
  if (!img.naturalWidth) return 1;
  const fw = fullSize ? fullSize[0] : img.naturalWidth;
  if (zoom === null) return Math.min(v.clientWidth / img.naturalWidth, v.clientHeight / img.naturalHeight);
  return zoom * fw / img.naturalWidth;          // zoom is relative to the full image
}

function layout() {
  const v = $("viewer"), img = $("preview");
  if (!img.naturalWidth) return;
  const s = scaleNow();
  const w = img.naturalWidth * s, h = img.naturalHeight * s;
  if (zoom === null) { pan.x = (v.clientWidth - w) / 2; pan.y = (v.clientHeight - h) / 2; }
  else {
    pan.x = w <= v.clientWidth ? (v.clientWidth - w) / 2 : Math.min(0, Math.max(v.clientWidth - w, pan.x));
    pan.y = h <= v.clientHeight ? (v.clientHeight - h) / 2 : Math.min(0, Math.max(v.clientHeight - h, pan.y));
  }
  img.style.transform = `translate(${pan.x}px, ${pan.y}px) scale(${s})`;
  img.style.imageRendering = s > 1.5 ? "pixelated" : "auto";
  const fit = zoom === null;
  const pct = Math.round((fit ? s * (img.naturalWidth / (fullSize ? fullSize[0] : img.naturalWidth)) : zoom) * 100);
  $("zoomLabel").textContent = fit ? "Fit" : pct + " %";
  v.classList.toggle("pannable", !fit);
  $("imgInfo").textContent = fullSize ? `${fullSize[0]} × ${fullSize[1]}` : "";
}

function setZoom(z, cx, cy) {
  const v = $("viewer"), img = $("preview");
  if (!img.naturalWidth) return;
  const before = scaleNow();
  if (cx === undefined) { cx = v.clientWidth / 2; cy = v.clientHeight / 2; }
  const ix = (cx - pan.x) / before, iy = (cy - pan.y) / before;
  zoom = z === null ? null : Math.max(0.05, Math.min(8, z));
  const after = scaleNow();
  if (zoom !== null) { pan.x = cx - ix * after; pan.y = cy - iy * after; }
  layout();
  loadImage();          // the full-size image from 100 % on
}
function currentZoom() {
  const img = $("preview");
  return zoom !== null ? zoom : scaleNow() * img.naturalWidth / (fullSize ? fullSize[0] : img.naturalWidth);
}

// ---------- actions ----------
function select(i) {
  sel = i; api("/api/select", { stage: i });
  if (i === LAST && window.procEnter) procEnter();
  imgKey = "__"; render(); renderSettings(true);
}
function run(from, through) { api("/api/run", { from, through }).then(poll); }

function nextApplicable(i) {
  for (let k = i + 1; k <= LAST; k++) if (k === LAST || !S.stages[k].notApplicable) return k;
  return Math.min(LAST, i + 1);
}

function render() {
  if (!S) return;
  renderRunThrough(); renderSteps(); renderStacks(); renderInspector(); renderLog(); renderRerun();
  const inProc = sel === LAST;
  $("imageBar").classList.toggle("hidden", inProc); $("viewer").classList.toggle("hidden", inProc);
  $("procView").classList.toggle("hidden", !inProc); $("procPanel").classList.toggle("hidden", !inProc);
  $("settings").classList.toggle("hidden", inProc);
  for (const id of ["runThis", "nextStep", "runFromHere"]) if (inProc) $(id).classList.add("hidden");
  if (!inProc) { renderImageBar(); loadImage(); }
  if (window.procRender) procRender(inProc);
  markStep(sel);
}

async function poll() {
  const full = settings === null;
  const s = await api("/api/state" + (full ? "?full=1" : ""));
  if (!s.stages) return;
  if (full) { settings = s.settings; options = s.options || {}; fillDisplay(); }
  const was = S && S.colourWorkflow;
  // follow the running step, as the Mac app does
  if (S && s.currentStage !== undefined && s.currentStage !== S.currentStage && s.running) { sel = s.currentStage; renderSettings(true); }
  S = s;
  $("version").textContent = s.version;
  render();
  if (full || was !== s.colourWorkflow) renderSettings(true);
}

function fillDisplay() {
  const d = $("display");
  d.innerHTML = "";
  for (const v of options.display || ["Auto"]) { const o = document.createElement("option"); o.value = v; o.textContent = v; d.appendChild(o); }
  d.value = display;
}

function wire() {
  $("runAuto").innerHTML = `${I.play} Run automatically`;
  $("runThis").innerHTML = `${I.play} Run this step`;
  $("nextStep").innerHTML = `${I.next} Next step`;
  $("runFromHere").innerHTML = `${I.forward} Run from here`;
  $("stopRun").innerHTML = `${I.stop} Stop`;
  $("toggleSidebar").onclick = () => { $("sidebar").classList.toggle("collapsed"); setTimeout(layout, 0); };
  $("openStacks").onclick = () => api("/api/open", { add: false }).then(poll);
  $("addStacks").onclick = () => api("/api/open", { add: true }).then(poll);
  $("chooseOutput").onclick = () => api("/api/output-folder", {}).then(poll);
  $("resetOutput").onclick = () => api("/api/output-folder", { reset: true }).then(poll);
  $("runAuto").onclick = () => run(0, runThrough);
  const menus = [["projectBtn", "projectMenu"], ["recipeBtn", "recipeMenu"]];
  for (const [b, m] of menus) $(b).onclick = (e) => { e.stopPropagation(); for (const [, o] of menus) if (o !== m) $(o).classList.add("hidden"); $(m).classList.toggle("hidden"); };
  document.addEventListener("click", () => { for (const [, m] of menus) $(m).classList.add("hidden"); });
  const act = (path) => () => api(path, {}).then(poll).then(() => window.procPoll && procPoll());
  $("miOpenProject").onclick = act("/api/project/open");
  $("miSaveProject").onclick = act("/api/project/save");
  $("miLoadRecipe").onclick = act("/api/recipe/load");
  $("miSaveRecipe").onclick = act("/api/recipe/save");
  $("miClearRecipe").onclick = act("/api/recipe/clear");
  $("runSteps").onclick = () => run(0, runThrough);
  $("runFromSel").onclick = () => run(sel, runThrough);
  $("runThis").onclick = () => run(sel, sel);
  $("runFromHere").onclick = () => run(sel, runThrough);
  $("nextStep").onclick = () => select(nextApplicable(sel));
  $("stopRun").onclick = () => api("/api/stop", {});
  $("dlgOK").onclick = () => { $("modal").classList.add("hidden"); api("/api/rerun", { confirm: true }).then(poll); };
  $("dlgCancel").onclick = () => { $("modal").classList.add("hidden"); api("/api/rerun", { confirm: false }).then(poll); };
  $("toggleLog").onclick = () => { const p = $("logPane"); p.classList.toggle("closed"); $("toggleLog").textContent = p.classList.contains("closed") ? "Show" : "Hide"; layout(); };
  $("imageItem").onchange = (e) => { item = e.target.value; loadImage(); };
  $("display").onchange = (e) => { display = e.target.value; loadImage(); };
  for (const b of $("channel").querySelectorAll("button")) b.onclick = () => {
    channel = b.dataset.v; for (const x of $("channel").querySelectorAll("button")) x.classList.toggle("on", x === b); loadImage();
  };
  $("zFit").onclick = () => setZoom(null);
  $("z11").onclick = () => setZoom(1);
  $("zIn").onclick = () => setZoom(currentZoom() * 1.5);
  $("zOut").onclick = () => setZoom(currentZoom() / 1.5);

  const v = $("viewer");
  v.addEventListener("wheel", (e) => {
    if (!(e.ctrlKey || e.altKey)) {
      if (zoom !== null) { pan.x -= e.deltaX; pan.y -= e.deltaY; layout(); e.preventDefault(); }
      return;
    }
    e.preventDefault();
    const r = v.getBoundingClientRect();
    setZoom(currentZoom() * Math.exp(-e.deltaY * 0.0025), e.clientX - r.left, e.clientY - r.top);
  }, { passive: false });
  let drag = null;
  v.addEventListener("pointerdown", (e) => { if (zoom === null) return; drag = { x: e.clientX, y: e.clientY, px: pan.x, py: pan.y }; v.setPointerCapture(e.pointerId); v.classList.add("panning"); });
  v.addEventListener("pointermove", (e) => { if (!drag) return; pan.x = drag.px + e.clientX - drag.x; pan.y = drag.py + e.clientY - drag.y; layout(); });
  v.addEventListener("pointerup", () => { drag = null; v.classList.remove("panning"); });
  v.addEventListener("dblclick", () => setZoom(zoom === null ? 1 : null));
  new ResizeObserver(layout).observe(v);

  document.addEventListener("keydown", (e) => {
    const ctrl = e.ctrlKey || e.metaKey;
    if (window.procKey && procKey(e)) return;
    if (e.key === "Escape") { if (!$("modal").classList.contains("hidden")) $("dlgCancel").click(); else if (S && S.running) api("/api/stop", {}); }
    else if (ctrl && e.key.toLowerCase() === "o" && !e.shiftKey) { e.preventDefault(); $("openStacks").click(); }
    else if (ctrl && e.key.toLowerCase() === "o" && e.shiftKey) { e.preventDefault(); $("miOpenProject").click(); }
    else if (ctrl && e.key.toLowerCase() === "s" && !e.altKey) { e.preventDefault(); $("miSaveProject").click(); }
    else if (ctrl && e.key.toLowerCase() === "r") { e.preventDefault(); if (S && S.canRun) run(0, runThrough); }
    else if (ctrl && e.key.toLowerCase() === "n") { e.preventDefault(); api("/api/new", {}).then(poll); }
    else if (ctrl && (e.key === "+" || e.key === "=")) { e.preventDefault(); setZoom(currentZoom() * 1.5); }
    else if (ctrl && e.key === "-") { e.preventDefault(); setZoom(currentZoom() / 1.5); }
    else if (ctrl && e.key === "0") { e.preventDefault(); setZoom(null); }
    else if (ctrl && e.altKey && e.key.toLowerCase() === "s") { e.preventDefault(); $("toggleSidebar").click(); }
    else if (!ctrl && (e.key === "ArrowDown" || e.key === "ArrowUp") && document.activeElement === document.body) {
      e.preventDefault(); select(Math.max(0, Math.min(LAST, sel + (e.key === "ArrowDown" ? 1 : -1))));
    } else if (e.key === "Enter" && !$("modal").classList.contains("hidden")) $("dlgOK").click();
  });
  document.addEventListener("contextmenu", (e) => { if (!e.target.closest("input")) e.preventDefault(); });

  const keys = [["Ctrl+N", "New"], ["Ctrl+O", "Open stacks"], ["Ctrl+S", "Save project"], ["Ctrl+R", "Run steps"], ["↑ / ↓", "Previous / next step"],
    ["Ctrl + scroll", "Zoom"], ["Ctrl 0", "Fit"], ["Drag", "Move around (zoomed)"], ["Double-click", "Fit / 1:1"], ["Esc", "Stop a running step"]];
  $("footer").innerHTML = keys.map(([k, t]) => `<span><span class="k">${k}</span>${t}</span>`).join("");
}

function esc(s) { return String(s ?? "").replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c])); }

// ---------- the constellation in the top bar (as HeaderMark on the Mac) ----------
const DOTS = [[6, 18, 1.1, 0], [20, 9, 1.5, 1], [33, 20, 1.1, 0], [47, 7, 1.8, 2], [60, 16, 1.2, 1], [73, 22, 1.0, 0], [87, 11, 1.7, 3],
  [101, 19, 1.2, 2], [115, 6, 1.4, 1], [129, 15, 1.1, 0], [143, 21, 2.1, 3], [158, 10, 1.3, 2], [173, 18, 1.5, 1], [190, 8, 1.1, 3]];
const LINKS = [[1, 3], [4, 6], [6, 8], [9, 11], [10, 12]];
const PAL = [[153, 184, 255], [186, 166, 255], [128, 217, 255], [232, 240, 255]];
const LINE = [153, 184, 255];
let mFrom = 0, mTo = 0, mStart = -1e9, mDur = 1;
function markStep(s) {
  s = Math.max(0, Math.min(DOTS.length - 1, s));
  if (s === mTo) return;
  const now = performance.now() / 1000;
  mFrom = focus(now); mTo = s; mStart = now; mDur = Math.min(2, 1.2 + 0.12 * Math.abs(mTo - mFrom));
}
function focus(t) {
  const k = Math.min(1, Math.max(0, (t - mStart) / Math.max(0.01, mDur)));
  const e = k * k * (3 - 2 * k);
  return mFrom + (mTo - mFrom) * e;
}
function drawMark() {
  const c = $("mark"), dpr = window.devicePixelRatio || 1;
  if (c.width !== 200 * dpr) { c.width = 200 * dpr; c.height = 28 * dpr; c.style.width = "200px"; c.style.height = "28px"; }
  const g = c.getContext("2d");
  g.setTransform(dpr, 0, 0, dpr, 0, 0); g.clearRect(0, 0, 200, 28);
  const t = performance.now() / 1000, f = focus(t), n = DOTS.length;
  const w = DOTS.map((_, i) => { const x = Math.max(0, 1 - Math.abs(f - i)); return x * x * (3 - 2 * x); });
  const pts = DOTS.map((d, i) => [d[0] + w[i] * 1.3 * Math.sin(t * 2.1 + i * 0.9), d[1] + w[i] * 1.1 * Math.cos(t * 1.7 + i * 1.3)]);
  const rgba = (c, a) => `rgba(${c[0]},${c[1]},${c[2]},${a})`;
  for (let i = 0; i < n - 1; i++) {
    const lift = Math.max(w[i], w[i + 1]);
    g.strokeStyle = rgba(LINE, 0.55 + 0.35 * lift); g.lineWidth = 0.6 + 0.3 * lift;
    g.beginPath(); g.moveTo(...pts[i]); g.lineTo(...pts[i + 1]); g.stroke();
  }
  for (const [a, b] of LINKS) {
    const lift = Math.max(w[a], w[b]);
    g.strokeStyle = rgba(LINE, 0.3 + 0.3 * lift); g.lineWidth = 0.6;
    g.beginPath(); g.moveTo(...pts[a]); g.lineTo(...pts[b]); g.stroke();
  }
  DOTS.forEach((d, i) => {
    const pulse = 1 + 0.06 * Math.sin(t * 2.6) * w[i];
    const r = (d[2] + (3.1 - d[2]) * w[i]) * pulse, col = PAL[d[3]];
    if (w[i] > 0.01) { g.fillStyle = rgba(col, 0.18 * w[i]); g.beginPath(); g.arc(pts[i][0], pts[i][1], r * 2.2, 0, 7); g.fill(); }
    const fade = 0.45 + 0.55 * pts[i][0] / 200, o = fade + (1 - fade) * w[i];
    g.fillStyle = rgba(col, o); g.beginPath(); g.arc(pts[i][0], pts[i][1], r, 0, 7); g.fill();
  });
  requestAnimationFrame(drawMark);
}

// ---------- start ----------
runThrough = Math.min(LAST, +(localStorage.getItem("runThrough") ?? LAST_RUN));
{ const m = location.hash.match(/step=(\d+)/); if (m) sel = Math.min(LAST, +m[1]); }
wire();
poll();
setInterval(poll, 500);
requestAnimationFrame(drawMark);
