// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation

// MARK: - Lines and input sources
//
// Every input file (or image inside a file) is a source. A source gives one or more emission lines:
// a dual-band colour stack gives its red line (Hα or SII) and OIII from green and blue, a three-plane
// file gives S, H and O, a mono file one line. From "Generate S, H, O" (right after Crop, still linear)
// the workflow works on the lines only, so every kind of input takes the same path.

enum Line: String, Codable, CaseIterable, Identifiable, Comparable {
    case S, H, O
    /// Broadband channels of an RGB stack (natural colour; used for the stars next to narrowband data).
    case R, G, B
    var id: String { rawValue }
    var name: String {
        switch self {
        case .S: return "SII"
        case .H: return "Hα"
        case .O: return "OIII"
        case .R: return "Red"
        case .G: return "Green"
        case .B: return "Blue"
        }
    }
    var isBroadband: Bool { self == .R || self == .G || self == .B }
    private var order: Int {
        switch self {
        case .S: return 0
        case .H: return 1
        case .O: return 2
        case .R: return 3
        case .G: return 4
        case .B: return 5
        }
    }
    static func < (a: Line, b: Line) -> Bool { a.order < b.order }
}

enum SourceKind: String, Codable, CaseIterable, Identifiable {
    case ho = "Dual-band colour, Hα + OIII (HO)"
    case so = "Dual-band colour, SII + OIII (SO)"
    case hColour = "Colour, Hα only"
    case sColour = "Colour, SII only"
    case rgb = "Broadband colour (RGB)"
    case sho = "Three planes: S, H, O"
    case hos = "Three planes: H, O, S"
    case monoH = "Mono Hα"
    case monoO = "Mono OIII"
    case monoS = "Mono SII"
    case ignore = "Not used"
    var id: String { rawValue }

    /// Kinds that fit an image with this many planes.
    static func choices(planes: Int) -> [SourceKind] {
        planes >= 3 ? [.ho, .so, .hColour, .sColour, .rgb, .sho, .hos, .ignore] : [.monoH, .monoO, .monoS, .ignore]
    }

    /// Short name for the menu (fits the sidebar).
    var menuTitle: String {
        switch self {
        case .ho: return LS("HO colour (Hα + OIII)")
        case .so: return LS("SO colour (SII + OIII)")
        case .hColour: return LS("Colour, Hα only")
        case .sColour: return LS("Colour, SII only")
        case .rgb: return LS("RGB broadband")
        case .sho: return LS("Planes S · H · O")
        case .hos: return LS("Planes H · O · S")
        case .monoH: return LS("Mono Hα")
        case .monoO: return LS("Mono OIII")
        case .monoS: return LS("Mono SII")
        case .ignore: return LS("Not used")
        }
    }

    /// Lines this source gives.
    var lines: [Line] {
        switch self {
        case .ho: return [.H, .O]
        case .so: return [.S, .O]
        case .hColour: return [.H]
        case .sColour: return [.S]
        case .rgb: return [.R, .G, .B]
        case .sho, .hos: return [.S, .H, .O]
        case .monoH: return [.H]
        case .monoO: return [.O]
        case .monoS: return [.S]
        case .ignore: return []
        }
    }

    var isColourDualBand: Bool { self == .ho || self == .so }
    /// A colour (one-shot colour) stack: red, green and blue pixels.
    var isColourStack: Bool { [.ho, .so, .hColour, .sColour, .rgb].contains(self) }

    /// Short label used for item names and files ("HO", "SO", "SHO", "Hα"…).
    var short: String {
        switch self {
        case .ho: return "HO"
        case .so: return "SO"
        case .hColour: return LS("Ha colour")
        case .sColour: return LS("SII colour")
        case .rgb: return "RGB"
        case .sho, .hos: return "SHO"
        case .monoH: return "Ha"
        case .monoO: return "OIII"
        case .monoS: return "SII"
        case .ignore: return "unused"
        }
    }
}

struct InputSource: Codable, Equatable, Identifiable {
    var id = UUID()
    var url: URL
    /// Image HDU inside the file (0 = primary).
    var hdu: Int
    var kind: SourceKind
    var width: Int
    var height: Int
    var planes: Int
    /// FILTER / EXTNAME as read, for display.
    var filter: String = ""
    var frames: Int?
    var exposure: Double?
    /// The kind was guessed without a clear header or name: the table asks to check it.
    var guessed = false
    /// Unique name in the workflow ("HO", "SO", "Ha", "HO 2"…), set by the pipeline.
    var name: String = ""
    /// How the kind was recognised ("header", "file name", "image") and why, for the stack list.
    var basis: String?
    var note: String?
    /// Not yet debayered (one plane with a colour-filter mosaic): its pattern ("RGGB"…); read() debayers it.
    var bayer: String?

    /// Planes after debayering.
    var effectivePlanes: Int { bayer != nil ? 3 : planes }

    var label: String {
        var parts = [url.lastPathComponent]
        if hdu > 0 { parts.append("#\(hdu + 1)") }
        parts.append("\(width)×\(height)")
        if !filter.isEmpty { parts.append(filter) }
        if let f = frames { parts.append(LS("{0} frames", f)) }
        if let e = exposure { parts.append(String(format: LS("%.0f min"), e / 60)) }
        return parts.joined(separator: " · ")
    }

