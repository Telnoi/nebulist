// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import SwiftUI

// MARK: - Glossary
//
// Plain-language explanations of the technical terms used in the app. They are listed under
// Settings → Glossary, and every ⓘ pop-up adds the short explanation of the terms its text uses.

struct GlossaryTerm: Identifiable, Hashable {
    let name: String
    /// Other words in help texts that refer to this term (matched as whole words, case-insensitive).
    let aliases: [String]
    /// One sentence, shown under ⓘ pop-ups.
    let short: String
    /// The fuller explanation in the Glossary.
    let long: String
    let group: String
    var id: String { name }
}

enum Glossary {
    static let groups = ["Basics", "Light and colour", "Processing", "Stars and calibration", "Files and tools"]

    static let terms: [GlossaryTerm] = [
        // Basics
        .init(name: "Sub", aliases: ["subs", "sub-exposure", "sub-exposures", "frames", "frame"],
              short: "One single exposure taken by the telescope, for example 15 seconds long.",
              long: "A sub (sub-exposure or frame) is one single photo taken by the telescope. One sub is faint and noisy; hundreds of them are combined (stacked) into one clean image.",
              group: "Basics"),
        .init(name: "Stack", aliases: ["stacks", "stacked", "stacking"],
              short: "Many subs averaged into one image, which lowers the noise.",
              long: "Stacking lines up and averages many subs. Random noise averages out while the real signal stays, so the stack is much cleaner than any single sub. Draco delivers its stacks as FITS files; these are what you load in step 1.\n\nBefore → after: grainy single frame → smooth, deep image.",
              group: "Basics"),
        .init(name: "Integration time", aliases: ["integration"],
              short: "The total exposure time of all subs together (number of subs × length of one sub).",
              long: "The total exposure time of all subs together, for example 300 subs × 15 s = 1 h 15 min. More integration time means less noise and fainter detail. It is the number astrophotographers usually mention with their images.",
              group: "Basics"),
        .init(name: "Linear", aliases: ["linear data", "linear image"],
              short: "The image straight from the stack: pixel values proportional to the light received. It looks almost black on screen.",
              long: "Linear data is the image straight from the stack: a pixel that received twice as much light has a value twice as high. Almost all of the nebula sits in the darkest few percent of the range, so on screen a linear image looks nearly black. Some tools (background extraction, deconvolution, noise reduction) work best, or only work correctly, on linear data, which is why they come before the stretch.\n\nThe app shows linear images with a temporary display stretch so you can see them; the files themselves are not changed by that.",
              group: "Basics"),
        .init(name: "Stretch", aliases: ["stretched", "stretches", "stretching", "non-linear", "display stretch"],
              short: "Brightening the dark linear image so the faint nebula becomes visible, while bright parts are not burnt out.",
              long: "A stretch brightens the dark linear image non-linearly: faint values are lifted a lot, bright values only a little. This makes the faint nebula visible without burning out the bright core and stars. After the stretch the image is ‘non-linear’.\n\nBefore → after: an almost black frame with a few stars → a visible nebula on a dark grey sky.",
              group: "Basics"),
        .init(name: "Noise", aliases: ["noisy", "grain"],
              short: "Random grain and speckles in the image, strongest in the faint parts.",
              long: "Noise is the random grain in an image: pixels that are a bit too bright or too dark by chance. It is most visible in the dark background and faint nebula. More integration time lowers it; noise reduction hides it, but too much makes the image look smeared or plastic.",
              group: "Basics"),
        .init(name: "Signal", aliases: ["signal-to-noise", "snr"],
              short: "The real light from the object, as opposed to noise.",
              long: "Signal is the real light from the object. The signal-to-noise ratio (SNR) says how much it stands out above the noise: high SNR is clean and detailed, low SNR is grainy. Bright areas have high SNR, the faint outskirts low SNR.",
              group: "Basics"),
        .init(name: "Background", aliases: ["sky background", "background sky"],
              short: "The ‘empty’ dark sky between nebula and stars.",
              long: "The background is the dark sky between the nebula and the stars. Ideally it is even, dark grey and neutral (no colour cast). Light pollution, moonlight and vignetting make it uneven; that is what background extraction removes.",
              group: "Basics"),
        .init(name: "Gradient", aliases: ["gradients"],
              short: "An uneven brightness or colour across the background, such as one corner brighter or orange from street lights.",
              long: "A gradient is a slow change in brightness or colour across the background: one side brighter from the moon or a town, an orange glow from street lights, or darker corners (vignetting). Stretching makes gradients much stronger, so they are removed while the data is still linear.\n\nBefore → after: sky that fades from bright orange to dark → an even, neutral sky.",
              group: "Basics"),
        .init(name: "Vignetting", aliases: [],
              short: "Darker corners caused by the optics.",
              long: "Vignetting is the darkening of the image corners caused by the telescope optics. It is a multiplicative gradient, which is why ‘Division’ suits it best in background extraction.",
              group: "Basics"),
        .init(name: "Light pollution", aliases: [],
              short: "Glow of artificial light in the sky that brightens and tints the background.",
              long: "Glow of artificial light (streets, towns) scattered in the air. It brightens the background and tints it, often orange or green, and usually forms a gradient. Narrowband filters block most of it; background extraction removes the rest.",
              group: "Basics"),
        .init(name: "Crop", aliases: ["cropping", "cropped"],
              short: "Cutting away the edges of the image.",
              long: "Cropping cuts away the edges of the image. In this app it removes the ragged, noisy stacking edges, where fewer subs overlap because the telescope moved slightly between them (dithering, field rotation).",
              group: "Basics"),
        .init(name: "Dithering", aliases: ["dither"],
              short: "Moving the telescope a tiny bit between subs, which reduces patterns but leaves ragged edges in the stack.",
              long: "Moving the telescope a few pixels between subs. It stops fixed sensor patterns from building up in the stack, but the edges of the stack then hold fewer subs and look ragged and noisy, so they are cropped.",
              group: "Basics"),

        // Light and colour
        .init(name: "Narrowband", aliases: ["narrowband filter", "duo-band", "dual-band", "bandpass"],
              short: "Filters that only let through the light of a few gases (Hα, OIII, SII), blocking light pollution.",
              long: "Narrowband filters let through only a very narrow slice of colour: the light emitted by specific gases in a nebula (Hα, OIII, SII). Almost all light pollution and moonlight is blocked. The Draco SHO edition uses two duo-band filters: one for SII + OIII and one for Hα + OIII.",
              group: "Light and colour"),
        .init(name: "Hα", aliases: ["h-alpha", "halpha", "hydrogen-alpha"],
              short: "Deep red light from hydrogen gas; usually the brightest and sharpest signal.",
              long: "Hydrogen-alpha (Hα, 656.3 nm) is deep red light emitted by hydrogen gas. It is the strongest signal in most emission nebulae and usually the sharpest and least noisy, which is why it is often used for the brightness (luminance) of the image. In the app it is called H.",
              group: "Light and colour"),
        .init(name: "OIII", aliases: ["o3", "oxygen"],
              short: "Blue-green light from doubly ionised oxygen.",
              long: "OIII (500.7 nm) is blue-green (teal) light emitted by doubly ionised oxygen, usually in the hotter inner parts of a nebula. In the app it is called O. It is fainter than Hα, so it is often boosted.",
              group: "Light and colour"),
        .init(name: "SII", aliases: ["s2", "sulphur", "sulfur"],
              short: "Deep red light from ionised sulphur; usually the faintest of the three.",
              long: "SII (671.6 nm) is deep red light emitted by ionised sulphur, often on the edges of a nebula. In the app it is called S. It is usually the faintest and noisiest of the three lines, and gives the golden tones in the SHO palette.",
              group: "Light and colour"),
        .init(name: "SHO", aliases: ["hubble palette"],
              short: "The ‘Hubble palette’: SII shown as red, Hα as green, OIII as blue.",
              long: "SHO (the Hubble palette) maps the three gases to colours: SII → red, Hα → green, OIII → blue. The raw result is very green because Hα is strongest, so the green is usually removed or turned into gold, giving the familiar gold-and-blue look.",
              group: "Light and colour"),
        .init(name: "HOO", aliases: ["bicolour", "bicolor", "ho only"],
              short: "A two-colour image from Hα (red) and OIII (blue-green), for when there is no SII.",
              long: "HOO (bicolour) uses only Hα and OIII: Hα becomes red, OIII green and blue. It gives natural-looking red and teal nebulae and is used when only the Hα + OIII stack is available (‘HO only’).",
              group: "Light and colour"),
        .init(name: "Palette", aliases: ["palettes"],
              short: "The rule for which gas becomes which colour.",
              long: "A palette is the rule that turns the three gas images into red, green and blue, for example SHO (Hubble), HOO or a ‘foraxx’ blend. It decides most of the overall colour look.",
              group: "Light and colour"),
        .init(name: "Channel", aliases: ["channels", "colour channel", "color channel"],
              short: "One of the red, green or blue layers of a colour image.",
              long: "A colour image consists of three grey layers: red, green and blue. Each is a channel. Looking at one channel on its own shows how strong that colour is everywhere.",
              group: "Light and colour"),
        .init(name: "Hue", aliases: ["hues", "colour wheel", "color wheel"],
              short: "Which colour something is (red, yellow, green, …), as an angle on the colour wheel.",
              long: "Hue is which colour something is, measured as an angle on the colour wheel: 0° red, 60° yellow, 120° green, 180° cyan, 240° blue, 300° magenta. Turning the hue moves a colour to its neighbour, for example orange toward red.",
              group: "Light and colour"),
        .init(name: "Saturation", aliases: ["saturated", "saturate"],
              short: "How strong a colour is: from grey (0) to vivid.",
              long: "Saturation is how strong or pure a colour is. Zero saturation is grey; high saturation is vivid. Too much makes colours look garish and shows colour noise.\n\nBefore → after (more saturation): pale golden gas → deep gold.",
              group: "Light and colour"),
        .init(name: "Luminance", aliases: ["lightness", "brightness channel", "l = h"],
              short: "The brightness of a pixel, without its colour.",
              long: "Luminance is the brightness of a pixel, separate from its colour. Changing only the luminance alters contrast and detail without shifting colours. The eye sees detail mostly in luminance, so a sharp, clean luminance makes the whole image look sharp.",
              group: "Light and colour"),
        .init(name: "Chrominance", aliases: ["chroma", "colour noise", "color noise"],
              short: "The colour part of the image, apart from the brightness.",
              long: "Chrominance (chroma) is the colour information of an image, separate from the brightness. Colour noise lives here: blotches of random colour. Smoothing only the chrominance removes those blotches without blurring detail, because detail is in the luminance.",
              group: "Light and colour"),
        .init(name: "Colour cast", aliases: ["colour casts", "color cast", "cast", "tint"],
              short: "An overall tint over the image, for example everything slightly green.",
              long: "A colour cast is a tint over the whole image or the background, for example everything slightly green or magenta. A neutral background is grey with no cast.",
              group: "Light and colour"),
        .init(name: "SCNR", aliases: [],
              short: "A simple way to remove a green cast by limiting green.",
              long: "SCNR (Subtractive Chromatic Noise Reduction) removes green by making sure no pixel is greener than the average of its red and blue. In SHO images it turns the dominant green into gold and neutral tones.\n\nBefore → after: green nebula → gold and blue nebula.",
              group: "Light and colour"),

        // Processing
        .init(name: "Deconvolution", aliases: ["deconvolve", "blurxterminator", "blurx"],
              short: "Sharpening that undoes the blur of the atmosphere and optics, making stars smaller and detail crisper.",
              long: "Every star and every detail is smeared a little by the air, the optics and tracking: a star becomes a small disk instead of a point. Deconvolution measures that blur (from the star shapes, the PSF) and mathematically reverses it. In this app it is done by RC-Astro's BlurXTerminator, on the linear data.\n\nBefore → after: soft, slightly egg-shaped stars and fuzzy filaments → smaller, round stars and crisper filaments. Too strong can create dark rings around stars or a ‘crunchy’ look.",
              group: "Processing"),
        .init(name: "PSF", aliases: ["point spread function", "star shape", "star shapes"],
              short: "The shape a single point of light gets in your image, i.e. how blurred and round your stars are.",
              long: "The point spread function (PSF) is the shape a perfect point of light gets in your image after passing through air and optics. Small and round is good; large or elongated (from wind or tracking errors) means blur. Deconvolution uses it to sharpen.",
              group: "Processing"),
        .init(name: "Noise reduction", aliases: ["denoise", "noisexterminator", "noisex"],
              short: "Smoothing away grain while trying to keep real detail.",
              long: "Noise reduction smooths away the random grain. Modern AI tools such as NoiseXTerminator tell noise and detail apart well, but too much still makes the image look waxy or ‘plastic’.\n\nBefore → after: grainy background and faint gas → smooth background, cleaner faint gas.",
              group: "Processing"),
        .init(name: "Background extraction", aliases: ["graxpert", "background model"],
              short: "Removing gradients so the sky background is even.",
              long: "Background extraction models the uneven glow across the sky (the gradient) and removes it. GraXpert does this with an AI model. It is done on linear data, before stretching, because the stretch would make gradients much stronger.\n\nBefore → after: brighter corner or orange haze → an even background.",
              group: "Processing"),
        .init(name: "Black point", aliases: ["shadow point", "black level"],
              short: "The brightness that becomes pure black; everything darker is clipped.",
              long: "The black point is the brightness that is shown as pure black. Raising it darkens the background and adds contrast, but every pixel below it becomes black and its detail is lost (clipped).",
              group: "Processing"),
        .init(name: "Clipping", aliases: ["clipped", "clips", "clip", "burn out", "burnt out"],
              short: "Pixels pushed to pure black or pure white, where all detail is lost.",
              long: "Clipping happens when pixels are pushed beyond pure black or pure white: they all get the same value and their detail is gone for good. A little clipping of the darkest background is often fine; clipping the nebula or star cores is not.",
              group: "Processing"),
        .init(name: "Shadows, midtones, highlights", aliases: ["shadows", "midtones", "highlights", "highlight"],
              short: "The dark, middle and bright parts of the brightness range.",
              long: "The brightness range divided in three: shadows (background and faint gas), midtones (most of the nebula) and highlights (bright core and stars). Many tools let you change one of these without the others.",
              group: "Processing"),
        .init(name: "Curves", aliases: ["curve", "tone curve"],
              short: "A graph that maps input brightness to output brightness; bending it changes contrast or colour.",
              long: "A curve maps every input brightness (horizontal) to an output brightness (vertical). A straight diagonal changes nothing. Lifting the middle brightens the midtones; an S-shape adds contrast. Curves for one colour channel shift colour balance.",
              group: "Processing"),
        .init(name: "Mask", aliases: ["masks", "masked", "masking", "range limiting", "range mask"],
              short: "A black-and-white map that limits where an adjustment is applied (white = applied, black = untouched).",
              long: "A mask is a grey map over the image: where it is white the adjustment is fully applied, where it is black nothing changes, and grey applies it partly. Masks let you change, for example, only the faint gas or only the orange areas.",
              group: "Processing"),
        .init(name: "Feather", aliases: ["feathered", "soft edge"],
              short: "A soft edge on a mask, so the adjustment fades out instead of stopping abruptly.",
              long: "Feathering makes the edge of a mask soft: the adjustment fades out gradually instead of stopping at a hard line. Without it you can see where the adjustment ends.",
              group: "Processing"),
        .init(name: "Local contrast", aliases: ["texture", "structure"],
              short: "Contrast between nearby areas, which brings out filaments and depth.",
              long: "Local contrast is the difference between neighbouring areas rather than the whole image. Raising it makes filaments, edges and the 3D ‘volume’ of a nebula stand out without changing the overall brightness. Too much creates halos and lifts noise.",
              group: "Processing"),
        .init(name: "Starless", aliases: ["star removal", "starxterminator", "starx", "syqon"],
              short: "The image with the stars removed, so the nebula can be processed without affecting the stars.",
              long: "Star removal tools (StarXTerminator, SyQon Starless) separate the image into a starless nebula and a stars-only layer. The nebula can then be stretched and coloured hard without bloating the stars; the stars are processed gently and added back at the end.",
              group: "Processing"),
        .init(name: "Halo", aliases: ["halos", "ringing", "dark rings"],
              short: "A bright or dark ring around stars or edges, usually a processing artefact.",
              long: "A halo is a bright or dark ring around a star or along an edge. It is usually a sign of too much sharpening, local contrast or deconvolution.",
              group: "Processing"),
        .init(name: "Sigma", aliases: ["σ", "mad", "×mad", "noise units"],
              short: "A measure of how much the background noise varies; used as a unit (‘2σ below the background’).",
              long: "Sigma (σ) and MAD are statistical measures of how much the background noise jumps around. Settings in noise units adapt to your image: ‘2σ below the background’ means two noise widths darker than the typical sky, whatever its absolute value. For a blur, σ is the blur radius in pixels.",
              group: "Processing"),
        .init(name: "Blend mode", aliases: ["blend modes", "screen mode"],
              short: "The way two layers are combined, for example stars on top of the nebula.",
              long: "A blend mode is how one layer is put on another. ‘Screen’ only brightens, like adding light, so stars sit naturally on the nebula without dark edges. Other modes are brighter or more subtle.",
              group: "Processing"),
        .init(name: "Recipe", aliases: ["recipes"],
              short: "A saved set of settings for all steps, to repeat the same look on another image.",
              long: "A recipe stores the settings of the workflow and the processing tools, so the same treatment can be applied automatically to another image of the same kind.",
              group: "Processing"),

        // Stars and calibration
        .init(name: "Plate solving", aliases: ["plate solve", "plate solved", "astrometry"],
              short: "Working out exactly which part of the sky the image shows by matching its star pattern with a catalogue.",
              long: "Plate solving recognises the star pattern in your image and works out exactly which part of the sky it shows, at what scale and rotation. The app needs it to look up each star in the Gaia catalogue for accurate star colours.",
              group: "Stars and calibration"),
        .init(name: "Gaia", aliases: ["gaia dr3", "dr3", "dr3/sp", "gaia catalogue", "gaia catalog"],
              short: "The European space telescope's catalogue of more than a billion stars, with their positions and measured colours.",
              long: "Gaia is a space telescope of the European Space Agency that measured the position, brightness and colour of more than a billion stars (data release DR3). The app uses it to plate solve and to give stars their true colours. It can be read online or from PixInsight's offline database files (.xpsd); DR3/SP also contains each star's measured spectrum.",
              group: "Stars and calibration"),
        .init(name: "Colour calibration", aliases: ["spcc", "color calibration", "photometric colour calibration", "photometric"],
              short: "Correcting the colours so stars of a known type get their true colour.",
              long: "Colour calibration compares the stars in your image with their known colours from a catalogue and corrects the colour balance to match. SPCC (spectrophotometric colour calibration) uses the stars' measured spectra for the highest accuracy.",
              group: "Stars and calibration"),
        .init(name: "White reference", aliases: ["g2v", "average galaxy"],
              short: "Which kind of star (or galaxy) is shown as pure white after colour calibration.",
              long: "After colour calibration one kind of light is defined as white. A G2V star is a Sun-like star; an ‘average galaxy’ is the mixed light of many stars. Hotter stars then look blue and cooler ones orange.",
              group: "Stars and calibration"),
        .init(name: "Magnitude", aliases: ["g mag", "mag"],
              short: "Star brightness on a reversed scale: a larger number is fainter.",
              long: "Astronomers measure brightness in magnitudes, where a larger number means fainter: a magnitude 15 star is 100× fainter than a magnitude 10 star. G mag is the magnitude measured by Gaia.",
              group: "Stars and calibration"),
        .init(name: "Chromatic aberration", aliases: ["colour fringes", "color fringes", "fringes", "fringing"],
              short: "Coloured edges around stars caused by optics or by colours not lining up.",
              long: "Coloured fringes around stars, often blue on one side and red on the other, caused by the optics or by colour channels that do not line up perfectly.",
              group: "Stars and calibration"),
        .init(name: "Erosion", aliases: ["star reduction", "eroding"],
              short: "Shrinking stars by trimming their edges.",
              long: "Erosion shrinks stars by trimming a little from their edges. Smaller stars let the nebula stand out. Too much makes stars look like hard dots or leaves dark rings.",
              group: "Stars and calibration"),

        // Files and tools
        .init(name: "FITS", aliases: ["fits header", "header"],
              short: "The standard file format for astronomical images, with a text ‘header’ that records how it was taken.",
              long: "FITS is the standard file format for astronomical images. It stores the pixel data at full precision plus a header: text lines with the object, exposure time, number of subs, date, telescope and so on. The app reads the header for the social-media caption and writes a HISTORY line to every file it saves.",
              group: "Files and tools"),
        .init(name: "16-bit TIFF", aliases: ["tiff", "16-bit"],
              short: "A high-quality image file that keeps 65,536 brightness levels per colour; good for further editing.",
              long: "TIFF is an image format that can keep 16 bits per colour (65,536 levels instead of the 256 of a JPEG). It keeps smooth gradients when you edit further in another program. JPEG is smaller and suits the web.",
              group: "Files and tools"),
        .init(name: "Command-line tool", aliases: ["command-line tools", "command-line program"],
              short: "A program without its own window that this app starts in the background.",
              long: "Some steps use external programs (GraXpert, RC-Astro's tools, SyQon Starless). This app starts them in the background, so it needs to know where their program file is: that is the path in Settings → Tools.",
              group: "Files and tools"),
        .init(name: "RC-Astro", aliases: ["rc-astro", "rc astro"],
              short: "The maker of BlurXTerminator (deconvolution), NoiseXTerminator (noise reduction) and StarXTerminator (star removal).",
              long: "RC-Astro (Russell Croman) makes three AI tools used here: BlurXTerminator for deconvolution, NoiseXTerminator for noise reduction and StarXTerminator for star removal. They need their own licence and are run through the rc-astro command-line program.",
              group: "Files and tools"),
        .init(name: "Work files", aliases: ["work folder", "cache", "intermediate results"],
              short: "The intermediate result of every workflow step, kept so you can go back without recomputing.",
              long: "Every step saves its result as a work file. Going back to an earlier step, comparing before and after, and continuing later all use them. They take a few GB per image and can be deleted once you have your final image.",
              group: "Files and tools"),
        .init(name: "AstroBin", aliases: [],
              short: "The largest website for sharing astrophotos, with the equipment and processing details of each image.",
              long: "AstroBin is the largest community website for astrophotography. Match Reference can search it for images of the same object to use as a colour and contrast reference.",
              group: "Files and tools"),
        .init(name: "Local AI model", aliases: ["llama.cpp", "llama-server", "neural network", "qwen"],
              short: "A small language model that runs on this Mac, without internet, to design signatures.",
              long: "A small open neural network (a language model) that runs entirely on your Mac with the llama.cpp engine. The Signature builder uses it to turn a description such as ‘elegant gold handwriting’ into signature designs. Nothing is sent to the internet after the one-time download.",
              group: "Files and tools"),
    ]

