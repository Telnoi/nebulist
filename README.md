# Nebulist

**Nebulist** is a free macOS app that takes astrophotography all the way from raw sub-frames to a
finished, signed image ready to share. It can **calibrate and stack your light frames itself** — or
start from stacks you already have — and then guides you through 14 processing steps to the final
picture. It was made for the DWARFLAB Draco / Dwarf smart telescopes (SHO dual duo-band edition) and,
since version 1.1, works with **any mix of narrowband and broadband data**: dual-band colour files,
separate monochrome line stacks, three-plane S/H/O files, RGB colour stacks and HaRGB.

<p align="center"><em>Stack raw subs → Load stacks → Crop → Generate S, H, O → Background extraction →
Colour calibration → Deconvolution → Noise reduction → Stretch → Star removal →
LRGB combination → Processing → Star composer → Signature builder → Social Media</em></p>

## Download

**[⬇️ Download the latest Nebulist for macOS](https://github.com/Telnoi/nebulist/releases/latest)**
(universal: Apple Silicon and Intel, macOS 13 Ventura or later)

All versions and release notes: **[Releases](https://github.com/Telnoi/nebulist/releases/latest)**

## What's new in 1.5

- **Built-in stacking (new)**: Nebulist now calibrates and integrates your raw sub-frames itself.
  Point it at a folder of light frames (with optional bias, darks, flats and flat-darks) and it
  debayers, registers on the stars, rejects outliers (Winsorized sigma, Median/MAD or sigma), weights
  the frames (inverse sky variance, or stellar signal and sharpness) and integrates, with a live
  preview as it goes. You can still load stacks made elsewhere.
- **2× drizzle without the disk blow-up**: drizzle integration is rendered in tiles ("buckets"),
  reprojecting each sub from its native-resolution frame on the fly, so the upscaled sub-frames are
  never written to disk. Scratch space stays at native resolution (about **4× less** than staging a
  drizzled sequence) and memory stays bounded (~128 MB) no matter how many subs or how large the mosaic.
- **Sub-frame inspector**: score every light frame, exclude the worst by eye or with a quality cutoff,
  and see exactly what will be kept before you stack.
- **Finaltouch**, a new Processing tool for final colour: vibrance, brightness and contrast, and colour
  balance (temperature, tint, saturation, and shadows / midtones / highlights).
- **Color LUT**, a new Processing tool: apply a 3D `.cube` colour grade at an adjustable strength, with
  a drag-and-drop library of your own presets.
- **Star-chart signature**: a new signature style that draws deep-sky objects, named stars and
  constellation lines over your image, with Constellation and Line ornaments.
- **Smart telescope control** (Settings, off by default; introduced in 1.3): a night planner for what
  clears your horizon tonight and exactly when, a Sky cone and traced horizon, a cloud / seeing / Moon
  forecast, an interactive framing map, and unofficial direct control of a Vaonis Vespera. The planner,
  horizon and forecast work for any telescope.
- A unified progress-and-cancel overlay across every image view, and the usual fixes.

## What's new in 1.3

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

## What's new in 1.2

- **Undo and Redo for all of Processing** (⌘Z / ⇧⌘Z), separate from each tool window's own
  Undo, with a **history menu** to go back or forward to any step. The history is kept in memory
  in compressed form, so it stays fast without a large memory overhead, and it works with recipes.
- **Resizable settings panel** in the tool windows, with labels that wrap between words.
- Faster Range Limiting in Local Contrast & Texture, a Curves window that resizes properly, and
  Vector Color Grading's *Link neighboring colors* and Reset working as expected.
- A one-color title bar, American spelling, Save Project starting in your stacks folder, and a
  bug tracker that refreshes after posting.
- **Nebulist for Windows** is in development (source in `Windows/`), with the same image engine
  and identical results; not yet available as a download.

## What's new in 1.1

### More kinds of data

- **Monochrome stacks**: load S, H and O as separate mono files (from any camera or
  telescope); each line is recognised from its file name (`- H`, `_OIII`, `/SII` …).
- **Three-plane files** with S, H and O in one file.
- **Broadband colour (RGB)** stacks, with their own colour-preserving workflow.
- **HaRGB**: an Hα stack blended into the red of an RGB image.
- **TIFF** as well as FITS, at full float precision; mono files stay mono.
- **Drag and drop several files** at once; they are added to what is already loaded.
- Steps that do not apply to your data are greyed out (with a note why) and skipped
  automatically, e.g. Generate S, H, O for separate mono lines or colour calibration for
  narrowband.

### New tools and steps

- **Colour calibration (new step 5)**: spectrophotometric colour calibration (SPCC) of
  broadband stacks against Gaia DR3, green cast removal before the stretch, and Hα into RGB.
- **Built-in background extraction**: automatic, editable samples on empty sky, with S, H and
  O labels showing where a sample sits on nebulosity; GraXpert 4 (sample-free) and SyQon
  DeepGradient as alternatives.
- **HyperMetric stretch** for broadband colour (after VeraLux HyperMetric Stretch):
  Ready-to-use and Scientific modes, sensor profiles, Log D with automatic calculation,
  Protect b, star core recovery, colour strategy, linear expansion and adaptive anchor.
- **Per-line stretch** (S, H, O each their own settings, or linked) with **highlight
  protection** based on the Generalised Hyperbolic Stretch and a Highlight ceiling, plus a
  **Background contrast** slider.
- **Green Cast Removal (SCNR)**: a new Processing tool with a live preview.
- **Large scale** contrast in Local Contrast & Texture, to shape big, faint dark nebulae.
- **Selection tools** for Curves, Vector Color Grading and Local Contrast & Texture:
  rectangle, ellipse, custom outline (closes itself with a smooth curve) and Magic Fill
  (click or drag across areas of similar colour, with a tolerance), with feather, invert and
  an Outside dimmer while you work. A selection combines with each tool's own masks: Range
  Limiting and Colour Range in Curves, the picked colour or automatic mask in Vector Color
  Grading, and Shadow Authority and Large scale in Local Contrast & Texture. Show mask (M)
  shows the combined result.
- **More external tools**: GraXpert deconvolution and denoising, SyQon Studio (Parallax,
  Prism, Axiom) and StarNet2, next to RC-Astro's tools and SyQon Starless.
- **Crop** also removes the coloured fringes where the stacked frames do not overlap.

### Better results and a smoother interface

- **Match Reference** now works for broadband images and gets much closer in colour and
  contrast: curves fitted to the reference's tone and colour distribution, a score that
  compares contrast and colour strength (not only the average colour), noise judged against
  the reference's own grain, darker and better-defined dark nebulae, and a detailed log of
  every step it tried.
- **Live LRGB combination**, a **Before/After** view for star removal, and Processing tools
  you can **reorder by dragging**.
- **Display** switches to None by itself once the data is stretched; **Live stretch**
  (space bar) previews the stretch on earlier steps.
- Overlay scrollbars, so zooming in from Fit no longer makes the image jump.
- Help that follows the step and tool you are working on, more ⓘ explanations, and text that
  no longer gets cut off.
- Projects from 1.0 open and are migrated automatically.

The full list is in the app under **Settings → Version changelist**.

## Features

- **Guided 14-step workflow**: every step shows before/after, can be re-run, and keeps its
  result so you can go back without waiting again. Press Esc to stop anything.
- **Narrowband and broadband**: SHO and HOO from dual-band, mono or three-plane stacks,
  bicolour from Hα+OIII alone, natural-colour RGB and HaRGB.
- **Background extraction against a sky survey**: each line compared with a survey of the same
  field (NSNS, Finkbeiner's Hα map or DSS2), so faint nebulosity is kept; or GraXpert, SyQon
  DeepGradient or the built-in sample method.
- **Processing tools**: NarrowbandNormalization (palettes and line balance), Curves,
  Vector Color Grading, Local Contrast & Texture, Green Cast Removal, Noise Reduction and
  Retouch, each step undoable, with selections, a clipping preview and a vector scope.
- **Fast, smooth preview**: the full image on the graphics chip, Fit and zoom in one view, the
  sky position under the pointer.
- **Match Reference**: picks tool settings that give your image the look of a reference
  image of the same object (for example from AstroBin).
- **Star composer**: plate solving against Gaia DR3, true star colours (Gaia catalogue or
  Planck Star Color Mapping), star stretch, reduction and blending.
- **Signature builder**: designed signatures (optionally with a small local AI model that
  runs on your Mac) or your own signature from a file, draggable into place.
- **Social Media**: caption from the FITS header (object, integration time, subs, date,
  equipment), images sized for posting, and posting pages for Facebook (and groups),
  Instagram, Reddit, X, Threads, Bluesky, Mastodon, AstroBin and Flickr. Nothing is ever
  posted automatically: you check and press Post yourself.
- **Beginner friendly**: an ⓘ next to every setting explains what it does and what changes
  before → after, plus a searchable glossary of technical terms.

## Requirements

- macOS 13 Ventura or later, on Apple Silicon or Intel (universal app)
- Optional, for some steps: separately installed programs (not included, see
  [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)). Background extraction also works with
  Nebulist's built-in tool.
  - [GraXpert](https://graxpert.com) (free) — background extraction, deconvolution, noise reduction
  - [RC-Astro](https://www.rc-astro.com) BlurXTerminator, NoiseXTerminator, StarXTerminator
    (commercial) — deconvolution, noise reduction, star removal
  - [SyQon Studio](https://syqon.eu) (free app; some models licensed) — DeepGradient, Parallax,
    Prism and Axiom for background, deconvolution, noise and star removal
  - [StarNet2](https://starnetastro.com) (free) — star removal

  Each step lets you choose which of these to use; you need only one per step.

Set their locations in **Nebulist → Settings → External tools**.

## Install

1. [Download Nebulist](https://github.com/Telnoi/nebulist/releases/latest) — the
   `Nebulist-<version>-macOS-universal.tar.xz` file under *Assets* (a `.zip` may be offered too).
2. Double-click it in Finder: macOS unpacks **Nebulist.app** next to it.
3. Move **Nebulist.app** to your Applications folder.
4. The app is not notarised by Apple, so the first time macOS says it cannot verify the
   developer. Right-click (or Control-click) Nebulist.app → **Open** → **Open**. On macOS 15
   and later: open it once, then go to **System Settings → Privacy & Security** and click
   **Open Anyway**. Alternatively, in Terminal:
   `xattr -dr com.apple.quarantine /Applications/Nebulist.app`

## Build from source

Needs the Xcode Command Line Tools (`xcode-select --install`).

```sh
git clone https://github.com/Telnoi/nebulist.git
cd nebulist
bash build.sh            # universal app (Apple Silicon + Intel) in build/Nebulist.app
open build/Nebulist.app
```

`bash build.sh --native` builds only for the Mac you are on (faster); `bash build.sh --dev` is
the fastest rebuild for testing on your own Mac.
`bash build.sh --release` also makes the release downloads (`.tar.xz` and `.zip`) in `dist/`.

## Privacy

Your images stay on your computer. Nebulist only goes online for:

- Gaia DR3 star queries for plate solving, star colours and colour calibration (ESA Gaia Archive, CDS VizieR or
  the GAVO Data Center), unless you use a local PixInsight Gaia database;
- AstroBin searches in Match Reference, when you use them;
- sky survey cut-outs of your image's field (DSS2, Finkbeiner's Hα map, the Northern Sky
  Narrowband Survey) from CDS's hips2fits service, for the reference survey method of
  background extraction;
- a check for a newer release on GitHub, once a day (can be switched off in Settings);
- the optional one-time download of the local AI model (from GitHub and Hugging Face);
- the social media sites you open in step 14, where you sign in yourself. Nebulist never
  sees your passwords.

## Credits

Nebulist re-implements several tools of the **VeraLux** suite by **Riccardo Paterniti**
(Alchemy, Curves, Vectra, Revela, StarComposer, HyperMetric Stretch; GPL-3.0-or-later,
<https://gitlab.com/free-astro/siril-scripts>). It also follows methods from
NarrowbandNormalization by Bill Blanshan and Mike Cranfield, the Generalised Hyperbolic
Stretch by Mike Cranfield and Dave Payne, Planck Star Color Mapping by DrRaupach, Siril and
PixInsight, and uses Gaia DR3 data from ESA. The final colour adjustments in **Finaltouch** are adapted
from **PhotoCraft** by the ArtCraft Team (MIT), and the **star-chart signature** uses named-star and
constellation data from **d3-celestial** by Olaf Frohn (BSD-3-Clause). The complete list, with sources,
licences and the required acknowledgements, is in
**[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)** and in the app under
**Settings → About & credits**.

Nebulist is an independent project and is not affiliated with or endorsed by DWARFLAB,
Pleiades Astrophoto (PixInsight), RC-Astro, SyQon, ESA, Meta, Reddit or any other company
mentioned. All trademarks belong to their owners.

## Licence

Copyright © 2026 Bernd Zweverink

Nebulist is free software: you can redistribute it and/or modify it under the terms of the
GNU General Public License as published by the Free Software Foundation, either version 3 of
the License, or (at your option) any later version. It is distributed in the hope that it
will be useful, but **without any warranty**; without even the implied warranty of
merchantability or fitness for a particular purpose. See [LICENSE](LICENSE) for details.