    /// Reads the source's pixels (debayered when it is a raw colour mosaic).
    func read() throws -> AstroImage {
        let img = StackFile.isTIFF(url) ? try TIFF.readStack(url)
            : StackFile.isXISF(url) ? try XISF.read(url, index: hdu) : try FITS.read(url, hdu: hdu)
        if let bayer, img.channels == 1 { return Debayer.bilinear(img, pattern: bayer) }
        return img
    }
}

enum SourceScanner {
    /// The image HDUs of a FITS file as sources, each with a guessed kind.
    static func scan(_ url: URL) throws -> [InputSource] {
        if StackFile.isTIFF(url) { return try scanTIFF(url) }
        let all = StackFile.isXISF(url) ? try XISF.hdus(url) : try FITS.hdus(url)
        let images = all.filter { $0.isImage && ($0.channels == 1 || $0.channels == 3) }
        let name = url.deletingPathExtension().lastPathComponent
        var out: [InputSource] = []
        for h in images {
            // a raw colour mosaic: one plane with a Bayer pattern in the header
            let pattern = h.channels == 1 ? bayerPattern(h) : nil
            let planes = pattern != nil ? 3 : h.channels
            let filterText = [h.filter, h.kv["FILTNAME"].map(clean) ?? "", h.extname].filter { !$0.isEmpty }
            let (kind, basis) = guess(planes: planes, filter: filterText.joined(separator: " "), extname: h.extname,
                                      fileName: name, multi: images.count > 1)
            var src = InputSource(url: url, hdu: h.index, kind: kind, width: h.width, height: h.height,
                                  planes: h.channels, filter: filterText.joined(separator: " / "),
                                  frames: h.frames, exposure: h.exposure, guessed: basis == "guess")
            src.basis = basis
            src.bayer = pattern
            if pattern != nil { src.note = LS("Raw colour mosaic ({0}): debayered when loaded.", pattern!) }
            out.append(src)
        }
        return out
    }

    /// A TIFF stack: one image, grey or RGB. There is no header, so the kind comes from the file name or,
    /// failing that, from the pixels (recognised after loading).
    static func scanTIFF(_ url: URL) throws -> [InputSource] {
        guard let info = TIFF.info(url) else { throw ImageFileError.io(LS("Cannot read {0}", url.lastPathComponent)) }
        let name = url.deletingPathExtension().lastPathComponent
        let (kind, basis) = guess(planes: info.planes, filter: "", extname: "", fileName: name, multi: false)
        var src = InputSource(url: url, hdu: 0, kind: kind, width: info.width, height: info.height,
                              planes: info.planes, filter: "", frames: nil, exposure: nil, guessed: basis == "guess")
        src.basis = basis
        src.note = LS("TIFF {0}-bit{1}: no FITS header, so no filter, exposure or sky position ", info.bits, info.float ? " float" : "")
            + LS("(colour calibration then uses the average star in the field).")
        return [src]
    }

