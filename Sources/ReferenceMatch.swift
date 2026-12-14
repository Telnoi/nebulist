// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import SwiftUI
import AppKit
import Vision
import ImageIO
import simd
import UniformTypeIdentifiers

// MARK: - Reference library (per deep-sky object)

/// Downloaded and chosen reference images are kept per deep-sky object, next to the work folders:
/// <work root>/References/<object>/ (e.g. “…/DracoSHO work/References/NGC 7000”), so every stack of the
/// same object shares them and other objects' references are not shown. The object comes from the FITS
/// header (OBJECT) or the stack's file name (as for the AstroBin search). When it cannot be told, the work
/// folder's own References folder is used, as before.
enum ReferenceLibrary {
    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "tif", "tiff", "heic", "webp", "gif", "fits", "fit", "xisf"]

    /// The deep-sky object of the stack being processed, or nil.
    @MainActor static func target(pipe: Pipeline, proc: Processor) -> String? {
        let t = AstroBinSearch.defaultTerms(header: proc.full?.header ?? [],
                                            fileName: pipe.combinedURL?.deletingPathExtension().lastPathComponent
                                                ?? pipe.workDir?.lastPathComponent,
                                            hoOnly: pipe.hoOnly).target
        let clean = t.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return clean.isEmpty ? nil : clean
    }

    /// The folder for this object (created when needed). Older references kept in the work folder's own
    /// References folder are moved into it the first time.
    @MainActor static func folder(pipe: Pipeline, proc: Processor) -> URL? {
        if let home = LibraryHomes.customFolder(LibraryHomes.referencesKey) {
            let name = target(pipe: pipe, proc: proc) ?? "Unassigned"
            let safe = name.components(separatedBy: CharacterSet(charactersIn: "/:\\?%*|\"<>"))
                .joined(separator: "-")
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
            let directory = home.appendingPathComponent(safe.isEmpty ? "Unassigned" : safe, isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        }
        guard let work = pipe.workDir else { return nil }
        let legacy = work.appendingPathComponent("References", isDirectory: true)
        guard let t = target(pipe: pipe, proc: proc) else { return legacy }
        let safe = t.components(separatedBy: CharacterSet(charactersIn: "/:\\?%*|\"<>")).joined(separator: "-")
        let dir = work.deletingLastPathComponent()
            .appendingPathComponent("References", isDirectory: true)
            .appendingPathComponent(safe, isDirectory: true)
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if let old = try? fm.contentsOfDirectory(at: legacy, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for f in old where imageExtensions.contains(f.pathExtension.lowercased()) {
                let dest = dir.appendingPathComponent(f.lastPathComponent)
                if fm.fileExists(atPath: dest.path) { continue }
                try? fm.moveItem(at: f, to: dest)
            }
        }
        return dir
    }

    /// All reference images in a folder, newest first.
    static func files(in dir: URL?) -> [URL] {
        guard let dir, let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else { return [] }
        return files.filter { imageExtensions.contains($0.pathExtension.lowercased()) }.map { u -> (URL, Date) in
            (u, (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }.sorted { $0.1 > $1.1 }.map(\.0)
    }

    /// Moves every reference image of the folder to the Trash; returns how many.
    @discardableResult static func clear(_ dir: URL?) -> Int {
        var n = 0
        for f in files(in: dir) where (try? FileManager.default.trashItem(at: f, resultingItemURL: nil)) != nil { n += 1 }
        return n
    }
}

// MARK: - Reference image loading

enum ReferenceImage {
    /// Longest side the reference is analysed at.
    /// (Large enough to find its stars for the alignment.)
    static let side = 2048

    /// Loads a JPEG, PNG, TIFF, HEIC… (through ImageIO) or a FITS file. Linear FITS data is auto-stretched,
    /// since the reference has to be compared as a finished, displayed image.
    static func load(_ url: URL) throws -> AstroImage {
        let ext = url.pathExtension.lowercased()
        if ext == "fits" || ext == "fit" || ext == "fts" || ext == "xisf" {
            var img = ext == "xisf" ? try XISF.read(url) : try FITS.read(url)
            if img.channels < 3 {
                img = AstroImage(width: img.width, height: img.height, channels: 3,
                                 pixels: img.pixels + img.pixels + img.pixels)
            }
            img = Preview.downsample(img, maxSide: side)
            let sample = Filters.sortedSample(img.plane(1), maxSamples: 200_000)
            if Filters.quantile(sample, 0.5) < 0.08 {
                var p = Stretch.Params()
                p.targetBackground = 0.2
                p.linked = true
                img = Stretch.apply(img, params: p)
            }
            return img
        }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw ImageFileError.unsupported(LS("Could not open {0}.", url.lastPathComponent))
        }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: side,
                                     kCGImageSourceCreateThumbnailWithTransform: true]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            throw ImageFileError.unsupported(LS("Could not read {0}.", url.lastPathComponent))
        }
        return fromCGImage(cg)
    }

    static func fromCGImage(_ cg: CGImage) -> AstroImage {
        let w = cg.width, h = cg.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        bytes.withUnsafeMutableBytes { buf in
            if let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                   space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        let n = w * h
        var px = [Float](repeating: 0, count: n * 3)
        for i in 0..<n {
            px[i] = Float(bytes[i * 4]) / 255
            px[n + i] = Float(bytes[i * 4 + 1]) / 255
            px[2 * n + i] = Float(bytes[i * 4 + 2]) / 255
        }
        return AstroImage(width: w, height: h, channels: 3, pixels: px)
    }
}

// MARK: - Look: what is compared

/// The "look" of a displayed image: tone, colour and detail, measured so that two different
/// objects with different framing can still be compared.
struct Look {
    /// Luminance (L*/100) at 0, 5, … 100 %.
    var tone: [Float]
    /// Share of the colour (chroma-weighted) in each of the six Vector Color Grading directions.
    var hueShare: [Float]
    /// Mean hue angle (degrees) inside each direction.
    var hueMean: [Float]
    /// Mean chroma inside each direction.
    var chroma: [Float]
    /// Median chroma of the nebula (background and star cores left out).
    var chromaMedian: Float
    /// Fine (texture) and medium (structure) detail, relative to the tonal range.
    var texture: Float
    var structure: Float
}

enum LookMatch {
    /// Images are compared at this size, so detail is measured at the same scale on both.
    static let workSide = 640

    /// The area where a reference aligned at working size can be measured fairly: inside its coverage,
    /// at least 12 px from where it ends (the black outside would add edges and darkness), and a few
    /// pixels away from its stars (their glow is detail the starless image cannot have).
    static func measureMask(_ weight: [Float], width w: Int, height h: Int) -> [Bool] {
        guard weight.count == w * h, w > 30, h > 30 else { return weight.map { $0 > 0 } }
        let inside = weight.map { $0 > 0 ? Float(1) : 0 }
        let wide = Filters.boxBlur(inside, width: w, height: h, radius: 12, weight: 1 / 25)
        let near = Filters.boxBlur(inside, width: w, height: h, radius: 3, weight: 1 / 7)
        return (0..<(w * h)).map { inside[$0] > 0 && wide[$0] >= 0.85 && near[$0] >= 0.999 }
    }

    /// The look of an image; with `mask` (working size), only there.
    static func measure(_ img0: AstroImage, mask: [Bool]? = nil) -> Look {
        let img = Preview.downsample(img0, maxSide: workSide)
        let n = img.planeSize, w = img.width, h = img.height
        let m: [Bool]? = mask.flatMap { $0.count == n && $0.contains(true) ? $0 : nil }
        let mono = img.channels < 3
        var Lg = [Float](repeating: 0, count: n)
        var A = [Float](repeating: 0, count: n), B = A
        img.pixels.withUnsafeBufferPointer { sb in
            guard let s = sb.baseAddress else { return }
            Lg.withUnsafeMutableBufferPointer { lb in
            A.withUnsafeMutableBufferPointer { ab in
            B.withUnsafeMutableBufferPointer { bb in
                guard let pl = lb.baseAddress, let pa = ab.baseAddress, let pb = bb.baseAddress else { return }
                Par.ranges(n) { r in
                    for i in r {
                        let rr = s[i], gg = mono ? s[i] : s[n + i], b2 = mono ? s[i] : s[2 * n + i]
                        pl[i] = ColorMath.lab(rr, gg, b2, gamma: true).0 / 100
                        let lab = ColorMath.lab(rr, gg, b2, gamma: false)
                        pa[i] = lab.1; pb[i] = lab.2
                    }
                }
            }
            }
            }
        }
        let sortedL = (m.map { mk in (0..<n).filter { mk[$0] }.map { Lg[$0] } } ?? Lg).sorted()
        func q(_ p: Double) -> Float { Filters.quantile(sortedL, p) }
        let tone = (0...20).map { q(Double($0) / 20) }

        // Colour: the nebula only (above the faint background, below star cores), chroma-weighted.
        let lo = q(0.15), hi = q(0.993)
        var share = [Float](repeating: 0, count: 6)
        var cosS = [Float](repeating: 0, count: 6), sinS = cosS
        var chromaSum = cosS, chromaCount = cosS
        var chromas: [Float] = []
        chromas.reserveCapacity(n / 2)
        for i in 0..<n where Lg[i] >= lo && Lg[i] <= hi && (m?[i] ?? true) {
            let a = A[i], b = B[i]
            let c = (a * a + b * b).squareRoot()
            chromas.append(c)
            guard c > 2 else { continue }
            var hue = atan2f(b, a) * 180 / .pi
            if hue < 0 { hue += 360 }
            let k = Int((hue + 30).truncatingRemainder(dividingBy: 360) / 60) % 6
            share[k] += c
            cosS[k] += c * cosf(hue * .pi / 180)
            sinS[k] += c * sinf(hue * .pi / 180)
            chromaSum[k] += c
            chromaCount[k] += 1
        }
        let total = max(1e-6, share.reduce(0, +))
        share = share.map { $0 / total }
        var hueMean = [Float](repeating: 0, count: 6), chroma = hueMean
        for k in 0..<6 {
            var a = atan2f(sinS[k], cosS[k]) * 180 / .pi
            if a < 0 { a += 360 }
            hueMean[k] = chromaCount[k] > 0 ? a : Float(VectraParams.angles[k])
            chroma[k] = chromaCount[k] > 0 ? chromaSum[k] / chromaCount[k] : 0
        }
        chromas.sort()
        let chromaMedian = chromas.isEmpty ? 0 : chromas[chromas.count / 2]

        // Detail: robust energy of the fine and medium wavelet scales, relative to the tonal range.
        let (planes, _) = LocalContrastOp.decompose(Lg.map { $0 * 100 }, width: w, height: h, scales: 5)
        let range = max(1, (q(0.95) - q(0.05)) * 100)
        func energy(_ ks: [Int]) -> Float {
            var e = [Float](repeating: 0, count: n)
            for k in ks { for i in 0..<n { e[i] += abs(planes[k][i]) } }
            if let m { e = (0..<n).filter { m[$0] }.map { e[$0] } }
            guard !e.isEmpty else { return 0 }
            return Quantile.select(&e, index: e.count / 2) / range
        }
        return Look(tone: tone, hueShare: share, hueMean: hueMean, chroma: chroma, chromaMedian: chromaMedian,
                    texture: energy([0, 1]), structure: energy([2, 3, 4]))
    }

    @inline(__always) static func hueDiff(_ a: Float, _ b: Float) -> Float {
        var d = (a - b).truncatingRemainder(dividingBy: 360)
        if d > 180 { d -= 360 }
        if d < -180 { d += 360 }
        return d
    }

    static func toneDistance(_ a: Look, _ b: Look) -> Float {
        var s: Float = 0
        for i in 1..<20 { s += abs(a.tone[i] - b.tone[i]) }
        return s / 19
    }

    static func colourDistance(_ a: Look, _ b: Look) -> Float {
        var share: Float = 0, hue: Float = 0, sat: Float = 0
        for k in 0..<6 {
            share += abs(a.hueShare[k] - b.hueShare[k])
            let both = min(a.hueShare[k], b.hueShare[k])
            hue += both * abs(hueDiff(a.hueMean[k], b.hueMean[k])) / 60
            if a.chroma[k] > 0 && b.chroma[k] > 0 { sat += both * abs(logf(a.chroma[k] / b.chroma[k])) }
        }
        let overall = abs(logf(max(0.5, a.chromaMedian) / max(0.5, b.chromaMedian)))
        return share + hue + 0.5 * sat + 0.5 * overall
    }

    static func detailDistance(_ a: Look, _ b: Look) -> Float {
        abs(logf(max(1e-4, a.texture) / max(1e-4, b.texture))) + abs(logf(max(1e-4, a.structure) / max(1e-4, b.structure)))
    }

    static func distance(_ a: Look, _ b: Look) -> Float {
        4 * toneDistance(a, b) + colourDistance(a, b) + 0.3 * detailDistance(a, b)
    }

    // MARK: Vision (Apple's on-device image model)

    static func featurePrint(_ img: AstroImage) -> VNFeaturePrintObservation? {
        guard let cg = Preview.render(Preview.downsample(img, maxSide: 384), display: .none) else { return nil }
        let request = VNGenerateImageFeaturePrintRequest()
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        try? handler.perform([request])
        return request.results?.first as? VNFeaturePrintObservation
    }

    static func visionDistance(_ a: VNFeaturePrintObservation?, _ b: VNFeaturePrintObservation?) -> Float {
        guard let a, let b else { return 0 }
        var d: Float = 0
        do { try a.computeDistance(&d, to: b) } catch { return 0 }
        return d
    }
}

// MARK: - The proposal

/// The tool steps proposed to match the reference, in order (a tool may appear several times:
/// the match works in passes, each correcting what is left after the previous one).
struct MatchProposal {
    var ops: [ToolOp] = []
    /// Directions the reference shows clearly but the data has (almost) none of.
    var unreachable: [String] = []
    /// Time per stage of the analysis, and the candidate scoring (seconds), for the log.
    var timings: [(stage: String, seconds: Double)] = []
    /// Colours the reference shows more of than the image did, and the Vector Color Grading change that
    /// brought them in (e.g. "Red: Yellow −60°, +100 %").
    var boosted: [String] = []
    var scoreBefore: Float = 0
    var scoreAfter: Float = 0
    /// What the match tried and why steps were kept or rejected (score breakdown), for the log.
    var diagnostics: [String] = []
    /// Pixel-aligned with the reference (same stars found), and how.
    var alignment: Alignment?
    /// Average colour difference ΔE (aligned matches only).
    var deltaEBefore: Float = 0
    var deltaEAfter: Float = 0

    typealias Alignment = StarAlignment

    static func scale(_ op: ToolOp, _ s: Double) -> ToolOp {
        let k = min(1, max(0, s))
        switch op {
        case .nbn(var n):
            n.oiiiBoost = 1 + (n.oiiiBoost - 1) * k
            n.siiBoost = 1 + (n.siiBoost - 1) * k
            n.lineBlack = n.lineBlack.map { $0 * k }
            // the tone baseline (x, y pairs) toward no change, like the Curves step that leads the proposal
            if n.lineTone.count >= 6 {
                var t = n.lineTone
                for i in stride(from: 0, to: t.count - 1, by: 2) { t[i + 1] = t[i] + (t[i + 1] - t[i]) * k }
                n.lineTone = k < 0.005 ? [] : t
            }
            if n.palette == .custom {
                let id = NBNParams().mix
                n.mix = zip(n.mix, id).map { $1 + ($0 - $1) * k }
                n.mixOffset = n.mixOffset.map { $0 * k }
                n.mixQuad = n.mixQuad.map { $0 * k }
            }
            return .nbn(n)
        case .curves(var c):
            for (d, pts) in c.curves { c.curves[d] = pts.map { CurvePoint(x: $0.x, y: $0.x + ($0.y - $0.x) * k) } }
            return .curves(c)
        case .vectra(var v):
            v.hue = v.hue.map { $0 * k }
            v.saturation = v.saturation.map { $0 * k }
            return .vectra(v)
        case .lct(var l):
            l.texture *= k
            l.structure *= k
            return .lct(l)
        case .scnr(var g):
            g.amount *= k
            return .scnr(g)
        case .residue, .nxt, .lut, .finalTouch: return op
        }
    }

    /// Blends every step toward "no change" (strength 0) or keeps it (strength 1).
    func scaled(_ s: Double) -> MatchProposal {
        var r = self
        r.ops = ops.map { Self.scale($0, s) }
        return r
    }

    static func nbnExtras(_ p: NBNParams) -> String {
        let d = NBNParams()
        var x = ""
        if p.palette.usesSyntheticGreen {
            if p.blendMode != d.blendMode { x += ", blend \(p.blendMode.rawValue)" }
            if abs(p.blendAmount - d.blendAmount) > 0.01 { x += String(format: " %.2f", p.blendAmount) }
        }
        if !p.lineTone.isEmpty { x += LS(", lines on the tone baseline") }
        if p.scnr > 0.01 { x += String(format: ", SCNR %.2f", p.scnr) }
        if p.shadowPoint > 0.005 { x += String(format: ", shadow %.2f", p.shadowPoint) }
        if abs(p.highlightReduction - d.highlightReduction) > 0.01 { x += String(format: ", highlights %.2f", p.highlightReduction) }
        if p.lineBlack.count == 3, p.lineBlack.contains(where: { $0 > 0.005 }) {
            x += String(format: LS(", line black points SII %.2f / Hα %.2f / OIII %.2f"), p.lineBlack[0], p.lineBlack[1], p.lineBlack[2])
        }
        if p.lightness == .mix, p.lightMix.count == 3 {
            x += String(format: " (SII %.2f, Hα %.2f, OIII %.2f)", p.lightMix[0], p.lightMix[1], p.lightMix[2])
        }
        return x
    }

    var summary: [String] {
        var s: [String] = []
        for (i, op) in ops.enumerated() {
            let n = "\(i + 1). "
            switch op {
            case .nbn(let p) where p.palette == .custom:
                let m = p.mix
                let extra = (p.mixQuad.count == 18 ? " + curved terms" : "") + (p.mixOffset.contains { abs($0) > 0.005 } ? " + offsets" : "")
                s.append(n + String(format: LS("NarrowbandNormalization, custom mix (SII ×%.1f, OIII ×%.1f): R = %.2f S + %.2f H + %.2f O, G = %.2f S + %.2f H + %.2f O, B = %.2f S + %.2f H + %.2f O"),
                                    p.siiBoost, p.oiiiBoost, m[0], m[1], m[2], m[3], m[4], m[5], m[6], m[7], m[8]) + extra
                         + ", lightness \(p.lightness.rawValue)" + Self.nbnExtras(p))
            case .nbn(let p) where p.palette == .ratio:
                s.append(n + String(format: LS("NarrowbandNormalization: Ratio palette (colours learned from the reference by SII/Hα, OIII/Hα and brightness), OIII ×%.2f, SII ×%.2f, lightness %@"),
                                    p.oiiiBoost, p.siiBoost, p.lightness.rawValue) + Self.nbnExtras(p))
            case .nbn(let p):
                s.append(n + String(format: "NarrowbandNormalization: %@, OIII ×%.2f, SII ×%.2f, lightness %@",
                                    p.palette.rawValue, p.oiiiBoost, p.siiBoost, p.lightness.rawValue) + Self.nbnExtras(p))
            case .curves(let c):
                let maskTxt = (c.rangeEnabled ? String(format: " [mask %.2f–%.2f, feather %.2f]", c.rangeMin, c.rangeMax, c.feather) : "")
                    + (c.colourRange.enabled ? " [\(c.colourRange.label)]" : "")
                let doms = CurveDomain.allCases.filter { !c.isIdentity($0) }
                s.append(n + "Curves: " + doms.map { d -> String in
                    let pts = c.points(d).filter { $0.x > 0.001 && $0.x < 0.999 }
                    return d.rawValue + " " + pts.prefix(4).map { String(format: "%.2f→%.2f", $0.x, $0.y) }.joined(separator: ", ")
                        + (pts.count > 4 ? " …" : "")
                }.joined(separator: "; ") + maskTxt)
            case .vectra(let v):
                var parts: [String] = []
                for k in 0..<6 where abs(v.hue[k]) >= 1 || abs(v.saturation[k]) >= 1 {
                    parts.append(String(format: "%@ %+.0f° / %+.0f %%", VectraParams.names[k], v.hue[k], v.saturation[k]))
                }
                let maskTxt = (v.rangeEnabled ? String(format: " [mask %.2f–%.2f, feather %.2f]", v.rangeMin, v.rangeMax, v.feather) : "")
                    + (v.colourRange.enabled ? " [\(v.colourRange.label)]" : "")
                s.append(n + LS("Vector Color Grading: ") + parts.joined(separator: "; ") + maskTxt)
            case .lct(let l):
                s.append(n + String(format: LS("Local Contrast & Texture: texture %.2f, structure %.2f"), l.texture, l.structure))
            case .scnr(let g):
                s.append(n + g.summary)
            case .residue(let r):
                s.append(n + LS("Retouch: {0}", r.summary))
            case .nxt, .lut, .finalTouch: break
            }
        }
        if s.isEmpty { s.append(LS("No changes needed.")) }
        return s
    }
}

/// Which tools the matcher may use.
struct MatchTools: Equatable {
    var nbn = true
    var curves = true
    var vectra = true
    var lct = true
    /// Green cast removal (SCNR), with the amount that brings the image closest.
    var scnr = true
    /// Correct the colour balance per tone with red, green and blue curves (aligned matching only).
    var colourCurves = true
    /// How many correction passes at most.
    var passes = 3
    /// Also try corrections limited to shadows, midtones or highlights (luminance range masks).
    var masks = true
}

// MARK: - Pixel-by-pixel matching (aligned)

struct LabImage {
    var L: [Float], a: [Float], b: [Float]
    /// `gamma: false` gives the Lab space Vector Color Grading works in (values taken as linear); its hue
    /// angles differ from the display Lab used to compare colours.
    init(_ img: AstroImage, gamma: Bool = true) {
        let n = img.planeSize, mono = img.channels < 3
        var L = [Float](repeating: 0, count: n), A = L, B = L
        img.pixels.withUnsafeBufferPointer { sb in
            guard let s = sb.baseAddress else { return }
            L.withUnsafeMutableBufferPointer { lb in
            A.withUnsafeMutableBufferPointer { ab in
            B.withUnsafeMutableBufferPointer { bb in
                guard let pl = lb.baseAddress, let pa = ab.baseAddress, let pb = bb.baseAddress else { return }
                Par.ranges(n) { r in
                    for i in r {
                        let lab = ColorMath.lab(s[i], mono ? s[i] : s[n + i], mono ? s[i] : s[2 * n + i], gamma: gamma)
                        pl[i] = lab.0; pa[i] = lab.1; pb[i] = lab.2
                    }
                }
            }
            }
            }
        }
        self.L = L; self.a = A; self.b = B
    }
}

/// A luminance range mask, the same one Curves and Vector Color Grading use.
struct MatchMask: Equatable {
    var lo: Double
    var hi: Double
    var feather: Double

    /// Weight per pixel (0…1) for `img`.
    func weights(_ img: AstroImage) -> [Float] {
        let n = img.planeSize
        let a = Float(lo), b = Float(hi), f = Float(feather)
        let px = img.pixels, ch = img.channels
        return Par.fill(n) { i in
            let r = px[i]
            let g = ch > 1 ? px[n + i] : r
            let bl = ch > 2 ? px[2 * n + i] : r
            return CurvesOp.rangeMask((r + g + bl) / 3, a, b, f)
        }
    }

    var label: String { String(format: "mask %.2f–%.2f, feather %.2f", lo, hi, feather) }

    /// The main colours of an image as colour range masks: the centre hue of every 60° sector that
    /// holds at least 8 % of the colour (chroma-weighted), ±30° wide with a 30° soft edge.
    static func colourRanges(for img: AstroImage) -> [ColourRange] {
        guard img.channels >= 3 else { return [] }
        let lab = LabImage(img)
        var sum = [Float](repeating: 0, count: 6), cs = sum, sn = sum
        for i in 0..<lab.a.count {
            let a = lab.a[i], b = lab.b[i], c = (a * a + b * b).squareRoot()
            guard c > 4 else { continue }
            var h = atan2f(b, a) * 180 / .pi
            if h < 0 { h += 360 }
            let k = Int((h + 30).truncatingRemainder(dividingBy: 360) / 60) % 6
            sum[k] += c; cs[k] += c * cosf(h * .pi / 180); sn[k] += c * sinf(h * .pi / 180)
        }
        let total = max(1e-6, sum.reduce(0, +))
        return (0..<6).filter { sum[$0] / total >= 0.08 }.map { k in
            var r = ColourRange()
            r.enabled = true
            var h = Double(atan2f(sn[k], cs[k]) * 180 / .pi)
            if h < 0 { h += 360 }
            r.center = (h).rounded(); r.width = 60; r.feather = 30
            return r
        }
    }

