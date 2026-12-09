## Nebulist {VERSION}

> ⚠️ **Beta / pre-release.** This build is for testing. New features (especially the Smart telescope
> *Control* category) are still being refined and may change or have rough edges. Please report issues.

### ⬇️ [Download Nebulist for macOS](https://github.com/{REPO}/releases/download/v{VERSION}/Nebulist-{VERSION}-macOS-universal.tar.xz)

One universal app for every Mac with **macOS 13 Ventura or later**, on **Apple Silicon and Intel**.
The `.zip` under *Assets* contains the same app.

### Fixed in 1.3.1

- **Sky cone / traced horizon:** “Clear trace” now removes the selected photo's treeline from
  the saved horizon and redraws the Sky cone and tonight's windows, instead of only clearing the clicks
  you have not added yet. The horizon is rebuilt from the photos that remain, so a removed or
  re-calibrated trace no longer leaves its coverage behind — fixing a treeline that could reappear
  across almost the whole sky after a bad calibration. Saved observing locations are now rebuilt from their
  traces on load, so a fused treeline no longer returns; a horizon saved before this build with no
  per-trace samples still needs a one-time clear-and-re-trace.
- **Background extraction (broadband):** fixed a disk-space-cleanup case where the step's input file could
  be removed without being scheduled to be made again, so re-running background extraction failed with
  “image can no longer be found” (from GraXpert) and the background model was not kept. Steps that
  share a file are now remade together, so background extraction re-runs and stores its gradient reliably.
- **Tonight sky-path:** the capture window is now shown with accurate clock times (start, transit with
  peak altitude, and end), hourly ticks and a live “now” marker; a to-scale inset shows the camera
  frame against the target’s catalogue size (fits one frame vs needs a mosaic); and a dusk-to-dawn strip
  marks tonight’s windows on a clock axis, ready for several targets in one evening.

### What's new in 1.3.0

- **Preview drawn by the graphics chip (Metal):** Fit and zoom in one view, with no reloading or
  jumps, across the workflow preview, the Processing main view, the tool windows and the Star composer.
- **Background extraction against sky surveys** (NSNS, Hα, DSS2), the best reference chosen per line,
  with an automatic, reliable gradient scale that protects the nebulosity.
- **Matched stretch** (best-order, per-line black points) with a **clipping preview**, plus a new
  Processing tool **Retouch** for the starless image.
- **Projects keep their work files in place** (no copy on save), read **XISF** stacks, and check for
  new versions. **Sensor-tilt** inspection in Load stacks.
- **New: Smart telescope control** (Settings → Smart telescope control, off by default) — a *Control*
  category with a **night planner** (what clears your horizon tonight, and exactly when), a **Sky
  cone** azimuth fence on an Apple-Maps satellite view, a **horizon you trace from a photo**
  (plate-solved or from one ordinary photo matched to the panorama, with map-accurate bearings), a
  **cloud/seeing/Moon forecast**, **saved observing locations**, an **interactive framing map** with
  mosaic and **mega-mosaic** planning, and **unofficial, experimental** direct control of a Vaonis
  Vespera (planning works for any telescope). Direct control is unsupported by Vaonis and may not work
  on your firmware.

The full list is in the app under **Settings → Version changelist**.

### Install

1. Download **Nebulist-{VERSION}-macOS-universal.tar.xz** (link above, or under *Assets* below).
2. Double-click it in Finder: macOS unpacks **Nebulist.app** next to it.
3. Move **Nebulist.app** to your Applications folder.
4. The app is not notarised by Apple. The first time, right-click Nebulist.app → **Open** → **Open**.
   On macOS 15 and later: open it once, then **System Settings → Privacy & Security → Open Anyway**.
   Or in Terminal: `xattr -dr com.apple.quarantine /Applications/Nebulist.app`

Some steps use separately installed programs (GraXpert, RC-Astro's tools or SyQon Starless); see the
[README](https://github.com/{REPO}#requirements). Checksums: the `.sha256` files under *Assets*.

### Credits

Nebulist re-implements tools of the [VeraLux](https://gitlab.com/free-astro/siril-scripts) suite by
Riccardo Paterniti (GPL-3.0-or-later) and follows methods of NarrowbandNormalization (Bill Blanshan,
Mike Cranfield), Planck Star Color Mapping (DrRaupach) and PixInsight; it uses ESA Gaia DR3 data.
Full list with sources and licences: [THIRD_PARTY_NOTICES.md](https://github.com/{REPO}/blob/main/THIRD_PARTY_NOTICES.md),
and in the app under Settings → About & credits.

Licence: GNU GPL v3.0 or later. Source code: this repository.
