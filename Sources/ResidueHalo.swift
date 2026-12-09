// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation

// MARK: - Halo removal for Star Residue Removal
//
// Bright stars leave a large, soft glow after star removal: their light added on top of the nebulosity,
// and rarely round (star removal leaves them lopsided). Replacing those pixels would throw the nebulosity
// away; subtracting a round profile leaves dark and bright patches where the glow is not round. Instead,
// frequency separation (as in photo retouching):
//
//  1. The centre is found near the click; the glow's extent from the median brightness in rings around it
//     (where it stops falling).
//  2. The image is split into a coarse layer (blurred over an eighth of the glow's radius) and a fine layer
//     (the rest). The glow, being smooth, is almost all in the coarse layer; nebula structure, filaments and
//     grain are in the fine layer.
//  3. Inside the glow, the coarse layer is replaced by the smoothest surface that meets the coarse layer all
//     around it (a harmonic fill): the surroundings' brightness and colour carried in from every side, so
//     a lopsided glow goes as completely as a round one. The fine layer is kept.
//  4. Only the steep, damaged centre is filled with texture afterwards; everything fades in smoothly.

/// A star whose glow is subtracted: where it was clicked (0…1 of the image, from the top left).
struct HaloSpot: Codable, Equatable, Hashable {
    var x: Double
    var y: Double
}

enum HaloOp {
    /// What was found for one halo, in pixels of the image worked on.
    struct Found {
        var x: Double
        var y: Double
        /// Where the glow ends.
        var radius: Double
        /// The centre that is filled with texture afterwards.
        var core: Double
        /// The glow per colour at each distance (bins of `step` pixels), already scaled by the strength.
        var profile: [[Float]]
        var step: Double
    }

    /// Measures every halo of the settings on this image.
    static func measure(_ img: AstroImage, _ p: ResidueParams) -> [Found] {
        guard !p.halos.isEmpty, img.width > 16, img.height > 16 else { return [] }
        let s = ResidueOp.scale(img, p)
        let maxR = max(8, p.haloMax * s)
        let L = ResidueOp.lightness(img)
        return p.halos.compactMap { measureOne(img, L, $0, maxR: maxR, strength: 1, scale: s) }
    }

