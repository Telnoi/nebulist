## Nebulist

One universal app for every Mac with **macOS 13 Ventura or later**, on **Apple Silicon and Intel**.

### Install

1. Download `Nebulist-…-macOS-universal.zip` below and unzip it.
2. Move **Nebulist.app** to your Applications folder.
3. The app is not notarised by Apple. The first time, right-click Nebulist.app → **Open** → **Open**.
   On macOS 15 and later: open it once, then **System Settings → Privacy & Security → Open Anyway**.
   Or in Terminal: `xattr -dr com.apple.quarantine /Applications/Nebulist.app`

Some steps use separately installed programs (GraXpert, RC-Astro's tools or SyQon Starless);
see the README.

The `.sha256` file lets you check the download: `shasum -a 256 -c Nebulist-…-macOS-universal.zip.sha256`

### Credits

Nebulist re-implements tools of the VeraLux suite by Riccardo Paterniti (GPL-3.0-or-later) and
follows methods of NarrowbandNormalization (Bill Blanshan, Mike Cranfield), Planck Star Color
Mapping (DrRaupach) and PixInsight; it uses ESA Gaia DR3 data. Full list with sources and
licences: THIRD_PARTY_NOTICES.md, and in the app under Settings → About & credits.

Licence: GNU GPL v3.0 or later. Source code: this repository.
