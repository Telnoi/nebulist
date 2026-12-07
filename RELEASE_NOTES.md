## Nebulist {VERSION}

### ⬇️ [Download Nebulist for macOS](https://github.com/{REPO}/releases/download/v{VERSION}/Nebulist-{VERSION}-macOS-universal.tar.xz)

One universal app for every Mac with **macOS 13 Ventura or later**, on **Apple Silicon and Intel**.
The `.zip` under *Assets* contains the same app.

### What's new in 1.2.0

- **Undo and Redo for all of Processing** (⌘Z / ⇧⌘Z, and buttons above the preview), separate
  from each tool window's own Undo, with a **history menu** to jump back or forward to any step.
  Kept in memory in compressed form: fast, without a large memory overhead. Works with recipes.
- **Resizable settings panel** in the tool windows; labels wrap between words, at most two lines.
- **Fixes:** faster Range Limiting in Local Contrast & Texture; the Curves window no longer breaks
  when made smaller; Vector Color Grading's *Link neighboring colors* links and unlinks reliably,
  and Reset resets every option and value.
- **Interface:** one-color title bar (window and full screen, no flicker), language and bug tracker
  buttons next to the name, American spelling, and a visible gray recipe menu.
- **Projects:** Save Project opens in the folder of your stacks; projects and recipes use the same
  files as the coming Windows version.
- **Bug tracker:** the list refreshes after posting; sign-in explains its setup; the Keychain is
  only asked when the bug tracker is used.
- **In development:** Nebulist for Windows, with the same image engine (identical results). Not yet
  available as a download.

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