    /// Five narrower tone bands (between the 0/20/40/60/80/100 % brightness levels) for a second, finer round.
    static func fineBands(for img: AstroImage) -> [MatchMask] {
        let n = img.planeSize
        var L = [Float](repeating: 0, count: n)
        for i in 0..<n {
            var s: Float = 0
            for c in 0..<min(3, img.channels) { s += img.pixels[c * n + i] }
            L[i] = s / Float(min(3, img.channels))
        }
        L.sort()
        func q(_ p: Double) -> Double { Double(L[min(n - 1, Int(Double(n - 1) * p))]) }
        let qs = [0.0, q(0.2), q(0.4), q(0.6), q(0.8), 1.0]
        return (0..<5).map { MatchMask(lo: $0 == 0 ? 0 : qs[$0], hi: $0 == 4 ? 1 : qs[$0 + 1], feather: 0.2) }
    }

    /// Shadows, midtones and highlights of this image (from its own brightness levels), overlapping.
    static func bands(for img: AstroImage) -> [MatchMask] {
        let n = img.planeSize
        var L = [Float](repeating: 0, count: n)
        for i in 0..<n {
            var s: Float = 0
            for c in 0..<min(3, img.channels) { s += img.pixels[c * n + i] }
            L[i] = s / Float(min(3, img.channels))
        }
        L.sort()
        func q(_ p: Double) -> Double { Double(L[min(n - 1, Int(Double(n - 1) * p))]) }
        let q35 = q(0.35), q70 = q(0.70), q90 = q(0.92)
        _ = q90
        return [MatchMask(lo: 0, hi: q35, feather: 0.25),
                MatchMask(lo: q35, hi: q70, feather: 0.25),
                MatchMask(lo: q70, hi: 1, feather: 0.25)]
    }
}

enum PixelMatch {
    /// Chroma-weighted share of 12 hue ranges (30° each) in the nebula (above the faint background,
    /// below star cores), optionally only where `mask` > 0; sums to 1.
    static func hueShares(_ img0: AstroImage, mask: [Float]?) -> [Float] {
        guard img0.channels >= 3 else { return [Float](repeating: 0, count: 12) }
        let img = mask == nil ? Preview.downsample(img0, maxSide: 400) : img0
        let n = img.planeSize, px = img.pixels
        let lab = LabImage(img)
        var L: [Float] = []
        L.reserveCapacity(n)
        for i in 0..<n where mask == nil || mask![i] > 0 { L.append(lab.L[i]) }
        guard L.count > 100 else { return [Float](repeating: 1 / 12, count: 12) }
        let hi = Quantile.select(&L, 0.993)
        let lo = Quantile.select(&L, 0.15)
        _ = px
        var share = [Float](repeating: 0, count: 12)
        for i in 0..<n where (mask == nil || mask![i] > 0) && lab.L[i] >= lo && lab.L[i] <= hi {
            let a = lab.a[i], b = lab.b[i]
            let c = (a * a + b * b).squareRoot()
            guard c > 2 else { continue }
            var h = atan2f(b, a) * 180 / .pi
            if h < 0 { h += 360 }
            share[min(11, Int(h / 30))] += c * (mask?[i] ?? 1)
        }
        let t = max(1e-6, share.reduce(0, +))
        return share.map { $0 / t }
    }

    static func masked(_ w: [Float], _ m: [Float]) -> [Float] { zip(w, m).map { $1 > 0.5 ? $0 : 0 } }

    /// Box-blurred copy (7 px at working size); with `mask`, ignored pixels do not leak in.
    static func smooth(_ img: AstroImage, mask: [Float]? = nil, size: Int = 7) -> AstroImage {
        let w = img.width, h = img.height, n = img.planeSize
        let k = [Float](repeating: 1 / Float(size), count: size)
        var out = img
        let m = mask.map { $0.map { $0 > 0 ? Float(1) : 0 } }
        let mb = m.map { Filters.convolve($0, width: w, height: h, kernel: k) }
        let planes = Par.map(img.channels) { c -> [Float] in
            var plane = img.plane(c)
            if let m { for i in 0..<n { plane[i] *= m[i] } }
            var b = Filters.convolve(plane, width: w, height: h, kernel: k)
            if let mb { for i in 0..<n { b[i] = mb[i] > 1e-3 ? b[i] / mb[i] : 0 } }
            return b
        }
        for (c, b) in planes.enumerated() { out.pixels.replaceSubrange((c * n)..<((c + 1) * n), with: b) }
        return out
    }

    /// The normalised lines, blurred like the reference.
    /// Tone baseline: one tone curve (the same on every channel) that gives the image the reference's
    /// brightness distribution over the area both cover, matched percentile by percentile. Applied before
    /// anything else, so every later choice (palette, saturation and noise limits, tone masks) starts
    /// from the same tones however the image was stretched. Slopes are kept within 0.4…2.5 and the curve
    /// has few points: it sets the black point and the overall brightness without raising grain and colour
    /// noise (a steeper curve doubled both); the tone curves later in the match do the fine shaping.
    /// `lightness`: the curve is for the Luminance domain (Lab lightness, colour kept), for the image itself;
    /// otherwise for pixel values (RGB/K), for the S, H and O lines.
    static func toneBaseline(_ img: AstroImage, _ ref: AstroImage, _ wt: [Float], lightness: Bool) -> [CurvePoint]? {
        func lum(_ a: AstroImage) -> [Float] {
            let n = a.planeSize, px = a.pixels
            if lightness && a.channels >= 3 { return LabImage(a).L.map { $0 / 100 } }
            if a.channels < 3 { return Array(px[0..<n]) }
            return Par.fill(n) { i in 0.2126 * px[i] + 0.7152 * px[n + i] + 0.0722 * px[2 * n + i] }
        }
        let a = lum(smooth(img)), b = lum(ref)
        guard a.count == b.count, wt.count == a.count else { return nil }
        var xs: [Float] = [], ys: [Float] = []
        xs.reserveCapacity(a.count); ys.reserveCapacity(a.count)
        for i in 0..<a.count where wt[i] > 0 { xs.append(a[i]); ys.append(b[i]) }
        guard xs.count > 500 else { return nil }
        xs.sort(); ys.sort()
        let ps: [Double] = [0.005, 0.05, 0.2, 0.5, 0.8, 0.95, 0.995]
        var out = [CurvePoint(x: 0, y: 0)]
        for p in ps {
            let x = Double(xs[Int(p * Double(xs.count - 1))]), y = Double(ys[Int(p * Double(ys.count - 1))])
            let last = out[out.count - 1]
            guard x - last.x >= 0.04, x < 0.97 else { continue }
            let dx = x - last.x
            // flatter allowed up to the 5th percentile: that is the empty background, where flattening
            // hides nothing, and a hard stretch could not otherwise reach the reference's black
            let minSlope = p <= 0.05 ? 0.15 : 0.4
            let yy = min(0.985, min(last.y + 2.5 * dx, max(last.y + minSlope * dx, y)))
            guard yy > last.y else { continue }
            out.append(CurvePoint(x: x, y: yy))
        }
        out.append(CurvePoint(x: 1, y: 1))
        guard out.count >= 4 else { return nil }
        // nothing to do when the image already has the reference's tones
        if out.allSatisfy({ abs($0.x - $0.y) < 0.01 }) { return nil }
        return out
    }

    static func smoothLines(_ lines: NBNLines, _ q: NBNParams) -> (s: [Float], h: [Float], o: [Float]) {
        let (S, H, O) = NBNOp.normalized(lines, q)
        let k = [Float](repeating: 1 / 7, count: 7)
        let w = lines.width, h = lines.height
        return (Filters.convolve(S, width: w, height: h, kernel: k),
                Filters.convolve(H, width: w, height: h, kernel: k),
                Filters.convolve(O, width: w, height: h, kernel: k))
    }

    /// The SII / Hα / OIII mix that best reproduces the reference's red, green and blue at the same
    /// pixels (least squares, no negative amounts): R, G, B rows × S, H, O columns.
    static func fitMix(_ lines: NBNLines, base q: NBNParams, ref: AstroImage, _ w: [Float]) -> [Double]? {
        let (S, H, O) = smoothLines(lines, q)
        let idx = (0..<w.count).filter { w[$0] > 0 }
        guard idx.count > 500 else { return nil }
        let step = max(1, idx.count / 60_000)
        let rows = stride(from: 0, to: idx.count, by: step).map { idx[$0] }
        let cols = [S, H, O]
        var mix: [Double] = []
        for c in 0..<3 {
            let target = ref.plane(c)
            var active = [0, 1, 2]
            var coef = [Double](repeating: 0, count: 3)
            for _ in 0..<3 {
                let k = active.count
                guard k > 0 else { break }
                var m = [[Double]](repeating: [Double](repeating: 0, count: k), count: k)
                var b = [Double](repeating: 0, count: k)
                for i in rows {
                    let wt = Double(w[i])
                    for (a1, j1) in active.enumerated() {
                        let x1 = Double(cols[j1][i])
                        b[a1] += wt * x1 * Double(target[i])
                        for (a2, j2) in active.enumerated() { m[a1][a2] += wt * x1 * Double(cols[j2][i]) }
                    }
                }
                guard let sol = solve(m, b) else { break }
                coef = [0, 0, 0]
                for (a, j) in active.enumerated() { coef[j] = sol[a] }
                let negative = active.filter { coef[$0] < 0 }
                if negative.isEmpty { break }
                active.removeAll { negative.contains($0) }
                for j in negative { coef[j] = 0 }
            }
            mix += coef.map { min(3, max(0, $0)) }
        }
        return mix.allSatisfy({ $0 == 0 }) ? nil : mix
    }

    /// Weights that give every colour of the reference the same say: pixels of a common colour (e.g. the
    /// large blue areas) count less, rarer ones (the golds and reds along the dust) more.
    static func balancedWeights(_ ref: LabImage, _ w: [Float]) -> [Float] {
        var sector = [Int](repeating: 6, count: w.count)   // 6 = (almost) neutral
        var count = [Double](repeating: 0, count: 7)
        for i in 0..<w.count where w[i] > 0 {
            let c = (ref.a[i] * ref.a[i] + ref.b[i] * ref.b[i]).squareRoot()
            if c > 6 {
                var h = atan2f(ref.b[i], ref.a[i]) * 180 / .pi
                if h < 0 { h += 360 }
                sector[i] = Int((h + 30).truncatingRemainder(dividingBy: 360) / 60) % 6
            }
            count[sector[i]] += 1
        }
        let total = count.reduce(0, +)
        guard total > 0 else { return w }
        let floor = total * 0.03   // tiny colour groups do not get to dominate
        var out = w
        for i in 0..<w.count where w[i] > 0 {
            // square root: rare colours count more, but not so much that a small golden edge
            // decides the colour of all the gas around it
            out[i] = w[i] * Float((total / (7 * max(count[sector[i]], floor))).squareRoot())
        }
        // Tones count equally as well: dark nebulosity has little chroma, so its colour cast barely
        // registers in ΔE and would be left for the bright gas; shadows, midtones and highlights of the
        // reference each get the same share (the shadows a little more).
        let Ls = (0..<w.count).filter { w[$0] > 0 }.map { ref.L[$0] }.sorted()
        if Ls.count > 30 {
            let t1 = Ls[Ls.count / 3], t2 = Ls[2 * Ls.count / 3]
            func band(_ i: Int) -> Int { ref.L[i] < t1 ? 0 : (ref.L[i] < t2 ? 1 : 2) }
            var sum = [Double](repeating: 0, count: 3)
            for i in 0..<w.count where out[i] > 0 { sum[band(i)] += Double(out[i]) }
            let mean = sum.reduce(0, +) / 3
            let share: [Double] = [1.4, 1.0, 1.0]
            for i in 0..<w.count where out[i] > 0 {
                let b = band(i)
                if sum[b] > 0 { out[i] *= Float(mean / sum[b] * share[b]) }
            }
        }
        // Half of the weight follows the area: large, common regions (e.g. the faint gas that fills most
        // of the frame) must not be traded away for a better match of a small, rare colour.
        let (sb, nb) = Par.sum2(w.count) { i -> (Double, Double) in out[i] > 0 ? (Double(out[i]), 1) : (0, 0) }
        let (sw, _) = Par.sum2(w.count) { i -> (Double, Double) in out[i] > 0 ? (Double(w[i]), 1) : (0, 0) }
        if nb > 0, sb > 0, sw > 0 {
            let fb = Float(nb / sb), fw = Float(nb / sw)
            for i in 0..<w.count where out[i] > 0 { out[i] = 0.5 * out[i] * fb + 0.5 * w[i] * fw }
        }
        return out
    }

    /// A mix fitted to the reference's colour *ratios* rather than its brightness: at every pixel the
    /// share of red, green and blue should follow from the shares of SII, Hα and OIII. Brightness is
    /// left to the tone curves. Nudged toward SHO when the data cannot tell.
    static func fitMixChroma(_ lines: NBNLines, base q: NBNParams, ref: AstroImage, _ w: [Float]) -> [Double]? {
        let (S, H, O) = smoothLines(lines, q)
        let R = ref.plane(0), G = ref.plane(1), B = ref.plane(2)
        var idx: [Int] = []
        for i in 0..<w.count {
            guard w[i] > 0 else { continue }
            let lineSum: Float = S[i] + H[i] + O[i]
            let refSum: Float = R[i] + G[i] + B[i]
            if lineSum > 0.05 && refSum > 0.05 { idx.append(i) }
        }
        guard idx.count > 500 else { return nil }
        let step = max(1, idx.count / 60_000)
        var Q = [[Double]](repeating: [Double](repeating: 0, count: 9), count: 9)
        var sumY = 0.0, sumX = [0.0, 0.0, 0.0]
        for t in stride(from: 0, to: idx.count, by: step) {
            let i = idx[t]
            let s0 = Double(S[i]), h0 = Double(H[i]), o0 = Double(O[i])
            let r0 = Double(R[i]), g0 = Double(G[i]), b0 = Double(B[i])
            let xs: Double = s0 + h0 + o0
            let ys: Double = r0 + g0 + b0
            let x: [Double] = [s0 / xs, h0 / xs, o0 / xs]
            let y: [Double] = [r0 / ys, g0 / ys, b0 / ys]
            let wt = Double(w[i])
            sumY += wt * ys
            sumX[0] += wt * s0
            sumX[1] += wt * h0
            sumX[2] += wt * o0
            for c in 0..<3 {
                var row = [Double](repeating: 0, count: 9)
                for c2 in 0..<3 {
                    for j in 0..<3 {
                        let own: Double = c2 == c ? x[j] : 0
                        row[c2 * 3 + j] = own - y[c] * x[j]
                    }
                }
                for a in 0..<9 where row[a] != 0 { for b in 0..<9 { Q[a][b] += wt * row[a] * row[b] } }
            }
        }
        // minimise mᵀQm + λ|m − SHO|² with Σm = 3
        let m0 = NBNParams().mix
        let trace = (0..<9).map { Q[$0][$0] }.reduce(0, +)
        let lambda = max(1e-9, trace * 0.0005)
        var A = Q
        for k in 0..<9 { A[k][k] += lambda }
        guard let u = solve(A, m0.map { $0 * lambda }), let v = solve(A, [Double](repeating: 1, count: 9)) else { return nil }
        let mu = (3 - u.reduce(0, +)) / v.reduce(0, +)
        var m = zip(u, v).map { max(0, $0 + mu * $1) }
        let s = m.reduce(0, +)
        guard s > 0 else { return nil }
        m = m.map { $0 * 3 / s }
        // overall brightness: make the mix about as bright as the reference
        let lineSum = sumX.reduce(0, +)
        var model = 0.0
        for c in 0..<3 { for j in 0..<3 { model += m[c * 3 + j] * sumX[j] } }
        if model > 0, lineSum > 0 {
            let k = min(2, max(0.4, sumY / model))
            m = m.map { min(3, $0 * k) }
        }
        return m
    }

    /// The mix (with offsets, and optionally the curved terms) that reproduces the reference's red, green
    /// and blue best at the same places: weighted least squares on the smoothed lines and reference.
    static func fitMixFull(_ lines: NBNLines, base q: NBNParams, ref: AstroImage, _ w: [Float],
                           curved: Bool) -> (mix: [Double], offset: [Double], quad: [Double])? {
        let (S, H, O) = smoothLines(lines, q)
        var idx: [Int] = []
        for i in 0..<w.count where w[i] > 0 { idx.append(i) }
        guard idx.count > 500 else { return nil }
        let step = max(1, idx.count / 80_000)
        let nf = curved ? 10 : 4
        var M = [[Double]](repeating: [Double](repeating: 0, count: nf), count: nf)
        var rhs = [[Double]](repeating: [Double](repeating: 0, count: nf), count: 3)
        let R = ref.plane(0), G = ref.plane(1), B = ref.plane(2)
        var f = [Double](repeating: 0, count: nf)
        for t in stride(from: 0, to: idx.count, by: step) {
            let i = idx[t]
            let s0 = Double(S[i]), h0 = Double(H[i]), o0 = Double(O[i])
            f[0] = s0; f[1] = h0; f[2] = o0; f[3] = 1
            if curved {
                f[4] = s0 * s0; f[5] = h0 * h0; f[6] = o0 * o0
                f[7] = s0 * h0; f[8] = s0 * o0; f[9] = h0 * o0
            }
            let wt = Double(w[i])
            let y0 = Double(R[i]), y1 = Double(G[i]), y2 = Double(B[i])
            for a in 0..<nf {
                let fa = wt * f[a]
                rhs[0][a] += fa * y0
                rhs[1][a] += fa * y1
                rhs[2][a] += fa * y2
                for b in a..<nf { M[a][b] += fa * f[b] }
            }
        }
        for a in 0..<nf { for b in 0..<a { M[a][b] = M[b][a] } }
        // gently toward plain SHO (and no curved terms) where the data cannot tell, so the fit does not
        // invent large positive and negative amounts that cancel out
        let tr = (0..<nf).map { M[$0][$0] }.reduce(0, +)
        let lambda = tr * 2e-4
        let sho: [Double] = NBNParams().mix
        for a in 0..<nf { M[a][a] += lambda }
        for c in 0..<3 { for a in 0..<3 { rhs[c][a] += lambda * sho[c * 3 + a] } }
        var mix = [Double](repeating: 0, count: 9), off = [Double](repeating: 0, count: 3)
        var quad = [Double](repeating: 0, count: 18)
        for c in 0..<3 {
            guard let sol = solve(M, rhs[c]) else { return nil }
            mix[c * 3] = sol[0]; mix[c * 3 + 1] = sol[1]; mix[c * 3 + 2] = sol[2]
            off[c] = sol[3]
            if curved { for k in 0..<6 { quad[c * 6 + k] = sol[4 + k] } }
        }
        // Negative amounts are allowed (e.g. SII subtracted from blue: tested offline on a blue/orange SHO
        // reference, the best recipe had Hα mostly in blue and SII taken out of it, ΔE 8.6 against 10.9
        // for the best palette); only absurd values, typical of noise or a wrong alignment, are rejected.
        if mix.contains(where: { $0 < -1.5 || $0 > 4 }) || off.contains(where: { abs($0) > 0.5 }) { return nil }
        // large squared terms switch a colour on abruptly along bright fronts (harsh outlines)
        if curved && quad.contains(where: { abs($0) > 1.5 }) { return nil }
        return (mix, off, curved ? quad : [])
    }

    /// Ratio palette: the reference's colour (a*, b*) as a function of this image's line ratios
    /// (log2 SII/Hα, log2 OIII/Hα) and brightness, averaged per cell at the compared places. Unlike a mix
    /// it does not need the lines to look like the reference's channels: where the OIII line carries
    /// little of its own (it mostly follows Hα, as with dual-band filters) the ratios still tell the
    /// golden wall from the blue gas. Empty cells are filled from their neighbours; the table is smoothed.
    static func fitRatioLUT(_ lines: NBNLines, base q: NBNParams, ref: LabImage, _ w: [Float]) -> (lut: [Double], range: [Double])? {
        let (S, H, O) = NBNOp.normalized(lines, q)
        let (u, v, g) = RatioLUT.coords(s: S, h: H, o: O, width: lines.width, height: lines.height, range: nil)
        var idx: [Int] = []
        for i in 0..<w.count where w[i] > 0 { idx.append(i) }
        guard idx.count > 2000 else { return nil }
        func pct(_ x: [Float], _ ps: [Float]) -> [Float] {
            var vals = idx.map { x[$0] }
            vals.sort()
            return ps.map { vals[min(vals.count - 1, max(0, Int($0 * Float(vals.count - 1))))] }
        }
        let ru = pct(u, [0.01, 0.99]), rv = pct(v, [0.01, 0.99]), rg = pct(g, [0.01, 0.995])
        guard ru[1] > ru[0] + 1e-3, rv[1] > rv[0] + 1e-3, rg[1] > rg[0] + 1e-4 else { return nil }
        let range: [Float] = [ru[0], ru[1], rv[0], rv[1], rg[0], rg[1]]
        let nu = RatioLUT.nu, nv = RatioLUT.nv, ng = RatioLUT.ng, cells = nu * nv * ng
        func cell(_ x: Float, _ lo: Float, _ hi: Float, _ m: Int) -> Int {
            Int((min(Float(m - 1), max(0, (x - lo) / (hi - lo) * Float(m - 1)))).rounded())
        }
        var sa = [Double](repeating: 0, count: cells), sb = sa, sw = sa
        var cnt = [Int](repeating: 0, count: cells)
        // the reference's own chroma limit (its 98th percentile), so a few odd cells cannot go beyond it
        var chroma: [Float] = []
        chroma.reserveCapacity(idx.count / 4 + 1)
        for t in stride(from: 0, to: idx.count, by: 4) { let i = idx[t]; chroma.append((ref.a[i] * ref.a[i] + ref.b[i] * ref.b[i]).squareRoot()) }
        chroma.sort()
        let cmax = chroma.isEmpty ? 100 : chroma[Int(0.98 * Float(chroma.count - 1))]
        for i in idx {
            let k = (cell(u[i], range[0], range[1], nu) * nv + cell(v[i], range[2], range[3], nv)) * ng + cell(g[i], range[4], range[5], ng)
            let wt = Double(w[i])
            sa[k] += wt * Double(ref.a[i]); sb[k] += wt * Double(ref.b[i]); sw[k] += wt; cnt[k] += 1
        }
        var A = [Double](repeating: 0, count: cells), B = A
        var known = [Bool](repeating: false, count: cells)
        for k in 0..<cells where cnt[k] >= 15 && sw[k] > 0 { A[k] = sa[k] / sw[k]; B[k] = sb[k] / sw[k]; known[k] = true }
        guard known.filter({ $0 }).count >= 8 else { return nil }
        func id(_ a: Int, _ b: Int, _ c: Int) -> Int { (a * nv + b) * ng + c }
        // fill: repeatedly average the known neighbours (3×3×3)
        for _ in 0..<60 where known.contains(false) {
            var nA = A, nB = B, nK = known
            for a in 0..<nu { for b in 0..<nv { for c in 0..<ng where !known[id(a, b, c)] {
                var ta = 0.0, tb = 0.0, tn = 0.0
                for da in -1...1 { for db in -1...1 { for dc in -1...1 {
                    let x = a + da, y = b + db, z = c + dc
                    guard x >= 0, x < nu, y >= 0, y < nv, z >= 0, z < ng, known[id(x, y, z)] else { continue }
                    ta += A[id(x, y, z)]; tb += B[id(x, y, z)]; tn += 1
                } } }
                if tn > 0 { nA[id(a, b, c)] = ta / tn; nB[id(a, b, c)] = tb / tn; nK[id(a, b, c)] = true }
            } } }
            A = nA; B = nB; known = nK
        }
        // smooth 3×3×3 (edges: nearest)
        var lut = [Double](repeating: 0, count: 2 * cells)
        for a in 0..<nu { for b in 0..<nv { for c in 0..<ng {
            var ta = 0.0, tb = 0.0, tn = 0.0
            for da in -1...1 { for db in -1...1 { for dc in -1...1 {
                let x = min(nu - 1, max(0, a + da)), y = min(nv - 1, max(0, b + db)), z = min(ng - 1, max(0, c + dc))
                ta += A[id(x, y, z)]; tb += B[id(x, y, z)]; tn += 1
            } } }
            var fa = ta / tn, fb = tb / tn
            let ch = (fa * fa + fb * fb).squareRoot()
            if ch > Double(cmax) { fa *= Double(cmax) / ch; fb *= Double(cmax) / ch }
            lut[2 * id(a, b, c)] = fa; lut[2 * id(a, b, c) + 1] = fb
        } } }
        return (lut, range.map { Double($0) })
    }

