// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation

// MARK: - Retouch brushes
//
// Painted by dragging over the preview. Each stroke changes only where it was painted (with a soft
// edge), and strokes build up when painted over each other.
// • Noise smoothing: an edge-aware smoother (the guided filter of He, Sun & Tang, 2010, guided by each
//   channel itself): flat areas lose their grain and blotches, while edges and filaments that stand out
//   clearly above the noise are kept.
// • Colour blotches: only the colour is blurred (each channel's difference from the lightness), the
//   lightness stays exactly as it was, so mottled colour in the faint background evens out without any
//   loss of detail.
// • Soften: a plain Gaussian blur, for what should simply disappear (star-removal ghosts, ringing, seams).

enum RetouchBrush: String, Codable, CaseIterable, Identifiable {
    case denoise = "Noise smoothing"
    case chroma = "Colour blotches"
    case soften = "Soften"
    var id: String { rawValue }

    var icon: String {
        switch self {
        case .denoise: return "circle.dotted"
        case .chroma: return "paintpalette"
        case .soften: return "drop"
        }
    }

    var help: String {
        switch self {
        case .denoise:
            return LS("Paint over grainy or blotchy areas: their noise is smoothed, while edges and filaments that stand out above the noise are kept. Radius sets how coarse the noise it removes may be; Edges how strictly structure is protected.")
        case .chroma:
            return LS("Paint over mottled colour: only the colour is evened out (red, green or magenta blotches in the faint background); brightness and detail stay exactly as they are. Radius sets how large the blotches may be.")
        case .soften:
            return LS("Paint over what should simply blend away: leftovers of star removal, ringing from sharpening, seams. A plain soft blur; Radius sets how strong.")
        }
    }

    /// The filter radius the brush starts with (pixels of the full image), and its range.
    var defaultRadius: Double {
        switch self {
        case .denoise: return 3
        case .chroma: return 12
        case .soften: return 4
        }
    }

    var radiusRange: ClosedRange<Double> {
        switch self {
        case .denoise: return 1...12
        case .chroma: return 2...60
        case .soften: return 0.5...40
        }
    }
}

/// The settings of one brush (each brush keeps its own while the window is open).
struct BrushSettings: Equatable {
    /// Brush radius, pixels of the full image.
    var size: Double = 40
    /// Soft edge, as a share of the brush radius (0 = hard edge, 1 = as wide again as the brush).
    var feather: Double = 0.5
    /// How much of the filtered result is laid over the image per stroke (0…1).
    var strength: Double = 0.7
    /// The filter's radius, pixels of the full image.
    var radius: Double
    /// Noise smoothing: how strictly edges are kept (0…1).
    var edges: Double = 0.6

    init(_ kind: RetouchBrush) { radius = kind.defaultRadius }
}

/// One painted stroke: its path (0…1 of the image, from the top left) and the brush it was painted with.
struct BrushStroke: Codable, Equatable, Hashable {
    var kind: RetouchBrush
    /// x0, y0, x1, y1, …
    var points: [Double]
    var size: Double
    var feather: Double
    var strength: Double
    var radius: Double
    var edges: Double

    init(kind: RetouchBrush, at p: CGPoint, settings s: BrushSettings) {
        self.kind = kind
        points = [Double(p.x), Double(p.y)]
        size = s.size
        feather = s.feather
        strength = s.strength
        radius = s.radius
        edges = s.edges
    }

    var count: Int { points.count / 2 }
    func point(_ i: Int) -> (Double, Double) { (points[2 * i], points[2 * i + 1]) }
}

enum BrushOp {
    /// The image with every stroke applied, in order.
    static func apply(_ img: AstroImage, _ strokes: [BrushStroke], scale s: Double, changed: (CGRect) -> Void = { _ in }) -> AstroImage {
        guard !strokes.isEmpty, img.width > 2, img.height > 2 else { return img }
        var out = img
        for st in strokes { applyOne(&out, st, scale: s, changed: changed) }
        return out
    }

    /// The area one stroke covers: its box (pixels) and how strongly each pixel there is painted (0…1).
    struct Coverage {
        var x: Int, y: Int, w: Int, h: Int
        var weight: [Float]
    }

