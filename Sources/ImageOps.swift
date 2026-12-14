// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation
import Accelerate
import CoreGraphics

// MARK: - Statistics

struct ChannelStats {
    let median: Float
    /// Median absolute deviation (not normalized).
    let mad: Float
}

enum Stats {
    /// Median and MAD from up to `maxSamples` evenly spaced pixels.
    static func of(_ p: UnsafeBufferPointer<Float>, maxSamples: Int = 1_000_000) -> ChannelStats {
        let n = p.count
        guard n > 0 else { return ChannelStats(median: 0, mad: 0) }
        let step = max(1, n / maxSamples)
        var s: [Float] = []
        s.reserveCapacity(n / step + 1)
        var i = 0
        while i < n { s.append(p[i]); i += step }
        // selection instead of sorting: the same values (what sorting puts in the middle), several times faster
        let med = Quantile.select(&s, index: s.count / 2)
        for j in 0..<s.count { s[j] = abs(s[j] - med) }
        return ChannelStats(median: med, mad: Quantile.select(&s, index: s.count / 2))
    }

    static func channels(_ img: AstroImage) -> [ChannelStats] {
        let n = img.planeSize
        var out = [ChannelStats](repeating: ChannelStats(median: 0, mad: 0), count: img.channels)
        img.pixels.withUnsafeBufferPointer { buf in
        out.withUnsafeMutableBufferPointer { ob in
            guard let o = ob.baseAddress else { return }
            // the channels at the same time
            DispatchQueue.concurrentPerform(iterations: img.channels) { c in
                o[c] = Stats.of(UnsafeBufferPointer(rebasing: buf[(c * n)..<((c + 1) * n)]))
            }
        }
        }
        return out
    }
}

// MARK: - Stretch (midtones transfer function with target background)

enum Stretch {
    /// The radius (pixels of the 512-pixel measuring copy) of the opening that takes the stars out before
    /// the bright end is measured: features up to about 1 % of the image width count as stars.
    static let starRadius = 2

    @inline(__always)
    static func mtf(_ m: Float, _ x: Float) -> Float {
        if x <= 0 { return 0 }
        if x >= 1 { return 1 }
        if m == 0.5 { return x }
        return ((m - 1) * x) / ((2 * m - 1) * x - m)
    }

    struct Params: Hashable, Codable {
        /// Median of the stretched background (Cuiv uses 0.15 with MultiscaleAdaptiveStretch).
        var targetBackground: Double = 0.15
        /// Shadows clipping point in normalized MAD units below the median.
        var shadowsClipping: Double = -2.8
        /// Same stretch for all channels (keeps color ratios) or one per channel.
        var linked: Bool = true
        /// Extra highlight protection: 1 = none. Values < 1 compress the top end.
        var highlights: Double = 1.0
        /// Black point per line from the data: at most about 0.05 % of the pixels become black.
        var autoBlack = true
        /// Target background per line from its signal-to-noise (strong lines brighter, noisy lines darker).
        var autoBackground = true
        /// Keeps bright nebulosity (a core such as M42's) below white when the stretch would crowd it there.
        var protectHighlights = true
        /// Narrowband lines: one curve for all lines (keeps the lines' ratios, a weak line stays dark)
        /// instead of a curve and settings per line.
        var linkLines = false
        /// With "Protect bright areas": how bright the brightest nebulosity may become (0…1).
        var ceiling: Double = 0.9
        /// HyperMetric (broadband colour): 1 = the colour ratios of every pixel are kept exactly;
        /// lower values blend towards a stretch per channel (softer, paler stars).
        var colorGrip: Double = 1.0
        /// HyperMetric: how R, G and B are weighed into the brightness that is stretched.
        var lumWeights: LumWeights = .natural
        /// Custom brightness weights (R, G, B) for `LumWeights.custom`.
        var customWeights: [Double] = [0.2126, 0.7152, 0.0722]
        /// HyperMetric mode: Ready-to-use (automatic, export-ready look) or Scientific (pure, manual).
        var scientific = false
        /// HyperMetric stretch strength, log10 of D (Scientific; Ready-to-use works it out from the target background).
        var logD: Double = 2.0
        /// HyperMetric highlight protection (Scientific): higher keeps more contrast in the bright parts.
        var protectB: Double = 6.0
        /// Ready-to-use: how far past white a star core may go and still be brought back with its colour (1 = off).
        var starCore: Double = 3.5
        /// Ready-to-use colour strategy: −1 soft (per channel) … 0 balanced (pure vector) … +1 vivid.
        var colorStrategy: Double = 0
        /// Scientific: the stretched result scaled up linearly (1 = none).
        var linearExpansion: Double = 1.0
        /// Background contrast (0 = off … 1 = strong): extra contrast right at the sky level, so faint
        /// glow and dark dust just above and below the sky separate.
        var bgContrast: Double = 0
        /// HyperMetric: where the sky ends up (VeraLux's Target Bg, default 0.20).
        var hmsTargetBackground: Double = 0.20
        /// HyperMetric Ready-to-use: Log D worked out from the target background on every run (what
        /// VeraLux's Calculate button does); off: the Log D slider.
        var autoLogD = true
        /// HyperMetric: how strongly bright pixels converge to white (VeraLux's Colour convergence).
        var colorConvergence: Double = 3.5
        /// HyperMetric Scientific: protects the faintest colours by blending towards a stretch per channel there.
        var shadowConvergence: Double = 0
        /// HyperMetric Scientific: linear expansion 0…1 (VeraLux's), spreading the stretched range out.
        var hmsExpansion: Double = 0

        /// Lines matched before one shared curve (LinearFit to the strongest line); only with `linkLines`.
        var matchLines = false
        /// After the stretch: large bright areas brought down (same for every line), detail kept.
        var compressCores = false
        var coreStrength: Double = 0.5

        init() {}
        private enum CodingKeys: String, CodingKey {
            case matchLines, compressCores, coreStrength
            case targetBackground, shadowsClipping, linked, highlights, autoBlack, autoBackground, protectHighlights, linkLines, ceiling, colorGrip, lumWeights
            case customWeights, scientific, logD, protectB, starCore, colorStrategy, linearExpansion, bgContrast
            case hmsTargetBackground, autoLogD, colorConvergence, shadowConvergence, hmsExpansion
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = Params()
            // saved by a version before the automatic stretch was finished: start from the defaults
            // (everything automatic, lines not linked) instead of carrying old manual values over
            guard c.contains(.ceiling) else { self = d; return }
            func v<T: Decodable>(_ k: CodingKeys, _ x: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? x }
            targetBackground = v(.targetBackground, d.targetBackground)
            shadowsClipping = v(.shadowsClipping, d.shadowsClipping)
            linked = v(.linked, d.linked)
            highlights = v(.highlights, d.highlights)
            autoBlack = v(.autoBlack, d.autoBlack)
            autoBackground = v(.autoBackground, d.autoBackground)
            protectHighlights = v(.protectHighlights, d.protectHighlights)
            linkLines = v(.linkLines, d.linkLines)
            ceiling = v(.ceiling, d.ceiling)
            colorGrip = v(.colorGrip, d.colorGrip)
            lumWeights = v(.lumWeights, d.lumWeights)
            customWeights = v(.customWeights, d.customWeights)
            scientific = v(.scientific, d.scientific)
            logD = v(.logD, d.logD)
            protectB = v(.protectB, d.protectB)
            starCore = v(.starCore, d.starCore)
            colorStrategy = v(.colorStrategy, d.colorStrategy)
            linearExpansion = v(.linearExpansion, d.linearExpansion)
            bgContrast = v(.bgContrast, d.bgContrast)
            hmsTargetBackground = v(.hmsTargetBackground, d.hmsTargetBackground)
            autoLogD = v(.autoLogD, d.autoLogD)
            colorConvergence = v(.colorConvergence, d.colorConvergence)
            shadowConvergence = v(.shadowConvergence, d.shadowConvergence)
            hmsExpansion = v(.hmsExpansion, d.hmsExpansion)
            matchLines = v(.matchLines, d.matchLines)
            compressCores = v(.compressCores, d.compressCores)
            coreStrength = v(.coreStrength, d.coreStrength)
        }

        /// The brightness weights in use.
        var weights: (Float, Float, Float) {
            if lumWeights == .custom, customWeights.count == 3 {
                let t = max(1e-6, customWeights.reduce(0, +))
                return (Float(customWeights[0] / t), Float(customWeights[1] / t), Float(customWeights[2] / t))
            }
            return lumWeights.weights
        }

        var isAutomatic: Bool { autoBlack || autoBackground || protectHighlights }
    }

    /// The stretch of one channel: black point `c0`, then the midtones transfer (`m`), or, where bright
    /// areas are protected, a generalised hyperbolic curve (`D`, `p`) that keeps the same background
    /// but leaves the brightest nebulosity at the ceiling instead of crowding it near white.
    struct Curve {
        var c0: Float
        var m: Float
        var h: Float
        /// Generalised hyperbolic stretch: strength and shape (p = −1 is the midtones transfer,
        /// 0 a logarithm, higher values keep more contrast in the highlights). D = 0: midtones transfer.
        var D: Double = 0
        var p: Double = -1
        /// Arcsinh curve (HyperMetric): asinh(A·v) / asinh(A); 0 = not used.
        var asinhA: Double = 0
        /// The level it was made for and where the brightest nebulosity ends up (for the log).
        var background: Float = 0
        var peak: Float = 0
        var protected: Bool { D > 0 }

        @inline(__always)
        func apply(_ x: Float) -> Float {
            let v = max(0, min(1, (x - c0) / (h - c0)))
            if asinhA > 0 && D == 0 { return Float(asinh(asinhA * Double(v)) / asinh(asinhA)) }
            if D > 0 { return Float(Stretch.ghs(Double(v), D, p) / Stretch.ghs(1, D, p)) }
            return Stretch.mtf(m, v)
        }

        /// The linear value that gives the stretched value `y` (for undoing the stretch).
        @inline(__always)
        func inverse(_ y: Float) -> Float {
            let t = Double(max(0, min(1, y)))
            let v: Double
            if asinhA > 0 && D == 0 {
                v = sinh(t * asinh(asinhA)) / asinhA
            } else if D > 0 {
                let t1 = Stretch.ghs(1, D, p) * t
                if abs(p) < 1e-6 { v = (exp(t1) - 1) / D }
                else { v = (pow(max(0, 1 + p * t1), 1 / p) - 1) / D }
            } else {
                v = Double(Stretch.mtf(1 - m, Float(t)))
            }
            return c0 + (h - c0) * Float(max(0, min(1, v)))
        }
    }

    /// The generalised hyperbolic transform (not normalised): ((1 + D·v)^p − 1) / p, or ln(1 + D·v) for p = 0.
    @inline(__always)
    static func ghs(_ v: Double, _ D: Double, _ p: Double) -> Double {
        if abs(p) < 1e-6 { return log1p(D * v) }
        return (pow(1 + D * v, p) - 1) / p
    }

    /// The strength D for which the curve of shape p puts the level x0 at the background B, and whether it could.
    static func ghsStrength(x0: Double, background B: Double, p: Double) -> (D: Double, ok: Bool) {
        var lo = log(1e-4), hi = log(1e12)
        for _ in 0..<60 {
            let mid = (lo + hi) / 2
            let D = exp(mid)
            if ghs(x0, D, p) / ghs(1, D, p) < B { lo = mid } else { hi = mid }
        }
        let D = exp((lo + hi) / 2)
        return (D, abs(ghs(x0, D, p) / ghs(1, D, p) - B) < 0.005)
    }

    /// Highlight protection: the curve that keeps the background at B and brings the brightest
    /// nebulosity (vp) down to the ceiling C. The shape is moved from the midtones transfer towards a
    /// logarithm and beyond only as far as needed; if the background cannot be held all the way,
    /// the closest possible curve is used.
    static func highlightCurve(x0: Float, vp: Float, background B: Float, ceiling C: Float) -> (D: Double, p: Double, peak: Float)? {
        let x = Double(x0), top = Double(vp), b = Double(B), c = Double(C)
        var lo = -1.0, hi = 0.95
        var best: (D: Double, p: Double)? = nil
        for _ in 0..<30 {
            let p = (lo + hi) / 2
            let s = ghsStrength(x0: x, background: b, p: p)
            if !s.ok { hi = p; continue }
            best = (s.D, p)
            if ghs(top, s.D, p) / ghs(1, s.D, p) > c { lo = p } else { hi = p }
        }
        guard let g = best else { return nil }
        return (g.D, g.p, Float(ghs(top, g.D, g.p) / ghs(1, g.D, g.p)))
    }

    /// Slope of the midtones transfer function.
    @inline(__always)
    static func mtfSlope(_ m: Float, _ x: Float) -> Float {
        let den = (2 * m - 1) * x - m
        return den == 0 ? 1 : m * (1 - m) / (den * den)
    }