    /// Gaussian elimination for a small system.
    /// Weights of SII, Hα and OIII (each ≥ 0) whose mix gives the reference's brightness pattern: the
    /// reference lightness is turned back into a grey level and fitted by least squares.
    static func fitLightMix(_ lines: NBNLines, _ q: NBNParams, _ ref: LabImage, _ w: [Float]) -> [Double]? {
        let k = [Float](repeating: 1 / 7, count: 7)
        let W = lines.width, H = lines.height
        let src = [lines.s, lines.h, lines.o].map { Filters.convolve($0, width: W, height: H, kernel: k) }
        func gray(_ L: Float) -> Float {
            let t = (max(0, L) + 16) / 116
            let threshold: Float = 6 / 29
            let slope: Float = 3 * threshold * threshold
            let y = t > threshold ? t * t * t : slope * (t - 4 / 29)
            return powf(max(0, y), 1 / 2.2)
        }
        let step = max(1, w.count / 60_000)
        var active = [true, true, true]
        var sol = [0.0, 0.0, 0.0]
        for _ in 0..<3 {
            let idx = (0..<3).filter { active[$0] }
            guard !idx.isEmpty else { return nil }
            var M = [[Double]](repeating: [Double](repeating: 0, count: idx.count), count: idx.count)
            var b = [Double](repeating: 0, count: idx.count)
            var i = 0
            while i < w.count {
                if w[i] > 0 {
                    let y = Double(gray(ref.L[i])), wt = Double(w[i])
                    for (a, ka) in idx.enumerated() {
                        let xa = Double(src[ka][i])
                        b[a] += wt * xa * y
                        for (c, kc) in idx.enumerated() { M[a][c] += wt * xa * Double(src[kc][i]) }
                    }
                }
                i += step
            }
            for a in 0..<idx.count { M[a][a] += 1e-6 }
            guard let x = solve(M, b) else { return nil }
            sol = [0, 0, 0]
            for (a, ka) in idx.enumerated() { sol[ka] = x[a] }
            let neg = idx.filter { sol[$0] < 0 }
            if neg.isEmpty { break }
            for k in neg { active[k] = false; sol[k] = 0 }
        }
        guard sol.contains(where: { $0 > 0.01 }) else { return nil }
        // the tone curves set the overall brightness; weights above 1 in total would clip the gas flat
        let tot = sol.reduce(0, +)
        return tot > 1 ? sol.map { max(0, $0) / tot } : sol.map { max(0, $0) }
    }

    static func solve(_ m0: [[Double]], _ b0: [Double]) -> [Double]? {
        var m = m0, b = b0
        let n = b.count
        for col in 0..<n {
            guard let piv = (col..<n).max(by: { abs(m[$0][col]) < abs(m[$1][col]) }), abs(m[piv][col]) > 1e-12 else { return nil }
            m.swapAt(col, piv); b.swapAt(col, piv)
            for r in 0..<n where r != col {
                let f = m[r][col] / m[col][col]
                for k in col..<n { m[r][k] -= f * m[col][k] }
                b[r] -= f * b[col]
            }
        }
        return (0..<n).map { b[$0] / m[$0][$0] }
    }

    /// Mean colour difference ΔE (CIE76) over the compared pixels.
    static func deltaE(_ img: AstroImage, _ ref: LabImage, _ w: [Float], colourOnly: Bool = false) -> Float {
        deltaE(lab: LabImage(img), ref, w, colourOnly: colourOnly)
    }

    static func deltaE(lab: LabImage, _ ref: LabImage, _ w: [Float], colourOnly: Bool = false) -> Float {
        let (sum, cnt) = Par.sum2(w.count) { i -> (Double, Double) in
            guard w[i] > 0 else { return (0, 0) }
            let dL = colourOnly ? 0 : lab.L[i] - ref.L[i]
            let da = lab.a[i] - ref.a[i], db = lab.b[i] - ref.b[i]
            return (Double(w[i]) * Double((dL * dL + da * da + db * db).squareRoot()), Double(w[i]))
        }
        return cnt > 0 ? Float(sum / cnt) : 0
    }

    /// A monotone mapping from `x` to `y` (both 0…1): medians of y in bins of x, made non-decreasing,
    /// thinned to a few curve points.
    static func monotoneCurve(_ xs: [Float], _ ys: [Float], _ w: [Float],
                              minSlope: Double = 0.5, maxSlope: Double = 2.0) -> [CurvePoint]? {
        let bins = 24
        // medians per bin from histograms of y (2048 levels over 0…1: a step of 0.0005, far below what
        // a curve can show), filled in one pass without collecting the values
        let levels = 2048
        var hist = [Int32](repeating: 0, count: bins * levels)
        var counts = [Int](repeating: 0, count: bins)
        hist.withUnsafeMutableBufferPointer { hb in
            guard let hp = hb.baseAddress else { return }
            for i in 0..<xs.count where w[i] > 0 {
                let b = min(bins - 1, max(0, Int(xs[i] * Float(bins))))
                let l = min(levels - 1, max(0, Int(ys[i] * Float(levels))))
                hp[b * levels + l] += 1
                counts[b] += 1
            }
        }
        var pts: [(x: Double, y: Double, n: Double)] = []
        for b in 0..<bins where counts[b] >= 25 {
            let half = counts[b] / 2
            var acc = 0, l = 0
            while l < levels - 1 { acc += Int(hist[b * levels + l]); if acc > half { break }; l += 1 }
            let med = (Double(l) + 0.5) / Double(levels)
            pts.append((x: (Double(b) + 0.5) / Double(bins), y: med, n: Double(counts[b])))
        }
        guard pts.count >= 3 else { return nil }
        // pool adjacent violators (weighted)
        var blocks: [(x: Double, y: Double, n: Double)] = []
        for p in pts {
            blocks.append(p)
            while blocks.count > 1 && blocks[blocks.count - 2].y > blocks[blocks.count - 1].y {
                let b2 = blocks.removeLast(), b1 = blocks.removeLast()
                let n = b1.n + b2.n
                blocks.append((x: (b1.x * b1.n + b2.x * b2.n) / n, y: (b1.y * b1.n + b2.y * b2.n) / n, n: n))
            }
        }
        var out = [CurvePoint(x: 0, y: 0)]
        // slope kept between 0.5 and 2.5: a curve that goes almost level wipes out the detail in
        // that range, one that is very steep posterises it
        for b in blocks where b.x - out.last!.x >= 0.06 && b.x < 0.97 {
            let dx = b.x - out.last!.x
            let y = min(0.995, min(out.last!.y + maxSlope * dx, max(out.last!.y + minSlope * dx, b.y)))
            guard y < 0.995 || out.last!.y < 0.99 else { break }
            out.append(CurvePoint(x: b.x, y: y))
        }
        if out.count > 8 {   // keep the curve smooth
            let step = Double(out.count - 1) / 7
            out = (0...7).map { out[min(out.count - 1, Int((Double($0) * step).rounded()))] }
        }
        out.append(CurvePoint(x: 1, y: max(out.last!.y, 1)))
        return out.count >= 3 ? out : nil
    }

    /// A tone curve that gives the image the reference's distribution of brightness (quantile mapping):
    /// the darkest 0.5 %, 5 %, 20 % … of the image land where the reference has them. Unlike averaging
    /// the reference at each brightness, this keeps the reference's contrast: a dark sky and dark dust
    /// lanes stay dark instead of being pulled toward the mean, and the black point can move.
    static func quantileCurve(_ xs: [Float], _ ys: [Float], _ w: [Float], maxSlope: Double = 3.0) -> [CurvePoint]? {
        var a: [Float] = [], b: [Float] = []
        a.reserveCapacity(xs.count); b.reserveCapacity(xs.count)
        for i in 0..<min(xs.count, ys.count) where w[i] > 0 { a.append(xs[i]); b.append(ys[i]) }
        guard a.count > 500 else { return nil }
        a.sort(); b.sort()
        func q(_ v: [Float], _ f: Double) -> Double { Double(v[min(v.count - 1, max(0, Int(f * Double(v.count - 1))))]) }
        var pts = [CurvePoint(x: 0, y: 0)]
        for f in [0.005, 0.05, 0.2, 0.4, 0.6, 0.8, 0.95, 0.995] {
            let x = q(a, f), y = q(b, f)
            guard x > pts.last!.x + 0.025, x < 0.985 else { continue }
            let last = pts.last!
            let yy = min(0.995, max(last.y, min(last.y + maxSlope * (x - last.x), y)))
            pts.append(CurvePoint(x: x, y: yy))
        }
        pts.append(CurvePoint(x: 1, y: 1))
        return pts.count >= 4 ? pts : nil
    }

    static func quantileLuminanceCurve(_ img: AstroImage, _ ref: LabImage, _ w: [Float]) -> CurvesParams? {
        let lab = LabImage(img)
        guard let pts = quantileCurve(lab.L.map { $0 / 100 }, ref.L.map { $0 / 100 }, w) else { return nil }
        var c = CurvesParams()
        c.curves[.luminance] = pts
        return c.isIdentity ? nil : c
    }

    /// Colour per tone from the reference's distribution of red, green and blue: every channel gets the
    /// reference's spread, so a green-grey sky becomes the reference's brown and a grey core its blue.
    static func quantileColourCurves(_ img: AstroImage, _ ref: AstroImage, _ w: [Float]) -> CurvesParams? {
        guard img.channels >= 3, ref.channels >= 3 else { return nil }
        var c = CurvesParams()
        for (k, d) in [CurveDomain.red, .green, .blue].enumerated() {
            if let pts = quantileCurve(img.plane(k), ref.plane(k), w, maxSlope: 2.5) { c.curves[d] = pts }
        }
        return c.isIdentity ? nil : c
    }

    static func luminanceCurve(_ img: AstroImage, _ ref: LabImage, _ w: [Float]) -> CurvesParams? {
        let lab = LabImage(img)
        // gentle: a tone curve steeper than 1.8 posterises and one flatter than 0.7 crushes dark nebulae
        guard let pts = monotoneCurve(lab.L.map { $0 / 100 }, ref.L.map { $0 / 100 }, w, minSlope: 0.7, maxSlope: 1.8) else { return nil }
        var c = CurvesParams()
        c.curves[.luminance] = pts
        return c.isIdentity ? nil : c
    }

    static func colourCurves(_ img: AstroImage, _ ref: AstroImage, _ w: [Float]) -> CurvesParams? {
        guard img.channels >= 3 else { return nil }
        var c = CurvesParams()
        for (k, d) in [CurveDomain.red, .green, .blue].enumerated() {
            // gentler than the tone curve: per-channel curves that bend hard shift hues abruptly
            if let pts = monotoneCurve(img.plane(k), ref.plane(k), w, minSlope: 0.65, maxSlope: 1.6) { c.curves[d] = pts }
        }
        return c.isIdentity ? nil : c
    }

    /// Hue shift and saturation per colour direction, from the differences at the same pixels.
    static func vectra(_ img: AstroImage, _ ref: LabImage, _ w: [Float]) -> VectraParams? {
        guard img.channels >= 3 else { return nil }
        let lab = LabImage(img, gamma: false)   // the tool's own space
        var dh = [[Float]](repeating: [], count: 6), ratio = dh
        for i in 0..<w.count where w[i] > 0 {
            let c1 = (lab.a[i] * lab.a[i] + lab.b[i] * lab.b[i]).squareRoot()
            let c2 = (ref.a[i] * ref.a[i] + ref.b[i] * ref.b[i]).squareRoot()
            guard c1 > 2.5 else { continue }
            var h1 = atan2f(lab.b[i], lab.a[i]) * 180 / .pi
            if h1 < 0 { h1 += 360 }
            let k = Int((h1 + 30).truncatingRemainder(dividingBy: 360) / 60) % 6
            ratio[k].append(c2 / c1)
            if c2 > 3 {
                var h2 = atan2f(ref.b[i], ref.a[i]) * 180 / .pi
                if h2 < 0 { h2 += 360 }
                dh[k].append(LookMatch.hueDiff(h2, h1))
            }
        }
        var v = VectraParams()
        v.shadowAuthority = 20
        let total = ratio.map(\.count).reduce(0, +)
        for k in 0..<6 where total > 0 && Double(ratio[k].count) / Double(total) > 0.02 {
            let r = Quantile.select(&ratio[k], index: ratio[k].count / 2)
            v.saturation[k] = Double(min(50, max(-80, (r - 1) * 100)))
            if dh[k].count > 20 {
                // up to the tool's ±60°; further turns (e.g. green to blue) come from the next pass
                let d = Quantile.select(&dh[k], index: dh[k].count / 2)
                v.hue[k] = Double(min(60, max(-60, d)))
            }
        }
        return v.isIdentity ? nil : v
    }

    struct Shortfall {
        var target: Int          // colour the reference shows more of than the image
        var refShare: Float, imgShare: Float
        var chromaRatio: Float   // reference chroma / image chroma on the vivid pixels
        var sources: [Int]       // the image's colours that sit where the reference shows it
        var params: VectraParams // turns and saturates those colours toward the target
        var region: [Float]      // the vivid pixels of the target colour (the step is judged there)
    }

    /// Under-represented colours, as found by eye with Vector Color Grading: a colour the reference shows
    /// clearly that the image has much less of, or much weaker. Only the reference's VIVID pixels of that
    /// colour count (its most saturated 30 %): a colour such as red also covers lots of brown dust, and
    /// fitted on all of it the turn goes toward the dust (orange) instead of toward the vivid red edges.
    /// For each such colour, the image's colours found on those pixels are turned toward it and saturated
    /// (e.g. orange-peach where the reference has vivid red: Yellow and Red turned negative, saturation
    /// up to +500 %). One result per colour, strongest shortfall first.
    static func underRepresented(_ img: AstroImage, _ ref: LabImage, _ w: [Float]) -> [Shortfall] {
        guard img.channels >= 3 else { return [] }
        let lab = LabImage(img, gamma: false)
        let n = w.count
        func sector(_ h: Float) -> Int { Int((h + 30).truncatingRemainder(dividingBy: 360) / 60) % 6 }
        func hue(_ a: Float, _ b: Float) -> Float { var h = atan2f(b, a) * 180 / .pi; if h < 0 { h += 360 }; return h }
        var c1 = [Float](repeating: 0, count: n), c2 = c1
        var s2 = [Int](repeating: -1, count: n)
        var refC = [Double](repeating: 0, count: 6), imgC = refC
        var perSector = [[Float]](repeating: [], count: 6)
        for i in 0..<n where w[i] > 0 {
            c1[i] = (lab.a[i] * lab.a[i] + lab.b[i] * lab.b[i]).squareRoot()
            c2[i] = (ref.a[i] * ref.a[i] + ref.b[i] * ref.b[i]).squareRoot()
            if c1[i] > 1.5 { imgC[sector(hue(lab.a[i], lab.b[i]))] += Double(w[i] * c1[i]) }
            if c2[i] > 3 {
                let k = sector(hue(ref.a[i], ref.b[i]))
                s2[i] = k
                refC[k] += Double(w[i] * c2[i])
                if perSector[k].count < 200_000 { perSector[k].append(c2[i]) }
            }
        }
        let rt = refC.reduce(0, +), it = imgC.reduce(0, +)
        guard rt > 0, it > 0 else { return [] }
        func median(_ x: [Float]) -> Float { var s = x; return Quantile.select(&s, index: s.count / 2) }
        var out: [Shortfall] = []
        for k in 0..<6 {
            let rs = Float(refC[k] / rt), cs = Float(imgC[k] / it)
            guard rs >= 0.05, perSector[k].count >= 200 else { continue }
            // the vivid pixels of this colour: the reference's most saturated 30 %
            let sorted = perSector[k].sorted()
            let thr = max(3, sorted[Int(Float(sorted.count) * 0.7)])
            var region = [Float](repeating: 0, count: n)
            var refOn = 0.0, imgOn = 0.0
            var dh = [[Float]](repeating: [], count: 6), ratio = dh
            var weight = [Double](repeating: 0, count: 6)
            for i in 0..<n where s2[i] == k && c2[i] >= thr {
                region[i] = 1
                refOn += Double(w[i] * c2[i]); imgOn += Double(w[i] * c1[i])
                guard c1[i] > 1.5 else { continue }   // grey: no hue to turn
                let h1 = hue(lab.a[i], lab.b[i]), j = sector(h1)
                weight[j] += Double(w[i] * c2[i])
                if dh[j].count < 60_000 {
                    dh[j].append(LookMatch.hueDiff(hue(ref.a[i], ref.b[i]), h1))
                    ratio[j].append(c2[i] / c1[i])
                }
            }
            let chromaRatio = imgOn > 0 ? Float(refOn / imgOn) : 9
            // under-represented in share, or clearly weaker where the reference shows it vividly
            guard cs < rs * 0.8 || chromaRatio > 1.3 else { continue }
            let tot = weight.reduce(0, +)
            guard tot > 0 else { continue }
            var v = VectraParams()
            v.shadowAuthority = 20
            var sources: [Int] = []
            for j in 0..<6 where weight[j] / tot >= 0.15 && dh[j].count >= 50 {
                v.hue[j] = Double(min(60, max(-60, median(dh[j]))))
                v.saturation[j] = Double(min(500, max(0, (median(ratio[j]) - 1) * 100)))
                sources.append(j)
            }
            guard !sources.isEmpty, !v.isIdentity else { continue }
            out.append(Shortfall(target: k, refShare: rs, imgShare: cs, chromaRatio: chromaRatio,
                                 sources: sources, params: v, region: region))
        }
        return out.sorted { $0.chromaRatio > $1.chromaRatio }
    }
}

// MARK: - Matcher

enum Matcher {
    /// Progress of the running analysis, 0…1 (only ever moves forward). Read by the Match window.
    static let fraction = LockedValue<Double>(0)
    static func resetProgress() { fraction.update { _ in (0, ()) } }
    static func setProgress(_ f: Double) { fraction.update { (max($0, min(1, f)), ()) } }
    /// Adds `d` but never beyond `cap` (for steps whose number is not known in advance).
    static func addProgress(_ d: Double, cap: Double) { fraction.update { (max($0, min(cap, $0 + d)), ()) } }
    static var progressValue: Double { fraction.update { ($0, $0) } }
    /// Moves for fine-tuning NarrowbandNormalization (coordinate descent).
    static func nbnMoves(_ q: NBNParams, _ step: Double) -> [NBNParams] {
                    var out: [NBNParams] = []
                    for which in 0..<14 {
                        for dir in [1.0, -1.0] {
                            var t = q
                            switch which {
                            case 0: t.siiBoost = min(4, max(0.3, t.siiBoost + dir * step))
                            case 1: t.oiiiBoost = min(4, max(0.3, t.oiiiBoost + dir * step))
                            case 2: t.scnr = min(1, max(0, t.scnr + dir * step * 1.25))
                            case 3: t.shadowPoint = min(0.4, max(0, t.shadowPoint + dir * step * 0.25))
                            case 4:
                                guard t.palette.usesSyntheticGreen else { continue }
                                t.blendAmount = min(1, max(0, t.blendAmount + dir * step))
                            case 5: t.highlightReduction = min(1, max(0.3, t.highlightReduction + dir * step * 0.5))
                            case 12, 13:
                                // diagonal: a line's black point and boost together (black point up removes
                                // it from the faint gas, the boost keeps it on the bright parts)
                                if t.lineBlack.count != 3 { t.lineBlack = [0, 0, 0] }
                                let li = which == 12 ? 0 : 2
                                t.lineBlack[li] = min(0.8, max(0, t.lineBlack[li] + dir * step * 0.25))
                                if li == 0 { t.siiBoost = min(4, max(0.3, t.siiBoost + dir * step)) }
                                else { t.oiiiBoost = min(4, max(0.3, t.oiiiBoost + dir * step)) }
                            case 6, 7, 8:
                                // a line's own black point: SII (or OIII) colouring only where it is strong
                                if t.lineBlack.count != 3 { t.lineBlack = [0, 0, 0] }
                                t.lineBlack[which - 6] = min(0.8, max(0, t.lineBlack[which - 6] + dir * step * 0.25))
                            default:
                                guard t.lightness == .mix else { continue }
                                if t.lightMix.count != 3 { t.lightMix = NBNParams().lightMix }
                                t.lightMix[which - 9] = min(1, max(0, t.lightMix[which - 9] + dir * step * 0.5))
                                // weights above 1 in total clip the bright gas to a flat white
                                let tot = t.lightMix.reduce(0, +)
                                if tot > 1 { t.lightMix = t.lightMix.map { $0 / tot } }
                            }
                            out.append(t)
                        }
                    }
                    return out
                }
    /// Coordinate descent: every move of a sweep (from `moves(current, step)`) is evaluated at the same
    /// time on all cores, the best one is taken when it lowers the error below `accept` × the current
    /// error; otherwise the step is halved, until it falls below `minStep`.
    static func descend<P: Equatable>(_ start: P, err e0: Float, step s0: Double, minStep: Double, maxSweeps: Int = 40,
                                      accept: Float, eval: (P) -> Float, moves: (P, Double) -> [P]) -> (P, Float) {
        var cur = start, e = e0, step = s0
        for _ in 0..<maxSweeps {
            if Abort.requested { break }   // Esc: the result is no longer wanted
            let cands = moves(cur, step).filter { $0 != cur }
            let errs = Par.map(cands.count) { eval(cands[$0]) }
            if let i = errs.indices.min(by: { errs[$0] < errs[$1] }), errs[i] < e * accept {
                cur = cands[i]; e = errs[i]
            } else {
                step /= 2
                if step < minStep { break }
            }
        }
        return (cur, e)
    }

    /// Searches settings for the allowed tools so the image looks as much like the reference as possible.
    /// Works on small copies; `lines` (S, H, O) are needed for NarrowbandNormalization; `stars` (the image
    /// with stars, same framing) lets it align the reference first and compare pixel by pixel.
    /// Aligns the reference onto the image at matching size (stars first, else the nebula's structure).
    static func alignReference(current cur0: AstroImage, stars: AstroImage?, reference: AstroImage,
                               moreStars: [AstroImage] = [],
                               progress: (String) -> Void) -> AlignedReference? {
        let current = Preview.downsample(cur0, maxSide: LookMatch.workSide)
        progress(LS("Aligning the reference…"))
        setProgress(0.01)
        // the star layer first; if its stars do not match (some star removers leave nebula fragments in
        // their star layer, which look like extra stars), the stretched image that still has its stars
        for s in [stars].compactMap({ $0 }) + moreStars {
            if let a = StarAlign.align(work: current, stars: s, reference: reference) { return a }
        }
        progress(LS("Aligning by the nebula's structure…"))
        return StarAlign.alignByStructure(work: current, reference: reference)
    }

    /// Searches settings for the allowed tools so the image looks as much like the reference as possible,
    /// pixel by pixel against the aligned reference. Works on small copies; `lines` (S, H, O) are needed
    /// for NarrowbandNormalization.
    static func propose(current cur0: AstroImage, lines lines0: NBNLines?, aligned: AlignedReference,
                        reference: AstroImage, tools: MatchTools, baseNBN: NBNParams,
                        progress: @escaping (String) -> Void) -> MatchProposal {
        let side = LookMatch.workSide
        let current = Preview.downsample(cur0, maxSide: side)
        // statistics computed once for the whole match (every NarrowbandNormalization candidate uses them)
        let lines = lines0.map { $0.downsampled(maxSide: side).withStats() }
        let linesOK = lines.map { $0.width == current.width && $0.height == current.height } ?? false
        let useLines = linesOK ? lines : nil
        // Every distinct candidate is finished: the score after refining predicts the end result poorly
        // (a custom mix ranked low there ended best after all corrections), so picking only the leaders
        // made the result depend on small differences such as the stretch. The best end result is kept.
        let cache = CandidateCache()
        let first = matchAligned(current, lines: useLines, aligned: aligned, fullReference: reference, tools: tools,
                                 baseNBN: baseNBN, pick: 0, cache: cache, progress: progress)
        let n = cache.distinct.count
        guard n >= 2, !Abort.requested else { return first }
        let t0 = CFAbsoluteTimeGetCurrent()
        var results = [first]
        for k in 1..<n {
            if Abort.requested { break }
            results.append(matchAligned(current, lines: useLines, aligned: aligned, fullReference: reference, tools: tools,
                                        baseNBN: baseNBN, pick: k, cache: cache,
                                        progress: { progress(LS("Palette {0} of {1}: ", k + 1, n) + $0) }))
        }
        func ordinal(_ i: Int) -> String {
            let k = i + 1
            return "\(k)" + (k == 1 ? "st" : k == 2 ? "nd" : k == 3 ? "rd" : "th")
        }
        let ranks = results.indices.map(ordinal)
        let bi = results.indices.min { results[$0].scoreAfter < results[$1].scoreAfter } ?? 0
        var best = results[bi]
        best.diagnostics.append("Best of all \(results.count) palette candidates (in their order after refining), after all corrections: "
            + results.enumerated().map { ranks[$0.offset] + String(format: " %.2f", $0.element.scoreAfter) }.joined(separator: ", ")
            + " → kept the " + ranks[bi])
        best.timings.append((stage: "Finishing the other \(results.count - 1) palette candidates", seconds: CFAbsoluteTimeGetCurrent() - t0))
        return best
    }

    /// The refined palette candidates, kept so the next-best ones can be finished without trying the
    /// palettes again.
    final class CandidateCache: @unchecked Sendable {
        var refined: [(ops: [ToolOp], img: AstroImage, err: Float)]?
        var boxes: [MatchDiag]?
        /// Indices into `refined`, best first, without near-duplicates (same score).
        var distinct: [Int] = []
    }

