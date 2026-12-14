// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation
import CoreGraphics
#if canImport(Vision)
import Vision
import simd
#endif

/// How a reference image lies on the image: scale, rotation, mirroring and how much of it is covered.
struct StarAlignment {
    var scale: Double      // reference pixels per image pixel (at preview size)
    var rotation: Double   // degrees
    var mirrored: Bool
    var overlap: Double    // share of the image the reference covers
    var stars: Int
}

// MARK: - Star alignment

/// The reference resampled onto the image (at working size), with the pixels that can be compared.
struct AlignedReference {
    var ref: AstroImage
    /// 1 = compare (inside the reference and not on a star), 0 = ignore.
    var weight: [Float]
    var alignment: StarAlignment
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
    struct TriangleIndex {
        let points: [Pt]
        let triangles: [PlateSolver.Tri]
        let ratios: [Double]

        init(_ stars: [DetectedStar], limit: Int) {
            let points = stars.prefix(limit).map { Pt(x: $0.x, y: $0.y) }
            let triangles = PlateSolver.triangles(points, neighbors: 8).sorted { $0.r1 < $1.r1 }
            self.points = points
            self.triangles = triangles
            ratios = triangles.map(\.r1)
        }
    }

    /// Finds the similarity transform (scale, rotation, shift, optionally mirrored) that maps
    /// the image's stars onto the reference's, from triangles of bright stars.
    static func register(_ a: [DetectedStar], _ b: [DetectedStar], bWidth: Int, bHeight: Int,
                         targetIndex: TriangleIndex? = nil, recordDiagnostics: Bool = true) -> [(Affine, Int)] {
        // The reference may show a much wider (or narrower) field and be processed differently (star
        // reduction), so the brightness order of stars differs: use generous lists on both sides.
        let aTop = Array(a.prefix(70)), aAll = Array(a.prefix(200))
        let aPts = aTop.map { Pt(x: $0.x, y: $0.y) }, aAllPts = aAll.map { Pt(x: $0.x, y: $0.y) }
        let bTop = Array(b.prefix(450))
        guard aPts.count >= 8, bTop.count >= 8 else { return [] }
        let target = targetIndex ?? TriangleIndex(b, limit: 450)
        let bPts = target.points, bTris = target.triangles, r1s = target.ratios
        let aTris = PlateSolver.triangles(aPts, neighbors: 8).filter { $0.size > 25 }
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
        if recordDiagnostics { lastBest = best?.1 ?? 0 }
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
                             aTopN: Int = 40, bTopN: Int = 900, targetIndex: TriangleIndex? = nil,
                             recordDiagnostics: Bool = true) -> [(Affine, Int)] {
        let aPts = Array(a.prefix(aTopN)).map { Pt(x: $0.x, y: $0.y) }
        let aAllPts = Array(a.prefix(150)).map { Pt(x: $0.x, y: $0.y) }
        let bTop = Array(b.prefix(bTopN))
        guard aPts.count >= 8, bTop.count >= 30 else { return [] }
        let target = targetIndex ?? TriangleIndex(b, limit: bTopN)
        let bPts = target.points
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
        let bTris = target.triangles, r1s = target.ratios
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
        if recordDiagnostics { lastBest = max(lastBest, cands.map(\.1).max() ?? 0) }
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

#if canImport(Vision)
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
#endif
}