    /// Curves per channel worked out from the image itself: black point, background and highlight
    /// protection where they are set to automatic (otherwise the fixed settings).
    /// `ownBlackPoints` (linked lines): one curve shape for all channels, but each with its own black point,
    /// so a line whose sky lies lower than the others' (OIII) is not cut off below a black point taken
    /// from them.
    static func curves(for img: AstroImage, stats: [ChannelStats], params: Params, ownBlackPoints: Bool = false) -> [Curve] {
        guard params.isAutomatic else {
            let cs = curves(for: stats, params: params)
            guard ownBlackPoints, params.linked else { return cs }
            let own = curves(for: stats, params: { var q = params; q.linked = false; return q }())
            return zip(cs, own).map { (c, o) -> Curve in var x = c; x.c0 = o.c0; return x }
        }
        let n = img.planeSize
        // the bright end is measured on a reduced copy with its stars taken out, so the curve follows the
        // nebulosity (as if the starless image were stretched) and is still applied to the whole image
        let small: AstroImage? = (params.protectHighlights || params.autoBackground) ? Preview.downsample(img, maxSide: 512) : nil
        var parts: [(c0: Float, x0: Float, B: Float, vp: Float)] = []
        for c in 0..<img.channels {
            let st = stats[min(c, stats.count - 1)]
            let sigma = max(1e-7, 1.4826 * st.mad)
            let starFree: [Float]? = small.map { sm in
                ResidueOp.withoutStars(sm.plane(min(c, sm.channels - 1)), sm.width, sm.height, radius: Stretch.starRadius)
            }
            // a sample of the channel
            let step = max(1, n / 400_000)
            var sample: [Float] = []
            sample.reserveCapacity(n / step + 1)
            var i = 0
            while i < n { let v = img.pixels[c * n + i]; if v > 0 { sample.append(v) }; i += step }
            var c0: Float
            if params.autoBlack, !sample.isEmpty {
                var a = sample
                let lo = Quantile.select(&a, 0.0005)
                c0 = min(st.median - 1.5 * sigma, max(st.median - 6 * sigma, lo))
            } else {
                c0 = st.median + Float(params.shadowsClipping) * sigma
            }
            c0 = max(0, min(st.median - 1e-6, c0))
            let x0 = max(1e-6, (st.median - c0) / (1 - c0))
            var B = Float(params.targetBackground)
            if params.autoBackground, !sample.isEmpty {
                var a = starFree ?? sample
                let top = Quantile.select(&a, 0.999)
                let snr = max(1, (top - st.median) / sigma)
                B = min(0.22, max(0.10, 0.08 + 0.04 * Float(log10(Double(snr)))))
            }
            var vp: Float = 0
            if params.protectHighlights, let sm = small, let pl = starFree {
                var bl = Filters.boxBlur(pl, width: sm.width, height: sm.height, radius: 3, weight: 1 / 7)
                let peak = Quantile.select(&bl, 0.9995)
                vp = max(0, min(1, (peak - c0) / (1 - c0)))
            }
            parts.append((c0, x0, B, vp))
        }
        let ceiling = Float(max(0.5, min(0.99, params.ceiling)))
        if params.linked && parts.count > 1 {
            // one curve for all, from the channels together
            let k = Float(parts.count)
            let c0 = parts.map { (q) -> Float in q.c0 }.reduce(0, +) / k
            let x0 = parts.map { (q) -> Float in q.x0 }.reduce(0, +) / k
            let B = parts.map { (q) -> Float in q.B }.reduce(0, +) / k
            let vp = parts.map { (q) -> Float in q.vp }.max() ?? 0
            let one = makeCurve(c0: c0, x0: x0, background: B, peak: vp, ceiling: ceiling)
            if ownBlackPoints { return parts.map { (q) -> Curve in var c = one; c.c0 = q.c0; return c } }
            return Array(repeating: one, count: parts.count)
        }
        return parts.map { (q) -> Curve in makeCurve(c0: q.c0, x0: q.x0, background: q.B, peak: q.vp, ceiling: ceiling) }
    }

    /// The midtones transfer for the background; where the brightest nebulosity would go above the
    /// ceiling (peak 0 = not protected), the protecting curve instead.
    static func makeCurve(c0: Float, x0: Float, background B: Float, peak vp: Float, ceiling: Float) -> Curve {
        var curve = Curve(c0: c0, m: mtf(B, x0), h: 1)
        curve.background = B
        curve.peak = mtf(curve.m, vp)
        if vp > x0, curve.peak > ceiling, let g = highlightCurve(x0: x0, vp: vp, background: B, ceiling: ceiling) {
            curve.D = g.D
            curve.p = g.p
            curve.peak = g.peak
        }
        return curve
    }

    /// One curve for several lines together (linked): worked out from all of them, applied to each.
    /// Matched lines: each line is first fitted to the strongest one (reference) as  a·line + b, the way
    /// PixInsight's LinearFit does, so OIII and SII arrive at Hα's level as measured, not by eye; then one
    /// curve for all, each with its own black point. The fit is worked into each line's curve (it stays a
    /// curve on the line's own values). `notes`: what was done per line, for the log.
    static func matchedCurves(for planes: [AstroImage], names: [String], params: Params,
                              notes: inout [String]) -> [Curve]? {
        guard planes.count > 1 else { return nil }
        // the reference: Hα when there is one, else the line with the most signal above its sky
        let small = planes.map { Preview.downsample($0, maxSide: 1024) }
        let sw = small[0].width, sh = small[0].height
        let starless = small.map { ResidueOp.withoutStars($0.plane(0), sw, sh, radius: 2) }
        let stats = planes.map { Stats.channels($0)[0] }
        func signal(_ k: Int) -> Float {
            var a = starless[k]
            return Quantile.select(&a, 0.995) - stats[k].median
        }
        let ref = names.firstIndex(of: Line.H.rawValue) ?? (0..<planes.count).max(by: { signal($0) < signal($1) }) ?? 0
        let refSigma = max(1e-9, 1.4826 * stats[ref].mad)
        var fits: [(a: Float, b: Float)] = []
        for k in 0..<planes.count {
            if k == ref { fits.append((1, 0)); continue }
            var (a, b) = robustFit(y: starless[ref], x: starless[k])
            let sigma = max(1e-9, 1.4826 * stats[k].mad)
            // no more lift than leaves the line at most twice as noisy as the reference (a weak line would
            // otherwise mostly bring up noise)
            let aMax = 2 * refSigma / sigma
            var capped = false
            if !(a > 0) { a = 1; b = 0; notes.append("\(names[k]): no usable fit against \(names[ref]), left as it is") }
            else if a > aMax {
                a = aMax
                capped = true
                // the offset again, for the capped scale
                var d = zip(starless[ref], starless[k]).map { $0 - a * $1 }
                b = Quantile.select(&d, 0.5)
            }
            fits.append((a, b))
            if a != 1 || b != 0 {
                notes.append(String(format: "%@ matched to %@: × %.3f %+.5f%@", names[k], names[ref], a, b,
                                    capped ? " (lift capped: the line would otherwise be over twice as noisy)" : ""))
            }
        }
        // the matched lines, for the shared curve
        let matched = (0..<planes.count).map { k -> AstroImage in
            let (a, b) = fits[k]
            if a == 1 && b == 0 { return planes[k] }
            var m = planes[k]
            m.pixels.withUnsafeMutableBufferPointer { p in
                Par.ranges(p.count) { r in for i in r { p[i] = max(0, a * p[i] + b) } }
            }
            return m
        }
        guard var cs = linkedCurves(for: matched, params: params, ownBlackPoints: true), cs.count == planes.count else { return nil }
        // back to each line's own values: curve(a·x + b) is the same curve with its ends moved
        for k in 0..<cs.count {
            let (a, b) = fits[k]
            guard a > 0 else { continue }
            cs[k].c0 = (cs[k].c0 - b) / a
            cs[k].h = (cs[k].h - b) / a
        }
        return cs
    }

    /// y ≈ a·x + b, robustly (Tukey weights), on the pixels below the brightest 0.5 % of either.
    static func robustFit(y: [Float], x: [Float]) -> (Float, Float) {
        let n = min(y.count, x.count)
        guard n > 100 else { return (1, 0) }
        var sy = Array(y.prefix(n)), sx = Array(x.prefix(n))
        let ty = Quantile.select(&sy, 0.995), tx = Quantile.select(&sx, 0.995)
        var idx: [Int] = []
        idx.reserveCapacity(n)
        for i in 0..<n where y[i] > 0 && x[i] > 0 && y[i] < ty && x[i] < tx { idx.append(i) }
        guard idx.count > 100 else { return (1, 0) }
        var wts = [Double](repeating: 1, count: idx.count)
        var a = 1.0, b = 0.0
        for _ in 0..<8 {
            var sw = 0.0, sxx = 0.0, sxy = 0.0, sxs = 0.0, sys = 0.0
            for (j, i) in idx.enumerated() where wts[j] > 0 {
                let wv = wts[j], xv = Double(x[i]), yv = Double(y[i])
                sw += wv; sxs += wv * xv; sys += wv * yv; sxx += wv * xv * xv; sxy += wv * xv * yv
            }
            let den = sw * sxx - sxs * sxs
            guard sw > 0, abs(den) > 1e-30 else { break }
            a = (sw * sxy - sxs * sys) / den
            b = (sys - a * sxs) / sw
            var res = idx.map { abs(Double(y[$0]) - a * Double(x[$0]) - b) }
            var sorted = res
            sorted.sort()
            let c = max(1e-12, 4.685 * 1.4826 * sorted[sorted.count / 2])
            for j in res.indices {
                let z = res[j] / c
                wts[j] = z < 1 ? (1 - z * z) * (1 - z * z) : 0
            }
            res.removeAll()
        }
        return (Float(a), Float(b))
    }

    /// Bright cores brought down after the stretch: where the large-scale brightness (a wide blur) is
    /// above 0.55, part of that excess is taken off, so a burnt-out core gets room while its fine detail
    /// (the difference from the blur) stays. The same settings for every line keep their ratios.
    static func compressCores(_ img: AstroImage, strength: Double) -> AstroImage {
        let k = Float(max(0, min(1, strength)))
        guard k > 0 else { return img }
        let w = img.width, h = img.height, n = img.planeSize
        let sigma = Float(max(w, h)) / 150
        let knee: Float = 0.55
        var out = img
        for c in 0..<img.channels {
            var base = img.plane(c)
            Blur.gaussian(&base, width: w, height: h, sigma: sigma)
            out.pixels.withUnsafeMutableBufferPointer { o in
                base.withUnsafeBufferPointer { bs in
                    Par.ranges(n) { r in
                        for i in r {
                            let excess = max(0, bs[i] - knee)
                            // soft: the more above the knee, the more comes off
                            let cut = k * excess * excess / (1 - knee)
                            o[c * n + i] = max(0, min(1, o[c * n + i] - cut))
                        }
                    }
                }
            }
        }
        return out
    }

    /// One curve per line (in the order given): the same shape for all, each with its own black point
    /// (`ownBlackPoints` false: one black point for all, as for R, G and B, whose skies are balanced).
    static func linkedCurves(for planes: [AstroImage], params: Params, ownBlackPoints: Bool = true) -> [Curve]? {
        guard let first = planes.first else { return nil }
        let img = AstroImage.fromPlanes(planes.map { $0.plane(0) }, width: first.width, height: first.height, header: first.header)
        var p = params
        p.linked = true
        return curves(for: img, stats: Stats.channels(img), params: p, ownBlackPoints: ownBlackPoints)
    }

    /// Computes the clipping point and midtones balance per channel.
    static func curves(for stats: [ChannelStats], params: Params) -> [Curve] {
        let B = Float(params.targetBackground)
        let C = Float(params.shadowsClipping)
        let h: Float = 1
        func curve(median: Float, mad: Float) -> Curve {
            let madN = 1.4826 * mad
            let c0 = max(0, min(median - 1e-6, median + C * madN))
            let x0 = max(1e-6, (median - c0) / (h - c0))
            var cv = Curve(c0: c0, m: mtf(B, x0), h: h)
            cv.background = B
            return cv
        }
        if params.linked {
            let med = stats.map(\.median).reduce(0, +) / Float(max(1, stats.count))
            let mad = stats.map(\.mad).reduce(0, +) / Float(max(1, stats.count))
            let c = curve(median: med, mad: mad)
            return Array(repeating: c, count: stats.count)
        }
        return stats.map { curve(median: $0.median, mad: $0.mad) }
    }

    /// Applies the stretch to a full image using a lookup table per channel.
    static func apply(_ img: AstroImage, params: Params, stats: [ChannelStats]? = nil) -> AstroImage {
        let st = stats ?? Stats.channels(img)
        let cs = curves(for: img, stats: st, params: params)
        let out = apply(img, curves: cs)
        return params.bgContrast > 0
            ? BackgroundContrast.apply(out, sky: cs.map(\.background), strength: params.bgContrast) : out
    }

    /// Applies given curves (one per channel).
    static func apply(_ img: AstroImage, curves cs: [Curve]) -> AstroImage {
        var out = img
        let n = img.planeSize
        let lutSize = 65536
        out.pixels.withUnsafeMutableBufferPointer { buffer in
            guard let px = buffer.baseAddress else { return }
            for c in 0..<img.channels {
                let curve = cs[c]
                var lutArray = [Float](repeating: 0, count: lutSize + 1)
                for i in 0...lutSize { lutArray[i] = curve.apply(Float(i) / Float(lutSize)) }
                let base = c * n
                lutArray.withUnsafeBufferPointer { lutBuf in
                    guard let lut = lutBuf.baseAddress else { return }
                    let pieces = Par.parts(for: n)
                    DispatchQueue.concurrentPerform(iterations: pieces) { part in
                        let start = base + part * n / pieces
                        let end = base + (part + 1) * n / pieces
                        for i in start..<end {
                            let x = px[i]
                            let xs = x.isFinite ? x : 0
                            let fi = max(0, min(Float(lutSize), xs * Float(lutSize)))
                            let i0 = Int(fi)
                            let f = fi - Float(i0)
                            let v0 = lut[i0]
                            let v1 = lut[min(lutSize, i0 + 1)]
                            px[i] = v0 + (v1 - v0) * f
                        }
                    }
                }
            }
        }
        return out
    }
}

// MARK: - Crop

struct CropRect: Equatable, Codable {
    var left = 0
    var top = 0
    var right = 0
    var bottom = 0

