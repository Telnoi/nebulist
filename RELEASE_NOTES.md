## Nebulist {VERSION}

> ⚠️ **Beta / pre-release.** This build is for testing. New features — built-in stacking and the
> Smart telescope *Control* category especially — are still being refined and may change or have
> rough edges. Please report issues.

### ⬇️ [Download Nebulist for macOS](https://github.com/{REPO}/releases/download/v{VERSION}/Nebulist-{VERSION}-macOS-universal.tar.xz)

One universal app for every Mac with **macOS 13 Ventura or later**, on **Apple Silicon and Intel**.
The `.zip` under *Assets* contains the same app.

### Fixed since beta.1

- **Star composer** now works on narrowband (S/H/O) projects: it no longer fails to extract the stars
  when the star-removal tool wrote a 3-channel starless for a mono line, and it rebuilds the per-line
  stretched (Step 8) image it needs when a saved project had left it out, so reopened projects recover too.

### New in 1.5

- **Built-in stacking:** Nebulist now calibrates and integrates your raw sub-frames itself. Point it
  at a folder of light frames (with optional bias, darks, flats and flat-darks) and it debayers,
  registers on the stars, rejects outliers (Winsorized sigma, Median/MAD or sigma), weights the frames
  (inverse sky variance, or stellar signal and sharpness) and integrates, with a live preview. You can
  still load stacks made elsewhere.
- **2× drizzle without the disk blow-up:** drizzle is rendered in tiles ("buckets"), reprojecting each
  sub from its native-resolution frame on the fly, so the upscaled sub-frames are never written to
  disk — scratch space stays at native resolution (about **4× less** than staging a drizzled sequence)
  and memory stays bounded (~128 MB) however many subs or however large the mosaic.
- **Sub-frame inspector:** score every light frame, exclude the worst by eye or with a quality cutoff,
  and see what will be kept before you stack.
- **Finaltouch**, a new Processing tool for final colour: vibrance, brightness and contrast, and colour
  balance (temperature, tint, saturation, and shadows / midtones / highlights). Adapted from PhotoCraft.
- **Color LUT**, a new Processing tool: apply a 3D `.cube` colour grade at an adjustable strength, with
  a drag-and-drop library of your own presets.
- **Star-chart signature:** a new signature style that draws deep-sky objects, named stars and
  constellation lines over your image, with Constellation and Line ornaments.
- A unified progress-and-cancel overlay across every image view, and many fixes.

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
Mike Cranfield), the Generalised Hyperbolic Stretch (Mike Cranfield, Dave Payne), Planck Star Color
Mapping (DrRaupach), Siril and PixInsight; it uses ESA Gaia DR3 data. Finaltouch adapts RGB
adjustments from [PhotoCraft](https://github.com/storytold/photocraft) (MIT), and the star-chart
signature uses sky data from [d3-celestial](https://github.com/ofrohn/d3-celestial) (BSD-3-Clause).
Full list with sources and licences: [THIRD_PARTY_NOTICES.md](https://github.com/{REPO}/blob/main/THIRD_PARTY_NOTICES.md),
and in the app under Settings → About & credits.

Licence: GNU GPL v3.0 or later. Source code: this repository.
