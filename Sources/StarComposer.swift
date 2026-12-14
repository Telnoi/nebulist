// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.
//
// Parts of this file are derived from the VeraLux scripts for Siril by Riccardo Paterniti:
// StarComposer (star stretch, colour grip, shadow convergence, reduction, healing).
// VeraLux: Copyright (C) 2025 Riccardo Paterniti, GPL-3.0-or-later,
// <https://gitlab.com/free-astro/siril-scripts> (folder VeraLux). See THIRD_PARTY_NOTICES.md.
// Star colours after Planck Star Color Mapping (PSCM) by DrRaupach, <https://drraupach.github.io/PSCM/>,
// implemented from the method's description.

import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Settings

/// Linear star images of the three lines (S, H, O), not yet color calibrated.
struct StarLines {
    var image: AstroImage   // R = S, G = H, B = O (linear)
    var autoLogD: Double
    /// Fallback balance: the average bright star becomes white.
    var fieldBalance: (s: Float, o: Float)
}

// MARK: - Linear stars from the workflow

enum StarExtraction {
    struct LineInput: Equatable, Sendable {
        let item: String
        let linear: URL
        let stretched: URL
        let starless: URL
    }

    /// Measures the actual removal against Step 8's saved output. Inverting just the starless
    /// image against the original linear image turns any stretch mismatch into false stars.
    static func linearStars(denoised: AstroImage, stretched: AstroImage, starless: AstroImage,
                            params: Stretch.Params) -> (stars: AstroImage, curves: [Stretch.Curve]) {
        let curves = Stretch.curves(for: denoised, stats: Stats.channels(denoised), params: params)
        let contrast = BackgroundContrast.k(params.bgContrast)
        var out = AstroImage(width: denoised.width, height: denoised.height, channels: denoised.channels)
        let n = denoised.planeSize
        denoised.pixels.withUnsafeBufferPointer { linear in
            stretched.pixels.withUnsafeBufferPointer { full in
                starless.pixels.withUnsafeBufferPointer { removed in
                    out.pixels.withUnsafeMutableBufferPointer { stars in
                        for c in 0..<denoised.channels {
                            let curve = curves[c]
                            let sky = Double(max(0.01, min(0.6, curve.background)))
                            Par.ranges(n) { range in
                                for i in range {
                                    let k = c * n + i
                                    let delta = full[k] - removed[k]
                                    // Star removal can round to a 16-bit TIFF sample on import.
                                    guard delta > 0.5 / 65535 else { continue }
                                    let level = curve.apply(linear[k])
                                    let modeled = BackgroundContrast.forward(Double(level), sky: sky, k: contrast)
                                    let before = BackgroundContrast.inverse(modeled - Double(delta), sky: sky, k: contrast)
                                    stars[k] = max(0, curve.inverse(level) - curve.inverse(Float(before)))
                                }
                            }
                        }
                    }
                }
            }
        }
        return (out, curves)
    }

    static let skyCalibratedBeforeStretchHistory = "Nebulist HyperMetric input uses the workflow's sky balance"

    /// Older stretch files could subtract an offset per channel. Reconstruct their exact input here
    /// so the current stretch tool and new outputs can work directly with the calibrated image.
    private static func legacySkyInput(_ image: AstroImage) -> (AstroImage, [Float]) {
        let n = image.planeSize, stride = max(1, n / 500_000)
        let medians = (0..<3).map { channel in
            let sample = Swift.stride(from: 0, to: n, by: stride)
                .map { HyperMetric.clamp01(image.pixels[channel * n + $0]) }.sorted()
            return Filters.quantile(sample, 0.5)
        }
        let lowest = medians.min() ?? 0
        let offsets = medians.map { $0 - lowest }
        var result = image
        result.pixels.withUnsafeMutableBufferPointer { pixels in
            guard let p = pixels.baseAddress else { return }
            for c in 0..<3 {
                Par.ranges(n) { block in
                    for i in block { p[c * n + i] = max(0, HyperMetric.clamp01(p[c * n + i]) - offsets[c]) }
                }
            }
        }
        return (result, offsets)
    }

    /// Broadband colour (HyperMetric stretch): the linear stars of the one colour image, its stretch
    /// undone with the same plan the Stretch step worked out.
    static func prepareRGB(_ pair: (URL, URL), stretch: Stretch.Params, legacyRGB: Bool, legacySolver: Bool, legacySkyBalance: Bool) throws -> StarLines {
        let lin = try FITS.read(pair.0), sl = try FITS.read(pair.1)
        guard lin.width == sl.width, lin.height == sl.height, lin.channels == sl.channels else {
            throw ImageFileError.unsupported(LS("The linear and starless images do not match."))
        }
        let (input, offsets) = legacySkyBalance && lin.channels >= 3
            ? legacySkyInput(lin) : (lin, [Float](repeating: 0, count: lin.channels))
        let plan = HyperMetric.plan(input, params: stretch, legacyRGB: legacyRGB, legacySolver: legacySolver)
        let starlessLinear = HyperMetric.invert(sl, plan: plan)
        var stars = AstroImage(width: lin.width, height: lin.height, channels: lin.channels)
        stars.header = lin.header
        let n = lin.pixels.count
        lin.pixels.withUnsafeBufferPointer { a in
        starlessLinear.pixels.withUnsafeBufferPointer { b in
        stars.pixels.withUnsafeMutableBufferPointer { o in
            guard let ap = a.baseAddress, let bp = b.baseAddress, let op = o.baseAddress else { return }
            Par.ranges(n) { range in
                for i in range {
                    let channel = i / lin.planeSize
                    let offset = channel < offsets.count ? offsets[channel] : 0
                    op[i] = max(0, ap[i] - bp[i] - offset)
                }
            }
        }
        }
        }
        let img = stars.channels >= 3 ? stars
            : AstroImage.fromPlanes([stars.pixels, stars.pixels, stars.pixels], width: stars.width, height: stars.height, header: stars.header)
        let m = Double(max(1e-6, min(0.4999, plan.equivalentM)))
        let k = (1 - m) / m
        let autoLogD = min(25, max(0, 1 + 2 * log(k) / log(3)))
        return StarLines(image: img, autoLogD: autoLogD, fieldBalance: (1, 1))
    }