    var isEmpty: Bool { left == 0 && top == 0 && right == 0 && bottom == 0 }
}

enum Crop {
    /// Finds the ragged stacking edges (dithering) by looking for rows/columns whose
    /// level or coverage is clearly below the image's typical value.
    static func detect(_ img: AstroImage, margin: Int = 8) -> CropRect {
        let n = img.planeSize
        var lum = [Float](repeating: 0, count: n)
        img.pixels.withUnsafeBufferPointer { src in
            for c in 0..<img.channels {
                for i in 0..<n { lum[i] += src[c * n + i] }
            }
        }
        let e = edges(lum, width: img.width, height: img.height)
        let c = colourEdges(img)
        let top = max(e.top, c.top, levelStep(img, horizontal: true, fromEnd: false))
        let bottom = max(e.bottom, c.bottom, levelStep(img, horizontal: true, fromEnd: true))
        let left = max(e.left, c.left, levelStep(img, horizontal: false, fromEnd: false))
        let right = max(e.right, c.right, levelStep(img, horizontal: false, fromEnd: true))
        return CropRect(left: left + margin, top: top + margin, right: right + margin, bottom: bottom + margin)
    }

    /// Colour fringes along the borders (colour images): rows or columns whose colour differs from the
    /// sky just inside, such as a blue or red band where one colour channel was shifted by alignment or
    /// debayering, or covered by fewer frames. Each line's colour is the median of R, G and B as fractions
    /// of their sum; it is compared with lines 40–120 in from that edge (close by, so a nebula reaching
    /// the edge has the same colour there). A line is off when its colour lies further from them than
    /// six times their own spread (at least 0.02).
    static func colourEdges(_ img: AstroImage) -> (top: Int, bottom: Int, left: Int, right: Int) {
        guard img.channels >= 3 else { return (0, 0, 0, 0) }
        let w = img.width, h = img.height, n = img.planeSize
        let px = img.pixels
        func lineColour(horizontal: Bool, _ line: Int) -> (Float, Float) {
            let span = horizontal ? w : h
            let step = max(1, span / 800)
            var r: [Float] = [], g: [Float] = [], b: [Float] = []
            r.reserveCapacity(span / step + 1); g.reserveCapacity(span / step + 1); b.reserveCapacity(span / step + 1)
            var j = 0
            while j < span {
                let i = horizontal ? line * w + j : j * w + line
                r.append(px[i]); g.append(px[n + i]); b.append(px[2 * n + i])
                j += step
            }
            func med(_ a: inout [Float]) -> Float { a.isEmpty ? 0 : Quantile.select(&a, 0.5) }
            let mr = med(&r), mg = med(&g), mb = med(&b)
            let t = max(1e-7, mr + mg + mb)
            return (mr / t, mb / t)   // red and blue fractions (green follows)
        }
        func edge(horizontal: Bool, fromEnd: Bool) -> Int {
            let length = horizontal ? h : w
            guard length > 400 else { return 0 }
            func at(_ i: Int) -> (Float, Float) { lineColour(horizontal: horizontal, fromEnd ? length - 1 - i : i) }
            let refs = stride(from: 40, to: 120, by: 2).map { at($0) }
            var rs = refs.map(\.0), bs = refs.map(\.1)
            let r0 = Quantile.select(&rs, 0.5), b0 = Quantile.select(&bs, 0.5)
            var dev = refs.map { max(abs($0.0 - r0), abs($0.1 - b0)) }
            let spread = 1.4826 * Quantile.select(&dev, 0.5)
            let limit = max(0.02, 6 * spread)
            var last = 0, streak = 0
            for i in 0..<120 {
                let c = at(i)
                let off = max(abs(c.0 - r0), abs(c.1 - b0)) > limit
                if off { last = i + 1; streak = 0 } else { streak += 1; if streak >= 8 { break } }
            }
            return last
        }
        return (edge(horizontal: true, fromEnd: false), edge(horizontal: true, fromEnd: true),
                edge(horizontal: false, fromEnd: false), edge(horizontal: false, fromEnd: true))
    }

    /// Crop detection for a single stack (HO only), where there is no second stack whose different
    /// dithering pattern would widen the crop. On top of the usual test, it looks for the band along each
    /// border where fewer frames overlap: there the noise is higher *for the same brightness*.
    /// The noise is divided by √level so bright nebulosity near an edge (more photon noise) is not
    /// mistaken for a stacking edge.
    struct SingleOptions: Sendable {
        var perChannel = false
        var noiseProfile = true
        var tolerance: Float = 0.195
        var depth = 400
    }

    static func detectSingle(_ img: AstroImage, margin: Int = 8, options o: SingleOptions = SingleOptions()) -> CropRect {
        let w = img.width, h = img.height, n = img.planeSize
        var r = detect(img, margin: 0)
        func widen(_ e: (top: Int, bottom: Int, left: Int, right: Int)) {
            r.top = max(r.top, e.top); r.bottom = max(r.bottom, e.bottom)
            r.left = max(r.left, e.left); r.right = max(r.right, e.right)
        }
        if o.noiseProfile {
            var lum = [Float](repeating: 0, count: n)
            img.pixels.withUnsafeBufferPointer { src in
                for c in 0..<img.channels { for i in 0..<n { lum[i] += src[c * n + i] } }
            }
            widen(noiseEdges(lum, width: w, height: h, tolerance: o.tolerance, depth: o.depth))
            if o.perChannel && img.channels > 1 {
                for c in 0..<img.channels {
                    let plane = Array(img.pixels[(c * n)..<((c + 1) * n)])
                    widen(noiseEdges(plane, width: w, height: h, tolerance: o.tolerance, depth: o.depth))
                }
            }
        }
        return CropRect(left: r.left + margin, top: r.top + margin, right: r.right + margin, bottom: r.bottom + margin)
    }

    /// Per border: how many rows/columns are noisier (relative to √level) than the area further in.
    /// Noise per line = mean |difference between neighbours|, clipped at 4× the typical value so stars
    /// do not count (a mean, not a median, because integer data makes medians jump in steps).
    /// Smoothed over 9 lines; the band ends where 16 lines in a row are back at the inside level.
    static func noiseEdges(_ px: [Float], width w: Int, height h: Int, tolerance: Float = 0.10, depth: Int = 400) -> (top: Int, bottom: Int, left: Int, right: Int) {
        func profile(horizontal: Bool, fromEnd: Bool) -> Int {
            let length = horizontal ? h : w, span = horizontal ? w : h
            let lines = min(max(100, depth), length / 3)
            guard lines >= 100 else { return 0 }
            let step = 2
            func at(_ i: Int, _ j: Int) -> Float {
                let line = fromEnd ? length - 1 - i : i
                return horizontal ? px[line * w + j] : px[j * w + line]
            }
            // clip level from the inner half of the band
            var sample: [Float] = []
            var i0 = lines / 2
            while i0 < lines {
                var j = 0
                while j < span - step { sample.append(abs(at(i0, j + step) - at(i0, j))); j += step * 8 }
                i0 += 4
            }
            sample.sort()
            let clip = max(1e-7, 4 * (sample.isEmpty ? 0 : sample[sample.count / 2]))

            var ratio = [Float](repeating: 0, count: lines)
            var zeros = [Float](repeating: 0, count: lines)
            var buf: [Float] = []
            buf.reserveCapacity(span / step + 1)
            for i in 0..<lines {
                buf.removeAll(keepingCapacity: true)
                var d: Float = 0, z: Float = 0, k: Float = 0
                var j = 0
                while j < span - step {
                    let a = at(i, j), b = at(i, j + step)
                    if a <= 1e-5 { z += 1 }
                    d += min(clip, abs(b - a)); k += 1
                    buf.append(a)
                    j += step
                }
                zeros[i] = z / max(1, k)
                buf.sort()
                let level = max(1e-6, buf.isEmpty ? 0 : buf[buf.count / 2])
                ratio[i] = d / max(1, k) / level.squareRoot()
            }
            // smooth over 9 lines (the measurement of a single line is noisy itself)
            var smooth = ratio
            for i in 0..<lines {
                let lo = max(0, i - 4), hi = min(lines - 1, i + 4)
                var sum: Float = 0
                for k in lo...hi { sum += ratio[k] }
                smooth[i] = sum / Float(hi - lo + 1)
            }
            let ref = smooth[max(lines / 2, lines - 250)..<lines].sorted()
            let refRatio = ref[ref.count / 2]
            guard refRatio > 0, refRatio.isFinite else { return 0 }
            var last = 0, streak = 0
            for i in 0..<lines {
                let bad = zeros[i] > 0.005 || smooth[i] > (1 + tolerance) * refRatio
                if bad { last = i + 1; streak = 0 } else { streak += 1; if streak >= 16 { break } }
            }
            return last
        }
        return (profile(horizontal: true, fromEnd: false), profile(horizontal: true, fromEnd: true),
                profile(horizontal: false, fromEnd: false), profile(horizontal: false, fromEnd: true))
    }

    /// Ragged-edge test on one plane: rows/columns whose level, coverage or noise differ from the
    /// area just inside that edge.
    static func edges(_ lum: [Float], width w: Int, height h: Int) -> (top: Int, bottom: Int, left: Int, right: Int) {
        let n = w * h
        let stepX = max(1, w / 1500)
        let stepY = max(1, h / 1500)
        // Clip bright stars out of the noise measure.
        var sample: [Float] = []
        var si = 0
        while si < n - w - 1 { sample.append(abs(lum[si + 1] - lum[si])); si += max(1, n / 200_000) }
        sample.sort()
        let clip = sample.isEmpty ? Float.greatestFiniteMagnitude : sample[sample.count * 9 / 10]

        // Per row / column: mean level, fraction of zero pixels, and local noise (mean |difference|).
        func rowScore(_ y: Int) -> (mean: Float, zeros: Float, noise: Float) {
            var s: Float = 0, z: Float = 0, k: Float = 0, d: Float = 0
            var x = 0
            while x < w - 1 {
                let v = lum[y * w + x]
                s += v; if v <= 1e-5 { z += 1 }
                d += min(clip, abs(lum[y * w + x + 1] - v))
                k += 1; x += stepX
            }
            return (s / k, z / k, d / k)
        }
        func colScore(_ x: Int) -> (mean: Float, zeros: Float, noise: Float) {
            var s: Float = 0, z: Float = 0, k: Float = 0, d: Float = 0
            var y = 0
            while y < h - 1 {
                let v = lum[y * w + x]
                s += v; if v <= 1e-5 { z += 1 }
                d += min(clip, abs(lum[(y + 1) * w + x] - v))
                k += 1; y += stepY
            }
            return (s / k, z / k, d / k)
        }
        // Compare each edge with the area just inside it (150–300 px in), not with the whole image:
        // a bright nebula in the middle would otherwise make a noisy edge in a dark corner look normal.
        func edge(_ limit: Int, _ score: (Int) -> (mean: Float, zeros: Float, noise: Float)) -> Int {
            let refs = stride(from: 150, to: min(300, limit), by: 5).map { score($0) }
            guard !refs.isEmpty else { return 0 }
            let refMean = refs.map(\.mean).sorted()[refs.count / 2]
            let refNoise = refs.map(\.noise).sorted()[refs.count / 2]
            var last = 0, streak = 0, i = 0
            while i < limit {
                let s = score(i)
                let good = s.zeros < 0.01 && s.mean > 0.6 * refMean && s.noise < 1.12 * refNoise
                if good { streak += 1; if streak >= 8 { break } } else { last = i + 1; streak = 0 }
                i += 1
            }
            return last
        }

        let limitY = h / 4, limitX = w / 4
        return (edge(limitY) { rowScore($0) }, edge(limitY) { rowScore(h - 1 - $0) },
                edge(limitX) { colScore($0) }, edge(limitX) { colScore(w - 1 - $0) })
    }

    /// Finds bands along an edge where the brightness jumps (stacking bands), as opposed to a smooth sky
    /// gradient. Uses a star-free trimmed mean per row/column and channel, then looks for sharp steps.
    /// Returns how many rows/columns from that edge the last step lies.
    static func levelStep(_ img: AstroImage, horizontal: Bool, fromEnd: Bool) -> Int {
        let w = img.width, h = img.height, n = img.planeSize
        let length = horizontal ? h : w          // number of lines from this edge
        let span = horizontal ? w : h            // pixels along one line
        let lines = min(360, length / 3)
        guard lines >= 300 else { return 0 }
        let win = 6

        // p[i][c] = trimmed mean (10–60 %) of line i in channel c
        var p = [[Float]](repeating: [Float](repeating: 0, count: img.channels), count: lines)
        img.pixels.withUnsafeBufferPointer { px in
            var buf: [Float] = []
            buf.reserveCapacity(span / 2 + 1)
            for i in 0..<lines {
                let line = fromEnd ? length - 1 - i : i
                for c in 0..<img.channels {
                    buf.removeAll(keepingCapacity: true)
                    var j = 0
                    while j < span {
                        let idx = horizontal ? c * n + line * w + j : c * n + j * w + line
                        buf.append(px[idx])
                        j += 2
                    }
                    buf.sort()
                    let a = buf.count / 10, b = max(a + 1, buf.count * 6 / 10)
                    var sum: Float = 0
                    for k in a..<b { sum += buf[k] }
                    p[i][c] = sum / Float(b - a)
                }
            }
        }

        // step[i][c] = |mean of the `win` lines before i − mean of the `win` lines from i|
        // (the window after i must stay within the lines measured: 300…305 of them for images 900–917 px)
        let maxI = min(300, lines - win)
        var steps = [[Float]](repeating: [Float](repeating: 0, count: img.channels), count: maxI)
        for i in 1..<maxI {
            let lo = max(0, i - win)
            for c in 0..<img.channels {
                var a: Float = 0, b: Float = 0
                for k in lo..<i { a += p[k][c] }
                for k in i..<(i + win) { b += p[k][c] }
                steps[i][c] = abs(a / Float(i - lo) - b / Float(win))
            }
        }
        // Typical step size well inside the image = the noise of this measurement.
        var noise = [Float](repeating: 0, count: img.channels)
        for c in 0..<img.channels {
            let ref = (150..<min(290, maxI)).map { steps[$0][c] }.sorted()
            noise[c] = max(1e-9, ref[ref.count / 2] * 1.4826)
        }
        var last = 0
        for i in 1..<min(200, maxI) {
            for c in 0..<img.channels where steps[i][c] > 5 * noise[c] {
                last = i
                break
            }
        }
        return last
    }

