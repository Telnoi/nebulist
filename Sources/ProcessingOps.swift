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
// Alchemy (line normalisation), Curves, Vectra (vector colour grading) and Revela (local contrast & texture).
// VeraLux: Copyright (C) 2025 Riccardo Paterniti, GPL-3.0-or-later,
// <https://gitlab.com/free-astro/siril-scripts> (folder VeraLux). See THIRD_PARTY_NOTICES.md.

import Foundation
import Accelerate
import CoreGraphics

// MARK: - Helpers

enum Par {
    /// out[i] = f(i) for i in 0..<n, in parallel.
    static func fill(_ n: Int, _ f: (Int) -> Float) -> [Float] {
        var out = [Float](repeating: 0, count: n)
        out.withUnsafeMutableBufferPointer { ob in
            guard let o = ob.baseAddress else { return }
            ranges(n) { r in for i in r { o[i] = f(i) } }
        }
        return out
    }

    /// x[i] = f(i, x[i]) in place, in parallel.
    static func update(_ x: inout [Float], _ f: (Int, Float) -> Float) {
        let n = x.count
        x.withUnsafeMutableBufferPointer { xb in
            guard let p = xb.baseAddress else { return }
            ranges(n) { r in for i in r { p[i] = f(i, p[i]) } }
        }
    }

    /// Splits 0..<n into chunks and runs them in parallel.
    static func ranges(_ n: Int, _ body: (Range<Int>) -> Void) {
        let parts = n < 16_384 ? 1 : 16
        DispatchQueue.concurrentPerform(iterations: parts) { p in
            body((p * n / parts)..<((p + 1) * n / parts))
        }
    }

    /// Like `ranges`, for loops over image rows (each item is a whole row, so a few dozen are enough to split).
    static func rows(_ h: Int, _ body: (Range<Int>) -> Void) {
        let parts = h < 32 ? 1 : min(32, h / 8)
        DispatchQueue.concurrentPerform(iterations: parts) { p in
            body((p * h / parts)..<((p + 1) * h / parts))
        }
    }

    /// Sum of f(i) and g(i) over 0..<n, in parallel (e.g. a weighted error and its total weight).
    static func sum2(_ n: Int, _ f: (Int) -> (Double, Double)) -> (Double, Double) {
        let parts = n < 16_384 ? 1 : 16
        var a = [Double](repeating: 0, count: parts), b = a
        a.withUnsafeMutableBufferPointer { ab in
        b.withUnsafeMutableBufferPointer { bb in
            guard let pa = ab.baseAddress, let pb = bb.baseAddress else { return }
            DispatchQueue.concurrentPerform(iterations: parts) { p in
                var x = 0.0, y = 0.0
                for i in (p * n / parts)..<((p + 1) * n / parts) { let v = f(i); x += v.0; y += v.1 }
                pa[p] = x; pb[p] = y
            }
        }
        }
        return (a.reduce(0, +), b.reduce(0, +))
    }

    /// Runs `n` independent jobs at the same time and returns their results in order.
    static func map<T>(_ n: Int, _ f: (Int) -> T) -> [T] {
        var out = [T?](repeating: nil, count: n)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: n) { i in
            let v = f(i)
            lock.lock(); out[i] = v; lock.unlock()
        }
        return out.map { $0! }
    }
}

@inline(__always) func clamp01(_ v: Float) -> Float { min(1, max(0, v)) }

/// What happens to colours that fall outside 0…1.
enum ColorProtection: String, CaseIterable, Identifiable, Codable {
    case soft = "Soft roll-off"
    case colour = "Preserve hue"
    case lightness = "Preserve lightness"
    case clip = "Off (clip channels)"
    var id: String { rawValue }
    var help: String {
        switch self {
        case .soft: return "Each channel rolls off smoothly above the knee instead of being cut at 1: detail inside bright areas stays, and the other channels (and the nebulosity they carry) are left alone. The hue of the very brightest areas shifts slightly."
        case .colour: return "All three channels are scaled down together, so hue and saturation stay exactly; but where one channel is boosted far above 1 the whole pixel darkens, which can dim nebulosity carried by the other channels."
        case .lightness: return "Bright areas keep their brightness; colours that cannot be shown that bright are desaturated toward white at the same hue."
        case .clip: return "Each channel is cut at 1 on its own (shifts the hue of bright areas and leaves flat patches)."
        }
    }
}

/// CIE L*a*b* (D65) conversions. `gamma: true` treats RGB as display-encoded (gamma 2.2, as the LRGB step does);
/// `gamma: false` treats the values as they are.
enum ColorMath {
    // Lookup tables (8192 steps, linear interpolation; error below 1e-5) for the two slow functions of the
    // Lab conversion, which runs for every pixel of every candidate during Match Reference. Values above 1
    // use the exact functions.
    private static let lutN = 8192
    private static let gammaTable: UnsafeMutablePointer<Float> = {
        let p = UnsafeMutablePointer<Float>.allocate(capacity: lutN + 2)
        for i in 0...(lutN + 1) { p[i] = powf(Float(i) / Float(lutN), 2.2) }
        return p
    }()
    private static let cbrtTable: UnsafeMutablePointer<Float> = {
        let p = UnsafeMutablePointer<Float>.allocate(capacity: lutN + 2)
        for i in 0...(lutN + 1) { p[i] = cbrt(Float(i) / Float(lutN)) }
        return p
    }()
    @inline(__always) private static func table(_ t: UnsafeMutablePointer<Float>, _ x: Float) -> Float {
        let p = x * Float(lutN)
        let i = Int(p)
        let fr = p - Float(i)
        return t[i] + (t[i + 1] - t[i]) * fr
    }
    @inline(__always) static func gamma22(_ x: Float) -> Float {
        x <= 1 ? table(gammaTable, max(0, x)) : powf(x, 2.2)
    }

    @inline(__always) static func f(_ t: Float) -> Float {
        t > 0.008856 ? (t <= 1 ? table(cbrtTable, t) : cbrt(t)) : (7.787 * t + 16.0 / 116.0)
    }

    @inline(__always) static func finv(_ t: Float) -> Float {
        let t3 = t * t * t
        return t3 > 0.008856 ? t3 : (t - 16.0 / 116.0) / 7.787
    }

    @inline(__always) static func lab(_ r0: Float, _ g0: Float, _ b0: Float, gamma: Bool) -> (Float, Float, Float) {
        var r = max(0, r0), g = max(0, g0), b = max(0, b0)
        if gamma {
            r = gamma22(r); g = gamma22(g); b = gamma22(b)
        }
        let xr: Float = 0.4124 * r + 0.3576 * g + 0.1805 * b
        let yr: Float = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let zr: Float = 0.0193 * r + 0.1192 * g + 0.9505 * b
        let fx = f(xr / 0.95047), fy = f(yr), fz = f(zr / 1.08883)
        return (116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz))
    }

    /// Linear RGB of a Lab colour, not limited to 0…1.
    @inline(__always) static func linear(_ L: Float, _ a: Float, _ bb: Float) -> (Float, Float, Float) {
        let fy: Float = (L + 16) / 116
        let fx: Float = fy + a / 500
        let fz: Float = fy - bb / 200
        let x: Float = finv(fx) * 0.95047
        let y: Float = finv(fy)
        let z: Float = finv(fz) * 1.08883
        return (3.2406 * x - 1.5372 * y - 0.4986 * z,
                -0.9689 * x + 1.8758 * y + 0.0415 * z,
                0.0557 * x - 0.2040 * y + 1.0570 * z)
    }

    /// Lab → RGB with gamut mapping instead of cutting each channel:
    /// negative channels are removed by lowering the chroma at the same L and hue, and values above 1
    /// are handled by `protection` (see `protect`).
    @inline(__always) static func rgb(_ L: Float, _ a: Float, _ bb: Float, gamma: Bool,
                                      protection: ColorProtection = .lightness, knee: Float = 1) -> (Float, Float, Float) {
        var (r, g, b) = linear(L, a, bb)
        if protection != .clip && min(r, min(g, b)) < 0 {
            // largest chroma factor k in 0…1 with no negative channel (bisection)
            var lo: Float = 0, hi: Float = 1
            for _ in 0..<8 {   // 1/256 chroma precision is plenty
                let k = (lo + hi) / 2
                let t = linear(L, a * k, bb * k)
                if min(t.0, min(t.1, t.2)) >= 0 { lo = k } else { hi = k }
            }
            (r, g, b) = linear(L, a * lo, bb * lo)
        }
        r = max(0, r); g = max(0, g); b = max(0, b)
        if gamma {
            r = powf(r, 1 / 2.2); g = powf(g, 1 / 2.2); b = powf(b, 1 / 2.2)
        }
        return protect(r, g, b, protection, knee: knee)
    }

    /// Brings values above 1 back into range.
    /// - soft: every channel gets the same soft shoulder on its own (keeps the other channels' detail).
    /// - colour: scales all three channels by the same factor, so hue and saturation stay; the brightest
    ///   channel follows a soft shoulder above `knee` (slope 1 at the knee, reaching 1 only at infinity),
    ///   so there are no flat white patches.
    /// - lightness: mixes toward the pixel's own grey (mean) just enough that no channel exceeds 1.
    /// - clip: cuts each channel at 1.
    @inline(__always) static func protect(_ r0: Float, _ g0: Float, _ b0: Float, _ mode: ColorProtection,
                                          knee: Float) -> (Float, Float, Float) {
        var r = max(0, r0), g = max(0, g0), b = max(0, b0)
        let m = max(r, max(g, b))
        switch mode {
        case .clip:
            return (min(1, r), min(1, g), min(1, b))
        case .soft:
            let k = min(0.999, max(0.3, knee))
            @inline(__always) func roll(_ v: Float) -> Float {
                guard v > k else { return v }
                let x = (v - k) / (1 - k)
                return k + (1 - k) * x / (1 + x)
            }
            return (roll(r), roll(g), roll(b))
        case .colour:
            let k = min(0.999, max(0.3, knee))
            guard m > k else { return (r, g, b) }
            let x = (m - k) / (1 - k)
            let target = k + (1 - k) * x / (1 + x)
            let s = target / m
            return (r * s, g * s, b * s)
        case .lightness:
            guard m > 1 else { return (r, g, b) }
            let l = min(1, (r + g + b) / 3)
            let t = m - l > 1e-6 ? (1 - l) / (m - l) : 0
            r = l + (r - l) * t; g = l + (g - l) * t; b = l + (b - l) * t
            return (min(1, r), min(1, g), min(1, b))
        }
    }

    /// L* (0…100) of a gray value.
    @inline(__always) static func lightness(gray v: Float, gamma: Bool) -> Float {
        let y = gamma ? powf(max(0, v), 2.2) : max(0, v)
        return 116 * f(y) - 16
    }
}