    static func clean(_ v: String) -> String {
        var t = v.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("'") { t = String(t.dropFirst().prefix { $0 != "'" }) }
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// The Bayer pattern from BAYERPAT / COLORTYP, adjusted by XBAYROFF / YBAYROFF.
    static func bayerPattern(_ h: FITS.HDU) -> String? {
        let raw = (h.kv["BAYERPAT"] ?? h.kv["COLORTYP"]).map(clean)?.uppercased() ?? ""
        let valid = ["RGGB", "BGGR", "GRBG", "GBRG"]
        guard valid.contains(raw) else { return nil }
        var p = Array(raw)
        let xo = Int(h.kv["XBAYROFF"].map(clean) ?? "0") ?? 0, yo = Int(h.kv["YBAYROFF"].map(clean) ?? "0") ?? 0
        if xo % 2 == 1 { p = [p[1], p[0], p[3], p[2]] }
        if yo % 2 == 1 { p = [p[2], p[3], p[0], p[1]] }
        return String(p)
    }

    /// Common filter products: the name says which lines they pass.
    static let filterProducts: [(String, SourceKind)] = [
        ("LEXTREME", .ho), ("LULTIMATE", .ho), ("DUOBAND", .ho), ("DUALNB", .ho), ("TRIBAND", .ho), ("QUADBAND", .ho), ("ALPT", .ho), ("NBZ", .ho), ("DUONB", .ho), ("DUALBAND", .ho),
        ("HAOIII", .ho), ("HAO3", .ho), ("LENHANCE", .ho), ("NBX", .ho), ("TRIAD", .ho),
        ("SIIOIII", .so), ("S2O3", .so), ("SIIO3", .so), ("LSYNERGY", .so),
        ("UVIRCUT", .rgb), ("UVIR", .rgb), ("LUMINANCE", .rgb), ("LPRO", .rgb), ("CLS", .rgb), ("IRCUT", .rgb),
        ("BROADBAND", .rgb), ("NOFILTER", .rgb), ("NONE", .rgb), ("RGB", .rgb), ("UVBLOCK", .rgb),
    ]

    /// Kind from the FILTER / EXTNAME keywords first, then the file name. The second value says where the
    /// kind came from: "header", "file name" or "guess".
    static func guess(planes: Int, filter: String, extname: String, fileName: String, multi: Bool) -> (SourceKind, String) {
        let (k, sure) = guessCore(planes: planes, filter: filter, extname: extname, fileName: fileName, multi: multi)
        if !sure { return (k, "guess") }
        let fromHeader = guessCore(planes: planes, filter: filter, extname: extname, fileName: "", multi: multi)
        return (k, fromHeader.1 && fromHeader.0 == k ? "header" : "file name")
    }

    private static func guessCore(planes: Int, filter: String, extname: String, fileName: String, multi: Bool) -> (SourceKind, Bool) {
        func norm(_ s: String) -> String {
            s.uppercased().replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "-", with: "")
                .replacingOccurrences(of: "_", with: "")
        }
        let keys = [norm(filter), norm(extname)].filter { !$0.isEmpty }
        let file = norm(fileName)
        func has(_ s: String, _ any: [String]) -> Bool { any.contains { s.contains($0) } }
        let sTokens = ["SII", "S2", "672"], hTokens = ["HALPHA", "HA", "H2", "656"], oTokens = ["OIII", "O3", "500"]
        if planes >= 3 {
            for k in keys {
                if k.hasPrefix("SHO") { return (.sho, true) }
                if k.hasPrefix("HOS") { return (.hos, true) }
                if let p = filterProducts.first(where: { k.contains($0.0) }) { return (p.1, true) }
                if k.hasPrefix("SO") || (has(k, sTokens) && has(k, oTokens) && !has(k, hTokens)) { return (.so, true) }
                if k.hasPrefix("HO") || (has(k, hTokens) && has(k, oTokens) && !has(k, sTokens)) { return (.ho, true) }
                if has(k, hTokens) && !has(k, oTokens) && !has(k, sTokens) { return (.hColour, true) }
                if has(k, sTokens) && !has(k, oTokens) && !has(k, hTokens) { return (.sColour, true) }
            }
            // file name: whole words only (“M42 - SHO.fits”, “ic1805_HOO_300s”), not letters inside
            // other words
            let t = tokens(fileName)
            if t.contains("SHO") { return (.sho, true) }
            if t.contains("HOS") { return (.hos, true) }
            if !t.isDisjoint(with: ["RGB", "OSC", "LRGB", "BROADBAND", "UVIR", "UVIRCUT"]) { return (.rgb, true) }
            if !t.isDisjoint(with: ["SO", "SOO", "SIIOIII"]) && !t.contains("HO") { return (.so, true) }
            if !t.isDisjoint(with: ["HO", "HOO", "HAOIII", "DUOBAND", "DUALBAND"]) && !t.contains("SO") { return (.ho, true) }
            // unclear: the image itself decides (Draco: the HO stack is the usual single file)
            return (.ho, false)
        }
        for k in keys {
            if has(k, sTokens) { return (.monoS, true) }
            if has(k, oTokens) { return (.monoO, true) }
            if has(k, hTokens) { return (.monoH, true) }
        }
        // file name: a line marked as a word of its own (“NGC7000 - H.fits”, “m16_OIII_7nm”, “Ha 2.fits”)
        let t = tokens(fileName)
        let sWords: Set<String> = ["S", "SII", "S2", "SULPHUR", "SULFUR", "SIII"]
        let hWords: Set<String> = ["H", "HA", "HALPHA", "H2", "HYDROGEN"]
        let oWords: Set<String> = ["O", "OIII", "O3", "OXYGEN"]
        let isS = !t.isDisjoint(with: sWords), isH = !t.isDisjoint(with: hWords), isO = !t.isDisjoint(with: oWords)
        if isS && !isH && !isO { return (.monoS, true) }
        if isO && !isH && !isS { return (.monoO, true) }
        if isH && !isO && !isS { return (.monoH, true) }
        _ = file
        return (.monoH, false)
    }

    /// The words of a file name, upper case: split at spaces, dashes, underscores, dots, slashes,
    /// brackets, commas and plus signs; a band width written onto a line (“OIII3nm”, “Ha7nm”) is taken
    /// off, and “H-alpha” / “H alpha” count as one word.
    static func tokens(_ name: String) -> Set<String> {
        let separators = CharacterSet(charactersIn: " -_./\\()[]{},+;:&=")
        var words = name.uppercased().components(separatedBy: separators).filter { !$0.isEmpty }
        // "H" followed by "ALPHA"
        var i = 0
        while i < words.count - 1 {
            if words[i] == "H" && words[i + 1] == "ALPHA" { words[i] = "HALPHA"; words.remove(at: i + 1) }
            i += 1
        }
        var out = Set<String>()
        for w in words {
            out.insert(w)
            // a band width at the end: "OIII3NM", "HA7NM", "SII6.5NM" (the dot already split it)
            if w.hasSuffix("NM") {
                var core = String(w.dropLast(2))
                while let last = core.last, last.isNumber { core.removeLast() }
                if !core.isEmpty { out.insert(core) }
            }
        }
        return out
    }
}