    static func union(_ a: CropRect, _ b: CropRect) -> CropRect {
        CropRect(left: max(a.left, b.left), top: max(a.top, b.top),
                 right: max(a.right, b.right), bottom: max(a.bottom, b.bottom))
    }

    static func apply(_ img: AstroImage, _ r: CropRect) -> AstroImage {
        let nw = max(1, img.width - r.left - r.right)
        let nh = max(1, img.height - r.top - r.bottom)
        var out = AstroImage(width: nw, height: nh, channels: img.channels)
        out.header = img.header
        let n = img.planeSize, nn = nw * nh
        img.pixels.withUnsafeBufferPointer { src in
            out.pixels.withUnsafeMutableBufferPointer { dst in
                for c in 0..<img.channels {
                    for y in 0..<nh {
                        let s = c * n + (y + r.top) * img.width + r.left
                        let d = c * nn + y * nw
                        for x in 0..<nw { dst[d + x] = src[s + x] }
                    }
                }
            }
        }
        return out
    }
}

// MARK: - Channel math

enum ChannelMath {
    /// a·wa + b·wb, element-wise.
    static func blend(_ a: [Float], _ wa: Float, _ b: [Float], _ wb: Float) -> [Float] {
        precondition(a.count == b.count)
        var out = [Float](repeating: 0, count: a.count)
        var wa = wa, wb = wb
        a.withUnsafeBufferPointer { pa in
            b.withUnsafeBufferPointer { pb in
                out.withUnsafeMutableBufferPointer { po in
                    // out = a*wa; out = b*wb + out
                    vDSP_vsmul(pa.baseAddress!, 1, &wa, po.baseAddress!, 1, vDSP_Length(a.count))
                    vDSP_vsma(pb.baseAddress!, 1, &wb, po.baseAddress!, 1, po.baseAddress!, 1, vDSP_Length(a.count))
                }
            }
        }
        return out
    }

    /// Stars-only image: original minus starless, clipped at zero.
    static func difference(_ a: AstroImage, _ b: AstroImage) -> AstroImage {
        var out = a
        out.pixels.withUnsafeMutableBufferPointer { po in
            b.pixels.withUnsafeBufferPointer { pb in
                for i in 0..<min(po.count, pb.count) { po[i] = max(0, po[i] - pb[i]) }
            }
        }
        return out
    }
}

// MARK: - Gaussian blur (separable, vImage)

enum Blur {
    static func gaussian(_ plane: inout [Float], width: Int, height: Int, sigma: Float, gpu: Bool = true) {
        guard sigma > 0.3 else { return }
        // wide blurs on the graphics chip (same result, far faster); the processor when it cannot
        if gpu, sigma >= GPU.minSigma, GPU.gaussian(&plane, width: width, height: height, sigma: sigma) { return }
        let radius = max(1, Int((sigma * 3).rounded(.up)))
        let size = radius * 2 + 1
        var kernel = (0..<size).map { i -> Float in
            let x = Float(i - radius)
            return exp(-(x * x) / (2 * sigma * sigma))
        }
        let sum = kernel.reduce(0, +)
        for i in 0..<size { kernel[i] /= sum }
        var tmp = [Float](repeating: 0, count: plane.count)
        plane.withUnsafeMutableBufferPointer { p in
            tmp.withUnsafeMutableBufferPointer { t in
                var src = vImage_Buffer(data: p.baseAddress, height: vImagePixelCount(height),
                                        width: vImagePixelCount(width), rowBytes: width * 4)
                var mid = vImage_Buffer(data: t.baseAddress, height: vImagePixelCount(height),
                                        width: vImagePixelCount(width), rowBytes: width * 4)
                let flags = vImage_Flags(kvImageEdgeExtend)
                // Horizontal pass (1 × size), then vertical pass (size × 1).
                _ = vImageConvolve_PlanarF(&src, &mid, nil, 0, 0, kernel, 1, UInt32(size), 0, flags)
                _ = vImageConvolve_PlanarF(&mid, &src, nil, 0, 0, kernel, UInt32(size), 1, 0, flags)
            }
        }
    }
}

// MARK: - LRGB combination (CIE L*a*b*, like PixInsight's LRGBCombination)

enum LRGB {
    struct Params: Equatable, Codable {
        /// Replace the lightness with the H channel (Cuiv: L = H).
        var useLuminance = true
        /// Smooth the color (a*, b*) channels.
        var chrominanceNoiseReduction = true
        /// Blur size for chrominance noise reduction, in pixels.
        var chromaSigma: Double = 1.5
        /// How colours that the new lightness pushes out of range are handled.
        var protection: ColorProtection = .soft
        var knee: Double = 0.8

        init() {}
        private enum CodingKeys: String, CodingKey { case useLuminance, chrominanceNoiseReduction, chromaSigma, protection, knee }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func v<T: Decodable>(_ k: CodingKeys, _ d: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? d }
            let d = Params()
            useLuminance = v(.useLuminance, d.useLuminance)
            chrominanceNoiseReduction = v(.chrominanceNoiseReduction, d.chrominanceNoiseReduction)
            chromaSigma = v(.chromaSigma, d.chromaSigma)
            protection = v(.protection, d.protection)
            knee = v(.knee, d.knee)
        }
    }

    private static let gamma: Float = 2.2
    // sRGB (D65) matrices
    private static let toXYZ: [Float] = [0.4124, 0.3576, 0.1805,
                                         0.2126, 0.7152, 0.0722,
                                         0.0193, 0.1192, 0.9505]
    private static let fromXYZ: [Float] = [3.2406, -1.5372, -0.4986,
                                           -0.9689, 1.8758, 0.0415,
                                           0.0557, -0.2040, 1.0570]
    private static let white: (Float, Float, Float) = (0.95047, 1.0, 1.08883)

    @inline(__always) private static func f(_ t: Float) -> Float {
        t > 0.008856 ? cbrt(t) : (7.787 * t + 16.0 / 116.0)
    }
    @inline(__always) private static func finv(_ t: Float) -> Float {
        let t3 = t * t * t
        return t3 > 0.008856 ? t3 : (t - 16.0 / 116.0) / 7.787
    }

    /// Combines R, G, B planes (and optional luminance) into an RGB image.
    static func combine(r: [Float], g: [Float], b: [Float], luminance: [Float]?,
                        width: Int, height: Int, params: Params) -> AstroImage {
        let n = width * height
        var L = [Float](repeating: 0, count: n)
        var A = [Float](repeating: 0, count: n)
        var B = [Float](repeating: 0, count: n)
        let m = toXYZ
        let (xw, yw, zw) = white
        let lumArr = luminance ?? [Float]()
        let hasLum = luminance != nil
        lumArr.withUnsafeBufferPointer { lub in
        r.withUnsafeBufferPointer { rb in
        g.withUnsafeBufferPointer { gb in
        b.withUnsafeBufferPointer { bb in
        L.withUnsafeMutableBufferPointer { lb in
        A.withUnsafeMutableBufferPointer { ab in
        B.withUnsafeMutableBufferPointer { bb2 in
            guard let rp = rb.baseAddress, let gp = gb.baseAddress, let bp = bb.baseAddress,
                  let pl = lb.baseAddress, let pa = ab.baseAddress, let pb = bb2.baseAddress else { return }
            let lumPtr: UnsafePointer<Float>? = hasLum ? lub.baseAddress : nil
            let pieces = Par.parts(for: n)
            DispatchQueue.concurrentPerform(iterations: pieces) { part in
                let s = part * n / pieces, e = (part + 1) * n / pieces
                for i in s..<e {
                    let rl = pow(max(0, rp[i]), gamma)
                    let gl = pow(max(0, gp[i]), gamma)
                    let bl = pow(max(0, bp[i]), gamma)
                    let x = (m[0] * rl + m[1] * gl + m[2] * bl) / xw
                    let y = (m[3] * rl + m[4] * gl + m[5] * bl) / yw
                    let z = (m[6] * rl + m[7] * gl + m[8] * bl) / zw
                    let fx = f(x), fy = f(y), fz = f(z)
                    var lightness = 116 * fy - 16
                    if let lp = lumPtr {
                        let yl = pow(max(0, lp[i]), gamma)
                        lightness = 116 * f(yl) - 16
                    }
                    pl[i] = lightness
                    pa[i] = 500 * (fx - fy)
                    pb[i] = 200 * (fy - fz)
                }
            }
        }
        }
        }
        }
        }
        }
        }
        if params.chrominanceNoiseReduction {
            Blur.gaussian(&A, width: width, height: height, sigma: Float(params.chromaSigma))
            Blur.gaussian(&B, width: width, height: height, sigma: Float(params.chromaSigma))
        }
        var out = AstroImage(width: width, height: height, channels: 3)
        let Lc = L, Ac = A, Bc = B
        let prot = params.protection, knee = Float(params.knee)
        out.pixels.withUnsafeMutableBufferPointer { obuf in
        Lc.withUnsafeBufferPointer { lbuf in
        Ac.withUnsafeBufferPointer { abuf in
        Bc.withUnsafeBufferPointer { bbuf in
            guard let po = obuf.baseAddress, let lp = lbuf.baseAddress,
                  let ap = abuf.baseAddress, let bp = bbuf.baseAddress else { return }
            let pieces = Par.parts(for: n)
            DispatchQueue.concurrentPerform(iterations: pieces) { part in
                let s = part * n / pieces, e = (part + 1) * n / pieces
                for i in s..<e {
                    let c = ColorMath.rgb(lp[i], ap[i], bp[i], gamma: true, protection: prot, knee: knee)
                    po[i] = c.0
                    po[n + i] = c.1
                    po[2 * n + i] = c.2
                }
            }
        }
        }
        }
        }
        return out
    }
}

// MARK: - Colour tools (broadband)

/// Green cast removal.
enum GreenRemoval: String, CaseIterable, Identifiable, Codable {
    case automatic = "Automatic"
    case always = "Always"
    case off = "Off"
    var id: String { rawValue }
}

enum ColourTools {
    /// Multiplies the channels (colour calibration).
    static func scale(_ img: AstroImage, _ f: [Float]) -> AstroImage {
        var out = img
        let n = img.planeSize
        out.pixels.withUnsafeMutableBufferPointer { b in
            guard let p = b.baseAddress else { return }
            for c in 0..<min(img.channels, f.count) where f[c] != 1 {
                let k = f[c]
                Par.ranges(n) { r in for i in r { p[c * n + i] *= k } }
            }
        }
        return out
    }

    /// Star-only detail of a channel: the pixel minus its surroundings (smooth nebulosity drops out).
    private static func highPass(_ plane: [Float], _ w: Int, _ h: Int) -> [Float] {
        let blur = Filters.boxBlur(plane, width: w, height: h, radius: 6, weight: 1 / 13)
        var out = plane
        for i in 0..<out.count { out[i] -= blur[i] }
        return out
    }

    /// White balance without a catalogue: the average bright, unsaturated star becomes white.
    /// Returns factors for R, G, B (G = 1).
    static func fieldWhiteBalance(_ img: AstroImage) -> [Float] {
        guard img.channels >= 3 else { return [1, 1, 1] }
        let small = Preview.downsample(img, maxSide: 2000)
        let w = small.width, h = small.height
        let hp = (0..<3).map { highPass(small.plane($0), w, h) }
        let n = w * h
        var L = [Float](repeating: 0, count: n)
        for i in 0..<n { L[i] = hp[0][i] + hp[1][i] + hp[2][i] }
        var sample = L
        let thr = Quantile.select(&sample, 0.997)
        var s0: Double = 0, s1: Double = 0, s2: Double = 0
        for i in 0..<n where L[i] > thr && max(small.pixels[i], small.pixels[n + i], small.pixels[2 * n + i]) < 0.8 {
            s0 += Double(max(0, hp[0][i])); s1 += Double(max(0, hp[1][i])); s2 += Double(max(0, hp[2][i]))
        }
        guard s0 > 0, s1 > 0, s2 > 0 else { return [1, 1, 1] }
        return [Float(s1 / s0), 1, Float(s1 / s2)]
    }

    /// How much greener than red and blue the background and nebulosity are (0 = none). Light pollution,
    /// a colour camera's twice as many green pixels and most emission nebulae leave no real green there,
    /// so an excess is a cast.
    static func greenExcess(_ img: AstroImage) -> Float {
        guard img.channels >= 3 else { return 0 }
        let n = img.planeSize
        let step = max(1, n / 200_000)
        var ex: [Float] = []
        var lv: [Float] = []
        var i = 0
        while i < n {
            let r = img.pixels[i], g = img.pixels[n + i], b = img.pixels[2 * n + i]
            let m = (r + b) / 2
            ex.append(g - m)
            lv.append(max(1e-6, (r + g + b) / 3))
            i += step
        }
        var e = ex, l = lv
        let medE = Quantile.select(&e, 0.5), medL = Quantile.select(&l, 0.5)
        return max(0, medE / medL)
    }

