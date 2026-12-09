// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import SwiftUI

// MARK: - Info buttons
//
// A small ⓘ next to a setting; clicking it shows a plain-language description. The texts live in
// `HelpTexts`, looked up by the setting's label, so every place that shows the same setting explains it
// the same way. A setting can also pass its own text.

struct InfoButton: View {
    let text: String
    @State private var shown = false
    /// Opened by a click: stays open until clicked again or dismissed (hover alone closes on leaving).
    @State private var pinned = false
    @State private var hoverTask: Task<Void, Never>?

    var body: some View {
        Button {
            pinned.toggle()
            shown = pinned
        } label: {
            Image(systemName: "info.circle")
                .foregroundStyle(shown ? Color.accentColor : Color.secondary)
                .imageScale(.medium)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(LS("Information"))
        // Hover opens it almost at once (the system tooltip waits about a second).
        .onHover { inside in
            hoverTask?.cancel()
            hoverTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: inside ? 120_000_000 : 250_000_000)
                guard !Task.isCancelled else { return }
                if inside { shown = true } else if !pinned { shown = false }
            }
        }
        .popover(isPresented: Binding(get: { shown }, set: { shown = $0; if !$0 { pinned = false } }),
                 arrowEdge: .trailing) {
            InfoPopoverContent(text: text)
        }
    }
}

/// The text of an ⓘ, then the short meaning of the technical terms it uses.
struct InfoPopoverContent: View {
    let text: String