// MARK: - Statistics for combining lines

enum LineStats {
    /// Noise of an image (σ), robust to stars and nebulosity: the MAD of what is left after removing a
    /// 5×5 local mean (only the fine, pixel-to-pixel part remains, which is mostly noise).
    static func noise(_ p: [Float], width w: Int, height h: Int) -> Float {
        guard w > 8, h > 8 else { return 1 }
        let blur = Filters.boxBlur(p, width: w, height: h, radius: 2, weight: 1 / 5)
        let step = max(1, p.count / 400_000)
        var d: [Float] = []
        d.reserveCapacity(p.count / step + 1)
        var i = 0
        while i < p.count {
            if p[i] > 0 { d.append(p[i] - blur[i]) }
            i += step
        }
        guard !d.isEmpty else { return 1 }
        let med = Quantile.select(&d, 0.5)
        var dev = d.map { abs($0 - med) }
        // the local mean includes the pixel itself (1/25), which hides √(24/25) of its noise
        return max(1e-8, 1.4826 * Quantile.select(&dev, 0.5) / (24.0 / 25).squareRoot())
    }

    /// Scale and offset that bring `x` onto `y` (y ≈ a·x + b), by Deming regression: both images carry
    /// noise, so an ordinary least-squares fit would make the scale too small. Saturated and empty pixels
    /// are left out.
    static func fit(_ x: [Float], onto y: [Float], noiseX: Float, noiseY: Float) -> (a: Float, b: Float) {
        let n = min(x.count, y.count)
        let step = max(1, n / 500_000)
        var sx = 0.0, sy = 0.0, cnt = 0.0
        var i = 0
        while i < n {
            let u = x[i], v = y[i]
            if u > 0, v > 0, u < 0.95, v < 0.95 { sx += Double(u); sy += Double(v); cnt += 1 }
            i += step
        }
        guard cnt > 100 else { return (1, 0) }
        let mx = sx / cnt, my = sy / cnt
        var sxx = 0.0, syy = 0.0, sxy = 0.0
        i = 0
        while i < n {
            let u = x[i], v = y[i]
            if u > 0, v > 0, u < 0.95, v < 0.95 {
                let du = Double(u) - mx, dv = Double(v) - my
                sxx += du * du; syy += dv * dv; sxy += du * dv
            }
            i += step
        }
        guard abs(sxy) > 1e-30 else { return (1, Float(my - mx)) }
        let delta = Double(noiseY * noiseY) / max(1e-30, Double(noiseX * noiseX))
        let t = syy - delta * sxx
        let a = (t + (t * t + 4 * delta * sxy * sxy).squareRoot()) / (2 * sxy)
        guard a.isFinite, a > 0 else { return (1, Float(my - mx)) }
        return (Float(a), Float(my - a * mx))
    }

    /// Median of the brightest-free background (for the linearity check).
    static func median(_ p: [Float]) -> Float {
        let step = max(1, p.count / 300_000)
        var s: [Float] = []
        s.reserveCapacity(p.count / step + 1)
        var i = 0
        while i < p.count { if p[i] > 0 { s.append(p[i]) }; i += step }
        return Quantile.select(&s, 0.5)
    }
}

/// One measurement of a line (for example O from the SO stack), before combining.
struct LinePart {
    var label: String
    var pixels: [Float]
    var noise: Float
    /// Fixed share of the combination; nil = by noise.
    var weight: Float?
}

enum LineMerge {
    /// Combines measurements of the same line: each is matched to the first (Deming fit of scale and
    /// offset), then they are averaged with weights 1/σ² (or the fixed weights given). Returns the line
    /// and a description of what was done.
    static func merge(_ parts: [LinePart], width w: Int, height h: Int) -> ([Float], String) {
        guard let ref = parts.first else { return ([], "") }
        if parts.count == 1 { return (ref.pixels, ref.label) }
        var matched: [[Float]] = [ref.pixels]
        var sig: [Float] = [ref.noise]
        var desc: [String] = []
        for p in parts.dropFirst() {
            let f = LineStats.fit(p.pixels, onto: ref.pixels, noiseX: p.noise, noiseY: ref.noise)
            matched.append(Par.fill(p.pixels.count) { i in p.pixels[i] <= 0 ? 0 : f.a * p.pixels[i] + f.b })
            sig.append(p.noise * f.a)
            desc.append(String(format: "%@ scaled ×%.3f %+.5f", p.label, f.a, f.b))
        }
        var wts: [Float]
        if parts.allSatisfy({ $0.weight != nil }) {
            wts = parts.map { max(0, $0.weight ?? 0) }
        } else {
            wts = sig.map { 1 / max(1e-16, $0 * $0) }
        }
        let total = max(1e-12, wts.reduce(0, +))
        wts = wts.map { $0 / total }
        let n = ref.pixels.count
        let mm = matched, ww = wts
        let out = Par.fill(n) { i in
            var s: Float = 0
            for k in 0..<mm.count {
                // the empty border of one stays empty in the result
                if mm[k][i] <= 0 { return 0 }
                s += ww[k] * mm[k][i]
            }
            return max(0, s)
        }
        var shares: [String] = []
        var variance: Double = 0
        for k in 0..<parts.count {
            shares.append(parts[k].label + String(format: " %.0f %%", Double(wts[k]) * 100))
            let wk = Double(wts[k]), sk = Double(sig[k])
            variance += wk * wk * sk * sk
        }
        let noiseOut: Double = variance.squareRoot()
        let noiseIn: Double = Double(sig.min() ?? 0)
        var text: String = "weights " + shares.joined(separator: ", ")
        if !desc.isEmpty { text += "; " + desc.joined(separator: ", ") }
        text += String(format: "; noise %.2e → %.2e", noiseIn, noiseOut)
        return (out, text)
    }
}