    /// Reconstructs linear stars from the saved inputs to and outputs of star removal.
    /// A missing line stands in for another (HOO: S = H; mono: one line for all).
    static func prepare(s sLine: LineInput, h hLine: LineInput, o oLine: LineInput,
                        stretch: [String: Stretch.Params]) throws -> StarLines {
        func stars(_ input: LineInput) throws -> (plane: [Float], curve: Stretch.Curve, width: Int, height: Int, header: [String]) {
            let lin = try FITS.read(input.linear)
            let full = try FITS.read(input.stretched)
            let sl = try FITS.read(input.starless)
            guard [full, sl].allSatisfy({ $0.width == lin.width && $0.height == lin.height
                && $0.channels >= lin.channels }), let params = stretch[input.item] else {
                throw ImageFileError.unsupported(LS("The linear and starless images do not match in size."))
            }
            let r = linearStars(denoised: lin, stretched: full, starless: sl, params: params)
            return (r.stars.plane(0), r.curves[0], lin.width, lin.height, lin.header)
        }
        let hs = try stars(hLine)
        let S = sLine == hLine ? hs.plane : try stars(sLine).plane
        let H = hs.plane
        let O = oLine == hLine ? hs.plane : (oLine == sLine ? S : try stars(oLine).plane)
        guard S.count == H.count, O.count == H.count else {
            throw ImageFileError.unsupported(LS("The lines differ in size."))
        }
        // Fallback white balance (no Gaia): the average bright star becomes white.
        let n = S.count
        let L = (0..<n).map { (S[$0] + H[$0] + O[$0]) / 3 }
        let thr = Filters.quantile(Filters.sortedSample(L), 0.995)
        var sumS: Double = 0, sumH: Double = 0, sumO: Double = 0
        for i in 0..<n where L[i] > thr && max(S[i], H[i], O[i]) < 0.85 {
            sumS += Double(S[i]); sumH += Double(H[i]); sumO += Double(O[i])
        }
        let fS = sumS > 0 ? Float(sumH / sumS) : 1
        let fO = sumO > 0 ? Float(sumH / sumO) : 1
        // Log D that reproduces the image stretch (the rational curve of StarComposer equals the MTF for k = (1 − m) / m).
        let m = Double(max(1e-6, min(0.4999, hs.curve.m)))
        let k = (1 - m) / m
        let autoLogD = min(25, max(0, 1 + 2 * log(k) / log(3)))
        let img = AstroImage.fromPlanes([S, H, O], width: hs.width, height: hs.height, header: hs.header)
        return StarLines(image: img, autoLogD: autoLogD, fieldBalance: (fS, fO))
    }
}

// MARK: - Planck Star Color Mapping (after Dr. Raupach's PSCM, SHO mode)

enum PSCM {
    // Line wavelengths (nm) of R = SII, G = Hα, B = OIII and the sRGB reference wavelengths.
    static let lambdaS = 672.4, lambdaH = 656.3, lambdaO = 500.7
    static let lambdaR = 622.0, lambdaG = 530.0, lambdaB = 476.0

    /// Hue and chroma (linear CIE LCh) of a blackbody, given the inverse-temperature difference to the white reference.
    @inline(__always) static func planck(_ dbeta: Double) -> (C: Double, h: Double, gate: Double) {
        let er = dbeta / lambdaR, eg = dbeta / lambdaG, eb = dbeta / lambdaB
        let top = max(er, eg, eb)
        let r = exp(er - top), g = exp(eg - top), b = exp(eb - top)
        let lab = ColorMath.lab(Float(r), Float(g), Float(b), gamma: false)
        let C = Double((lab.1 * lab.1 + lab.2 * lab.2).squareRoot())
        let h = atan2(Double(lab.2), Double(lab.1))
        var d = 1 - r * g * b
        d *= d
        return (C, h, 1 - exp(-d / 1e-12))
    }

    @inline(__always) static func pick(_ t: (Double, Double, Double), _ c: Int) -> Double {
        c == 0 ? t.0 : (c == 1 ? t.1 : t.2)
    }

    static func apply(_ img: AstroImage, _ p: StarParams) -> AstroImage {
        guard p.colorMode == .planck, img.channels >= 3 else { return img }
        let n = img.planeSize
        // Statistics per channel (median, MAD).
        var med = [Double](repeating: 0, count: 3), mad = [Double](repeating: 1e-6, count: 3)
        for c in 0..<3 {
            let sorted = Filters.sortedSample(img.plane(c))
            let m = Filters.quantile(sorted, 0.5)
            var dev = sorted.map { abs($0 - m) }
            dev.sort()
            med[c] = Double(m)
            mad[c] = max(1e-6, Double(Filters.quantile(dev, 0.5)))
        }
        // Pairs (S, O) and (H, O); the channel with the lower MAD goes first.
        let lam = [lambdaS, lambdaH, lambdaO]
        var pairs: [(Int, Int)] = []
        for (a, b) in [(0, 2), (1, 2)] { pairs.append(mad[a] <= mad[b] ? (a, b) : (b, a)) }
        let g = max(0.01, p.protectBackground / 10)
        let sat = max(0, p.saturation)
        let spread = p.unphysical ? max(1, p.spread) : 1
        var out = img
        img.pixels.withUnsafeBufferPointer { sb in
        out.pixels.withUnsafeMutableBufferPointer { ob in
            guard let s = sb.baseAddress, let o = ob.baseAddress else { return }
            Par.ranges(n) { range in
                for i in range {
                    let px = (Double(s[i]), Double(s[n + i]), Double(s[2 * n + i]))
                    var w = 1.0
                    var num = 0.0, den = 0.0
                    for (i0, i1) in pairs {
                        let ch0 = max(PSCM.pick(px, i0) - med[i0], 1e-12)
                        let ch1 = PSCM.pick(px, i1) - med[i1]
                        let wn = 1 - exp(-ch0 * ch0 / (mad[i0] * mad[i0]) / (g * g))
                        w = min(w, wn)
                        let R = wn * min(abs(ch1 / ch0), 1e3) + (1 - wn)
                        let lf = lam[i0] * lam[i1] / (lam[i0] - lam[i1])
                        let c1 = max(ch1 * ch1, 1e-24)
                        let variance = max(lf * lf / (R * R) * (mad[i0] * mad[i0] / (ch0 * ch0) + mad[i1] * mad[i1] / c1), 1e-12)
                        let weight = 1 / variance
                        num += log(max(R, 1e-12)) * lf * weight
                        den += weight
                    }
                    let dbeta = den > 0 ? num / den : 0
                    let pl = PSCM.planck(dbeta * spread)
                    let lab = ColorMath.lab(s[i], s[n + i], s[2 * n + i], gamma: false)
                    var C = Double((lab.1 * lab.1 + lab.2 * lab.2).squareRoot())
                    C *= pl.gate * sat * w
                    if spread > 1 {
                        let base = PSCM.planck(dbeta).C
                        if base > 1e-9 { C *= pl.C / base }
                    }
                    let rgb = ColorMath.rgb(lab.0, Float(C * cos(pl.h)), Float(C * sin(pl.h)), gamma: false)
                    o[i] = rgb.0
                    o[n + i] = rgb.1
                    o[2 * n + i] = rgb.2
                }
            }
        }
        }
        return out
    }
}

// MARK: - VeraLux StarComposer

enum StarComposerOp {
    static let weights: (Float, Float, Float) = (0.2126, 0.7152, 0.0722)

    static func gaussianKernel(sigma: Double) -> [Float] {
        let r = max(1, Int((3 * sigma).rounded(.up)))
        var k = (-r...r).map { Float(exp(-Double($0 * $0) / (2 * sigma * sigma))) }
        let sum = k.reduce(0, +)
        k = k.map { $0 / sum }
        return k
    }