    /// SCNR, average neutral: green is limited to the average of red and blue (amount 0…1).
    static func scnr(_ img: AstroImage, amount: Float = 1) -> AstroImage {
        guard img.channels >= 3 else { return img }
        var out = img
        let n = img.planeSize
        out.pixels.withUnsafeMutableBufferPointer { b in
            guard let p = b.baseAddress else { return }
            Par.ranges(n) { r in
                for i in r {
                    let m = (p[i] + p[2 * n + i]) / 2
                    let g = p[n + i]
                    if g > m { p[n + i] = g - amount * (g - m) }
                }
            }
        }
        return out
    }

    /// Hα into the red channel (HaRGB). The continuum in the Hα image (the starlight that passes its
    /// filter, measured on the stars, where there is no line emission) is subtracted, leaving pure Hα
    /// emission; that is added to red at its strength in the red channel (narrow/broad bandwidth),
    /// times `strength`. Both images linear, the same size. Returns the image and the continuum factor.
    static func haBlend(rgb: AstroImage, ha: AstroImage, strength: Float,
                        narrowWidth: Float = 13, redWidth: Float = 100) -> (AstroImage, Float) {
        guard rgb.channels >= 3, rgb.width == ha.width, rgb.height == ha.height else { return (rgb, 0) }
        let n = rgb.planeSize
        let R = rgb.plane(0), H = ha.plane(0)
        // continuum factor from the stars: Hα star flux / red star flux (high-pass removes nebulosity)
        let w = rgb.width, h = rgb.height
        let rh = highPass(R, w, h), hh = highPass(H, w, h)
        var s = rh
        let thr = Quantile.select(&s, 0.998)
        var ratios: [Float] = []
        for i in 0..<n where rh[i] > thr && R[i] < 0.8 && H[i] < 0.8 && hh[i] > 0 { ratios.append(hh[i] / rh[i]) }
        var c: Float = narrowWidth / redWidth
        if ratios.count >= 20 { c = Quantile.select(&ratios, 0.5) }
        // backgrounds, so only signal is moved
        var rs = R, hs = H
        let bgR = Quantile.select(&rs, 0.5), bgH = Quantile.select(&hs, 0.5)
        // Hα emission as it appears in the red channel: (H − c·R) × (narrow / broad) / c
        let k = strength * (narrowWidth / redWidth) / max(1e-4, c)
        var out = rgb
        out.pixels.withUnsafeMutableBufferPointer { b in
            guard let p = b.baseAddress else { return }
            Par.ranges(n) { r in
                for i in r {
                    let line = max(0, (H[i] - bgH) - c * (R[i] - bgR))
                    p[i] = R[i] + k * line
                }
            }
        }
        return (out, c)
    }
}

// MARK: - Background contrast

/// Extra contrast right at the sky level, after the stretch: an arcsinh curve centred on the sky,
/// steepest there and flatter towards black and white. Faint glow just above the sky and dark dust just
/// below it are pulled apart (large dark nebulae, IFN), while stars and bright nebula are barely changed.
/// The black point stays at 0 and white at 1.
enum BackgroundContrast {
    static func k(_ strength: Double) -> Double { 30 * max(0, min(1, strength)) }

    static func forward(_ y: Double, sky B: Double, k: Double) -> Double {
        guard k > 0.01 else { return y }
        let g0 = asinh(-k * B), g1 = asinh(k * (1 - B))
        return (asinh(k * (y - B)) - g0) / (g1 - g0)
    }

    static func inverse(_ t: Double, sky B: Double, k: Double) -> Double {
        guard k > 0.01 else { return t }
        let g0 = asinh(-k * B), g1 = asinh(k * (1 - B))
        return B + sinh(t * (g1 - g0) + g0) / k
    }

    private static func table(sky: Float, k: Double, inverse inv: Bool) -> [Float] {
        let B = Double(max(0.01, min(0.6, sky)))
        return (0...65536).map { (j: Int) -> Float in
            let y = Double(j) / 65536
            return Float(max(0, min(1, inv ? inverse(y, sky: B, k: k) : forward(y, sky: B, k: k))))
        }
    }

    @inline(__always)
    private static func look(_ lut: [Float], _ x: Float) -> Float {
        let f = max(0, min(65536, x * 65536))
        let i = min(65535, Int(f))
        return lut[i] + (lut[i + 1] - lut[i]) * (f - Float(i))
    }

    /// Per channel (lines, or linked channels), each around its own sky level.
    static func apply(_ img: AstroImage, sky: [Float], strength: Double, inverse inv: Bool = false) -> AstroImage {
        let kk = k(strength)
        guard kk > 0.01, !sky.isEmpty else { return img }
        var out = img
        let n = img.planeSize
        for c in 0..<img.channels {
            let lut = table(sky: sky[min(c, sky.count - 1)], k: kk, inverse: inv)
            out.pixels.withUnsafeMutableBufferPointer { b in
                guard let p = b.baseAddress else { return }
                Par.ranges(n) { r in for i in r { p[c * n + i] = look(lut, p[c * n + i]) } }
            }
        }
        return out
    }

    /// Colour kept: the brightness (weighted R, G, B) is curved around the sky and R, G and B of each
    /// pixel are scaled together.
    static func applyColour(_ img: AstroImage, sky: Float, strength: Double, weights w: (Float, Float, Float),
                            inverse inv: Bool = false) -> AstroImage {
        let kk = k(strength)
        guard kk > 0.01, img.channels >= 3 else { return apply(img, sky: [sky], strength: strength, inverse: inv) }
        let lut = table(sky: sky, k: kk, inverse: inv)
        var out = img
        let n = img.planeSize
        out.pixels.withUnsafeMutableBufferPointer { b in
            guard let p = b.baseAddress else { return }
            Par.ranges(n) { r in
                for i in r {
                    let L = w.0 * p[i] + w.1 * p[n + i] + w.2 * p[2 * n + i]
                    guard L > 1e-6 else { continue }
                    var f = look(lut, min(1, L)) / L
                    let top = max(p[i], p[n + i], p[2 * n + i]) * f
                    if top > 1 { f /= top }
                    p[i] *= f; p[n + i] *= f; p[2 * n + i] *= f
                }
            }
        }
        return out
    }
}

// MARK: - HyperMetric stretch (broadband colour)

/// How R, G and B are weighed into the brightness that is stretched.
enum LumWeights: String, CaseIterable, Identifiable, Codable {
    // VeraLux's sensor profiles (weights as in VeraLux HyperMetric Stretch)
    case natural = "Natural (Rec. 709)"
    case imx571 = "Sony IMX571 (ASI2600/QHY268)"
    case imx455 = "Sony IMX455 (ASI6200/QHY600)"
    case imx410 = "Sony IMX410 (ASI2400)"
    case imx269 = "Sony IMX269 (Altair/ToupTek)"
    case imx294 = "Sony IMX294 (ASI294)"
    case imx533 = "Sony IMX533 (ASI533)"
    case imx676 = "Sony IMX676 (ASI676)"
    case imx585 = "Sony IMX585 (ASI585)"
    case imx662 = "Sony IMX662 (ASI662)"
    case imx678 = "Sony IMX678 (ASI678)"
    case imx462 = "Sony IMX462 (ASI462)"
    case imx715 = "Sony IMX715 (ASI715)"
    case imx482 = "Sony IMX482 (ASI482)"
    case imx183 = "Sony IMX183 (ASI183)"
    case imx178 = "Sony IMX178 (ASI178)"
    case imx224 = "Sony IMX224 (ASI224)"
    case canonModern = "Canon EOS (Modern)"
    case canonLegacy = "Canon EOS (Legacy)"
    case nikonModern = "Nikon DSLR (Modern)"
    case nikonLegacy = "Nikon DSLR (Legacy)"
    case fujiXT5 = "Fujifilm X-Trans 5 HR"
    case mn34230 = "Panasonic MN34230 (ASI1600)"
    case seestarS50 = "ZWO Seestar S50"
    case seestarS30 = "ZWO Seestar S30"
    case hoo = "Narrowband HOO"
    case sho = "Narrowband SHO"
    // Nebulist's earlier generic profiles (kept so saved projects still open)
    case sensor = "Colour sensor (Sony IMX, typical)"
    case dslr = "DSLR / mirrorless (typical)"
    case monoRGB = "Mono camera with RGB filters"
    case equal = "Equal (R = G = B)"
    case custom = "Custom…"
    var id: String { rawValue }
    /// For the closed menu button (the menu lists the full names).
    var short: String {
        switch self {
        case .natural: return "Rec. 709"
        case .sensor: return LS("Colour sensor")
        case .dslr: return "DSLR"
        case .monoRGB: return "Mono + RGB"
        case .equal: return "Equal"
        case .custom: return "Custom"
        case .hoo: return "HOO"
        case .sho: return "SHO"
        default: return rawValue.components(separatedBy: " (").first ?? rawValue
        }
    }
    var weights: (Float, Float, Float) {
        switch self {
        case .natural, .custom: return (0.2126, 0.7152, 0.0722)
        case .imx571: return (0.2944, 0.5021, 0.2035)
        case .imx455: return (0.2987, 0.5001, 0.2013)
        case .imx410: return (0.3015, 0.5050, 0.1935)
        case .imx269: return (0.3040, 0.5010, 0.1950)
        case .imx294: return (0.3068, 0.5008, 0.1925)
        case .imx533: return (0.2910, 0.5072, 0.2018)
        case .imx676: return (0.2880, 0.5100, 0.2020)
        case .imx585: return (0.3431, 0.4822, 0.1747)
        case .imx662: return (0.3430, 0.4821, 0.1749)
        case .imx678: return (0.3426, 0.4825, 0.1750)
        case .imx462, .seestarS50: return (0.3333, 0.4866, 0.1801)
        case .imx715: return (0.3410, 0.4840, 0.1750)
        case .imx482: return (0.3150, 0.4950, 0.1900)
        case .imx183: return (0.2967, 0.4983, 0.2050)
        case .imx178: return (0.2346, 0.5206, 0.2448)
        case .imx224: return (0.3402, 0.4765, 0.1833)
        case .canonModern: return (0.2600, 0.5200, 0.2200)
        case .canonLegacy: return (0.2450, 0.5350, 0.2200)
        case .nikonModern: return (0.2650, 0.5100, 0.2250)
        case .nikonLegacy: return (0.2500, 0.5300, 0.2200)
        case .fujiXT5: return (0.2800, 0.5100, 0.2100)
        case .mn34230: return (0.2650, 0.5250, 0.2100)
        case .seestarS30: return (0.2928, 0.5053, 0.2019)
        case .hoo: return (0.5000, 0.2500, 0.2500)
        case .sho: return (0.3333, 0.3400, 0.3267)
        case .sensor: return (0.30, 0.50, 0.20)
        case .dslr: return (0.25, 0.60, 0.15)
        case .monoRGB: return (0.33, 0.37, 0.30)
        case .equal: return (1.0 / 3, 1.0 / 3, 1.0 / 3)
        }
    }
}

/// VeraLux HyperMetric Stretch (Riccardo Paterniti, GPL-3.0; engine v1.5, as in Siril's script and its
/// PixInsight port), reimplemented step by step so Nebulist gives the same result as Siril:
/// 1. one anchor (black point) for all channels, from the luminance histogram (Adaptive anchor) or the
///    0.5 % point of the darkest channel (statistical);
/// 2. the luminance (sensor-profile weights of R, G, B above the anchor) is stretched with
///    asinh(D·x + b), D = 10^LogD, b = Protect b;
/// 3. colour is rebuilt from each pixel's ratios R:G:B, converging towards white as it gets bright
///    (Colour convergence); Colour grip and Shadow convergence blend towards a stretch per channel;
/// 4. Ready-to-use: the result is expanded so the sky floor (median − 2.7 σ) goes near black and the
///    99th percentile to 0.98, a midtones curve puts the sky at the target background, and a soft
///    clip rounds off the top. Scientific: an optional linear expansion instead.
/// Every step can be undone (`invert`), which the Star composer needs to get the linear stars.
enum HyperMetric {
    struct Plan {
        var channels: Int
        var legacyRGB = false
        /// The common black point (anchor).
        var anchor: Float
        var weights: (Float, Float, Float)
        var D: Double
        var b: Double
        var logD: Double
        /// Colour convergence (the power with which bright pixels go to white).
        var convergence: Float
        var grip: Float
        var shadow: Float
        var readyToUse: Bool
        /// Scientific: linear expansion (0…1) and the stretched-luminance range it spreads out.
        var expansion: Float = 0
        var expLow: Float = 0
        var expHigh: Float = 1
        /// Ready-to-use: the output scaling and the midtones curve (nil: not needed).
        var floor: Float = 0
        var scale: Float = 1
        var mtf: Float? = nil
        /// The anchored luminance median of the linear image and where the sky ends up.
        var skyLinear: Float = 0
        var background: Float = 0
        /// Background contrast (Nebulist, 0 = off), applied after the stretch.
        var bgContrast: Double = 0
        /// asinh(b) and the curve's normalisation (set by `plan`).
        var t2: Double = 0
        var norm: Double = 1
        /// The curve as a table over √x (dense where it is steep), and x^convergence over 0…1.
        var curveTable: [Float] = []
        var convTable: [Float] = []

        /// The midtones value that maps the linear sky to the same level (for the Star composer).
        var equivalentM: Float {
            let x = max(1e-7, skyLinear), y = max(1e-4, min(0.9999, background))
            return x * (1 - y) / max(1e-12, x - 2 * x * y + y)
        }
    }

