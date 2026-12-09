// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation

// MARK: - Texture fill for Star Residue Removal
//
// Fills a spot with the nebulosity around it, so filaments, dust lanes and the grain of the image carry
// on through it instead of stopping at a smooth patch:
//
//  • Patch-based completion (after Wexler, Shechtman & Irani, "Space-time completion of video", 2007):
//    every small square (patch) that touches the spot is matched to the most similar square of the
//    surroundings; each missing pixel becomes the weighted average of what those matches say it is; this
//    is repeated, so structure grows inward from the edge.
//  • PatchMatch (Barnes, Shechtman, Finkelstein & Goldman, 2009) finds the matches: random guesses, good
//    matches handed on to neighbouring pixels, and a shrinking random search, instead of comparing every
//    square with every other. That makes it a few hundred times faster than searching everything.
//  • Coarse to fine: large spots are first filled at half size (and smaller), which gets the large shapes
//    right; the full size then only refines the detail.
//  • The smooth (harmonic) fill keeps the overall brightness and colour: only the detail of the patches is
//    used, so a patch from a slightly brighter area does not leave a lighter blot.
// Each spot is filled on its own, all spots in parallel; a fixed random sequence per spot gives the same
// result every time.

enum TextureFill {
    /// Half the side of the patches compared (7×7 pixels).
    static let patch = 3

    /// One level of the work area: the pixels (interleaved colour), which are to be filled, and which may
    /// serve as examples.
    private struct Level {
        var w: Int
        var h: Int
        var ch: Int
        var v: [Float]
        var hole: [Bool]
        var known: [Bool]
    }

    /// Fills the area `members` (pixels of the image), starting from `base` (the smooth fill, channel by
    /// channel in the order of `members`). Returns the values in the same layout, or nil when there is not
    /// enough surrounding to take texture from.
    static func fill(_ src: [Float], _ w: Int, _ h: Int, _ ch: Int, _ members: [Int],
                     id: Int32, label: [Int32], base: [Float], thorough: Bool = false) -> [Float]? {
        guard members.count >= 4, base.count == members.count * ch else { return nil }
        let n = w * h
        var x0 = w, x1 = 0, y0 = h, y1 = 0
        for i in members { let x = i % w, y = i / w; x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y) }
        let holeRadius = max(x1 - x0, y1 - y0) / 2 + 1
        // the surroundings searched: a few times the spot's size
        let search = max(18, Int(Double(holeRadius) * 2.5))
        let margin = search + patch
        let bx0 = max(0, x0 - margin), by0 = max(0, y0 - margin)
        let bx1 = min(w - 1, x1 + margin), by1 = min(h - 1, y1 + margin)
        let bw = bx1 - bx0 + 1, bh = by1 - by0 + 1
        guard bw > 2 * patch + 2, bh > 2 * patch + 2 else { return nil }
        var lv = Level(w: bw, h: bh, ch: ch, v: [Float](repeating: 0, count: bw * bh * ch),
                       hole: [Bool](repeating: false, count: bw * bh), known: [Bool](repeating: true, count: bw * bh))
        for yy in 0..<bh {
            for xx in 0..<bw {
                let gi = (by0 + yy) * w + (bx0 + xx), k = yy * bw + xx
                for c in 0..<ch { lv.v[k * ch + c] = src[c * n + gi] }
                // other spots nearby are not examples (they still hold residues)
                // (and star-like spots, marked -2) are not examples
                if label[gi] != -1 && label[gi] != id { lv.known[k] = false }
            }
        }
        for (m, i) in members.enumerated() {
            let k = (i / w - by0) * bw + (i % w - bx0)
            lv.hole[k] = true
            lv.known[k] = false
            for c in 0..<ch { lv.v[k * ch + c] = base[c * members.count + m] }
        }
        let smooth = lv.v
        var rng = (UInt64(truncatingIfNeeded: members[0]) &* 0x9E3779B97F4A7C15) | 1
        guard complete(&lv, rng: &rng, depth: 0, thorough: thorough) else { return nil }