    private static func measureOne(_ img: AstroImage, _ L: [Float], _ h: HaloSpot, maxR: Double, strength: Float, scale s: Double) -> Found? {
        let w = img.width, ht = img.height, n = w * ht, ch = img.channels
        // 1. the centre: the brightest point (3×3 average) near the click
        let cx0 = h.x * Double(w) - 0.5, cy0 = h.y * Double(ht) - 0.5
        let look = max(3, Int((max(4, 10 * s)).rounded()))
        var best: Float = -1, bx = Int(cx0.rounded()), by = Int(cy0.rounded())
        let ix0 = min(w - 2, max(1, Int(cx0.rounded()))), iy0 = min(ht - 2, max(1, Int(cy0.rounded())))
        for y in max(1, iy0 - look)...min(ht - 2, iy0 + look) {
            for x in max(1, ix0 - look)...min(w - 2, ix0 + look) {
                var v: Float = 0
                for dy in -1...1 { for dx in -1...1 { v += L[(y + dy) * w + x + dx] } }
                if v > best { best = v; bx = x; by = y }
            }
        }
        let cx = Double(bx), cy = Double(by)
        // 2. the profile: median per ring and colour
        let step = max(1, maxR / 150)
        let bins = Int(maxR / step) + 1
        var ringsL = [[Float]](repeating: [], count: bins)
        var rings = [[[Float]]](repeating: [[Float]](repeating: [], count: bins), count: ch)
        let r0 = Int(maxR.rounded(.up))
        let ya = max(0, by - r0), yb = min(ht - 1, by + r0), xa = max(0, bx - r0), xb = min(w - 1, bx + r0)
        guard ya < yb, xa < xb else { return nil }
        for y in ya...yb {
            for x in xa...xb {
                let d = ((Double(x) - cx) * (Double(x) - cx) + (Double(y) - cy) * (Double(y) - cy)).squareRoot()
                let b = Int(d / step)
                if b >= bins { continue }
                let i = y * w + x
                ringsL[b].append(L[i])
                for c in 0..<ch { rings[c][b].append(img.pixels[c * n + i]) }
            }
        }
        func median(_ a: [Float]) -> Float? {
            guard !a.isEmpty else { return nil }
            let s = a.sorted()
            return s[s.count / 2]
        }
        var profL = ringsL.map(median)
        // rings with nothing (outside the image) take the previous ring's value
        for b in 1..<bins where profL[b] == nil { profL[b] = profL[b - 1] }
        guard let peak = profL[0] else { return nil }
        let pl = profL.map { $0 ?? peak }
        // 3. where the glow ends: from there on the profile no longer falls clearly
        var lowestFrom = pl
        for b in stride(from: bins - 2, through: 0, by: -1) { lowestFrom[b] = min(pl[b], lowestFrom[b + 1]) }
        let floor = lowestFrom[0]
        // how precise each ring's median is: the image noise (from neighbouring pixels) over the ring's size
        var diffs: [Float] = []
        var yy = ya
        while yy <= yb {
            var xx = xa
            while xx < xb { diffs.append(abs(L[yy * w + xx] - L[yy * w + xx + 1])); xx += 2 }
            yy += 2
        }
        let sigma = (median(diffs) ?? 0) * 1.4826 / Float(2).squareRoot()
        let tol = (0..<bins).map { b -> Float in
            max(3 * 1.25 * sigma / Float(max(1, ringsL[b].count)).squareRoot(), 0.002 * (peak - floor), 1e-5)
        }
        var end = bins - 1
        for b in 1..<bins where pl[b] - lowestFrom[b] < tol[b] {
            // and it stays flat for a stretch (not a dip between two parts of the glow)
            let stretch = min(bins - 1, b + max(3, bins / 20))
            if (b...stretch).allSatisfy({ pl[$0] - lowestFrom[$0] < 2 * tol[$0] }) { end = b; break }
        }
        end = max(end, 3)
        // the level the glow sits on, per colour: the rings just beyond its end
        let ea = end, eb = min(bins - 1, end + max(3, end / 3))
        var profile = [[Float]](repeating: [Float](repeating: 0, count: bins), count: ch)
        for c in 0..<ch {
            var outer: [Float] = []
            for b in ea...eb { outer.append(contentsOf: rings[c][b]) }
            let level = median(outer) ?? 0
            var prev = Float.greatestFiniteMagnitude
            for b in 0..<bins {
                guard b < end else { profile[c][b] = 0; continue }
                let v = median(rings[c][b]) ?? level
                // above the level, falling steadily outward, tapered to nothing at the end
                var g = max(0, min(prev, v - level))
                prev = g
                let t = Double(b) / Double(end)
                if t > 0.7 { let u = (t - 0.7) / 0.3; g *= Float(1 - u * u * (3 - 2 * u)) }
                profile[c][b] = g * strength
            }
        }
        // the core: the bright centre up to just past its edge, where the brightness falls most steeply (star
        // removal often leaves a flat, clipped disc with a sharp rim there, and a ring around it); its fine
        // detail cannot be kept, so it is filled
        let last = max(2, min(end - 1, bins - 2))
        var steepest = 1, drop: Float = -1
        for b in 1...last {
            let d = pl[b - 1] - pl[b + 1]
            if d > drop { drop = d; steepest = b }
        }
        // past the edge: until the fall has slowed to a fifth of its steepest
        var edge = steepest
        while edge < last && pl[edge - 1] - pl[edge + 1] > 0.2 * drop { edge += 1 }
        var core = max(2, Double(edge) * step * 1.15 + 2)
        core = min(core, 0.6 * Double(end) * step)
        return Found(x: cx, y: cy, radius: Double(end) * step, core: core, profile: profile, step: step)
    }

