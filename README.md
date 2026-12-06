# Nebulist

**Nebulist** is a free macOS app that takes narrowband stacks from a DWARFLAB Draco / Dwarf
smart telescope (SHO dual duo-band edition) all the way to a finished, signed image ready to
share, in 13 guided steps.

<p align="center"><em>Load stacks → Crop → Background extraction → Deconvolution → Noise reduction →
Stretch → Star removal → Generate S, H, O → LRGB combination → Processing → Star composer →
Signature builder → Social Media</em></p>

## Download

**[⬇️ Download Nebulist 1.1.0 for macOS](https://github.com/Telnoi/nebulist/releases/download/v1.1.0/Nebulist-1.1.0-macOS-universal.tar.xz)**
(3.6 MB, universal: Apple Silicon and Intel, macOS 13 Ventura or later)

All versions and release notes: **[Releases](https://github.com/Telnoi/nebulist/releases/latest)**

## Features

- **Guided 13-step workflow**: every step shows before/after, can be re-run, and keeps its
  result so you can go back without waiting again. Press Esc to stop anything.
- **SHO and HOO**: full three-line images from the SII+OIII and Hα+OIII stacks, or bicolour
  from the Hα+OIII stack only.
- **Processing tools**: NarrowbandNormalization (palettes and line balance), Curves,
  Vector Color Grading, Local Contrast & Texture, Noise Reduction, each step undoable.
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
- For some steps, separately installed programs (not included, see
  [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)):
  - [GraXpert](https://graxpert.com) (free) — background extraction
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

`bash build.sh --native` builds only for the Mac you are on (faster).
`bash build.sh --release` also makes the release downloads (`.tar.xz` and `.zip`) in `dist/`.

## Privacy

Your images stay on your computer. Nebulist only goes online for:

- Gaia DR3 star queries for plate solving and star colours (ESA Gaia Archive, CDS VizieR or
  the GAVO Data Center), unless you use a local PixInsight Gaia database;
- AstroBin searches in Match Reference, when you use them;
- the optional one-time download of the local AI model (from GitHub and Hugging Face);
- the social media sites you open in step 13, where you sign in yourself. Nebulist never
  sees your passwords.

## Credits

Nebulist re-implements several tools of the **VeraLux** suite by **Riccardo Paterniti**
(Alchemy, Curves, Vectra, Revela, StarComposer; GPL-3.0-or-later,
<https://gitlab.com/free-astro/siril-scripts>). It also follows methods from
NarrowbandNormalization by Bill Blanshan and Mike Cranfield, Planck Star Color Mapping by
DrRaupach, and PixInsight, and uses Gaia DR3 data from ESA. The complete list, with sources,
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