        // keep the brightness and colour of the smooth fill, take the detail from the patches
        let r = 2 * patch
        var out = [Float](repeating: 0, count: members.count * ch)
        for c in 0..<ch {
            let filled = boxBlur(lv.v, lv.w, lv.h, ch, c, r)
            let flat = boxBlur(smooth, lv.w, lv.h, ch, c, r)
            for (m, i) in members.enumerated() {
                let k = (i / w - by0) * bw + (i % w - bx0)
                let value = lv.v[k * ch + c] - filled[k] + flat[k]
                out[c * members.count + m] = min(1, max(0, value))
            }
        }
        return out
    }

    // MARK: Completion

    /// Fills the hole of a level: first a half-size copy (for large holes), then PatchMatch and voting.
    private static func complete(_ lv: inout Level, rng: inout UInt64, depth: Int, thorough: Bool) -> Bool {
        let p = patch
        var hx0 = lv.w, hx1 = 0, hy0 = lv.h, hy1 = 0
        for k in 0..<(lv.w * lv.h) where lv.hole[k] {
            let x = k % lv.w, y = k / lv.w
            hx0 = min(hx0, x); hx1 = max(hx1, x); hy0 = min(hy0, y); hy1 = max(hy1, y)
        }
        guard hx1 >= hx0 else { return true }
        let holeSize = max(hx1 - hx0, hy1 - hy0) + 1
        // coarse to fine: the large shapes from a half-size copy
        if holeSize > 20 && depth < 3 && lv.w >= 8 * p && lv.h >= 8 * p {
            var coarse = downsample(lv)
            if complete(&coarse, rng: &rng, depth: depth + 1, thorough: thorough) { upsampleInto(&lv, coarse) }
        }
        // where an example may be taken from: the whole patch lies in the known surroundings
        let w = lv.w, h = lv.h, ch = lv.ch
        var bad = [Int32](repeating: 0, count: (w + 1) * (h + 1))   // summed area table of not-known
        for y in 0..<h {
            var row: Int32 = 0
            for x in 0..<w {
                row += lv.known[y * w + x] ? 0 : 1
                bad[(y + 1) * (w + 1) + x + 1] = bad[y * (w + 1) + x + 1] + row
            }
        }
        func allKnown(_ x: Int, _ y: Int) -> Bool {
            let a = (y - p) * (w + 1) + (x - p), b = (y - p) * (w + 1) + (x + p + 1)
            let c = (y + p + 1) * (w + 1) + (x - p), d = (y + p + 1) * (w + 1) + (x + p + 1)
            return bad[d] - bad[b] - bad[c] + bad[a] == 0
        }
        var valid = [Bool](repeating: false, count: w * h)
        var sources: [Int] = []
        if h > 2 * p && w > 2 * p {
            for y in p..<(h - p) { for x in p..<(w - p) where allKnown(x, y) { valid[y * w + x] = true; sources.append(y * w + x) } }
        }
        guard sources.count >= 8 else { return false }
        // the patches to complete: every patch (fully inside the area) that touches the hole
        var targets: [Int] = []
        if h > 2 * p && w > 2 * p {
            let ty0 = max(p, hy0 - p), ty1 = min(h - p - 1, hy1 + p)
            let tx0 = max(p, hx0 - p), tx1 = min(w - p - 1, hx1 + p)
            if ty0 <= ty1 && tx0 <= tx1 {
                for y in ty0...ty1 {
                    for x in tx0...tx1 {
                        var touches = false
                        outer: for dy in -p...p { for dx in -p...p where lv.hole[(y + dy) * w + x + dx] { touches = true; break outer } }
                        if touches { targets.append(y * w + x) }
                    }
                }
            }
        }
        guard !targets.isEmpty else { return true }
        func rand(_ n: Int) -> Int {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Int((rng >> 33) % UInt64(max(1, n)))
        }
        // distance between two patches (all colours), stopping early when already worse than `limit`
        func dist(_ t: Int, _ s: Int, _ limit: Float) -> Float {
            var d: Float = 0
            for dy in -p...p {
                let rt = (t + dy * w) * ch, rs = (s + dy * w) * ch
                for dx in -p...p {
                    let a = rt + dx * ch, b = rs + dx * ch
                    for c in 0..<ch { let e = lv.v[a + c] - lv.v[b + c]; d += e * e }
                }
                if d > limit { return d }
            }
            return d
        }
        var index = [Int32](repeating: -1, count: w * h)
        for (i, t) in targets.enumerated() { index[t] = Int32(i) }
        var match = [Int](repeating: 0, count: targets.count)
        var cost = [Float](repeating: .infinity, count: targets.count)
        let searchR = max(w, h)
        // Thorough: every example is compared where that stays affordable (small spots); elsewhere
        // PatchMatch runs more rounds and searches twice as often
        let exhaustive = thorough && targets.count * sources.count <= 1_500_000
        let rounds = thorough ? (depth == 0 ? 6 : 8) : (depth == 0 ? 4 : 5)
        let searches = thorough ? 2 : 1
        for round in 0..<rounds {
            // PatchMatch: random start, then pass good matches along and search around them
            for i in targets.indices {
                if round == 0 { match[i] = sources[rand(sources.count)] }
                cost[i] = dist(targets[i], match[i], .infinity)
            }
            if exhaustive {
                for i in targets.indices {
                    var best = match[i], bestCost = cost[i]
                    for s in sources {
                        let d = dist(targets[i], s, bestCost)
                        if d < bestCost { best = s; bestCost = d }
                    }
                    match[i] = best; cost[i] = bestCost
                }
            }
            for pass in 0..<(exhaustive ? 0 : 2) {
                let forward = (round + pass) % 2 == 0
                let order: [Int] = forward ? Array(targets.indices) : Array(targets.indices.reversed())
                for i in order {
                    let t = targets[i], tx = t % w, ty = t / w
                    var best = match[i], bestCost = cost[i]
                    // neighbours' matches, shifted
                    for (nx, ny) in forward ? [(tx - 1, ty), (tx, ty - 1)] : [(tx + 1, ty), (tx, ty + 1)] {
                        guard nx >= 0, ny >= 0, nx < w, ny < h else { continue }
                        let j = index[ny * w + nx]
                        guard j >= 0 else { continue }
                        let s = match[Int(j)] + (t - (ny * w + nx))
                        let sx = s % w, sy = s / w
                        guard s >= 0, s < w * h, abs(sx - (match[Int(j)] % w) - (tx - nx)) == 0, sy >= 0, valid[s] else { continue }
                        let d = dist(t, s, bestCost)
                        if d < bestCost { best = s; bestCost = d }
                    }
                    // random search around the best, in shrinking circles
                    for _ in 0..<searches {
                        var radius = searchR
                        while radius >= 1 {
                            let cx = best % w + rand(2 * radius + 1) - radius
                            let cy = best / w + rand(2 * radius + 1) - radius
                            if cx >= p && cy >= p && cx < w - p && cy < h - p {
                                let s = cy * w + cx
                                if valid[s] {
                                    let d = dist(t, s, bestCost)
                                    if d < bestCost { best = s; bestCost = d }
                                }
                            }
                            radius /= 2
                        }
                    }
                    match[i] = best; cost[i] = bestCost
                }
            }
            // voting: each hole pixel from all matched patches that cover it, closer matches counting more
            let sorted = cost.sorted()
            let sigma2 = max(1e-8, sorted[sorted.count / 2])
            var acc = [Float](repeating: 0, count: w * h * ch)
            var wsum = [Float](repeating: 0, count: w * h)
            for (i, t) in targets.enumerated() {
                let s = match[i]
                let wt = exp(-cost[i] / (2 * sigma2))
                for dy in -p...p {
                    for dx in -p...p {
                        let k = t + dy * w + dx
                        guard lv.hole[k] else { continue }
                        let q = s + dy * w + dx
                        for c in 0..<ch { acc[k * ch + c] += wt * lv.v[q * ch + c] }
                        wsum[k] += wt
                    }
                }
            }
            for k in 0..<(w * h) where lv.hole[k] && wsum[k] > 0 {
                for c in 0..<ch { lv.v[k * ch + c] = acc[k * ch + c] / wsum[k] }
            }
        }
        return true
    }

    /// Half size: 2×2 averages; a pixel is part of the hole when any of its four is, known when all are.
    private static func downsample(_ lv: Level) -> Level {
        let w2 = lv.w / 2, h2 = lv.h / 2, ch = lv.ch
        var out = Level(w: w2, h: h2, ch: ch, v: [Float](repeating: 0, count: w2 * h2 * ch),
                        hole: [Bool](repeating: false, count: w2 * h2), known: [Bool](repeating: false, count: w2 * h2))
        for y in 0..<h2 {
            for x in 0..<w2 {
                let ks = [(2 * y) * lv.w + 2 * x, (2 * y) * lv.w + 2 * x + 1, (2 * y + 1) * lv.w + 2 * x, (2 * y + 1) * lv.w + 2 * x + 1]
                let k = y * w2 + x
                for c in 0..<ch { out.v[k * ch + c] = ks.reduce(0) { $0 + lv.v[$1 * ch + c] } / 4 }
                out.hole[k] = ks.contains { lv.hole[$0] }
                out.known[k] = ks.allSatisfy { lv.known[$0] }
            }
        }
        return out
    }

    /// The coarse result as the start of the finer level's hole (bilinear).
    private static func upsampleInto(_ lv: inout Level, _ coarse: Level) {
        let ch = lv.ch
        for k in 0..<(lv.w * lv.h) where lv.hole[k] {
            let fx = max(0, min(Double(coarse.w - 1), (Double(k % lv.w) - 0.5) / 2))
            let fy = max(0, min(Double(coarse.h - 1), (Double(k / lv.w) - 0.5) / 2))
            let ix = min(coarse.w - 2, Int(fx)), iy = min(coarse.h - 2, Int(fy))
            guard ix >= 0, iy >= 0 else { continue }
            let ax = Float(fx - Double(ix)), ay = Float(fy - Double(iy))
            for c in 0..<ch {
                let a = coarse.v[(iy * coarse.w + ix) * ch + c], b = coarse.v[(iy * coarse.w + ix + 1) * ch + c]
                let d = coarse.v[((iy + 1) * coarse.w + ix) * ch + c], e = coarse.v[((iy + 1) * coarse.w + ix + 1) * ch + c]
                lv.v[k * ch + c] = (a * (1 - ax) + b * ax) * (1 - ay) + (d * (1 - ax) + e * ax) * ay
            }
        }
    }

    /// Box blur of one colour of an interleaved area (edges use what is inside).
    private static func boxBlur(_ v: [Float], _ w: Int, _ h: Int, _ ch: Int, _ c: Int, _ r: Int) -> [Float] {
        var tmp = [Float](repeating: 0, count: w * h)
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            var sum: Float = 0, cnt: Float = 0
            for x in 0..<min(w, r + 1) { sum += v[(y * w + x) * ch + c]; cnt += 1 }
            for x in 0..<w {
                tmp[y * w + x] = sum / cnt
                let add = x + r + 1, drop = x - r
                if add < w { sum += v[(y * w + add) * ch + c]; cnt += 1 }
                if drop >= 0 { sum -= v[(y * w + drop) * ch + c]; cnt -= 1 }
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
}