enum Filters {
    /// Mirror index ("reflect" border mode: d c b a | a b c d).
    @inline(__always) static func reflect(_ i: Int, _ n: Int) -> Int {
        var j = i
        if j < 0 { j = -j - 1 }
        if j >= n { j = 2 * n - j - 1 }
        return min(max(j, 0), n - 1)
    }

    /// Separable convolution with an odd kernel whose taps are `step` pixels apart (à trous when step > 1).
    static func convolve(_ src: [Float], width w: Int, height h: Int, kernel k: [Float], step: Int = 1) -> [Float] {
        if step == 1, k.count >= 3, k.count % 2 == 1, let k0 = k.first, k.allSatisfy({ $0 == k0 }),
           w > k.count, h > k.count {
            return boxBlur(src, width: w, height: h, radius: k.count / 2, weight: k0)
        }
        let r = k.count / 2
        var tmp = [Float](repeating: 0, count: src.count)
        var out = [Float](repeating: 0, count: src.count)
        src.withUnsafeBufferPointer { sb in
            tmp.withUnsafeMutableBufferPointer { tb in
                guard let s = sb.baseAddress, let t = tb.baseAddress else { return }
                Par.rows(h) { rows in
                    for y in rows {
                        let row = y * w
                        for x in 0..<w {
                            var acc: Float = 0
                            for j in -r...r {
                                acc += k[j + r] * s[row + Filters.reflect(x + j * step, w)]
                            }
                            t[row + x] = acc
                        }
                    }
                }
            }
        }
        tmp.withUnsafeBufferPointer { tb in
            out.withUnsafeMutableBufferPointer { ob in
                guard let t = tb.baseAddress, let o = ob.baseAddress else { return }
                Par.rows(h) { rows in
                    for y in rows {
                        for x in 0..<w {
                            var acc: Float = 0
                            for j in -r...r {
                                acc += k[j + r] * t[Filters.reflect(y + j * step, h) * w + x]
                            }
                            o[y * w + x] = acc
                        }
                    }
                }
            }
        }
        return out
    }

    /// The same as `convolve` with a flat kernel (all taps `weight`), by running sums: the cost no longer
    /// grows with the kernel size. Used by the 5 and 7 px blurs that Match Reference runs for every candidate.
    static func boxBlur(_ src: [Float], width w: Int, height h: Int, radius r: Int, weight kv: Float) -> [Float] {
        var tmp = [Float](repeating: 0, count: src.count)
        var out = [Float](repeating: 0, count: src.count)
        src.withUnsafeBufferPointer { sb in
        tmp.withUnsafeMutableBufferPointer { tb in
            guard let s = sb.baseAddress, let t = tb.baseAddress else { return }
            // rows
            Par.rows(h) { rows in
                for y in rows {
                    let row = s + y * w, o = t + y * w
                    var acc: Float = 0
                    for j in -r...r { acc += row[Filters.reflect(j, w)] }
                    o[0] = acc * kv
                    for x in 1..<w {
                        acc += row[Filters.reflect(x + r, w)] - row[Filters.reflect(x - 1 - r, w)]
                        o[x] = acc * kv
                    }
                }
            }
        }
        }
        tmp.withUnsafeBufferPointer { tb in
        out.withUnsafeMutableBufferPointer { ob in
            guard let t = tb.baseAddress, let o = ob.baseAddress else { return }
            // columns, in strips of columns (each thread runs down its strip row by row)
            let strips = max(1, min(16, w / 32))
            DispatchQueue.concurrentPerform(iterations: strips) { p in
                let x0 = p * w / strips, x1 = (p + 1) * w / strips
                let cw = x1 - x0
                var acc = [Float](repeating: 0, count: cw)
                for j in -r...r {
                    let rr = Filters.reflect(j, h) * w + x0
                    for x in 0..<cw { acc[x] += t[rr + x] }
                }
                for x in 0..<cw { o[x0 + x] = acc[x] * kv }
                for y in 1..<h {
                    let add = Filters.reflect(y + r, h) * w + x0, sub = Filters.reflect(y - 1 - r, h) * w + x0
                    let row = y * w + x0
                    for x in 0..<cw {
                        acc[x] += t[add + x] - t[sub + x]
                        o[row + x] = acc[x] * kv
                    }
                }
            }
        }
        }
        return out
    }

    /// Sorted sample of a plane (at most `maxSamples` values).
    static func sortedSample(_ p: [Float], maxSamples: Int = 500_000) -> [Float] {
        let step = max(1, p.count / maxSamples)
        var s: [Float] = []
        s.reserveCapacity(p.count / step + 1)
        var i = 0
        while i < p.count { s.append(p[i]); i += step }
        s.sort()
        return s
    }

    @inline(__always) static func quantile(_ sorted: [Float], _ q: Double) -> Float {
        guard !sorted.isEmpty else { return 0 }
        let i = Int(Double(sorted.count - 1) * min(1, max(0, q)))
        return sorted[i]
    }
}

// MARK: - NarrowbandNormalization

enum NBNPalette: String, CaseIterable, Identifiable, Codable {
    case sho = "SHO", hoo = "HOO", hso = "HSO", hos = "HOS", oss = "OSS", ohh = "OHH"
    case osh = "OSH", ohs = "OHS", hss = "HSS"
    case realistic1 = "Realistic 1", realistic2 = "Realistic 2", foraxx = "Foraxx"
    case custom = "Custom mix"
    /// Colour looked up from the local line ratios (SII/Hα, OIII/Hα) and brightness, learned from a
    /// reference by Match Reference.
    case ratio = "Ratio palette"
    var id: String { rawValue }

    /// Two-line palettes repeat a line in green and blue, so a synthetic green can be blended in.
    var usesSyntheticGreen: Bool {
        switch self {
        case .hoo, .ohh, .oss, .hss: return true
        default: return false
        }
    }

    var help: String {
        switch self {
        case .sho: return "R = SII, G = Hα, B = OIII (Hubble palette)"
        case .hoo: return "R = Hα, G = OIII, B = OIII"
        case .hso: return "R = Hα, G = SII, B = OIII"
        case .hos: return "R = Hα, G = OIII, B = SII (CFHT palette)"
        case .oss: return "R = OIII, G = SII, B = SII"
        case .ohh: return "R = OIII, G = Hα, B = Hα"
        case .osh: return "R = OIII, G = SII, B = Hα"
        case .ohs: return "R = OIII, G = Hα, B = SII"
        case .hss: return "R = Hα, G = SII, B = SII"
        case .realistic1: return "R = 0.5 Hα + 0.5 SII, G = 0.3 Hα + 0.7 OIII, B = OIII"
        case .realistic2: return "R = 0.7 Hα + 0.3 SII, G = 0.3 SII + 0.7 OIII, B = OIII"
        case .foraxx: return "Dynamic Foraxx palette: the mix follows the local OIII and Hα strength"
        case .custom: return "R, G and B as your own mix of SII, Hα and OIII (set below, or found by Match Reference)"
        case .ratio: return "Each place gets the colour a reference image shows where the lines have the same SII/Hα and OIII/Hα ratios and brightness (learned by Match Reference; SHO until then)"
        }
    }
}

enum NBNLightness: String, CaseIterable, Identifiable, Codable {
    case off = "Off", original = "Original", ha = "Ha", sii = "SII", oiii = "OIII"
    /// A weighted mix of the three lines (`lightMix`), e.g. bright where OIII is, dim where only SII is.
    case mix = "Line mix"
    var id: String { rawValue }
}

enum NBNBlendMode: String, CaseIterable, Identifiable, Codable {
    case mode1 = "Mode1", mode2 = "Mode2", mode3 = "Mode3", mode4 = "Mode4"
    var id: String { rawValue }

    var help: String {
        switch self {
        case .mode1: return "Linear mix of the two lines"
        case .mode2: return "Lighten: the brighter line wins"
        case .mode3: return "Screen blend"
        case .mode4: return "Geometric mean of the two lines"
        }
    }
}

struct NBNParams: Equatable, Codable {
    var palette: NBNPalette = .sho
    var lightness: NBNLightness = .off
    var blendMode: NBNBlendMode = .mode1
    var blendAmount = 0.6
    var scnr = 0.0
    var oiiiBoost = 1.0
    var siiBoost = 1.0
    var shadowPoint = 0.0
    var highlightReduction = 1.0
    var brightness = 1.0
    /// How colours brighter than 1 (after boosts / lightness replacement) are brought back into range.
    var protection: ColorProtection = .soft
    /// Where the soft shoulder starts.
    var knee = 0.8
    /// Custom mix: R, G, B rows × SII, Hα, OIII columns (starts as SHO).
    var mix: [Double] = [1, 0, 0,  0, 1, 0,  0, 0, 1]
    /// Custom mix: a constant added to R, G and B (lifts or lowers a channel's floor).
    var mixOffset: [Double] = [0, 0, 0]
    /// Custom mix, curved part (fitted by Match Reference): per channel S², H², O², S·H, S·O, H·O.
    /// Lets the colour depend on brightness, e.g. bright fronts gold while fainter gas turns blue.
    var mixQuad: [Double] = []
    /// Weights of SII, Hα and OIII for the "Line mix" lightness.
    var lightMix: [Double] = [0.25, 0.5, 0.25]
    /// Black point per line (SII, Hα, OIII), 0…0.8 of the normalised level: a line then only colours
    /// where it is strong (e.g. SII only on the bright wall, not in the faint gas).
    var lineBlack: [Double] = [0, 0, 0]
    /// Ratio palette: colour table (a*, b* per cell; SII/Hα × OIII/Hα × brightness, `RatioLUT.size`) and the
    /// ranges of log2 SII/Hα, log2 OIII/Hα and brightness it covers (lo, hi each).
    var ratioLUT: [Double] = []
    var ratioRange: [Double] = []