    /// Pixel-by-pixel: every step is fitted to the differences at the same places, in passes.
    /// `pick` chooses which of the refined palette candidates (0 = best, without duplicates) is finished.
    static func matchAligned(_ current0: AstroImage, lines lines0: NBNLines?, aligned: AlignedReference, fullReference: AstroImage,
                             tools: MatchTools, baseNBN base0: NBNParams, pick: Int = 0, cache: CandidateCache? = nil,
                             progress progress0: @escaping (String) -> Void) -> MatchProposal {
        // timing of every stage (the progress messages mark them) and of the candidate scoring
        let prof = MatchProfile()
        let progress: (String) -> Void = { msg in prof.phase(msg); progress0(msg) }
        prof.phase("Preparing the comparison")
        // Start from clean NarrowbandNormalization settings: the open tool may still carry SCNR, shadow
        // point, a custom mix or blend settings from an earlier image or match (SCNR would remove exactly
        // the green of a Hubble-style SHO reference). Only the clipping protection is kept.
        var baseNBN = NBNParams()
        baseNBN.protection = base0.protection; baseNBN.knee = base0.knee
        let ref = aligned.ref
        // Colours are compared on slightly blurred images: the reference was made from heavily
        // noise-reduced data, and pixel noise (especially in OIII) must not decide the fit.
        let refS = PixelMatch.smooth(ref, mask: aligned.weight)
        let refLab = LabImage(refS)
        // the reference in Vector Color Grading's own colour space, so its fitted hue turns and
        // saturation land on the colours the tool actually changes
        let refLabV = LabImage(refS, gamma: false)
        // every colour of the reference counts equally, so small golden or red areas are not outvoted
        let w = PixelMatch.balancedWeights(refLab, aligned.weight)
        // Tone baseline first: the image (and the S, H, O lines) get the reference's brightness distribution,
        // so the match does not depend on how the image was stretched. Becomes the proposal's first step.
        // The image gets it on its lightness only (Luminance curve: colours keep their strength, so the
        // saturation cap and the colour checks are not misled by colour a steep RGB curve would add);
        // the lines, which hold no colour of their own, get it on their values.
        let colourImage = current0.channels >= 3
        let basePts: [CurvePoint]? = tools.curves ? PixelMatch.toneBaseline(current0, refS, aligned.weight, lightness: colourImage) : nil
        let baseCurve: CurvesParams? = basePts.map { (pts: [CurvePoint]) -> CurvesParams in
            var c = CurvesParams(); c.curves[colourImage ? .luminance : .rgbk] = pts; return c
        }
        let linePts: [CurvePoint]? = (tools.curves && lines0 != nil) ? PixelMatch.toneBaseline(current0, refS, aligned.weight, lightness: false) : nil
        var baseTone: [Double] = []
        for pt in linePts ?? [] { baseTone += [pt.x, pt.y] }
        let current = baseCurve.map { CurvesOp.apply(current0, $0) } ?? current0
        let lines: NBNLines? = baseTone.isEmpty ? lines0 : lines0.map { $0.toned(baseTone).withStats() }
        // Clipped colours look flat and posterised but barely change the (smoothed) average colour
        // difference, so they are penalised separately, beyond what the reference itself has. A pixel
        // counts as clipped when a channel hits its maximum, or when saturation has pushed a channel of a
        // clearly coloured pixel to zero (out of gamut at the bottom).
        func clipped(_ img: AstroImage) -> Float {
            let n = img.planeSize
            guard img.channels >= 3 else { return 0 }
            let px = img.pixels, wt = aligned.weight
            let (c, t) = Par.sum2(n) { i -> (Double, Double) in
                guard wt[i] > 0 else { return (0, 0) }
                let r = px[i], g = px[n + i], b = px[2 * n + i]
                let hi = max(r, max(g, b)), lo = min(r, min(g, b))
                guard hi > 0.06 else { return (0, 0) }
                return ((hi >= 0.985 || (lo <= 0.002 && hi - lo > 0.2)) ? 1 : 0, 1)
            }
            return t > 0 ? Float(c / t) : 0
        }
        let refClip = clipped(ref)
        func clipPenalty(_ img: AstroImage) -> Float {
            let x = max(0, clipped(img) - refClip - 0.001)
            return 250 * x + 2000 * x * x
        }
        // Fine detail (luminance minus its 5 px blur): steps that flatten tones (a curve that is almost
        // level over a range) or smear the nebula lower it; the colour comparison on blurred images
        // cannot see that, so a loss of more than 10 % against the image before matching is penalised.
        let darkHalf: [Bool] = {
            let n = current.planeSize, ch = min(3, current.channels), px = current.pixels
            let L = (0..<n).map { i -> Float in var v: Float = 0; for c in 0..<ch { v += px[c * n + i] }; return v / Float(ch) }
            let med = L.sorted()[n / 2]
            return L.map { $0 < med }
        }()
        func detail(_ img: AstroImage) -> [Float] {
            let n = img.planeSize, wd = img.width, ht = img.height
            let ch = min(3, img.channels), px = img.pixels, wt = aligned.weight
            let L0 = Par.fill(n) { i in
                var v: Float = 0
                for c in 0..<ch { v += px[c * n + i] }
                return v / Float(ch)
            }
            // Measured on brightness ranks (the image's own cumulative histogram), not on brightness: any
            // tone curve that keeps tones apart leaves the ranks unchanged, so darkening the dark lanes the
            // way the reference does costs nothing; a curve that runs flat (tones merged, crushed to black)
            // or smearing does lower it.
            let bins = 4096
            var hist = [Int](repeating: 0, count: bins)
            for i in 0..<n where wt[i] > 0 { hist[min(bins - 1, max(0, Int(L0[i] * Float(bins - 1))))] += 1 }
            var cdf = [Float](repeating: 0, count: bins)
            let total = Float(max(1, hist.reduce(0, +)))
            var run = 0
            for b in 0..<bins { cdf[b] = (Float(run) + 0.5 * Float(hist[b])) / total; run += hist[b] }
            let L = Par.fill(n) { i in cdf[min(bins - 1, max(0, Int(L0[i] * Float(bins - 1))))] }
            let k = [Float](repeating: 0.2, count: 5)
            let B = Filters.convolve(L, width: wd, height: ht, kernel: k)
            // dark and bright half separately (split at the brightness median of the image before
            // matching): brightening the gas must not hide that the dark nebulae were crushed flat
            let (sd, td) = Par.sum2(n) { i -> (Double, Double) in wt[i] > 0 && darkHalf[i] ? (Double(abs(L[i] - B[i])), 1) : (0, 0) }
            let (sb, tb) = Par.sum2(n) { i -> (Double, Double) in wt[i] > 0 && !darkHalf[i] ? (Double(abs(L[i] - B[i])), 1) : (0, 0) }
            return [td > 0 ? Float(sd / td) : 0, tb > 0 ? Float(sb / tb) : 0]
        }
        // never ask for more detail than the reference itself shows (it is usually noise-reduced harder)
        let detailRef = detail(aligned.ref)
        let detail0 = zip(detail(current), detailRef).map { (pair: (Float, Float)) -> Float in
            max(1e-6, pair.1 > 0 ? min(pair.0, 1.1 * pair.1) : pair.0)
        }
        func detailPenalty(_ img: AstroImage) -> Float {
            let d = detail(img)
            return 25 * (max(0, 0.9 - d[0] / detail0[0]) + max(0, 0.9 - d[1] / detail0[1]))
        }
        // Harsh borders and colour speckle: fine colour detail (a and b minus their 5 px blur) relative to
        // the colour strength. Masks that follow noisy brightness, or curves that bend hard, raise it;
        // more than 30 % above the image before matching is penalised.
        func speckle(_ img: AstroImage) -> Float {
            guard img.channels >= 3 else { return 0 }
            let lab = LabImage(img), wd = img.width, ht = img.height, wt = aligned.weight
            let k = [Float](repeating: 0.2, count: 5)
            let A = Filters.convolve(lab.a, width: wd, height: ht, kernel: k)
            let B = Filters.convolve(lab.b, width: wd, height: ht, kernel: k)
            let (hp, n1) = Par.sum2(lab.a.count) { i -> (Double, Double) in
                wt[i] > 0 ? (Double(abs(lab.a[i] - A[i]) + abs(lab.b[i] - B[i])), 1) : (0, 0)
            }
            let (ch, _) = Par.sum2(lab.a.count) { i -> (Double, Double) in
                wt[i] > 0 ? (Double((A[i] * A[i] + B[i] * B[i]).squareRoot()), 1) : (0, 0)
            }
            guard n1 > 0 else { return 0 }
            return Float((hp / n1) / (ch / n1 + 2))
        }
        // The speckle is compared with the image the corrections start from (the NarrowbandNormalization
        // result, not step 9): SII and OIII are noisier than Hα, so a palette that uses them has more colour
        // speckle by nature, and comparing with step 9 would push the match to HOO and grey colours.
        var speckleBase = max(1e-4, speckle(current))
        // the reference's own grain: a step may raise the speckle up to what the reference shows
        // (contrast that the reference has always brings some), not only 30 % over the start
        let refSpeckle = speckle(ref)
        func noisePenalty(_ sp: Float, _ sb: Float) -> Float {
            let allowed = max(1.3 * sb, 1.1 * refSpeckle)
            return 20 * max(0, sp / allowed - 1)
        }
        // Outside the reference's overlap nothing is compared pixel by pixel, so colours there could end
        // up anywhere (e.g. pink SII-rich gas the reference never shows). There the result's colour
        // distribution (chroma-weighted hue shares) is held to the reference's as a whole.
        let refShares = PixelMatch.hueShares(fullReference, mask: nil)
        // Outside pixels count by brightness: the faint background there (a large share of the area,
        // barely coloured in either image) counts a quarter, the nebula itself fully, so a step that
        // neutralises the background is not held back by it.
        let outside: [Float] = {
            let n = current.planeSize, ch = min(3, current.channels), px = current.pixels
            let L = (0..<n).map { i -> Float in var v: Float = 0; for c in 0..<ch { v += px[c * n + i] }; return v / Float(ch) }
            var vals: [Float] = []
            for i in 0..<n where aligned.weight[i] <= 0 { vals.append(L[i]) }
            guard vals.count > 100 else { return aligned.weight.map { $0 > 0 ? 0 : 1 } }
            vals.sort()
            let lo = vals[Int(0.4 * Float(vals.count - 1))], hi = max(lo + 1e-4, vals[Int(0.85 * Float(vals.count - 1))])
            return (0..<n).map { i -> Float in
                guard aligned.weight[i] <= 0 else { return 0 }
                let t = min(1, max(0, (L[i] - lo) / (hi - lo)))
                return 0.25 + 0.75 * t * t * (3 - 2 * t)
            }
        }()
        let outsideShare = Float(aligned.weight.filter { $0 <= 0 }.count) / Float(max(1, aligned.weight.count))
        func outsidePenalty(_ img: AstroImage) -> Float {
            guard outsideShare > 0.1, img.channels >= 3 else { return 0 }
            let s = PixelMatch.hueShares(img, mask: outside)
            var d: Float = 0
            for k in 0..<s.count { d += abs(s[k] - refShares[k]) }
            return 8 * outsideShare * d
        }
        // Dark nebulae: crushing them to black with a hard edge barely moves the colour average, so the
        // reference's darker third is checked on its own: (1) not darker than the reference by more than
        // a few lightness units, (2) keeping at least 70 % of the reference's spread of tones there, and
        // (3) edges from dark to bright no steeper than 1.4× the reference's.
        let darkMask: [Bool] = {
            var vals: [Float] = []
            for i in 0..<refLab.L.count where aligned.weight[i] > 0 { vals.append(refLab.L[i]) }
            guard vals.count > 1000 else { return [Bool](repeating: false, count: refLab.L.count) }
            vals.sort()
            let t = vals[Int(0.35 * Float(vals.count - 1))]
            return (0..<refLab.L.count).map { aligned.weight[$0] > 0 && refLab.L[$0] <= t }
        }()
        let edgeMask: [Bool] = {
            var vals: [Float] = []
            for i in 0..<refLab.L.count where aligned.weight[i] > 0 { vals.append(refLab.L[i]) }
            guard vals.count > 1000 else { return [Bool](repeating: false, count: refLab.L.count) }
            vals.sort()
            let lo = vals[Int(0.15 * Float(vals.count - 1))], hi = vals[Int(0.6 * Float(vals.count - 1))]
            return (0..<refLab.L.count).map { aligned.weight[$0] > 0 && refLab.L[$0] > lo && refLab.L[$0] < hi }
        }()
        func spread(_ L: [Float]) -> Float {
            var v: [Float] = []
            v.reserveCapacity(L.count / 2)
            for i in 0..<L.count where darkMask[i] { v.append(L[i]) }
            guard v.count > 200 else { return 0 }
            let hi = Quantile.select(&v, 0.75)
            return hi - Quantile.select(&v, 0.1)
        }
        func edgeSteepness(_ L: [Float], _ wd: Int, _ ht: Int) -> Float {
            var sum: Double = 0, n = 0.0
            for y in 1..<(ht - 1) {
                for x in 1..<(wd - 1) {
                    let i = y * wd + x
                    guard edgeMask[i] else { continue }
                    sum += Double(abs(L[i + 1] - L[i - 1]) + abs(L[i + wd] - L[i - wd])); n += 1
                }
            }
            return n > 0 ? Float(sum / n) : 0
        }
        let refSpread = spread(refLab.L)
        let refEdge = edgeSteepness(refLab.L, ref.width, ref.height)
        func shadowPenalty(_ img: AstroImage) -> Float {
            shadowPenalty(lab: LabImage(PixelMatch.smooth(img)), img.width, img.height)
        }
        // Black floor: the darkest tones (1st and 3rd percentile of lightness over the overlap). A curve that
        // pulls them below the reference's crushes the darkest parts of dark nebulae into black blotches,
        // which the averages (dark lanes as a whole) hardly notice.
        func lowQuantiles(_ L: [Float]) -> (Float, Float) {
            var v: [Float] = []
            let step = max(1, L.count / 80000)
            var i = 0
            while i < L.count { if aligned.weight[i] > 0 { v.append(L[i]) }; i += step }
            guard v.count > 200 else { return (0, 0) }
            v.sort()
            return (v[v.count / 100], v[3 * v.count / 100])
        }
        let refLow = lowQuantiles(refLab.L)
        // Faint-gas hue: which colour the faint gas has WHERE it is (blue-grey here, brown there), judged on
        // the hue direction only, so a palette or black point that puts the reference's colours in the
        // right faint areas is rewarded even before the brightness fits. The faint gas: the reference's
        // tones between its 25th and 70th percentile, weighted by how colourful the reference is there.
        let faintMask: [Bool] = {
            var v: [Float] = []
            for i in 0..<refLab.L.count where aligned.weight[i] > 0 { v.append(refLab.L[i]) }
            guard v.count > 300 else { return [Bool](repeating: false, count: refLab.L.count) }
            v.sort()
            let lo = v[v.count / 4], hi = v[7 * v.count / 10]
            return (0..<refLab.L.count).map { i in aligned.weight[i] > 0 && refLab.L[i] >= lo && refLab.L[i] <= hi }
        }()
        func faintHuePenalty(_ lab: LabImage) -> Float {
            var sum: Double = 0, wsum: Double = 0
            let step = max(1, lab.L.count / 60000)
            var i = 0
            while i < lab.L.count {
                if faintMask[i] {
                    let ar = refLab.a[i], br = refLab.b[i]
                    let cr = (ar * ar + br * br).squareRoot()
                    let wgt = min(1, cr / 8)
                    if wgt > 0.05 {
                        let a = lab.a[i], b = lab.b[i], c = max(2, (a * a + b * b).squareRoot())
                        let ur = (ar / max(2, cr), br / max(2, cr)), ui = (a / c, b / c)
                        let d = ((ur.0 - ui.0) * (ur.0 - ui.0) + (ur.1 - ui.1) * (ur.1 - ui.1)).squareRoot()
                        sum += Double(d * wgt); wsum += Double(wgt)
                    }
                }
                i += step
            }
            return wsum > 0 ? Float(3 * sum / wsum) : 0
        }
        func shadowPenalty(lab: LabImage, _ wd: Int, _ ht: Int) -> Float {
            let p = shadowParts(lab: lab, wd, ht)
            return p.crush + p.lift + p.floor + p.flat + p.edges
        }
        /// The shadow penalty's parts (already weighted), for the log.
        func shadowParts(lab: LabImage, _ wd: Int, _ ht: Int) -> (crush: Float, lift: Float, floor: Float, flat: Float, edges: Float) {
            guard refSpread > 0.5 else { return (0, 0, 0, 0, 0) }
            let L = lab.L
            let low = lowQuantiles(L)
            let floor = 1.5 * max(0, refLow.0 - low.0 - 1) + 1.0 * max(0, refLow.1 - low.1 - 1)
            var crush: Double = 0, n = 0.0
            for i in 0..<L.count where darkMask[i] { crush += Double(max(0, refLab.L[i] - L[i] - 3)); n += 1 }
            let c = n > 0 ? Float(crush / n) : 0
            // the other way round too: dark nebulae lifted to grey (the reference keeps them near black)
            var lift: Double = 0, tint: Double = 0
            for i in 0..<L.count where darkMask[i] {
                lift += Double(max(0, L[i] - refLab.L[i] - 3))
                // colour in the dark nebulae beyond the reference's: brown or teal haze in lanes the
                // reference keeps neutral makes them look lifted even at the same lightness
                let c = (lab.a[i] * lab.a[i] + lab.b[i] * lab.b[i]).squareRoot()
                let cr = (refLab.a[i] * refLab.a[i] + refLab.b[i] * refLab.b[i]).squareRoot()
                tint += Double(max(0, c - cr - 1))
            }
            let l = n > 0 ? Float(lift / n) : 0
            let tn = n > 0 ? Float(tint / n) : 0
            let flat = max(0, 0.7 - spread(L) / refSpread)
            let steep = refEdge > 0 ? edgeSteepness(L, wd, ht) / refEdge : 1
            // edges far harsher than the reference's, or far softer (dark lanes melting into the gas)
            let e = max(0, steep - 1.4) + max(0, 0.75 - steep)
            _ = tn   // shown in the log only: as a score it pushed the palette to brown and lost the blue
            return (1.0 * c, 0.5 * l, floor, 20 * flat, 10 * e)
        }
        // Harsh colour transitions: a colour that switches on abruptly (e.g. a thin saturated red outline
        // along a bright front where the reference's red fills the whole front and fades out) is measured
        // as the steepest colour change (95th percentile of the a*, b* gradient on the smoothed images) and
        // may be at most 1.3× the reference's.
        func colourEdge(_ lab: LabImage, _ wd: Int, _ ht: Int) -> Float {
            var g: [Float] = []
            g.reserveCapacity(wd * ht / 4)
            for y in stride(from: 2, to: ht - 2, by: 2) {
                for x in stride(from: 2, to: wd - 2, by: 2) {
                    let i = y * wd + x
                    guard aligned.weight[i] > 0 else { continue }
                    let da = (lab.a[i + 2] - lab.a[i - 2]), db = (lab.b[i + 2] - lab.b[i - 2])
                    let ea = (lab.a[i + 2 * wd] - lab.a[i - 2 * wd]), eb = (lab.b[i + 2 * wd] - lab.b[i - 2 * wd])
                    g.append((da * da + db * db + ea * ea + eb * eb).squareRoot())
                }
            }
            guard g.count > 200 else { return 0 }
            return Quantile.select(&g, 0.95)
        }
        let refColourEdge = colourEdge(refLab, ref.width, ref.height)
        func colourEdgePenalty(_ img: AstroImage) -> Float {
            colourEdgePenalty(lab: LabImage(PixelMatch.smooth(img)), img.width, img.height)
        }
        func colourEdgePenalty(lab: LabImage, _ wd: Int, _ ht: Int) -> Float {
            guard refColourEdge > 0.5 else { return 0 }
            let e = colourEdge(lab, wd, ht)
            return 10 * max(0, e / refColourEdge - 1.3)
        }
        // Tone and colour distribution: per-pixel ΔE rewards an average, milky result (every pixel halfway
        // between dark lanes and bright gas scores well). The spread of lightness and chroma over the
        // overlap (19 quantiles each) is compared with the reference's as a whole, so contrast and
        // colour strength count too.
        let qLevels: [Float] = (1...19).map { Float($0) * 0.05 }
        func distribution(_ lab: LabImage) -> (L: [Float], C: [Float]) {
            let n = lab.L.count, step = max(1, n / 60000)
            var Ls: [Float] = [], Cs: [Float] = []
            Ls.reserveCapacity(n / step + 1); Cs.reserveCapacity(n / step + 1)
            var i = 0
            while i < n {
                if aligned.weight[i] > 0 {
                    Ls.append(lab.L[i]); Cs.append((lab.a[i] * lab.a[i] + lab.b[i] * lab.b[i]).squareRoot())
                }
                i += step
            }
            guard Ls.count > 200 else { return ([], []) }
            Ls.sort(); Cs.sort()
            let m = Float(Ls.count - 1)
            return (qLevels.map { Ls[Int($0 * m)] }, qLevels.map { Cs[Int($0 * m)] })
        }
        let refDist = distribution(refLab)
        func distributionPenalty(_ lab: LabImage) -> Float {
            guard !refDist.L.isEmpty else { return 0 }
            let d = distribution(lab)
            guard d.L.count == refDist.L.count else { return 0 }
            var sL: Float = 0, sC: Float = 0
            for k in 0..<d.L.count { sL += abs(d.L[k] - refDist.L[k]); sC += abs(d.C[k] - refDist.C[k]) }
            return 0.5 * (sL + sC) / Float(d.L.count)
        }
        // Saturation cap from the reference: how much stronger its vivid colours (90th percentile chroma)
        // are than the image's; a vivid reference may be approached further than the usual ×1.6.
        func chroma90(_ lab: LabImage) -> Float {
            let d = distribution(lab)
            return d.C.count > 17 ? d.C[17] : 0
        }
        let refChroma90 = chroma90(refLab)
        func capFor(_ img: AstroImage) -> Double {
            let c = chroma90(LabImage(PixelMatch.smooth(img)))
            guard c > 1, refChroma90 > 1 else { return 1.6 }
            return min(3.0, max(1.6, 1.25 * Double(refChroma90 / c)))
        }
        var satCap = capFor(current)
        // Per colour: a colour the reference shows much stronger than the image (its average chroma in
        // that hue range, over the area both cover) may be raised further than the overall cap, up to
        // 1.25× the gap and at most ×3.5. Colours the reference barely has keep the overall cap.
        let capMask = LookMatch.measureMask(aligned.weight, width: ref.width, height: ref.height)
        let refHueLook = LookMatch.measure(refS, mask: capMask)
        func capsFor(_ img: AstroImage, overall: Double) -> [Double] {
            let look = LookMatch.measure(PixelMatch.smooth(img), mask: capMask)
            return (0..<6).map { (k: Int) -> Double in
                guard refHueLook.hueShare[k] > 0.03, look.chroma[k] > 1, refHueLook.chroma[k] > 1 else { return overall }
                return min(3.5, max(overall, 1.25 * Double(refHueLook.chroma[k] / look.chroma[k])))
            }
        }
        var satCaps = capsFor(current, overall: satCap)
        func capsText() -> String {
            (0..<6).map { VectraParams.names[$0] + String(format: " ×%.2f", satCaps[$0]) }.joined(separator: ", ")
        }
        /// Colour difference plus all checks, part by part. The image is blurred and converted to Lab once,
        /// and the comparison and the shadow and colour-edge checks share that.
        func terms(_ img: AstroImage, _ sb: Float) -> MatchTerms {
            let t0 = CFAbsoluteTimeGetCurrent()
            let smLab = LabImage(PixelMatch.smooth(img))
            var t = MatchTerms()
            t.colour = PixelMatch.deltaE(lab: smLab, refLab, w)
            t.distribution = distributionPenalty(smLab)
            t.clip = clipPenalty(img)
            t.detail = detailPenalty(img)
            t.noise = noisePenalty(speckle(img), sb)
            t.outside = outsidePenalty(img)
            let sp = shadowParts(lab: smLab, img.width, img.height)
            t.shadows = sp.crush + sp.lift + sp.floor + sp.flat + sp.edges
            if t.shadows > 0.005 {
                t.shadowDetail = String(format: "dark lanes too dark %.2f, too light %.2f, black floor %.2f, flattened %.2f, edges %.2f",
                                        sp.crush, sp.lift, sp.floor, sp.flat, sp.edges)
            }
            t.edges = colourEdgePenalty(lab: smLab, img.width, img.height)
            t.faint = faintHuePenalty(smLab)
            prof.score(CFAbsoluteTimeGetCurrent() - t0)
            return t
        }
        func err(_ img: AstroImage, _ sb: Float) -> Float { terms(img, sb).total }
        func err(_ img: AstroImage) -> Float { err(img, speckleBase) }
        // Saturation adds up over several Vector Color Grading steps; past about +80 % in total per colour
        // the gas posterises, so steps that would go beyond are not taken.
        // A masked step (a brightness range) only acts on part of the image: it counts towards the totals
        // by the share of the image it reaches, and on its own may raise its area up to ×3.5.
        let lumSorted: [Float] = {
            let n = current.planeSize, ch = min(3, current.channels)
            var l = [Float](repeating: 0, count: n)
            for i in 0..<n {
                var t: Float = 0
                for c in 0..<ch { t += current.pixels[c * n + i] }
                l[i] = t / Float(ch)
            }
            return l.sorted()
        }()
        func areaShare(_ v: VectraParams) -> Double {
            guard v.rangeEnabled, !lumSorted.isEmpty else { return 1 }
            func rank(_ x: Double) -> Int {
                var lo = 0, hi = lumSorted.count
                while lo < hi { let m = (lo + hi) / 2; if Double(lumSorted[m]) < x { lo = m + 1 } else { hi = m } }
                return lo
            }
            return Double(max(0, rank(v.rangeMax) - rank(v.rangeMin))) / Double(lumSorted.count)
        }
        func satTotals(_ ops: [ToolOp]) -> [Double] {
            var f = [Double](repeating: 1, count: 6)
            for case .vectra(let v) in ops {
                let share = areaShare(v)
                for k in 0..<6 { f[k] *= 1 + share * v.saturation[k] / 100 }
            }
            return f
        }
        func satOK(_ ops: [ToolOp], _ v: VectraParams) -> Bool {
            let f = satTotals(ops)
            let share = areaShare(v)
            for k in 0..<6 {
                let t = f[k] * (1 + share * v.saturation[k] / 100)
                if t > satCaps[k] || t < 0.15 { return false }
                if v.rangeEnabled {
                    let own = 1 + v.saturation[k] / 100
                    if own > 3.5 || own < 0.15 { return false }
                }
            }
            return true
        }
        /// A NarrowbandNormalization candidate as the corrections will leave it: red, green and blue curves
        /// (twice) and a tone curve fitted to the reference. Palettes and line settings must be judged
        /// this way: tested offline on three references, judging them raw picked SII settings that left
        /// the faint gas purple (ΔE 9.1), judged after the curves the right ones won (ΔE 6.6).
        func withCurves(_ img: AstroImage) -> AstroImage {
            var out = img
            if tools.curves && tools.colourCurves {
                for _ in 0..<2 {
                    if let c = PixelMatch.colourCurves(PixelMatch.smooth(out), refS, w) { out = CurvesOp.apply(out, c) }
                }
            }
            if tools.curves, let c = PixelMatch.luminanceCurve(PixelMatch.smooth(out), refLab, w) { out = CurvesOp.apply(out, c) }
            return out
        }
        // Brightness by the reference's own tone thirds (its dark lanes, its grey gas, its bright gas):
        // the reference's average lightness there against the image's, for the log.
        let thirds: [Int] = {
            var vals: [Float] = []
            for i in 0..<refLab.L.count where aligned.weight[i] > 0 { vals.append(refLab.L[i]) }
            guard vals.count > 300 else { return [Int](repeating: -1, count: refLab.L.count) }
            vals.sort()
            let a = vals[vals.count / 3], b = vals[2 * vals.count / 3]
            return (0..<refLab.L.count).map { i in aligned.weight[i] > 0 ? (refLab.L[i] < a ? 0 : (refLab.L[i] < b ? 1 : 2)) : -1 }
        }()
        func thirdsText(_ img: AstroImage) -> String {
            let lab = LabImage(PixelMatch.smooth(img))
            var sr = [Double](repeating: 0, count: 3), si = [Double](repeating: 0, count: 3), n = [Double](repeating: 0, count: 3)
            var cr = [Double](repeating: 0, count: 3), ci = [Double](repeating: 0, count: 3)
            for i in 0..<thirds.count where thirds[i] >= 0 {
                let k = thirds[i]
                sr[k] += Double(refLab.L[i]); si[k] += Double(lab.L[i]); n[k] += 1
                cr[k] += Double((refLab.a[i] * refLab.a[i] + refLab.b[i] * refLab.b[i]).squareRoot())
                ci[k] += Double((lab.a[i] * lab.a[i] + lab.b[i] * lab.b[i]).squareRoot())
            }
            let names = ["dark lanes", "grey gas", "bright gas"]
            var parts: [String] = []
            for k in 0..<3 where n[k] > 0 {
                parts.append(names[k] + String(format: " L %.0f vs ref %.0f, chroma %.0f vs %.0f", si[k] / n[k], sr[k] / n[k], ci[k] / n[k], cr[k] / n[k]))
            }
            return parts.joined(separator: "; ")
        }
        var p = MatchProposal()
        p.alignment = aligned.alignment
        p.diagnostics.append("Tones before: " + thirdsText(current0))
        do {
            let lb = lowQuantiles(LabImage(PixelMatch.smooth(current0)).L)
            p.diagnostics.append(String(format: "Darkest tones before (1st / 3rd percentile): L %.1f / %.1f vs ref %.1f / %.1f", lb.0, lb.1, refLow.0, refLow.1))
        }
        if let pts = basePts {
            let lb = lowQuantiles(LabImage(PixelMatch.smooth(current)).L)
            p.diagnostics.append("Tone baseline (the same for any stretch): " + pts.filter { $0.x > 0.001 && $0.x < 0.999 }
                .map { String(format: "%.2f→%.2f", $0.x, $0.y) }.joined(separator: ", ")
                + String(format: "; darkest tones then L %.1f / %.1f", lb.0, lb.1) + "; " + thirdsText(current))
        } else {
            p.diagnostics.append("Tone baseline: none needed (or Curves not allowed)")
        }
        p.deltaEBefore = err(current0)
        p.diagnostics.append("Before: " + terms(current, speckleBase).text)
        p.diagnostics.append(String(format: "Reference: vivid chroma %.1f (image %.1f) → saturation cap ×%.2f; grain %.3f (image %.3f)",
                                    refChroma90, chroma90(LabImage(PixelMatch.smooth(current))), satCap, refSpeckle, speckleBase))
        p.diagnostics.append("Saturation caps per colour: " + capsText())

        /// Correction passes from a start image: each step is kept only when it brings the image closer.
        func refine(_ start: AstroImage, passes: Int, diag: MatchDiag? = nil,
                    label: String = "") -> (ops: [ToolOp], img: AstroImage, err: Float) {
            let sb = max(1e-4, speckle(start))
            func termsR(_ x: AstroImage) -> MatchTerms { terms(x, sb) }
            var cur = termsR(start)
            var img = start, e = cur.total, ops: [ToolOp] = []
            diag?.add("\(label)start \(cur.text)")
            func name(_ op: ToolOp) -> String {
                switch op {
                case .curves: return "Curves"
                case .vectra(let v): return v.rangeEnabled ? "Vector Color Grading (masked)" : LS("Vector Color Grading")
                case .scnr(let g): return String(format: LS("Green Cast Removal %.2f"), g.amount)
                default: return op.tool.title
                }
            }
            func note(_ op: ToolOp, _ t: MatchTerms, kept: Bool, why: String? = nil) {
                guard let diag else { return }
                let verdict = kept ? "✓ kept" : "✗ rejected: " + (why ?? t.worse(than: cur))
                diag.add("\(label)  \(name(op)): \(t.text) — \(verdict)")
            }
            for pass in 0..<max(1, passes) {
                let before = e
                func tryStep(_ op: ToolOp?) {
                    guard let op else { return }
                    let ta = CFAbsoluteTimeGetCurrent()
                    let out: AstroImage
                    switch op {
                    case .curves(let c): out = CurvesOp.apply(img, c)
                    case .vectra(let v):
                        guard satOK(ops, v) else {
                            diag?.add("\(label)  \(name(op)): ✗ rejected: saturation beyond the cap (" + capsText() + ")")
                            return
                        }
                        out = VectraOp.apply(img, v)
                    case .scnr(let g): out = SCNROp.apply(img, g)
                    default: return
                    }
                    prof.add("Correction steps (apply)", CFAbsoluteTimeGetCurrent() - ta)
                    let t = termsR(out), d = t.total
                    if d < e * 0.99 && ops.count < 7 {
                        note(op, t, kept: true); ops.append(op); img = out; e = d; cur = t
                    } else {
                        note(op, t, kept: false, why: ops.count >= 7 ? LS("step limit") : nil)
                    }
                }
                /// The best of several alternatives for the same job (only one of them is taken).
                func tryBest(_ cands: [ToolOp?]) {
                    var best: (ToolOp, AstroImage, MatchTerms)?
                    for case let op? in cands {
                        let out: AstroImage
                        switch op {
                        case .curves(let c): out = CurvesOp.apply(img, c)
                        case .scnr(let g): out = SCNROp.apply(img, g)
                        default: continue
                        }
                        let t = termsR(out)
                        if best == nil || t.total < best!.2.total { best = (op, out, t) }
                    }
                    guard let b = best else { return }
                    if b.2.total < e * 0.99 && ops.count < 7 {
                        note(b.0, b.2, kept: true); ops.append(b.0); img = b.1; e = b.2.total; cur = b.2
                    } else {
                        note(b.0, b.2, kept: false, why: ops.count >= 7 ? LS("step limit") : nil)
                    }
                }
                // green cast first (before the colours are fitted), as much as helps
                if tools.scnr && pass == 0 && img.channels >= 3 {
                    tryBest([0.35, 0.65, 1.0].map { (a: Double) -> ToolOp? in
                        var g = SCNRParams(); g.amount = a; return .scnr(g)
                    })
                }
                if tools.vectra { tryStep(PixelMatch.vectra(PixelMatch.smooth(img), refLabV, w).map { .vectra($0) }) }
                // one tone curve (stacked ones posterise): the reference's brightness distribution (keeps its
                // contrast and black point) or the average at each brightness, whichever is closer
                if tools.curves && pass == 0 {
                    let sm = PixelMatch.smooth(img)
                    tryBest([PixelMatch.quantileLuminanceCurve(sm, refLab, w).map { .curves($0) },
                             PixelMatch.luminanceCurve(sm, refLab, w).map { .curves($0) }])
                }
                // one per-channel curve (stacked ones shift hues and crush the shadows): colour per tone from
                // the reference's distribution of red, green and blue, or from the average per level
                if tools.curves && tools.colourCurves && pass == 0 {
                    let sm = PixelMatch.smooth(img)
                    tryBest([PixelMatch.quantileColourCurves(sm, refS, w).map { .curves($0) },
                             PixelMatch.colourCurves(sm, refS, w).map { .curves($0) }])
                }
                if tools.vectra { tryStep(PixelMatch.vectra(PixelMatch.smooth(img), refLabV, w).map { .vectra($0) }) }
                // Masked corrections: the same tools limited to shadows, midtones or highlights (luminance
                // range mask with feathering), so e.g. the golden wall and the blue gas can be corrected apart.
                if tools.masks {
                    for m in MatchMask.bands(for: img) {
                        let mw = PixelMatch.masked(w, m.weights(PixelMatch.smooth(img)))
                        guard mw.contains(where: { $0 > 0 }) else { continue }
                        // only Vector Color Grading, gently: per-channel curves inside a brightness band
                        // turn hues abruptly at the band's edges (green or magenta patches)
                        if tools.vectra, var v = PixelMatch.vectra(PixelMatch.smooth(img), refLabV, mw) {
                            v.saturation = v.saturation.map { min(40, max(-50, $0)) }
                            v.hue = v.hue.map { min(30, max(-30, $0)) }
                            v.rangeEnabled = true; v.rangeMin = m.lo; v.rangeMax = m.hi; v.feather = m.feather
                            if m.lo == 0 { v.shadowAuthority = 0 }   // the shadows band is meant to reach dark gas
                            tryStep(.vectra(v))
                        }
                    }
                }
                _ = pass
                if e > before * 0.99 { break }   // little left to gain
            }
            return (ops, img, e)
        }

        // With the lines at hand NarrowbandNormalization is the right tool for the palette; matching
        // without it only works by bending the colours of step 9 piece by piece, which looks patchy.
        let firstDiag = MatchDiag()
        var bestDiag = firstDiag
        var best: (ops: [ToolOp], img: AstroImage, err: Float) =
            (tools.nbn && lines != nil) ? ([], current, .infinity) : refine(current, passes: tools.passes, diag: firstDiag)
        if tools.nbn, let lines {
          let refined: [(ops: [ToolOp], img: AstroImage, err: Float)]
          let boxes: [MatchDiag]
          if let c = cache, let r = c.refined, let b = c.boxes {
            refined = r; boxes = b
          } else {
            setProgress(0.08)
            progress(LS("Trying palettes…"))
            func quick(_ q: NBNParams) -> Float {
                let tb = CFAbsoluteTimeGetCurrent()
                let nbn = NBNOp.apply(lines, original: current, q)
                let tc = CFAbsoluteTimeGetCurrent()
                let out = withCurves(nbn)
                prof.add("NarrowbandNormalization renders", tc - tb)
                prof.add("Curve fits for candidates", CFAbsoluteTimeGetCurrent() - tc)
                // full ΔE, lightness included: the lightness source decides WHERE the image is bright
                // (Hα makes faint Hα-only gas bright, the reference may keep it dark), which no global
                // curve afterwards can undo; judged on colour alone every lightness choice looked alike
                let t0 = CFAbsoluteTimeGetCurrent()
                let smLab = LabImage(PixelMatch.smooth(out))
                let e = PixelMatch.deltaE(lab: smLab, refLab, w) + clipPenalty(out) + outsidePenalty(out)
                    + shadowPenalty(lab: smLab, out.width, out.height) + colourEdgePenalty(lab: smLab, out.width, out.height)
                    + faintHuePenalty(smLab)
                prof.score(CFAbsoluteTimeGetCurrent() - t0)
                return e
            }
            var candidates: [(NBNParams, Float)] = []
            var pending: [NBNParams] = []
            /// evaluates the pending candidates at the same time (one per core)
            func flush() {
                let errs = Par.map(pending.count) { i -> Float in
                    let e = quick(pending[i])
                    addProgress(0.004, cap: 0.33)
                    return e
                }
                candidates += zip(pending, errs).map { ($0, $1) }
                pending = []
            }
            // Lightness: the mix's own brightness (Off) or the brightness of the image before
            // NarrowbandNormalization (Original, i.e. Hα from step 9) for every candidate; Hα, SII and
            // OIII alone for the most promising ones below.
            let lightnesses: [NBNLightness] = [.off, .original]
            for pal in NBNPalette.allCases where pal != .custom && pal != .ratio {
                for (sb, ob) in [(1.0, 1.0), (1.6, 1.0), (1.0, 1.6), (2.4, 1.6), (1.6, 2.4)] {
                    for lt in lightnesses {
                        var q = baseNBN; q.palette = pal; q.siiBoost = sb; q.oiiiBoost = ob; q.lightness = lt
                        pending.append(q)
                        // SII only where it is strong (classic SHO: golden edges, blue-grey faint gas)
                        if pal == .sho || pal == .hso || pal == .hos {
                            // a higher black point takes SII out of the faint gas; a higher boost brings it
                            // back on the bright edges, so both are tried together
                            for bp in [0.15, 0.3] {
                                for f in [1.0, 1.5] {
                                    var t = q; t.lineBlack = [bp, 0, 0]; t.siiBoost = min(4, sb * f); pending.append(t)
                                }
                            }
                        }
                    }
                }
            }
            flush()
            setProgress(0.2)
            progress(LS("Fitting a custom mix…"))
            // Custom mix: the reference's own recipe of SII, Hα and OIII, fitted at the same places, for
            // several boosts (a boost lifts a line's signal above an unchanged background, which a mix
            // amount cannot do).
            var fitJobs: [(NBNParams, Bool)] = []
            for sb in [1.0, 1.6, 2.4] {
                for ob in [1.0, 1.6, 2.4] {
                    var b = baseNBN; b.siiBoost = sb; b.oiiiBoost = ob
                    for curved in [false, true] { fitJobs.append((b, curved)) }
                }
            }
            let fits = Par.map(fitJobs.count) { PixelMatch.fitMixFull(lines, base: fitJobs[$0].0, ref: refS, w, curved: fitJobs[$0].1) }
            // Ratio palette: the reference's colour learned from this image's line ratios and brightness
            // (for data whose OIII mostly follows Hα, where no mix can separate gold and blue)
            let ratioBases: [NBNParams] = [baseNBN, { var b = baseNBN; b.shadowPoint = 0.5; return b }()]
            let ratioFits = Par.map(ratioBases.count) { PixelMatch.fitRatioLUT(lines, base: ratioBases[$0], ref: refLab, w) }
            for (j, rf) in ratioFits.enumerated() {
                guard let rf else { continue }
                for lt in lightnesses {
                    var q = ratioBases[j]; q.palette = .ratio; q.ratioLUT = rf.lut; q.ratioRange = rf.range; q.lightness = lt
                    pending.append(q)
                }
            }
            for (j, fit) in fits.enumerated() {
                guard let fit else { continue }
                for lt in lightnesses {
                    var q = fitJobs[j].0; q.palette = .custom; q.mix = fit.mix; q.mixOffset = fit.offset; q.mixQuad = fit.quad
                    q.lightness = lt
                    pending.append(q)
                }
            }
            flush()
            // The other lightness sources (Hα, SII or OIII alone) for the most promising mixes.
            candidates.sort { $0.1 < $1.1 }
            for c in candidates.prefix(6) {
                for lt in NBNLightness.allCases where !lightnesses.contains(lt) {
                    var q = c.0; q.lightness = lt
                    if lt == .mix {
                        guard let m = PixelMatch.fitLightMix(lines, q, refLab, w) else { continue }
                        q.lightMix = m
                    }
                    pending.append(q)
                }
            }
            flush()
            // A palette is judged by where the corrections can take it (e.g. SHO with its greens turned
            // blue by Vector Color Grading), so the most promising ones are refined in full.
            candidates.sort { $0.1 < $1.1 }
            var shortlist: [NBNParams] = []
            for c in candidates where shortlist.count < 5 {
                let same = shortlist.filter { $0.palette == c.0.palette && $0.lightness == c.0.lightness }.count
                if same < (c.0.palette == .custom ? 2 : 1) { shortlist.append(c.0) }
            }
            if !shortlist.contains(where: { $0.palette == .ratio }),
               let r = candidates.first(where: { $0.0.palette == .ratio }) { shortlist.append(r.0) }
            // always give SHO (with colour grading) and every lightness choice a full try
            for lt in lightnesses where !shortlist.contains(where: { $0.palette == .sho && $0.lightness == lt }) {
                if let sho = candidates.first(where: { $0.0.palette == .sho && $0.0.lightness == lt }) { shortlist.append(sho.0) }
            }
            for lt in NBNLightness.allCases where !shortlist.contains(where: { $0.lightness == lt }) {
                if let c = candidates.first(where: { $0.0.lightness == lt }) { shortlist.append(c.0) }
            }
            // the candidates are refined at the same time, each on its own core
            setProgress(0.35)
            progress(LS("Refining {0} candidates…", shortlist.count))
            let perCandidate = 0.35 / Double(max(1, shortlist.count))
            let boxes0 = shortlist.map { _ in MatchDiag() }
            let refined0 = Par.map(shortlist.count) { k -> (ops: [ToolOp], img: AstroImage, err: Float) in
                // fine-tune in small steps (coordinate descent; every move of a sweep is tried at once):
                // SII boost, OIII boost, SCNR (removes the green that Hα gives in SHO), shadow point (how much
                // faint signal keeps its colour), blend amount (how strongly the lightness source is
                // blended in) and highlight reduction
                let (q1, _) = Matcher.descend(shortlist[k], err: quick(shortlist[k]), step: 0.4, minStep: 0.1,
                                              accept: 0.998, eval: quick, moves: Matcher.nbnMoves)
                var q = q1, qe = quick(q1)
                if q.palette.usesSyntheticGreen {
                    let modes = NBNBlendMode.allCases.filter { $0 != q.blendMode }.map { m -> NBNParams in var t = q; t.blendMode = m; return t }
                    let errs = Par.map(modes.count) { quick(modes[$0]) }
                    if let i = errs.indices.min(by: { errs[$0] < errs[$1] }), errs[i] < qe * 0.995 { q = modes[i]; qe = errs[i] }
                }
                let start = NBNOp.apply(lines, original: current, q)
                let r = refine(start, passes: tools.passes, diag: boxes0[k],
                               label: "")
                boxes0[k].add("  → \(q.palette) S×" + String(format: "%.1f", q.siiBoost) + " O×" + String(format: "%.1f", q.oiiiBoost)
                             + ", lightness \(q.lightness): " + String(format: "%.2f", r.err))
                addProgress(perCandidate, cap: 0.7)
                return ([.nbn(q)] + r.ops, r.img, r.err)
            }
            refined = refined0; boxes = boxes0
            cache?.refined = refined0; cache?.boxes = boxes0
          }
            let ranked = refined.indices.sorted { refined[$0].err < refined[$1].err }
            // candidates that ended the same (e.g. lightness Hα and SII on the same mix) count once
            var distinct: [Int] = []
            for k in ranked where !distinct.contains(where: { abs(refined[$0].err - refined[k].err) < 0.005 }) { distinct.append(k) }
            cache?.distinct = distinct
            let chosen = distinct.isEmpty ? -1 : distinct[min(max(0, pick), distinct.count - 1)]
            if chosen >= 0 { best = refined[chosen]; bestDiag = boxes[chosen] }
            p.diagnostics.append("Palette candidates (score after refining, lower is closer; ★ finished in this proposal):")
            for k in ranked {
                if case .nbn(let q)? = refined[k].ops.first {
                    p.diagnostics.append("  \(k == chosen ? "★" : "·") \(q.palette), S×" + String(format: "%.1f", q.siiBoost)
                        + " O×" + String(format: "%.1f", q.oiiiBoost) + ", lightness \(q.lightness): " + String(format: "%.2f", refined[k].err))
                }
            }
        }
        p.diagnostics.append("Correction steps of the chosen start:")
        p.diagnostics += bestDiag.lines
        var img = best.img
        p.ops = best.ops
        if case .nbn(let q)? = best.ops.first, let lines {
            let nbnStart = NBNOp.apply(lines, original: current, q)
            speckleBase = max(1e-4, speckle(nbnStart))
            // measured on the image after the tone baseline, before any colour is added: the lines'
            // tone curve can strengthen NarrowbandNormalization's colours, and that must not lower the cap
            satCap = max(capFor(current), capFor(nbnStart))
            let a = capsFor(current, overall: satCap), b = capsFor(nbnStart, overall: satCap)
            satCaps = (0..<6).map { max(a[$0], b[$0]) }
        }
        var e = err(img)

        // Polish: a final Vector Color Grading step whose 12 settings (hue and saturation per colour) are
        // tuned one at a time, keeping every change that brings the image closer (coordinate descent).
        // Overall colour balance: a gain per channel for the whole image (no mask, so it cannot create
        // borders), e.g. green back where SCNR took too much of it.
        if tools.curves && tools.colourCurves && img.channels >= 3 {
            setProgress(0.71)
            progress(LS("Balancing the colours…"))
            func gains(_ g: [Double]) -> CurvesParams {
                var c = CurvesParams()
                for (k, d) in [CurveDomain.red, .green, .blue].enumerated() where abs(g[k] - 1) > 1e-3 {
                    c.curves[d] = g[k] <= 1
                        ? [CurvePoint(x: 0, y: 0), CurvePoint(x: 0.5, y: 0.5 * g[k]), CurvePoint(x: 1, y: g[k])]
                        : [CurvePoint(x: 0, y: 0), CurvePoint(x: 0.5 / g[k], y: 0.5), CurvePoint(x: 1 / g[k], y: 1), CurvePoint(x: 1, y: 1)]
                }
                return c
            }
            let img0 = img
            let (g, ge) = Matcher.descend([1.0, 1.0, 1.0], err: e, step: 1, minStep: 0.1, maxSweeps: 40, accept: 0.997,
                                          eval: { err(CurvesOp.apply(img0, gains($0))) }) { g, st in
                var out: [[Double]] = []
                for k in 0..<3 { for dir in [1.0, -1.0] { var t = g; t[k] = min(1.6, max(0.6, t[k] + dir * 0.15 * st)); out.append(t) } }
                return out
            }
            if ge < e * 0.99 { let c = gains(g); p.ops.append(.curves(c)); img = CurvesOp.apply(img, c); e = ge }
        }

        if tools.vectra, img.channels >= 3 {
            setProgress(0.74)
            progress(LS("Polishing the colours…"))
            var v = PixelMatch.vectra(PixelMatch.smooth(img), refLabV, w) ?? VectraParams()
            if !satOK(p.ops, v) { v = VectraParams() }
            v.shadowAuthority = 20
            let img0 = img, ops0 = p.ops
            (v, _) = Matcher.descend(v, err: err(v.isIdentity ? img : VectraOp.apply(img, v)), step: 1, minStep: 0.17,
                                     maxSweeps: 12, accept: 0.998, eval: { err(VectraOp.apply(img0, $0)) }) { v, st in
                var out: [VectraParams] = []
                for k in 0..<6 {
                    for dir in [1.0, -1.0] {
                        var t = v; t.hue[k] = min(60, max(-60, t.hue[k] + dir * 12 * st)); out.append(t)
                        var u = v; u.saturation[k] = min(50, max(-90, u.saturation[k] + dir * 20 * st))
                        if satOK(ops0, u) { out.append(u) }
                    }
                }
                return out
            }
            let out = v.isIdentity ? img : VectraOp.apply(img, v)
            let ve = err(out)
            if !v.isIdentity && ve < e * 0.99 {
                p.ops.append(.vectra(v)); img = out; e = ve
            }
            // The same polish limited to a region: each brightness band (luminance range mask) and each
            // main colour (colour range mask, e.g. only the faint violet gas or only the golden edges,
            // whatever their brightness). Each is judged by the colour difference inside its own region:
            // measured over the whole image a cast there is diluted by everything else.
            /// Region polish: a gain per channel (curves through black, cannot posterise), then Vector
            /// Color Grading, both limited by `limit`; kept when the region gets ≥ 3 % closer and the
            /// whole image does not get worse.
            func polishRegion(_ label: String, weights rw: [Float], shadowsBand: Bool,
                              limitC: (inout CurvesParams) -> Void, limitV: (inout VectraParams) -> Void) {
                progress(LS("Polishing {0}…", label))
                addProgress(0.018, cap: 0.89)
                let mw = PixelMatch.masked(w, rw)
                guard mw.filter({ $0 > 0 }).count > 400 else { return }
                // colour and brightness inside the region (e.g. dust clouds that the reference shows brighter)
                func bandErr(_ o: AstroImage) -> Float {
                    PixelMatch.deltaE(PixelMatch.smooth(o), refLab, mw) + clipPenalty(o)
                }
                if tools.curves && tools.colourCurves && img.channels >= 3 {
                    /// gains for red, green, blue and (4th) lightness of the region
                    func gainCurves(_ g: [Double]) -> CurvesParams {
                        var c = CurvesParams()
                        for (k, d) in [CurveDomain.red, .green, .blue, .luminance].enumerated() where abs(g[k] - 1) > 1e-3 {
                            c.curves[d] = g[k] <= 1
                                ? [CurvePoint(x: 0, y: 0), CurvePoint(x: 0.5, y: 0.5 * g[k]), CurvePoint(x: 1, y: g[k])]
                                : [CurvePoint(x: 0, y: 0), CurvePoint(x: 0.5 / g[k], y: 0.5), CurvePoint(x: 1 / g[k], y: 1), CurvePoint(x: 1, y: 1)]
                        }
                        limitC(&c)
                        return c
                    }
                    let g0 = bandErr(img), imgG = img
                    let gr = Matcher.descend([1.0, 1.0, 1.0, 1.0], err: g0, step: 1, minStep: 0.1, maxSweeps: 40, accept: 0.997,
                                             eval: { bandErr(CurvesOp.apply(imgG, gainCurves($0))) }) { g, st in
                        var out: [[Double]] = []
                        for k in 0..<4 {
                            let hi = k == 3 ? 1.6 : 1.25, lo = k == 3 ? 0.7 : 0.8
                            for dir in [1.0, -1.0] { var t = g; t[k] = min(hi, max(lo, t[k] + dir * 0.08 * st)); out.append(t) }
                        }
                        return out
                    }
                    if gr.1 < g0 * 0.97 {
                        let c = gainCurves(gr.0), o = CurvesOp.apply(img, c), d = err(o)
                        if d < e * 1.003 { p.ops.append(.curves(c)); img = o; e = d }
                    }
                }
                guard tools.vectra else { return }
                let be0 = bandErr(img)
                var mv = PixelMatch.vectra(PixelMatch.smooth(img), refLabV, mw) ?? VectraParams()
                mv.saturation = mv.saturation.map { min(40, max(-60, $0)) }
                mv.hue = mv.hue.map { min(45, max(-45, $0)) }
                if !satOK(p.ops, mv) { mv = VectraParams() }
                mv.shadowAuthority = shadowsBand ? 0 : 20
                limitV(&mv)
                var me = bandErr(mv.isIdentity ? img : VectraOp.apply(img, mv))
                if me > be0 { mv.hue = Array(repeating: 0, count: 6); mv.saturation = mv.hue; me = be0 }
                let imgV = img, opsV = p.ops
                (mv, me) = Matcher.descend(mv, err: me, step: 1, minStep: 0.2, maxSweeps: 10, accept: 0.997,
                                           eval: { bandErr(VectraOp.apply(imgV, $0)) }) { v, st in
                    var out: [VectraParams] = []
                    for k in 0..<6 {
                        for dir in [1.0, -1.0] {
                            var t = v; t.hue[k] = min(45, max(-45, t.hue[k] + dir * 12 * st)); out.append(t)
                            var u = v; u.saturation[k] = min(40, max(-60, u.saturation[k] + dir * 16 * st))
                            if satOK(opsV, u) { out.append(u) }
                        }
                    }
                    return out
                }
                if !mv.isIdentity && me < be0 * 0.97 {
                    let mo = VectraOp.apply(img, mv), ge = err(mo)
                    if ge < e * 1.003 { p.ops.append(.vectra(mv)); img = mo; e = ge }
                }
            }
            if tools.masks {
                // wide brightness bands only: the mask is built per pixel from the brightness, so narrow
                // bands follow the noise and give hard, speckled borders
                for m in MatchMask.bands(for: img) {
                    polishRegion(m.label, weights: m.weights(PixelMatch.smooth(img)), shadowsBand: m.lo == 0,
                                 limitC: { $0.rangeEnabled = true; $0.rangeMin = m.lo; $0.rangeMax = m.hi; $0.feather = m.feather },
                                 limitV: { $0.rangeEnabled = true; $0.rangeMin = m.lo; $0.rangeMax = m.hi; $0.feather = m.feather })
                }
                // the main colours of the image, each on its own (colour range mask)
                for cr in MatchMask.colourRanges(for: img) {
                    polishRegion(cr.label, weights: cr.weights(img) ?? [], shadowsBand: false,
                                 limitC: { $0.colourRange = cr }, limitV: { $0.colourRange = cr })
                }
            }
            do {
                // tone may need a last touch after the colour changes
                if tools.curves, let c = PixelMatch.luminanceCurve(PixelMatch.smooth(img), refLab, w) {
                    let o = CurvesOp.apply(img, c)
                    let d = err(o)
                    if d < e * 0.995 { p.ops.append(.curves(c)); img = o; e = d }
                }
            }
        }

        // Second round: NarrowbandNormalization once more on top of the first result, with its lightness
        // taken from that result (lightness Original). The colours are rebuilt from the lines, but the
        // brightness pattern the first round found (e.g. faint Hα gas kept dark) is kept and refined.
        // Applied as further steps after the first round's, so the tools reproduce it exactly.
        if tools.nbn, let lines, case .nbn(let q0)? = p.ops.first {
            setProgress(0.9)
            progress(LS("Second round…"))
            let base1 = img
            func quick2(_ q: NBNParams) -> Float {
                err(withCurves(NBNOp.apply(lines, original: base1, q)))
            }
            var q = q0; q.lightness = .original
            (q, _) = Matcher.descend(q, err: quick2(q), step: 0.4, minStep: 0.1, accept: 0.998, eval: quick2,
                                     moves: Matcher.nbnMoves)
            let start = NBNOp.apply(lines, original: base1, q)
            let d2 = MatchDiag()
            let r = refine(start, passes: tools.passes, diag: d2)
            let re = err(r.img)
            p.diagnostics.append("Second round (" + String(format: "%.2f → %.2f", e, re) + (re < e * 0.98 ? ", kept):" : ", not kept):"))
            p.diagnostics += d2.lines
            if re < e * 0.98 {
                p.ops += [.nbn(q)] + r.ops
                img = r.img; e = re
            }
        }

        // Under-represented colours (as found by eye with Vector Color Grading): a colour the reference
        // shows vividly that the image has much less of or much weaker, typically the vivid red Hα edges
        // where the image is orange-peach. For each such colour (one step each), the image's colours on the
        // reference's vivid pixels of it are turned toward it and saturated, up to +500 % (×6 in total for
        // those colours; the usual polish stops at +50 % and ×1.6). Judged on those vivid pixels: measured
        // over the whole image the gain there is outweighed by small side effects elsewhere, which is why
        // the polish above never goes there. Kept when they get ≥ 5 % closer and the whole image at most
        // 5 % worse. Runs after every other colour step, so nothing later undoes it.
        if tools.vectra, img.channels >= 3 {
            let found = PixelMatch.underRepresented(PixelMatch.smooth(img), refLabV, w)
            if !found.isEmpty { setProgress(0.94); progress(LS("Bringing in under-represented colours…")) }
            for sf in found {
                let mw = PixelMatch.masked(w, sf.region)
                guard mw.contains(where: { $0 > 0 }) else { continue }
                let sources = Set(sf.sources)
                // saturation: up to +500 % in this step, ×6 in total for the colours concerned
                func wideOK(_ ops: [ToolOp], _ u: VectraParams) -> Bool {
                    let f = satTotals(ops)
                    for k in 0..<6 {
                        let t = f[k] * (1 + u.saturation[k] / 100)
                        if t < 0.15 || t > (sources.contains(k) ? 6.0 : satCaps[k]) { return false }
                    }
                    return true
                }
                func regionErr(_ o: AstroImage) -> Float {
                    PixelMatch.deltaE(PixelMatch.smooth(o), refLab, mw) + clipPenalty(o)
                }
                let img0 = img, ops0 = p.ops
                let r0 = regionErr(img0)
                var cands: [VectraParams] = []
                for f in [1.0, 0.7, 0.45] {
                    for hs in [1.0, 0.5] {
                        var u = sf.params
                        u.hue = u.hue.map { $0 * hs }; u.saturation = u.saturation.map { $0 * f }
                        while !wideOK(ops0, u) && u.saturation.contains(where: { $0 > 5 }) {
                            u.saturation = u.saturation.map { $0 > 0 ? $0 * 0.8 : $0 }
                        }
                        if wideOK(ops0, u) { cands.append(u) }
                    }
                }
                let rerrs = Par.map(cands.count) { regionErr(VectraOp.apply(img0, cands[$0])) }
                let name = VectraParams.names[sf.target]
                let shares = "vivid \(name.lowercased()) \(String(format: "%.1f", sf.chromaRatio))× as saturated in the reference; "
                    + "\(Int((sf.refShare * 100).rounded())) % of its colour, \(Int((sf.imgShare * 100).rounded())) % of yours"
                guard let bi = rerrs.indices.min(by: { rerrs[$0] < rerrs[$1] }) else {
                    p.boosted.append("\(name) (\(shares)): no room left for more saturation after the earlier steps.")
                    continue
                }
                var (u, ue) = (cands[bi], rerrs[bi])
                (u, ue) = Matcher.descend(u, err: ue, step: 1, minStep: 0.15, maxSweeps: 10, accept: 0.995,
                                          eval: { regionErr(VectraOp.apply(img0, $0)) }) { u, st in
                    var out: [VectraParams] = []
                    for k in sources {
                        for dir in [1.0, -1.0] {
                            var t = u; t.hue[k] = min(60, max(-60, t.hue[k] + dir * 12 * st)); out.append(t)
                            var q = u; q.saturation[k] = min(500, max(0, q.saturation[k] + dir * 60 * st))
                            if wideOK(ops0, q) { out.append(q) }
                        }
                    }
                    return out
                }
                let out = VectraOp.apply(img0, u)
                let ge = err(out)
                let settings = sources.sorted().filter { u.hue[$0] != 0 || u.saturation[$0] != 0 }.map { j in
                    "\(VectraParams.names[j]) \(Int(u.hue[j].rounded()))°, \(u.saturation[j] >= 0 ? "+" : "")\(Int(u.saturation[j].rounded())) %"
                }.joined(separator: ", ")
                let gain = r0 > 0 ? Int(((1 - ue / r0) * 100).rounded()) : 0
                if ue < r0 * 0.95 && ge <= e * 1.05 {
                    p.ops.append(.vectra(u)); img = out; e = ge
                    p.boosted.append("\(name) (\(shares)): \(settings) — those areas \(gain) % closer.")
                } else {
                    p.boosted.append("\(name) (\(shares)): tried \(settings), not kept — "
                        + (ue >= r0 * 0.95 ? "those areas got only \(gain) % closer." :
                           "the rest of the image got \(Int(((ge / max(e, 1e-6) - 1) * 100).rounded())) % worse."))
                }
            }
        }

        // Detail last: Local Contrast & Texture by the strength of fine and medium detail.
        if tools.lct {
            setProgress(0.96)
            progress(LS("Matching detail…"))
            // both measured on the same area: where the reference covers the image, away from its edge and stars
            let mm = LookMatch.measureMask(aligned.weight, width: ref.width, height: ref.height)
            let refLook = LookMatch.measure(ref, mask: mm)
            var bestL: (LCTParams, Float)?
            let base = LookMatch.detailDistance(LookMatch.measure(img, mask: mm), refLook)
            var trials: [LCTParams] = []
            for t in [0.15, 0.3, 0.5, 0.7, 0.9] {
                for st in [0.0, 0.15, 0.3, 0.5, 0.7, 0.9] { var l = LCTParams(); l.texture = t; l.structure = st; trials.append(l) }
            }
            let imgL = img
            let dists = Par.map(trials.count) { LookMatch.detailDistance(LookMatch.measure(LocalContrastOp.apply(imgL, trials[$0]), mask: mm), refLook) }
            for (l, d) in zip(trials, dists) where bestL == nil || d < bestL!.1 { bestL = (l, d) }
            if let bestL, bestL.1 < base * 0.9 {
                let out = LocalContrastOp.apply(img, bestL.0)
                let d = err(out)
                p.diagnostics.append(String(format: "Detail (texture %.2f, structure %.2f): detail distance %.3f → %.3f; ",
                                            bestL.0.texture, bestL.0.structure, base, bestL.1)
                                     + terms(out, speckleBase).text + (d < e * 1.02 ? " — ✓ kept" : " — ✗ rejected"))
                if d < e * 1.02 { p.ops.append(.lct(bestL.0)); img = out; e = d }
            } else {
                p.diagnostics.append(String(format: "Detail: no setting got the fine detail ≥10 %% closer (distance %.3f, best %.3f)",
                                            base, bestL?.1 ?? base))
            }
            // Large-scale contrast: dark nebulae that sit on grey gas of almost the same brightness, which
            // no tone curve can separate; kept when the whole score (dark lanes included) gets closer.
            let larges: [Double] = [0.1, 0.15, 0.2, 0.25, 0.35]
            let imgLS = img
            let lsOut = Par.map(larges.count) { k -> AstroImage in
                var l = LCTParams(); l.largeScale = larges[k]; return LocalContrastOp.apply(imgLS, l)
            }
            // The same, followed by the tone curve fitted to the reference again: large-scale contrast
            // darkens the dark lanes, and refitting the tones brings the darkest parts back to the
            // reference's black while the gas around them keeps the contrast (brighter gas, same black).
            let refit: [(CurvesParams, AstroImage)?] = Par.map(larges.count) { k -> (CurvesParams, AstroImage)? in
                guard tools.curves,
                      let pts = PixelMatch.toneBaseline(lsOut[k], refS, aligned.weight, lightness: colourImage) else { return nil }
                var c = CurvesParams(); c.curves[colourImage ? .luminance : .rgbk] = pts
                return (c, CurvesOp.apply(lsOut[k], c))
            }
            // The score works on reduced, slightly blurred images and sees a gentle large-scale boost as
            // neutral even where the dark nebulae clearly separate from the gas by eye: the strongest
            // setting that costs at most 1.5 % is taken; with the tone refit, only one that scores better.
            var bestLS: (Int, Float, Bool)?
            for k in 0..<larges.count {
                let d = err(lsOut[k])
                let ok = d <= e * 1.015
                p.diagnostics.append(String(format: "Large-scale contrast %.2f: ", larges[k]) + terms(lsOut[k], speckleBase).text
                                     + (ok ? " — within 1.5 %" : ""))
                if ok { bestLS = (k, d, false) }
                if let r = refit[k] {
                    let dr = err(r.1)
                    let okr = dr < e && dr < (bestLS?.1 ?? .greatestFiniteMagnitude)
                    p.diagnostics.append(String(format: "Large-scale contrast %.2f + tone refit: ", larges[k]) + terms(r.1, speckleBase).text
                                         + (okr ? " — better" : ""))
                    if okr { bestLS = (k, dr, true) }
                }
            }
            if let b = bestLS {
                var l = LCTParams(); l.largeScale = larges[b.0]
                p.ops.append(.lct(l))
                if b.2, let r = refit[b.0] {
                    p.ops.append(.curves(r.0)); img = r.1
                } else {
                    img = lsOut[b.0]
                }
                e = b.1
            }
        }
        // Bright OIII structures: the reference's brightest quarter where it is neutral or bluish (OIII walls
        // and ridges, white-grey in a typical SHO/OHS rendering). The global tone curve cannot lift them
        // without lifting the red Hα gas of the same brightness, and Vector Color Grading barely acts on
        // nearly grey pixels. Their brightness comes from the lightness source, so NarrowbandNormalization's
        // "Line mix" lightness is fitted again with those places weighted more (OIII then counts more in the
        // brightness). Kept when they get closer by at least 2 L, the whole image at most 1 % worse and no
        // more clipping (the tool's soft shoulder keeps the brightest parts from clipping).
        if tools.nbn, let lines, img.channels >= 3 {
            let nbnIdx = p.ops.indices.filter { if case .nbn = p.ops[$0] { return true }; return false }
            if nbnIdx.count == 1, case .nbn(let q0) = p.ops[nbnIdx[0]] {
                let ni = nbnIdx[0]
                let ridge: [Bool] = {
                    var vals: [Float] = []
                    for i in 0..<refLab.L.count where aligned.weight[i] > 0 { vals.append(refLab.L[i]) }
                    guard vals.count > 1000 else { return [Bool](repeating: false, count: refLab.L.count) }
                    vals.sort()
                    let t = vals[Int(0.75 * Float(vals.count - 1))]
                    return (0..<refLab.L.count).map { (i: Int) -> Bool in
                        guard aligned.weight[i] > 0, refLab.L[i] >= t else { return false }
                        let a = refLab.a[i], b = refLab.b[i]
                        let c = (a * a + b * b).squareRoot()
                        var h = atan2f(b, a) * 180 / Float.pi
                        if h < 0 { h += 360 }
                        return c < 12 || (h > 180 && h < 300)
                    }
                }()
                let nR = ridge.filter { $0 }.count
                func ridgeL(_ x: AstroImage) -> Float {
                    let lab = LabImage(PixelMatch.smooth(x))
                    var s: Double = 0, k = 0.0
                    for i in 0..<ridge.count where ridge[i] { s += Double(lab.L[i]); k += 1 }
                    return k > 0 ? Float(s / k) : 0
                }
                var rs: Double = 0
                for i in 0..<ridge.count where ridge[i] { rs += Double(refLab.L[i]) }
                let target: Float = nR > 0 ? Float(rs / Double(nR)) : 0
                let base = p
                let baseImg = Matcher.render(base, current: current, lines: lines)
                let eBase = err(baseImg), l0 = ridgeL(baseImg)
                if nR < 300 {
                    p.diagnostics.append("Bright OIII: the reference has too few neutral or bluish bright areas here")
                } else if target - l0 <= 2.5 {
                    p.diagnostics.append(String(format: "Bright OIII: already close (L %.1f vs reference %.1f)", l0, target))
                } else {
                    var trials: [NBNParams] = []
                    for k in [Float(2), 5, 12] {
                        let wr = (0..<w.count).map { (i: Int) -> Float in ridge[i] ? w[i] * (1 + k) : w[i] }
                        if let m = PixelMatch.fitLightMix(lines, q0, refLab, wr) {
                            var q = q0; q.lightness = .mix; q.lightMix = m; trials.append(q)
                        }
                    }
                    let outs = Par.map(trials.count) { (k: Int) -> AstroImage in
                        var t = base; t.ops[ni] = .nbn(trials[k])
                        return Matcher.render(t, current: current, lines: lines)
                    }
                    let clip0 = clipPenalty(baseImg)
                    var pick: (Int, Float, Float)?
                    for k in 0..<outs.count {
                        let s = err(outs[k]), lr = ridgeL(outs[k])
                        let ok = s <= max(e, eBase) * 1.01 && clipPenalty(outs[k]) <= clip0 + 0.05
                            && lr - l0 >= 2 && abs(target - lr) < abs(target - l0)
                        if ok, abs(target - lr) < (pick.map { abs(target - $0.2) } ?? .infinity) { pick = (k, s, lr) }
                    }
                    if let pk = pick {
                        let m = trials[pk.0].lightMix
                        p.diagnostics.append(String(format: "Bright OIII: line mix lightness SII %.2f / Hα %.2f / OIII %.2f → L %.1f → %.1f (reference %.1f); score %.2f → %.2f",
                                                    m[0], m[1], m[2], l0, pk.2, target, e, pk.1))
                        p.ops[ni] = .nbn(trials[pk.0]); img = outs[pk.0]; e = pk.1
                    } else {
                        p.diagnostics.append(String(format: "Bright OIII: L %.1f vs reference %.1f; no lightness mix brought them closer without costing more than 1 %% or clipping",
                                                    l0, target))
                    }
                }
            }
        }
        // Dark lanes: colour and depth. Done last, on the darkest 35 % only (luminance range mask), so the
        // palette and the gas colours stay as found. Saturation (more umber, or more neutral) and brightness
        // (deeper) are tried together; the setting that brings the lanes' colour strength and lightness
        // closest to the reference's is kept, if the whole gets at most 1 % worse.
        if tools.vectra && tools.masks && img.channels >= 3 {
            func lane(_ x: AstroImage) -> (c: Float, l: Float) {
                let lab = LabImage(PixelMatch.smooth(x))
                var sc: Double = 0, sl: Double = 0, n = 0.0
                for i in 0..<lab.L.count where darkMask[i] {
                    sc += Double((lab.a[i] * lab.a[i] + lab.b[i] * lab.b[i]).squareRoot()); sl += Double(lab.L[i]); n += 1
                }
                return n > 0 ? (Float(sc / n), Float(sl / n)) : (0, 0)
            }
            var rc: Double = 0, rl: Double = 0, nl = 0.0
            for i in 0..<refLab.L.count where darkMask[i] {
                rc += Double((refLab.a[i] * refLab.a[i] + refLab.b[i] * refLab.b[i]).squareRoot()); rl += Double(refLab.L[i]); nl += 1
            }
            let target: (c: Float, l: Float) = nl > 0 ? (Float(rc / nl), Float(rl / nl)) : (0, 0)
            let l0 = lane(img)
            func dist(_ v: (c: Float, l: Float)) -> Float { abs(v.c - target.c) + 0.7 * abs(v.l - target.l) }
            let d0 = dist(l0)
            if d0 > 0.8 {
                let n = img.planeSize, ch = min(3, img.channels), px = img.pixels
                var Ls = (0..<n).map { i -> Float in var v: Float = 0; for c in 0..<ch { v += px[c * n + i] }; return v / Float(ch) }
                Ls.sort()
                let hi = Double(Ls[Int(0.35 * Float(n - 1))])
                var combos: [(Double, Double)] = []
                for sat in [-60.0, -35, 0, 30, 60] {
                    for bri in [0.0, -10, -20, 10] where !(sat == 0 && bri == 0) { combos.append((sat, bri)) }
                }
                func params(_ c: (Double, Double)) -> VectraParams {
                    var v = VectraParams()
                    v.saturation = [Double](repeating: c.0, count: 6)
                    v.brightness = [Double](repeating: c.1, count: 6)
                    v.rangeEnabled = true; v.rangeMin = 0; v.rangeMax = hi; v.feather = 0.25; v.shadowAuthority = 0
                    return v
                }
                let imgN = img
                let outs = Par.map(combos.count) { k -> AstroImage in VectraOp.apply(imgN, params(combos[k])) }
                var pick: (Int, Float, Float)?
                for k in 0..<combos.count {
                    let dsc = err(outs[k]), lv = lane(outs[k]), dd = dist(lv)
                    let ok = dsc <= e * 1.01 && dd < d0 - 0.3
                    if ok, dd < (pick?.2 ?? d0) { pick = (k, dsc, dd) }
                }
                if let pk = pick {
                    let lv = lane(outs[pk.0])
                    p.diagnostics.append(String(format: "Dark lanes: saturation %+.0f %%, brightness %+.0f → colour %.1f → %.1f, L %.1f → %.1f (reference colour %.1f, L %.1f); score %.2f → %.2f",
                                                combos[pk.0].0, combos[pk.0].1, l0.c, lv.c, l0.l, lv.l, target.c, target.l, e, pk.1))
                    p.ops.append(.vectra(params(combos[pk.0]))); img = outs[pk.0]; e = pk.1
                } else {
                    p.diagnostics.append(String(format: "Dark lanes: no change brought them closer without costing more than 1 %% (colour %.1f vs %.1f, L %.1f vs %.1f)",
                                                l0.c, target.c, l0.l, target.l))
                }
            }
        }
        p.deltaEAfter = e
        p.diagnostics.append("Final: " + terms(img, speckleBase).text)
        p.diagnostics.append("Tones after: " + thirdsText(img))
        do {
            let la = lowQuantiles(LabImage(PixelMatch.smooth(img)).L)
            p.diagnostics.append(String(format: "Darkest tones after (1st / 3rd percentile): L %.1f / %.1f vs ref %.1f / %.1f", la.0, la.1, refLow.0, refLow.1))
        }
        p.scoreBefore = p.deltaEBefore
        p.scoreAfter = e

        let finalMask = LookMatch.measureMask(aligned.weight, width: ref.width, height: ref.height)
        let refLook = LookMatch.measure(ref, mask: finalMask), finalLook = LookMatch.measure(img, mask: finalMask)
        for k in 0..<6 where refLook.hueShare[k] > 0.12 && finalLook.hueShare[k] < refLook.hueShare[k] * 0.35 {
            p.unreachable.append(VectraParams.names[k])
        }
        // the tone baseline leads; every NarrowbandNormalization step applies it to the lines itself
        if let c = baseCurve {
            p.ops = [.curves(c)] + p.ops
        }
        if !baseTone.isEmpty {
            p.ops = p.ops.map { op -> ToolOp in
                if case .nbn(var q) = op { q.lineTone = baseTone; return .nbn(q) }
                return op
            }
        }
        p.timings = prof.report()
        return p
    }