    static func blurPlanes(_ img: AstroImage, sigma: Double) -> AstroImage {
        let k = gaussianKernel(sigma: sigma)
        let planes = (0..<img.channels).map { Filters.convolve(img.plane($0), width: img.width, height: img.height, kernel: k) }
        return AstroImage.fromPlanes(planes, width: img.width, height: img.height, header: img.header)
    }

    /// Stretches the linear star layer (rational tone curve with color grip) and shapes it.
    static func stretch(_ input: AstroImage, _ p: StarParams) -> AstroImage {
        guard input.channels >= 3 else { return input }
        let img = blurPlanes(input, sigma: 0.5)
        let n = img.planeSize
        let (wr, wg, wb) = weights
        // Adaptive anchor: 5th percentile of the positive luminance.
        var ys: [Float] = []
        let step = max(1, n / 1_000_000)
        var i = 0
        var total = 0
        img.pixels.withUnsafeBufferPointer { s in
            while i < n {
                let y = wr * s[i] + wg * s[n + i] + wb * s[2 * n + i]
                if y > 0 { ys.append(y) }
                total += 1
                i += step
            }
        }
        var anchor: Float = 0
        if Double(ys.count) >= 0.05 * Double(total) {
            ys.sort()
            anchor = max(0, Filters.quantile(ys, 0.05))
        }
        let sF = min(12, max(0, (p.logD - 1) / 2))
        let k = Float(pow(3, sF))
        let u = min(1.5, max(-1.5, (max(0.1, p.hardness) - 50) / 50))
        let T = Float(max(1 + 0.6 * u * u * u, 1e-3))
        let grip = Float(min(1, max(0, p.colorGrip)))
        let conv = Float(min(3, max(0, p.shadowConvergence)))
        @inline(__always) func tone(_ x: Float) -> Float {
            let t = x / max(x + T * (1 - x), 1e-9)
            return clamp01(k * t / ((k - 1) * t + 1))
        }
        var out = img
        img.pixels.withUnsafeBufferPointer { sb in
        out.pixels.withUnsafeMutableBufferPointer { ob in
            guard let s = sb.baseAddress, let o = ob.baseAddress else { return }
            Par.ranges(n) { r in
                for i in r {
                    let a0 = max(s[i] - anchor, 0), a1 = max(s[n + i] - anchor, 0), a2 = max(s[2 * n + i] - anchor, 0)
                    let s0 = tone(a0), s1 = tone(a1), s2 = tone(a2)
                    var f0 = s0, f1 = s1, f2 = s2
                    if grip > 0.001 {
                        let L = wr * a0 + wg * a1 + wb * a2
                        let Ls = tone(L)
                        let q = Ls / (L + 1e-9)
                        let v0 = clamp01(q * a0), v1 = clamp01(q * a1), v2 = clamp01(q * a2)
                        var G = grip
                        if conv > 0.01 {
                            G = grip * powf(max(0, wr * s0 + wg * s1 + wb * s2), conv)
                        }
                        f0 = v0 * G + s0 * (1 - G)
                        f1 = v1 * G + s1 * (1 - G)
                        f2 = v2 * G + s2 * (1 - G)
                    }
                    o[i] = clamp01(f0)
                    o[n + i] = clamp01(f1)
                    o[2 * n + i] = clamp01(f2)
                }
            }
        }
        }
        if p.opticalHealing > 0 { out = heal(out, strength: p.opticalHealing) }
        if p.starReduction > 0 { out = reduce(out, amount: p.starReduction) }
        return out
    }

    /// Optical healing: blurs the chroma (x − Y) and keeps the luminance.
    static func heal(_ img: AstroImage, strength: Double) -> AstroImage {
        let h = min(20, max(0, strength))
        let sigma = max(0.4, 0.25 * h)
        let n = img.planeSize
        let (wr, wg, wb) = weights
        var Y = [Float](repeating: 0, count: n)
        for i in 0..<n { Y[i] = wr * img.pixels[i] + wg * img.pixels[n + i] + wb * img.pixels[2 * n + i] }
        let k = gaussianKernel(sigma: sigma)
        var out = img
        for c in 0..<3 {
            var chroma = img.plane(c)
            for i in 0..<n { chroma[i] -= Y[i] }
            let blurred = Filters.convolve(chroma, width: img.width, height: img.height, kernel: k)
            for i in 0..<n { out.pixels[c * n + i] = clamp01(Y[i] + blurred[i]) }
        }
        return out
    }

    /// Star reduction: blends with a morphological erosion (elliptical 3×3 or 5×5).
    static func reduce(_ img: AstroImage, amount: Double) -> AstroImage {
        let R = Float(min(1, max(0, amount)))
        let offsets: [(Int, Int)]
        if R < 0.5 {
            offsets = [(0, 0), (-1, 0), (1, 0), (0, -1), (0, 1)]
        } else {
            var o: [(Int, Int)] = []
            for dy in -2...2 {
                for dx in -2...2 where !(abs(dy) == 2 && dx != 0) { o.append((dx, dy)) }
            }
            offsets = o
        }
        let w = img.width, h = img.height, n = img.planeSize
        var out = img
        img.pixels.withUnsafeBufferPointer { sb in
        out.pixels.withUnsafeMutableBufferPointer { ob in
            guard let s = sb.baseAddress, let o = ob.baseAddress else { return }
            for c in 0..<img.channels {
                let base = c * n
                Par.rows(h) { rows in
                    for y in rows {
                        for x in 0..<w {
                            var m: Float = .greatestFiniteMagnitude
                            for (dx, dy) in offsets {
                                let xx = min(w - 1, max(0, x + dx)), yy = min(h - 1, max(0, y + dy))
                                m = min(m, s[base + yy * w + xx])
                            }
                            let v = s[base + y * w + x]
                            o[base + y * w + x] = v * (1 - R) + m * R
                        }
                    }
                }
            }
        }
        }
        return out
    }

    static func compose(starless: AstroImage, stars: AstroImage, mode: StarBlendMode) -> AstroImage {
        guard starless.width == stars.width, starless.height == stars.height else { return starless }
        var out = starless
        let n = starless.planeSize
        for c in 0..<starless.channels {
            let sc = min(c, stars.channels - 1)
            for i in 0..<n {
                let b = starless.pixels[c * n + i], s = stars.pixels[sc * n + i]
                out.pixels[c * n + i] = mode == .screen ? clamp01(1 - (1 - b) * (1 - s)) : clamp01(b + s)
            }
        }
        return out
    }

    /// Color calibration factors for SII and OIII (Hα is the reference).
    static func balanced(_ img: AstroImage, _ f: (Float, Float)) -> AstroImage {
        guard img.channels >= 3 else { return img }
        var out = img
        let n = img.planeSize
        for i in 0..<n {
            out.pixels[i] *= f.0
            out.pixels[2 * n + i] *= f.1
        }
        return out
    }

