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

    struct Params: Equatable, Codable {
        /// Median of the stretched background (Cuiv uses 0.15 with MultiscaleAdaptiveStretch).
        var targetBackground: Double = 0.15
        /// Shadows clipping point in normalized MAD units below the median.
        var shadowsClipping: Double = -2.8
        /// Same stretch for all channels (keeps color ratios) or one per channel.
        var linked: Bool = true
        /// Extra highlight protection: 1 = none. Values < 1 compress the top end.
        var highlights: Double = 1.0
    }

    struct Curve {
        var c0: Float
        var m: Float
        var h: Float
        @inline(__always)
        func apply(_ x: Float) -> Float {
            let v = (x - c0) / (h - c0)
            return Stretch.mtf(m, max(0, min(1, v)))
        }
    }

    /// Computes the clipping point and midtones balance per channel.
    static func curves(for stats: [ChannelStats], params: Params) -> [Curve] {
        let B = Float(params.targetBackground)
        let C = Float(params.shadowsClipping)
        let h = Float(max(0.05, min(1, params.highlights)))
        func curve(median: Float, mad: Float) -> Curve {
            let madN = 1.4826 * mad
            let c0 = max(0, min(median - 1e-6, median + C * madN))
            let x0 = max(1e-6, (median - c0) / (h - c0))
            return Curve(c0: c0, m: mtf(B, x0), h: h)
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
        let cs = curves(for: st, params: params)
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
        let top = max(e.top, levelStep(img, horizontal: true, fromEnd: false))
        let bottom = max(e.bottom, levelStep(img, horizontal: true, fromEnd: true))
        let left = max(e.left, levelStep(img, horizontal: false, fromEnd: false))
        let right = max(e.right, levelStep(img, horizontal: false, fromEnd: true))
        return CropRect(left: left + margin, top: top + margin, right: right + margin, bottom: bottom + margin)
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

// MARK: - Previews

enum DisplayStretch: String, CaseIterable, Identifiable, Codable {
    case none = "None"
    case autoLinked = "Auto (linked)"
    case autoUnlinked = "Auto (unlinked)"
    var id: String { rawValue }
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
                       stretch: Stretch.Params? = nil) -> CGImage? {
        var shown = img
        if let p = stretch {
            shown = Stretch.apply(img, params: p)
        } else if display != .none {
            var p = Stretch.Params()
            p.targetBackground = 0.25
            p.linked = (display == .autoLinked)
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
