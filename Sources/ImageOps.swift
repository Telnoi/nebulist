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
        s.sort()
        let med = s[s.count / 2]
        for j in 0..<s.count { s[j] = abs(s[j] - med) }
        s.sort()
        return ChannelStats(median: med, mad: s[s.count / 2])
    }

    static func channels(_ img: AstroImage) -> [ChannelStats] {
        let n = img.planeSize
        return img.pixels.withUnsafeBufferPointer { buf in
            (0..<img.channels).map { c in
                Stats.of(UnsafeBufferPointer(rebasing: buf[(c * n)..<((c + 1) * n)]))
            }
        }
    }
}

// MARK: - Stretch (midtones transfer function with target background)

enum Stretch {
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
        /// HyperMetric: the background of the three channels is brought to the same level (neutral grey).
        var neutralBackground = true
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

        init() {}
        private enum CodingKeys: String, CodingKey {
            case targetBackground, shadowsClipping, linked, highlights, autoBlack, autoBackground, protectHighlights, linkLines, ceiling, colorGrip, neutralBackground, lumWeights
            case customWeights, scientific, logD, protectB, starCore, colorStrategy, linearExpansion, bgContrast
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
            neutralBackground = v(.neutralBackground, d.neutralBackground)
            lumWeights = v(.lumWeights, d.lumWeights)
            customWeights = v(.customWeights, d.customWeights)
            scientific = v(.scientific, d.scientific)
            logD = v(.logD, d.logD)
            protectB = v(.protectB, d.protectB)
            starCore = v(.starCore, d.starCore)
            colorStrategy = v(.colorStrategy, d.colorStrategy)
            linearExpansion = v(.linearExpansion, d.linearExpansion)
            bgContrast = v(.bgContrast, d.bgContrast)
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
    static func curves(for img: AstroImage, stats: [ChannelStats], params: Params) -> [Curve] {
        guard params.isAutomatic else { return curves(for: stats, params: params) }
        let n = img.planeSize
        // the brightest extended nebulosity: smoothed, so single stars do not count
        let small: AstroImage? = params.protectHighlights ? Preview.downsample(img, maxSide: 512) : nil
        var parts: [(c0: Float, x0: Float, B: Float, vp: Float)] = []
        for c in 0..<img.channels {
            let st = stats[min(c, stats.count - 1)]
            let sigma = max(1e-7, 1.4826 * st.mad)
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
                var a = sample
                let top = Quantile.select(&a, 0.999)
                let snr = max(1, (top - st.median) / sigma)
                B = min(0.22, max(0.10, 0.08 + 0.04 * Float(log10(Double(snr)))))
            }
            var vp: Float = 0
            if let sm = small {
                let pl = sm.plane(min(c, sm.channels - 1))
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
    static func linkedCurve(for planes: [AstroImage], params: Params) -> Curve? {
        guard let first = planes.first else { return nil }
        let img = AstroImage.fromPlanes(planes.map { $0.plane(0) }, width: first.width, height: first.height, header: first.header)
        var p = params
        p.linked = true
        return curves(for: img, stats: Stats.channels(img), params: p).first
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
                    DispatchQueue.concurrentPerform(iterations: 16) { part in
                        let start = base + part * n / 16
                        let end = base + (part + 1) * n / 16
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
        let maxI = 300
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
            let ref = (150..<290).map { steps[$0][c] }.sorted()
            noise[c] = max(1e-9, ref[ref.count / 2] * 1.4826)
        }
        var last = 0
        for i in 1..<200 {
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
    static func gaussian(_ plane: inout [Float], width: Int, height: Int, sigma: Float) {
        guard sigma > 0.3 else { return }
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
            DispatchQueue.concurrentPerform(iterations: 16) { part in
                let s = part * n / 16, e = (part + 1) * n / 16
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
            DispatchQueue.concurrentPerform(iterations: 16) { part in
                let s = part * n / 16, e = (part + 1) * n / 16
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
    case natural = "Natural (Rec. 709)"
    case sensor = "Colour sensor (Sony IMX, typical)"
    case dslr = "DSLR / mirrorless (typical)"
    case monoRGB = "Mono camera with RGB filters"
    case equal = "Equal (R = G = B)"
    case custom = "Custom…"
    var id: String { rawValue }
    /// For the closed menu button (the menu lists the full names).
    var short: String {
        switch self {
        case .natural: return "Natural"
        case .sensor: return LS("Colour sensor")
        case .dslr: return "DSLR"
        case .monoRGB: return "Mono + RGB"
        case .equal: return "Equal"
        case .custom: return "Custom"
        }
    }
    /// Typical values, not measured per camera model.
    var weights: (Float, Float, Float) {
        switch self {
        case .natural, .custom: return (0.2126, 0.7152, 0.0722)
        // a Sony IMX colour sensor behind a UV/IR-cut filter: green strongest, blue weaker than red
        case .sensor: return (0.30, 0.50, 0.20)
        // Canon/Nikon/Sony bodies (with their own IR-cut): close to the eye, a little more red
        case .dslr: return (0.25, 0.60, 0.15)
        // separate R, G, B filters of similar width on a mono sensor: blue a little weaker in QE
        case .monoRGB: return (0.33, 0.37, 0.30)
        case .equal: return (1.0 / 3, 1.0 / 3, 1.0 / 3)
        }
    }
}

/// A colour-preserving stretch after the idea of VeraLux HyperMetric Stretch (R. Paterniti): the
/// brightness (a weighted sum of R, G and B) is stretched with an arcsinh curve, and every pixel's R, G
/// and B are scaled by the same factor, so its colour ratios (hue and saturation) stay as recorded from
/// the faintest nebulosity to the brightest unsaturated star. Background level, black point and the
/// highlight ceiling are worked out from the data, as for the narrowband stretch.
enum HyperMetric {
    struct Plan {
        /// Black point of each channel and the common scale after it.
        var c0: [Float]
        var norm: Float
        /// The brightness curve (0…1 → 0…1).
        var curve: Stretch.Curve
        var weights: (Float, Float, Float)
        var grip: Float
        /// Chroma around each pixel's grey (1 = as recorded).
        var saturation: Float = 1
        /// Soft white point for star cores: values up to this are brought back below 1 (1 = hard limit).
        var starCore: Float = 1
        /// Linear scale of the result (Scientific).
        var expansion: Float = 1
        /// The stretch strength used, as log10 D (for the log).
        var logD: Double = 0
        /// The sky level in the normalised brightness (what the background is measured from).
        var x0: Float = 0
        /// Background contrast (0 = off).
        var bgContrast: Double = 0
    }

    /// Works out black points, background level and curve from the image.
    static func plan(_ img: AstroImage, params: Stretch.Params) -> Plan {
        var pl = planCore(img, params: params)
        pl.bgContrast = params.bgContrast
        return pl
    }

    private static func planCore(_ img: AstroImage, params: Stretch.Params) -> Plan {
        let ch = img.channels
        let n = img.planeSize
        let stats = Stats.channels(img)
        let step = max(1, n / 300_000)
        // black point per channel
        var c0: [Float] = []
        var lift: [Float] = []
        for c in 0..<ch {
            let st = stats[min(c, stats.count - 1)]
            let sigma = max(1e-7, 1.4826 * st.mad)
            var b: Float
            if params.autoBlack {
                var sample: [Float] = []
                var i = 0
                while i < n { let v = img.pixels[c * n + i]; if v > 0 { sample.append(v) }; i += step }
                let lo = sample.isEmpty ? st.median - 2.8 * sigma : Quantile.select(&sample, 0.0005)
                b = min(st.median - 1.5 * sigma, max(st.median - 6 * sigma, lo))
            } else {
                b = st.median + Float(params.shadowsClipping) * sigma
            }
            b = max(0, min(st.median - 1e-6, b))
            c0.append(b)
            lift.append(st.median - b)
        }
        // neutral background: every channel's background ends at the same level above its black point
        if params.neutralBackground && !params.scientific && ch > 1 {
            let P = lift.max() ?? 0
            for c in 0..<ch {
                let st = stats[min(c, stats.count - 1)]
                c0[c] = max(0, st.median - P)
            }
        }
        let norm = max(1e-6, 1 - (c0.min() ?? 0))
        let w: (Float, Float, Float) = ch >= 3 ? params.weights : (1, 0, 0)
        // brightness sample: background, noise and the bright end
        var L: [Float] = []
        L.reserveCapacity(n / step + 1)
        var i = 0
        while i < n {
            L.append(lum(img, i, n, c0, norm, w))
            i += step
        }
        var a = L
        let x0 = max(1e-6, Quantile.select(&a, 0.5))
        var dev = L.map { abs($0 - x0) }
        let sigma = max(1e-7, 1.4826 * Quantile.select(&dev, 0.5))
        var B = Float(params.targetBackground)
        if params.autoBackground {
            var t = L
            let top = Quantile.select(&t, 0.999)
            let snr = max(1, (top - x0) / sigma)
            B = min(0.22, max(0.10, 0.08 + 0.04 * Float(log10(Double(snr)))))
        }
        if params.scientific {
            // Scientific: the strength (Log D) and highlight protection (b) as set, no automatic shaping
            var curve = Stretch.Curve(c0: 0, m: Stretch.mtf(B, x0), h: 1)
            let D = pow(10, params.logD)
            curve.D = D
            curve.p = -1 / max(0.1, params.protectB)
            curve.background = curve.apply(x0)
            curve.m = Stretch.mtf(curve.background, x0)
            return Plan(c0: c0, norm: norm, curve: curve, weights: w,
                        grip: Float(max(0, min(1, params.colorGrip))), saturation: 1, starCore: 1,
                        expansion: Float(max(1, params.linearExpansion)), logD: params.logD, x0: x0)
        }
        // arcsinh curve that puts the background at B
        let A = autoStrength(x0: x0, background: B)
        var curve = Stretch.Curve(c0: 0, m: Stretch.mtf(B, x0), h: 1)
        curve.asinhA = A
        curve.background = B
        // the brightest extended nebulosity (smoothed, so stars do not count)
        let small = Preview.downsample(img, maxSide: 512)
        let sn = small.planeSize
        var sl = [Float](repeating: 0, count: sn)
        for j in 0..<sn { sl[j] = lum(small, j, sn, c0, norm, w) }
        var blurred = Filters.boxBlur(sl, width: small.width, height: small.height, radius: 3, weight: 1 / 7)
        let vp = Quantile.select(&blurred, 0.9995)
        curve.peak = curve.apply(vp)
        let ceiling = Float(max(0.5, min(0.99, params.ceiling)))
        if params.protectHighlights, vp > x0, curve.peak > ceiling,
           let g = Stretch.highlightCurve(x0: x0, vp: vp, background: B, ceiling: ceiling) {
            curve.D = g.D
            curve.p = g.p
            curve.asinhA = 0
            curve.peak = g.peak
        }
        // colour strategy: below 0 softer (towards a stretch per channel), above 0 more vivid
        let st = Float(max(-1, min(1, params.colorStrategy)))
        return Plan(c0: c0, norm: norm, curve: curve, weights: w,
                    grip: st < 0 ? 1 + st : 1, saturation: st > 0 ? 1 + st : 1,
                    starCore: Float(max(1, params.starCore)), expansion: 1, logD: log10(A), x0: x0)
    }

    /// The arcsinh strength that puts the brightness x0 at B.
    static func autoStrength(x0: Float, background B: Float) -> Double {
        var lo = log(1e-3), hi = log(1e9)
        for _ in 0..<60 {
            let mid = (lo + hi) / 2, A = exp(mid)
            if asinh(A * Double(x0)) / asinh(A) < Double(B) { lo = mid } else { hi = mid }
        }
        return exp((lo + hi) / 2)
    }

    /// Auto-calculated Log D (Scientific): the strength that puts the sky exactly at the target
    /// background with the Scientific curve itself (the hyperbolic curve with the current Protect b).
    static func autoLogD(_ img: AstroImage, params: Stretch.Params) -> Double {
        var p = params
        p.scientific = true
        let x0 = Double(plan(img, params: p).x0)
        let s = Stretch.ghsStrength(x0: x0, background: max(0.01, min(0.6, params.targetBackground)),
                                    p: -1 / max(0.1, params.protectB))
        return max(0, min(7, log10(s.D)))
    }

    @inline(__always)
    private static func lum(_ img: AstroImage, _ i: Int, _ n: Int, _ c0: [Float], _ norm: Float, _ w: (Float, Float, Float)) -> Float {
        if img.channels < 3 { return max(0, (img.pixels[i] - c0[0]) / norm) }
        let r = max(0, (img.pixels[i] - c0[0]) / norm)
        let g = max(0, (img.pixels[n + i] - c0[1]) / norm)
        let b = max(0, (img.pixels[2 * n + i] - c0[2]) / norm)
        return w.0 * r + w.1 * g + w.2 * b
    }

    /// The curve as a lookup table (fast for millions of pixels).
    private static func table(_ curve: Stretch.Curve) -> [Float] {
        (0...65536).map { (k: Int) -> Float in curve.apply(Float(k) / 65536) }
    }

    @inline(__always)
    private static func look(_ lut: UnsafePointer<Float>, _ x: Float) -> Float {
        let f = max(0, min(65536, x * 65536))
        let i = min(65535, Int(f))
        let t = f - Float(i)
        return lut[i] + (lut[i + 1] - lut[i]) * t
    }

    /// Stretches the image: the brightness by the curve, R, G and B by the same factor per pixel;
    /// then background contrast, if set.
    static func apply(_ img: AstroImage, plan: Plan) -> AstroImage {
        let out = applyCore(img, plan: plan)
        guard plan.bgContrast > 0 else { return out }
        return BackgroundContrast.applyColour(out, sky: plan.curve.background, strength: plan.bgContrast, weights: plan.weights)
    }

    private static func applyCore(_ img: AstroImage, plan: Plan) -> AstroImage {
        var out = img
        let n = img.planeSize
        let ch = img.channels
        let lut = table(plan.curve)
        let c0 = plan.c0, norm = plan.norm, w = plan.weights, grip = plan.grip
        let sat = plan.saturation, core = plan.starCore, expand = plan.expansion
        let knee: Float = 0.8
        lut.withUnsafeBufferPointer { lb in
        img.pixels.withUnsafeBufferPointer { src in
        out.pixels.withUnsafeMutableBufferPointer { dst in
            guard let l = lb.baseAddress, let s = src.baseAddress, let d = dst.baseAddress else { return }
            Par.ranges(n) { r in
                for i in r {
                    if ch < 3 {
                        d[i] = look(l, max(0, min(1, (s[i] - c0[0]) / norm)))
                        continue
                    }
                    let x0 = max(0, min(1, (s[i] - c0[0]) / norm))
                    let x1 = max(0, min(1, (s[n + i] - c0[1]) / norm))
                    let x2 = max(0, min(1, (s[2 * n + i] - c0[2]) / norm))
                    let L = w.0 * x0 + w.1 * x1 + w.2 * x2
                    var o0: Float, o1: Float, o2: Float
                    if L > 1e-7 {
                        let k = look(l, min(1, L)) / L
                        o0 = x0 * k; o1 = x1 * k; o2 = x2 * k
                    } else {
                        o0 = look(l, x0); o1 = look(l, x1); o2 = look(l, x2)
                    }
                    if grip < 1 {
                        o0 = grip * o0 + (1 - grip) * look(l, x0)
                        o1 = grip * o1 + (1 - grip) * look(l, x1)
                        o2 = grip * o2 + (1 - grip) * look(l, x2)
                    }
                    if sat != 1 {
                        let g = (o0 + o1 + o2) / 3
                        o0 = max(0, g + sat * (o0 - g)); o1 = max(0, g + sat * (o1 - g)); o2 = max(0, g + sat * (o2 - g))
                    }
                    if expand != 1 { o0 *= expand; o1 *= expand; o2 *= expand }
                    var top = max(o0, o1, o2)
                    // star core recovery: from 0.8 up, values up to the soft white point are rolled off
                    // below 1 (same slope at the knee), scaling R, G and B together so the colour stays
                    if core > 1 && top > knee {
                        let t = (top - knee) / (1 - knee), u = (core - knee) / (1 - knee)
                        let f = knee + (1 - knee) * t / (1 + (u - 1) / u * t)
                        let k = min(1, f) / top
                        o0 *= k; o1 *= k; o2 *= k
                        top = max(o0, o1, o2)
                    }
                    // a colour pushed past white is scaled back as a whole, so its hue stays
                    if top > 1 { o0 /= top; o1 /= top; o2 /= top }
                    d[i] = o0; d[n + i] = o1; d[2 * n + i] = o2
                }
            }
        }
        }
        }
        return out
    }

    /// Undoes the stretch (for the Star composer: linear stars = linear image − linear starless).
    static func invert(_ stretched: AstroImage, plan: Plan) -> AstroImage {
        let img = plan.bgContrast > 0
            ? BackgroundContrast.applyColour(stretched, sky: plan.curve.background, strength: plan.bgContrast,
                                             weights: plan.weights, inverse: true)
            : stretched
        var out = img
        let n = img.planeSize
        let ch = img.channels
        let c0 = plan.c0, norm = plan.norm, w = plan.weights, cv = plan.curve
        let e = max(1e-6, plan.expansion)
        img.pixels.withUnsafeBufferPointer { src in
        out.pixels.withUnsafeMutableBufferPointer { dst in
            guard let s = src.baseAddress, let d = dst.baseAddress else { return }
            Par.ranges(n) { r in
                for i in r {
                    if ch < 3 {
                        d[i] = cv.inverse(s[i]) * norm + c0[0]
                        continue
                    }
                    let y0 = s[i] / e, y1 = s[n + i] / e, y2 = s[2 * n + i] / e
                    let Lp = w.0 * y0 + w.1 * y1 + w.2 * y2
                    let L = cv.inverse(min(1, Lp))
                    let k: Float = Lp > 1e-7 ? L / Lp : 0
                    d[i] = y0 * k * norm + c0[0]
                    d[n + i] = y1 * k * norm + c0[1]
                    d[2 * n + i] = y2 * k * norm + c0[2]
                }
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
                       hyperMetric: Stretch.Params? = nil) -> CGImage? {
        var shown = img
        if let h = hyperMetric {
            shown = HyperMetric.apply(img, plan: HyperMetric.plan(img, params: h))
        } else if let c = curve {
            shown = Stretch.apply(img, curves: Array(repeating: c, count: img.channels))
            if let p = stretch, p.bgContrast > 0 {
                shown = BackgroundContrast.apply(shown, sky: [c.background], strength: p.bgContrast)
            }
        } else if let p = stretch {
            shown = Stretch.apply(img, params: p)
        } else if display != .none && !(display == .auto && Registration.looksStretched(img)) {
            // Siril's autostretch (shadows 2.8 σ below the median, background at 0.25); "Auto" applies it
            // only to linear data and leaves images that are already stretched as they are
            var p = Stretch.Params()
            p.targetBackground = 0.25
            p.autoBlack = false
            p.autoBackground = false
            p.protectHighlights = false
            switch display {
            case .autoLinked: p.linked = true
            case .autoUnlinked: p.linked = false
            default: p.linked = DisplayStretch.shouldLink(img)
            }
            shown = Stretch.apply(img, params: p)
        }
        let w = shown.width, h = shown.height, n = shown.planeSize
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        shown.pixels.withUnsafeBufferPointer { src in
            for i in 0..<n {
                var r: Float, g: Float, b: Float
                if shown.channels == 1 {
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
                rgba[i * 4] = toByte(r)
                rgba[i * 4 + 1] = toByte(g)
                rgba[i * 4 + 2] = toByte(b)
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