    private static let index: [(term: GlossaryTerm, regex: NSRegularExpression)] = terms.compactMap { t -> (term: GlossaryTerm, regex: NSRegularExpression)? in
        let words = ([t.name] + t.aliases).map { NSRegularExpression.escapedPattern(for: $0) }
        // whole words; ‘σ’ and similar symbols have no word boundary, so look at the neighbours instead
        let pattern = "(?<![\\p{L}\\p{N}])(" + words.joined(separator: "|") + ")(?![\\p{L}\\p{N}])"
        guard let r = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        return (term: t, regex: r)
    }

    /// Everyday words that are explained only when there is room after the more technical terms.
    private static let everyday: Set<String> = ["Background", "Noise", "Signal", "Sub", "Channel", "Hue",
                                                "Saturation", "Crop", "Shadows, midtones, highlights"]

    /// The terms a help text uses, the technical ones first, each group in the order they appear
    /// (at most `limit`). `skip` leaves out the term the text itself explains.
    static func terms(in text: String, skip: String? = nil, limit: Int = 4) -> [GlossaryTerm] {
        let ns = text as NSString
        let own = skip.map { HelpTexts.normalise($0) }
        var found: [(Int, Int, GlossaryTerm)] = []
        for entry in index {
            let t = entry.term, r = entry.regex
            if let own, HelpTexts.normalise(t.name) == own || t.aliases.contains(where: { HelpTexts.normalise($0) == own }) { continue }
            if let m = r.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) {
                found.append((everyday.contains(t.name) ? 1 : 0, m.range.location, t))
            }
        }
        return found.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.prefix(limit).map(\.2)
    }
}

/// Settings → Glossary: every term, grouped and searchable.
struct GlossaryView: View {
    @State private var search = ""

    private var filtered: [GlossaryTerm] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return Glossary.terms }
        return Glossary.terms.filter {
            $0.name.lowercased().contains(q) || $0.aliases.contains { $0.lowercased().contains(q) }
                || $0.long.lowercased().contains(q)
                || LS($0.name).lowercased().contains(q) || LS($0.long).lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(LS("Search a term, e.g. deconvolution"), text: $search)
                    .textFieldStyle(.plain)
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.secondary.opacity(0.25)))
            .padding([.horizontal, .top], 20)
            .padding(.bottom, 10)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(Glossary.groups, id: \.self) { g in
                        let items = filtered.filter { $0.group == g }
                        if !items.isEmpty {
                            Text(LS(g).uppercased())
                                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                .padding(.top, 4)
                            ForEach(items) { t in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(LS(t.name)).font(.headline)
                                    Text(LS(t.long))
                                        .font(.callout)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                    }
                    if filtered.isEmpty {
                        Text(LS("No term matches “{0}”.", search)).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
        }
    }
}
