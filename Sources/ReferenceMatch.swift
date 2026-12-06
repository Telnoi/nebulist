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
    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "tif", "tiff", "heic", "webp", "gif", "fits", "fit"]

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
        if ext == "fits" || ext == "fit" || ext == "fts" {
            var img = try FITS.read(url)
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
            throw ImageFileError.unsupported("Could not open \(url.lastPathComponent).")
        }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: side,
                                     kCGImageSourceCreateThumbnailWithTransform: true]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            throw ImageFileError.unsupported("Could not read \(url.lastPathComponent).")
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

    static func measure(_ img0: AstroImage) -> Look {
        let img = Preview.downsample(img0, maxSide: workSide)
        let n = img.planeSize, w = img.width, h = img.height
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
        let sortedL = Lg.sorted()
        func q(_ p: Double) -> Float { Filters.quantile(sortedL, p) }
        let tone = (0...20).map { q(Double($0) / 20) }

        // Colour: the nebula only (above the faint background, below star cores), chroma-weighted.
        let lo = q(0.15), hi = q(0.993)
        var share = [Float](repeating: 0, count: 6)
        var cosS = [Float](repeating: 0, count: 6), sinS = cosS
        var chromaSum = cosS, chromaCount = cosS
        var chromas: [Float] = []
        chromas.reserveCapacity(n / 2)
        for i in 0..<n where Lg[i] >= lo && Lg[i] <= hi {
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
            e.sort()
            return e[n / 2] / range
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

    struct Alignment {
        var scale: Double      // reference pixels per image pixel (at preview size)
        var rotation: Double   // degrees
        var mirrored: Bool
        var overlap: Double    // share of the image the reference covers
        var stars: Int
    }

    static func scale(_ op: ToolOp, _ s: Double) -> ToolOp {
        let k = min(1, max(0, s))
        switch op {
        case .nbn(var n):
            n.oiiiBoost = 1 + (n.oiiiBoost - 1) * k
            n.siiBoost = 1 + (n.siiBoost - 1) * k
            n.lineBlack = n.lineBlack.map { $0 * k }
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
        case .nxt: return op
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
        if p.scnr > 0.01 { x += String(format: ", SCNR %.2f", p.scnr) }
        if p.shadowPoint > 0.005 { x += String(format: ", shadow %.2f", p.shadowPoint) }
        if abs(p.highlightReduction - d.highlightReduction) > 0.01 { x += String(format: ", highlights %.2f", p.highlightReduction) }
        if p.lineBlack.count == 3, p.lineBlack.contains(where: { $0 > 0.005 }) {
            x += String(format: ", line black points SII %.2f / Hα %.2f / OIII %.2f", p.lineBlack[0], p.lineBlack[1], p.lineBlack[2])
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
                s.append(n + String(format: "NarrowbandNormalization, custom mix (SII ×%.1f, OIII ×%.1f): R = %.2f S + %.2f H + %.2f O, G = %.2f S + %.2f H + %.2f O, B = %.2f S + %.2f H + %.2f O",
                                    p.siiBoost, p.oiiiBoost, m[0], m[1], m[2], m[3], m[4], m[5], m[6], m[7], m[8]) + extra
                         + ", lightness \(p.lightness.rawValue)" + Self.nbnExtras(p))
            case .nbn(let p) where p.palette == .ratio:
                s.append(n + String(format: "NarrowbandNormalization: Ratio palette (colours learned from the reference by SII/Hα, OIII/Hα and brightness), OIII ×%.2f, SII ×%.2f, lightness %@",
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
                s.append(n + "Vector Color Grading: " + parts.joined(separator: "; ") + maskTxt)
            case .lct(let l):
                s.append(n + String(format: "Local Contrast & Texture: texture %.2f, structure %.2f", l.texture, l.structure))
            case .scnr(let g):
                s.append(n + g.summary)
            case .nxt: break
            }
        }
        if s.isEmpty { s.append("No changes needed.") }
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

// MARK: - Star alignment

/// The reference resampled onto the image (at working size), with the pixels that can be compared.
struct AlignedReference {
    var ref: AstroImage
    /// 1 = compare (inside the reference and not on a star), 0 = ignore.
    var weight: [Float]
    var alignment: MatchProposal.Alignment
    /// The reference's colour at a working-size position (nil outside it), from the sharpest copy kept.
    var sampler: ((Double, Double) -> (Float, Float, Float)?)? = nil
    /// Reference pixel → working-size image position (star alignment only), and the reference's size.
    var refToWork: ((Double, Double) -> (Double, Double))? = nil
    var referenceSize: (Int, Int)? = nil

    /// An image of the processed framing (any size) turned and scaled into the reference's framing,
    /// for viewing side by side the way the reference is shown. Outside the image: black.
    func intoReferenceFrame(_ img: AstroImage, maxSide: Int = 2048) -> AstroImage? {
        guard let refToWork, let size = referenceSize else { return nil }
        let rw0 = size.0, rh0 = size.1
        let k = min(1, Double(maxSide) / Double(max(rw0, rh0)))
        let W = max(1, Int(Double(rw0) * k)), H = max(1, Int(Double(rh0) * k))
        var out = AstroImage(width: W, height: H, channels: 3)
        let n = W * H
        let sx = Double(img.width) / Double(ref.width), sy = Double(img.height) / Double(ref.height)
        out.pixels.withUnsafeMutableBufferPointer { ob in
            guard let o = ob.baseAddress else { return }
            Par.rows(H) { rows in
                for y in rows {
                    for x in 0..<W {
                        let (wx, wy) = refToWork((Double(x) + 0.5) / k - 0.5, (Double(y) + 0.5) / k - 0.5)
                        let p = Pt(x: (wx + 0.5) * sx - 0.5, y: (wy + 0.5) * sy - 0.5)
                        guard p.x >= 0, p.y >= 0, p.x <= Double(img.width - 1), p.y <= Double(img.height - 1) else { continue }
                        let i = y * W + x
                        for c in 0..<3 { o[c * n + i] = StarAlign.sample(img, c, p) ?? 0 }
                    }
                }
            }
        }
        return out
    }

    /// The aligned reference at another size of the same framing (e.g. the preview), sharp.
    func render(width W: Int, height H: Int) -> AstroImage {
        guard let sampler else { return StarAlign.resize(ref, width: W, height: H) }
        var out = AstroImage(width: W, height: H, channels: 3)
        let n = W * H
        let sx = Double(ref.width) / Double(W), sy = Double(ref.height) / Double(H)
        out.pixels.withUnsafeMutableBufferPointer { ob in
            guard let o = ob.baseAddress else { return }
            Par.rows(H) { rows in
                for y in rows {
                    for x in 0..<W {
                        guard let c = sampler((Double(x) + 0.5) * sx - 0.5, (Double(y) + 0.5) * sy - 0.5) else { continue }
                        let i = y * W + x
                        o[i] = c.0; o[n + i] = c.1; o[2 * n + i] = c.2
                    }
                }
            }
        }
        return out
    }
}

enum StarAlign {
    /// Finds the similarity transform (scale, rotation, shift, optionally mirrored) that maps
    /// the image's stars onto the reference's, from triangles of bright stars.
    static func register(_ a: [DetectedStar], _ b: [DetectedStar], bWidth: Int, bHeight: Int) -> [(Affine, Int)] {
        // The reference may show a much wider (or narrower) field and be processed differently (star
        // reduction), so the brightness order of stars differs: use generous lists on both sides.
        let aTop = Array(a.prefix(70)), aAll = Array(a.prefix(200))
        let aPts = aTop.map { Pt(x: $0.x, y: $0.y) }, aAllPts = aAll.map { Pt(x: $0.x, y: $0.y) }
        let bTop = Array(b.prefix(450))
        let bPts = bTop.map { Pt(x: $0.x, y: $0.y) }
        guard aPts.count >= 8, bPts.count >= 8 else { return [] }
        let aTris = PlateSolver.triangles(aPts, neighbors: 8).filter { $0.size > 25 }
        let bTris = PlateSolver.triangles(bPts, neighbors: 8).sorted { $0.r1 < $1.r1 }
        let r1s = bTris.map(\.r1)
        let tol = 0.01
        func lower(_ v: Double) -> Int {
            var lo = 0, hi = r1s.count
            while lo < hi { let mid = (lo + hi) / 2; if r1s[mid] < v { lo = mid + 1 } else { hi = mid } }
            return lo
        }
        var best: (Affine, Int)?
        // several different solutions are kept: the one with the most stars is not always right
        var cands: [(Affine, Int)] = []
        search: for t in aTris {
            var j = lower(t.r1 - tol)
            while j < bTris.count && bTris[j].r1 <= t.r1 + tol {
                let c = bTris[j]
                j += 1
                if abs(c.r2 - t.r2) > tol { continue }
                let src = [aPts[t.v.0], aPts[t.v.1], aPts[t.v.2]]
                let dst = [bPts[c.v.0], bPts[c.v.1], bPts[c.v.2]]
                for flip in [false, true] {
                    let (aff, rms) = PlateSolver.similarity(src, dst, flip: flip)
                    if rms > max(1.5, 0.02 * c.size) { continue }
                    let sc = abs(aff.det).squareRoot()
                    if sc < 0.03 || sc > 4 { continue }
                    let m = PlateSolver.matches(aff, catalog: aAllPts, image: bTop, tolerance: 4,
                                                width: bWidth, height: bHeight).count
                    if m > (best?.1 ?? 0) { best = (aff, m) }
                    if m >= 8 {
                        let same = cands.firstIndex { abs($0.0.c.0 - aff.c.0) < 8 && abs($0.0.d.0 - aff.d.0) < 8
                            && abs($0.0.det - aff.det) < 0.05 * abs(aff.det) }
                        if let k = same { if m > cands[k].1 { cands[k] = (aff, m) } } else { cands.append((aff, m)) }
                    }
                    if m >= 40 { break search }
                }
            }
        }
        lastBest = best?.1 ?? 0
        var out: [(Affine, Int)] = []
        for (start, _) in cands.sorted(by: { $0.1 > $1.1 }).prefix(8) {
            var aff = start
            var count = 0
            for tolerance in [3.0, 2.0] {
                let pairs = PlateSolver.matches(aff, catalog: aAllPts, image: b, tolerance: tolerance, width: bWidth, height: bHeight)
                let fit = pairs.map { (aAllPts[$0.0], Pt(x: b[$0.1].x, y: b[$0.1].y)) }
                if let f = Affine.fit(fit) { aff = f }
                count = pairs.count
            }
            if count >= 8 { out.append((aff, count)) }
        }
        return out.sorted { $0.1 > $1.1 }
    }

    /// Wide-field search: the reference shows a much larger field, so its brightest few hundred stars are
    /// spread over areas outside the image and too few of them fall inside it. Here many more of the
    /// reference's stars are used (about as dense as the image's own list over the image's area) and the
    /// image's brightest stars are looked for among them, with a grid index to count matches quickly.
    static func registerWide(_ a: [DetectedStar], _ b: [DetectedStar], aWidth: Int, aHeight: Int, bWidth: Int, bHeight: Int,
                             aTopN: Int = 40, bTopN: Int = 900) -> [(Affine, Int)] {
        let aPts = Array(a.prefix(aTopN)).map { Pt(x: $0.x, y: $0.y) }
        let aAllPts = Array(a.prefix(150)).map { Pt(x: $0.x, y: $0.y) }
        let bTop = Array(b.prefix(bTopN))
        let bPts = bTop.map { Pt(x: $0.x, y: $0.y) }
        guard aPts.count >= 8, bPts.count >= 30 else { return [] }
        // grid index of all reference stars
        let cellSize = 6.0
        let gw = Int(Double(bWidth) / cellSize) + 1, gh = Int(Double(bHeight) / cellSize) + 1
        var grid = [[Int]](repeating: [], count: gw * gh)
        for (i, p) in b.enumerated() {
            let gx = min(gw - 1, max(0, Int(p.x / cellSize))), gy = min(gh - 1, max(0, Int(p.y / cellSize)))
            grid[gy * gw + gx].append(i)
        }
        // each reference star counts once: otherwise a solution that shrinks the whole image into a small
        // patch of dense stars "matches" nearly every star
        func count(_ aff: Affine, tol: Double) -> Int {
            var n = 0
            var used = Set<Int>()
            for c in aAllPts {
                let q = aff.apply(c)
                guard q.x >= 0, q.y >= 0, q.x < Double(bWidth), q.y < Double(bHeight) else { continue }
                let gx = Int(q.x / cellSize), gy = Int(q.y / cellSize)
                var hit = false
                for yy in max(0, gy - 1)...min(gh - 1, gy + 1) where !hit {
                    for xx in max(0, gx - 1)...min(gw - 1, gx + 1) where !hit {
                        for j in grid[yy * gw + xx] where !used.contains(j) && hypot(b[j].x - q.x, b[j].y - q.y) < tol {
                            used.insert(j); hit = true; break
                        }
                    }
                }
                if hit { n += 1 }
            }
            return n
        }
        let aTris = PlateSolver.triangles(aPts, neighbors: 8).filter { $0.size > 25 }
        let bTris = PlateSolver.triangles(bPts, neighbors: 8).sorted { $0.r1 < $1.r1 }
        let r1s = bTris.map(\.r1)
        let tol = 0.008
        func lower(_ v: Double) -> Int {
            var lo = 0, hi = r1s.count
            while lo < hi { let mid = (lo + hi) / 2; if r1s[mid] < v { lo = mid + 1 } else { hi = mid } }
            return lo
        }
        var cands: [(Affine, Int)] = []
        var tried = 0
        search: for t in aTris {
            var j = lower(t.r1 - tol)
            while j < bTris.count && bTris[j].r1 <= t.r1 + tol {
                let c = bTris[j]
                j += 1
                if abs(c.r2 - t.r2) > tol { continue }
                let src = [aPts[t.v.0], aPts[t.v.1], aPts[t.v.2]]
                let dst = [bPts[c.v.0], bPts[c.v.1], bPts[c.v.2]]
                for flip in [false, true] {
                    let (aff, rms) = PlateSolver.similarity(src, dst, flip: flip)
                    if rms > max(1.5, 0.02 * c.size) { continue }
                    let sc = abs(aff.det).squareRoot()
                    if sc < 0.03 || sc > 4 { continue }
                    // the image must cover a plausible part of the reference: at least 12 % of its width
                    // (or height), and it must lie inside it
                    if sc * Double(aWidth) < 0.12 * Double(bWidth) && sc * Double(aHeight) < 0.12 * Double(bHeight) { continue }
                    let mid = aff.apply(Pt(x: Double(aWidth) / 2, y: Double(aHeight) / 2))
                    if mid.x < 0 || mid.y < 0 || mid.x > Double(bWidth) || mid.y > Double(bHeight) { continue }
                    tried += 1
                    let m = count(aff, tol: 3)
                    if m >= 8 {
                        let same = cands.firstIndex { abs($0.0.c.0 - aff.c.0) < 8 && abs($0.0.d.0 - aff.d.0) < 8
                            && abs($0.0.det - aff.det) < 0.05 * abs(aff.det) }
                        if let k = same { if m > cands[k].1 { cands[k] = (aff, m) } } else { cands.append((aff, m)) }
                    }
                    if m >= 70 || tried > 60_000 { break search }
                }
            }
        }
        lastBest = max(lastBest, cands.map(\.1).max() ?? 0)
        var out: [(Affine, Int)] = []
        for (start, _) in cands.sorted(by: { $0.1 > $1.1 }).prefix(6) {
            var aff = start
            var cnt = 0
            for tolerance in [3.0, 2.0] {
                // refine on the image's stars against the reference stars near where they land
                let catalog = Array(a.prefix(200)).map { Pt(x: $0.x, y: $0.y) }
                var pairs: [(Pt, Pt)] = []
                var usedR = Set<Int>()
                for c in catalog {
                    let q = aff.apply(c)
                    guard q.x >= 0, q.y >= 0, q.x < Double(bWidth), q.y < Double(bHeight) else { continue }
                    let gx = Int(q.x / cellSize), gy = Int(q.y / cellSize)
                    var bestJ = -1, bestD = tolerance
                    for yy in max(0, gy - 1)...min(gh - 1, gy + 1) {
                        for xx in max(0, gx - 1)...min(gw - 1, gx + 1) {
                            for j in grid[yy * gw + xx] where !usedR.contains(j) {
                                let d = hypot(b[j].x - q.x, b[j].y - q.y)
                                if d < bestD { bestD = d; bestJ = j }
                            }
                        }
                    }
                    if bestJ >= 0 { usedR.insert(bestJ); pairs.append((c, Pt(x: b[bestJ].x, y: b[bestJ].y))) }
                }
                if let f = Affine.fit(pairs) { aff = f }
                cnt = pairs.count
            }
            if cnt >= 8 { out.append((aff, cnt)) }
        }
        return out.sorted { $0.1 > $1.1 }
    }

    /// For the message when aligning fails: stars found on each side and the best partial match.
    static var lastBest = 0
    static var lastCounts = (0, 0)

    /// Stars stand out from their surroundings: remove the nebula (a wide local mean) before looking for
    /// them, otherwise bright nebula knots are taken for stars on processed images.
    static func starSignal(_ img: AstroImage) -> [Float] {
        let L = luminance(img)
        let bg = Filters.convolve(L, width: img.width, height: img.height, kernel: [Float](repeating: 1 / 21, count: 21))
        return zip(L, bg).map { max(0, $0 - $1) }
    }

    static func luminance(_ img: AstroImage) -> [Float] {
        let n = img.planeSize
        var L = [Float](repeating: 0, count: n)
        for c in 0..<min(3, img.channels) { for i in 0..<n { L[i] += img.pixels[c * n + i] } }
        return L
    }

    /// Aligns the reference onto `work` (the image at working size). `stars` is the image with its
    /// stars at `starsSide` resolution (same framing as the processed image).
    static func align(work: AstroImage, stars: AstroImage, reference: AstroImage) -> AlignedReference? {
        let sa = PlateSolver.detect(starSignal(stars), width: stars.width, height: stars.height, maxStars: 250, sigmas: 6)
        let sb = PlateSolver.detect(starSignal(reference), width: reference.width, height: reference.height, maxStars: 600, sigmas: 6)
        lastCounts = (sa.count, sb.count)
        lastCorr = 0
        // Every star solution is checked against the nebula itself: the aligned reference must show the
        // same structure as the image (a chance pattern of stars does not).
        let mine = structure(work)
        var best: (AlignedReference, Float, Int)?
        // Both directions: the image's stars searched in the reference (reference wider than the image)
        // and the reference's stars searched in the image (reference a close-up of part of the image,
        // where few of the image's brightest stars fall inside it).
        let forward = register(sa, sb, bWidth: reference.width, bHeight: reference.height)
        let bestForward = lastBest
        let backward = register(sb, sa, bWidth: stars.width, bHeight: stars.height).map { ($0.0.inverted, $0.1) }
        lastBest = max(lastBest, bestForward)
        for (aff, count) in (forward + backward).sorted(by: { $0.1 > $1.1 }).prefix(10) {
            guard let a = build(work: work, stars: stars, reference: reference, aff: aff, count: count) else { continue }
            let r = correlation(mine, structure(a.ref), a.weight.map { $0 > 0 })
            lastCorr = max(lastCorr, r)
            if best == nil || r > best!.1 { best = (a, r, count) }
        }
        // Many matched stars are proof enough on their own (a chance match of 30+ stars does not happen);
        // the nebula then only has to agree a little (close-ups with a dense star field compare less well).
        func accepted(_ x: (AlignedReference, Float, Int)?) -> Bool {
            guard let x else { return false }
            return x.1 > 0.25 || (x.2 >= 30 && x.1 > 0.08)
        }
        if !accepted(best) {
            // Wide-field reference: search the image's stars among many more of the reference's.
            let sbWide = PlateSolver.detect(starSignal(reference), width: reference.width, height: reference.height,
                                            maxStars: 2500, sigmas: 4)
            lastCounts = (sa.count, sbWide.count)
            for bTopN in [900, 1800] {
                let wide = registerWide(sa, sbWide, aWidth: stars.width, aHeight: stars.height,
                                        bWidth: reference.width, bHeight: reference.height, bTopN: bTopN)
                for (aff, count) in wide.prefix(6) {
                    guard let a = build(work: work, stars: stars, reference: reference, aff: aff, count: count) else { continue }
                    let r = correlation(mine, structure(a.ref), a.weight.map { $0 > 0 })
                    lastCorr = max(lastCorr, r)
                    if best == nil || (count >= 30 && r > 0.08 && !accepted(best)) || r > best!.1 { best = (a, r, count) }
                }
                if accepted(best) { break }
            }
        }
        guard let b = best, accepted(b) else { return nil }
        return b.0
    }

    static var lastCorr: Float = 0

    static func build(work: AstroImage, stars: AstroImage, reference: AstroImage, aff: Affine, count: Int) -> AlignedReference? {
        // work pixel → star-image pixel → reference pixel
        let fx = Double(stars.width) / Double(work.width), fy = Double(stars.height) / Double(work.height)
        let w = work.width, h = work.height, n = w * h
        let rw = reference.width, rh = reference.height, rn = reference.planeSize
        var out = AstroImage(width: w, height: h, channels: 3)
        var weight = [Float](repeating: 0, count: n)
        // A close-up reference has several of its pixels per pixel of the image: average them first
        // (box of that size), otherwise point sampling turns its stars and fine detail into speckle,
        // which the star mask then removes almost everywhere.
        let perPixel = abs(aff.det).squareRoot() * fx
        var src = reference.pixels
        if perPixel > 1.5 {
            let k = Int(perPixel.rounded()) | 1
            let ker = [Float](repeating: 1 / Float(k), count: k)
            for c in 0..<reference.channels {
                let plane = Array(src[(c * rn)..<((c + 1) * rn)])
                src.replaceSubrange((c * rn)..<((c + 1) * rn), with: Filters.convolve(plane, width: rw, height: rh, kernel: ker))
            }
        }
        let srcF = src
        let rc = reference.channels
        out.pixels.withUnsafeMutableBufferPointer { ob in
        weight.withUnsafeMutableBufferPointer { wb in
            guard let o = ob.baseAddress, let wt = wb.baseAddress else { return }
            Par.rows(h) { rows in
                for y in rows {
                    for x in 0..<w {
                        let p = aff.apply(Pt(x: (Double(x) + 0.5) * fx - 0.5, y: (Double(y) + 0.5) * fy - 0.5))
                        guard p.x >= 1, p.y >= 1, p.x < Double(rw - 2), p.y < Double(rh - 2) else { continue }
                        let x0 = Int(p.x), y0 = Int(p.y)
                        let tx = Float(p.x - Double(x0)), ty = Float(p.y - Double(y0))
                        let i = y * w + x
                        for c in 0..<3 {
                            let base = min(c, rc - 1) * rn
                            let v00 = srcF[base + y0 * rw + x0], v10 = srcF[base + y0 * rw + x0 + 1]
                            let v01 = srcF[base + (y0 + 1) * rw + x0], v11 = srcF[base + (y0 + 1) * rw + x0 + 1]
                            o[c * n + i] = (v00 * (1 - tx) + v10 * tx) * (1 - ty) + (v01 * (1 - tx) + v11 * tx) * ty
                        }
                        wt[i] = 1
                    }
                }
            }
        }
        }
        let sc = abs(aff.det).squareRoot() * fx
        let rot = atan2(aff.d.1, aff.c.1) * 180 / .pi
        guard var result = finish(out, weight: weight, scale: sc, rotation: rot, mirrored: aff.det < 0, stars: count) else { return nil }
        let refImg = reference
        result.refToWork = { rx, ry in
            let q = aff.inverse(Pt(x: rx, y: ry))
            return ((q.x + 0.5) / fx - 0.5, (q.y + 0.5) / fy - 0.5)
        }
        result.referenceSize = (reference.width, reference.height)
        result.sampler = { x, y in
            let p = aff.apply(Pt(x: (x + 0.5) * fx - 0.5, y: (y + 0.5) * fy - 0.5))
            guard p.x >= 0, p.y >= 0, p.x <= Double(refImg.width - 1), p.y <= Double(refImg.height - 1),
                  let r = sample(refImg, 0, p), let g = sample(refImg, 1, p), let b = sample(refImg, 2, p) else { return nil }
            return (r, g, b)
        }
        return result
    }

    /// Leaves out the reference's stars (the processed image is starless): pixels clearly brighter
    /// than their surroundings, plus a small margin around them.
    static func finish(_ out: AstroImage, weight w0: [Float], scale: Double, rotation: Double, mirrored: Bool,
                       stars: Int) -> AlignedReference? {
        var weight = w0
        var out = out
        let w = out.width, h = out.height, n = out.planeSize
        let L = luminance(out).map { $0 / 3 }
        let local = Filters.convolve(L, width: w, height: h, kernel: [Float](repeating: 1 / 9, count: 9))
        var star = [Float](repeating: 0, count: n)
        for i in 0..<n where L[i] - local[i] > 0.04 { star[i] = 1 }
        star = Filters.convolve(star, width: w, height: h, kernel: [Float](repeating: 1 / 5, count: 5))
        // The reference's stars are replaced by the nebula around them (wide local average without the
        // star pixels) instead of being cut out: in a dense star field cutting them out left too little
        // to compare. Where a star sits the comparison counts half.
        let keep = (0..<n).map { i -> Float in star[i] > 0.01 || w0[i] <= 0 ? 0 : 1 }
        let k15 = [Float](repeating: 1 / 15, count: 15)
        let kw = Filters.convolve(keep, width: w, height: h, kernel: k15)
        for c in 0..<min(3, out.channels) {
            let plane = Array(out.pixels[(c * n)..<((c + 1) * n)])
            let masked = zip(plane, keep).map { $0 * $1 }
            let bg = Filters.convolve(masked, width: w, height: h, kernel: k15)
            for i in 0..<n where keep[i] == 0 && w0[i] > 0 && kw[i] > 0.05 { out.pixels[c * n + i] = bg[i] / kw[i] }
        }
        var covered = 0
        for i in 0..<n {
            if keep[i] == 0 && weight[i] > 0 { weight[i] = kw[i] > 0.05 ? 0.5 : 0 }
            if weight[i] > 0 { covered += 1 }
        }
        let overlap = Double(covered) / Double(n)
        guard overlap > 0.1 else { return nil }
        return AlignedReference(ref: out, weight: weight,
                                alignment: .init(scale: scale, rotation: rotation, mirrored: mirrored, overlap: overlap, stars: stars))
    }

    // MARK: Structure alignment (no stars needed)

    /// One of the 8 orientations (k = 0…3 quarter turns, `mirror` = left-right flip first).
    static func orient(_ img: AstroImage, quarter k: Int, mirror: Bool) -> AstroImage {
        let w = img.width, h = img.height, n = img.planeSize
        let ow = k % 2 == 0 ? w : h, oh = k % 2 == 0 ? h : w
        var out = AstroImage(width: ow, height: oh, channels: img.channels)
        for c in 0..<img.channels {
            for y in 0..<h {
                for x in 0..<w {
                    let sx = mirror ? w - 1 - x : x
                    let (tx, ty): (Int, Int)
                    switch k {
                    case 1: (tx, ty) = (h - 1 - y, sx)
                    case 2: (tx, ty) = (w - 1 - sx, h - 1 - y)
                    case 3: (tx, ty) = (y, w - 1 - sx)
                    default: (tx, ty) = (sx, y)
                    }
                    out.pixels[c * ow * oh + ty * ow + tx] = img.pixels[c * n + y * w + x]
                }
            }
        }
        return out
    }

    static func resize(_ img: AstroImage, width w: Int, height h: Int) -> AstroImage {
        var out = AstroImage(width: w, height: h, channels: img.channels)
        let sx = Double(img.width) / Double(w), sy = Double(img.height) / Double(h)
        for y in 0..<h {
            for x in 0..<w {
                let p = Pt(x: (Double(x) + 0.5) * sx - 0.5, y: (Double(y) + 0.5) * sy - 0.5)
                for c in 0..<img.channels { out.pixels[c * w * h + y * w + x] = sample(img, c, p) ?? 0 }
            }
        }
        return out
    }

    @inline(__always) static func sample(_ img: AstroImage, _ c: Int, _ p: Pt) -> Float? {
        let w = img.width, h = img.height
        let x = min(max(p.x, 0), Double(w - 1)), y = min(max(p.y, 0), Double(h - 1))
        guard p.x > -1, p.y > -1, p.x < Double(w), p.y < Double(h) else { return nil }
        let x0 = min(Int(x), w - 2), y0 = min(Int(y), h - 2)
        let tx = Float(x - Double(x0)), ty = Float(y - Double(y0))
        let b = min(c, img.channels - 1) * img.planeSize
        let v = img.pixels
        return (v[b + y0 * w + x0] * (1 - tx) + v[b + y0 * w + x0 + 1] * tx) * (1 - ty)
            + (v[b + (y0 + 1) * w + x0] * (1 - tx) + v[b + (y0 + 1) * w + x0 + 1] * tx) * ty
    }

    /// Structure only: luminance minus its local mean, so differently processed versions of the same
    /// data still correlate.
    static func structure(_ img: AstroImage) -> [Float] {
        // medium-scale structure: lightly smoothed (noise and leftover star residue out) minus wide mean
        let L0 = luminance(img)
        let L = Filters.convolve(L0, width: img.width, height: img.height, kernel: [Float](repeating: 1 / 3, count: 3))
        let blur = Filters.convolve(L0, width: img.width, height: img.height, kernel: [Float](repeating: 1 / 15, count: 15))
        return zip(L, blur).map { $0 - $1 }
    }

    static func correlation(_ a: [Float], _ b: [Float], _ valid: [Bool]) -> Float {
        var sa: Double = 0, sb: Double = 0, n: Double = 0
        for i in 0..<a.count where valid[i] { sa += Double(a[i]); sb += Double(b[i]); n += 1 }
        guard n > 100 else { return -1 }
        let ma = sa / n, mb = sb / n
        var ab: Double = 0, aa: Double = 0, bb: Double = 0
        for i in 0..<a.count where valid[i] {
            let x = Double(a[i]) - ma, y = Double(b[i]) - mb
            ab += x * y; aa += x * x; bb += y * y
        }
        return aa > 0 && bb > 0 ? Float(ab / (aa * bb).squareRoot()) : -1
    }

    /// Aligns by the nebula's structure with Apple Vision's image registration, trying all 8 orientations
    /// (the other image may be turned or mirrored); keeps the result whose structure correlates best.
    static func alignByStructure(work: AstroImage, reference ref0: AstroImage) -> AlignedReference? {
        let w = work.width, h = work.height, n = w * h
        let reference = Preview.downsample(ref0, maxSide: 2 * max(w, h))
        let mine = structure(work)
        guard let myCG = Preview.render(work, display: .none) else { return nil }
        var best: (AstroImage, [Bool], Float, Int, Bool, (Pt) -> Pt?)?
        for mirror in [false, true] {
            for k in 0..<4 {
                let variant = resize(orient(reference, quarter: k, mirror: mirror), width: w, height: h)
                guard let vCG = Preview.render(variant, display: .none) else { continue }
                var mappings: [(Pt) -> Pt?] = [{ $0 }]
                let req = VNHomographicImageRegistrationRequest(targetedCGImage: vCG, options: [:])
                let handler = VNImageRequestHandler(cgImage: myCG, options: [:])
                if (try? handler.perform([req])) != nil,
                   let obs = req.results?.first as? VNImageHomographicAlignmentObservation {
                    let H = obs.warpTransform
                    let inv = H.inverse
                    let hh = Double(h)
                    func apply(_ m: simd_float3x3, _ p: Pt, flipY: Bool) -> Pt? {
                        let y = flipY ? hh - 1 - p.y : p.y
                        let v = m * SIMD3<Float>(Float(p.x), Float(y), 1)
                        guard abs(v.z) > 1e-6 else { return nil }
                        let ox = Double(v.x / v.z), oy = Double(v.y / v.z)
                        return Pt(x: ox, y: flipY ? hh - 1 - oy : oy)
                    }
                    for m in [H, inv] {
                        for f in [false, true] { mappings.append { apply(m, $0, flipY: f) } }
                    }
                }
                for map in mappings {
                    var out = AstroImage(width: w, height: h, channels: 3)
                    var valid = [Bool](repeating: false, count: n)
                    for y in 0..<h {
                        for x in 0..<w {
                            guard let p = map(Pt(x: Double(x), y: Double(y))),
                                  p.x >= 0, p.y >= 0, p.x <= Double(w - 1), p.y <= Double(h - 1) else { continue }
                            let i = y * w + x
                            for c in 0..<3 { out.pixels[c * n + i] = sample(variant, c, p) ?? 0 }
                            valid[i] = true
                        }
                    }
                    let cover = valid.filter { $0 }.count
                    guard Double(cover) / Double(n) > 0.3 else { continue }
                    let r = correlation(mine, structure(out), valid)
                    if best == nil || r > best!.2 { best = (out, valid, r, k, mirror, map) }
                }
            }
        }
        guard let b = best, b.2 > 0.35 else { return nil }
        guard var result = finish(b.0, weight: b.1.map { $0 ? 1 : 0 }, scale: 1, rotation: Double(b.3) * 90,
                                  mirrored: b.4, stars: 0) else { return nil }
        // sample from the full-size reference (turned the same way), not the small working copy
        let src = orient(ref0, quarter: b.3, mirror: b.4)
        let map = b.5
        let kx = Double(src.width) / Double(w), ky = Double(src.height) / Double(h)
        result.sampler = { x, y in
            guard let v = map(Pt(x: x, y: y)), v.x >= 0, v.y >= 0, v.x <= Double(w - 1), v.y <= Double(h - 1) else { return nil }
            let p = Pt(x: (v.x + 0.5) * kx - 0.5, y: (v.y + 0.5) * ky - 0.5)
            guard let r = sample(src, 0, p), let g = sample(src, 1, p), let bl = sample(src, 2, p) else { return nil }
            return (r, g, bl)
        }
        return result
    }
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
            let y = t > 6 / 29 ? t * t * t : 3 * (6 / 29) * (6 / 29) * (t - 4 / 29)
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
                               progress: (String) -> Void) -> AlignedReference? {
        let current = Preview.downsample(cur0, maxSide: LookMatch.workSide)
        progress("Aligning the reference…")
        setProgress(0.01)
        if let a = stars.flatMap({ StarAlign.align(work: current, stars: $0, reference: reference) }) { return a }
        progress("Aligning by the nebula's structure…")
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
        return matchAligned(current, lines: linesOK ? lines : nil, aligned: aligned, fullReference: reference, tools: tools,
                            baseNBN: baseNBN, progress: progress)
    }

    /// Pixel-by-pixel: every step is fitted to the differences at the same places, in passes.
    static func matchAligned(_ current: AstroImage, lines: NBNLines?, aligned: AlignedReference, fullReference: AstroImage,
                             tools: MatchTools, baseNBN base0: NBNParams, progress progress0: @escaping (String) -> Void) -> MatchProposal {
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
        func shadowPenalty(lab: LabImage, _ wd: Int, _ ht: Int) -> Float {
            guard refSpread > 0.5 else { return 0 }
            let L = lab.L
            var crush: Double = 0, n = 0.0
            for i in 0..<L.count where darkMask[i] { crush += Double(max(0, refLab.L[i] - L[i] - 4)); n += 1 }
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
            return 0.6 * c + 0.5 * l + 20 * flat + 10 * e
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
            t.shadows = shadowPenalty(lab: smLab, img.width, img.height)
            t.edges = colourEdgePenalty(lab: smLab, img.width, img.height)
            prof.score(CFAbsoluteTimeGetCurrent() - t0)
            return t
        }
        func err(_ img: AstroImage, _ sb: Float) -> Float { terms(img, sb).total }
        func err(_ img: AstroImage) -> Float { err(img, speckleBase) }
        // Saturation adds up over several Vector Color Grading steps; past about +80 % in total per colour
        // the gas posterises, so steps that would go beyond are not taken.
        func satTotals(_ ops: [ToolOp]) -> [Double] {
            var f = [Double](repeating: 1, count: 6)
            for case .vectra(let v) in ops { for k in 0..<6 { f[k] *= 1 + v.saturation[k] / 100 } }
            return f
        }
        func satOK(_ ops: [ToolOp], _ v: VectraParams) -> Bool {
            let f = satTotals(ops)
            for k in 0..<6 { let t = f[k] * (1 + v.saturation[k] / 100); if t > satCap || t < 0.15 { return false } }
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
        p.diagnostics.append("Tones before: " + thirdsText(current))
        p.deltaEBefore = err(current)
        p.diagnostics.append("Before: " + terms(current, speckleBase).text)
        p.diagnostics.append(String(format: "Reference: vivid chroma %.1f (image %.1f) → saturation cap ×%.2f; grain %.3f (image %.3f)",
                                    refChroma90, chroma90(LabImage(PixelMatch.smooth(current))), satCap, refSpeckle, speckleBase))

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
                case .vectra(let v): return v.rangeEnabled ? "Vector Color Grading (masked)" : "Vector Color Grading"
                case .scnr(let g): return String(format: "Green Cast Removal %.2f", g.amount)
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
                            diag?.add("\(label)  \(name(op)): ✗ rejected: saturation beyond ×" + String(format: "%.2f", satCap))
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
                        note(op, t, kept: false, why: ops.count >= 7 ? "step limit" : nil)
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
                        note(b.0, b.2, kept: false, why: ops.count >= 7 ? "step limit" : nil)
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
            setProgress(0.08)
            progress("Trying palettes…")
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
            progress("Fitting a custom mix…")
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
            progress("Refining \(shortlist.count) candidates…")
            let perCandidate = 0.35 / Double(max(1, shortlist.count))
            let boxes = shortlist.map { _ in MatchDiag() }
            let refined = Par.map(shortlist.count) { k -> (ops: [ToolOp], img: AstroImage, err: Float) in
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
                let r = refine(start, passes: tools.passes, diag: boxes[k],
                               label: "")
                boxes[k].add("  → \(q.palette) S×" + String(format: "%.1f", q.siiBoost) + " O×" + String(format: "%.1f", q.oiiiBoost)
                             + ", lightness \(q.lightness): " + String(format: "%.2f", r.err))
                addProgress(perCandidate, cap: 0.7)
                return ([.nbn(q)] + r.ops, r.img, r.err)
            }
            for (k, r) in refined.enumerated() where r.err < best.err { best = r; bestDiag = boxes[k] }
            let ranked = refined.indices.sorted { refined[$0].err < refined[$1].err }
            p.diagnostics.append("Palette candidates (score after refining, lower is closer):")
            for k in ranked {
                if case .nbn(let q)? = refined[k].ops.first {
                    p.diagnostics.append("  \(k == ranked.first ? "★" : "·") \(q.palette), S×" + String(format: "%.1f", q.siiBoost)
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
            satCap = capFor(nbnStart)
        }
        var e = err(img)

        // Polish: a final Vector Color Grading step whose 12 settings (hue and saturation per colour) are
        // tuned one at a time, keeping every change that brings the image closer (coordinate descent).
        // Overall colour balance: a gain per channel for the whole image (no mask, so it cannot create
        // borders), e.g. green back where SCNR took too much of it.
        if tools.curves && tools.colourCurves && img.channels >= 3 {
            setProgress(0.71)
            progress("Balancing the colours…")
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
            progress("Polishing the colours…")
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
                progress("Polishing \(label)…")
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
            progress("Second round…")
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
            if !found.isEmpty { setProgress(0.94); progress("Bringing in under-represented colours…") }
            for sf in found {
                let mw = PixelMatch.masked(w, sf.region)
                guard mw.contains(where: { $0 > 0 }) else { continue }
                let sources = Set(sf.sources)
                // saturation: up to +500 % in this step, ×6 in total for the colours concerned
                func wideOK(_ ops: [ToolOp], _ u: VectraParams) -> Bool {
                    let f = satTotals(ops)
                    for k in 0..<6 {
                        let t = f[k] * (1 + u.saturation[k] / 100)
                        if t < 0.15 || t > (sources.contains(k) ? 6.0 : satCap) { return false }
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
            progress("Matching detail…")
            let refLook = LookMatch.measure(ref)
            var bestL: (LCTParams, Float)?
            let base = LookMatch.detailDistance(LookMatch.measure(img), refLook)
            var trials: [LCTParams] = []
            for t in [0.15, 0.3, 0.5, 0.7, 0.9] {
                for st in [0.0, 0.15, 0.3, 0.5, 0.7, 0.9] { var l = LCTParams(); l.texture = t; l.structure = st; trials.append(l) }
            }
            let imgL = img
            let dists = Par.map(trials.count) { LookMatch.detailDistance(LookMatch.measure(LocalContrastOp.apply(imgL, trials[$0])), refLook) }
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
            // The score works on reduced, slightly blurred images and sees a gentle large-scale boost as
            // neutral even where the dark nebulae clearly separate from the gas by eye: the strongest
            // setting that costs at most 1.5 % is taken.
            var bestLS: (Int, Float)?
            for k in 0..<larges.count {
                let d = err(lsOut[k])
                let ok = d <= e * 1.015
                p.diagnostics.append(String(format: "Large-scale contrast %.2f: ", larges[k]) + terms(lsOut[k], speckleBase).text
                                     + (ok ? " — within 1.5 %" : ""))
                if ok { bestLS = (k, d) }
            }
            if let b = bestLS {
                var l = LCTParams(); l.largeScale = larges[b.0]
                p.ops.append(.lct(l)); img = lsOut[b.0]; e = b.1
            }
        }
        // Neutral dark lanes: the reference keeps its dark nebulae nearly colourless; brown or teal haze in
        // them makes them look lifted. Done last, on the shadows only (luminance range mask), so palette
        // and gas colours stay as found; kept when the lanes get closer and the whole at most 1 % worse.
        if tools.vectra && tools.masks && img.channels >= 3 {
            func laneChroma(_ x: AstroImage) -> Float {
                let lab = LabImage(PixelMatch.smooth(x))
                var s: Double = 0, n = 0.0
                for i in 0..<lab.L.count where darkMask[i] {
                    s += Double((lab.a[i] * lab.a[i] + lab.b[i] * lab.b[i]).squareRoot()); n += 1
                }
                return n > 0 ? Float(s / n) : 0
            }
            var refLane: Double = 0, nl = 0.0
            for i in 0..<refLab.L.count where darkMask[i] {
                refLane += Double((refLab.a[i] * refLab.a[i] + refLab.b[i] * refLab.b[i]).squareRoot()); nl += 1
            }
            let target = nl > 0 ? Float(refLane / nl) : 0
            let c0 = laneChroma(img)
            if c0 > target + 0.7 {
                let n = img.planeSize, ch = min(3, img.channels), px = img.pixels
                var Ls = (0..<n).map { i -> Float in var v: Float = 0; for c in 0..<ch { v += px[c * n + i] }; return v / Float(ch) }
                Ls.sort()
                let hi = Double(Ls[Int(0.3 * Float(n - 1))])
                let amounts: [Double] = [-25, -45, -65]
                let imgN = img
                let outs = Par.map(amounts.count) { k -> AstroImage in
                    var v = VectraParams()
                    v.saturation = [Double](repeating: amounts[k], count: 6)
                    v.rangeEnabled = true; v.rangeMin = 0; v.rangeMax = hi; v.feather = 0.25; v.shadowAuthority = 0
                    return VectraOp.apply(imgN, v)
                }
                var pick: (Int, Float, Float)?
                for k in 0..<amounts.count {
                    let d = err(outs[k]), lc = laneChroma(outs[k])
                    let ok = d <= e * 1.01 && lc < c0 - 0.1
                    p.diagnostics.append(String(format: "Neutral dark lanes %.0f %%: lane chroma %.1f → %.1f (reference %.1f); score %.2f → %.2f",
                                                amounts[k], c0, lc, target, e, d) + (ok ? "" : " — ✗"))
                    if ok, abs(lc - target) < abs((pick?.2 ?? c0) - target) { pick = (k, d, lc) }
                }
                if let pk = pick {
                    var v = VectraParams()
                    v.saturation = [Double](repeating: amounts[pk.0], count: 6)
                    v.rangeEnabled = true; v.rangeMin = 0; v.rangeMax = hi; v.feather = 0.25; v.shadowAuthority = 0
                    p.ops.append(.vectra(v)); img = outs[pk.0]; e = pk.1
                }
            }
        }
        p.deltaEAfter = e
        p.diagnostics.append("Final: " + terms(img, speckleBase).text)
        p.diagnostics.append("Tones after: " + thirdsText(img))
        p.scoreBefore = p.deltaEBefore
        p.scoreAfter = e

        let refLook = LookMatch.measure(ref), finalLook = LookMatch.measure(img)
        for k in 0..<6 where refLook.hueShare[k] > 0.12 && finalLook.hueShare[k] < refLook.hueShare[k] * 0.35 {
            p.unreachable.append(VectraParams.names[k])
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
            progress("Trying palettes…")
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
            progress("Correction pass \(pass + 1)…")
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
                img = NBNOp.apply(lines, original: current, n)
            case .curves(let c): img = CurvesOp.apply(img, c)
            case .vectra(let v): img = VectraOp.apply(img, v)
            case .lct(let l): img = LocalContrastOp.apply(img, l)
            case .scnr(let g): img = SCNROp.apply(img, g)
            case .nxt: continue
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
        panel.message = "Choose an image whose look the processing should match"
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
        busy = "Loading reference…"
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
            message = "Could not load the reference: \(error.localizedDescription)"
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
            out.append(String(format: "It covers only %.0f %% of your image, so the rest of your image is not compared with anything (a close-up of part of your field).", al.overlap * 100))
        }
        if let size = a.referenceSize, al.stars > 0 {
            let areaInRef = al.overlap * al.scale * al.scale * Double(workWidth * workHeight)
            let share = areaInRef / Double(max(1, size.0 * size.1))
            let across = al.scale * Double(workWidth)
            if share < 0.25 {
                out.append(String(format: "Your image is only %.0f %% of the reference's area (a much wider field): the colours of the reference as a whole come mostly from parts outside your image.", share * 100))
            }
            if across < 1100 {
                out.append(String(format: "Only about %.0f of the reference's pixels lie across your image, so its detail and colours there are coarse.", across))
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
        busy = "Analysing…"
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
        let starsURL = candidates.first { FileManager.default.fileExists(atPath: $0.path) }
        let size = proc.imageSize
        let alignedOrStop: AlignedReference?
        let tAlign = CFAbsoluteTimeGetCurrent()
        defer { if alignSeconds == nil { alignSeconds = CFAbsoluteTimeGetCurrent() - tAlign } }
        do { alignedOrStop = try await Jobs.run("Aligning the reference") { () -> AlignedReference? in
            // only an image with exactly the same framing (same crop) can stand in for the processed one
            let stars = starsURL.flatMap { try? FITS.read($0) }
                .flatMap { s -> AstroImage? in
                    (size.map { Int($0.width) == s.width && Int($0.height) == s.height } ?? false) ? s : nil
                }
                .map { Preview.downsample($0, maxSide: kDialogSide) }
            return Matcher.alignReference(current: current, stars: stars, reference: reference, progress: report)
        } } catch { stoppedByEsc(); return }
        alignSeconds = CFAbsoluteTimeGetCurrent() - tAlign
        let name = source?.title ?? referenceURL.map(Self.displayName) ?? "This image"
        guard let aligned = alignedOrStop else {
            // Alignment failed: stop here and ask for another reference.
            clearResult()
            let (na, nb) = StarAlign.lastCounts
            alignFailure = "“\(name)” could not be aligned with your image, so it was not used for a match. "
                + (starsURL == nil ? "No image with stars from the workflow was found (run Star removal first)."
                   : String(format: "Stars found: %d in your image, %d in the reference; best match %d stars (30 needed); nebula agreement %.2f (0.25 needed).",
                            na, nb, StarAlign.lastBest, StarAlign.lastCorr))
                + "\n\nPlease choose a different reference image of the same field — ideally one that shows about the same area as your image, at a similar or higher resolution."
            message = alignFailure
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
                + "\n\nThe match will look less like this reference than you expect. Please choose a reference whose framing is closer to your image (about the same area, at a similar or higher resolution), or continue anyway."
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
        busy = "Analysing…"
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
        message = "Analysis stopped with Esc. Press Analyse to start again."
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
        guard let p = try? await Jobs.run("Matching the reference", {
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
        busy = "Applying…"
        defer { busy = nil }
        // the proposal was computed from the step-9 image: earlier processing steps make way for it
        await proc.settle()
        let n = proc.steps.count
        let replaced = proc.steps.map(\.op)
        if n > 0 {
            guard await proc.removeTop(proc.topStepIDs(n)) else {
                message = "The earlier processing steps could not be removed (a tool is still busy). Try again in a moment."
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
        busy = "Undoing the match…"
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
            message = "Other actions were applied after the match; undo those in their tools first."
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
                Text("Match Reference").font(.title3.bold())
                Text("Find tool settings that give your image the look of a reference image").foregroundStyle(.secondary)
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
                               showBefore: $showCurrent)
                Divider()
                ScrollView {
                    controls.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 360)
            }
            Divider()
            HStack {
                if let b = model.busy {
                    if let f = model.progress {
                        ProgressView(value: f).progressViewStyle(.linear).frame(width: 260)
                        Text("\(Int((f * 100).rounded())) %").monospacedDigit().foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .trailing)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Text(b).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button("Undo match") { Task { await model.undoMatch(proc) } }
                    .disabled(proc.matchRecord == nil || model.busy != nil)
                Button("Close") { NSApp.keyWindow?.performClose(nil) }
                Button("Apply") {
                    if model.existingSteps > 0 { confirmReplace = true } else { Task { await model.apply(proc) } }
                }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.proposalImage == nil || model.busy != nil)
            }
            .padding(12)
        }
        .frame(minWidth: 1100, minHeight: 640)
        .alert("The reference could not be aligned", isPresented: Binding(
            get: { model.alignFailure != nil }, set: { if !$0 { model.alignFailure = nil } })) {
            Button("Choose image…") { model.alignFailure = nil; model.chooseReference() }
            Button("Browse AstroBin…") { model.alignFailure = nil; openWindow(id: "astrobin") }
            Button("OK", role: .cancel) { model.alignFailure = nil }
        } message: {
            Text(model.alignFailure ?? "")
        }
        .alert("This reference is not ideal for your image", isPresented: Binding(
            get: { model.fitWarning != nil && model.busy == nil }, set: { if !$0 { model.fitWarning = nil } })) {
            Button("Continue anyway") { Task { await model.continueAnyway(proc) } }
            Button("Choose image…") { model.fitWarning = nil; model.chooseReference() }
            Button("Browse AstroBin…") { model.fitWarning = nil; openWindow(id: "astrobin") }
            Button("Cancel", role: .cancel) { model.fitWarning = nil }
        } message: {
            Text(model.fitWarning ?? "")
        }
        .alert("Replace the current processing?", isPresented: $confirmReplace) {
            Button("Replace", role: .destructive) { Task { await model.apply(proc) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The match was computed from the step-9 image. Applying it removes the \(model.existingSteps) processing step\(model.existingSteps == 1 ? "" : "s") already applied and adds the match's steps instead.")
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
                Text(label == "Reference" ? "Choose a reference image" : "")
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

    @ViewBuilder private var controls: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionTitle("Reference")
            HStack {
                Button("Choose image…") { model.chooseReference() }
                Button("Browse AstroBin…") { openWindow(id: "astrobin") }
            }
            let libDir = ReferenceLibrary.folder(pipe: pipe, proc: proc)
            let dso = ReferenceLibrary.target(pipe: pipe, proc: proc)
            let _ = libraryRevision
            let _ = { model.libraryFolder = libDir }()
            let recent = MatchModel.recentReferences(in: libDir)
            if recent.isEmpty {
                Text(dso.map { "No references kept for \($0) yet." } ?? "No references kept for this stack yet.")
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
                        Text(dso.map { "References for \($0) (\(recent.count))" } ?? "Recent references (\(recent.count))")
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
                    Label("Clear reference set", systemImage: "trash")
                }
                .controlSize(.small)
                .disabled(model.busy != nil)
                .help("Moves the reference images kept for \(dso ?? "this stack") to the Trash")
                .alert("Clear the reference set\(dso.map { " for \($0)" } ?? "")?", isPresented: $confirmClear) {
                    Button("Move to Trash", role: .destructive) {
                        ReferenceLibrary.clear(libDir)
                        libraryRevision += 1
                        // the reference shown (and its analysis) went with the set
                        model.forgetReference()
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("The \(ReferenceLibrary.files(in: libDir).count) reference image(s) kept\(dso.map { " for \($0)" } ?? "") are moved to the Trash (you can restore them from there). The reference shown now and its analysis are closed too; a match you already applied stays (Undo match still works). References of other objects are not touched.")
                }
            }
            if let src = model.source {
                VStack(alignment: .leading, spacing: 2) {
                    Text(src.title).font(.callout).lineLimit(2)
                    Link("Open on AstroBin", destination: src.page).font(.caption)
                }
            } else if let u = model.referenceURL {
                Text(u.lastPathComponent).lineLimit(1).truncationMode(.middle)
            }
            Text("A finished image you like (JPEG, PNG, TIFF, HEIC or FITS). Only its overall look is used: tone, colours and detail, not the object or framing.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            SectionTitle("Tools the match may use")
            IToggle("NarrowbandNormalization (palette and line balance)", isOn: $model.tools.nbn)
                .disabled(proc.colourImage)
                .help(proc.colourImage ? "Not used for broadband colour: its channels are red, green and blue light, not S, H and O lines." : "")
                .help("Chooses the palette and the OIII / SII boosts. It rebuilds the colours from the S, H and O images, so it can also undo an earlier colour treatment.")
            IToggle("Curves (tone)", isOn: $model.tools.curves)
            IToggle("Vector Color Grading (hue and saturation)", isOn: $model.tools.vectra)
            IToggle("Local Contrast & Texture (detail)", isOn: $model.tools.lct)
            IToggle("Green cast removal", isOn: $model.tools.scnr)
                .help("Takes a green tint out (SCNR), as much as brings the image closer to the reference")
            IToggle("Colour balance per tone (red, green, blue curves)", isOn: $model.tools.colourCurves)
                .disabled(!model.tools.curves)
            IToggle("Masked corrections (shadows / midtones / highlights)", isOn: $model.tools.masks)
                .disabled(!model.tools.curves && !model.tools.vectra)
                .help("Lets Curves and Vector Color Grading work on one brightness range at a time, with a feathered luminance mask as in the tools, where that brings the image closer")
            Stepper("Correction passes: \(model.tools.passes)", value: $model.tools.passes, in: 1...5)
                .info(key: "Correction passes")
                .help("Each pass measures what is still different and adds another correction step if it helps")

            Button {
                Task { await model.analyse(proc, pipe: pipe) }
            } label: {
                Label("Analyse", systemImage: "sparkle.magnifyingglass").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.referenceImage == nil || model.busy != nil || !proc.hasImage)

            if let p = model.proposal {
                SectionTitle("Proposal")
                HStack {
                    Text("Strength")
                    Slider(value: $model.strength, in: 0...1)
                    Text("\(Int((model.strength * 100).rounded())) %").monospacedDigit().frame(width: 44, alignment: .trailing)
                }
                ForEach(p.scaled(model.strength).summary, id: \.self) { line in
                    Text(line).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if let a = p.alignment {
                    Text(a.stars > 0
                         ? String(format: "Aligned on %d stars: reference scale ×%.2f, rotated %.0f°%@, covering %.0f %% of your image. Compared pixel by pixel.",
                                  a.stars, a.scale, a.rotation, a.mirrored ? ", mirrored" : "", a.overlap * 100)
                         : String(format: "Aligned by the nebula's structure%@, covering %.0f %% of your image. Compared pixel by pixel.",
                                  a.mirrored ? " (mirrored)" : "", a.overlap * 100))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Text(String(format: "Average colour difference ΔE %.1f → %.1f", p.deltaEBefore, p.deltaEAfter))
                        .font(.caption).foregroundStyle(.secondary)
                    IPicker("Framing", selection: $model.referenceFraming) {
                        Text("Yours").tag(false)
                        Text("Reference's").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .disabled(!model.canShowReferenceFraming)
                    .help(model.canShowReferenceFraming
                          ? "View only: turn and scale your image to the reference's framing. Apply is not affected."
                          : "Available when the reference was aligned on stars")
                    IToggle("Crop the reference to your framing", isOn: $model.showAligned).font(.caption)
                        .disabled(model.referenceFraming)
                } else {
                    let gain = p.scoreBefore > 0 ? max(0, 1 - p.scoreAfter / p.scoreBefore) : 0
                    Text("Difference to the reference reduced by \(Int((gain * 100).rounded())) %.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !p.boosted.isEmpty {
                    Text("Under-represented colours (Vector Color Grading):\n" + p.boosted.map { "• " + $0 }.joined(separator: "\n"))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if !p.unreachable.isEmpty {
                    Text("Your data has little \(p.unreachable.joined(separator: " and ").lowercased()) where the reference shows it, so those colours cannot be matched fully.")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                Text("Hold the space bar to see the step-9 image (what the match starts from) instead of the proposal.")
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
                    ForEach(Layout.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 130)
                if layout == .single {
                    Picker("", selection: $single) {
                        ForEach(Single.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 190)
                } else {
                    IToggle("Linked", isOn: $linked)
                        .disabled(!canLink)
                        .help(canLink ? "Zoom and scroll both sides together"
                                      : "Available once the reference is aligned to your image")
                }
                Spacer()
                HStack(spacing: 4) {
                    Button("Fit") { zoomFit = true }
                        .buttonStyle(.bordered)
                        .tint(zoomFit ? .accentColor : nil)
                    Button { setZoom((zoomFit ? fitMagnification : magnification) / 2) } label: { Image(systemName: "minus.magnifyingglass") }
                    Text(zoomFit ? "Fit" : "\(Int((magnification * pixelScale * 100).rounded())) %")
                        .monospacedDigit().frame(minWidth: 52)
                        .help("Zoom: pinch on the trackpad, or hold ⌘ and scroll. Drag to move around.")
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
                Text(right ? "Choose a reference image" : "")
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
    var detail: Float = 0, outside: Float = 0, shadows: Float = 0, edges: Float = 0
    var total: Float { colour + distribution + noise + clip + detail + outside + shadows + edges }
    var parts: [(String, Float)] {
        [("ΔE", colour), ("tones/chroma", distribution), ("noise", noise), ("clipping", clip),
         ("detail", detail), ("outside", outside), ("shadows", shadows), ("colour edges", edges)]
    }
    var text: String {
        let shown: [(String, Float)] = parts.filter { (x: (String, Float)) -> Bool in x.0 == "ΔE" || x.1 > 0.005 }
        let items: [String] = shown.map { (x: (String, Float)) -> String in x.0 + " " + String(format: "%.2f", x.1) }
        return String(format: "%.2f", total) + " (" + items.joined(separator: ", ") + ")"
    }
    /// The parts that got worse against another score, largest first (why a step was rejected).
    func worse(than o: MatchTerms) -> String {
        let mine = parts, theirs = o.parts
        var d: [(String, Float)] = []
        for k in 0..<mine.count where mine[k].1 - theirs[k].1 > 0.05 { d.append((mine[k].0, mine[k].1 - theirs[k].1)) }
        d.sort { (x: (String, Float), y: (String, Float)) -> Bool in x.1 > y.1 }
        if d.isEmpty { return "too little gain" }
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
        out.append((stage: "Total (matching)", seconds: CFAbsoluteTimeGetCurrent() - start))
        for p in parts { out.append((stage: "\(p.0) (CPU time summed over cores)", seconds: p.1)) }
        if scores > 0 {
            out.append((stage: "Scoring: \(scores) candidates, \(String(format: "%.1f", scoreTime / Double(scores) * 1000)) ms each (CPU time summed over cores)",
                        seconds: scoreTime))
        }
        return out
    }
}