    init() {}

    private enum CodingKeys: String, CodingKey {
        case palette, lightness, blendMode, blendAmount, scnr, oiiiBoost, siiBoost, shadowPoint
        case highlightReduction, brightness, protection, knee, mix, mixOffset, mixQuad, lightMix, lineBlack
        case ratioLUT, ratioRange
    }

    /// Tolerant decoding, so recipes saved before new options existed still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ k: CodingKeys, _ d: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? d }
        let d = NBNParams()
        palette = v(.palette, d.palette); lightness = v(.lightness, d.lightness)
        blendMode = v(.blendMode, d.blendMode); blendAmount = v(.blendAmount, d.blendAmount)
        scnr = v(.scnr, d.scnr); oiiiBoost = v(.oiiiBoost, d.oiiiBoost); siiBoost = v(.siiBoost, d.siiBoost)
        shadowPoint = v(.shadowPoint, d.shadowPoint); highlightReduction = v(.highlightReduction, d.highlightReduction)
        brightness = v(.brightness, d.brightness)
        protection = v(.protection, d.protection); knee = v(.knee, d.knee)
        mix = v(.mix, d.mix)
        if mix.count != 9 { mix = d.mix }
        mixOffset = v(.mixOffset, d.mixOffset)
        if mixOffset.count != 3 { mixOffset = d.mixOffset }
        mixQuad = v(.mixQuad, d.mixQuad)
        if mixQuad.count != 18 { mixQuad = [] }
        lightMix = v(.lightMix, d.lightMix)
        if lightMix.count != 3 { lightMix = d.lightMix }
        lineBlack = v(.lineBlack, d.lineBlack)
        if lineBlack.count != 3 { lineBlack = d.lineBlack }
        ratioLUT = v(.ratioLUT, d.ratioLUT); ratioRange = v(.ratioRange, d.ratioRange)
        if ratioLUT.count != RatioLUT.count || ratioRange.count != 6 { ratioLUT = []; ratioRange = [] }
    }
}

/// The three narrowband lines, same size.
struct NBNLines {
    var h: [Float]
    var s: [Float]
    var o: [Float]
    var width: Int
    var height: Int
    /// The lines' statistics (H, S, O), computed once: they depend only on the lines, and NarrowbandNormalization
    /// otherwise sorts every line again for each render (thousands of times during Match Reference).
    var stats: [NBNOp.LineStats]? = nil

    /// The same lines with their statistics computed.
    func withStats() -> NBNLines {
        var l = self
        l.stats = NBNOp.lineStats(self)
        return l
    }

    func downsampled(maxSide: Int) -> NBNLines {
        let img = AstroImage.fromPlanes([h, s, o], width: width, height: height)
        let d = Preview.downsample(img, maxSide: maxSide)
        return NBNLines(h: d.plane(0), s: d.plane(1), o: d.plane(2), width: d.width, height: d.height)
    }
}

enum NBNOp {
    /// S, H and O from the "Generate S, H, O" files, or (fallback) from the channels of the combined image (R = S, G = H, B = O).
    static func loadLines(_ urls: [URL]?, baseURL: URL) throws -> NBNLines {
        if let urls, urls.count == 3 {
            let s = try FITS.read(urls[0]), h = try FITS.read(urls[1]), o = try FITS.read(urls[2])
            if s.width == h.width, s.width == o.width, s.height == h.height, s.height == o.height {
                return NBNLines(h: h.plane(0), s: s.plane(0), o: o.plane(0), width: h.width, height: h.height)
            }
        }
        let base = try FITS.read(baseURL)
        guard base.channels >= 3 else {
            throw ImageFileError.unsupported("NarrowbandNormalization needs a color (SHO) image or the S, H and O files.")
        }
        return NBNLines(h: base.plane(1), s: base.plane(0), o: base.plane(2), width: base.width, height: base.height)
    }

    /// Midtones balance m for which mtf(m, x) = t.
    @inline(__always) static func midtone(x: Float, target t: Float) -> Float {
        let d = 2 * x * t - t - x
        if abs(d) < 1e-9 { return 0.5 }
        return x * (t - 1) / d
    }

    /// VeraLux Alchemy statistics of one line.
    struct LineStats {
        var median: Float
        /// 99.5th percentile − median.
        var strength: Float
        /// Normalized MAD (noise).
        var sigma: Float
    }

    static func stats(_ p: [Float]) -> LineStats {
        let sorted = Filters.sortedSample(p, maxSamples: 1_000_000)
        let med = Filters.quantile(sorted, 0.5)
        let peak = Filters.quantile(sorted, 0.995)
        var dev = sorted.map { abs($0 - med) }
        dev.sort()
        return LineStats(median: med, strength: max(1e-9, peak - med), sigma: 1.4826 * Filters.quantile(dev, 0.5))
    }

    /// Linear fit (VeraLux Alchemy): the background is moved onto the reference median and the signal
    /// is scaled about it so its strength matches the reference; then an optional common black point.
    static func fit(_ p: [Float], _ st: LineStats, to ref: LineStats, boost: Float, black: Float) -> [Float] {
        let g = ref.strength / st.strength * min(100, max(0.01, boost))
        let m = st.median, mr = ref.median
        let scale = 1 / max(1e-6, 1 - black)
        var out = [Float](repeating: 0, count: p.count)
        p.withUnsafeBufferPointer { sb in
            out.withUnsafeMutableBufferPointer { ob in
                guard let s = sb.baseAddress, let o = ob.baseAddress else { return }
                Par.ranges(p.count) { r in
                    // not cut at 1: bright areas are brought back by the colour protection at the end
                    for i in r { o[i] = min(8, max(0, ((s[i] - m) * g + mr - black) * scale)) }
                }
            }
        }
        return out
    }

    /// H, S and O statistics: the cached ones, else computed (the three at the same time).
    static func lineStats(_ lines: NBNLines) -> [LineStats] {
        if let c = lines.stats, c.count == 3 { return c }
        var st = [LineStats](repeating: LineStats(median: 0, strength: 1, sigma: 0), count: 3)
        st.withUnsafeMutableBufferPointer { sb in
            let base = sb.baseAddress!
            DispatchQueue.concurrentPerform(iterations: 3) { k in
                base[k] = stats(k == 0 ? lines.h : (k == 1 ? lines.s : lines.o))
            }
        }
        return st
    }

    /// SII, Hα and OIII after the Alchemy normalisation (boosts and shadow point applied), as mixed.
    static func normalized(_ lines: NBNLines, _ p: NBNParams) -> (s: [Float], h: [Float], o: [Float]) {
        let st = lineStats(lines)
        let hS = st[0], sS = st[1], oS = st[2]
        let black = Float(min(1, max(0, p.shadowPoint))) * max(0, hS.median - 2.8 * hS.sigma)
        let lb = p.lineBlack.count == 3 ? p.lineBlack : [0, 0, 0]
        return (cut(fit(lines.s, sS, to: hS, boost: Float(p.siiBoost), black: black), lb[0]),
                cut(fit(lines.h, hS, to: hS, boost: 1, black: black), lb[1]),
                cut(fit(lines.o, oS, to: hS, boost: Float(p.oiiiBoost), black: black), lb[2]))
    }

    /// The line's own black point: (x − b) / (1 − b), nothing below b.
    static func cut(_ x: [Float], _ b0: Double) -> [Float] {
        let b = Float(min(0.8, max(0, b0)))
        guard b > 0 else { return x }
        let inv = 1 / (1 - b)
        return Par.fill(x.count) { i in max(0, (x[i] - b) * inv) }
    }