    /// Without alignment: compare the overall look (tone, colour, detail) and Apple Vision's impression.
    static func matchLook(_ current: AstroImage, lines: NBNLines?, reference: AstroImage,
                          tools: MatchTools, baseNBN base0: NBNParams, progress: (String) -> Void) -> MatchProposal {
        var baseNBN = NBNParams()
        baseNBN.protection = base0.protection; baseNBN.knee = base0.knee
        let ref = LookMatch.measure(reference)
        let refPrint = LookMatch.featurePrint(reference)
        var p = MatchProposal()
        func total(_ img: AstroImage) -> Float {
            LookMatch.distance(LookMatch.measure(img), ref) + LookMatch.visionDistance(LookMatch.featurePrint(img), refPrint)
        }
        p.scoreBefore = total(current)
        var img = current
        if tools.nbn, let lines {
            progress(LS("Trying palettes…"))
            var best: (NBNParams, Float, AstroImage)?
            for pal in NBNPalette.allCases where pal != .custom {
                for o in [0.75, 1.0, 1.5] {
                    var q = baseNBN; q.palette = pal; q.oiiiBoost = o; q.siiBoost = 1
                    let out = NBNOp.apply(lines, original: current, q)
                    let d = LookMatch.colourDistance(LookMatch.measure(out), ref)
                    if best == nil || d < best!.1 { best = (q, d, out) }
                }
            }
            if let best { p.ops.append(.nbn(best.0)); img = best.2 }
        }
        for pass in 0..<max(1, tools.passes) {
            progress(LS("Correction pass {0}…", pass + 1))
            setProgress(0.2 + 0.7 * Double(pass) / Double(max(1, tools.passes)))
            let before = total(img)
            var cur = before
            if tools.curves {
                let look = LookMatch.measure(img)
                var pts = [CurvePoint(x: 0, y: 0)]
                for i in [2, 5, 8, 10, 12, 15, 18] {
                    let x = Double(look.tone[i]), y = Double(ref.tone[i])
                    guard x > 0.02, x < 0.98, x > pts.last!.x + 0.04 else { continue }
                    let y0 = pts.last!.y
                    let slope = min(3, max(0.33, (y - y0) / (x - pts.last!.x)))
                    pts.append(CurvePoint(x: x, y: min(0.99, max(y0 + 0.005, y0 + (x - pts.last!.x) * slope))))
                }
                pts.append(CurvePoint(x: 1, y: 1))
                var c = CurvesParams(); c.curves[.luminance] = pts
                if !c.isIdentity {
                    let out = CurvesOp.apply(img, MatchProposal.scale(.curves(c), 0.7).curvesParams!)
                    let d = total(out)
                    if d < cur { p.ops.append(MatchProposal.scale(.curves(c), 0.7)); img = out; cur = d }
                }
            }
            if tools.vectra, img.channels >= 3 {
                let look = LookMatch.measure(img)
                var v = VectraParams(); v.shadowAuthority = 20
                for k in 0..<6 where look.hueShare[k] > 0.03 && ref.hueShare[k] > 0.03 {
                    v.hue[k] = Double(min(20, max(-20, LookMatch.hueDiff(ref.hueMean[k], look.hueMean[k]) * 0.5)))
                    if look.chroma[k] > 0 {
                        v.saturation[k] = min(40, max(-40, Double(ref.chroma[k] / look.chroma[k] - 1) * 50))
                    }
                }
                if !v.isIdentity {
                    let out = VectraOp.apply(img, v)
                    let d = total(out)
                    if d < cur { p.ops.append(.vectra(v)); img = out; cur = d }
                }
            }
            if cur > before * 0.98 { break }
        }
        p.scoreAfter = total(img)
        return p
    }