// MARK: - Registration

enum Registration {
    struct Result {
        var transform: Affine?
        var matched: Int
        var shift: Double
        var rotation: Double
        var scale: Double
        /// Close enough to identity that resampling is not needed (and would only soften the image).
        var identity: Bool
    }

    static func luminance(_ img: AstroImage) -> [Float] {
        let n = img.planeSize
        if img.channels == 1 { return img.pixels }
        return Par.fill(n) { i in
            var s: Float = 0
            for c in 0..<img.channels { s += img.pixels[c * n + i] }
            return s / Float(img.channels)
        }
    }

    /// Finds how `image` must be transformed to lie on `reference` (from triangles of bright stars).
    static func measure(image: AstroImage, reference: AstroImage) -> Result? {
        let a = PlateSolver.detect(luminance(image), width: image.width, height: image.height, maxStars: 400, sigmas: 8)
        let b = PlateSolver.detect(luminance(reference), width: reference.width, height: reference.height, maxStars: 600, sigmas: 8)
        guard a.count >= 10, b.count >= 10 else { return nil }
        guard let best = StarAlign.register(a, b, bWidth: reference.width, bHeight: reference.height).first,
              best.1 >= 10 else { return nil }
        let aff = best.0, matched = best.1
        // shift at the image centre, rotation and scale from the linear part
        let cx = Double(image.width) / 2, cy = Double(image.height) / 2
        let q = aff.apply(Pt(x: cx, y: cy))
        let shift = hypot(q.x - (cx + Double(reference.width - image.width) / 2), q.y - (cy + Double(reference.height - image.height) / 2))
        let scale = abs(aff.det).squareRoot()
        let rotation = atan2(aff.d.1, aff.c.1) * 180 / .pi
        // identity: same size and every corner moves less than 0.3 px (invisible; resampling would only soften)
        var maxMove = 0.0
        for p in [Pt(x: 0, y: 0), Pt(x: Double(image.width), y: 0), Pt(x: 0, y: Double(image.height)),
                  Pt(x: Double(image.width), y: Double(image.height))] {
            let m = aff.apply(p)
            maxMove = max(maxMove, hypot(m.x - p.x, m.y - p.y))
        }
        let same = image.width == reference.width && image.height == reference.height
        return Result(transform: aff, matched: matched, shift: shift, rotation: rotation, scale: scale,
                      identity: same && maxMove < 0.3)
    }

    /// Resamples `image` onto the reference's pixel grid (`transform` maps image → reference) with a
    /// Lanczos-3 kernel, clamped to the surrounding pixels so no dark rings appear around stars. Pixels
    /// that come from outside the image stay 0 (removed later by the crop).
    static func warp(_ image: AstroImage, transform: Affine, width W: Int, height H: Int) -> AstroImage {
        let inv = transform.inverted
        let w = image.width, h = image.height, n = image.planeSize
        var out = AstroImage(width: W, height: H, channels: image.channels, fill: 0)
        out.header = image.header
        let N = W * H
        @inline(__always) func lanczos(_ x: Double) -> Double {
            let ax = abs(x)
            if ax < 1e-9 { return 1 }
            if ax >= 3 { return 0 }
            let px = Double.pi * x
            return 3 * sin(px) * sin(px / 3) / (px * px)
        }
        for c in 0..<image.channels {
            let src = image.pixels
            let off = c * n
            let plane = Par.fill(N) { i in
                // pixel centres: (x + 0.5) in the reference ↔ (u + 0.5) in the image
                let x = Double(i % W) + 0.5, y = Double(i / W) + 0.5
                let p = inv.apply(Pt(x: x, y: y))
                let u = p.x - 0.5, v = p.y - 0.5
                guard u >= 0, v >= 0, u <= Double(w - 1), v <= Double(h - 1) else { return 0 }
                let u0 = Int(u.rounded(.down)), v0 = Int(v.rounded(.down))
                return withUnsafeTemporaryAllocation(of: Double.self, capacity: 12) { wt -> Float in
                    for k in 0..<6 {
                        wt[k] = lanczos(u - Double(u0 - 2 + k))
                        wt[6 + k] = lanczos(v - Double(v0 - 2 + k))
                    }
                    var s = 0.0, ws = 0.0
                    var lo = Float.greatestFiniteMagnitude, hi = -Float.greatestFiniteMagnitude
                    for ky in 0..<6 {
                        let yy = min(h - 1, max(0, v0 - 2 + ky))
                        for kx in 0..<6 {
                            let xx = min(w - 1, max(0, u0 - 2 + kx))
                            let val = src[off + yy * w + xx]
                            let k = wt[kx] * wt[6 + ky]
                            s += k * Double(val)
                            ws += k
                            if (kx == 2 || kx == 3) && (ky == 2 || ky == 3) { lo = min(lo, val); hi = max(hi, val) }
                        }
                    }
                    let r = Float(ws != 0 ? s / ws : 0)
                    return min(hi, max(lo, r))
                }
            }
            out.pixels.replaceSubrange((c * N)..<((c + 1) * N), with: plane)
        }
        return out
    }