    static func apply(_ lines: NBNLines, original: AstroImage?, _ p: NBNParams) -> AstroImage {
        let n = lines.width * lines.height
        // the three line statistics (sorting) at the same time
        let st = lineStats(lines)
        let hS = st[0], sS = st[1], oS = st[2]
        // Shadow point: 0 keeps the background level, 1 moves the black point to Hα's noise floor (median − 2.8σ).
        let shadow = Float(min(1, max(0, p.shadowPoint)))
        let black = shadow * max(0, hS.median - 2.8 * hS.sigma)
        let lb = p.lineBlack.count == 3 ? p.lineBlack : [0, 0, 0]
        let hN = cut(fit(lines.h, hS, to: hS, boost: 1, black: black), lb[1])
        let sN = cut(fit(lines.s, sS, to: hS, boost: Float(p.siiBoost), black: black), lb[0])
        let oN = cut(fit(lines.o, oS, to: hS, boost: Float(p.oiiiBoost), black: black), lb[2])

        var out = AstroImage(width: lines.width, height: lines.height, channels: 3)
        var palette = p.palette
        // Ratio palette: a*, b* per pixel from the colour table (SHO when no table has been learned)
        var ratioA: [Float] = [], ratioB: [Float] = []
        if palette == .ratio {
            if let t = RatioLUT(p) {
                (ratioA, ratioB) = t.colours(s: sN, h: hN, o: oN, width: lines.width, height: lines.height)
            } else {
                palette = .sho
            }
        }
        let mx = (p.mix.count == 9 ? p.mix : NBNParams().mix).map { Float($0) }
        let mo = (p.mixOffset.count == 3 ? p.mixOffset : [0, 0, 0]).map { Float($0) }
        let mq = p.mixQuad.count == 18 ? p.mixQuad.map { Float($0) } : [Float](repeating: 0, count: 18)
        let quad = p.mixQuad.count == 18
        let synth = palette.usesSyntheticGreen
        let mode = p.blendMode
        let amount = Float(p.blendAmount)
        let scnr = Float(min(1, max(0, p.scnr)))
        let hlr = Float(max(0.05, p.highlightReduction))
        let mHL: Float = 0.5 / hlr
        let bright = Float(max(0.05, p.brightness))
        let lightMode = p.lightness
        let lm = (p.lightMix.count == 3 ? p.lightMix : NBNParams().lightMix).map { Float($0) }
        let prot = p.protection
        let knee = Float(p.knee)
        var orig = original
        if let o = orig, o.width != lines.width || o.height != lines.height || o.channels < 3 { orig = nil }
        let origPixels = orig?.pixels ?? []
        let useOrig = orig != nil

        hN.withUnsafeBufferPointer { hb in
        sN.withUnsafeBufferPointer { sb in
        oN.withUnsafeBufferPointer { ob in
        lines.h.withUnsafeBufferPointer { rawH in
        lines.s.withUnsafeBufferPointer { rawS in
        lines.o.withUnsafeBufferPointer { rawO in
        origPixels.withUnsafeBufferPointer { orb in
        ratioA.withUnsafeBufferPointer { rab in
        ratioB.withUnsafeBufferPointer { rbb in
        out.pixels.withUnsafeMutableBufferPointer { db in
            guard let hp = hb.baseAddress, let sp = sb.baseAddress, let op = ob.baseAddress,
                  let rh = rawH.baseAddress, let rs = rawS.baseAddress, let ro = rawO.baseAddress,
                  let d = db.baseAddress else { return }
            let orp = orb.baseAddress
            let rap = rab.baseAddress, rbp = rbb.baseAddress
            Par.ranges(n) { range in
                for i in range {
                    let H = hp[i]
                    let S = sp[i]
                    let O = op[i]
                    var r: Float, g: Float, b: Float
                    switch palette {
                    case .sho: r = S; g = H; b = O
                    case .hoo: r = H; g = O; b = O
                    case .hso: r = H; g = S; b = O
                    case .hos: r = H; g = O; b = S
                    case .oss: r = O; g = S; b = S
                    case .ohh: r = O; g = H; b = H
                    case .osh: r = O; g = S; b = H
                    case .ohs: r = O; g = H; b = S
                    case .hss: r = H; g = S; b = S
                    case .realistic1:
                        r = 0.5 * H + 0.5 * S; g = 0.3 * H + 0.7 * O; b = O
                    case .realistic2:
                        r = 0.7 * H + 0.3 * S; g = 0.3 * S + 0.7 * O; b = O
                    case .custom:
                        r = mo[0] + mx[0] * S + mx[1] * H + mx[2] * O
                        g = mo[1] + mx[3] * S + mx[4] * H + mx[5] * O
                        b = mo[2] + mx[6] * S + mx[7] * H + mx[8] * O
                        if quad {
                            let t0 = S * S, t1 = H * H, t2 = O * O, t3 = S * H, t4 = S * O, t5 = H * O
                            r += mq[0] * t0 + mq[1] * t1 + mq[2] * t2 + mq[3] * t3 + mq[4] * t4 + mq[5] * t5
                            g += mq[6] * t0 + mq[7] * t1 + mq[8] * t2 + mq[9] * t3 + mq[10] * t4 + mq[11] * t5
                            b += mq[12] * t0 + mq[13] * t1 + mq[14] * t2 + mq[15] * t3 + mq[16] * t4 + mq[17] * t5
                        }
                        r = max(0, r); g = max(0, g); b = max(0, b)
                    case .ratio:
                        if let rap, let rbp {
                            let gray = clamp01(0.25 * S + 0.5 * H + 0.25 * O)
                            (r, g, b) = ColorMath.rgb(ColorMath.lightness(gray: gray, gamma: true), rap[i], rbp[i],
                                                      gamma: true, protection: .lightness)
                        } else { r = S; g = H; b = O }
                    case .foraxx:
                        let t = powf(O, 1 - O)
                        r = t * S + (1 - t) * H
                        let ho = H * O
                        let u = powf(ho, 1 - ho)
                        g = u * H + (1 - u) * O
                        b = O
                    }
                    if synth {
                        // Synthetic green: blend the red line into green.
                        let other = r
                        let blended: Float
                        switch mode {
                        case .mode1: blended = other
                        case .mode2: blended = max(g, other)
                        case .mode3: blended = 1 - (1 - g) * (1 - other)
                        case .mode4: blended = (g * other).squareRoot()
                        }
                        g = g + (blended - g) * amount
                    }
                    if scnr > 0 {
                        // SCNR, average neutral
                        let m = min(g, (r + b) * 0.5)
                        g = g + (m - g) * scnr
                    }
                    if lightMode != .off {
                        var newL: Float = -1
                        switch lightMode {
                        case .off: break
                        case .original:
                            if useOrig, let q = orp {
                                newL = ColorMath.lab(q[i], q[n + i], q[2 * n + i], gamma: true).0
                            }
                        case .ha: newL = ColorMath.lightness(gray: rh[i], gamma: true)
                        case .sii: newL = ColorMath.lightness(gray: rs[i], gamma: true)
                        case .oiii: newL = ColorMath.lightness(gray: ro[i], gamma: true)
                        case .mix: newL = ColorMath.lightness(gray: clamp01(lm[0] * rs[i] + lm[1] * rh[i] + lm[2] * ro[i]), gamma: true)
                        }
                        if newL >= 0 {
                            let lab = ColorMath.lab(r, g, b, gamma: true)
                            (r, g, b) = ColorMath.rgb(newL, lab.1, lab.2, gamma: true, protection: prot, knee: knee)
                        } else {
                            (r, g, b) = ColorMath.protect(r, g, b, prot, knee: knee)
                        }
                    } else {
                        (r, g, b) = ColorMath.protect(r, g, b, prot, knee: knee)
                    }
                    if hlr != 1 {
                        r = 1 - Stretch.mtf(mHL, 1 - r)
                        g = 1 - Stretch.mtf(mHL, 1 - g)
                        b = 1 - Stretch.mtf(mHL, 1 - b)
                    }
                    if bright != 1 {
                        r = bright * r / ((bright - 1) * r + 1)
                        g = bright * g / ((bright - 1) * g + 1)
                        b = bright * b / ((bright - 1) * b + 1)
                    }
                    d[i] = clamp01(r)
                    d[n + i] = clamp01(g)
                    d[2 * n + i] = clamp01(b)
                }
            }
        }
        }
        }
        }
        }
        }
        }
        }
        }
        }
        return out
    }
}

/// The Ratio palette's colour table: a*, b* (display Lab) by log2 SII/Hα, log2 OIII/Hα and brightness
/// of the normalised lines, smoothed over 7 px so the ratios are not just noise.
struct RatioLUT {
    static let nu = 16, nv = 16, ng = 6
    static var count: Int { 2 * nu * nv * ng }
    static let eps: Float = 0.02
    var lut: [Float]          // [a, b] per cell, index ((iu * nv + iv) * ng + ig) * 2
    var range: [Float]        // uLo, uHi, vLo, vHi, gLo, gHi

    init?(_ p: NBNParams) {
        guard p.ratioLUT.count == Self.count, p.ratioRange.count == 6 else { return nil }
        lut = p.ratioLUT.map { Float($0) }; range = p.ratioRange.map { Float($0) }
    }
    init(lut: [Float], range: [Float]) { self.lut = lut; self.range = range }

    /// Ratio and brightness coordinates (cell units) of every pixel, from the normalised lines.
    static func coords(s: [Float], h: [Float], o: [Float], width: Int, height: Int, range r: [Float]?)
        -> (u: [Float], v: [Float], g: [Float]) {
        let k = [Float](repeating: 1 / 7, count: 7)
        let S = Filters.convolve(s, width: width, height: height, kernel: k)
        let H = Filters.convolve(h, width: width, height: height, kernel: k)
        let O = Filters.convolve(o, width: width, height: height, kernel: k)
        let n = width * height
        var u = [Float](repeating: 0, count: n), v = u, g = u
        u.withUnsafeMutableBufferPointer { ub in
        v.withUnsafeMutableBufferPointer { vb in
        g.withUnsafeMutableBufferPointer { gb in
            let pu = ub.baseAddress!, pv = vb.baseAddress!, pg = gb.baseAddress!
            Par.ranges(n) { rg in
                for i in rg {
                    pu[i] = log2((S[i] + eps) / (H[i] + eps))
                    pv[i] = log2((O[i] + eps) / (H[i] + eps))
                    pg[i] = min(1, max(0, 0.25 * S[i] + 0.5 * H[i] + 0.25 * O[i]))
                }
            }
        }
        }
        }
        guard let r = r else { return (u, v, g) }
        func cell(_ x: Float, _ lo: Float, _ hi: Float, _ m: Int) -> Float {
            min(Float(m - 1), max(0, (x - lo) / max(1e-6, hi - lo) * Float(m - 1)))
        }
        return (u.map { cell($0, r[0], r[1], nu) }, v.map { cell($0, r[2], r[3], nv) }, g.map { cell($0, r[4], r[5], ng) })
    }