    var body: some View {
        // the terms are found in the English text (the glossary's names and aliases are English)
        let terms = Glossary.terms(in: GermanTexts.english(for: text))
        VStack(alignment: .leading, spacing: 10) {
                Text(LS(text))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                if !terms.isEmpty {
                    Divider()
                    Text(LS("Terms used")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(terms) { t in
                        (Text(LS(t.name)).fontWeight(.semibold) + Text(" – " + LS(t.short)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button(LS("More in the Glossary…")) { openSettings(.glossary) }
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
        .frame(width: 360, alignment: .leading)
        .padding(14)
        .textSelection(.enabled)
        // a popover opened from a section header inherits its one-line, header styling: undo that
        .lineLimit(nil)
        .textCase(nil)
    }
}

extension View {
    /// The view with an ⓘ after it (and the text as tooltip). Nothing is added when there is no text.
    @ViewBuilder func info(_ text: String?) -> some View {
        if let text, !text.isEmpty {
            HStack(spacing: 6) {
                self
                InfoButton(text: text)
            }
        } else {
            self
        }
    }

    /// The ⓘ with the description stored for `key` (see `HelpTexts`).
    func info(key: String) -> some View { info(HelpTexts.lookup(key)) }
}

/// Toggle with an ⓘ (text looked up by its title unless given).
struct IToggle: View {
    let title: String
    let isOn: Binding<Bool>
    var infoText: String?
    init(_ title: String, isOn: Binding<Bool>, info: String? = nil) {
        self.title = title; self.isOn = isOn; self.infoText = info
    }
    var body: some View {
        Toggle(LS(title), isOn: isOn).info(infoText ?? HelpTexts.lookup(title))
    }
}

/// Picker with an ⓘ.
struct IPicker<V: Hashable, Content: View>: View {
    let title: String
    let selection: Binding<V>
    var infoText: String?
    let content: Content
    init(_ title: String, selection: Binding<V>, info: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title; self.selection = selection; self.infoText = info; self.content = content()
    }
    var body: some View {
        Picker(LS(title), selection: selection) { content }.info(infoText ?? HelpTexts.lookup(title))
    }
}

/// A menu whose closed button shows a short name for the choice, while the open menu lists the full
/// names (with a tick at the chosen one): long names never get cut off in a narrow settings column.
struct CompactPicker<V: Hashable>: View {
    let title: String
    let selection: Binding<V>
    let options: [V]
    let short: (V) -> String
    let full: (V) -> String
    var infoText: String?

    init(_ title: String, selection: Binding<V>, options: [V], short: @escaping (V) -> String,
         full: @escaping (V) -> String, info: String? = nil) {
        self.title = title; self.selection = selection; self.options = options
        self.short = short; self.full = full; self.infoText = info
    }

    var body: some View {
        LabeledContent {
            Menu {
                ForEach(options, id: \.self) { (o: V) in
                    Button {
                        selection.wrappedValue = o
                    } label: {
                        if o == selection.wrappedValue {
                            Label(LS(full(o)), systemImage: "checkmark")
                        } else {
                            Text(LS(full(o)))
                        }
                    }
                }
            } label: {
                Text(LS(short(selection.wrappedValue)))
            }
            .fixedSize()
            .help(LS(full(selection.wrappedValue)))
        } label: {
            Text(LS(title))
        }
        .info(infoText ?? HelpTexts.lookup(title))
    }
}

/// Text field with an ⓘ.
struct ITextField: View {
    let title: String
    let text: Binding<String>
    var vertical = false
    var infoText: String?
    init(_ title: String, text: Binding<String>, info: String? = nil) {
        self.title = title; self.text = text; self.infoText = info
    }
    init(_ title: String, text: Binding<String>, axis: Axis, info: String? = nil) {
        self.title = title; self.text = text; self.vertical = axis == .vertical; self.infoText = info
    }
    var body: some View {
        Group {
            if vertical { TextField(LS(title), text: text, axis: .vertical) } else { TextField(LS(title), text: text) }
        }
        .info(infoText ?? HelpTexts.lookup(title))
    }
}

// MARK: - Texts

enum HelpTexts {
    /// "Shadow point:", "Shadow Point" and "shadow point" all find the same text.
    static func normalise(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces).lowercased()
        while t.hasSuffix(":") || t.hasSuffix("…") { t.removeLast() }
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// The help text for a label, in the interface language. The label may be the English one or its
    /// German translation (texts are looked up by their English labels).
    static func lookup(_ label: String) -> String? {
        if let t = englishLookup(label) { return LS(t) }
        let en = GermanTexts.english(for: label)
        if en != label, let t = englishLookup(en) { return LS(t) }
        // a German label: its English one
        if let k = germanLabels[normalise(label)], let t = englishLookup(k) { return LS(t) }
        if let colon = label.firstIndex(of: ":"), let k = germanLabels[normalise(String(label[..<colon]))],
           let t = englishLookup(k) { return LS(t) }
        return nil
    }

    /// The German translation of every label (normalised) → its English label.
    private static let germanLabels: [String: String] = {
        var d: [String: String] = [:]
        for (k, _) in entries {
            if let g = GermanTexts.table[k] { d[normalise(g)] = k }
            // labels are often shown with a colon or a value ("Correction passes: 3")
            if let g = GermanTexts.table[k + ":"] { d[normalise(g)] = k }
        }
        return d
    }()

    private static func englishLookup(_ label: String) -> String? {
        let k = normalise(label)
        guard !k.isEmpty else { return nil }
        if let t = table[k] { return t }
        // labels with a value in them, e.g. "Detection margin: 12 px" or "Correction passes: 3"
        if let colon = label.firstIndex(of: ":") { return table[normalise(String(label[..<colon]))] }
        return nil
    }

    private static let table: [String: String] = {
        var d: [String: String] = [:]
        for (k, v) in entries { d[normalise(k)] = v }
        return d
    }()

    private static let entries: [(String, String)] = [
        // Selection toolbar (Curves, Vector Color Grading, Local Contrast & Texture)
        ("Selection", "Limits the tool to part of the image. Pick a tool in the bar above the preview:\n• Rectangle / Ellipse: drag across the area.\n• Custom: draw around the area. Let go anywhere: the outline closes itself with a smooth curve back to where you started.\n• Magic Fill: click a spot; everything connected to it with a similar colour is selected. Hold the button and drag across areas to take them too. Tolerance sets how similar (higher = a larger area).\n• Pointer: no selection tool, so clicks go to the tool again (for example the colour picker).\n\nShift + drag or click adds to the selection; Control (or Option) + drag or click cuts out of it. Without either, a new drawing starts a new selection. The selection stays when you switch between the selection tools. Arming the colour picker hides it (it still applies); choosing a selection tool shows it again.\n\nFeather softens the edge (% of the image's shorter side), so the adjustment fades out instead of stopping at a hard line. Invert selects everything except the area. Outside sets how visible the image stays outside the selection while you work (remembered for all tools; it does not change the result).\n\nThe selection combines with the tool's own mask: in Curves it narrows range limiting and the colour range, in Vector Color Grading the picked colour or automatic mask (or it is the mask on its own), and in Local Contrast & Texture the Shadow Authority mask. Show mask (M) shows the combined result.\n\nBefore → after: the whole image changes → only the selected area changes, with a soft transition.\n\nRemove it with Esc, the Remove button, or a plain click outside the selection (not with Magic Fill, where a plain click starts a new selection). Zooming and panning keep working with a selection; the outline follows the image."),
        // Workflow steps
        ("step: Load stacks", "Reads your stacks and checks them. Any mix works: a Draco file (SO + HO), a single dual-band colour stack, a file with S, H and O planes, or mono Hα, OIII and SII stacks. Stacks from different files are aligned to the Hα stack on their stars, and the data is checked to be linear (not yet stretched).\n\nNothing else is changed: the preview shows the linear data with a temporary display stretch, so it looks brighter than the file really is."),
        ("step: Crop", "Cuts off the ragged, noisy borders of the stacks, where fewer subs overlap because the telescope moved slightly between frames.\n\nBefore → after: thin bright or noisy bands and odd colours along the edges → clean edges. Without this, the edges confuse background extraction and the stretch."),
        ("step: Background extraction", "Removes gradients caused by light pollution, the moon or vignetting, with GraXpert (AI or sample-free), SyQon DeepGradient or the built-in sample-based method.\n\nBefore → after: one side or corner brighter, or an orange/green haze → an even, neutral sky background. Done before the stretch, because stretching would make gradients far stronger."),
        ("step: Colour calibration", "Gives a broadband colour image its true colours. The image is plate solved and Gaia DR3 stars, whose colours are known, are measured in red, green and blue; the channels are scaled so that the chosen white reference comes out white.\n\nBefore → after: a colour cast from the camera, filter or sky → natural star and galaxy colours. Only for broadband colour (RGB, HaRGB); greyed out for narrowband, whose colours are a palette (its stars are calibrated in the Star composer)."),
        ("step: Deconvolution", "Sharpens the image by undoing the blur of the air and optics (deconvolution), with RC-Astro's BlurXTerminator, GraXpert's AI or SyQon Parallax. It also corrects stars that are slightly egg-shaped.\n\nBefore → after: soft, slightly bloated stars and fuzzy filaments → smaller, rounder stars and crisper nebula detail. It must run on linear data, before the stretch."),
        ("step: Noise reduction", "Removes grain while the data is still linear, with RC-Astro's NoiseXTerminator, GraXpert's AI or SyQon Prism.\n\nBefore → after: a grainy, speckled background and faint gas → a smoother background, with the nebula's detail kept. Too strong looks waxy."),
        ("step: Stretch", "Turns the dark linear image into a visible one by brightening the faint parts much more than the bright parts.\n\nBefore → after: an almost black frame with a few stars → the nebula clearly visible on a dark grey sky. You choose how bright the sky becomes."),
        ("step: Star removal", "Separates the stars from the nebula, giving a starless image and a stars-only layer.\n\nBefore → after: nebula with stars → the same nebula with the stars gone (small smudges where big stars were are normal). The nebula is processed on its own; the stars come back in Star composer."),
        ("step: Generate S, H, O", "Takes the lines out of the stacks while the data is still linear: one grey image per gas, S (SII, sulphur), H (Hα, hydrogen) and O (OIII, oxygen). From a colour stack the red pixels give Hα or SII, green and blue give OIII; a line measured in more than one stack is matched in scale and averaged by noise.\n\nBefore → after: colour, three-plane or mono stacks → one linear image per line. Every later step works on these lines, so all kinds of input take the same path."),
        ("step: LRGB combination", "Combines the lines into one colour image: SHO with all three, HOO without SII, or a grey image with one line, optionally with Hα as the brightness.\n\nBefore → after: grey line images → one colour image. It usually still looks very green; Processing fixes that."),
        ("step: Processing", "Gives the starless image its final look: palette, colour balance, curves, detail and noise. Each tool is a separate step you can undo, or Match Reference can choose the settings from a reference image.\n\nBefore → after: a flat, often green image → the finished colours and contrast."),
        ("step: Star composer", "Colours, stretches and shrinks the stars and puts them back on the processed nebula.\n\nBefore → after: starless nebula plus a raw star layer → the final image with natural-looking stars."),
        ("step: Social Media", "Prepares your finished image for posting: a caption with the object, integration time, number of subs, date and equipment from the FITS header, images sized for social media, and for each of your channels (Facebook and its groups, Instagram, Reddit, AstroBin …) a button that opens the page to post on and fills in the caption and images (in the Nebulist browser) or copies the caption and shows the images in Finder (in your own browser). You always press Post yourself."),
        ("step: Signature builder", "Adds your signature to the finished image: designed from a description of the style you want, or taken from a file with your own signature. You can drag it into place."),

        // Sidebar and viewer
        ("Workflow", "The palette follows from the lines you have: S, H and O give SHO (gold and blue), H and O give HOO (red hydrogen, teal oxygen), one line gives a grey image."),
        ("Run through", "Runs every step automatically from the start up to and including this one, one after another, with the current settings. Processing and Star composer use the loaded recipe, if any.\n\nPress Esc to stop at any moment."),
        ("Image", "Which result of this step is shown in the preview, for example the SO or the HO stack."),
        ("Side by side", "Shows the stacks or lines next to each other instead of one at a time, so you can compare them."),
        ("Link views", "Keeps both images at the same zoom and position: pan or zoom one and the other follows."),
        ("Live combination", "Shows the LRGB combination of the starless lines with the current settings while you change them, before you run the step. The saved result is made only when you run the step. Off: the result of the last run. Press the space bar to switch it on or off."),
        ("Live stretch", "Shows the effect of the stretch sliders on the preview while you move them, before you run the step. The saved result is made only when you run the step. Off: the unstretched images from Noise reduction (the input of this step), where the Display method applies, for comparing the stretch with the linear data. Press the space bar to switch it on or off."),
        ("Display", "How the image is shown on screen (the file itself is not changed).\n\nAuto: linear data (dark, straight from stacking) gets Siril's autostretch for display: black point 2.8 σ below the median, background at 0.25. It is linked (the same for all colour channels, true colours) when the channels' backgrounds agree, unlinked (each channel on its own) when they differ clearly, as in a dual-band stack or with a colour cast. Images that are already stretched are shown as they are.\nNone: the pixel values as they are. Autostretch (linked / unlinked): always apply it, in that form."),
        ("Channel", "Show all colours, or one colour channel on its own as a grey image. Useful to check each gas separately, for example whether the blue (OIII) channel is noisy."),

        // Crop
        ("Crop the stacking edges", "Removes the ragged borders where fewer subs overlap (because of dithering or field rotation).\n\nBefore → after: noisy, discoloured strips along the edges → clean edges. Leaving them in can spoil background extraction and the stretch."),
        ("Detection margin", "Extra pixels cut off inside the detected edges, as a safety margin.\n\nHigher: a slightly smaller image, but no thin noisy band left along the border. Lower: keeps more of the image."),
        ("Left", "Pixels cut off on this side. Leave all four at 0 to let the app detect the edges automatically when the step runs."),
        ("Top", "Pixels cut off on this side. Leave all four at 0 to let the app detect the edges automatically when the step runs."),
        ("Right", "Pixels cut off on this side. Leave all four at 0 to let the app detect the edges automatically when the step runs."),
        ("Bottom", "Pixels cut off on this side. Leave all four at 0 to let the app detect the edges automatically when the step runs."),
        ("Detect from", "With several stacks: which ones the ragged edges are measured on. ‘All stacks’ makes one crop that removes the edges of every stack together; they differ because each was dithered differently."),
        ("Find low-overlap band by noise", "Also searches the borders for the strip where fewer subs overlap: it looks noisier than it should for its brightness. That strip is cropped too.\n\nOn: a slightly tighter, cleaner crop. Off: only the obviously ragged edge is removed."),
        ("Also check each colour channel", "Looks for the noisy edge strip in red, green and blue separately. Stricter (may crop a bit more), but less reliable, as one channel on its own is noisier."),
        ("Min. frame coverage (%)", "Rows and columns made from fewer than this share of all subs are cropped.\n\nHigher: crops more, keeps only well-covered (cleaner) parts. Lower: keeps more of the image, including noisier edges."),
        ("Search depth", "How far in from each border the noise search looks for the low-overlap strip. Raise it if a noisy band remains further inside."),

        // Background
        ("Run GraXpert", "Removes gradients (light pollution, moon glow, vignetting) with GraXpert's AI background model.\n\nOn: an even sky. Off: the step is skipped, for example when your sky is already clean."),
        ("Smoothing", "How smooth the background model is.\n\nHigher: only broad, gentle gradients are removed; faint nebulosity is safe. Lower: also removes smaller blotches, but can take faint nebula with it (it then looks darker or patchy). Start in the middle."),
        ("Scale", "GraXpert sample-free: how large a structure must be to count as background (1–10).\n\nHigher: only broad gradients are modelled, so large faint nebulosity is safer. Lower: follows smaller, local gradients too, but can eat into extended nebula. Default 5."),
        ("Smoothness", "GraXpert sample-free: how smooth the fitted background surface is.\n\nHigher: a gentler model that ignores small bumps. Lower: the model follows the sky more closely, which can leave dark patches around objects. Default 1.0."),
        ("Structure protection", "GraXpert sample-free: keeps bright, extended objects (nebula, galaxy, dust) out of the background estimate, so they are not taken for gradient and subtracted.\n\nBefore → after: dark holes around the nebula → nebula kept, only the sky flattened. Leave on unless the frame is almost entirely nebula and the result looks uneven."),
        ("Protection threshold", "How far above the background a pixel must be to be protected (0–1). Lower protects fainter structure; too low protects the gradient itself. Default 0.05."),
        ("Protection amount", "How strongly protected areas are left out of the model (0 = not at all, 1 = completely). Default 0.5."),
        ("Simplified model", "GraXpert sample-free: fits a smooth polynomial (a simple tilted or curved plane) instead of a free surface.\n\nSafest for frames full of nebula, because a polynomial cannot follow the object. Turn off for complex, patchy gradients. Default on."),
        ("Polynomial degree", "Shape of the simplified model: 1 = a tilted plane (a one-sided gradient), 2 = one bend (e.g. vignetting), higher = more complex gradients but more risk of removing nebula. Default 1."),
        ("Down-sampling", "GraXpert sample-free works on a reduced copy (2×, 4× or 8× smaller) to be faster; the background is smooth, so little is lost. Default 4×."),
        ("Automatic background", "The background level after the stretch, chosen per line from its signal-to-noise: a strong Hα can be shown brighter, a noisy SII gets a somewhat darker background so its noise does not take over (0.10–0.22). Off: the target background below, for every line."),
        ("Automatic black point", "The black point per line, set so that at most about 0.05 % of the pixels become pure black: nothing of the nebula is lost and the background is not left grey. Off: the shadows clipping below (in σ below the median)."),
        ("Protect bright areas", "When the stretch would push the brightest nebulosity (the core of M42, M8, a bright H II region…) above the highlight ceiling, a generalised hyperbolic stretch is used instead of the plain curve: the background stays at the same level, but the curve is bent less towards white, so the core ends at the ceiling with its structure and colour intact. Worked out per line (or for linked lines together); stars are smoothed away first so they don't count. The log says where the brightest nebulosity ended up.\n\nThe price: some contrast in the mid-bright nebulosity, which is why it is only used where needed. Ordinary targets are stretched exactly as without it."),
        ("Highlight ceiling", "How bright the brightest nebulosity may become with “Protect bright areas”: 0.90 leaves a tenth of the range for the core's structure. Lower keeps more detail in bright cores but flattens the mid tones more; higher looks punchier but can crowd cores towards white. Stars can still go to white; that's normal."),
        ("Same samples for all lines", "One set of sample positions for every line, each of them empty sky in all lines; each line still gets its own background model, as gradients differ with wavelength.\n\nWhy: OIII often reaches beyond Hα, so a spot that is empty in Hα can still hold OIII. With shared positions, automatic placement keeps only spots that are empty in every line, and samples you place that sit on nebulosity in any line are marked orange. Turn off only to place different samples per line."),
        ("Sample placement", "Built-in background extraction: where the background is measured.\n\nAutomatic: a grid of small boxes is laid over the image; boxes on stars, on the empty border or on nebulosity are rejected, so only empty sky remains. Manual: you place the boxes yourself with “Place samples…” — best for frames full of nebula, where only you know which patches are truly sky.\n\n“Check samples…” shows the automatic ones and lets you preview the model and the result."),
        ("Samples per row", "Automatic placement: how many sample boxes across the width (the rows follow the image's shape). More samples follow complex gradients better; fewer are steadier. 15–25 suits most images."),
        ("Sample tolerance", "Automatic placement: how much brighter than the fitted background a sample may be and still count as sky.\n\nLower: stricter, rejects samples on faint nebulosity (safer for nebula-filled frames). Higher: keeps more samples, follows the gradient into brighter corners. Default 1.0."),
        ("Sample size", "Size of each sample box, as % of the image's shorter side. Each box is measured as the median of its pixels with stars rejected. Larger boxes are less noisy but fit between nebulae less easily."),
        ("Model", "Built-in background extraction: the surface fitted through the samples.\n\nSpline (thin-plate spline): a flexible, smooth surface that follows complex gradients (light domes, uneven moonlight). Polynomial: a simple tilted or curved plane — very safe for frames full of nebula, but cannot follow local gradients."),
        ("Background model", "The surface fitted through the samples.\n\nThin-plate spline: a flexible, smooth surface that follows complex gradients (light domes, uneven moonlight). Polynomial: a simple tilted or curved plane — very safe for frames full of nebula, but cannot follow local gradients."),
        ("Model smoothing", "Thin-plate spline: 0 = the surface passes exactly through every sample (also through their noise), 1 = very stiff, close to a plane.\n\nToo low: blotches and dark holes where a sample was slightly off. Too high: some gradient remains. Default 0.5."),
        ("Neutral background", "After the correction every colour channel gets the same background level, so the sky becomes neutral grey instead of keeping a colour cast. Turn off to keep the original background colour."),
        ("Correction", "How the gradient is removed.\n\nSubtraction (usual choice): for added light such as light pollution and moon glow. Division: for darkening such as vignetting (dark corners) or uneven flats."),
        ("AI model version (empty = latest)", "Which version of GraXpert's AI model to use. Leave empty for the newest installed one; enter a version number only to reproduce an older result exactly."),

        // rc-astro
        ("Run BlurXTerminator", "Sharpens the image by deconvolution with RC-Astro's BlurXTerminator: it undoes the blur of air and optics and makes stars rounder.\n\nOn: smaller, rounder stars and crisper detail. Off: the step is skipped and the image stays as it is."),
        ("Run NoiseXTerminator", "Reduces grain with RC-Astro's NoiseXTerminator on the linear data.\n\nOn: smoother background and faint gas. Off: the step is skipped (you can still reduce noise later in Processing)."),
        ("Extra command-line options", "Advanced: extra options passed to the tool exactly as typed, on top of the settings above. Leave empty unless you know which option you need; a wrong option makes the step fail."),
        ("Extra options", "Advanced: extra options passed to StarXTerminator exactly as typed. Leave empty unless you know which option you need."),

        // Stretch
        ("Target background", "How bright the sky background becomes after the stretch (0 = black, 1 = white).\n\nHigher (e.g. 0.25): brighter image, more faint gas visible, but also more visible noise and a greyer sky. Lower (e.g. 0.12): darker, more contrasty sky, faint outskirts may disappear. 0.15–0.25 is a common choice."),
        ("Shadows clipping (σ)", "Where pure black is set, measured in noise widths (σ) below the typical sky.\n\nCloser to 0: darker background and more contrast, but faint detail near the background turns black (clipped). Further from 0 (e.g. −3): a lighter, softer background that keeps everything."),
        ("Highlights", "Holds back the brightest parts so they do not burn out to white.\n\nLower: bright cores and stars are pulled down more and keep their detail. Higher: brighter, punchier highlights that may lose detail."),
        ("Link lines", "On: S, H and O get one curve worked out from all of them, so the lines keep the ratios they were recorded with; a weak line (usually OIII) then stays dark. Off: each line gets its own curve and its own settings (pick the line under the switch), so a weak line is brought up to show its structure. Off is the usual choice before a palette combination; the combination sets the colour balance."),
        ("Link channels", "On: red, green and blue are stretched by the same amount, so the colour balance stays as it is. Off: each channel is stretched on its own, which also removes a colour cast (the background becomes neutral grey), but can shift the nebula's colours."),

        // Star removal
        ("Method", "Which program does this step. Each gives a similar result in its own way; if one leaves smudges, halos or leftover detail, try another. A green check below means the program is installed; “Set up…” shows how to install it."),
        ("Device", "Where SyQon Starless runs: on the graphics chip (fast), on the CPU (slower, always works) or chosen automatically. Use CPU if the GPU version fails."),

        // PixelMath
        ("Green weight", "How much the colour camera's green pixels count when the OIII image is made.\n\nHigher: OIII leans more on green (the sensor has twice as many green pixels, so it is cleaner). Lower: leans more on blue."),
        ("Blue weight", "How much the colour camera's blue pixels count when the OIII image is made. Higher: OIII leans more on blue."),
        ("O from SO weight", "With “Prefer O from SO”: how much of the OIII comes from the SO stack versus the HO stack (both matched in scale first).\n\nHigher: cleaner OIII, because the HO stack's OIII contains some Hα light. Lower: uses more of the HO stack, useful when the SO stack is short or noisy. Default 0.8."),
        ("Combine OIII", "How the OIII measured in the SO and in the HO stack are combined. Prefer O from SO: fixed weights that favour the SO stack, whose OIII carries no Hα. By noise: weights 1/σ² from the measured noise — the most precise, but it ignores the Hα in the HO stack's OIII."),
        ("Weight green and blue by noise", "OIII from a colour stack: green and blue both record it. On: they are matched in scale, then averaged with weights from their measured noise (1/σ²), the statistically best combination. Off: the fixed green and blue weights below."),
        ("Recognising stacks", "Each stack is recognised from its header first (FILTER, FILTNAME, EXTNAME, BAYERPAT, and the names of common filters such as L-eXtreme), then from its file name. If neither says, the image itself is analysed:\n• only red carries nebula, green and blue hold just a small copy (sensor leakage) → one red line;\n• red has its own structure and green and blue share another → a red line plus OIII (dual-band);\n• all three follow each other → broadband RGB.\nWhether a red line is Hα or SII cannot be seen in one stack (656 and 672 nm fall on the same red pixels). With two dual-band stacks, the one with the brighter red (per second of exposure) is taken as Hα, as Hα is usually 3–10× brighter. Mono stacks without a name are compared with the colour stacks. Anything uncertain is marked “please check”; you can always correct it in the menu."),
        ("RGB broadband", "A colour stack taken without a narrowband filter (or with a broadband light-pollution filter). On its own it gives a natural-colour image (R, G, B stretched together, so the colours stay true). Next to narrowband stacks it gives the stars their natural colours in the Star composer, while the nebula comes from the narrowband lines."),
        ("Align the stacks on their stars", "Stacks from different files (or nights) rarely line up exactly. They are matched on their stars (shift, rotation, scale) and resampled onto the Hα stack (Lanczos-3, clamped so no dark rings appear). Stacks that already line up within 0.3 px are left untouched.\n\nMisaligned lines give coloured fringes on every star, so leave this on."),
        ("Linear data", "Background extraction, deconvolution, noise reduction and the stretch need linear data (straight from stacking, not yet brightened). When this step runs, each stack is checked: linear data has its background close to black, or, with light pollution or a pedestal, many noise levels above black. A stack whose background sits high and only a few noise levels above black has already been stretched; then those steps are skipped and “Treat as linear” appears to overrule the check."),
        ("Treat as linear", "The stacks look stretched (their background is well above black), so the steps that need linear data are skipped. Turn this on if your data is linear after all, and run Load stacks again."),
        ("O1 weight (from SO)", "How much of the OIII image comes from the SO stack (O1) versus the HO stack (O2).\n\nHigher: cleaner OIII, because the HO stack's OIII contains about 20% Hα light. Lower: uses more of the HO stack, useful when the SO stack is short or noisy."),

        // LRGB
        ("Use H as luminance (L = H)", "Uses the Hα image for the brightness of the combined image, with the colours from S, H and O.\n\nOn: sharper, cleaner detail, because Hα is usually the strongest signal. Off: brightness comes from all three lines together; OIII-rich areas may look brighter but noisier."),
        ("Chrominance noise reduction", "Smooths only the colour, not the brightness.\n\nBefore → after: blotches of random colour in the background and faint gas → even colour, with detail still sharp (detail lives in the brightness)."),
        ("Strength (blur σ)", "How strongly the colour is smoothed (blur radius in pixels).\n\nHigher: removes more colour blotches, but colours can bleed across fine edges (for example blue spilling into a red filament). Lower: crisper colour edges, more colour noise left."),
        ("Bright colours", "How colours are protected where the image is brightest, so they do not turn into white or a wrong hue.\n\nColour roll-off keeps the hue and gently lowers saturation near white; other options trade hue for brightness."),
        ("Shoulder knee", "Where the soft roll-off of the brightest areas begins.\n\nLower: more room for detail and colour in bright cores, but more of the highlights is compressed (slightly duller). Higher: brighter highlights, but the brightest parts may lose colour."),
        ("Output name", "The base name of the saved files, for example “<name>_final.fits”. Left empty (or at the old default “SHO”), the palette of your data is used: SHO, HOO, RGB…"),

        // Processing tools
        ("NarrowbandNormalization", "Builds the colour image from the S, H and O lines: palette (which gas becomes which colour), balance between the lines, green removal, black point and brightness. Most of the look of an SHO image is set here.\n\nBefore → after: a very green raw SHO image → the gold-and-blue Hubble look (or another palette)."),
        ("Curves", "Tone and colour curves: bend the line to change brightness and contrast, or the colour balance per channel. Can be limited to a brightness or colour range.\n\nExample: lifting the middle of the RGB curve → brighter midtones; an S-shape → more contrast."),
        ("Vector Color Grading", "Turns the hue and changes the saturation of six colour directions (red, yellow, green, cyan, blue, magenta) separately.\n\nExample: turn yellow toward red with more saturation → golden gas becomes deep orange-red, while the blue stays as it is."),
        ("Green Cast Removal", "Takes a green tint out of the image (SCNR: green is held to the average of red and blue), while other colours keep their hue. Almost nothing in deep sky is truly green, so a green tint is a cast: from a colour camera (twice as many green pixels), light pollution or a palette such as SHO.\n\nBefore → after: a greenish sky or greenish nebula → a neutral sky and the nebula's real colours. Too much on purpose-green palettes (Hubble SHO) takes away colour you wanted. In Match Reference, the amount that brings the image closest to the reference is chosen."),
        ("Local Contrast & Texture", "Brings out fine texture (filaments) and medium-scale structure (volume) in the nebula, without lifting the noise in the dark background.\n\nBefore → after: a flat nebula → more depth and crisper filaments. Too much gives halos and a crunchy look."),
        ("Retouch", "Repairs what star removal and earlier steps leave behind in the starless image, so that every change blends into the nebulosity around it: brightness and colour come from the surroundings, structure and grain from the nebulosity nearby.\n\n• Spot healing: click a spot (a residue, a hot pixel, a small blemish) and it is filled to match its surroundings. Brush sets its size.\n• Star halos: click a bright star's remaining glow. The glow's smooth light is taken away while the nebula's detail underneath stays, and only the damaged centre is filled. Halo strength, Largest halo and Halo edge tune it.\n• Content-aware fill: draw a selection with the tools above the preview and press Fill selection; the area is rebuilt from the nebulosity around it, never from stars.\n• Clone stamp: Option-click where to copy from, then click where to paint. Seamless bends the copy's brightness and colour to fit; the result shows under the pointer before you click.\n• Brushes (next to Magic Fill in the bar above the preview): Noise smoothing evens out grain and blotches while keeping edges, Colour blotches evens out mottled colour without touching brightness or detail, and Soften blurs away ghosts, ringing and seams. Paint by dragging; the bar shows each brush's settings.\n\nFill settings (the button at the right end of the bar) apply to all of these: the fill method, Thorough, Noise, Feather and Show mask (M), which shows in white what is changed.\n\nBefore → after: dark rings, bright leftovers and noisy or blotchy patches after star removal → smooth, continuous nebulosity. Use it on the starless image, before the stars are put back."),
        ("Brushes", "Painted by dragging over the preview. Pick a brush with the icons next to Magic Fill; the bar then shows its settings in place of the selection's, and choosing a selection tool brings those back. Esc puts the brush away.\n\n• Noise smoothing: an edge-aware smoother. Grain and blotches in flat areas are smoothed; edges and filaments that stand out above the noise are kept. Radius: how coarse the noise may be. Edges: how strictly structure is protected.\n• Colour blotches: only the colour is evened out (red, green or magenta mottling in the faint background); brightness and detail stay exactly as they are. Radius: how large the blotches may be. No effect on a mono image.\n• Soften: a plain soft blur, for what should simply blend away: star-removal ghosts, ringing from sharpening, seams. Radius: how strong.\n\nAll brushes: Size is the brush radius, Feather its soft edge (a share of the radius) and Strength how much one stroke changes; painting over a place again builds the effect up. The white ring shows the brush under the pointer. Each stroke can be taken back with Remove last.\n\nBefore → after: a noisy or colour-mottled patch that global noise reduction left behind → an even patch that matches its surroundings, with the nebula's structure intact."),
        ("Noise Reduction", "Runs NoiseXTerminator on the current (stretched) image. You can repeat it, for example after strong saturation made colour noise visible.\n\nBefore → after: grainy → smooth."),
        ("Match Reference", "Finds settings for the tools above that give your image the look of a reference image of the same object (for example from AstroBin), and applies them as normal steps you can undo or fine-tune."),
        ("Show original", "Shows the image as it was before this tool, so you can compare. Holding the space bar does the same while held."),
        ("Applied with this tool", "The adjustments made with this tool so far. Each one is a separate step: click to edit it, or remove it to undo just that step."),
        ("Domain", "Which property the curve changes:\nRGB/K – all colours together (brightness and contrast).\nRed / Green / Blue – one colour channel (colour balance).\nLuminance – brightness only; colours keep their hue.\nChrominance / Saturation – colour strength.\nA dot marks domains whose curve has been changed."),
        ("Curve Domain", "Which property the curve changes: RGB (overall brightness and contrast), one colour channel (colour balance), luminance (brightness only), or chroma/saturation (colour strength)."),
        ("Curve", "Drag the line to change the image. Horizontal is the brightness going in, vertical the brightness coming out; the straight diagonal changes nothing.\n\nPull a point up → those tones get brighter; down → darker. An S-shape adds contrast."),
        ("Luminance Range", "Limits the adjustment to pixels in a brightness range (a mask), for example only the faint gas or only the bright core. The ‘Show mask’ view shows which parts are affected."),
        ("Enable Range Limiting", "Applies the adjustment only to pixels within a brightness range, with a soft edge.\n\nExample: Min 0.1, Max 0.4 → only the faint outer gas changes; the bright core and dark background stay as they are."),
        ("Range Min", "The darkest brightness that is changed (0 = black). Raise it to protect the dark background."),
        ("Range Max", "The brightest brightness that is changed (1 = white). Lower it to protect bright cores and stars."),
        ("Feather", "Width of the soft transition at the edges of the range.\n\nHigher: the adjustment fades in gradually, no visible borders. Lower: a sharper cut-off, which can show as hard edges."),
        ("Show mask", "Shows the mask instead of the image: white = adjustment fully applied, black = untouched, grey = partly. Press M to switch it on and off."),
        ("Show mask (M)", "Shows the mask instead of the image: white = adjustment fully applied, black = untouched, grey = partly. Press M to switch it on and off."),
        ("Show protection mask", "Shows where the enhancement is applied (white) and where it is held back to protect the background and stars (black). Press M to switch it on and off."),
        ("Show protection mask (M)", "Shows where the enhancement is applied (white) and where it is held back to protect the background and stars (black). Press M to switch it on and off."),
        ("Colour Range", "Limits the adjustment to one range of colours (hues), whatever their brightness, for example only the golden areas."),
        ("Enable Colour Range", "Applies the adjustment only to one range of hues.\n\nExample: hue 30, width 40 → only orange-gold gas changes; blue OIII areas stay as they are."),
        ("Hue", "Centre of the selected colour range on the colour wheel: 0 = red, 30 = orange, 60 = yellow, 120 = green, 180 = cyan, 240 = blue, 300 = magenta."),
        ("Width", "How wide the selected colour range is, in degrees around the centre hue.\n\nWider: neighbouring colours are included too. Narrower: only colours very close to the chosen hue."),
        ("Hue Shift", "Turns this colour toward its neighbours on the colour wheel.\n\nExample: yellow with a negative shift → more orange/red; positive → more greenish."),
        ("Saturation", "Makes this colour stronger (positive) or paler (negative).\n\n+100 doubles its saturation, +500 makes it six times as strong, −100 makes it grey. Large values can show colour noise."),
        ("Automatic masking", "When you pick a spot in the preview, also limits the grading to the brightness of that area, so only similar parts of the nebula change.\n\nOn: click the dark nebula → only the dark nebula is graded. Off: all pixels of that colour are graded, whatever their brightness."),
        ("Protection (Neutrality Lock)", "Keeps grey and near-grey areas (background, faint noise) from being tinted by the grading."),
        ("Shadow Authority", "Keeps the dark background and its noise from being tinted or lifted.\n\nHigher: the background stays neutral and dark, even with strong grading. Lower: the grading also reaches the faintest gas, but may colour the noise."),
        ("Vector Scope", "The six colour directions you can grade. The highlighted one is the colour you picked; its hue and saturation sliders are below."),
        ("Enhancement", "How strongly fine and medium detail are brought out. Check with Show original (space bar) to keep it natural."),
        ("Texture", "Enhances fine, small-scale detail: thin filaments and sharp edges.\n\nHigher: crisper filaments; too much makes the image look gritty and lifts noise. 0 = unchanged."),
        ("Structure", "Enhances medium-scale contrast: the larger shapes and ‘volume’ of the nebula.\n\nHigher: more depth and 3D feel; too much gives dark halos around bright areas. 0 = unchanged."),
        ("Isolate Stars", "Detects the stars and leaves them out of the enhancement.\n\nOn: stars stay small and clean. Off: stars are sharpened too and may grow or get halos (in a starless image this hardly matters)."),

        // NBN
        ("Palette", "How the three gases are turned into red, green and blue.\n\nSHO (Hubble): SII red, Hα green, OIII blue — gold and blue after green removal. HOO: red hydrogen and teal oxygen. Other palettes give other looks. Ratio palette uses a colour table learned from a reference by Match Reference."),
        ("Lightness", "Where the brightness of the result comes from: the original image, one gas (Hα is usually the sharpest and cleanest), or a mix. Only the brightness changes; the colours stay.\n\nUsing Hα: crisper detail and less noise."),
        ("Blend mode", "How the green channel is mixed from the gases in palettes that create one. Different modes give more gold, more teal or more neutral tones."),
        ("Blend amount", "How strongly that green mix is applied. 0 = the plain palette; higher = more of the blended green."),
        ("SCNR", "Removes green by limiting green to the average of red and blue.\n\n1 = full removal: green turns gold or neutral, typical for the Hubble look. 0 = green stays. SHO images are usually far too green without it."),
        ("OIII boost", "How strong the blue-green oxygen (OIII) is compared to hydrogen.\n\nAbove 1: more and brighter blue/teal areas. Below 1: less blue, more gold. OIII is usually weaker, so a boost of 1.2–2 is common."),
        ("SII boost", "How strong the red-gold sulphur (SII) is compared to hydrogen.\n\nAbove 1: more and deeper gold/red tones. Below 1: less gold, more neutral. SII is usually the faintest line."),
        ("Shadow point", "Darkens the background by moving the black point.\n\n0: background unchanged. 1: black point at Hα's noise floor — a dark, clean sky, but the faintest gas may disappear."),
        ("Highlight reduction", "Above 1 pulls the brightest areas down so detail in the bright core comes back. 1 = unchanged."),
        ("Brightness", "Above 1 brightens the midtones (most of the nebula); below 1 darkens them. The black and white points stay where they are."),

        // Match Reference
        ("Reference", "The image whose look you want to match: a file of your own or one found on AstroBin. It should show the same object; only its colours and contrast are used, not its pixels."),
        ("Tools the match may use", "Which tools Match Reference is allowed to set. Fewer tools: a simpler, more predictable result. More tools: can get closer to the reference, but takes longer."),
        ("Proposal", "The result Match Reference suggests. Compare it with the reference, then apply it: it is added as normal tool steps you can still change or undo."),
        ("NarrowbandNormalization (palette and line balance)", "Lets the match choose the palette and the OIII / SII boosts. It rebuilds the colours from the S, H and O images, so it can also undo an earlier colour treatment."),
        ("Curves (tone)", "Lets the match adjust brightness and contrast with tone curves."),
        ("Vector Color Grading (hue and saturation)", "Lets the match turn and saturate individual colours, including colours the reference shows more of than your image (for example a redder orange)."),
        ("Local Contrast & Texture (detail)", "Lets the match add fine and medium detail to match how crisp the reference looks."),
        ("Colour balance per tone (red, green, blue curves)", "Lets the match use separate red, green and blue curves, so the colour balance can differ between shadows and highlights (for example a neutral background with warm bright gas)."),
        ("Masked corrections (shadows / midtones / highlights)", "Lets the match correct one brightness range or one colour at a time, with soft masks, where that brings the image closer."),
        ("Correction passes", "Each pass measures what is still different from the reference and adds another correction if it helps.\n\nMore passes: can get closer, but take longer and may overfit. 2–3 is usually enough."),
        ("Framing", "Show the comparison in your image's framing or in the reference's framing. For viewing only; it does not change the result."),
        ("Crop the reference to your framing", "Shows only the part of the reference that overlaps your image, turned and scaled to match it. For viewing only."),
        ("Linked", "Keeps the compared images at the same zoom and position."),
        ("Target (e.g. NGC 7000)", "The object to search for on AstroBin, by its catalogue name, for example NGC 7000 or M 42."),
        ("Filters / palette (e.g. SHO)", "Narrows the AstroBin search to images taken with these filters or in this palette, so the reference has a similar colour scheme."),

        // Tool choices (steps 4–9)
        ("Run background extraction", "Removes gradients (light pollution, moon glow, vignetting) with the chosen method.\n\nOn: an even sky. Off: the step is skipped, for example when your sky is already clean."),
        ("Run deconvolution", "Sharpens the linear image with the chosen method: smaller, rounder stars and crisper detail. Off: the step is skipped."),
        ("Run noise reduction", "Reduces grain on the linear image with the chosen method. Off: the step is skipped (you can still reduce noise later in Processing)."),
        ("Use the graphics chip (GPU)", "Lets GraXpert run its AI models on the graphics chip, which is much faster. Turn it off only if GraXpert fails or the Mac runs out of memory."),
        ("Deconvolve", "What GraXpert sharpens: the stars (rounder, smaller), the nebula (finer detail), or stars first and then the nebula."),
        ("Deconvolution strength", "How strongly the blur is undone.\n\nHigher: crisper detail and smaller stars, but too much gives a hard, ‘crunchy’ look or dark rings. 0.5 is the standard."),
        ("Image FWHM (seeing)", "How blurred your image is, as the star size in pixels (the seeing). Set it near your stars' real size: too small sharpens too little, too large creates artefacts."),
        ("Tiles at once", "How many image tiles GraXpert processes together. Higher is faster but needs more memory; lower it if GraXpert stops with an out-of-memory error. 4 is the standard."),
        ("Denoise strength", "How strongly GraXpert removes noise.\n\nHigher: smoother background and gas; too high looks waxy. 0.5 is the standard."),
        ("Parallax model", "Parallax Nano is free; Parallax is the full, licensed version with more control (the style choice)."),
        ("Style", "Parallax's look: Aesthetics favours a pleasing, smooth result; Classic stays closer to a traditional deconvolution."),
        ("Star correction", "Repairs star shapes: egg-shaped or slightly doubled stars become round."),
        ("Star reduction", "Makes the stars smaller already here. Usually better left off, as Star composer reduces stars later with more control."),
        ("Reduction level", "How much Parallax shrinks the stars, 0 to 10. Higher: smaller stars."),
        ("Deblur", "Parallax's deconvolution: undoes blur for crisper nebula detail."),
        ("Deblur strength", "How strongly Parallax deblurs, 0 to 1. Higher: crisper, but too much looks artificial. 0.5 is the standard."),
        ("Prism model", "Which SyQon noise reduction model: Essential (included) is gentle; Deep Advanced, Ultra and Max remove more noise and help with walking noise or very faint signal (licensed)."),
        ("Application", "How much of the noise-reduced result is used: 1 = all of it, 0.5 = halfway between the original and the result. Lower keeps a little natural grain."),
        ("Stride", "The step between the tiles StarNet works on. 256 is the standard the author recommends; smaller is slower and rarely better."),
        ("2× upsampling (tight stars)", "Runs StarNet at twice the resolution and scales back. Helps when stars are very small and tight; slower and needs more memory. Only in the current StarNet2."),
        ("Axiom model", "Axiom Mini is free; Axiom V4 is the licensed model, better at keeping small galaxies and fine nebula."),
        ("SyQon Studio", "SyQon's free app, which includes the command line (syqon-cli) Nebulist uses for DeepGradient, Parallax, Prism and Axiom. Sign in in SyQon Studio once; licensed models need the product in your SyQon account."),
        ("StarNet2", "Free star removal by Mikita Misiura (starnetastro.com). Point this to the starnet2 command-line program (or the older starnet++)."),

        // Star composer
        ("White reference", "Which kind of light counts as white after colour calibration: an ‘average galaxy’ (mixed starlight, slightly warmer) or a G2V (Sun-like) star. Hotter stars then look bluer, cooler ones more orange. Needs a successful plate solve."),
        ("Star colors", "How the stars get their colour:\nPlanck (PSCM) – from their own narrowband brightness, mapped to realistic star colours.\nCatalog (Gaia) – the true colour measured by the Gaia space telescope (most accurate).\nKeep – leave the colours as they are."),
        ("Protect bg (×MAD)", "Pixels this close to the background brightness (in noise units) keep a neutral colour.\n\nHigher: faint star edges and background noise stay grey, no coloured speckles. Lower: faint stars also get colour, but noise may be tinted."),
        ("Unphysical", "Spreads the star colours further apart than they really are, for a more colourful star field. Off keeps realistic colours."),
        ("Spread", "How far apart the star colours are spread when Unphysical is on. Higher: bluer blues and more orange oranges."),
        ("Amount", "Blend between each star's original colour (0) and its catalogue colour (1). Brightness is not changed.\n\nExample: 0.5 → halfway between."),
        ("Star growth", "How far around each star the new colour is applied.\n\nRaise it if star edges keep the old colour (a coloured rim). Lower it if neighbouring nebula gets tinted."),
        ("Sensitivity", "How faint a star can be and still be detected and recoloured.\n\nHigher: also fainter stars, but noise may be mistaken for stars. Lower: only clear stars."),
        ("Tolerance (px)", "The largest distance between a detected star and its catalogue position for them to count as the same star. Raise it if many stars stay unmatched; lower it in crowded fields."),
        ("Limit (G mag)", "The faintest Gaia star used (larger number = fainter).\n\nHigher: more stars get catalogue colours, but loading takes longer. Lower: only brighter stars."),
        ("Unmatched stars", "What happens to stars not found in the catalogue: keep their own colour, or give them the average colour of the field so none stand out."),
        ("Log D", "How strongly the star layer is stretched.\n\nHigher: brighter, larger stars. Lower: fainter, smaller stars that let the nebula dominate. ‘Match the image stretch’ makes them as bright as in the stretched image."),
        ("Hardness", "The shape of the stars after the stretch.\n\nLower: soft, gentle edges (more natural, slightly larger). Higher: hard, compact stars with sharp edges."),
        ("Color grip", "How well stars keep their colour when stretched.\n\n1: bright stars keep their colour instead of turning white. 0: each channel is stretched on its own; bright star cores tend to go white."),
        ("Shadow conv.", "Lets the faint outer edges of stars follow the per-channel stretch, so halos blend smoothly into the background instead of showing a coloured rim."),
        ("Reduction", "Makes stars smaller by trimming their edges (erosion).\n\n0 = unchanged; 1 = strongest. Smaller stars let the nebula stand out; too much makes them look like hard dots."),
        ("Healing", "Smooths coloured fringes (chromatic aberration) around the stars, such as a blue edge on one side and red on the other. 0 = off."),
        ("Blend", "How the stars are put back on the starless image. Screen (usual) adds them like light, without dark edges; other modes look brighter or more subtle."),

        // Signature builder
        ("Sign", "Which image gets the signature: the final image with stars from Star composer, the starless image from Processing, or Both. With Both the preview shows the version with stars, and saving writes two files: the one you name (with stars) and the same name with “_starless” added."),
        ("Your name", "The name the designs are made for. It is remembered for next time."),
        ("Second line", "An optional smaller line under the name, for example the object, palette and year."),
        ("Describe the style", "Describe the look you want in plain words, for example “elegant handwritten in gold with a small comet”. The designs follow this description."),
        ("Text", "The main text of the signature."),
        ("Font", "Typeface of the main text. Script fonts look handwritten; serif and sans-serif fonts look more formal."),
        ("Second-line font", "Typeface of the second line."),
        ("Italic", "Slanted letters (for fonts that have an italic style)."),
        ("Capitals", "Writes the text in capital letters."),
        ("Size (% of height)", "Height of the main text as a share of the image height, so the signature looks the same at any resolution. 2–4% is usually discreet."),
        ("Second line size", "Size of the second line relative to the main text."),
        ("Colour", "Colour of the text and ornament. White, silver or pale gold read best on a dark sky."),
        ("Opacity", "How solid the signature is. Lower: more see-through and discreet. Higher: more visible."),
        ("Glow", "A soft light around the letters, which keeps them readable over bright nebula."),
        ("Glow colour", "Colour of the glow."),
        ("Glow size", "How far the glow spreads around the letters. 1 = standard; higher: a wider, softer halo of light; lower: a tight glow close to the strokes. 0 switches the glow off."),
        ("Shadow size", "How large and soft the shadow under the signature is. 1 = standard; higher: a deeper, more blurred shadow that lifts the signature off bright nebula; lower: a small, crisp shadow. 0 switches the shadow off."),
        ("Rotation (°)", "Turns the signature: positive counter-clockwise, negative clockwise. You can also turn it with the round handle above its frame in the preview (hold ⇧ for 15° steps)."),
        ("Shadow", "A soft dark shadow under the letters, for readability over bright areas."),
        ("Letter spacing", "Extra space between the letters. Higher looks airier and more elegant."),
        ("Ornament", "A small decoration beside the name: a star, sparkle, comet, constellation, or a line between the two lines."),
        ("Position", "Corner or edge where the signature is placed. You can also drag it in the preview."),
        ("Margin (% of height)", "Distance from the image edges, as a share of the image height."),

        // Settings
        ("GraXpert", "The free program that removes gradients in step 4 (background extraction). Install it from graxpert.com, then point this path at the GraXpert program. Without it, the GraXpert methods of step 4 cannot run."),
        ("rc-astro", "RC-Astro's command-line program that runs BlurXTerminator (deconvolution, step 6), NoiseXTerminator (noise reduction, step 7 and Processing) and StarXTerminator (star removal, step 9). These are paid tools with their own licence. Without it, those steps can use the alternatives or be skipped."),
        ("SyQon Starless", "An alternative tool for star removal (step 9). Only needed if you choose SyQon Starless as the method there."),
        ("Work folder", "Where the intermediate results of every step are kept. These let you go back to an earlier step, compare before and after, and continue later without recomputing. Default: a “DracoSHO work” folder next to your image."),
        ("Clear cache", "Deletes all work files, temporary files and the online Gaia cache to free disk space (it shows how much and asks first). Your input stacks, final images and saved files are kept; steps will have to be run again."),
        ("Gaia catalog folder", "Optional: the folder with PixInsight's offline Gaia database files (.xpsd). With it, plate solving and star colour calibration work without internet and faster. Without it, the online Gaia services are used."),
        ("llama-server path", "Leave empty to use the downloaded llama.cpp engine, or Homebrew's (brew install llama.cpp) if you have it. Only enter a path if you want to use another llama-server, for example your own build."),
    ]
}