    /// The image is most likely already stretched (not linear). Two signs together: its background sits
    /// well above black (above 8 % of the range), and that background is only a few noise levels above
    /// black — a screen-style stretch puts the background a few σ above the black point, while linear data
    /// with a high background (light pollution, a pedestal) has it many σ up.
    static func looksStretched(_ img: AstroImage) -> Bool {
        let (med, sigma) = background(img)
        return med > 0.08 && med / max(1e-7, sigma) < 8
    }

    /// Median and noise (σ) of the luminance.
    static func background(_ img: AstroImage) -> (Float, Float) {
        let n = img.planeSize, ch = img.channels, w = img.width
        @inline(__always) func lum(_ i: Int) -> Float {
            if ch == 1 { return img.pixels[i] }
            var s: Float = 0
            for c in 0..<ch { s += img.pixels[c * n + i] }
            return s / Float(ch)
        }
        // the median from a sample of the whole image (the same sample LineStats.median takes)
        let step = max(1, n / 300_000)
        var s: [Float] = []
        s.reserveCapacity(n / step + 1)
        var i = 0
        while i < n { let v = lum(i); if v > 0 { s.append(v) }; i += step }
        let med = s.isEmpty ? 0 : Quantile.select(&s, 0.5)
        // the noise is pixel-to-pixel, so a central piece of at most 2048 × 2048 measures it as well as
        // the whole image, without blurring all of a large one (this runs for every Auto display)
        let cw = min(w, 2048), chh = min(img.height, 2048)
        let x0 = (w - cw) / 2, y0 = (img.height - chh) / 2
        var crop = [Float](repeating: 0, count: cw * chh)
        crop.withUnsafeMutableBufferPointer { cb in
            guard let cp = cb.baseAddress else { return }
            Par.rows(chh) { rows in
                for y in rows { for x in 0..<cw { cp[y * cw + x] = lum((y0 + y) * w + x0 + x) } }
            }
        }
        return (med, LineStats.noise(crop, width: cw, height: chh))
    }
}

// MARK: - Debayering

enum Debayer {
    /// Bilinear demosaicing: each colour at each pixel is the mean of that colour's pixels in the 3×3
    /// neighbourhood (the pixel itself where it has that colour).
    static func bilinear(_ img: AstroImage, pattern: String) -> AstroImage {
        let w = img.width, h = img.height
        let pat = Array(pattern.uppercased())
        func colour(_ x: Int, _ y: Int) -> Int {
            switch pat[(y & 1) * 2 + (x & 1)] {
            case "R": return 0
            case "G": return 1
            default: return 2
            }
        }
        let src = img.pixels
        var planes: [[Float]] = []
        for c in 0..<3 {
            planes.append(Par.fill(w * h) { i in
                let x = i % w, y = i / w
                if colour(x, y) == c { return src[i] }
                var s: Float = 0, n: Float = 0
                for dy in -1...1 {
                    let yy = y + dy
                    guard yy >= 0, yy < h else { continue }
                    for dx in -1...1 {
                        let xx = x + dx
                        guard xx >= 0, xx < w, colour(xx, yy) == c else { continue }
                        s += src[yy * w + xx]
                        n += 1
                    }
                }
                return n > 0 ? s / n : 0
            })
        }
        return AstroImage.fromPlanes(planes, width: w, height: h, header: img.header)
    }

    /// A one-plane image whose four 2×2 sub-grids differ clearly in level: an undebayered colour mosaic.
    static func looksLikeMosaic(_ img: AstroImage) -> Bool {
        guard img.channels == 1, img.width > 64, img.height > 64 else { return false }
        let w = img.width, h = img.height
        var sub: [[Float]] = [[], [], [], []]
        // whole 2×2 blocks, spread over the image
        let k = max(1, Int((Double(w * h) / 4 / 50_000).squareRoot()))
        for by in stride(from: 0, to: h - 1, by: 2 * k) {
            for bx in stride(from: 0, to: w - 1, by: 2 * k) {
                for q in 0..<4 {
                    let v = img.pixels[(by + q / 2) * w + bx + q % 2]
                    if v > 0 { sub[q].append(v) }
                }
            }
        }
        let med = sub.map { a -> Float in var b = a; return b.isEmpty ? 0 : Quantile.select(&b, 0.5) }
        guard let lo = med.min(), let hi = med.max(), lo > 0 else { return false }
        let noise = LineStats.noise(img.pixels, width: w, height: h)
        return hi / lo > 1.15 && hi - lo > 3 * noise
    }
}