    /// Trilinear lookup.
    @inline(__always) func lookup(_ cu: Float, _ cv: Float, _ cg: Float) -> (Float, Float) {
        let nv = Self.nv, ng = Self.ng
        let iu = min(Self.nu - 2, Int(cu)), iv = min(nv - 2, Int(cv)), ig = min(max(0, ng - 2), Int(cg))
        let fu = cu - Float(iu), fv = cv - Float(iv), fg = ng > 1 ? cg - Float(ig) : 0
        var a: Float = 0, b: Float = 0
        for du in 0...1 { for dv in 0...1 { for dg in 0...(ng > 1 ? 1 : 0) {
            let w = (du == 0 ? 1 - fu : fu) * (dv == 0 ? 1 - fv : fv) * (ng > 1 ? (dg == 0 ? 1 - fg : fg) : 1)
            let k = (((iu + du) * nv + iv + dv) * ng + ig + dg) * 2
            a += w * lut[k]; b += w * lut[k + 1]
        } } }
        return (a, b)
    }

    func colours(s: [Float], h: [Float], o: [Float], width: Int, height: Int) -> ([Float], [Float]) {
        let (u, v, g) = Self.coords(s: s, h: h, o: o, width: width, height: height, range: range)
        let n = width * height
        var A = [Float](repeating: 0, count: n), B = A
        A.withUnsafeMutableBufferPointer { ab in
        B.withUnsafeMutableBufferPointer { bb in
            let pa = ab.baseAddress!, pb = bb.baseAddress!
            Par.ranges(n) { rg in
                for i in rg { (pa[i], pb[i]) = lookup(u[i], v[i], g[i]) }
            }
        }
        }
        return (A, B)
    }
}

// MARK: - Curves (VeraLux Curves)

struct CurvePoint: Hashable, Codable {
    var x: Double
    var y: Double
}

enum CurveDomain: String, CaseIterable, Identifiable, Codable {
    case rgbk = "RGB/K", red = "Red", green = "Green", blue = "Blue"
    case luminance = "Luminance", chrominance = "Chrominance", saturation = "Saturation"
    var id: String { rawValue }
}

/// Akima spline through the control points; flat outside the first and last point, clipped to 0…1.
struct AkimaSpline {
    let xs: [Double]
    let ys: [Double]
    let ts: [Double]

    static func clean(_ pts: [CurvePoint]) -> [CurvePoint] {
        var p = pts.map { CurvePoint(x: min(1, max(0, $0.x)), y: min(1, max(0, $0.y))) }
        if p.isEmpty { return [CurvePoint(x: 0, y: 0), CurvePoint(x: 1, y: 1)] }
        p.sort { $0.x < $1.x }
        for i in 1..<max(1, p.count) where p[i].x <= p[i - 1].x {
            p[i].x = p[i - 1].x + 1e-6
        }
        return p
    }

    init(_ points: [CurvePoint]) {
        let p = Self.clean(points)
        let x = p.map(\.x), y = p.map(\.y)
        let n = x.count
        var t = [Double](repeating: 0, count: n)
        if n >= 3 {
            // m[k + 2] is the slope of segment k, for k = -2 … n (ends extrapolated linearly).
            var m = [Double](repeating: 0, count: n + 3)
            for k in 0..<(n - 1) { m[k + 2] = (y[k + 1] - y[k]) / (x[k + 1] - x[k]) }
            m[1] = 2 * m[2] - m[3]
            m[0] = 2 * m[1] - m[2]
            m[n + 1] = 2 * m[n] - m[n - 1]
            m[n + 2] = 2 * m[n + 1] - m[n]
            for i in 0..<n {
                let w1 = abs(m[i + 3] - m[i + 2]), w2 = abs(m[i + 1] - m[i])
                t[i] = (w1 + w2) < 1e-12 ? 0.5 * (m[i + 1] + m[i + 2]) : (w1 * m[i + 1] + w2 * m[i + 2]) / (w1 + w2)
            }
        } else if n == 2 {
            let s = (y[1] - y[0]) / max(1e-9, x[1] - x[0])
            t = [s, s]
        }
        xs = x; ys = y; ts = t
    }

    func callAsFunction(_ v: Double) -> Double {
        let n = xs.count
        guard n > 0 else { return v }
        if v <= xs[0] { return ys[0] }
        if v >= xs[n - 1] { return ys[n - 1] }
        var k = 0
        while k < n - 2 && v > xs[k + 1] { k += 1 }
        let h = xs[k + 1] - xs[k]
        let s = (v - xs[k]) / h
        let s2 = s * s, s3 = s2 * s
        let h00 = 2 * s3 - 3 * s2 + 1
        let h10 = s3 - 2 * s2 + s
        let h01 = -2 * s3 + 3 * s2
        let h11 = s3 - s2
        let r = h00 * ys[k] + h10 * h * ts[k] + h01 * ys[k + 1] + h11 * h * ts[k + 1]
        return min(1, max(0, r))
    }

    func lut(size: Int) -> [Float] {
        (0..<size).map { Float(self(Double($0) / Double(size - 1))) }
    }
}

/// Colour range mask: limits an edit to one range of hues (e.g. only the blue gas, or only the golden
/// edges), whatever their brightness. Greys are left alone; the mask is slightly smoothed so it follows
/// the nebula, not the pixel noise.
struct ColourRange: Equatable, Codable {
    var enabled = false
    /// Hue in degrees (CIE Lab: 0 red/magenta, ~70 yellow-orange, ~140 green, ~200 cyan, ~290 blue-violet).
    var center = 240.0
    /// Full width of the fully selected range, in degrees.
    var width = 60.0
    /// Soft edge on each side, in degrees.
    var feather = 30.0

    init() {}
    private enum CodingKeys: String, CodingKey { case enabled, center, width, feather }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ColourRange()
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? d.enabled
        center = (try? c.decodeIfPresent(Double.self, forKey: .center)) ?? d.center
        width = (try? c.decodeIfPresent(Double.self, forKey: .width)) ?? d.width
        feather = (try? c.decodeIfPresent(Double.self, forKey: .feather)) ?? d.feather
    }

    var label: String { String(format: "colour %.0f° ±%.0f°, feather %.0f°", center, width / 2, feather) }

    /// Weight per pixel (0…1), or nil when the range is off or the image has no colour.
    func weights(_ img: AstroImage) -> [Float]? {
        guard enabled, img.channels >= 3 else { return nil }
        let n = img.planeSize, px = img.pixels
        let c0 = Float(center), half = Float(max(1, width) / 2), fe = Float(max(0.5, feather))
        let raw = Par.fill(n) { i -> Float in
            let lab = ColorMath.lab(px[i], px[n + i], px[2 * n + i], gamma: true)
            let ch = (lab.1 * lab.1 + lab.2 * lab.2).squareRoot()
            let grey = min(1, max(0, (ch - 2) / 6))   // no hue to speak of below a chroma of ~2
            guard grey > 0 else { return 0 }
            var h = atan2f(lab.2, lab.1) * 180 / .pi
            if h < 0 { h += 360 }
            var d = abs(h - c0).truncatingRemainder(dividingBy: 360)
            d = min(d, 360 - d)
            let wv: Float = d <= half ? 1 : max(0, 1 - (d - half) / fe)
            return wv * grey
        }
        let k = [Float](repeating: 0.2, count: 5)
        return Filters.convolve(raw, width: img.width, height: img.height, kernel: k)
    }
}

struct CurvesParams: Equatable, Codable {
    static let identity = [CurvePoint(x: 0, y: 0), CurvePoint(x: 0.5, y: 0.5), CurvePoint(x: 1, y: 1)]
    var curves: [CurveDomain: [CurvePoint]] = [:]
    var rangeEnabled = false
    var rangeMin = 0.0
    var rangeMax = 1.0
    var feather = 0.25
    var colourRange = ColourRange()
    /// Drawn selection (rectangle, ellipse, custom, magic fill): restricts the range / colour mask further.
    var selection = SelectionMask()

    init() {}
    private enum CodingKeys: String, CodingKey { case curves, rangeEnabled, rangeMin, rangeMax, feather, colourRange, selection }
    /// Tolerant decoding, so recipes and projects saved before the colour range existed still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CurvesParams()
        curves = (try? c.decodeIfPresent([CurveDomain: [CurvePoint]].self, forKey: .curves)) ?? d.curves
        rangeEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .rangeEnabled)) ?? d.rangeEnabled
        rangeMin = (try? c.decodeIfPresent(Double.self, forKey: .rangeMin)) ?? d.rangeMin
        rangeMax = (try? c.decodeIfPresent(Double.self, forKey: .rangeMax)) ?? d.rangeMax
        feather = (try? c.decodeIfPresent(Double.self, forKey: .feather)) ?? d.feather
        colourRange = (try? c.decodeIfPresent(ColourRange.self, forKey: .colourRange)) ?? d.colourRange
        selection = (try? c.decodeIfPresent(SelectionMask.self, forKey: .selection)) ?? d.selection
    }

    func points(_ d: CurveDomain) -> [CurvePoint] { curves[d] ?? Self.identity }

    func isIdentity(_ d: CurveDomain) -> Bool {
        let p = AkimaSpline.clean(points(d))
        guard let first = p.first, let last = p.last, first.x < 1e-6, last.x > 1 - 1e-6 else { return false }
        return p.allSatisfy { abs($0.x - $0.y) < 1e-6 }
    }

    var isIdentity: Bool { CurveDomain.allCases.allSatisfy { isIdentity($0) } }
}

enum CurvesOp {
    static let lutSize = 4096

    @inline(__always) static func look(_ l: UnsafePointer<Float>, _ k: Int, _ v: Float) -> Float {
        let x = min(max(v, 0), 1) * Float(lutSize - 1)
        let i = Int(x)
        let base = l + k * lutSize
        if i >= lutSize - 1 { return base[lutSize - 1] }
        let f = x - Float(i)
        return base[i] + (base[i + 1] - base[i]) * f
    }