    static let veraLuxSolverHistory = "Nebulist HyperMetric automatic Log D: VeraLux solver"
    static let weightedRGBHistory = "Nebulist HyperMetric RGB reconstruction: weighted luminance"
    static let pedestal: Float = 0.001          // Ready-to-use output pedestal
    static let ceilingRTU: Float = 0.98         // soft-clip threshold and the 99th percentile's level

    // MARK: Plan

    static func plan(_ img: AstroImage, params p: Stretch.Params, legacyRGB: Bool = false, legacySolver: Bool = false) -> Plan {
        let ch = img.channels
        let n = img.planeSize
        let w: (Float, Float, Float) = ch >= 3 ? p.weights : (1, 0, 0)
        // what only depends on the image (not on the sliders) comes from the cache when it was measured before
        let basis = self.basis(img, p, w)
        let anchor = basis.anchor, sky = basis.sky
        let b = max(0.1, p.protectB)
        let stride = max(1, n / 1_000_000)
        let target = max(0.05, min(0.5, p.hmsTargetBackground))
        let logD: Double
        if !p.scientific && p.autoLogD {
            logD = legacySolver
                ? solveLogD(median: Double(sky), target: target, b: b)
                : autoLogD(img, params: p, weights: w, target: target, b: b)
        } else {
            logD = max(0, min(7, p.logD))
        }
        // colour grip and shadow convergence: Ready-to-use from the colour strategy (−100…100)
        var grip: Float, shadow: Float
        if p.scientific {
            grip = Float(max(0, min(1, p.colorGrip)))
            shadow = Float(max(0, min(3, p.shadowConvergence)))
        } else {
            let v = max(-100, min(100, (p.colorStrategy * 100).rounded()))
            if v < 0 { shadow = Float(abs(v) / 100 * 3); grip = 1 } else { grip = Float(1 - v / 100 * 0.6); shadow = 0 }
        }
        var pl = Plan(channels: ch, anchor: anchor, weights: w, D: max(0.1, pow(10, logD)),
                      b: b, logD: logD, convergence: Float(max(1, min(10, p.colorConvergence))),
                      grip: grip, shadow: shadow, readyToUse: !p.scientific)
        pl.legacyRGB = legacyRGB
        pl.t2 = asinh(b)
        pl.norm = max(1e-6, asinh(pl.D + b) - pl.t2)
        let snapCurve = pl
        pl.curveTable = (0...tableSize).map { (k: Int) -> Float in
            let u = Float(k) / Float(tableSize)
            return hyperExact(snapCurve, u * u)
        }
        let cv = pl.convergence
        pl.convTable = (0...tableSize).map { (k: Int) -> Float in pow(Float(k) / Float(tableSize), cv) }
        pl.skyLinear = sky
        pl.bgContrast = p.bgContrast

        if p.scientific {
            let e = Float(max(0, min(1, p.hmsExpansion)))
            if e > 0.001 {
                // the stretched luminance's range: 0.001 % … 99.999 % (or its true maximum if that is a
                // real bright object rather than a hot pixel)
                var ls: [Float] = []
                ls.reserveCapacity(n / stride + 1)
                var j = 0
                while j < n { ls.append(lumStretch(pl, anchoredLum(img, j, n, anchor, w))); j += stride }
                ls.sort()
                let snap = pl
                let (mx, real) = smartMax(img.width, img.height) { lumStretch(snap, anchoredLum(img, $0, n, anchor, w)) }
                let lo = quantileSorted(ls, 0.00001)
                let hi = real ? mx : quantileSorted(ls, 0.99999)
                if hi > lo { pl.expansion = e; pl.expLow = lo; pl.expHigh = hi }
            }
            pl.background = clamp01(lumStretch(pl, sky) * 0.995 + 0.005)
            return pl
        }

        // Ready-to-use: measure the reconstructed colour image before the output scaling
        let sStride = max(1, n / 500_000)
        var lumOut: [Float] = []
        var chanOut: [[Float]] = Array(repeating: [], count: min(ch, 3))
        var k = 0
        while k < n {
            let o = forwardCore(pl, img, k, n)
            lumOut.append(ch >= 3 ? w.0 * o.0 + w.1 * o.1 + w.2 * o.2 : o.0)
            chanOut[0].append(o.0)
            if ch >= 3 { chanOut[1].append(o.1); chanOut[2].append(o.2) }
            k += sStride
        }
        let medL = median(lumOut)
        let meanL = lumOut.reduce(0, +) / Float(max(1, lumOut.count))
        let stdL = (lumOut.reduce(Float(0)) { $0 + ($1 - meanL) * ($1 - meanL) } / Float(max(1, lumOut.count))).squareRoot()
        let snap = pl
        // minimum and maximum of the output brightness in one pass over the image
        let (minL, absMaxRaw, real) = extremes(img.width, img.height) { idx -> Float in
            let o = forwardCore(snap, img, idx, n)
            return ch >= 3 ? w.0 * o.0 + w.1 * o.1 + w.2 * o.2 : o.0
        }
        let floor = max(minL, medL - 2.7 * stdL)
        var softCeil: Float = 0
        for var c in chanOut where !c.isEmpty { c.sort(); softCeil = max(softCeil, quantileSorted(c, 0.99)) }
        softCeil = max(floor + 1e-6, min(softCeil, 1))
        let absMax = absMaxRaw <= softCeil ? softCeil + 1e-6 : absMaxRaw
        let scaleContrast = (ceilingRTU - pedestal) / (softCeil - floor + 1e-9)
        let scale = real ? min(scaleContrast, (1 - pedestal) / (absMax - floor + 1e-9)) : scaleContrast
        pl.floor = floor
        pl.scale = scale
        // where the sky is after scaling, and the midtones curve that brings it to the target
        var after: [Float] = []
        after.reserveCapacity(lumOut.count)
        for j in 0..<lumOut.count {
            let s0 = max(0, min(1, (chanOut[0][j] - floor) * scale + pedestal))
            if ch >= 3 {
                let s1 = max(0, min(1, (chanOut[1][j] - floor) * scale + pedestal))
                let s2 = max(0, min(1, (chanOut[2][j] - floor) * scale + pedestal))
                after.append(w.0 * s0 + w.1 * s1 + w.2 * s2)
            } else {
                after.append(s0)
            }
        }
        let bg = median(after)
        let tb = Float(target)
        if bg > 0, bg < 1, abs(bg - tb) > 1e-3 {
            pl.mtf = (bg * (tb - 1)) / (bg * (2 * tb - 1) - tb)
        }
        pl.background = pl.mtf.map { Stretch.mtf($0, bg) } ?? bg
        return pl
    }

    /// Log D that puts the anchored luminance's median at the target (VeraLux's "Calculate").
    static func solveLogD(median m: Double, target: Double, b: Double) -> Double {
        guard m > 1e-9 else { return 2 }
        var lo = 0.0, hi = 7.0, mid = 2.0
        let t2 = asinh(b)
        for _ in 0..<40 {
            mid = (lo + hi) / 2
            let d = pow(10, mid)
            let norm = max(1e-6, asinh(d + b) - t2)
            let v = (asinh(d * m + b) - t2) / norm
            if abs(v - target) < 1e-4 { return mid }
            if v < target { lo = mid } else { hi = mid }
        }
        return mid
    }

    /// Auto-calculated Log D for the current settings (the Scientific button).
    static func autoLogD(_ img: AstroImage, params: Stretch.Params) -> Double {
        let w: (Float, Float, Float) = img.channels >= 3 ? params.weights : (1, 0, 0)
        return autoLogD(img, params: params, weights: w,
                        target: max(0.05, min(0.5, params.hmsTargetBackground)), b: max(0.1, params.protectB))
    }

    private static func autoLogD(_ img: AstroImage, params: Stretch.Params, weights: (Float, Float, Float),
                                 target: Double, b: Double) -> Double {
        let n = img.planeSize, channels = min(img.channels, 3)
        let step = max(1, n / 100_000)
        let sampleCount = (n + step - 1) / step
        var sample = AstroImage(width: sampleCount, height: 1, channels: channels)
        for channel in 0..<channels {
            for j in 0..<sampleCount {
                sample.pixels[channel * sampleCount + j] = clamp01(img.pixels[channel * n + j * step])
            }
        }
        let anchor = params.autoBlack ? adaptiveAnchor(sample, weights) : statisticalAnchor(sample)
        var valid: [Float] = []
        valid.reserveCapacity(sampleCount)
        for j in 0..<sampleCount {
            let value = anchoredLum(sample, j, sampleCount, anchor, weights)
            if value > 1e-7 { valid.append(value) }
        }
        guard !valid.isEmpty else { return 2 }
        valid.sort()
        let sky = Double(quantileSorted(valid, 0.5))
        var starPressure = 0.0
        if valid.count >= 100 {
            let p999 = quantileSorted(valid, 0.999)
            let p9999 = quantileSorted(valid, 0.9999)
            let tailFraction = Double(valid.count - (valid.lastIndex { $0 <= p999 } ?? -1) - 1) / Double(valid.count)
            starPressure = 0.7 * (max(1, min(5, Double(p9999) / (Double(p999) + 1e-9))) - 1) / 4
                + 0.3 * min(1, tailFraction * 200)
        }
        var solverTarget = target
        var logD = 2.0
        let t2 = asinh(b)
        for _ in 0..<15 {
            logD = solveLogD(median: sky, target: solverTarget, b: b)
            if params.scientific { break }
            let d = pow(10, logD)
            let norm = max(1e-6, asinh(d + b) - t2)
            var sum = 0.0, sumSquared = 0.0
            for value in valid {
                let stretched = (asinh(d * Double(value) + b) - t2) / norm
                sum += stretched
                sumSquared += stretched * stretched
            }
            let count = Double(valid.count)
            let mean = sum / count
            let std = max(0, sumSquared / count - mean * mean).squareRoot()
            let middle = valid.count / 2
            let upper = (asinh(d * Double(valid[middle]) + b) - t2) / norm
            let lower = (asinh(d * Double(valid[(valid.count - 1) / 2]) + b) - t2) / norm
            let floor = max((asinh(d * Double(valid[0]) + b) - t2) / norm, (upper + lower) / 2 - 2.7 * std)
            if floor <= 0.001 { break }
            if starPressure > 0.6 { solverTarget *= 1 - 0.15 * starPressure }
            solverTarget -= 0.015
            if solverTarget < 0.05 { break }
        }
        return logD
    }

    // MARK: Anchor

    /// The luminance histogram (65 536 bins, smoothed over 50): the anchor is the last bin left of the
    /// peak that holds less than 6 % of the peak's count.
    /// What depends only on the image and a few settings: the anchor and the sky.
    struct Basis {
        var anchor: Float
        var sky: Float
    }

    private static let basisLock = NSLock()
    private static var basisCache: [(key: String, basis: Basis)] = []

    /// A cheap fingerprint of an image's pixels (size and a few thousand samples).
    static func fingerprint(_ img: AstroImage) -> Int {
        var hs = Hasher()
        hs.combine(img.width); hs.combine(img.height); hs.combine(img.channels)
        let count = img.pixels.count
        let step = max(1, count / 8192)
        img.pixels.withUnsafeBufferPointer { p in
            var i = 0
            while i < count { hs.combine(p[i].bitPattern); i += step }
        }
        return hs.finalize()
    }

    /// The basis for this image and settings: measured once, then kept (a few images), so moving a
    /// slider in the live preview only recomputes the curve.
    static func basis(_ img: AstroImage, _ p: Stretch.Params, _ w: (Float, Float, Float)) -> Basis {
        let n = img.planeSize
        let key = "\(fingerprint(img))|\(p.autoBlack)|\(w.0),\(w.1),\(w.2)"
        basisLock.lock()
        if let hit = basisCache.first(where: { $0.key == key }) { basisLock.unlock(); return hit.basis }
        basisLock.unlock()
        let anchor = p.autoBlack ? adaptiveAnchor(img, w) : statisticalAnchor(img)
        // the anchored luminance's median (the sky)
        let stride = max(1, n / 1_000_000)
        var lumSample: [Float] = []
        lumSample.reserveCapacity(n / stride + 1)
        var i = 0
        while i < n { lumSample.append(anchoredLum(img, i, n, anchor, w)); i += stride }
        let b = Basis(anchor: anchor, sky: median(lumSample))
        basisLock.lock()
        basisCache.removeAll { $0.key == key }
        basisCache.append((key, b))
        if basisCache.count > 6 { basisCache.removeFirst(basisCache.count - 6) }
        basisLock.unlock()
        return b
    }

    static func adaptiveAnchor(_ img: AstroImage, _ w: (Float, Float, Float)) -> Float {
        let n = img.planeSize, ch = img.channels
        let bins = 65536
        var hist = [Int](repeating: 0, count: bins)
        var sample: [Float] = []
        let stride = max(1, n / 2_000_000)
        sample.reserveCapacity(n / stride + 1)
        var i = 0
        while i < n {
            var v: Float
            if ch >= 3 {
                v = w.0 * clamp01(img.pixels[i]) + w.1 * clamp01(img.pixels[n + i]) + w.2 * clamp01(img.pixels[2 * n + i])
            } else {
                v = clamp01(img.pixels[i])
            }
            v = clamp01(v)
            sample.append(v)
            hist[min(bins - 1, max(0, Int(min(v, 0.999999) * Float(bins))))] += 1
            i += stride
        }
        // box of 50, centred as NumPy's 'same' convolution (zero padding)
        var smooth = [Double](repeating: 0, count: bins)
        var run = 0
        for k in 0..<50 where k - 25 >= 0 && k - 25 < bins { run += hist[k - 25] }
        for j in 0..<bins {
            smooth[j] = Double(run) / 50
            let add = j - 25 + 50, drop = j - 25
            if add >= 0 && add < bins { run += hist[add] }
            if drop >= 0 && drop < bins { run -= hist[drop] }
        }
        var start = 100
        if (0..<100).contains(where: { smooth[$0] > 0 }) { start = 0 }
        var peak = start
        for j in (start + 1)..<bins where smooth[j] > smooth[peak] { peak = j }
        let limit = smooth[peak] * 0.06
        var idx = -1
        for j in 0..<peak where smooth[j] < limit { idx = j }
        if idx >= 0 { return max(0, Float(idx) / Float(bins)) }
        sample.sort()
        return max(0, quantileSorted(sample, 0.005))
    }