    /// Runs the proposal's tools on an image (used for previews; `lines` must match its size).
    static func render(_ p: MatchProposal, current: AstroImage, lines: NBNLines?) -> AstroImage {
        stages(p, current: current, lines: lines).last?.1 ?? current
    }

    /// Every step's result in order, so each can be applied with its own preview.
    static func stages(_ p: MatchProposal, current: AstroImage, lines: NBNLines?) -> [(ToolOp, AstroImage)] {
        var img = current
        var out: [(ToolOp, AstroImage)] = []
        for op in p.ops {
            switch op {
            case .nbn(let n):
                guard let lines, lines.width == current.width, lines.height == current.height else { continue }
                // Lightness "Original" takes the brightness of the image as it is at this step, as the
                // tool does when applied (and as the match scored it): for a second NarrowbandNormalization
                // that is the first round's result, not the step-9 image.
                img = NBNOp.apply(lines, original: img, n)
            case .curves(let c): img = CurvesOp.apply(img, c)
            case .vectra(let v): img = VectraOp.apply(img, v)
            case .lct(let l): img = LocalContrastOp.apply(img, l)
            case .scnr(let g): img = SCNROp.apply(img, g)
            case .residue(let r): img = ResidueOp.apply(img, r)
            case .nxt, .lut, .finalTouch: continue
            }
            out.append((op, img))
        }
        return out
    }
}