    /// Feathered window between `lo` and `hi` (two logistic edges).
    @inline(__always) static func rangeMask(_ lum: Float, _ lo: Float, _ hi: Float, _ fe: Float) -> Float {
        if fe < 1e-6 { return (lum >= lo && lum <= hi) ? 1 : 0 }
        let k: Float = 10 / fe
        let a = 1 / (1 + expf(-k * (lum - lo)))
        let b = 1 / (1 + expf(-k * (hi - lum)))
        return min(a, b)
    }

    /// Applies the curves in VeraLux order: RGB/K, R, G, B, Luminance, Chrominance, Saturation.
    static func apply(_ img: AstroImage, _ p: CurvesParams) -> AstroImage {
        let domains = CurveDomain.allCases
        let active = domains.map { !p.isIdentity($0) }
        if !active.contains(true) && !p.rangeEnabled { return img }
        var luts = [Float](repeating: 0, count: domains.count * lutSize)
        for (k, d) in domains.enumerated() where active[k] {
            let l = AkimaSpline(p.points(d)).lut(size: lutSize)
            for i in 0..<lutSize { luts[k * lutSize + i] = l[i] }
        }
        let aK = active[0], aR = active[1], aG = active[2], aB = active[3]
        let aL = active[4], aC = active[5], aS = active[6]
        let useMask = p.rangeEnabled
        let lo = Float(p.rangeMin), hi = Float(p.rangeMax), fe = Float(max(0, p.feather))
        let n = img.planeSize
        let mono = img.channels < 3
        let cw = p.colourRange.weights(img) ?? []
        let useColour = !cw.isEmpty
        let sel = p.selection.weights(img) ?? []
        let useSel = !sel.isEmpty
        var out = img
        luts.withUnsafeBufferPointer { lb in
        img.pixels.withUnsafeBufferPointer { sb in
        out.pixels.withUnsafeMutableBufferPointer { ob in
            guard let L = lb.baseAddress, let s = sb.baseAddress, let o = ob.baseAddress else { return }
            Par.ranges(n) { range in
                for i in range {
                    if mono {
                        let v0 = s[i]
                        var v = v0
                        if aK { v = CurvesOp.look(L, 0, v) }
                        if aL { v = CurvesOp.look(L, 4, v) }
                        if useMask || useColour || useSel {
                            var m: Float = useMask ? CurvesOp.rangeMask(v0, lo, hi, fe) : 1
                            if useColour { m *= cw[i] }
                            if useSel { m *= sel[i] }
                            v = v0 + (v - v0) * m
                        }
                        o[i] = v
                        continue
                    }
                    let r0 = s[i], g0 = s[n + i], b0 = s[2 * n + i]
                    var r = r0, g = g0, b = b0
                    if aK { r = CurvesOp.look(L, 0, r); g = CurvesOp.look(L, 0, g); b = CurvesOp.look(L, 0, b) }
                    if aR { r = CurvesOp.look(L, 1, r) }
                    if aG { g = CurvesOp.look(L, 2, g) }
                    if aB { b = CurvesOp.look(L, 3, b) }
                    if aL || aC {
                        var (l, a, bb) = ColorMath.lab(r, g, b, gamma: true)
                        if aL { l = CurvesOp.look(L, 4, l / 100) * 100 }
                        if aC {
                            let c = (a * a + bb * bb).squareRoot()
                            if c > 1e-6 {
                                let k = CurvesOp.look(L, 5, c / 128) * 128 / c
                                a *= k; bb *= k
                            }
                        }
                        (r, g, b) = ColorMath.rgb(l, a, bb, gamma: true)
                    }
                    if aS {
                        let mx = max(r, g, b), mn = min(r, g, b)
                        if mx > 1e-6 {
                            let sat = (mx - mn) / mx
                            if sat > 1e-6 {
                                let k = CurvesOp.look(L, 6, sat) / sat
                                r = mx - (mx - r) * k
                                g = mx - (mx - g) * k
                                b = mx - (mx - b) * k
                            }
                        }
                    }
                    if useMask || useColour || useSel {
                        var m: Float = useMask ? CurvesOp.rangeMask((r0 + g0 + b0) / 3, lo, hi, fe) : 1
                        if useColour { m *= cw[i] }
                        if useSel { m *= sel[i] }
                        r = r0 + (r - r0) * m
                        g = g0 + (g - g0) * m
                        b = b0 + (b - b0) * m
                    }
                    o[i] = clamp01(r)
                    o[n + i] = clamp01(g)
                    o[2 * n + i] = clamp01(b)
                }
            }
        }
        }
        }
        return out
    }

    /// The luminance-range mask (white = curves fully applied).
    static func mask(_ img: AstroImage, _ p: CurvesParams) -> AstroImage {
        let n = img.planeSize
        var out = AstroImage(width: img.width, height: img.height, channels: 1, fill: 1)
        let cw = p.colourRange.weights(img)
        let sel = p.selection.weights(img)
        guard p.rangeEnabled || cw != nil || sel != nil else { return out }
        if !p.rangeEnabled {
            let a = cw, b = sel
            out.pixels = Par.fill(n) { i in (a?[i] ?? 1) * (b?[i] ?? 1) }
            return out
        }
        let lo = Float(p.rangeMin), hi = Float(p.rangeMax), fe = Float(max(0, p.feather))
        let mono = img.channels < 3
        img.pixels.withUnsafeBufferPointer { sb in
            out.pixels.withUnsafeMutableBufferPointer { ob in
                guard let s = sb.baseAddress, let o = ob.baseAddress else { return }
                Par.ranges(n) { r in
                    for i in r {
                        let lum = mono ? s[i] : (s[i] + s[n + i] + s[2 * n + i]) / 3
                        o[i] = CurvesOp.rangeMask(lum, lo, hi, fe) * (cw?[i] ?? 1) * (sel?[i] ?? 1)
                    }
                }
            }
        }
        return out
    }

    /// Log-scaled histogram (0…1 per bin) of the values a domain's curve acts on.
    static func histogram(_ img: AstroImage, domain: CurveDomain, bins: Int = 256) -> [Float] {
        var h = [Double](repeating: 0, count: bins)
        let n = img.planeSize
        guard n > 0 else { return [] }
        let step = max(1, n / 300_000)
        let mono = img.channels < 3
        let top = Float(bins - 1)
        img.pixels.withUnsafeBufferPointer { s in
            var i = 0
            while i < n {
                if mono {
                    h[Int(clamp01(s[i]) * top)] += 1
                } else {
                    let r = s[i], g = s[n + i], b = s[2 * n + i]
                    switch domain {
                    case .rgbk:
                        h[Int(clamp01(r) * top)] += 1
                        h[Int(clamp01(g) * top)] += 1
                        h[Int(clamp01(b) * top)] += 1
                    case .red: h[Int(clamp01(r) * top)] += 1
                    case .green: h[Int(clamp01(g) * top)] += 1
                    case .blue: h[Int(clamp01(b) * top)] += 1
                    case .luminance:
                        h[Int(clamp01(ColorMath.lab(r, g, b, gamma: true).0 / 100) * top)] += 1
                    case .chrominance:
                        let lab = ColorMath.lab(r, g, b, gamma: true)
                        h[Int(clamp01((lab.1 * lab.1 + lab.2 * lab.2).squareRoot() / 128) * top)] += 1
                    case .saturation:
                        let mx = max(r, g, b), mn = min(r, g, b)
                        h[Int(clamp01(mx > 1e-6 ? (mx - mn) / mx : 0) * top)] += 1
                    }
                }
                i += step
            }
        }
        let mx = h.max() ?? 0
        guard mx > 0 else { return [Float](repeating: 0, count: bins) }
        let lm = log1p(mx)
        return h.map { Float(log1p($0) / lm) }
    }
}

// MARK: - Vector Color Grading (VeraLux Vectra)

struct VectraParams: Equatable, Codable {
    static let names = ["Red", "Yellow", "Green", "Cyan", "Blue", "Magenta"]
    static let angles: [Double] = [0, 60, 120, 180, 240, 300]
    var hue = [Double](repeating: 0, count: 6)
    /// −100 … +500 (percent of chroma: +100 doubles it, +500 makes it six times as strong).
    var saturation = [Double](repeating: 0, count: 6)
    /// 0 … 100: how strongly the background and shadow noise are locked against tinting.
    var shadowAuthority = 0.0
    /// Luminance range limiting (as in Curves).
    var rangeEnabled = false
    var rangeMin = 0.0
    var rangeMax = 1.0
    var feather = 0.25
    var colourRange = ColourRange()
    /// Drawn selection: creates the mask, or restricts the colour-picker / automatic mask to the selected area.
    var selection = SelectionMask()

    var isIdentity: Bool { hue.allSatisfy { $0 == 0 } && saturation.allSatisfy { $0 == 0 } }

    init() {}
    private enum CodingKeys: String, CodingKey {
        case hue, saturation, shadowAuthority, rangeEnabled, rangeMin, rangeMax, feather, colourRange, selection
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = VectraParams()
        hue = (try? c.decodeIfPresent([Double].self, forKey: .hue)) ?? d.hue
        if hue.count != 6 { hue = d.hue }
        saturation = (try? c.decodeIfPresent([Double].self, forKey: .saturation)) ?? d.saturation
        if saturation.count != 6 { saturation = d.saturation }
        shadowAuthority = (try? c.decodeIfPresent(Double.self, forKey: .shadowAuthority)) ?? d.shadowAuthority
        rangeEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .rangeEnabled)) ?? d.rangeEnabled
        rangeMin = (try? c.decodeIfPresent(Double.self, forKey: .rangeMin)) ?? d.rangeMin
        rangeMax = (try? c.decodeIfPresent(Double.self, forKey: .rangeMax)) ?? d.rangeMax
        feather = (try? c.decodeIfPresent(Double.self, forKey: .feather)) ?? d.feather
        colourRange = (try? c.decodeIfPresent(ColourRange.self, forKey: .colourRange)) ?? d.colourRange
        selection = (try? c.decodeIfPresent(SelectionMask.self, forKey: .selection)) ?? d.selection
    }
}