    /// The 0.5 % point of the darkest channel, minus a hair.
    static func statisticalAnchor(_ img: AstroImage) -> Float {
        let n = img.planeSize, ch = img.channels
        let stride = max(1, n * ch / (ch >= 3 ? 500_000 : 200_000))
        var floor: Float = 1
        for c in 0..<(ch >= 3 ? 3 : 1) {
            var s: [Float] = []
            var i = 0
            while i < n { s.append(clamp01(img.pixels[c * n + i])); i += stride }
            s.sort()
            floor = min(floor, quantileSorted(s, 0.005))
        }
        return max(0, floor - 0.00025)
    }

    // MARK: Forward

    @inline(__always) static func clamp01(_ v: Float) -> Float { v.isFinite ? max(0, min(1, v)) : 0 }

    @inline(__always)
    static func anchoredLum(_ img: AstroImage, _ i: Int, _ n: Int, _ a: Float, _ w: (Float, Float, Float)) -> Float {
        if img.channels < 3 { return max(0, clamp01(img.pixels[i]) - a) }
        return w.0 * max(0, clamp01(img.pixels[i]) - a) + w.1 * max(0, clamp01(img.pixels[n + i]) - a)
            + w.2 * max(0, clamp01(img.pixels[2 * n + i]) - a)
    }

    static let tableSize = 65536

    /// asinh(D·x + b), normalised to 0…1, computed directly.
    @inline(__always)
    static func hyperExact(_ pl: Plan, _ x: Float) -> Float {
        Float(max(0, min(1, (asinh(pl.D * Double(x) + pl.b) - pl.t2) / pl.norm)))
    }

    /// The same from the table over √x (linear between entries; at most a few millionths off even at
    /// Log D 7, and float-exact at usual strengths).
    @inline(__always)
    static func hyper(_ pl: Plan, _ x: Float) -> Float {
        guard !pl.curveTable.isEmpty else { return hyperExact(pl, x) }
        guard x > 0 else { return pl.curveTable[0] }
        let u = min(1, x).squareRoot() * Float(tableSize)
        let i = min(tableSize - 1, Int(u))
        let t = u - Float(i)
        return pl.curveTable.withUnsafeBufferPointer { lt in lt[i] + (lt[i + 1] - lt[i]) * t }
    }

    /// x^convergence for 0…1, from the table.
    @inline(__always)
    static func converge(_ pl: Plan, _ x: Float) -> Float {
        guard !pl.convTable.isEmpty else { return pow(x, pl.convergence) }
        let u = max(0, min(1, x)) * Float(tableSize)
        let i = min(tableSize - 1, Int(u))
        let t = u - Float(i)
        return pl.convTable.withUnsafeBufferPointer { lt in lt[i] + (lt[i + 1] - lt[i]) * t }
    }

    @inline(__always)
    static func hyperInverse(_ pl: Plan, _ y: Float) -> Float {
        Float(max(0, (sinh(Double(max(0, min(1, y))) * pl.norm + pl.t2) - pl.b) / pl.D))
    }

    /// The stretched luminance, with the Scientific linear expansion.
    @inline(__always)
    static func lumStretch(_ pl: Plan, _ x: Float) -> Float {
        let l = hyper(pl, x)
        guard pl.expansion > 0.001 else { return l }
        let t = max(0, min(1, (l - pl.expLow) / (pl.expHigh - pl.expLow)))
        return l * (1 - pl.expansion) + t * pl.expansion
    }

    @inline(__always)
    static func lumStretchInverse(_ pl: Plan, _ y: Float) -> Float {
        guard pl.expansion > 0.001 else { return hyperInverse(pl, y) }
        let e = pl.expansion, lo = pl.expLow, hi = pl.expHigh, r = hi - lo
        let l: Float
        if y <= lo * (1 - e) { l = y / max(1e-6, 1 - e) }
        else if y >= hi * (1 - e) + e { l = (y - e) / max(1e-6, 1 - e) }
        else { l = (y + lo * e / r) / ((1 - e) + e / r) }
        return hyperInverse(pl, l)
    }

    /// One pixel up to the colour reconstruction (with its pedestal), before any output scaling.
    @inline(__always)
    static func forwardCore(_ pl: Plan, _ img: AstroImage, _ i: Int, _ n: Int) -> (Float, Float, Float) {
        let a = pl.anchor
        if pl.channels < 3 {
            let l = lumStretch(pl, max(0, clamp01(img.pixels[i]) - a))
            let v = clamp01(l * 0.995 + 0.005)
            return (v, v, v)
        }
        let r = max(0, clamp01(img.pixels[i]) - a)
        let g = max(0, clamp01(img.pixels[n + i]) - a)
        let bl = max(0, clamp01(img.pixels[2 * n + i]) - a)
        return colour(pl, r, g, bl)
    }

    /// Colour reconstruction from anchored linear R, G, B.
    @inline(__always)
    static func colour(_ pl: Plan, _ r: Float, _ g: Float, _ bl: Float) -> (Float, Float, Float) {
        let w = pl.weights
        let linearLuminance = w.0 * r + w.1 * g + w.2 * bl
        let L = lumStretch(pl, linearLuminance)
        let denominator = (pl.legacyRGB ? r + g + bl : linearLuminance) + 1e-9
        let k = converge(pl, L)
        var o0 = L * (r / denominator * (1 - k) + k)
        var o1 = L * (g / denominator * (1 - k) + k)
        var o2 = L * (bl / denominator * (1 - k) + k)
        if pl.grip < 1 || pl.shadow > 0.01 {
            var gm = pl.grip
            if pl.shadow > 0.01 { gm *= pow(L, pl.shadow) }
            o0 = o0 * gm + hyper(pl, r) * (1 - gm)
            o1 = o1 * gm + hyper(pl, g) * (1 - gm)
            o2 = o2 * gm + hyper(pl, bl) * (1 - gm)
        }
        return (clamp01(o0 * 0.995 + 0.005), clamp01(o1 * 0.995 + 0.005), clamp01(o2 * 0.995 + 0.005))
    }

    /// Ready-to-use output: scaling, midtones, soft clip (per channel).
    @inline(__always)
    static func finish(_ pl: Plan, _ v: Float) -> Float {
        guard pl.readyToUse else { return v }
        var x = max(0, min(1, (v - pl.floor) * pl.scale + pedestal))
        if let m = pl.mtf { x = Stretch.mtf(m, x) }
        if x > ceilingRTU {
            let t = max(0, min(1, (x - ceilingRTU) / (1 - ceilingRTU)))
            x = ceilingRTU + (1 - ceilingRTU) * (1 - (1 - t) * (1 - t))
        }
        return max(0, min(1, x))
    }

    @inline(__always)
    static func unfinish(_ pl: Plan, _ y: Float) -> Float {
        guard pl.readyToUse else { return y }
        var x = max(0, min(1, y))
        if x > ceilingRTU {
            let soft = (x - ceilingRTU) / (1 - ceilingRTU)
            let t = 1 - (max(0, 1 - soft)).squareRoot()
            x = ceilingRTU + (1 - ceilingRTU) * t
        }
        if let m = pl.mtf { x = Stretch.mtf(1 - m, x) }
        return (x - pedestal) / max(1e-9, pl.scale) + pl.floor
    }

    /// Minimum and maximum of `value` over the image in one pass, and whether the maximum is a real
    /// object (a neighbour at least 20 % as bright) rather than a lone hot pixel.
    private static func extremes(_ width: Int, _ height: Int, _ value: (Int) -> Float) -> (Float, Float, Bool) {
        let n = width * height
        let parts = collect(n) { r -> (Float, Float, Int) in
            var lo: Float = .greatestFiniteMagnitude, hi: Float = -1, at = r.lowerBound
            for i in r {
                let v = value(i)
                if v < lo { lo = v }
                if v > hi { hi = v; at = i }
            }
            return (lo, hi, at)
        }
        let lo = parts.map { $0.0 }.min() ?? 0
        guard let best = parts.max(by: { $0.1 < $1.1 }) else { return (0, 0, true) }
        guard best.1 > 0.001 else { return (lo, max(0, best.1), true) }
        let x = best.2 % width, y = best.2 / width
        var nb: Float = 0
        for yy in max(0, y - 1)...min(height - 1, y + 1) {
            for xx in max(0, x - 1)...min(width - 1, x + 1) {
                let v = value(yy * width + xx)
                if v < best.1 { nb = max(nb, v) }
            }
        }
        return (lo, best.1, nb >= best.1 * 0.2)
    }

    /// The image's maximum of `value`, and whether it is a real object (a neighbour at least 20 % as
    /// bright) rather than a lone hot pixel.
    private static func smartMax(_ width: Int, _ height: Int, _ value: (Int) -> Float) -> (Float, Bool) {
        let n = width * height
        let parts = collect(n) { r -> (Float, Int) in
            var m: Float = -1, at = r.lowerBound
            for i in r { let v = value(i); if v > m { m = v; at = i } }
            return (m, at)
        }
        guard let best = parts.max(by: { $0.0 < $1.0 }), best.0 > 0.001 else { return (max(0, parts.map { $0.0 }.max() ?? 0), true) }
        let x = best.1 % width, y = best.1 / width
        var nb: Float = 0
        for yy in max(0, y - 1)...min(height - 1, y + 1) {
            for xx in max(0, x - 1)...min(width - 1, x + 1) {
                let v = value(yy * width + xx)
                if v < best.0 { nb = max(nb, v) }
            }
        }
        return (best.0, nb >= best.0 * 0.2)
    }

    /// f over chunks of 0..<n, in parallel; one result per chunk.
    private static func collect<T>(_ n: Int, _ body: (Range<Int>) -> T) -> [T] {
        let parts = Par.parts(for: n)
        var res = [T?](repeating: nil, count: parts)
        res.withUnsafeMutableBufferPointer { rb in
            guard let p = rb.baseAddress else { return }
            DispatchQueue.concurrentPerform(iterations: parts) { k in
                p[k] = body((k * n / parts)..<((k + 1) * n / parts))
            }
        }
        return res.compactMap { $0 }
    }

    private static func median(_ a: [Float]) -> Float {
        guard !a.isEmpty else { return 0 }
        var s = a
        return Quantile.select(&s, 0.5)
    }

    /// NumPy-style percentile (linear between neighbouring ranks) of a sorted array.
    private static func quantileSorted(_ s: [Float], _ q: Double) -> Float {
        guard !s.isEmpty else { return 0 }
        if s.count == 1 { return s[0] }
        let pos = max(0, min(1, q)) * Double(s.count - 1)
        let i0 = Int(pos), i1 = min(i0 + 1, s.count - 1)
        let f = Float(pos - Double(i0))
        return s[i0] + f * (s[i1] - s[i0])
    }

    // MARK: Apply / invert

    static func apply(_ img: AstroImage, plan: Plan) -> AstroImage {
        let out = applyCore(img, plan: plan)
        guard plan.bgContrast > 0 else { return out }
        return BackgroundContrast.applyColour(out, sky: plan.background, strength: plan.bgContrast, weights: plan.weights)
    }

    private static func applyCore(_ img: AstroImage, plan pl: Plan) -> AstroImage {
        var out = img
        let n = img.planeSize, ch = img.channels
        out.pixels.withUnsafeMutableBufferPointer { dst in
            guard let d = dst.baseAddress else { return }
            Par.ranges(n) { r in
                for i in r {
                    let o = forwardCore(pl, img, i, n)
                    if ch < 3 {
                        d[i] = finish(pl, o.0)
                    } else {
                        d[i] = finish(pl, o.0); d[n + i] = finish(pl, o.1); d[2 * n + i] = finish(pl, o.2)
                        if ch > 3 { for c in 3..<ch { d[c * n + i] = img.pixels[c * n + i] } }
                    }
                }
            }
        }
        return out
    }

    /// Anchored linear R, G, B from the colour reconstruction's output (exact for Colour grip 1 without
    /// shadow convergence).
    @inline(__always)
    private static func uncolour(_ pl: Plan, _ y0: Float, _ y1: Float, _ y2: Float) -> (Float, Float, Float) {
        let o0 = max(0, (y0 - 0.005) / 0.995), o1 = max(0, (y1 - 0.005) / 0.995), o2 = max(0, (y2 - 0.005) / 0.995)
        let w = pl.weights
        let luminance: Float
        if pl.legacyRGB {
            let sum = o0 + o1 + o2
            // Legacy RGB ratios sum to one before blending toward white.
            var lo: Float = 0, hi: Float = 1
            for _ in 0..<40 {
                let mid = (lo + hi) / 2
                if mid * (1 + 2 * converge(pl, mid)) < sum { lo = mid } else { hi = mid }
            }
            luminance = (lo + hi) / 2
        } else {
            // Weighted RGB ratios have unit luminance apart from the denominator epsilon.
            let weightedOutput = w.0 * o0 + w.1 * o1 + w.2 * o2
            let whiteLuminance = w.0 + w.1 + w.2
            var estimate = clamp01(weightedOutput)
            for _ in 0..<3 {
                let k = converge(pl, estimate)
                let linear = lumStretchInverse(pl, estimate)
                let gain = linear / (linear + 1e-9) * (1 - k) + whiteLuminance * k
                estimate = clamp01(weightedOutput / max(1e-7, gain))
            }
            luminance = estimate
        }
        guard luminance > 1e-7 else { return (0, 0, 0) }
        let k = converge(pl, luminance)
        let q0 = 1 - k > 1e-4 ? max(0, (o0 / luminance - k) / (1 - k)) : 1
        let q1 = 1 - k > 1e-4 ? max(0, (o1 / luminance - k) / (1 - k)) : 1
        let q2 = 1 - k > 1e-4 ? max(0, (o2 / luminance - k) / (1 - k)) : 1
        let lumLin = lumStretchInverse(pl, luminance)
        let wq = max(1e-7, w.0 * q0 + w.1 * q1 + w.2 * q2)
        let S = lumLin / wq
        return (q0 * S, q1 * S, q2 * S)
    }

