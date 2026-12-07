// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import SwiftUI

// MARK: - Version changelist
//
// What changed in each version, shown in Settings → Version changelist (newest first).

struct ChangeRelease: Identifiable {
    let version: String
    let date: String
    let summary: String
    let groups: [(title: String, items: [String])]
    var id: String { version }
}

enum Changelog {
    static let releases: [ChangeRelease] = [
        ChangeRelease(
            version: "1.2.0", date: "December 2026",
            summary: "Changes compared with 1.1.0: Undo and Redo for every step in Processing, with a history to jump back to any step, a resizable settings panel, fixes in Curves, Vector Color Grading and Local Contrast & Texture, a calmer title bar, American spelling, and projects and recipes ready for the coming Windows version.",
            groups: [
                ("Processing", [
                    "Undo and Redo for the whole of Processing (⌘Z / ⇧⌘Z, and buttons above the preview): every applied step can be taken back and redone, separately from each tool window's own Undo.",
                    "History menu next to Undo and Redo: lists every step and jumps back (or forward) to any of them. The history is kept in memory in compressed form, so it stays fast without using much memory.",
                    "Recipes work with the new history: the steps of an automatic run can be undone one by one afterwards.",
                    "The settings panel of the tool windows can be made wider or narrower by dragging its edge. Labels wrap between words and never take more than two lines.",
                    "Local Contrast & Texture: Range Limiting responds much faster.",
                    "Curves: the curve editor keeps its shape when the window is made smaller.",
                    "Vector Color Grading: Link neighboring colors links and unlinks the vectors every time it is switched; the links are remembered until Reset, and Reset turns every option off and sets every value back.",
                    "The recipe menu is gray like the other controls and visible from the start.",
                ]),
                ("Interface", [
                    "The title bar has one color across its whole width, sidebar included, in a window and in full screen, without flickering.",
                    "The language and bug tracker buttons sit right after the name Nebulist; the stars and the version number stay on the right.",
                    "American spelling throughout the English interface.",
                ]),
                ("Projects and recipes", [
                    "Save Project opens in the folder of your stacks.",
                    "Projects and recipes use the same files as the coming Windows version, so they can be opened on either.",
                ]),
                ("Bug tracker", [
                    "The list of open and closed reports updates after you post a report, and Refresh always loads the latest list.",
                    "Sign in explains how to set up GitHub sign-in when it is not set up yet.",
                    "The Keychain is only asked for the sign-in when the bug tracker is used, not at every start.",
                ]),
                ("Windows (in development)", [
                    "Nebulist for Windows is in development, with the same image engine as the Mac app (results are identical), in a window of its own: the workflow, Processing with Undo, Redo and history, and the tool windows with live preview. It is not yet available as a download.",
                ]),
            ]
        ),
        ChangeRelease(
            version: "1.1.0", date: "December 2026",
            summary: "Changes compared with 1.0.0: any mix of stacks (not only Draco dual-band files), a new Colour calibration step, a colour-preserving stretch for broadband images, built-in background extraction, more external tools, and a much closer Match Reference.",
            groups: [
                ("Loading stacks", [
                    "Any mix of stacks: Draco dual-band files as before, separate mono stacks per line (S, H, O), three-plane S/H/O files, broadband RGB colour stacks, and RGB with an Hα stack (HaRGB).",
                    "TIFF stacks as well as FITS, read at full float precision; mono files stay mono.",
                    "Drag several files onto the sidebar or the preview: they are added to the loaded stacks instead of replacing them.",
                    "The line of a mono file is recognised from its name when it is clearly marked (for example “- H”, “_OIII”, “/SII”), not from random letters inside a word.",
                ]),
                ("Workflow", [
                    "14 steps instead of 13: Generate S, H, O now comes right after Crop, while the data is still linear, and Colour calibration is the new step 5.",
                    "Steps that do not apply to the loaded stacks are greyed out, with a note why, and are skipped by Next step and by Run (for example Generate S, H, O for separate mono lines, or Colour calibration for narrowband).",
                    "Star composer chooses Keep for broadband colour images.",
                    "Projects saved with 1.0 open as before; their steps are moved to the new numbering automatically.",
                    "Output folder: “Default output folder” with Show in Finder, and an “Alternative output folder…” button below it.",
                ]),
                ("Crop", [
                    "Also detects and crops the coloured fringes along the edges where the stacked frames do not overlap.",
                ]),
                ("Background extraction (step 4)", [
                    "Built-in sample-based background extraction: automatic samples on empty sky, editable by hand, with S, H and O labels showing on which line a sample sits on nebulosity.",
                    "Before/after updates while you place samples; Clear really shows the uncorrected image. When it is done, the step switches to the result and clears the samples.",
                    "GraXpert 4's sample-free extraction and SyQon DeepGradient as alternatives.",
                ]),
                ("Colour calibration (step 5, new)", [
                    "Spectrophotometric colour calibration (SPCC) of broadband colour stacks against Gaia DR3.",
                    "Green cast removal before the stretch.",
                    "Hα blended into the red of an RGB image (HaRGB), with adjustable strength.",
                ]),
                ("Deconvolution, noise reduction and star removal", [
                    "More tools to choose from: GraXpert deconvolution and denoising, SyQon Parallax, Prism and Axiom (through SyQon Studio) and StarNet2, next to RC-Astro's tools and SyQon Starless.",
                    "Star removal has a Before/After view.",
                ]),
                ("Stretch (step 8)", [
                    "Each line (S, H, O) can have its own stretch settings, or they can be linked. New installations start unlinked and fully automatic.",
                    "Highlight protection based on the Generalised Hyperbolic Stretch, with a Highlight ceiling, keeps the bright parts from blowing out in every line. Fixed: OIII turning black with protection on.",
                    "HyperMetric stretch for broadband colour images, after VeraLux HyperMetric Stretch: Ready-to-use and Scientific modes, sensor profiles, Log D with automatic calculation from the target background, Protect b, Star core recovery, Colour strategy, Linear expansion and Adaptive anchor. Narrowband images keep the adaptive stretch.",
                    "Background contrast slider to darken the sky between the nebulae.",
                ]),
                ("LRGB combination", [
                    "The preview updates live while you change the settings.",
                    "Chroma blur strength works as expected again.",
                ]),
                ("Processing (step 11)", [
                    "New tool: Green Cast Removal (SCNR), with a live preview.",
                    "Local Contrast & Texture: new Large scale setting that shapes large, faint dark nebulae.",
                    "Vector Color Grading: linked vectors. Picking a colour links the vectors that carry the colours around the spot (for example Blue and Magenta in a dark nebula); they act as one colour band with one set of sliders, one Spread, an automatic limit to the picked colour's family (so other colours such as orange gas stay untouched) and an optional saturation match. Link or unlink by hand with the chain button; the vector scope shows the band, its spread and its limits.",
                    "Vector Color Grading: Spread, Brightness and Contrast per colour.",
                    "Vector Color Grading: Tone protection (Shadows and Highlights) keeps Brightness and Contrast from crushing to black or burning to white, and Show clipping (C) marks the pixels that would.",
                    "Vector Color Grading: the vector scope floats over the preview; drag it by its bar and resize it by its corners.",
                    "Selection tools for Curves, Vector Color Grading and Local Contrast & Texture: rectangle, ellipse, custom outline (closes itself with a smooth curve) and Magic Fill (click or drag across areas of similar colour, with a tolerance), with feather, invert and an Outside dimmer while you work.",
                    "A selection combines with each tool's own masks: Range Limiting and Colour Range in Curves, the picked colour or automatic mask in Vector Color Grading, and Shadow Authority and Large scale in Local Contrast & Texture. Show mask (M) shows the combined result.",
                    "Drag the tools by their ≡ handle to put them in the order you like; the order is remembered.",
                    "More info buttons, among them Green Cast Removal, Large scale and Shadow Authority (and how the two relate).",
                ]),
                ("Match Reference", [
                    "Works with broadband colour images too (no NarrowbandNormalization there).",
                    "Gets much closer in colour and contrast: tone and colour curves fitted to the reference's distribution, green cast removal candidates, and a score that compares the spread of brightness and colour strength, not only the average colour.",
                    "Darker, better-defined dark nebulae: lanes darkened by a curve no longer count as lost detail, and lanes that are too light, too soft or too colourful are noticed.",
                    "Noise is judged against the reference's own grain, and the saturation limit follows the reference instead of a fixed value.",
                    "Final steps for large-scale contrast and neutral dark lanes.",
                    "Reference sets per object, with Clear reference set.",
                    "The log lists every palette and correction step it tried, with its score and why it was kept or rejected.",
                ]),
                ("Preview and interface", [
                    "Display switches to None on its own from the Stretch step on, where the images are no longer linear.",
                    "Live stretch falls back to the Noise reduction images when the Stretch step has not run yet; the space bar turns it on and off.",
                    "The help next to the preview follows the step and tool you are working on.",
                    "Scrollbars float over the image, so zooming in from Fit no longer makes the image jump; the image stays centred and the background no longer turns grey.",
                    "Menus show short names when closed, and text is no longer cut off in the settings, the file rows, the preview toolbar and the colour picker.",
                    "Log messages are also written to the terminal (and to run-log.txt when Nebulist is started from the build command).",
                ]),
                ("Building from source", [
                    "bash build.sh --dev: the fastest rebuild for testing on your own Mac.",
                ]),
            ]),
        ChangeRelease(
            version: "1.0.0", date: "December 2026",
            summary: "First release.",
            groups: []),
    ]
}

struct ChangelogView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                ForEach(Changelog.releases) { r in
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(LS("Version {0}", r.version)).font(.title3.weight(.semibold))
                            Text(r.date).foregroundStyle(.secondary)
                            if r.version == Credits.shortVersion {
                                Text(LS("this version"))
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.2)))
                            }
                        }
                        Text(LS(r.summary)).font(.callout).fixedSize(horizontal: false, vertical: true)
                        ForEach(r.groups, id: \.title) { g in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(LS(g.title).uppercased()).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                ForEach(g.items, id: \.self) { item in
                                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                                        Text("•").foregroundStyle(.secondary)
                                        Text(LS(item)).font(.callout).fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                        }
                    }
                    .textSelection(.enabled)
                    if r.id != Changelog.releases.last?.id { Divider() }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
    }
}