enum VectraOp {
    static func apply(_ img: AstroImage, _ p: VectraParams) -> AstroImage {
        guard img.channels >= 3, !p.isIdentity else { return img }
        let w = img.width, h = img.height, n = img.planeSize
        var Lp = [Float](repeating: 0, count: n)
        var A = [Float](repeating: 0, count: n)
        var B = [Float](repeating: 0, count: n)
        img.pixels.withUnsafeBufferPointer { sb in
        Lp.withUnsafeMutableBufferPointer { lb in
        A.withUnsafeMutableBufferPointer { ab in
        B.withUnsafeMutableBufferPointer { bb in
            guard let s = sb.baseAddress, let pl = lb.baseAddress, let pa = ab.baseAddress, let pb = bb.baseAddress else { return }
            Par.ranges(n) { r in
                for i in r {
                    let lab = ColorMath.lab(s[i], s[n + i], s[2 * n + i], gamma: false)
                    pl[i] = lab.0; pa[i] = lab.1; pb[i] = lab.2
                }
            }
        }
        }
        }
        }
        let signal = signalMask(Lp, width: w, height: h, authority: p.shadowAuthority)
        let useRange = p.rangeEnabled
        let lo = Float(p.rangeMin), hi = Float(p.rangeMax), fe = Float(max(0, p.feather))
        let cw = p.colourRange.weights(img) ?? []
        let useColour = !cw.isEmpty
        let sel = p.selection.weights(img) ?? []
        let useSel = !sel.isEmpty
        let src = img.pixels
        let hues = p.hue.map { Float(min(60, max(-60, $0))) }
        let sats = p.saturation.map { Float(min(5, max(-1, $0 / 100))) }
        let targets = VectraParams.angles.map { Float($0) }
        let twoSigma2: Float = 2 * 30 * 30
        var out = img
        let degToRad = Float.pi / 180
        Lp.withUnsafeBufferPointer { lb in
        A.withUnsafeBufferPointer { ab in
        B.withUnsafeBufferPointer { bb in
        signal.withUnsafeBufferPointer { sgb in
        src.withUnsafeBufferPointer { srb in
        out.pixels.withUnsafeMutableBufferPointer { ob in
            guard let pl = lb.baseAddress, let pa = ab.baseAddress, let pb = bb.baseAddress,
                  let sg = sgb.baseAddress, let sp = srb.baseAddress, let o = ob.baseAddress else { return }
            Par.ranges(n) { r in
                for i in r {
                    let l = pl[i], a = pa[i], b = pb[i]
                    let c = (a * a + b * b).squareRoot()
                    var hue = atan2f(b, a) / degToRad
                    if hue < 0 { hue += 360 }
                    var shift: Float = 0, gain: Float = 0
                    for k in 0..<6 {
                        var d = abs(hue - targets[k])
                        d = min(d, 360 - d)
                        let wgt = expf(-(d * d) / twoSigma2)
                        shift += hues[k] * wgt
                        gain += sats[k] * wgt
                    }
                    let sm = sg[i]
                    var stability = clamp01((c / (l + 1) - 0.015) / 0.07)
                    let assist: Float = 0.25 * clamp01((sm - 0.10) / 0.30)
                    stability = max(stability, assist)
                    let mask = stability * (0.15 + 0.85 * sm)
                    let fh = (hue + shift * mask) * degToRad
                    let fc = max(0, c * (1 + gain * mask))
                    let rgb = ColorMath.rgb(l, fc * cosf(fh), fc * sinf(fh), gamma: false)
                    if useRange || useColour || useSel {
                        let r0 = sp[i], g0 = sp[n + i], b0 = sp[2 * n + i]
                        var m: Float = useRange ? CurvesOp.rangeMask((r0 + g0 + b0) / 3, lo, hi, fe) : 1
                        if useColour { m *= cw[i] }
                        if useSel { m *= sel[i] }
                        o[i] = r0 + (rgb.0 - r0) * m
                        o[n + i] = g0 + (rgb.1 - g0) * m
                        o[2 * n + i] = b0 + (rgb.2 - b0) * m
                    } else {
                        o[i] = rgb.0
                        o[n + i] = rgb.1
                        o[2 * n + i] = rgb.2
                    }
                }
            }
        }
        }
        }
        }
        }
        }
        return out
    }

    /// The luminance-range mask (white = edits fully applied), the same as in Curves.
    static func mask(_ img: AstroImage, _ p: VectraParams) -> AstroImage {
        var c = CurvesParams()
        c.rangeEnabled = p.rangeEnabled
        c.rangeMin = p.rangeMin
        c.rangeMax = p.rangeMax
        c.feather = p.feather
        c.colourRange = p.colourRange
        c.selection = p.selection
        return CurvesOp.mask(img, c)
    }

    /// Shadow Authority: 0 in the background / shadow noise, rising to 1 in the signal.
    static func signalMask(_ L: [Float], width w: Int, height h: Int, authority: Double) -> [Float] {
        let thr = Float(min(100, max(0, authority)) / 20)
        let sorted = Filters.sortedSample(L.map { $0 / 100 })
        let med = Filters.quantile(sorted, 0.5)
        var dev = sorted.map { abs($0 - med) }
        dev.sort()
        let sigma = max(1.4826 * Filters.quantile(dev, 0.5), 1e-6)
        let background = Filters.quantile(sorted, 0.25)
        let floor = background + thr * sigma
        let inv = 1 / (2 * sigma + 1e-9)
        let m = L.map { clamp01(($0 / 100 - floor) * inv) }
        return Filters.convolve(m, width: w, height: h, kernel: [Float(1.0 / 3.0), Float(1.0 / 3.0), Float(1.0 / 3.0)])
    }

}

// MARK: - Vector scope

enum VectorScope {
    /// Chroma that maps to the outer ring: a little above the 99.5th percentile.
    static func radius(_ img: AstroImage) -> Float {
        guard img.channels >= 3 else { return 20 }
        let n = img.planeSize
        let step = max(1, n / 200_000)
        var c: [Float] = []
        img.pixels.withUnsafeBufferPointer { s in
            var i = 0
            while i < n {
                let lab = ColorMath.lab(s[i], s[n + i], s[2 * n + i], gamma: false)
                c.append((lab.1 * lab.1 + lab.2 * lab.2).squareRoot())
                i += step
            }
        }
        c.sort()
        return max(8, Filters.quantile(c, 0.995) * 1.15)
    }

