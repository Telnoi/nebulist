## Nebulist {VERSION}

### ⬇️ [Download Nebulist for macOS](https://github.com/{REPO}/releases/download/v{VERSION}/Nebulist-{VERSION}-macOS-universal.tar.xz)

One universal app for every Mac with **macOS 13 Ventura or later**, on **Apple Silicon and Intel**.
The `.zip` under *Assets* contains the same app.

### What's new in 1.3.0

- **Graphics-chip preview**: the full image is kept on the graphics chip and only the visible
  part is drawn, as PixInsight does, in the workflow, Processing, the tool windows and the Star
  composer. Fit and zoom are one view (no reloading, no jumps), and the display stretch and Live
  stretch are applied while drawing, so their sliders respond at once.
- **Background extraction against a sky survey** (new *Reference survey* method): the image is
  plate-solved and compared with a survey of the same field, so faint nebulosity the survey shows
  is kept, however large. Each line gets its own reference automatically: the Northern Sky
  Narrowband Survey's Hα, [OIII] and [SII] maps, Finkbeiner's Hα map or DSS2. The gradient scale is
  set from the field's own nebulosity, faint arcs the survey misses are protected, and a local
  light-pollution dome is followed where no survey shows emission.
- **Retouch**, a new Processing tool for the starless image: spot healing, star halo removal,
  content-aware fill, clone stamp, and brushes for noise and colour blotches.
- **Stretch**: a *Matched (LinearFit)* mode that brings OIII and SII to Hα's level before one
  shared curve, each line with its own black point; optional *Compress bright cores*; and a
  **clipping preview** (red at white, blue at black, with the share in the corner), also in
  Curves, Vector Color Grading and Local Contrast & Texture (key C).
- **Linked or per-line** deconvolution and noise reduction, as for the stretch.
- **Projects**: the work folder moves into the project on the first save (no copy, nothing kept
  twice), saving and opening are instant, *Compact Project* stores it compressed for archiving,
  and work files take about a third of the space they did.
- **Crop and framing** with handles and aspect presets; the Signature builder can rotate and crop.
- **XISF** stacks open directly; the sky position under the pointer; wide blurs on the graphics
  chip; a check for updates; and many fixes (Large scale no longer clips dark nebulae to black,
  tool windows stay on the main window's desktop, and more).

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