// MARK: - Recognising stacks from their pixels

/// Measurements of a stack's channels, for telling what it contains when the header does not say.
struct SourceFeatures: Sendable {
    /// Correlation of the nebula structure between channels (stars and background removed).
    var corrRG = 0.0, corrRB = 0.0, corrGB = 0.0
    /// How strongly green and blue follow red (regression slope): small = only leakage of a red line.
    var slopeGR = 0.0, slopeBR = 0.0
    /// Structure above noise per channel.
    var snr: [Double] = []
    /// Brightness of the red (or only) channel's structure, per second of exposure when known.
    var signal = 0.0
    /// The channels on a coarse common grid (for comparing stacks with each other).
    var grid: [[Float]] = []
    var gridW = 0, gridH = 0
    var mosaic = false
}

enum SourceAnalysis {
    static let gridSide = 96

    /// Structure of each channel: background removed, smoothed, stars left out.
    static func features(_ img: AstroImage, exposure: Double?) -> SourceFeatures {
        var f = SourceFeatures()
        if img.channels == 1 { f.mosaic = Debayer.looksLikeMosaic(img) }
        let small = Preview.downsample(img, maxSide: 600)
        let w = small.width, h = small.height, n = small.planeSize
        guard w > 16, h > 16 else { return f }
        var chans: [[Float]] = []
        var noise: [Float] = []
        for c in 0..<small.channels {
            let p = small.plane(c)
            let sig = LineStats.noise(p, width: w, height: h)
            let bg = LineStats.median(p)
            var b = Filters.boxBlur(p, width: w, height: h, radius: 2, weight: 1 / 5)
            b = Filters.boxBlur(b, width: w, height: h, radius: 2, weight: 1 / 5)
            chans.append(b.map { $0 - bg })
            noise.append(sig)
        }
        // stars: the brightest 0.7 % of the luminance (after smoothing)
        var lum = [Float](repeating: 0, count: n)
        for c in chans { for i in 0..<n { lum[i] += c[i] } }
        var sorted = lum
        let thr = Quantile.select(&sorted, 0.993)
        let use = (0..<n).filter { lum[$0] < thr && small.pixels[$0] > 0 }
        func stats(_ a: [Float], _ b: [Float]) -> (corr: Double, slope: Double) {
            var sa = 0.0, sb = 0.0
            for i in use { sa += Double(a[i]); sb += Double(b[i]) }
            let m = Double(max(1, use.count)), ma = sa / m, mb = sb / m
            var vaa = 0.0, vbb = 0.0, vab = 0.0
            for i in use {
                let da = Double(a[i]) - ma, db = Double(b[i]) - mb
                vaa += da * da; vbb += db * db; vab += da * db
            }
            guard vaa > 0, vbb > 0 else { return (0, 0) }
            return (vab / (vaa * vbb).squareRoot(), vab / vaa)
        }
        var snr: [Double] = []
        for k in chans.indices {
            var v = use.map { Double(chans[k][$0]) }
            v.sort()
            guard v.count > 10 else { snr.append(0); continue }
            let spread = v[v.count * 98 / 100] - v[v.count / 2]
            snr.append(spread / max(1e-12, Double(noise[k]) / 5))
        }
        f.snr = snr
        if chans.count >= 3 {
            let rg = stats(chans[0], chans[1]), rb = stats(chans[0], chans[2]), gb = stats(chans[1], chans[2])
            f.corrRG = rg.corr; f.corrRB = rb.corr; f.corrGB = gb.corr
            f.slopeGR = rg.slope; f.slopeBR = rb.slope
        }
        var red = use.map { Double(chans[0][$0]) }
        red.sort()
        let peak = red.isEmpty ? 0 : red[red.count * 99 / 100] - red[red.count / 2]
        f.signal = peak / max(1, exposure ?? 1)
        // coarse grid for comparisons between stacks
        f.gridW = gridSide
        f.gridH = max(8, Int((Double(gridSide) * Double(h) / Double(w)).rounded()))
        f.grid = chans.map { c in
            (0..<(f.gridW * f.gridH)).map { i in
                let x = min(w - 1, (i % f.gridW) * w / f.gridW), y = min(h - 1, (i / f.gridW) * h / f.gridH)
                return c[y * w + x]
            }
        }
        return f
    }

    static func correlation(_ a: [Float], _ b: [Float]) -> Double {
        let n = min(a.count, b.count)
        guard n > 10 else { return 0 }
        var sa = 0.0, sb = 0.0
        for i in 0..<n { sa += Double(a[i]); sb += Double(b[i]) }
        let ma = sa / Double(n), mb = sb / Double(n)
        var vaa = 0.0, vbb = 0.0, vab = 0.0
        for i in 0..<n {
            let da = Double(a[i]) - ma, db = Double(b[i]) - mb
            vaa += da * da; vbb += db * db; vab += da * db
        }
        return vaa > 0 && vbb > 0 ? vab / (vaa * vbb).squareRoot() : 0
    }