    /// Density plot of the a*/b* plane (hue 0° to the right, counter-clockwise), colored by hue.
    static func render(_ img: AstroImage, radius: Float, size: Int = 256) -> CGImage? {
        guard img.channels >= 3, size > 8 else { return nil }
        let n = img.planeSize
        let step = max(1, n / 600_000)
        var counts = [Int32](repeating: 0, count: size * size)
        let half = Float(size) / 2
        img.pixels.withUnsafeBufferPointer { s in
            var i = 0
            while i < n {
                let lab = ColorMath.lab(s[i], s[n + i], s[2 * n + i], gamma: false)
                let x = Int(half + lab.1 / radius * half)
                let y = Int(half - lab.2 / radius * half)
                if x >= 0, x < size, y >= 0, y < size { counts[y * size + x] += 1 }
                i += step
            }
        }
        let maxCount = counts.max() ?? 0
        guard maxCount > 0 else { return nil }
        let lm = log1p(Float(maxCount))
        var rgba = [UInt8](repeating: 0, count: size * size * 4)
        for y in 0..<size {
            for x in 0..<size {
                let c = counts[y * size + x]
                if c == 0 { continue }
                let dx = Float(x) + 0.5 - half, dy = half - Float(y) - 0.5
                let ang = atan2f(dy, dx)
                let rad = min(1, (dx * dx + dy * dy).squareRoot() / half)
                let chroma = 10 + 50 * rad
                let col = ColorMath.rgb(72, chroma * cosf(ang), chroma * sinf(ang), gamma: true)
                let t = log1p(Float(c)) / lm
                let alpha = min(1, 0.35 + 0.9 * t)
                let bright = 0.55 + 0.45 * t
                let o = (y * size + x) * 4
                rgba[o] = toByte(col.0 * bright * alpha)
                rgba[o + 1] = toByte(col.1 * bright * alpha)
                rgba[o + 2] = toByte(col.2 * bright * alpha)
                rgba[o + 3] = toByte(alpha)
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: size * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

// MARK: - Local Contrast & Texture (VeraLux Revela)

struct LCTParams: Equatable, Codable {
    /// 0…1: fine detail (wavelet scales 1–2).
    var texture = 0.0
    /// 0…1: medium-scale volume (wavelet scales 3–5).
    var structure = 0.0
    /// 0…100: noise-floor gate (default 33).
    var shadowAuthority = 33.0
    var isolateStars = true
    /// Drawn selection: only the selected area (within the Shadow Authority mask) is enhanced.
    var selection = SelectionMask()
    /// 0…1: contrast of very large structures (large dark nebulae, faint dust), over about a twentieth of
    /// the image; fine detail and noise are left out.
    var largeScale = 0.0

    var isIdentity: Bool { texture == 0 && structure == 0 && largeScale == 0 }

    init() {}
    private enum CodingKeys: String, CodingKey { case texture, structure, shadowAuthority, isolateStars, selection, largeScale }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = LCTParams()
        texture = (try? c.decodeIfPresent(Double.self, forKey: .texture)) ?? d.texture
        structure = (try? c.decodeIfPresent(Double.self, forKey: .structure)) ?? d.structure
        shadowAuthority = (try? c.decodeIfPresent(Double.self, forKey: .shadowAuthority)) ?? d.shadowAuthority
        isolateStars = (try? c.decodeIfPresent(Bool.self, forKey: .isolateStars)) ?? d.isolateStars
        selection = (try? c.decodeIfPresent(SelectionMask.self, forKey: .selection)) ?? d.selection
        largeScale = (try? c.decodeIfPresent(Double.self, forKey: .largeScale)) ?? d.largeScale
    }
}

enum LocalContrastOp {
    static let b3: [Float] = [0.0625, 0.25, 0.375, 0.25, 0.0625]

    /// À trous (undecimated) B3-spline wavelet planes and residual.
    static func decompose(_ L: [Float], width w: Int, height h: Int, scales: Int = 6) -> (planes: [[Float]], residual: [Float]) {
        var current = L
        var planes: [[Float]] = []
        for s in 0..<scales {
            let smooth = Filters.convolve(current, width: w, height: h, kernel: b3, step: 1 << s)
            let cur = current
            planes.append(Par.fill(cur.count) { cur[$0] - smooth[$0] })
            current = smooth
        }
        return (planes, current)
    }

    static func robust(_ x: [Float]) -> (median: Float, sigma: Float) {
        let sorted = Filters.sortedSample(x)
        let med = Filters.quantile(sorted, 0.5)
        var dev = sorted.map { abs($0 - med) }
        dev.sort()
        return (med, max(1.4826 * Filters.quantile(dev, 0.5), 1e-6))
    }

    static func box(_ x: [Float], _ w: Int, _ h: Int, size: Int) -> [Float] {
        Filters.convolve(x, width: w, height: h, kernel: [Float](repeating: 1 / Float(size), count: size))
    }

    /// Shadow Authority gate: 0 at and below the noise floor, 1 in the signal.
    static func signalMask(_ L100: [Float], _ w: Int, _ h: Int, authority: Double) -> [Float] {
        let L = L100.map { $0 / 100 }
        let (med, sigma) = robust(L)
        let thr = Float(min(100, max(0, authority)) * 0.12 - 3.0)
        let floor = med + thr * sigma
        let inv = 1 / (2 * sigma + 1e-9)
        return box(L.map { clamp01(($0 - floor) * inv) }, w, h, size: 3)
    }

    /// Star isolation: 1 − map of high-energy stellar profiles in the fine and middle scales.
    static func starProtection(_ planes: [[Float]], _ w: Int, _ h: Int) -> [Float] {
        let n = planes[0].count
        let p0 = planes[0], p1 = planes[1], p2 = planes[2], p3 = planes[3]
        let energy = Par.fill(n) { i in abs(p0[i]) + abs(p1[i]) + 0.5 * (abs(p2[i]) + abs(p3[i])) }
        let (med, sigma) = robust(energy)
        let thr = med + 4 * sigma
        let inv = 1 / (2 * sigma + 1e-9)
        var map = box(energy.map { clamp01(($0 - thr) * inv) }, w, h, size: 5)
        map = box(map.map { clamp01($0 * 1.5) }, w, h, size: 5)
        return map.map { clamp01(1 - $0) }
    }

    static func luminance(_ img: AstroImage) -> (L: [Float], a: [Float], b: [Float]) {
        let n = img.planeSize
        if img.channels < 3 {
            return (img.plane(0).map { $0 * 100 }, [], [])
        }
        var L = [Float](repeating: 0, count: n), A = L, B = L
        img.pixels.withUnsafeBufferPointer { sb in
        L.withUnsafeMutableBufferPointer { lb in
        A.withUnsafeMutableBufferPointer { ab in
        B.withUnsafeMutableBufferPointer { bb in
            guard let s = sb.baseAddress, let pl = lb.baseAddress, let pa = ab.baseAddress, let pb = bb.baseAddress else { return }
            Par.ranges(n) { r in
                for i in r {
                    let lab = ColorMath.lab(s[i], s[n + i], s[2 * n + i], gamma: true)
                    pl[i] = lab.0; pa[i] = lab.1; pb[i] = lab.2
                }
            }
        }
        }
        }
        }
        return (L, A, B)
    }

    /// The active enhancement masks (texture, structure).
    static func masks(_ L: [Float], planes: [[Float]], _ w: Int, _ h: Int, _ p: LCTParams) -> ([Float], [Float]) {
        let signal = signalMask(L, w, h, authority: p.shadowAuthority)
        guard p.isolateStars else { return (signal, signal) }
        let star = starProtection(planes, w, h)
        let tex = Par.fill(signal.count) { signal[$0] * star[$0] }
        let str = Par.fill(signal.count) { signal[$0] * clamp01(star[$0] * star[$0]) }
        return (tex, str)
    }

    static func apply(_ img: AstroImage, _ p: LCTParams) -> AstroImage {
        guard !p.isIdentity else { return img }
        let w = img.width, h = img.height, n = img.planeSize
        let (L, A, B) = luminance(img)
        var (planes, residual) = decompose(L, width: w, height: h)
        var (mTex, mStr) = masks(L, planes: planes, w, h, p)
        if let sel = p.selection.weights(img) {
            Par.update(&mTex) { i, v in v * sel[i] }
            Par.update(&mStr) { i, v in v * sel[i] }
        }
        let tg = Float(1.5 * min(1, max(0, p.texture)))
        let sg = Float(min(1, max(0, p.structure)))
        for k in 0..<2 { Par.update(&planes[k]) { i, v in v * (1 + tg * mTex[i]) } }
        for k in 2...4 { Par.update(&planes[k]) { i, v in v * (1 + sg * mStr[i]) } }
        let pl = planes
        Par.update(&residual) { i, v in
            var sum = v
            for k in 0..<pl.count { sum += pl[k][i] }
            return sum
        }
        if p.largeScale > 0 { residual = largeScaleContrast(residual, w, h, strength: p.largeScale, selection: p.selection.weights(img)) }
        var out = img
        if img.channels < 3 {
            for i in 0..<n { out.pixels[i] = clamp01(residual[i] / 100) }
            return out
        }
        out.pixels.withUnsafeMutableBufferPointer { ob in
            guard let o = ob.baseAddress else { return }
            Par.ranges(n) { r in
                for i in r {
                    let rgb = ColorMath.rgb(min(100, max(0, residual[i])), A[i], B[i], gamma: true)
                    o[i] = rgb.0; o[n + i] = rgb.1; o[2 * n + i] = rgb.2
                }
            }
        }
        return out
    }

    /// Contrast of very large structures: the lightness smoothed a little (no noise, no fine detail)
    /// minus a wide average (about a twentieth of the image across, three box passes ≈ Gaussian) is the
    /// large-scale structure; it is added back, softly limited so big bright areas do not halo.
    static func largeScaleContrast(_ L: [Float], _ w: Int, _ h: Int, strength: Double, selection: [Float]?) -> [Float] {
        let r = max(6, Int(Double(min(w, h)) * 0.05))
        func blur(_ x: [Float], _ radius: Int) -> [Float] {
            var y = x
            for _ in 0..<3 { y = Filters.boxBlur(y, width: w, height: h, radius: radius, weight: 1 / Float(2 * radius + 1)) }
            return y
        }
        let fine = blur(L, max(1, r / 25))
        let wide = blur(L, r)
        let g = Float(2 * min(1, max(0, strength)))
        var out = L
        Par.update(&out) { i, v in
            let d = (fine[i] - wide[i]) / 100
            let limited: Float = 0.12 * tanhf(d / 0.12)
            let s = selection.map { $0[i] } ?? 1
            return min(100, max(0, v + 100 * g * limited * s))
        }
        return out
    }

    /// The active protection mask (white = enhanced), as Revela's "Render Protection Mask".
    static func mask(_ img: AstroImage, _ p: LCTParams) -> AstroImage {
        let w = img.width, h = img.height
        let (L, _, _) = luminance(img)
        let (planes, _) = decompose(L, width: w, height: h, scales: 4)
        let (tex, str) = masks(L, planes: planes, w, h, p)
        // Show the mask of the stronger enhancement.
        var m = p.texture * 1.5 >= p.structure ? tex : str
        if let sel = p.selection.weights(img) { Par.update(&m) { i, v in v * sel[i] } }
        return AstroImage(width: w, height: h, channels: 1, pixels: m)
    }
}


/// Percentiles without sorting: quickselect, O(n) instead of O(n log n).
enum Quantile {
    /// The value at fraction `q` (0…1) of `v` once ordered (index `q·(n−1)`, as sorting and indexing
    /// gives). Reorders `v`.
    static func select(_ v: inout [Float], _ q: Float) -> Float {
        let n = v.count
        guard n > 0 else { return 0 }
        return select(&v, index: min(n - 1, max(0, Int(q * Float(n - 1)))))
    }

    /// The value that sorting would put at index `k` (e.g. `count / 2` for the median as `sorted()[count / 2]`).
    static func select(_ v: inout [Float], index k0: Int) -> Float {
        let n = v.count
        guard n > 0 else { return 0 }
        let k = min(n - 1, max(0, k0))
        v.withUnsafeMutableBufferPointer { b in
            var lo = 0, hi = n - 1
            while lo < hi {
                let a = b[lo], m = b[(lo + hi) / 2], c = b[hi]
                let pivot = max(min(a, m), min(max(a, m), c))   // median of three
                var i = lo, j = hi
                while i <= j {
                    while b[i] < pivot { i += 1 }
                    while b[j] > pivot { j -= 1 }
                    if i <= j { b.swapAt(i, j); i += 1; j -= 1 }
                }
                if k <= j { hi = j } else if k >= i { lo = i } else { break }
            }
        }
        return v[k]
    }

    /// Value at `q` of the values where `include` is true.
    static func of(_ v: [Float], where include: (Int) -> Bool, _ q: Float) -> Float? {
        var s: [Float] = []
        s.reserveCapacity(v.count / 2)
        for i in 0..<v.count where include(i) { s.append(v[i]) }
        guard !s.isEmpty else { return nil }
        return select(&s, q)
    }
}