    /// Undoes the stretch (for the Star composer: linear stars = linear image − linear starless).
    static func invert(_ stretched: AstroImage, plan pl: Plan) -> AstroImage {
        let img = pl.bgContrast > 0
            ? BackgroundContrast.applyColour(stretched, sky: pl.background, strength: pl.bgContrast,
                                             weights: pl.weights, inverse: true)
            : stretched
        var out = img
        let n = img.planeSize, ch = img.channels
        let a = pl.anchor
        let exact = pl.grip >= 1 && pl.shadow <= 0.01
        out.pixels.withUnsafeMutableBufferPointer { dst in
            guard let d = dst.baseAddress else { return }
            Par.ranges(n) { r in
                for i in r {
                    if ch < 3 {
                        let o = max(0, (unfinish(pl, img.pixels[i]) - 0.005) / 0.995)
                        d[i] = lumStretchInverse(pl, o) + a
                        continue
                    }
                    let y0 = unfinish(pl, img.pixels[i]), y1 = unfinish(pl, img.pixels[n + i]), y2 = unfinish(pl, img.pixels[2 * n + i])
                    let t = uncolour(pl, y0, y1, y2)
                    var c = t
                    if !exact {
                        // Colour grip below 1 (or shadow convergence): refine by running the stretch
                        // forward and correcting the difference
                        for _ in 0..<4 {
                            let f = colour(pl, c.0, c.1, c.2)
                            let e = uncolour(pl, f.0, f.1, f.2)
                            c = (max(0, c.0 + t.0 - e.0), max(0, c.1 + t.1 - e.1), max(0, c.2 + t.2 - e.2))
                        }
                    }
                    d[i] = c.0 + a; d[n + i] = c.1 + a; d[2 * n + i] = c.2 + a
                }
            }
        }
        return out
    }
}

// MARK: - Previews

enum DisplayStretch: String, CaseIterable, Identifiable, Codable {
    case auto = "Auto"
    case none = "None"
    case autoLinked = "Autostretch (linked)"
    case autoUnlinked = "Autostretch (unlinked)"
    var id: String { rawValue }

    /// The display mode Auto resolves to for this image.
    func resolved(for img: AstroImage) -> DisplayStretch {
        guard self == .auto else { return self }
        if Registration.looksStretched(img) { return .none }
        return Self.shouldLink(img) ? .autoLinked : .autoUnlinked
    }

    /// Auto: linked when the colour channels' backgrounds agree (true colours are kept), unlinked when they
    /// differ clearly — a colour cast or a dual-band stack, whose red and green/blue see different light —
    /// so the display is not drowned in one colour. One-plane images are the same either way.
    static func shouldLink(_ img: AstroImage) -> Bool {
        guard img.channels >= 3 else { return true }
        let st = Stats.channels(img)
        let meds = st.prefix(3).map { max(1e-7, $0.median) }
        let sig = st.prefix(3).map { max(1e-7, 1.4826 * $0.mad) }
        guard let lo = meds.min(), let hi = meds.max() else { return true }
        let spreadInNoise = (hi - lo) / (sig.reduce(0, +) / Float(sig.count))
        return hi / lo < 1.25 && spreadInNoise < 3
    }
}

enum ChannelView: String, CaseIterable, Identifiable {
    case rgb = "RGB", r = "R", g = "G", b = "B"
    var id: String { rawValue }
}

@inline(__always) func toByte(_ v: Float) -> UInt8 {
    guard v.isFinite else { return 0 }
    return UInt8(max(Float(0), min(Float(255), v * 255)))
}

enum Preview {
    /// Downsampled copy (box average) whose longest side is at most `maxSide`.
    static func downsample(_ img: AstroImage, maxSide: Int = 1600) -> AstroImage {
        let f = max(1, Int(ceil(Double(max(img.width, img.height)) / Double(maxSide))))
        if f == 1 { return img }
        let nw = img.width / f, nh = img.height / f
        var out = AstroImage(width: nw, height: nh, channels: img.channels)
        let n = img.planeSize, nn = nw * nh
        let inv = 1 / Float(f * f)
        let channels = img.channels, iw = img.width
        img.pixels.withUnsafeBufferPointer { srcBuf in
            out.pixels.withUnsafeMutableBufferPointer { dstBuf in
                guard let src = srcBuf.baseAddress, let dst = dstBuf.baseAddress else { return }
                // rows of all channels in parallel
                DispatchQueue.concurrentPerform(iterations: channels * nh) { job in
                    let c = job / nh, y = job % nh
                    for x in 0..<nw {
                        var s: Float = 0
                        for dy in 0..<f {
                            let row = c * n + (y * f + dy) * iw + x * f
                            for dx in 0..<f { s += src[row + dx] }
                        }
                        dst[c * nn + y * nw + x] = s * inv
                    }
                }
            }
        }
        return out
    }

    /// Renders an 8-bit CGImage with an optional display stretch.
    static func render(_ img: AstroImage, display: DisplayStretch, channel: ChannelView = .rgb,
                       stretch: Stretch.Params? = nil, curve: Stretch.Curve? = nil,
                       hyperMetric: Stretch.Params? = nil, clipping: Bool = false, stats: ClipStats? = nil) -> CGImage? {
        bitmap(prepare(img, display: display, stretch: stretch, curve: curve, hyperMetric: hyperMetric),
               channel: channel, clipping: clipping, stats: stats)
    }

    /// What is to be shown, without drawing it: where the stretch is one curve per channel (the display
    /// stretch, Live stretch without core compression or background contrast) the image as it is with the
    /// curves, which the graphics chip applies as it draws; otherwise the stretched image.
    static func prepare(_ img: AstroImage, display: DisplayStretch, stretch: Stretch.Params? = nil,
                        curve: Stretch.Curve? = nil, hyperMetric: Stretch.Params? = nil) -> DisplayFrame {
        if let h = hyperMetric {
            return DisplayFrame(image: HyperMetric.apply(img, plan: HyperMetric.plan(img, params: h)), curves: nil, judgeStretched: true)
        }
        if let c = curve {
            let spatial = (stretch?.bgContrast ?? 0) > 0 || (stretch?.compressCores ?? false)
            if !spatial { return DisplayFrame(image: img, curves: Array(repeating: c, count: img.channels), judgeStretched: true) }
            var shown = Stretch.apply(img, curves: Array(repeating: c, count: img.channels))
            if let p = stretch, p.bgContrast > 0 {
                shown = BackgroundContrast.apply(shown, sky: [c.background], strength: p.bgContrast)
            }
            if let p = stretch, p.compressCores { shown = Stretch.compressCores(shown, strength: p.coreStrength) }
            return DisplayFrame(image: shown, curves: nil, judgeStretched: true)
        }
        if let p = stretch {
            if !p.compressCores && p.bgContrast <= 0 {
                let cs = Stretch.curves(for: img, stats: Stats.channels(img), params: p)
                return DisplayFrame(image: img, curves: cs, judgeStretched: true)
            }
            var shown = Stretch.apply(img, params: p)
            if p.compressCores { shown = Stretch.compressCores(shown, strength: p.coreStrength) }
            return DisplayFrame(image: shown, curves: nil, judgeStretched: true)
        }
        let resolved = display.resolved(for: img)
        if resolved != .none {
            // Siril's autostretch (shadows 2.8 σ below the median, background at 0.25); "Auto" applies it
            // only to linear data and leaves images that are already stretched as they are
            var p = Stretch.Params()
            p.targetBackground = 0.25
            p.autoBlack = false
            p.autoBackground = false
            p.protectHighlights = false
            p.linked = resolved == .autoLinked
            // a display stretch only changes how it looks: clipping is judged on the image's own values
            return DisplayFrame(image: img, curves: Stretch.curves(for: img, stats: Stats.channels(img), params: p),
                                judgeStretched: false)
        }
        return DisplayFrame(image: img, curves: nil, judgeStretched: false)
    }

    /// The values shown (curves applied) and the values clipping is judged on.
    static func shownAndJudged(_ f: DisplayFrame) -> (shown: AstroImage, judged: AstroImage) {
        let img = f.image
        guard let cs = f.curves, cs.count == img.channels else { return (img, img) }
        let shown = Stretch.apply(img, curves: cs)
        return (shown, f.judgeStretched ? shown : img)
    }

    /// The share of pixels at pure black (all channels) and full white (any channel, or the one in view).
    static func clipShare(_ f: DisplayFrame, channel: ChannelView) -> ClipStats {
        let judged = shownAndJudged(f).judged
        let out = ClipStats()
        let n = judged.planeSize, c = judged.channels
        guard n > 0 else { return out }
        let lock = NSLock()
        var blacks = 0, whites = 0
        judged.pixels.withUnsafeBufferPointer { jb in
            guard let jd = jb.baseAddress else { return }
            Par.ranges(n) { range in
                var b = 0, w = 0
                for i in range {
                    var hi: Float
                    if c == 1 { hi = jd[i] } else {
                        switch channel {
                        case .r: hi = jd[i]
                        case .g: hi = jd[n + i]
                        case .b: hi = jd[2 * n + i]
                        case .rgb: hi = max(jd[i], max(jd[n + i], jd[2 * n + i]))
                        }
                    }
                    if hi >= 0.9995 { w += 1 } else if hi <= 1e-6 { b += 1 }
                }
                lock.lock(); blacks += b; whites += w; lock.unlock()
            }
        }
        out.black = Double(blacks) / Double(n)
        out.white = Double(whites) / Double(n)
        return out
    }

    /// Draws a frame on the processor (where the graphics chip is not used): curves applied, the channel
    /// in view, clipped pixels marked.
    static func bitmap(_ f: DisplayFrame, channel: ChannelView = .rgb, clipping: Bool = false, stats: ClipStats? = nil) -> CGImage? {
        let (shown, judged) = shownAndJudged(f)
        let w = shown.width, h = shown.height, n = shown.planeSize
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        let mono = shown.channels == 1
        let lock = NSLock()
        var blackCount = 0, whiteCount = 0
        judged.pixels.withUnsafeBufferPointer { jb in
        shown.pixels.withUnsafeBufferPointer { sb in
        rgba.withUnsafeMutableBufferPointer { db in
            guard let src = sb.baseAddress, let dst = db.baseAddress, let jd = jb.baseAddress else { return }
            let jmono = judged.channels == 1, jn = judged.planeSize
            // all cores: every pixel's bytes are independent
            Par.ranges(n) { range in
                var blacks = 0, whites = 0
                defer {
                    if clipping { lock.lock(); blackCount += blacks; whiteCount += whites; lock.unlock() }
                }
                for i in range {
                    if clipping && jn == n {
                        // the channel in view, or any (white) / all (black) of them
                        var hi: Float, lo: Float
                        if jmono {
                            hi = jd[i]; lo = jd[i]
                        } else {
                            switch channel {
                            case .r: hi = jd[i]; lo = jd[i]
                            case .g: hi = jd[jn + i]; lo = jd[jn + i]
                            case .b: hi = jd[2 * jn + i]; lo = jd[2 * jn + i]
                            case .rgb:
                                hi = max(jd[i], max(jd[jn + i], jd[2 * jn + i]))
                                lo = max(jd[i], max(jd[jn + i], jd[2 * jn + i]))
                            }
                        }
                        if hi >= 0.9995 {
                            whites += 1
                            dst[i * 4] = 255; dst[i * 4 + 1] = 30; dst[i * 4 + 2] = 30
                            continue
                        }
                        if lo <= 1e-6 {
                            blacks += 1
                            dst[i * 4] = 40; dst[i * 4 + 1] = 110; dst[i * 4 + 2] = 255
                            continue
                        }
                    }
                    var r: Float, g: Float, b: Float
                    if mono {
                        r = src[i]; g = r; b = r
                    } else {
                        r = src[i]; g = src[n + i]; b = src[2 * n + i]
                        switch channel {
                        case .rgb: break
                        case .r: g = r; b = r
                        case .g: r = g; b = g
                        case .b: r = b; g = b
                        }
                    }
                    dst[i * 4] = toByte(r)
                    dst[i * 4 + 1] = toByte(g)
                    dst[i * 4 + 2] = toByte(b)
                }
            }
        }
        }
        }
        if clipping, let stats, n > 0 {
            stats.black = Double(blackCount) / Double(n)
            stats.white = Double(whiteCount) / Double(n)
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// The share of clipped pixels found while rendering (filled by `Preview.render`).
final class ClipStats: @unchecked Sendable {
    var black = 0.0
    var white = 0.0

    /// "0.05 % black · 0.01 % white"
    var summary: String {
        func pct(_ v: Double) -> String { v == 0 ? "0" : (v < 0.0001 ? "<0.01" : String(format: v < 0.01 ? "%.2f" : "%.1f", v * 100)) }
        return LS("{0} % black · {1} % white", pct(black), pct(white))
    }
}