    /// Color calibration → PSCM colors → StarComposer stretch → blend onto the starless image.
    static func render(starless: AstroImage, linearStars: AstroImage, balance: (Float, Float),
                       map: CatalogStarMap?, _ p: StarParams) -> (final: AstroImage, stars: AstroImage) {
        let calibrated = balanced(linearStars, balance)
        let colored: AstroImage
        switch p.colorMode {
        case .planck:
            colored = PSCM.apply(calibrated, p)
        case .catalog:
            if let map {
                colored = CatalogColor.apply(calibrated, map: map, amount: p.catAmount, saturation: p.catSaturation,
                                             growth: p.starGrowth, unmatched: p.unmatched,
                                             whiteT: p.whiteRef.temperature ?? 4500)
            } else {
                colored = calibrated
            }
        case .keep:
            colored = calibrated
        }
        let layer = stretch(colored, p)
        return (compose(starless: starless, stars: layer, mode: p.blend), layer)
    }
}

// MARK: - Model

@MainActor
final class StarComposerModel: ObservableObject {
    @Published var params = StarParams()
    @Published private(set) var busy: String?
    @Published private(set) var status: String?
    @Published private(set) var ready = false
    @Published private(set) var saved = false
    /// Star settings and starless image the saved final image was made with (to tell when it is outdated).
    private(set) var savedPlateSolution: PlateSolution?
    private var solvedLinearRevision: Int?

    var currentPlateSolution: PlateSolution? {
        solvedLinearRevision == linearRevision ? solution : nil
    }

    private(set) var savedWith: (params: StarParams, revision: Int, imported: Int)?
    /// The last final image written (for saving a project).
    @Published private(set) var savedURL: URL?
    @Published private(set) var autoLogD = 7.0
    @Published private(set) var calibration: StarCalibration?
    @Published private(set) var solution: PlateSolution?
    @Published private(set) var calibrationRev = 0
    @Published private(set) var solveStatus: String?

    @Published private(set) var gaiaSummary: [String] = []
    @Published private(set) var catalogMap: CatalogStarMap?
    @Published private(set) var mapRev = 0
    @Published private(set) var mapStatus: String?

    @Published private(set) var importedStarlessURL: URL?
    @Published private(set) var importedStarlessRevision = 0
    private var importedStarless: AstroImage?

    func starlessImage(_ workflowImage: AstroImage?) -> AstroImage? {
        guard let importedStarless else { return workflowImage }
        if let reference = workflowImage ?? linear,
           (importedStarless.width != reference.width || importedStarless.height != reference.height) {
            return workflowImage
        }
        return importedStarless
    }

    func importStarless(_ url: URL, matching reference: AstroImage) async {
        let revision = importedStarlessRevision
        let expectedWidth = reference.width, expectedHeight = reference.height
        busy = LS("Loading starless image…")
        defer { busy = nil }
        do {
            let image = try await Task.detached {
                let ext = url.pathExtension.lowercased()
                let source = try ext == "tif" || ext == "tiff" ? TIFF.readStack(url) : FITS.read(url)
                guard source.width == expectedWidth, source.height == expectedHeight else {
                    throw ImageFileError.unsupported(
                        LS("The starless image must match the star layer: {0} × {1} pixels.", expectedWidth, expectedHeight))
                }
                if source.channels == 3 { return source }
                guard source.channels == 1 else {
                    throw ImageFileError.unsupported(LS("Choose an RGB or grayscale starless image."))
                }
                return AstroImage(width: source.width, height: source.height, channels: 3,
                                  pixels: source.pixels + source.pixels + source.pixels, header: source.header)
            }.value
            guard !Task.isCancelled, revision == importedStarlessRevision else { return }
            importedStarless = image
            importedStarlessURL = url
            importedStarlessRevision += 1
            status = nil
        } catch {
            guard !Task.isCancelled, revision == importedStarlessRevision else { return }
            status = LS("Could not load the starless image: {0}", error.localizedDescription)
        }
    }

    func useWorkflowStarless() {
        importedStarless = nil
        importedStarlessURL = nil
        importedStarlessRevision += 1
        status = nil
    }

    private(set) var linear: AstroImage?
    private var fieldBalance: (Float, Float) = (1, 1)

    /// SII and OIII factors: from Gaia SPCC with the chosen white reference, or the field average.
    var balance: (Float, Float) {
        if let cal = calibration, let T = params.whiteRef.temperature { return SPCC.factors(cal, white: T) }
        return fieldBalance
    }
    @Published private(set) var linearRevision = 0
    private var preparedKey = ""
    /// The stars come from a broadband RGB stack (natural colours).
    @Published private(set) var naturalStars = false

    /// File ▸ New: forgets the extracted stars and the calibration (settings stay).
    func reset() {
        useWorkflowStarless()
        linear = nil
        linearRevision += 1
        preparedKey = ""
        ready = false
        saved = false
        savedURL = nil
        savedWith = nil
        savedPlateSolution = nil
        solvedLinearRevision = nil
        calibration = nil
        solution = nil
        solveStatus = nil
        catalogMap = nil
        mapStatus = nil
        status = nil
        calibrationRev += 1
        mapRev += 1
    }

    func requirements(_ pipe: Pipeline) -> String? {
        if pipe.settings.starMethod == .keep { return LS("Star removal is set to keep the stars, so there is no star layer.") }
        for item in pipe.workItems(.starRemoval) {
            if pipe.output(.denoise, item) == nil || pipe.output(.stretch, item) == nil
                || pipe.output(.starRemoval, item) == nil {
                return LS("Run the workflow through “Star removal” first.")
            }
        }
        return nil
    }