extension ToolOp {
    var curvesParams: CurvesParams? { if case .curves(let c) = self { return c }; return nil }
}

// MARK: - Model

@MainActor
final class MatchModel: ObservableObject {
    @Published var referenceURL: URL?
    /// Title and page of a reference taken from AstroBin.
    @Published private(set) var source: ReferenceInbox.Item?
    @Published private(set) var referenceImage: CGImage?
    @Published var tools = MatchTools()
    @Published var strength = 1.0
    @Published private(set) var proposal: MatchProposal?
    @Published private(set) var proposalImage: CGImage?
    @Published private(set) var currentImage: CGImage?
    /// The reference turned, scaled and cropped onto the image (after an aligned analysis).
    @Published private(set) var alignedImage: CGImage?
    @Published var showAligned = true
    /// View only: show your image turned and scaled into the reference's framing (Apply is unaffected).
    @Published var referenceFraming = false { didSet { Task { await updateFraming() } } }
    @Published private(set) var proposalInRef: CGImage?
    @Published private(set) var currentInRef: CGImage?
    var canShowReferenceFraming: Bool { aligned?.refToWork != nil }
    private var aligned: AlignedReference?
    @Published private(set) var busy: String?
    /// Progress of the analysis (0…1), nil when none is running.
    @Published private(set) var progress: Double?
    @Published private(set) var message: String?
    /// Set when the reference could not be aligned: shown as an alert asking for another reference.
    @Published var alignFailure: String?
    /// Set when the reference is aligned but a poor guide (framing): shown as an alert; the user may continue.
    @Published var fitWarning: String?
    /// The actions the last Apply added (for "Undo match").
    @Published private(set) var appliedIDs: [UUID] = []
    /// Processing steps already applied (before this match); they are replaced when the match is applied.
    @Published private(set) var existingSteps = 0
    private weak var proc: Processor?

    private var reference: AstroImage?
    private var current: AstroImage?
    private var lines: NBNLines?
    /// Each tool's preview-size result for the shown strength, to apply with.
    private var stageResults: [(ToolOp, AstroImage)] = []
    private var renderTask: Task<Void, Never>?

    /// Reference images kept for this deep-sky object (newest first, one per title), so they can be used
    /// again without going back to AstroBin.
    static func recentReferences(in dir: URL?) -> [URL] {
        var seen = Set<String>(), out: [URL] = []
        for u in ReferenceLibrary.files(in: dir) where seen.insert(displayName(u)).inserted { out.append(u) }
        return out
    }

    /// File name without the 4-character download tag and the extension.
    static func displayName(_ url: URL) -> String {
        var n = url.deletingPathExtension().lastPathComponent
        if let r = n.range(of: #" [0-9A-F]{4}$"#, options: .regularExpression) { n.removeSubrange(r) }
        return n
    }

    /// Where chosen images are kept (the deep-sky object's reference set); set by the dialog.
    var libraryFolder: URL?

    func chooseReference() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.jpeg, .png, .tiff, .heic, .bmp, .gif,
                                     UTType(filenameExtension: "fits"), UTType(filenameExtension: "fit")].compactMap { $0 }
        panel.message = LS("Choose an image whose look the processing should match")
        guard panel.runModal() == .OK, var url = panel.url else { return }
        // a copy is kept in the object's reference set, so it is listed for its other stacks too
        if let dir = libraryFolder, url.deletingLastPathComponent().standardizedFileURL != dir.standardizedFileURL {
            let dest = dir.appendingPathComponent(url.lastPathComponent)
            if !FileManager.default.fileExists(atPath: dest.path) { try? FileManager.default.copyItem(at: url, to: dest) }
            if FileManager.default.fileExists(atPath: dest.path) { url = dest }
        }
        Task { await loadReference(url) }
    }

    func loadFromAstroBin(_ item: ReferenceInbox.Item) async {
        await loadReference(item.file)
        if referenceURL == item.file { source = item }
    }

    func loadReference(_ url: URL) async {
        busy = LS("Loading reference…")
        defer { busy = nil }
        do {
            let img = try await Task.detached { try ReferenceImage.load(url) }.value
            // A new reference starts from scratch: a match applied from the previous one is taken back,
            // and nothing of its analysis (alignment, proposal, strength, framing) is kept.
            if let proc, proc.matchRecord != nil { await undoMatch(proc) }
            renderTask?.cancel()
            stageResults = []
            strength = 1
            if referenceFraming { referenceFraming = false }
            reference = img
            referenceURL = url
            source = nil
            referenceImage = await renderPlain(img)
            alignedImage = nil
            aligned = nil
            proposalInRef = nil
            currentInRef = nil
            proposal = nil
            proposalImage = nil
            message = max(img.width, img.height) < 1200
                ? "This reference is small (\(img.width) × \(img.height) px): too few stars may be visible to align it with your image. A larger version works better."
                : nil
        } catch {
            message = LS("Could not load the reference: {0}", error.localizedDescription)
        }
    }

    /// Loads the current image (and the S, H, O lines when NarrowbandNormalization can still be used).
    /// The match always works from the step-9 image (before any Processing tool), so earlier matches or
    /// edits do not leak into a new one; applying replaces the processing steps (after asking).
    /// The image the match was last set up for; another image starts the dialog from scratch.
    private var imageKey: String?

    func refresh(_ proc: Processor) async {
        self.proc = proc
        let key = Self.imageKey(proc)
        if let old = imageKey, old != key { forgetReference() }
        imageKey = key
        current = await proc.originalDialogImage()
        existingSteps = proc.steps.count
        lines = await proc.previewLines()
        currentImage = await renderPlain(current)
    }

    /// Reasons the reference is a poor guide for this image (empty: fine). Calibrated on 12 references of
    /// the Cygnus wall (measured as this function measures, at the 640 px matching size): the ones that
    /// matched well (FF3E, 4125, 3208) cover the whole image, the image fills about 40–50 % of their area
    /// and they have about 1,350–1,500 px across it; the wide fields that matched badly (1832, DB52, 7536)
    /// fill about 15–18 % and have about 770–880 px across it; close-ups cover 28–67 % of the image.
    static func referenceIssues(_ a: AlignedReference, workWidth: Int, workHeight: Int) -> [String] {
        var out: [String] = []
        let al = a.alignment
        if al.overlap < 0.6 {
            out.append(String(format: LS("It covers only %.0f %% of your image, so the rest of your image is not compared with anything (a close-up of part of your field)."), al.overlap * 100))
        }
        if let size = a.referenceSize, al.stars > 0 {
            let areaInRef = al.overlap * al.scale * al.scale * Double(workWidth * workHeight)
            let share = areaInRef / Double(max(1, size.0 * size.1))
            let across = al.scale * Double(workWidth)
            if share < 0.25 {
                out.append(String(format: LS("Your image is only %.0f %% of the reference's area (a much wider field): the colours of the reference as a whole come mostly from parts outside your image."), share * 100))
            }
            if across < 1100 {
                out.append(String(format: LS("Only about %.0f of the reference's pixels lie across your image, so its detail and colours there are coarse."), across))
            }
        }
        return out
    }

    /// The aligned reference waiting for “Continue anyway” after a framing warning.
    private var pendingAligned: AlignedReference?

    /// For the timing report in the log.
    private weak var logPipe: Pipeline?
    private var alignSeconds: Double?

    func analyse(_ proc: Processor, pipe: Pipeline) async {
        logPipe = pipe
        alignSeconds = nil
        await refresh(proc)
        guard let current, let reference else { return }
        busy = LS("Analysing…")
        message = nil
        fitWarning = nil
        pendingAligned = nil
        Matcher.resetProgress()
        progress = 0
        let poll = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.progress = Matcher.progressValue
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        defer { poll.cancel(); progress = nil }
        let report: @Sendable (String) -> Void = { [weak self] s in
            // after Esc the abandoned analysis may still report; it must not show as running again
            Task { @MainActor in if !Abort.requested { self?.busy = s } }
        }
        // The stretched image still has its stars (same framing as the processed one): used to align.
        // Prefer the star layer from Star removal (stars only), else the stretched image; also look in the
        // work folder, so earlier runs can be used.
        // (a broadband colour image has one item, "RGB", instead of the lines)
        var candidates: [URL] = (["RGB stars", "H stars", "O stars", "S stars"].map { pipe.output(.starRemoval, $0) }
                                 + ["RGB", "H", "O", "S"].map { pipe.output(.stretch, $0) }).compactMap { $0 }
        if let dir = pipe.workDir {
            for f in ["07_stars_RGB.fits", "06_stretch_RGB.fits",
                      "07_stars_H.fits", "07_stars_O.fits", "07_stars_S.fits", "06_stretch_H.fits", "06_stretch_O.fits",
                      "06_stars_HO.fits", "06_stars_SO.fits", "05_stretch_HO.fits", "05_stretch_SO.fits"] {
                candidates.append(dir.appendingPathComponent(f))
            }
        }
        let existing = candidates.filter { FileManager.default.fileExists(atPath: $0.path) }
        let starsURL = existing.first
        // a second chance: the first image of the other kind (star layer ↔ stretched image with stars)
        let otherURL: URL? = starsURL.flatMap { first in
            let firstIsLayer = first.lastPathComponent.contains("stars")
            return existing.first { $0 != first && $0.lastPathComponent.contains("stars") != firstIsLayer }
        }
        let size = proc.imageSize
        let alignedOrStop: AlignedReference?
        let tAlign = CFAbsoluteTimeGetCurrent()
        defer { if alignSeconds == nil { alignSeconds = CFAbsoluteTimeGetCurrent() - tAlign } }
        do { alignedOrStop = try await Jobs.run(LS("Aligning the reference")) { () -> AlignedReference? in
            // only an image with exactly the same framing (same crop) can stand in for the processed one
            let stars = starsURL.flatMap { try? FITS.read($0) }
                .flatMap { s -> AstroImage? in
                    (size.map { Int($0.width) == s.width && Int($0.height) == s.height } ?? false) ? s : nil
                }
                .map { Preview.downsample($0, maxSide: kDialogSide) }
            let other = otherURL.flatMap { try? FITS.read($0) }
                .flatMap { s -> AstroImage? in
                    (size.map { Int($0.width) == s.width && Int($0.height) == s.height } ?? false) ? s : nil
                }
                .map { Preview.downsample($0, maxSide: kDialogSide) }
            return Matcher.alignReference(current: current, stars: stars, reference: reference,
                                          moreStars: other.map { [$0] } ?? [], progress: report)
        } } catch { stoppedByEsc(); return }
        alignSeconds = CFAbsoluteTimeGetCurrent() - tAlign
        let name = source?.title ?? referenceURL.map(Self.displayName) ?? LS("This image")
        guard let aligned = alignedOrStop else {
            // Alignment failed: stop here and ask for another reference.
            clearResult()
            let (na, nb) = StarAlign.lastCounts
            alignFailure = "“\(name)” could not be aligned with your image, so it was not used for a match. "
                + (starsURL == nil ? "No image with stars from the workflow was found (run Star removal first)."
                   : String(format: "Stars found: %d in your image, %d in the reference; best match %d stars (30 needed); nebula agreement %.2f (0.25 needed).",
                            na, nb, StarAlign.lastBest, StarAlign.lastCorr))
                + LS("\n\nPlease choose a different reference image of the same field — ideally one that shows about the same area as your image, at a similar or higher resolution.")
            message = alignFailure
            if let f = alignFailure { pipe.addLog("Match Reference: " + f.replacingOccurrences(of: "\n\n", with: " ")) }
            busy = nil
            return
        }
        // Framing check: a reference that shows a much wider field, too few pixels over the image, or only
        // part of it is a poor guide. Ask first; the user may continue anyway.
        let work = Preview.downsample(current, maxSide: LookMatch.workSide)
        let issues = Self.referenceIssues(aligned, workWidth: work.width, workHeight: work.height)
        if !issues.isEmpty {
            clearResult()
            self.aligned = aligned
            let W = current.width, H = current.height
            let full = await Task.detached { aligned.render(width: W, height: H) }.value
            alignedImage = await renderPlain(full)
            pendingAligned = aligned
            fitWarning = "“\(name)” is aligned, but it is not an ideal reference for your image:\n\n• "
                + issues.joined(separator: "\n• ")
                + LS("\n\nThe match will look less like this reference than you expect. Please choose a reference whose framing is closer to your image (about the same area, at a similar or higher resolution), or continue anyway.")
            message = fitWarning
            busy = nil
            return
        }
        await runMatch(proc, aligned: aligned)
    }

    /// “Continue anyway” after a framing warning.
    func continueAnyway(_ proc: Processor) async {
        guard let a = pendingAligned else { return }
        pendingAligned = nil
        fitWarning = nil
        message = nil
        busy = LS("Analysing…")
        Matcher.resetProgress()
        progress = 0
        let poll = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.progress = Matcher.progressValue
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        defer { poll.cancel(); progress = nil }
        await runMatch(proc, aligned: a)
    }

    /// Esc during Analyse: nothing is proposed.
    private func stoppedByEsc() {
        clearResult()
        busy = nil
        message = LS("Analysis stopped with Esc. Press Analyse to start again.")
    }

    private func clearResult() {
        proposal = nil
        aligned = nil
        alignedImage = nil
        proposalImage = nil
        stageResults = []
    }

    /// The match itself, against an aligned reference.
    private func runMatch(_ proc: Processor, aligned: AlignedReference) async {
        guard let current, let reference else { busy = nil; return }
        let tools = self.tools, lines = self.lines, base = proc.nbn
        let report: @Sendable (String) -> Void = { [weak self] s in
            // after Esc the abandoned analysis may still report; it must not show as running again
            Task { @MainActor in if !Abort.requested { self?.busy = s } }
        }
        let tMatch = CFAbsoluteTimeGetCurrent()
        guard let p = try? await Jobs.run(LS("Matching the reference"), {
            Matcher.propose(current: current, lines: lines, aligned: aligned, reference: reference, tools: tools,
                            baseNBN: base, progress: report)
        }) else { stoppedByEsc(); return }
        let matchSeconds = CFAbsoluteTimeGetCurrent() - tMatch
        proposal = p
        self.aligned = aligned
        let tShow = CFAbsoluteTimeGetCurrent()
        let W = current.width, H = current.height
        let full = await Task.detached { aligned.render(width: W, height: H) }.value
        alignedImage = await renderPlain(full)
        busy = nil
        await renderProposal()
        logTimings(p, match: matchSeconds, show: CFAbsoluteTimeGetCurrent() - tShow)
        // Stability check (developer option: run with NEBULIST_STABILITY=1): the same match on the same data
        // stretched softer and harder, to see how much the result still depends on the stretch.
        if ProcessInfo.processInfo.environment["NEBULIST_STABILITY"] != nil, let pipe = logPipe {
            busy = LS("Stability check…")
            let rows: [String] = await Task.detached { () -> [String] in
                func describe(_ name: String, _ q: MatchProposal) -> String {
                    let nbn = q.summary.first { $0.contains("NarrowbandNormalization") } ?? "no NarrowbandNormalization"
                    return "  " + name + String(format: ": ΔE %.2f, score %.2f — ", q.deltaEAfter, q.scoreAfter) + nbn
                }
                func gamma(_ a: [Float], _ g: Float) -> [Float] { a.map { powf(max(0, $0), g) } }
                var out = ["🧪 Stability check (same data, three stretches):", describe("as stretched", p)]
                var des: [Float] = [p.deltaEAfter]
                for (name, g) in [(LS("softer (γ 1.5)"), Float(1.5)), (LS("harder (γ 0.65)"), Float(0.65))] {
                    var c = current
                    c.pixels = gamma(c.pixels, g)
                    let l: NBNLines? = lines.map { NBNLines(h: gamma($0.h, g), s: gamma($0.s, g), o: gamma($0.o, g),
                                                           width: $0.width, height: $0.height, available:$0.available) }
                    let q = Matcher.propose(current: c, lines: l, aligned: aligned, reference: reference, tools: tools,
                                            baseNBN: base, progress: { _ in })
                    out.append(describe(name, q))
                    if let t = q.diagnostics.first(where: { $0.hasPrefix("Tone baseline") }) { out.append("    " + t) }
                    des.append(q.deltaEAfter)
                }
                out.append(String(format: "  spread of the final ΔE: %.2f", (des.max() ?? 0) - (des.min() ?? 0)))
                return out
            }.value
            for r in rows { pipe.addLog(r) }
            busy = nil
        }
    }

    /// The timing breakdown of the analysis, in the main window's log.
    private func logTimings(_ p: MatchProposal, match: Double, show: Double) {
        guard let pipe = logPipe else { return }
        func f(_ s: Double) -> String { String(format: s < 10 ? "%.2f s" : "%.1f s", s) }
        var lines = ["⏱ Match Reference timing:"]
        if let a = alignSeconds { lines.append("  Alignment: \(f(a))") }
        lines.append("  Matching: \(f(match))")
        for t in p.timings { lines.append("    \(t.stage): \(f(t.seconds))") }
        lines.append("  Preview of the proposal: \(f(show))")
        let cores = ProcessInfo.processInfo.activeProcessorCount
        lines.append("  (\(cores) cores; working size \(LookMatch.workSide) px)")
        if !p.diagnostics.isEmpty {
            lines.append("🔎 Match Reference diagnostics:")
            lines += p.diagnostics.map { "  " + $0 }
        }
        for l in lines { pipe.addLog(l) }
    }

    /// The proposal at the chosen strength, on the full preview-size image.
    func renderProposal() async {
        renderTask?.cancel()
        guard let p = proposal, let current else { return }
        let scaled = p.scaled(strength), lines = self.lines
        let task = Task { [weak self] in
            let stages = await Task.detached { Matcher.stages(scaled, current: current, lines: lines) }.value
            if Task.isCancelled { return }
            guard let self else { return }
            self.stageResults = stages
            self.proposalImage = await renderPlain(stages.last?.1 ?? current)
            await self.updateFraming()
        }
        renderTask = task
        await task.value
    }

    /// The proposal and the current image in the reference's framing (for viewing only).
    func updateFraming() async {
        guard referenceFraming, let a = aligned, a.refToWork != nil, let current else {
            proposalInRef = nil
            currentInRef = nil
            return
        }
        let result = stageResults.last?.1 ?? current
        let (p, c) = await Task.detached { (a.intoReferenceFrame(result), a.intoReferenceFrame(current)) }.value
        proposalInRef = await renderPlain(p)
        currentInRef = await renderPlain(c)
    }

    /// Applies each tool as a normal step (shown at once, full resolution finished in the background).
    func apply(_ proc: Processor) async {
        guard !stageResults.isEmpty else { return }
        busy = LS("Applying…")
        defer { busy = nil }
        // the proposal was computed from the step-9 image: earlier processing steps make way for it
        await proc.settle()
        let n = proc.steps.count
        let replaced = proc.steps.map(\.op)
        if n > 0 {
            guard await proc.removeTop(proc.topStepIDs(n)) else {
                message = LS("The earlier processing steps could not be removed (a tool is still busy). Try again in a moment.")
                return
            }
        }
        var count = 0
        for (op, img) in stageResults {
            if await proc.apply(op, preview: img) { count += 1 } else { break }
        }
        appliedIDs = proc.topStepIDs(count)
        proc.matchRecord = (appliedIDs, replaced)
        // the tool windows open with their defaults, not with the match's settings
        proc.resetToolSettings()
        message = count == stageResults.count
            ? "Applied \(count) step\(count == 1 ? "" : "s"). Fine-tune them in the tools, or undo the match here."
            : "Only \(count) of \(stageResults.count) steps could be applied."
        proposal = nil
        proposalImage = nil
        stageResults = []
        await refresh(proc)
    }

    func undoMatch(_ proc: Processor) async {
        guard let rec = proc.matchRecord else { return }
        busy = LS("Undoing the match…")
        defer { busy = nil }
        // wait for the full-resolution results still being computed, otherwise the steps are not free yet
        await proc.settle()
        if await proc.removeTop(rec.ids) {
            // bring back the processing steps the match had replaced
            var back = 0
            for op in rec.replaced { if await proc.apply(op) { back += 1 } }
            proc.matchRecord = nil
            proc.resetToolSettings()
            appliedIDs = []
            message = rec.replaced.isEmpty ? "Match undone." : "Match undone; \(back) earlier step\(back == 1 ? "" : "s") restored."
            await refresh(proc)
        } else {
            message = LS("Other actions were applied after the match; undo those in their tools first.")
        }
    }

    @MainActor static func imageKey(_ proc: Processor) -> String {
        "\(proc.sourceURL?.path ?? "")|\(proc.full?.width ?? 0)x\(proc.full?.height ?? 0)"
    }

    /// A new image: nothing of the previous one's reference or analysis is kept.
    func forgetReference() {
        renderTask?.cancel()
        reference = nil
        referenceURL = nil
        source = nil
        referenceImage = nil
        aligned = nil
        alignedImage = nil
        proposalInRef = nil
        currentInRef = nil
        proposal = nil
        proposalImage = nil
        stageResults = []
        strength = 1
        if referenceFraming { referenceFraming = false }
        message = nil
        alignFailure = nil
        fitWarning = nil
        appliedIDs = []
    }

    func close() {
        renderTask?.cancel()
        current = nil
        lines = nil
        stageResults = []
        proposalImage = nil
        currentImage = nil
        alignedImage = nil
        proposal = nil
        appliedIDs = []
    }
}