    static func coverage(_ width: Int, _ height: Int, _ st: BrushStroke, scale s: Double) -> Coverage? {
        guard st.count > 0 else { return nil }
        let r = max(1, st.size * s)
        let fe = max(0, st.feather * r)
        let reach = r + fe + 1
        let pts = (0..<st.count).map { i -> (Double, Double) in
            let (u, v) = st.point(i)
            return (u * Double(width) - 0.5, v * Double(height) - 0.5)
        }
        var x0 = Double.infinity, y0 = Double.infinity, x1 = -Double.infinity, y1 = -Double.infinity
        for (px, py) in pts { x0 = min(x0, px); y0 = min(y0, py); x1 = max(x1, px); y1 = max(y1, py) }
        let bx0 = max(0, Int((x0 - reach).rounded(.down))), by0 = max(0, Int((y0 - reach).rounded(.down)))
        let bx1 = min(width - 1, Int((x1 + reach).rounded(.up))), by1 = min(height - 1, Int((y1 + reach).rounded(.up)))
        guard bx0 <= bx1, by0 <= by1 else { return nil }
        let bw = bx1 - bx0 + 1, bh = by1 - by0 + 1
        var wt = [Float](repeating: 0, count: bw * bh)
        // each segment (a single point is a segment of length 0) paints the pixels near it
        typealias P = (Double, Double)
        var segs: [(P, P)] = []
        if pts.count == 1 { segs = [(pts[0], pts[0])] } else { for i in 1..<pts.count { segs.append((pts[i - 1], pts[i])) } }
        for (a, b) in segs {
            let sx0 = max(bx0, Int((min(a.0, b.0) - reach).rounded(.down))), sx1 = min(bx1, Int((max(a.0, b.0) + reach).rounded(.up)))
            let sy0 = max(by0, Int((min(a.1, b.1) - reach).rounded(.down))), sy1 = min(by1, Int((max(a.1, b.1) + reach).rounded(.up)))
            guard sx0 <= sx1, sy0 <= sy1 else { continue }
            let dx = b.0 - a.0, dy = b.1 - a.1
            let len2 = dx * dx + dy * dy
            for y in sy0...sy1 {
                for x in sx0...sx1 {
                    let px = Double(x) - a.0, py = Double(y) - a.1
                    let t = len2 > 0 ? max(0, min(1, (px * dx + py * dy) / len2)) : 0
                    let ex = px - t * dx, ey = py - t * dy
                    let d = (ex * ex + ey * ey).squareRoot()
                    var v: Float = 0
                    if d <= r { v = 1 }
                    else if fe > 0 && d < r + fe { let u = (d - r) / fe; v = Float(1 - u * u * (3 - 2 * u)) }
                    let k = (y - by0) * bw + (x - bx0)
                    if v > wt[k] { wt[k] = v }
                }
            }
        }
        return Coverage(x: bx0, y: by0, w: bw, h: bh, weight: wt)
    }

    private static func applyOne(_ img: inout AstroImage, _ st: BrushStroke, scale s: Double, changed: (CGRect) -> Void) {
        let w = img.width, h = img.height, n = w * h, ch = img.channels
        guard let cov = coverage(w, h, st, scale: s) else { return }
        let rad = max(0.3, st.radius * s)
        if st.kind == .chroma && ch < 3 { return }   // a mono image has no colour to even out
        // the filter needs the image around the painted area too
        let margin = Int((3 * rad).rounded(.up)) + 2
        let rx0 = max(0, cov.x - margin), ry0 = max(0, cov.y - margin)
        let rx1 = min(w - 1, cov.x + cov.w - 1 + margin), ry1 = min(h - 1, cov.y + cov.h - 1 + margin)
        let rw = rx1 - rx0 + 1, rh = ry1 - ry0 + 1, rn = rw * rh
        var planes = [[Float]](repeating: [], count: ch)
        img.pixels.withUnsafeBufferPointer { sb in
            for c in 0..<ch {
                var pl = [Float](repeating: 0, count: rn)
                for y in 0..<rh {
                    let src = c * n + (ry0 + y) * w + rx0
                    for x in 0..<rw { pl[y * rw + x] = sb[src + x] }
                }
                planes[c] = pl
            }
        }
        let filtered: [[Float]]
        switch st.kind {
        case .soften:
            filtered = planes.map { gaussian($0, rw, rh, sigma: rad) }
        case .denoise:
            let ri = max(1, Int(rad.rounded()))
            filtered = planes.map { guided($0, rw, rh, radius: ri, edges: st.edges) }
        case .chroma:
            var L = [Float](repeating: 0, count: rn)
            for c in 0..<ch { for i in 0..<rn { L[i] += planes[c][i] } }
            let k = 1 / Float(ch)
            for i in 0..<rn { L[i] *= k }
            filtered = planes.map { pl -> [Float] in
                var diff = [Float](repeating: 0, count: rn)
                for i in 0..<rn { diff[i] = pl[i] - L[i] }
                let soft = gaussian(diff, rw, rh, sigma: rad)
                var out = [Float](repeating: 0, count: rn)
                for i in 0..<rn { out[i] = max(0, min(1, L[i] + soft[i])) }
                return out
            }
        }
        changed(CGRect(x: cov.x, y: cov.y, width: cov.w, height: cov.h))
        let amount = Float(max(0, min(1, st.strength)))
        img.pixels.withUnsafeMutableBufferPointer { ob in
            for c in 0..<ch {
                for y in 0..<cov.h {
                    for x in 0..<cov.w {
                        let wv = cov.weight[y * cov.w + x] * amount
                        guard wv > 0 else { continue }
                        let gx = cov.x + x, gy = cov.y + y
                        let ri = (gy - ry0) * rw + (gx - rx0)
                        let o = c * n + gy * w + gx
                        ob[o] += wv * (filtered[c][ri] - ob[o])
                    }
                }
            }
        }
    }