    func prepare(pipe: Pipeline, force: Bool = false) async {
        func pair(_ l: String) -> (URL, URL)? {
            guard let a = pipe.output(.denoise, l), let b = pipe.output(.starRemoval, l) else { return nil }
            return (a, b)
        }
        // The star composer measures each line against Step 8's saved stretched image. That result is a
        // rebuildable one, so a reopened or compacted project may have dropped it; regenerate it on demand
        // here instead of silently failing to extract (which would leave the composer with no stars).
        let needStretch = pipe.workItems(.starRemoval)
        if needStretch.contains(where: { pipe.output(.stretch, $0) == nil }) {
            await pipe.rebuildMissing(needStretch.map { Pipeline.key(.stretch, $0) })
        }
        // A broadband RGB stack gives the stars their natural colours (R, G, B in place of S, H, O);
        // otherwise the narrowband lines, coloured by PSCM or Gaia.
        if pipe.colourWorkflow {
            // the linear colour image that was stretched (with Hα and green removal applied), and its starless
            guard requirements(pipe) == nil,
                  let lin = pipe.output(.stretch, "RGB linear") ?? pipe.output(.denoise, "RGB"),
                  let sl = pipe.output(.starRemoval, "RGB") else { return }
            let p = (lin, sl)
            let stretchHeader = pipe.output(.stretch, "RGB").map(FITS.headerCards) ?? []
            let legacyRGB = !stretchHeader.contains { $0.hasPrefix("HISTORY " + HyperMetric.weightedRGBHistory) }
            let legacySolver = !stretchHeader.contains { $0.hasPrefix("HISTORY " + HyperMetric.veraLuxSolverHistory) }
            let legacySkyBalance = pipe.settings.legacyStretchSkyBalance
                && !stretchHeader.contains { $0.hasPrefix("HISTORY " + StarExtraction.skyCalibratedBeforeStretchHistory) }
            // broadband stars have their true colours already: Keep (not Planck or catalogue colours),
            // chosen when the broadband image is first seen; you can still change it afterwards
            if !naturalStars { params.colorMode = .keep }
            naturalStars = true
            let key = "\(p.0.path)|\(p.1.path)|\(pipe.outputRevision)|\(legacyRGB)|\(pipe.settings.stretch)"
            if !force && key == preparedKey && linear != nil { return }
            busy = LS("Extracting linear stars…")
            defer { busy = nil }
            let stretch = pipe.settings.stretch
            do {
                let result = try await Jobs.run(LS("Extracting linear stars")) {
                    try StarExtraction.prepareRGB(p, stretch: stretch, legacyRGB: legacyRGB, legacySolver: legacySolver,
                                                  legacySkyBalance: legacySkyBalance)
                }
                linear = result.image
                fieldBalance = (1, 1)
                autoLogD = (result.autoLogD * 10).rounded() / 10
                linearRevision += 1
                if !ready { params.logD = autoLogD }
                preparedKey = key
                ready = true
                status = LS("Stars extracted from the colour image (natural colours).")
                pipe.addLog("Star composer: linear stars extracted from the broadband colour image; their colours are kept as they are.")
            } catch is AbortError {
                status = LS("Star extraction stopped with Esc.")
                return
            } catch {
                status = LS("Could not extract the stars: {0}", error.localizedDescription)
                return
            }
            params.colorMode = .keep
            solveStatus = LS("Not needed: the star colours come from the broadband colour image.")
            return
        }
        func line(_ item: String) -> StarExtraction.LineInput? {
            guard let (linear, starless) = pair(item),
                  let stretched = pipe.output(.stretch, item) else { return nil }
            return .init(item: item, linear: linear, stretched: stretched, starless: starless)
        }
        let rgbStars = line("R") != nil && line("G") != nil && line("B") != nil
        guard requirements(pipe) == nil,
              let sLine = rgbStars ? line("R") : (line("S") ?? line("H") ?? line("O")),
              let hLine = rgbStars ? line("G") : (line("H") ?? line("S") ?? line("O")),
              let oLine = rgbStars ? line("B") : (line("O") ?? line("H") ?? line("S")) else { return }
        naturalStars = rgbStars
        let inputs = [sLine, hLine, oLine]
        let stretch = Set(inputs.map(\.item)).reduce(into: [String: Stretch.Params]()) { result, item in
            result[item] = pipe.stretchParams(for: item)
        }
        let key = inputs.flatMap { [$0.linear.path, $0.stretched.path, $0.starless.path] }
            .joined(separator: "|") + "|\(pipe.outputRevision)|"
            + inputs.map { "\(String(describing: stretch[$0.item]))" }.joined(separator: "|")
        if !force && key == preparedKey && linear != nil { return }
        busy = LS("Extracting linear stars…")
        defer { busy = nil }
        do {
            let result = try await Jobs.run(LS("Extracting linear stars")) {
                try StarExtraction.prepare(s: sLine, h: hLine, o: oLine, stretch: stretch)
            }
            linear = result.image
            fieldBalance = (result.fieldBalance.s, result.fieldBalance.o)
            autoLogD = (result.autoLogD * 10).rounded() / 10
            linearRevision += 1
            if !ready { params.logD = autoLogD }
            preparedKey = key
            ready = true
            status = rgbStars ? "Stars extracted from the RGB stack (natural colours)." : LS("Stars extracted.")
            pipe.addLog("Star composer: linear stars extracted" + (rgbStars ? " from the RGB stack: their colours are kept as they are." : "."))
        } catch is AbortError {
            status = LS("Star extraction stopped with Esc.")
            return
        } catch {
            status = LS("Could not extract the stars: {0}", error.localizedDescription)
            return
        }
        if rgbStars {
            // natural colours need no line-based colour mapping or calibration on the Draco bandpasses
            params.colorMode = .keep
            solveStatus = LS("Not needed: the star colours come from the broadband RGB stack.")
            return
        }
        await solveAndCalibrate(pipe: pipe)
    }

    /// Plate solves the star layer locally and runs Gaia SPCC on the Draco bandpasses.
    func solveAndCalibrate(pipe: Pipeline) async {
        guard let lin = linear else { return }
        busy = LS("Plate solving…")
        defer { busy = nil }
        calibration = nil
        solution = nil
        let solveRevision = linearRevision
        let hints = SolveHints.from(header: lin.header)
        let logger: @Sendable (String) -> Void = { msg in Task { @MainActor in pipe.addLog(msg) } }
        do {
            let sol = try await Jobs.run(LS("Plate solving")) { try await PlateSolver.solve(image: lin, hints: hints, log: logger) }
            guard solveRevision == linearRevision else { return }
            solution = sol
            solvedLinearRevision = solveRevision
            pipe.skySolution = (sol, CGSize(width: lin.width, height: lin.height))
            pipe.addLog("Plate solved: " + sol.summary)
            busy = LS("Color calibration (SPCC) with Gaia DR3…")
            let cal = try await Jobs.run(LS("Colour calibration (SPCC)")) { try await SPCC.calibrate(lines: lin, solution: sol, log: logger) }
            calibration = cal
            let f = SPCC.factors(cal, white: params.whiteRef.temperature ?? 4500)
            solveStatus = "Plate solved: \(sol.summary).\n" +
                String(format: LS("SPCC from %d Gaia DR3 stars: SII × %.3f, OIII × %.3f (relative to Hα)."), cal.stars, f.0, f.1)
            if params.whiteRef == .fieldAverage { params.whiteRef = .averageGalaxy }
        } catch is AbortError {
            solveStatus = "Plate solving / SPCC stopped with Esc. Using the field-average white balance; run it again with Re-solve or by preparing the stars again."
            params.whiteRef = .fieldAverage
        } catch {
            solveStatus = "Plate solving / SPCC failed: \(error.localizedDescription) Using the field-average white balance instead."
            params.whiteRef = .fieldAverage
            pipe.addLog("Star composer: " + (solveStatus ?? ""))
        }
        calibrationRev += 1
    }

    // MARK: Local Gaia databases

    func addGaiaFolder(_ url: URL) async {
        GaiaLocal.add(url)
        gaiaSummary = await Task.detached { GaiaLocal.summary }.value
    }

    func removeGaiaFolder(_ url: URL) {
        GaiaLocal.remove(url)
        gaiaSummary = GaiaLocal.summary
    }

    func refreshGaiaSummary() async {
        gaiaSummary = await Task.detached { GaiaLocal.summary }.value
    }