// MARK: - Window

struct MatchDialog: View {
    @EnvironmentObject var proc: Processor
    @EnvironmentObject var pipe: Pipeline
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var inbox = ReferenceInbox.shared
    @StateObject private var model = MatchModel()
    @State private var showCurrent = false
    @State private var confirmReplace = false
    @State private var confirmClear = false
    /// Bumped when the reference set changes, so the list is read again.
    @State private var libraryRevision = 0
    @State private var showRecent = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(LS("Match Reference")).font(.title3.bold())
                Text(LS("Find tool settings that give your image the look of a reference image")).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            Divider()
            HStack(spacing: 0) {
                let inRef = model.referenceFraming && model.proposalInRef != nil
                ComparePreview(after: inRef ? model.proposalInRef : (model.proposalImage ?? model.currentImage),
                               afterLabel: (model.proposalImage == nil ? "Current (analyse for a proposal)" : "Proposal")
                                   + (inRef ? " (turned to the reference)" : ""),
                               before: inRef ? model.currentInRef : model.currentImage,
                               reference: inRef ? model.referenceImage
                                   : (model.showAligned && model.alignedImage != nil ? model.alignedImage : model.referenceImage),
                               referenceLabel: !inRef && model.showAligned && model.alignedImage != nil ? "Reference (aligned)"
                                   : (model.source?.title ?? "Reference"),
                               fullWidth: proc.imageSize?.width,
                               showBefore: $showCurrent, busy: model.busy, progress: model.progress)
                Divider()
                ScrollView {
                    controls.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 360)
            }
            Divider()
            HStack {
                Spacer()
                Button(LS("Undo match")) { Task { await model.undoMatch(proc) } }
                    .disabled(proc.matchRecord == nil || model.busy != nil)
                Button(LS("Close")) { NSApp.keyWindow?.performClose(nil) }
                Button(LS("Apply")) {
                    if model.existingSteps > 0 { confirmReplace = true } else { Task { await model.apply(proc) } }
                }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.proposalImage == nil || model.busy != nil)
            }
            .padding(12)
        }
        .frame(minWidth: 1100, minHeight: 640)
        .alert(LS("The reference could not be aligned"), isPresented: Binding(
            get: { model.alignFailure != nil }, set: { if !$0 { model.alignFailure = nil } })) {
            Button(LS("Choose image…")) { model.alignFailure = nil; model.chooseReference() }
            Button(LS("Browse AstroBin…")) { model.alignFailure = nil; openWindow(id: "astrobin") }
            Button("OK", role: .cancel) { model.alignFailure = nil }
        } message: {
            Text(model.alignFailure ?? "")
        }
        .alert(LS("This reference is not ideal for your image"), isPresented: Binding(
            get: { model.fitWarning != nil && model.busy == nil }, set: { if !$0 { model.fitWarning = nil } })) {
            Button(LS("Continue anyway")) { Task { await model.continueAnyway(proc) } }
            Button(LS("Choose image…")) { model.fitWarning = nil; model.chooseReference() }
            Button(LS("Browse AstroBin…")) { model.fitWarning = nil; openWindow(id: "astrobin") }
            Button(LS("Cancel"), role: .cancel) { model.fitWarning = nil }
        } message: {
            Text(model.fitWarning ?? "")
        }
        .alert(LS("Replace the current processing?"), isPresented: $confirmReplace) {
            Button(LS("Replace"), role: .destructive) { Task { await model.apply(proc) } }
            Button(LS("Cancel"), role: .cancel) {}
        } message: {
            Text(LS("The match was computed from the step-9 image. Applying it removes the {0} processing step{1} already applied and adds the match's steps instead.", model.existingSteps, model.existingSteps == 1 ? "" : "s"))
        }
        // set up again whenever another image is loaded (also while the window stays open)
        .task(id: MatchModel.imageKey(proc)) {
            await model.refresh(proc)
            if let item = inbox.item {
                await model.loadFromAstroBin(item)
                inbox.item = nil   // taken: not loaded again for the next image
            }
        }
        .onChange(of: inbox.item) { item in
            if let item {
                Task {
                    await model.loadFromAstroBin(item)
                    inbox.item = nil
                }
            }
        }
        .onDisappear { model.close() }
        .task(id: model.strength) {
            // wait until the slider rests before recomputing the preview
            try? await Task.sleep(nanoseconds: 150_000_000)
            if !Task.isCancelled { await model.renderProposal() }
        }
    }

    private func pane(_ img: CGImage?, _ label: String) -> some View {
        ZStack(alignment: .top) {
            if let img {
                Image(decorative: img, scale: 1)
                    .resizable()
                    .interpolation(.medium)
                    .aspectRatio(contentMode: .fit)
                    .padding(8)
            } else {
                Text(label == LS("Reference") ? LS("Choose a reference image") : "")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Text(label)
                .font(.caption.bold())
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Color.black.opacity(0.6), in: Capsule())
                .foregroundStyle(.white)
                .padding(6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @AppStorage(LibraryHomes.referencesKey) private var referenceHome = ""

    @ViewBuilder private var controls: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionTitle("Reference")
            HStack {
                Button(LS("Choose image…")) { model.chooseReference() }
                Button(LS("Browse AstroBin…")) { openWindow(id: "astrobin") }
            }
            let _ = referenceHome
            let libDir = ReferenceLibrary.folder(pipe: pipe, proc: proc)
            let dso = ReferenceLibrary.target(pipe: pipe, proc: proc)
            let _ = libraryRevision
            let _ = { model.libraryFolder = libDir }()
            let recent = MatchModel.recentReferences(in: libDir)
            if recent.isEmpty {
                Text(dso.map { LS("No references kept for {0} yet.", $0) } ?? LS("No references kept for this stack yet."))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                // the whole header line opens and closes the list, not only the small arrow
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { showRecent.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .rotationEffect(.degrees(showRecent ? 90 : 0))
                        Text(dso.map { LS("References for {0} ({1})", $0, recent.count) } ?? LS("Recent references ({0})", recent.count))
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .font(.callout)
                if showRecent {
                    // at most 10 rows visible; more scroll
                    ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(recent, id: \.self) { url in
                            Button {
                                Task { await model.loadReference(url) }
                            } label: {
                                Text(MatchModel.displayName(url))
                                    .lineLimit(1).truncationMode(.middle)
                                    .foregroundStyle(Color.accentColor)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())   // the whole row is clickable
                            }
                            .buttonStyle(.plain)
                            .help(url.lastPathComponent)
                            .disabled(model.busy != nil)
                        }
                    }
                    .padding(.leading, 18)
                    .padding(.trailing, 12)
                    .font(.callout)
                    }
                    .scrollIndicators(.visible)
                    .frame(height: CGFloat(min(recent.count, 10)) * 19.5 + 2)
                }
                Button(role: .destructive) { confirmClear = true } label: {
                    Label(LS("Clear reference set"), systemImage: "trash")
                }
                .controlSize(.small)
                .disabled(model.busy != nil)
                .help(LS("Moves the reference images kept for {0} to the Trash", dso ?? LS("this stack")))
                .alert(LS("Clear the reference set{0}?", dso.map { LS(" for {0}", $0) } ?? ""), isPresented: $confirmClear) {
                    Button(LS("Move to Trash"), role: .destructive) {
                        ReferenceLibrary.clear(libDir)
                        libraryRevision += 1
                        // the reference shown (and its analysis) went with the set
                        model.forgetReference()
                    }
                    Button(LS("Cancel"), role: .cancel) {}
                } message: {
                    Text(LS("The {0} reference image(s) kept{1} are moved to the Trash (you can restore them from there). The reference shown now and its analysis are closed too; a match you already applied stays (Undo match still works). References of other objects are not touched.", ReferenceLibrary.files(in: libDir).count, dso.map { LS(" for {0}", $0) } ?? ""))
                }
            }
            if let src = model.source {
                VStack(alignment: .leading, spacing: 2) {
                    Text(src.title).font(.callout).lineLimit(2)
                    Link(LS("Open on AstroBin"), destination: src.page).font(.caption)
                }
            } else if let u = model.referenceURL {
                Text(u.lastPathComponent).lineLimit(1).truncationMode(.middle)
            }
            Text(LS("A finished image you like (JPEG, PNG, TIFF, HEIC, FITS or XISF). Only its overall look is used: tone, colours and detail, not the object or framing."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            SectionTitle("Tools the match may use")
            IToggle("NarrowbandNormalization (palette and line balance)", isOn: $model.tools.nbn)
                .disabled(proc.colourImage)
                .help(proc.colourImage ? LS("Not used for broadband colour: its channels are red, green and blue light, not S, H and O lines.") : "")
                .help(LS("Chooses the palette and the OIII / SII boosts. It rebuilds the colours from the S, H and O images, so it can also undo an earlier colour treatment."))
            IToggle("Curves (tone)", isOn: $model.tools.curves)
            IToggle("Vector Color Grading (hue and saturation)", isOn: $model.tools.vectra)
            IToggle("Local Contrast & Texture (detail)", isOn: $model.tools.lct)
            IToggle("Green cast removal", isOn: $model.tools.scnr)
                .help(LS("Takes a green tint out (SCNR), as much as brings the image closer to the reference"))
            IToggle("Colour balance per tone (red, green, blue curves)", isOn: $model.tools.colourCurves)
                .disabled(!model.tools.curves)
            IToggle("Masked corrections (shadows / midtones / highlights)", isOn: $model.tools.masks)
                .disabled(!model.tools.curves && !model.tools.vectra)
                .help(LS("Lets Curves and Vector Color Grading work on one brightness range at a time, with a feathered luminance mask as in the tools, where that brings the image closer"))
            Stepper(LS("Correction passes: {0}", model.tools.passes), value: $model.tools.passes, in: 1...5)
                .info(key: LS("Correction passes"))
                .help(LS("Each pass measures what is still different and adds another correction step if it helps"))

            Button {
                Task { await model.analyse(proc, pipe: pipe) }
            } label: {
                Label(LS("Analyse"), systemImage: "sparkle.magnifyingglass").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.referenceImage == nil || model.busy != nil || !proc.hasImage)

            if let p = model.proposal {
                SectionTitle("Proposal")
                HStack {
                    Text(LS("Strength"))
                    Slider(value: $model.strength, in: 0...1)
                    Text("\(Int((model.strength * 100).rounded())) %").monospacedDigit().frame(width: 44, alignment: .trailing)
                }
                ForEach(p.scaled(model.strength).summary, id: \.self) { line in
                    Text(line).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if let a = p.alignment {
                    Text(a.stars > 0
                         ? String(format: LS("Aligned on %d stars: reference scale ×%.2f, rotated %.0f°%@, covering %.0f %% of your image. Compared pixel by pixel."),
                                  a.stars, a.scale, a.rotation, a.mirrored ? ", mirrored" : "", a.overlap * 100)
                         : String(format: LS("Aligned by the nebula's structure%@, covering %.0f %% of your image. Compared pixel by pixel."),
                                  a.mirrored ? " (mirrored)" : "", a.overlap * 100))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Text(String(format: LS("Average colour difference ΔE %.1f → %.1f"), p.deltaEBefore, p.deltaEAfter))
                        .font(.caption).foregroundStyle(.secondary)
                    IPicker("Framing", selection: $model.referenceFraming) {
                        Text(LS("Yours")).tag(false)
                        Text(LS("Reference's")).tag(true)
                    }
                    .pickerStyle(.segmented)
                    .disabled(!model.canShowReferenceFraming)
                    .help(model.canShowReferenceFraming
                          ? LS("View only: turn and scale your image to the reference's framing. Apply is not affected.")
                          : LS("Available when the reference was aligned on stars"))
                    IToggle("Crop the reference to your framing", isOn: $model.showAligned).font(.caption)
                        .disabled(model.referenceFraming)
                } else {
                    let gain = p.scoreBefore > 0 ? max(0, 1 - p.scoreAfter / p.scoreBefore) : 0
                    Text(LS("Difference to the reference reduced by {0} %.", Int((gain * 100).rounded())))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !p.boosted.isEmpty {
                    Text(LS("Under-represented colours (Vector Color Grading):\n") + p.boosted.map { "• " + $0 }.joined(separator: "\n"))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if !p.unreachable.isEmpty {
                    Text(LS("Your data has little {0} where the reference shows it, so those colours cannot be matched fully.", p.unreachable.joined(separator: " and ").lowercased()))
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                Text(LS("Hold the space bar to see the step-9 image (what the match starts from) instead of the proposal."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let m = model.message {
                Text(m).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}


// MARK: - Preview with single / split view, linked zoom and before/after

/// The preview used across the app: one image or two side by side (proposal | reference), zoom and
/// scroll optionally linked, and the space bar to see "before" in place of "after".
struct ComparePreview: View {
    let after: CGImage?
    let afterLabel: String
    let before: CGImage?
    let reference: CGImage?
    let referenceLabel: String
    /// Width of the full-resolution image, for the zoom percentage.
    let fullWidth: CGFloat?
    @Binding var showBefore: Bool
    var busy: String? = nil
    var progress: Double? = nil

    enum Layout: String, CaseIterable, Identifiable {
        case single = "Single", split = "Split"
        var id: String { rawValue }
    }
    enum Single: String, CaseIterable, Identifiable {
        case result = "Proposal", reference = "Reference"
        var id: String { rawValue }
    }
    @State private var layout: Layout = .split
    @State private var single: Single = .result
    @State private var linked = true
    @State private var zoomFit = true
    @State private var magnification: CGFloat = 1
    @State private var center = CGPoint(x: 0.5, y: 0.5)
    @State private var magnificationRight: CGFloat = 1
    @State private var centerRight = CGPoint(x: 0.5, y: 0.5)
    @State private var areaSize = CGSize(width: 800, height: 600)
    @State private var pinchScale: CGFloat = 1

    private var left: CGImage? { showBefore ? (before ?? after) : after }
    private var leftLabel: String { showBefore ? "Current (space)" : afterLabel }
    /// Linking only makes sense when both images have the same framing (aligned reference).
    private var canLink: Bool {
        guard let a = after, let r = reference else { return false }
        return a.width == r.width && a.height == r.height
    }
    private var panes: Int { layout == .split ? 2 : 1 }

    private var pixelScale: CGFloat {
        guard let img = after, let fw = fullWidth, fw > 0 else { return 1 }
        return CGFloat(img.width) / fw
    }
    private var fitMagnification: CGFloat {
        guard let img = after, img.width > 0, img.height > 0 else { return 1 }
        let paneW = (areaSize.width - CGFloat(panes - 1) * 2) / CGFloat(panes)
        return min((paneW - 16) / CGFloat(img.width), (areaSize.height - 16) / CGFloat(img.height))
    }
    private func setZoom(_ z: CGFloat) {
        // leaving Fit (which grows around the middle while pinching): continue from the middle, not from
        // wherever the zoomed view was last, so the picture does not jump
        if zoomFit { center = CGPoint(x: 0.5, y: 0.5); centerRight = CGPoint(x: 0.5, y: 0.5) }
        let m = min(ZoomableImage.maxZoom, max(ZoomableImage.minZoom, z))
        magnification = m
        magnificationRight = m
        zoomFit = false
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("", selection: $layout) {
                    ForEach(Layout.allCases) { Text(LS($0.rawValue)).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 130)
                if layout == .single {
                    Picker("", selection: $single) {
                        ForEach(Single.allCases) { Text(LS($0.rawValue)).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 190)
                } else {
                    IToggle("Linked", isOn: $linked)
                        .disabled(!canLink)
                        .help(canLink ? LS("Zoom and scroll both sides together")
                                      : LS("Available once the reference is aligned to your image"))
                }
                Spacer()
                HStack(spacing: 4) {
                    Button(LS("Fit")) { zoomFit = true }
                        .buttonStyle(.bordered)
                        .tint(zoomFit ? .accentColor : nil)
                    Button { setZoom((zoomFit ? fitMagnification : magnification) / 2) } label: { Image(systemName: "minus.magnifyingglass") }
                    Text(zoomFit ? LS("Fit") : "\(Int((magnification * pixelScale * 100).rounded())) %")
                        .monospacedDigit().frame(minWidth: 52)
                        .help(LS("Zoom: pinch on the trackpad, or hold ⌘ and scroll. Drag to move around."))
                    Button { setZoom((zoomFit ? fitMagnification : magnification) * 2) } label: { Image(systemName: "plus.magnifyingglass") }
                    Button("1:1") { setZoom(1 / pixelScale) }
                }
                .disabled(after == nil)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            Divider()
            ZStack {
                HStack(spacing: 2) {
                    if layout == .split {
                        pane(left, leftLabel, right: false)
                        pane(reference, referenceLabel, right: true)
                    } else if single == .reference {
                        pane(reference, referenceLabel, right: false)
                    } else {
                        pane(left, leftLabel, right: false)
                    }
                }
                GeometryReader { geo in
                    Color.clear
                        .onAppear { areaSize = geo.size }
                        .onChange(of: geo.size) { areaSize = $0 }
                }
                .allowsHitTesting(false)
            }
            .background(Color(nsColor: .underPageBackgroundColor))
            .processingOverlay(busy != nil, detail: busy, progress: progress, cancellableJob: true)
        }
        .holdSpace { showBefore = $0 }
        // Fit and Split whenever the window opens or another reference is chosen
        .onAppear { resetView() }
        .onChange(of: reference.map { ObjectIdentifier($0) }) { _ in resetView() }
    }

    private func resetView() {
        layout = .split
        single = .result
        zoomFit = true
        center = CGPoint(x: 0.5, y: 0.5)
        centerRight = CGPoint(x: 0.5, y: 0.5)
    }

    @ViewBuilder private func pane(_ img: CGImage?, _ label: String, right: Bool) -> some View {
        ZStack(alignment: .top) {
            if let img {
                if zoomFit {
                    Image(decorative: img, scale: 1)
                        .resizable()
                        .interpolation(.medium)
                        .aspectRatio(contentMode: .fit)
                        .padding(8)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .scaleEffect(max(1, pinchScale))
                        .contentShape(Rectangle())
                        // pinching in from Fit switches to the zoomable view at that zoom
                        .gesture(
                            MagnificationGesture()
                                .onChanged { pinchScale = $0 }
                                .onEnded { value in
                                    pinchScale = 1
                                    if value > 1.02 { setZoom(fitMagnification * value) }
                                }
                        )
                        .onTapGesture(count: 2) { setZoom(fitMagnification * 2) }
                        .onZoomScroll { factor in if factor > 1 { setZoom(fitMagnification * factor) } }
                } else if right && !(linked && canLink) {
                    ZoomableImage(image: img, magnification: $magnificationRight, center: $centerRight)
                } else {
                    ZoomableImage(image: img, magnification: $magnification, center: $center)
                }
            } else {
                Text(right ? LS("Choose a reference image") : "")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Text(label)
                    .font(.caption.bold())
                    .lineLimit(1)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Color.black.opacity(0.6), in: Capsule())
                    .foregroundStyle(.white)
                Spacer()
            }
            .padding(6)
            .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }
}


/// The parts of Match Reference's score for one image (lower is closer to the reference).
struct MatchTerms {
    var colour: Float = 0, distribution: Float = 0, noise: Float = 0, clip: Float = 0
    var detail: Float = 0, outside: Float = 0, shadows: Float = 0, edges: Float = 0, faint: Float = 0
    /// What the shadow penalty is made of (log only).
    var shadowDetail = ""
    var total: Float { colour + distribution + noise + clip + detail + outside + shadows + edges + faint }
    var parts: [(String, Float)] {
        [("ΔE", colour), ("tones/chroma", distribution), ("noise", noise), ("clipping", clip),
         ("detail", detail), ("outside", outside), ("shadows", shadows), (LS("colour edges"), edges),
         (LS("faint-gas hue"), faint)]
    }
    var text: String {
        let shown: [(String, Float)] = parts.filter { (x: (String, Float)) -> Bool in x.0 == "ΔE" || x.1 > 0.005 }
        let items: [String] = shown.map { (x: (String, Float)) -> String in x.0 + " " + String(format: "%.2f", x.1) }
        return String(format: "%.2f", total) + " (" + items.joined(separator: ", ") + ")"
            + (shadows > 0.3 && !shadowDetail.isEmpty ? " [shadows: " + shadowDetail + "]" : "")
    }
    /// The parts that got worse against another score, largest first (why a step was rejected).
    func worse(than o: MatchTerms) -> String {
        let mine = parts, theirs = o.parts
        var d: [(String, Float)] = []
        for k in 0..<mine.count where mine[k].1 - theirs[k].1 > 0.05 { d.append((mine[k].0, mine[k].1 - theirs[k].1)) }
        d.sort { (x: (String, Float), y: (String, Float)) -> Bool in x.1 > y.1 }
        if d.isEmpty { return LS("too little gain") }
        let items: [String] = d.map { (x: (String, Float)) -> String in x.0 + " +" + String(format: "%.2f", x.1) }
        return items.joined(separator: ", ")
    }
}

/// Diagnostic lines collected from parallel work.
final class MatchDiag: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return items }
}

/// Where Match Reference spends its time: the stages (marked by its progress messages) and the scoring
/// of candidates (summed over all cores, so it can exceed the wall-clock time).
final class MatchProfile: @unchecked Sendable {
    private let lock = NSLock()
    private var stages: [(String, Double)] = []
    private var current: (String, CFAbsoluteTime)?
    private var scores = 0
    private var scoreTime = 0.0
    private var parts: [(String, Double)] = []

    /// CPU time of one kind of work (summed over cores).
    func add(_ name: String, _ seconds: Double) {
        lock.lock(); defer { lock.unlock() }
        if let i = parts.firstIndex(where: { $0.0 == name }) { parts[i].1 += seconds } else { parts.append((name, seconds)) }
    }
    private let start = CFAbsoluteTimeGetCurrent()

    func phase(_ name: String) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock(); defer { lock.unlock() }
        if let c = current {
            if let i = stages.firstIndex(where: { $0.0 == c.0 }) { stages[i].1 += now - c.1 } else { stages.append((c.0, now - c.1)) }
        }
        current = (name, now)
    }

    func score(_ seconds: Double) {
        lock.lock(); scores += 1; scoreTime += seconds; lock.unlock()
    }

    /// The stages with their times, then the total and the scoring.
    func report() -> [(stage: String, seconds: Double)] {
        phase("")
        lock.lock(); defer { lock.unlock() }
        var out = stages.filter { !$0.0.isEmpty }.map { (stage: $0.0.replacingOccurrences(of: "…", with: ""), seconds: $0.1) }
        out.append((stage: LS("Total (matching)"), seconds: CFAbsoluteTimeGetCurrent() - start))
        for p in parts { out.append((stage: "\(p.0) (CPU time summed over cores)", seconds: p.1)) }
        if scores > 0 {
            out.append((stage: "Scoring: \(scores) candidates, \(String(format: "%.1f", scoreTime / Double(scores) * 1000)) ms each (CPU time summed over cores)",
                        seconds: scoreTime))
        }
        return out
    }
}