    /// The image with the glows removed: the coarse layer inside each glow replaced by a smooth surface
    /// from its surroundings, the fine layer kept.
    static func subtract(_ img: AstroImage, _ found: [Found], strength: Double = 1) -> AstroImage {
        guard !found.isEmpty else { return img }
        var out = img
        let w = img.width, h = img.height, n = w * h, ch = img.channels
        let k = Float(max(0, strength))
        for f in found {
            let R = max(4, f.radius)
            let sigma = max(1.5, R / 8)
            // the work area: the glow plus room for the blur
            let m = Int((R + 3 * sigma).rounded(.up)) + 2
            let bx0 = max(0, Int(f.x) - m), by0 = max(0, Int(f.y) - m)
            let bx1 = min(w - 1, Int(f.x) + m), by1 = min(h - 1, Int(f.y) + m)
            let bw = bx1 - bx0 + 1, bh = by1 - by0 + 1
            guard bw > 4, bh > 4 else { continue }
            // smooth fade at the glow's edge (inside 3/4 of the radius: fully replaced)
            var fade = [Float](repeating: 0, count: bw * bh)
            for y in 0..<bh {
                for x in 0..<bw {
                    let dx = Double(bx0 + x) - f.x, dy = Double(by0 + y) - f.y
                    let d = (dx * dx + dy * dy).squareRoot()
                    if d >= R { continue }
                    let u = max(0, min(1, (R - d) / (0.25 * R)))
                    fade[y * bw + x] = Float(u * u * (3 - 2 * u))
                }
            }
            let src = out.pixels
            let results: [[Float]] = Par.map(ch) { c -> [Float] in
                var plane = [Float](repeating: 0, count: bw * bh)
                for y in 0..<bh { for x in 0..<bw { plane[y * bw + x] = src[c * n + (by0 + y) * w + bx0 + x] } }
                let coarse = gaussian(plane, bw, bh, sigma)
                let smooth = harmonic(coarse, bw, bh, cx: f.x - Double(bx0), cy: f.y - Double(by0), radius: R, factor: max(1, Int(sigma / 2)))
                var res = plane
                for i in 0..<(bw * bh) where fade[i] > 0 {
                    res[i] = max(0, plane[i] - k * fade[i] * (coarse[i] - smooth[i]))
                }
                return res
            }
            out.pixels.withUnsafeMutableBufferPointer { ob in
                guard let o = ob.baseAddress else { return }
                for c in 0..<ch {
                    let r = results[c]
                    for y in 0..<bh { for x in 0..<bw { o[c * n + (by0 + y) * w + bx0 + x] = r[y * bw + x] } }
                }
            }
        }
        return out
    }

    /// Gaussian blur (three box blurs of matching width; edges use what is inside).
    private static func gaussian(_ a: [Float], _ w: Int, _ h: Int, _ sigma: Double) -> [Float] {
        let r = max(1, Int(((4 * sigma * sigma + 1).squareRoot() - 1) / 2))
        var v = a
        for _ in 0..<3 { v = boxBlur(v, w, h, r) }
        return v
    }