    /// Matches the detected stars to Gaia DR3 and measures their footprints (for catalog star colors).
    func buildCatalogMap(pipe: Pipeline) async {
        guard let lin = linear else { return }
        guard let sol = solution else {
            mapStatus = LS("Catalog colors need a plate solution.")
            return
        }
        busy = LS("Building the catalog star map…")
        defer { busy = nil }
        let p = params
        let halfDiag = Double(max(lin.width, lin.height)) * sol.scale / 3600 * 0.75
        let logger: @Sendable (String) -> Void = { msg in Task { @MainActor in pipe.addLog(msg) } }
        do {
            let cat = try await Jobs.run(LS("Loading Gaia DR3 stars")) {
                try await Gaia.cone(ra: sol.centerRA, dec: sol.centerDec, radius: halfDiag,
                                    maxMag: p.limitMag, top: 20_000, log: logger)
            }
            let map = try await Jobs.run(LS("Building the catalog star map")) {
                CatalogColor.buildMap(linear: lin, solution: sol, catalog: cat,
                                      sensitivity: p.sensitivity, tolerance: p.matchTolerance)
            }
            catalogMap = map
            mapStatus = "\(map.stars.count) stars detected, \(map.matched) matched to \(cat.count) Gaia DR3 stars (G < \(String(format: "%.1f", p.limitMag)))."
            pipe.addLog("Star composer: " + (mapStatus ?? ""))
        } catch is AbortError {
            mapStatus = LS("Star map stopped with Esc.")
        } catch {
            mapStatus = "Could not build the star map: \(error.localizedDescription)"
        }
        mapRev += 1
    }

    /// Processing's revision of the starless image being composed (set by the view before saving).
    var starlessRevision = 0

    /// The saved final image no longer matches the current settings or starless image.
    func savedIsOutdated(revision: Int) -> Bool {
        guard saved, let w = savedWith, let u = savedURL, FileManager.default.fileExists(atPath: u.path) else { return true }
        return w.params != params || w.revision != revision || w.imported != importedStarlessRevision
    }

    func save(starless: AstroImage, to url: URL, tiff: Bool, layerOnly: Bool, pipe: Pipeline) async {
        guard let lin = linear else { return }
        busy = LS("Rendering full resolution…")
        defer { busy = nil }
        let p = params
        let bal = balance
        let map = catalogMap
        let revision = starlessRevision, imported = importedStarlessRevision
        let plate = currentPlateSolution
        guard layerOnly || (lin.width == starless.width && lin.height == starless.height) else {
            status = LS("The starless image dimensions do not match the extracted stars.")
            return
        }
        do {
            try await Jobs.run(LS("Rendering full resolution")) {
                let r = StarComposerOp.render(starless: starless, linearStars: lin, balance: bal, map: map, p)
                var img = layerOnly ? r.stars : r.final
                img.header = starless.header
                if tiff {
                    try TIFF.write16(img, to: url)
                } else {
                    try FITS.write(img, to: url, history: [
                        "Nebulist star composer: colors \(p.colorMode.rawValue), log D \(p.logD), \(p.blend.rawValue)",
                    ])
                }
            }
            if !layerOnly {
                saved = true
                savedURL = url
                savedWith = (p, revision, imported)
                savedPlateSolution = plate
            }
            status = LS("Saved {0}.", url.lastPathComponent)
            pipe.addLog("Star composer: saved \(url.path)")
        } catch is AbortError {
            status = LS("Saving stopped with Esc (nothing written).")
        } catch {
            status = LS("Saving failed: {0}", error.localizedDescription)
        }
    }
}

// MARK: - View

enum StarView: String, CaseIterable, Identifiable {
    case final = "Final"
    case stars = "Stars"
    case starless = "Starless"
    var id: String { rawValue }
}

struct StarPreviewBar: View {
    @Binding var selection: StarView
    let views: [StarView]

