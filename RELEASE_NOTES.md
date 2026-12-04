## Nebulist {VERSION}

### ⬇️ [Download Nebulist for macOS](https://github.com/{REPO}/releases/download/v{VERSION}/Nebulist-{VERSION}-macOS-universal.tar.xz)

One universal app for every Mac with **macOS 13 Ventura or later**, on **Apple Silicon and Intel**.
The `.zip` under *Assets* contains the same app.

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