    private static func boxBlur(_ a: [Float], _ w: Int, _ h: Int, _ r: Int) -> [Float] {
        var tmp = [Float](repeating: 0, count: w * h)
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            var sum: Float = 0, cnt: Float = 0
            for x in 0..<min(w, r + 1) { sum += a[y * w + x]; cnt += 1 }
            for x in 0..<w {
                tmp[y * w + x] = sum / cnt
                let add = x + r + 1, drop = x - r
                if add < w { sum += a[y * w + add]; cnt += 1 }
                if drop >= 0 { sum -= a[y * w + drop]; cnt -= 1 }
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

    /// The smoothest surface inside the circle that meets `a` around it (Laplace equation), solved on a copy
    /// reduced by `factor` (the coarse layer has no detail at that scale) and scaled back up.
    private static func harmonic(_ a: [Float], _ w: Int, _ h: Int, cx: Double, cy: Double, radius R: Double, factor f: Int) -> [Float] {
        let sw = max(2, w / f), sh = max(2, h / f)
        var small = [Float](repeating: 0, count: sw * sh)
        var inside = [Bool](repeating: false, count: sw * sh)
        for y in 0..<sh {
            for x in 0..<sw {
                var sum: Float = 0, cnt: Float = 0
                for yy in (y * f)..<min(h, y * f + f) { for xx in (x * f)..<min(w, x * f + f) { sum += a[yy * w + xx]; cnt += 1 } }
                small[y * sw + x] = cnt > 0 ? sum / cnt : 0
                let dx = (Double(x) + 0.5) * Double(f) - 0.5 - cx, dy = (Double(y) + 0.5) * Double(f) - 0.5 - cy
                inside[y * sw + x] = (dx * dx + dy * dy).squareRoot() < R + Double(f)
            }
        }
        // start from the mean of the ring around, then over-relaxation
        var ring: Float = 0, rc: Float = 0
        for y in 0..<sh { for x in 0..<sw where !inside[y * sw + x] { ring += small[y * sw + x]; rc += 1 } }
        let start = rc > 0 ? ring / rc : 0
        for i in 0..<(sw * sh) where inside[i] { small[i] = start }
        let iterations = min(3000, max(50, 4 * max(sw, sh)))
        for _ in 0..<iterations {
            var change: Float = 0
            for y in 0..<sh {
                for x in 0..<sw where inside[y * sw + x] {
                    var sum: Float = 0, cnt: Float = 0
                    if x > 0 { sum += small[y * sw + x - 1]; cnt += 1 }
                    if x < sw - 1 { sum += small[y * sw + x + 1]; cnt += 1 }
                    if y > 0 { sum += small[(y - 1) * sw + x]; cnt += 1 }
                    if y < sh - 1 { sum += small[(y + 1) * sw + x]; cnt += 1 }
                    guard cnt > 0 else { continue }
                    let k = y * sw + x
                    let nv = small[k] + 1.9 * (sum / cnt - small[k])
                    change = max(change, abs(nv - small[k]))
                    small[k] = nv
                }
            }
            if change < 1e-7 { break }
        }
        // back to full size (bilinear) inside the circle; outside, the coarse layer as it is
        var out = a
        for y in 0..<h {
            for x in 0..<w {
                let dx = Double(x) - cx, dy = Double(y) - cy
                if (dx * dx + dy * dy).squareRoot() >= R + 1 { continue }
                let fx = max(0, min(Double(sw - 1), (Double(x) + 0.5) / Double(f) - 0.5))
                let fy = max(0, min(Double(sh - 1), (Double(y) + 0.5) / Double(f) - 0.5))
                let ix = min(sw - 2, Int(fx)), iy = min(sh - 2, Int(fy))
                guard ix >= 0, iy >= 0 else { continue }
                let ax = Float(fx - Double(ix)), ay = Float(fy - Double(iy))
                let p00 = small[iy * sw + ix], p10 = small[iy * sw + ix + 1]
                let p01 = small[(iy + 1) * sw + ix], p11 = small[(iy + 1) * sw + ix + 1]
                out[y * w + x] = (p00 * (1 - ax) + p10 * ax) * (1 - ay) + (p01 * (1 - ax) + p11 * ax) * ay
            }
        }
        return out
    }

    /// How much is subtracted (0…1 of the strongest point of each halo), for the mask.
    static func weights(_ w: Int, _ h: Int, _ found: [Found]) -> [Float] {
        var m = [Float](repeating: 0, count: w * h)
        for f in found {
            let bins = f.profile[0].count
            let hL = (0..<bins).map { b in f.profile.reduce(0) { $0 + $1[b] } }
            guard let top = hL.max(), top > 0 else { continue }
            let R = f.radius
            let ya = max(0, Int((f.y - R).rounded(.down))), yb = min(h - 1, Int((f.y + R).rounded(.up)))
            let xa = max(0, Int((f.x - R).rounded(.down))), xb = min(w - 1, Int((f.x + R).rounded(.up)))
            guard ya <= yb, xa <= xb else { continue }
            for y in ya...yb {
                for x in xa...xb {
                    let d = ((Double(x) - f.x) * (Double(x) - f.x) + (Double(y) - f.y) * (Double(y) - f.y)).squareRoot()
                    if d >= R { continue }
                    let b = min(bins - 1, Int(d / f.step))
                    // a square root shows the faint outer glow too
                    let v = (hL[b] / top).squareRoot()
                    if v > m[y * w + x] { m[y * w + x] = v }
                }
            }
        }
        return m
    }
}