    var body: some View {
        HStack {
            Picker("", selection: $selection) {
                ForEach(views) { Text(LS($0.rawValue)).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 260)
            Spacer()
        }
        .padding(8)
    }
}

private struct StarComposerPreviewKey: Equatable {
    let params: StarParams
    let base: Int
    let stars: Int
    let calibration: Int
    let catalog: Int
}

/// Serializes native-size previews so slider changes cannot pile up full-frame render buffers.
private actor StarComposerPreviewRenderer {
    static let shared = StarComposerPreviewRenderer()

    func render(base: AstroImage, stars: AstroImage, balance: (Float, Float), map: CatalogStarMap?,
                params: StarParams) -> (final: CGImage?, stars: CGImage?)? {
        guard !Task.isCancelled else { return nil }
        let images = StarComposerOp.render(starless: base, linearStars: stars, balance: balance, map: map, params)
        guard !Task.isCancelled else { return nil }
        let final = Preview.render(images.final, display: .none)
        guard !Task.isCancelled else { return nil }
        return (final, Preview.render(images.stars, display: .none))
    }
}

struct StarComposerView: View {
    @EnvironmentObject var pipe: Pipeline
    @EnvironmentObject var proc: Processor
    @EnvironmentObject var comp: StarComposerModel
    @State private var view: StarView = .final
    @State private var base: AstroImage?
    @State private var baseImage: CGImage?
    @State private var finalImage: CGImage?
    @State private var starsImage: CGImage?
    @State private var computing = false
    @State private var loadingBase = false
    @State private var baseLoadID = 0
    @State private var baseRev = 0

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                StarPreviewBar(selection: $view, views: StarView.allCases)
                Divider()
                ZoomPreview(image: shown, fullSize: proc.imageSize,
                            placeholder: comp.requirements(pipe) ?? LS("Preparing…"),
                            processing: computing || loadingBase || comp.busy != nil || proc.busy != nil,
                            processingDetail: comp.busy ?? proc.busy, cancellableJob: comp.busy != nil || proc.busy != nil)
                Divider()
                LogView().frame(height: 120)
            }
            Divider()
            controls.frame(width: 320)
        }
        .task {
            await comp.refreshGaiaSummary()
            if !proc.hasImage { await proc.loadCombined(from: pipe) }
        }
        // Re-run extraction whenever the workflow's outputs change. On a reopened project the Step 8
        // stretched images are rebuilt asynchronously after this view appears (bumping outputRevision),
        // so a one-shot task would run prepare() too early and leave the composer with no stars.
        .task(id: pipe.outputRevision) {
            await comp.prepare(pipe: pipe)
            await loadBase()
        }
        .task(id: "\(proc.revision)|\(comp.importedStarlessRevision)") { await loadBase() }
        .task(id: CatalogKey(on: comp.params.colorMode == .catalog, sensitivity: comp.params.sensitivity,
                             tolerance: comp.params.matchTolerance, limit: comp.params.limitMag,
                             rev: comp.calibrationRev)) {
            guard comp.params.colorMode == .catalog, comp.solution != nil else { return }
            try? await Task.sleep(nanoseconds: 500_000_000)
            if Task.isCancelled { return }
            await comp.buildCatalogMap(pipe: pipe)
        }
        .task(id: StarComposerPreviewKey(params: comp.params, base: baseRev, stars: comp.linearRevision,
                                        calibration: comp.calibrationRev, catalog: comp.mapRev)) {
            guard comp.ready, let b = base, let stars = comp.linear,
                  b.width == stars.width, b.height == stars.height else {
                computing = false
                finalImage = nil
                starsImage = nil
                return
            }
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled else { return }
            computing = true
            let rendered = await StarComposerPreviewRenderer.shared.render(
                base: b, stars: stars, balance: comp.balance, map: comp.catalogMap, params: comp.params
            )
            guard !Task.isCancelled else { return }
            finalImage = rendered?.final
            starsImage = rendered?.stars
            computing = false
        }
    }

    private var shown: CGImage? {
        switch view {
        case .final: return finalImage ?? baseImage
        case .stars: return starsImage
        case .starless: return baseImage
        }
    }

    private func loadBase() async {
        baseLoadID += 1
        let request = baseLoadID
        loadingBase = true
        defer { if baseLoadID == request { loadingBase = false } }
        let revision = proc.revision, imported = comp.importedStarlessRevision
        let image = comp.starlessImage(proc.full)
        let bitmap = await renderPlain(image)
        guard !Task.isCancelled, baseLoadID == request, revision == proc.revision, imported == comp.importedStarlessRevision else { return }
        base = image
        baseImage = bitmap
        baseRev += 1
    }

    private var controls: some View {
        Form {
            Section {
                Button {
                    Task { await nextToSignature() }
                } label: {
                    Label(LS("Next step: Signature builder"), systemImage: "arrow.right").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                // blue once the star layer is ready (the final image is saved on the way if needed)
                .tint(comp.ready ? Color.accentColor : Color.gray)
                .disabled(!comp.ready || comp.busy != nil || !proc.hasImage)
                .info(LS("Saves the final image with stars (16-bit TIFF, next to your image, unless you already saved it) and opens the Signature builder with it. The starless image is passed on as well, so you can sign either. The Save buttons below stay available if you don't want a signature."))
            }
            Section {
                CompactPicker("White reference", selection: $comp.params.whiteRef, options: WhiteReference.allCases,
                              short: { (w: WhiteReference) in w.short }, full: { (w: WhiteReference) in w.rawValue })
                .disabled(comp.calibration == nil)
                if let s = comp.solveStatus {
                    Text(s).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Button(LS("Plate solve and calibrate again")) { Task { await comp.solveAndCalibrate(pipe: pipe) } }
                    .disabled(comp.busy != nil)
            } header: {
                Text(LS("Plate solving & Gaia SPCC"))
            } footer: {
                Text(LS("Nebulist plate solves the star layer locally. Gaia stars then calibrate each line through the Draco SHO bandpasses (13 nm at SII 671.6, Hα 656.3, OIII 500.7 nm)."))
            }
            .disabled(!comp.ready)

            Section {
                if GaiaLocal.folders.isEmpty {
                    Text(LS("Online Gaia services (no local database set).")).font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(comp.gaiaSummary, id: \.self) { line in
                        Text(line).font(.caption).textSelection(.enabled)
                    }
                }
                Button(LS("Settings…")) { openSettings(.catalogue) }
            } header: {
                Text(LS("Gaia catalog"))
            }

            Section {
                IPicker("Star colors", selection: $comp.params.colorMode) {
                    ForEach(StarColorMode.allCases) { Text(LS($0.rawValue)).tag($0) }
                }
                .pickerStyle(.segmented)
                switch comp.params.colorMode {
                case .planck:
                    ValueRow(label: "Saturation", value: $comp.params.saturation, range: 0...2, digits: 2, labelWidth: 90,
                             help: "How colourful the stars become. 0 = white stars; 1 = natural star colours; above 1 = stronger colours.\n\nBefore → after (raising it): whitish stars → clearly blue-white hot stars and orange cool stars. Too high looks artificial.")
                    ValueRow(label: "Protect bg (×MAD)", value: $comp.params.protectBackground, range: 0.5...12, digits: 1,
                             labelWidth: 90)
                    IToggle("Unphysical", isOn: $comp.params.unphysical)
                    ValueRow(label: "Spread", value: $comp.params.spread, range: 1...2, digits: 2, labelWidth: 90)
                        .disabled(!comp.params.unphysical)
                case .catalog:
                    ValueRow(label: "Amount", value: $comp.params.catAmount, range: 0...1, digits: 2, labelWidth: 90)
                    ValueRow(label: "Saturation", value: $comp.params.catSaturation, range: 0...6, digits: 2, labelWidth: 90,
                             help: "How colourful the stars are. 0 = white stars; 1 = as colourful as in a linear (unstretched) exposure. Higher values make the colours stronger. The hue is kept.\n\nBefore → after (raising it): pale, whitish stars → clearly blue, white and orange stars.")
                    ValueRow(label: "Star growth", value: $comp.params.starGrowth, range: 0.5...3, digits: 2, labelWidth: 90)
                    ValueRow(label: "Sensitivity", value: $comp.params.sensitivity, range: 0...1, digits: 2, labelWidth: 90)
                    ValueRow(label: "Tolerance (px)", value: $comp.params.matchTolerance, range: 0.5...20, digits: 1, labelWidth: 90)
                    ValueRow(label: "Limit (G mag)", value: $comp.params.limitMag, range: 6...21.5, digits: 1, labelWidth: 90)
                    IPicker("Unmatched stars", selection: $comp.params.unmatched) {
                        ForEach(UnmatchedStars.allCases) { Text(LS($0.rawValue)).tag($0) }
                    }
                    if let s = comp.mapStatus {
                        Text(s).font(.caption).foregroundStyle(.secondary)
                    }
                case .keep:
                    Text(LS("The stars keep their calibrated narrowband colors.")).font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text(LS("Star colors"))
            } footer: {
                switch comp.params.colorMode {
                case .planck:
                    Text(LS("Planck Star Color Mapping: each star's temperature comes from its own SII/OIII and Hα/OIII ratios, and its hue becomes that of a blackbody at that temperature. Lightness is kept."))
                case .catalog:
                    Text(LS("Catalog colors (as PixInsight's CatalogStarColor): every star matched to Gaia DR3 gets the RGB color it would show, from its Gaia BP−RP color, relative to the white reference. Only color changes; each pixel's luminance stays the same."))
                case .keep:
                    Text("")
                }
            }
            .disabled(!comp.ready)

            Section {
                HStack {
                    ValueRow(label: "Log D", value: $comp.params.logD, range: 0...25, digits: 1, labelWidth: 70)
                }
                Button(LS("Match the image stretch (Log D {0})", String(format: "%.1f", comp.autoLogD))) {
                    comp.params.logD = comp.autoLogD
                }
                ValueRow(label: "Hardness", value: $comp.params.hardness, range: 0...100, digits: 0, labelWidth: 70)
                ValueRow(label: "Color grip", value: $comp.params.colorGrip, range: 0...1, digits: 2, labelWidth: 70)
                ValueRow(label: "Shadow conv.", value: $comp.params.shadowConvergence, range: 0...3, digits: 2, labelWidth: 70)
                ValueRow(label: "Reduction", value: $comp.params.starReduction, range: 0...1, digits: 2, labelWidth: 70)
                ValueRow(label: "Healing", value: $comp.params.opticalHealing, range: 0...20, digits: 1, labelWidth: 70)
                IPicker("Blend", selection: $comp.params.blend) {
                    ForEach(StarBlendMode.allCases) { Text(LS($0.rawValue)).tag($0) }
                }
            } header: {
                Text(LS("Star layer (StarComposer)"))
            }
            .disabled(!comp.ready)

            Section(LS("Starless image")) {
                Button(LS("Load starless FITS or TIFF…"), action: chooseStarless)
                    .disabled(comp.busy != nil || (proc.full == nil && comp.linear == nil))
                if let url = comp.importedStarlessURL {
                    Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Button(LS("Use workflow image")) { comp.useWorkflowStarless() }
                        .disabled(comp.busy != nil)
                }
            }

            Section(LS("Save")) {
                Button(LS("Save final image (FITS)…")) { save(tiff: false, layer: false) }
                Button(LS("Save final image (TIFF 16-bit)…")) { save(tiff: true, layer: false) }
                Button(LS("Save star layer (FITS)…")) { save(tiff: false, layer: true) }
                Button(LS("Extract the stars again")) { Task { await comp.prepare(pipe: pipe, force: true) } }
            }
            .disabled(!comp.ready || comp.busy != nil || !proc.hasImage)

            if let s = comp.requirements(pipe) ?? comp.status {
                Section {
                    Text(s).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func chooseStarless() {
        guard let reference = comp.linear ?? proc.full else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.tiff] + ["fits", "fit", "fts"].compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await comp.importStarless(url, matching: reference) }
    }

    /// Next step: the final image with stars is saved (unless it already is) and handed to the Signature
    /// builder; the starless image is there already (Processing's result).
    private func nextToSignature() async {
        await proc.flush()
        if comp.savedIsOutdated(revision: proc.revision) {
            comp.starlessRevision = proc.revision
            guard let starless = comp.starlessImage(proc.full) else { return }
            let name = Pipeline.outputBase(pipe.settings.outputName, palette: pipe.palette)
            let dir = pipe.outputFolder ?? proc.sourceURL?.deletingLastPathComponent()
                ?? FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
            let base = "\(name)_final_stars"
            var url = dir.appendingPathComponent(base + ".tif")
            var n = 2
            // never write over another file (an earlier final image keeps its name)
            while FileManager.default.fileExists(atPath: url.path) {
                url = dir.appendingPathComponent("\(base) \(n).tif"); n += 1
            }
            await comp.save(starless: starless, to: url, tiff: true, layerOnly: false, pipe: pipe)
            guard comp.savedURL == url, !comp.savedIsOutdated(revision: proc.revision) else { return }
        }
        SignatureModel.shared.source = .final
        pipe.selectedStage = .signature
        pipe.selectedItem = "Final"
    }

    private func save(tiff: Bool, layer: Bool) {
        guard let starless = comp.starlessImage(proc.full) else { return }
        let panel = NSSavePanel()
        let ext = tiff ? "tif" : "fits"
        if let t = UTType(filenameExtension: ext) { panel.allowedContentTypes = [t] }
        let name = pipe.settings.outputName.trimmingCharacters(in: .whitespaces)
        panel.nameFieldStringValue = "\(name.isEmpty ? "SHO" : name)_\(layer ? "stars" : "final_stars").\(ext)"
        if let dir = proc.sourceURL?.deletingLastPathComponent() { panel.directoryURL = dir }
        if panel.runModal() == .OK, let url = panel.url {
            comp.starlessRevision = proc.revision
            Task { await comp.save(starless: starless, to: url, tiff: tiff, layerOnly: layer, pipe: pipe) }
        }
    }
}

struct CatalogKey: Equatable {
    var on: Bool
    var sensitivity: Double
    var tolerance: Double
    var limit: Double
    var rev: Int
}

/// Fit / zoom / pan preview with its own zoom bar.
struct ZoomPreview: View {
    let image: CGImage?
    let fullSize: CGSize?
    var placeholder = ""
    var input: ZoomInput? = nil
    var overlay: ((CGRect) -> Void)? = nil
    var processing = false
    var processingDetail: String? = nil
    var cancellableJob = false
    @State private var zoomFit = true
    @State private var magnification: CGFloat = 1
    @State private var center = CGPoint(x: 0.5, y: 0.5)
    @State private var pinchScale: CGFloat = 1
    @State private var areaSize = CGSize(width: 800, height: 600)

    private var pixelScale: CGFloat {
        guard let img = image, let full = fullSize, full.width > 0 else { return 1 }
        return CGFloat(img.width) / full.width
    }

    private var fitMagnification: CGFloat {
        guard let img = image, img.width > 0, img.height > 0 else { return 1 }
        return min((areaSize.width - 16) / CGFloat(img.width), (areaSize.height - 16) / CGFloat(img.height))
    }

    private var currentZoom: CGFloat { zoomFit ? fitMagnification : magnification }

    private func setZoom(_ z: CGFloat) {
        magnification = min(ZoomableImage.maxZoom, max(ZoomableImage.minZoom, z))
        zoomFit = false
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color(nsColor: .underPageBackgroundColor)
                if let img = image {
                    // one view for Fit and zoom (drawn by the graphics chip): leaving Fit never swaps it
                    ZoomableImage(image: img, magnification: $magnification, center: $center,
                                  overlay: overlay, input: input, fit: $zoomFit)
                } else {
                    Text(placeholder).foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
                }
                GeometryReader { geo in
                    Color.clear
                        .onAppear { areaSize = geo.size }
                        .onChange(of: geo.size) { areaSize = $0 }
                }
                .allowsHitTesting(false)
            }
            .processingOverlay(processing, detail: processingDetail, cancellableJob: cancellableJob)
            Divider()
            HStack(spacing: 4) {
                Button(LS("Fit")) { zoomFit = true }
                    .buttonStyle(.bordered)
                    .tint(zoomFit ? .accentColor : nil)
                Button { setZoom(currentZoom / 2) } label: { Image(systemName: "minus.magnifyingglass") }
                Text(zoomFit ? LS("Fit") : "\(Int((magnification * pixelScale * 100).rounded())) %")
                    .monospacedDigit()
                    .frame(minWidth: 52)
                Button { setZoom(currentZoom * 2) } label: { Image(systemName: "plus.magnifyingglass") }
                Button("1:1") { setZoom(1 / pixelScale) }
                Spacer()
            }
            .disabled(image == nil)
            .padding(8)
        }
        .onChange(of: magnification) { m in
            if !zoomFit, m < fitMagnification * 0.97 { zoomFit = true }
        }
    }
}