    /// The strokes' painted areas (for the mask view): how strongly each pixel is painted.
    static func weights(_ width: Int, _ height: Int, _ strokes: [BrushStroke], scale s: Double) -> [Float]? {
        guard !strokes.isEmpty else { return nil }
        var m = [Float](repeating: 0, count: width * height)
        for st in strokes {
            guard let cov = coverage(width, height, st, scale: s) else { continue }
            let a = Float(max(0, min(1, st.strength)))
            for y in 0..<cov.h {
                for x in 0..<cov.w {
                    let k = (cov.y + y) * width + cov.x + x
                    m[k] = max(m[k], cov.weight[y * cov.w + x] * max(0.35, a))
                }
            }
        }
        return m
    }

    // MARK: Filters (on a piece of one channel, `w` × `h`)

    /// Gaussian blur, approximated by three box blurs (the same cost for any radius).
    static func gaussian(_ v: [Float], _ w: Int, _ h: Int, sigma: Double) -> [Float] {
        guard sigma >= 0.3 else { return v }
        // box sizes whose three passes match the Gaussian's spread (Kovesi)
        let ideal = (12 * sigma * sigma / 3 + 1).squareRoot()
        var wl = Int(ideal.rounded(.down)); if wl % 2 == 0 { wl -= 1 }
        let wu = wl + 2
        let m = Int(((12 * sigma * sigma - 3 * Double(wl * wl) - 12 * Double(wl) - 9) / (-4 * Double(wl) - 4)).rounded())
        var out = v
        for i in 0..<3 {
            let size = i < m ? wl : wu
            out = box(out, w, h, radius: max(0, (size - 1) / 2))
        }
        return out
    }

    /// Mean over a square of side 2·radius+1 (edges: the part inside), horizontally then vertically.
    static func box(_ v: [Float], _ w: Int, _ h: Int, radius r: Int) -> [Float] {
        guard r > 0 else { return v }
        var tmp = [Float](repeating: 0, count: w * h)
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            let row = y * w
            var sum: Float = 0, cnt: Float = 0
            for x in 0..<min(w, r + 1) { sum += v[row + x]; cnt += 1 }
            for x in 0..<w {
                tmp[row + x] = sum / cnt
                let add = x + r + 1, drop = x - r
                if add < w { sum += v[row + add]; cnt += 1 }
                if drop >= 0 { sum -= v[row + drop]; cnt -= 1 }
            }
        }
        for x in 0..<w {
            var sum: Float = 0, cnt: Float = 0
            for y in 0..<min(h, r + 1) { sum += tmp[y * w + x]; cnt += 1 }
            for y in 0..<h {
                out[y * w + x] = sum / cnt
                let add = y + r + 1, drop = y - r
                if add < h { sum += tmp[add * w + x]; cnt += 1 }
                if drop >= 0 { sum -= tmp[drop * w + x]; cnt -= 1 }
            }
        }
        return out
    }

    /// Edge-aware smoothing: the guided filter with the channel as its own guide. Where the local spread
    /// is small next to `eps` (noise only) the result is the local mean; where it is large (an edge, a
    /// filament) the pixel is kept. `eps` follows the noise measured here, so Edges means the same on
    /// any image.
    static func guided(_ I: [Float], _ w: Int, _ h: Int, radius r: Int, edges: Double) -> [Float] {
        let n = w * h
        guard n > 4 else { return I }
        let sigma = noise(I, w, h)
        let k = Float(0.6 + 5 * (1 - max(0, min(1, edges))))
        let eps = max(1e-10, (k * sigma) * (k * sigma))
        let mean = box(I, w, h, radius: r)
        var sq = [Float](repeating: 0, count: n)
        for i in 0..<n { sq[i] = I[i] * I[i] }
        let meanSq = box(sq, w, h, radius: r)
        var a = [Float](repeating: 0, count: n), b = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let v = max(0, meanSq[i] - mean[i] * mean[i])
            a[i] = v / (v + eps)
            b[i] = (1 - a[i]) * mean[i]
        }
        let ma = box(a, w, h, radius: r), mb = box(b, w, h, radius: r)
        var out = [Float](repeating: 0, count: n)
        for i in 0..<n { out[i] = max(0, min(1, ma[i] * I[i] + mb[i])) }
        return out
    }

    /// The noise's standard deviation, from the median difference of horizontal neighbours.
    static func noise(_ v: [Float], _ w: Int, _ h: Int) -> Float {
        var d: [Float] = []
        d.reserveCapacity(w * h / 2)
        let step = max(1, (w * h) / 40_000)
        var i = 0
        while i < w * h {
            if i % w < w - 1 { d.append(abs(v[i + 1] - v[i])) }
            i += step
        }
        guard !d.isEmpty else { return 0.001 }
        d.sort()
        // median |difference| of two independent samples = 0.6745·√2·σ
        return max(1e-5, d[d.count / 2] / 0.9539)
    }
}