    /// What a colour stack contains, from its features: (kind, sure, explanation).
    static func classifyColour(_ f: SourceFeatures) -> (SourceKind, Bool, String) {
        let weak = (f.snr.max() ?? 0) < 4
        if weak {
            return (.ho, false, LS("Too little nebula signal to tell what it contains."))
        }
        // only the red pixels see the nebula; green and blue carry only a small copy (sensor leakage)
        if f.corrRG > 0.85 && f.corrRB > 0.8 && f.slopeGR < 0.2 && f.slopeBR < 0.2 {
            return (.hColour, false, String(format: LS("Only red carries the nebula (green and blue follow it at %.0f %%): one red line — Hα or SII, check which."), max(f.slopeGR, f.slopeBR) * 100))
        }
        // green and blue alike, red with its own structure: a red line plus OIII
        if f.corrGB > 0.8 && f.corrRG < 0.8 {
            let sure = f.corrRG < 0.6
            return (.ho, sure, String(format: LS("Red has its own structure, green and blue share another (alike at %.2f, red–green %.2f): a red line plus OIII."), f.corrGB, f.corrRG))
        }
        // all three follow each other: continuum light
        if f.corrRG > 0.85 && f.corrGB > 0.85 {
            return (.rgb, false, String(format: LS("All three channels follow each other (%.2f / %.2f): broadband light (or a dual-band image of a continuum object)."), f.corrRG, f.corrGB))
        }
        return (.ho, false, LS("The channels do not show a clear pattern."))
    }

    /// Improves the guessed kinds from the features (and from comparing stacks with each other).
    /// Kinds that came from the header or that the user chose are kept.
    static func refine(_ list: [InputSource], features: [UUID: SourceFeatures]) -> [InputSource] {
        var out = list
        // 1. raw mosaics and colour stacks on their own
        for i in out.indices {
            guard let f = features[out[i].id] else { continue }
            if out[i].planes == 1 && out[i].bayer == nil && f.mosaic {
                out[i].note = LS("Looks like an undebayered colour mosaic: set it to a colour kind to debayer it (RGGB assumed).")
            }
            guard out[i].basis == "guess", out[i].effectivePlanes >= 3, out[i].kind != .ignore, out[i].kind != .sho, out[i].kind != .hos else { continue }
            let (k, sure, why) = classifyColour(f)
            out[i].kind = k
            out[i].basis = "image"
            out[i].note = why
            out[i].guessed = !sure
        }
        // 2. Hα or SII: the brighter red line is Hα (typically 3–10× brighter than SII in emission nebulae)
        let dual = out.indices.filter { out[$0].basis == "image" && (out[$0].kind == .ho || out[$0].kind == .so) }
        let headerSO = out.contains { $0.kind == .so && $0.basis != "image" }
        let headerHO = out.contains { $0.kind == .ho && $0.basis != "image" }
        if dual.count >= 2 {
            let ranked = dual.sorted { (features[out[$0].id]?.signal ?? 0) > (features[out[$1].id]?.signal ?? 0) }
            for (n, i) in ranked.enumerated() {
                out[i].kind = n == 0 ? .ho : .so
                out[i].note = (out[i].note ?? "") + (n == 0 ? " Its red is the brightest, so it is taken as Hα." : " Its red is fainter than the other stack's, so it is taken as SII.")
            }
        } else if dual.count == 1 && (headerSO || headerHO) {
            let i = dual[0]
            out[i].kind = headerSO ? .ho : .so
            out[i].note = (out[i].note ?? "") + (headerSO ? " The other stack is SO, so this is taken as HO." : " The other stack is HO, so this is taken as SO.")
        }
        // 3. mono stacks without a name: compare their structure with the colour stacks
        for i in out.indices where out[i].basis == "guess" && out[i].effectivePlanes == 1 && out[i].kind != .ignore {
            guard let fm = features[out[i].id], let mono = fm.grid.first else { continue }
            var bestRed = -1.0, bestO = -1.0
            var redKind: SourceKind = .monoH
            for j in out.indices where j != i && out[j].kind.isColourStack {
                guard let fc = features[out[j].id], fc.grid.count >= 3, fc.gridW == fm.gridW, fc.gridH == fm.gridH else { continue }
                let r = correlation(mono, fc.grid[0])
                let gb = zip(fc.grid[1], fc.grid[2]).map { ($0 + $1) / 2 }
                let o = correlation(mono, gb)
                if r > bestRed { bestRed = r; redKind = out[j].kind == .so || out[j].kind == .sColour ? .monoS : .monoH }
                bestO = max(bestO, o)
            }
            if bestRed < 0 && bestO < 0 { continue }
            if bestO > bestRed + 0.1 {
                out[i].kind = .monoO
                out[i].note = String(format: LS("Its structure matches the OIII (green and blue) of the colour stack (%.2f vs %.2f)."), bestO, bestRed)
            } else if bestRed > bestO + 0.1 {
                out[i].kind = redKind
                out[i].note = String(format: LS("Its structure matches the red line of the colour stack (%.2f vs %.2f)."), bestRed, bestO)
            } else { continue }
            out[i].basis = "image"
        }
        return out
    }
}
