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

// MARK: - Built-in background extraction
//
// Sample-based gradient removal on linear data, in the manner of PixInsight's DBE/ABE, Siril's
// background extraction and GraXpert's interpolation methods (independent implementation):
//  • samples: small boxes on empty sky, each measured as a star-rejecting (sigma-clipped) median;
//  • automatic placement: a grid of candidate boxes; boxes on stars, image edges or nebulosity are
//    rejected iteratively against a robust low-order surface (only sky that fits a smooth background
//    survives), with a tolerance in units of the residual scatter;
//  • model: a smoothing thin-plate spline (radial basis functions, regularised) or a least-squares
//    polynomial, per colour channel, evaluated on a coarse grid and scaled up smoothly;
//  • correction: subtraction (light pollution, moon) or division (vignetting), keeping the background
//    level and, optionally, making it neutral.

struct BGSample: Codable, Equatable, Hashable {
    /// Image proportions, 0…1 from the top left.
    var x: Double
    var y: Double
}

enum BGModelKind: String, Codable, CaseIterable, Identifiable {
    case spline = "Thin-plate spline"
    case polynomial = "Polynomial"
    var id: String { rawValue }
    var menuTitle: String { self == .spline ? "Spline" : "Polynomial" }
}

enum BGPlacement: String, Codable, CaseIterable, Identifiable {
    case automatic = "Automatic"
    case manual = "Manual"
    var id: String { rawValue }
}

struct NativeBGParams: Codable, Hashable {
    var placement: BGPlacement = .automatic
    var model: BGModelKind = .spline
    /// Spline: 0 = passes through every sample, 1 = very stiff (close to a plane).
    var smoothing = 0.5
    /// Polynomial degree 1…4.
    var degree = 2
    var correction = "Subtraction"
    /// Automatic placement: samples across the width (the rows follow the aspect ratio).
    var samplesPerRow = 20
    /// Automatic placement: how far above the fitted background a sample may lie (in units of the
    /// samples' scatter). Lower rejects more (safer near nebulosity).
    var tolerance = 1.0
    /// Sample box size, % of the image's shorter side.
    var sampleSize = 1.0
    /// Subtraction / division leaves the same background level in every channel (neutral grey).
    var neutralize = true
    /// Manually placed samples per line ("S", "H", "O"), or under "*" when shared by all lines.
    var manual: [String: [BGSample]] = [:]
    /// One set of sample positions for all lines (each line still gets its own model).
    var shared = true

    /// Where the samples of a line are kept.
    func key(_ line: String) -> String { shared ? "*" : line }

    init() {}
    private enum CodingKeys: String, CodingKey {
        case placement, model, smoothing, degree, correction, samplesPerRow, tolerance, sampleSize, neutralize, manual, shared
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = NativeBGParams()
        func v<T: Decodable>(_ k: CodingKeys, _ x: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? x }
        placement = v(.placement, d.placement)
        model = v(.model, d.model)
        smoothing = v(.smoothing, d.smoothing)
        degree = v(.degree, d.degree)
        correction = v(.correction, d.correction)
        samplesPerRow = v(.samplesPerRow, d.samplesPerRow)
        tolerance = v(.tolerance, d.tolerance)
        sampleSize = v(.sampleSize, d.sampleSize)
        neutralize = v(.neutralize, d.neutralize)
        manual = v(.manual, d.manual)
        shared = v(.shared, d.shared)
    }
}

enum GradientError: LocalizedError {
    case tooFewSamples(Int, Int)
    var errorDescription: String? {
        switch self {
        case .tooFewSamples(let have, let need):
            return "Background extraction needs at least \(need) usable samples, but only \(have) were found. Place more samples on empty sky, raise the tolerance, or use fewer polynomial terms."
        }
    }
}

enum GradientEngine {
    struct Result {
        var image: AstroImage
        var model: AstroImage
        var samples: [BGSample]
        var summary: String
    }

    /// Working copy for measuring samples: box-averaged to at most `maxSide` (less noise, same layout).
    static func workingCopy(_ img: AstroImage, maxSide: Int = 1600) -> AstroImage {
        Preview.downsample(img, maxSide: maxSide)
    }

    /// Box half-size in working-copy pixels.
    static func halfBox(_ img: AstroImage, _ p: NativeBGParams) -> Int {
        max(2, Int((p.sampleSize / 100 * Double(min(img.width, img.height)) / 2).rounded()))
    }

    // MARK: Measuring

    /// Sigma-clipped median of each channel in the box around `s`, or nil when the box is unusable
    /// (outside the image, or on the empty border left by stacking/cropping).
    static func measure(_ img: AstroImage, _ s: BGSample, half: Int) -> [Float]? {
        let w = img.width, h = img.height, n = img.planeSize
        let cx = Int(s.x * Double(w)), cy = Int(s.y * Double(h))
        let x0 = max(0, cx - half), x1 = min(w - 1, cx + half)
        let y0 = max(0, cy - half), y1 = min(h - 1, cy + half)
        guard x1 - x0 >= 2, y1 - y0 >= 2 else { return nil }
        var out: [Float] = []
        var vals: [Float] = []
        vals.reserveCapacity((x1 - x0 + 1) * (y1 - y0 + 1))
        for c in 0..<img.channels {
            vals.removeAll(keepingCapacity: true)
            var empty = 0
            for y in y0...y1 {
                let row = c * n + y * w
                for x in x0...x1 {
                    let v = img.pixels[row + x]
                    if !v.isFinite || v <= 0 { empty += 1; continue }
                    vals.append(v)
                }
            }
            let total = empty + vals.count
            guard total > 0, Double(empty) / Double(total) < 0.05, vals.count >= 4 else { return nil }
            out.append(clippedMedian(&vals))
        }
        return out
    }

    /// Median after rejecting values more than 2.5 σ (from the MAD) away, three passes: stars and hot
    /// pixels in the box do not pull the value up.
    static func clippedMedian(_ v: inout [Float]) -> Float {
        var m = median(&v)
        for _ in 0..<3 {
            var dev = v.map { abs($0 - m) }
            let s = max(1e-7, 1.4826 * median(&dev))
            let kept = v.filter { abs($0 - m) <= 2.5 * s }
            if kept.count < 4 || kept.count == v.count { break }
            v = kept
            m = median(&v)
        }
        return m
    }

    static func median(_ v: inout [Float]) -> Float {
        guard !v.isEmpty else { return 0 }
        return Quantile.select(&v, index: v.count / 2)
    }

    /// Fraction of the box that is clearly brighter than its own median (stars, small structure).
    static func brightFraction(_ img: AstroImage, _ s: BGSample, half: Int, level: Float, sigma: Float) -> Double {
        let w = img.width, h = img.height, n = img.planeSize
        let cx = Int(s.x * Double(w)), cy = Int(s.y * Double(h))
        let x0 = max(0, cx - half), x1 = min(w - 1, cx + half)
        let y0 = max(0, cy - half), y1 = min(h - 1, cy + half)
        guard x1 > x0, y1 > y0 else { return 1 }
        var bright = 0, total = 0
        let ch = img.channels
        for y in y0...y1 {
            for x in x0...x1 {
                var l: Float = 0
                for c in 0..<ch { l += img.pixels[c * n + y * w + x] }
                l /= Float(ch)
                if l > level + 5 * sigma { bright += 1 }
                total += 1
            }
        }
        return Double(bright) / Double(max(1, total))
    }

    // MARK: Automatic placement

    /// Grid of candidates; those on stars, edges or nebulosity are rejected against a robust surface.
    static func autoSamples(_ img: AstroImage, _ p: NativeBGParams) -> [BGSample] {
        let cand = grid(width: img.width, height: img.height, p)
        let ok = skyTest(img, cand, p)
        let kept = cand.indices.filter { ok[$0] }.map { cand[$0] }
        return kept.count >= 8 ? kept : cand
    }

    /// Automatic placement for several lines at once: a grid position becomes a sample only where it is
    /// empty sky in every line (OIII often reaches beyond Hα, so one line alone is not enough).
    static func sharedAutoSamples(_ imgs: [AstroImage], _ p: NativeBGParams) -> [BGSample] {
        guard let first = imgs.first else { return [] }
        let cand = grid(width: first.width, height: first.height, p)
        var ok = [Bool](repeating: true, count: cand.count)
        for img in imgs {
            let t = skyTest(img, cand, p)
            for k in ok.indices where !t[k] { ok[k] = false }
        }
        let kept = cand.indices.filter { ok[$0] }.map { cand[$0] }
        return kept.count >= 8 ? kept : autoSamples(first, p)
    }

    /// Per sample and line: is it empty sky there? (For marking samples that sit on nebulosity in a line.)
    /// Judged against the sky surface the automatic placement finds (from the whole grid), with the same
    /// threshold, so automatically placed samples always pass and only samples on nebulosity are marked.
    static func flags(_ imgs: [String: AstroImage], _ samples: [BGSample], _ p: NativeBGParams) -> [String: [Bool]] {
        var out: [String: [Bool]] = [:]
        for (line, img) in imgs {
            let cand = grid(width: img.width, height: img.height, p)
            let (_, model) = skyRun(img, cand, p)
            guard let model else { out[line] = samples.map { _ in true }; continue }
            let half = halfBox(img, p)
            out[line] = samples.map { s in
                guard let v = measure(img, s, half: half) else { return false }
                let l = Double(v.reduce(0, +) / Float(v.count))
                if brightFraction(img, s, half: half, level: Float(l), sigma: model.sigma) > 0.2 { return false }
                let r = l - model.fit(s.x, s.y) - model.mid
                return r <= p.tolerance * model.scatter * 2 && r >= -4 * model.scatter
            }
        }
        return out
    }

    /// The fitted sky surface of a line and its spread (for judging single samples).
    struct SkyModel {
        var fit: (Double, Double) -> Double
        var mid: Double
        var scatter: Double
        var sigma: Float
    }

    /// The candidate grid (the same for every line of the same size).
    static func grid(width: Int, height: Int, _ p: NativeBGParams) -> [BGSample] {
        let cols = max(4, min(60, p.samplesPerRow))
        let rows = max(3, Int((Double(cols) * Double(height) / Double(max(1, width))).rounded()))
        var out: [BGSample] = []
        for r in 0..<rows {
            for c in 0..<cols {
                out.append(BGSample(x: (Double(c) + 0.5) / Double(cols), y: (Double(r) + 0.5) / Double(rows)))
            }
        }
        return out
    }

    /// For each position: true where the box is usable and lies on empty sky. Boxes on stars or the empty
    /// border fail directly; boxes on nebulosity fail by sitting above a robust surface fitted through the
    /// others (a plane first, which cannot follow a nebula, then a gentle quadratic), by more than the
    /// tolerance in units of the samples' scatter.
    static func skyTest(_ img: AstroImage, _ cand: [BGSample], _ p: NativeBGParams) -> [Bool] {
        skyRun(img, cand, p).0
    }

    static func skyRun(_ img: AstroImage, _ cand: [BGSample], _ p: NativeBGParams) -> ([Bool], SkyModel?) {
        let half = halfBox(img, p)
        // global noise level (luminance)
        let n = img.planeSize, ch = img.channels
        let step = max(1, n / 200_000)
        var lum: [Float] = []
        lum.reserveCapacity(n / step + 1)
        var i = 0
        while i < n {
            var l: Float = 0
            for c in 0..<ch { l += img.pixels[c * n + i] }
            if l > 0 { lum.append(l / Float(ch)) }
            i += step
        }
        let gMed = median(&lum)
        var dev = lum.map { abs($0 - gMed) }
        let gSigma = max(1e-6, 1.4826 * median(&dev))

        var keep = [Bool](repeating: false, count: cand.count)
        var value = [Double](repeating: 0, count: cand.count)
        for (k, s) in cand.enumerated() {
            guard let v = measure(img, s, half: half) else { continue }
            let l = v.reduce(0, +) / Float(v.count)
            if brightFraction(img, s, half: half, level: l, sigma: gSigma) > 0.2 { continue }
            keep[k] = true
            value[k] = Double(l)
        }
        let usable = keep
        guard usable.filter({ $0 }).count >= 8 else { return (keep, nil) }
        let aspect = Double(img.width) / Double(max(1, img.height))
        var model: SkyModel?
        for pass in 0..<10 {
            let idx = keep.indices.filter { keep[$0] }
            guard idx.count >= 8 else { break }
            let deg = pass < 3 ? 1 : 2
            guard let fit = Polynomial.fit(points: idx.map { cand[$0] }, values: idx.map { value[$0] },
                                           degree: deg, aspect: aspect) else { break }
            var kres = idx.map { value[$0] - fit(cand[$0].x, cand[$0].y) }
            kres.sort()
            let mid = kres[kres.count / 2]
            var ad = kres.map { abs($0 - mid) }
            ad.sort()
            let scatter = max(1.4826 * ad[ad.count / 2], Double(gSigma) * 0.02)
            model = SkyModel(fit: fit, mid: mid, scatter: scatter, sigma: gSigma)
            var changed = false
            for k in cand.indices where usable[k] {
                let r = value[k] - fit(cand[k].x, cand[k].y) - mid
                let ok = r <= p.tolerance * scatter * 2 && r >= -4 * scatter
                if ok != keep[k] { keep[k] = ok; changed = true }
            }
            if !changed { break }
        }
        return (keep, model)
    }

    // MARK: Model

    /// Builds the background model for `img` (full size) from measured samples.
    static func model(width w: Int, height h: Int, channels: Int, samples: [BGSample], values: [[Float]],
                      _ p: NativeBGParams) throws -> AstroImage {
        let aspect = Double(w) / Double(max(1, h))
        var fits: [(Double, Double) -> Double] = []
        for c in 0..<channels {
            let v = values.map { Double($0[c]) }
            switch p.model {
            case .spline:
                guard samples.count >= 3, let f = ThinPlateSpline.fit(points: samples, values: v, smoothing: p.smoothing, aspect: aspect)
                else { throw GradientError.tooFewSamples(samples.count, 3) }
                fits.append(f)
            case .polynomial:
                let need = Polynomial.terms(max(1, min(4, p.degree))) + 1
                guard samples.count >= need,
                      let f = Polynomial.fit(points: samples, values: v, degree: max(1, min(4, p.degree)), aspect: aspect)
                else { throw GradientError.tooFewSamples(samples.count, need) }
                fits.append(f)
            }
        }
        // evaluate on a coarse grid, then scale up bilinearly (the model is smooth)
        let gw = max(8, min(w, 384)), gh = max(8, min(h, Int((Double(gw) / aspect).rounded())))
        var model = AstroImage(width: w, height: h, channels: channels, fill: 0)
        let n = w * h
        for c in 0..<channels {
            let f = fits[c]
            let grid = Par.fill(gw * gh) { i in
                Float(f((Double(i % gw) + 0.5) / Double(gw), (Double(i / gw) + 0.5) / Double(gh)))
            }
            let plane = Par.fill(n) { i in
                let fx = (Float(i % w) + 0.5) / Float(w) * Float(gw) - 0.5
                let fy = (Float(i / w) + 0.5) / Float(h) * Float(gh) - 0.5
                let x0 = min(gw - 1, max(0, Int(fx.rounded(.down)))), y0 = min(gh - 1, max(0, Int(fy.rounded(.down))))
                let x1 = min(gw - 1, x0 + 1), y1 = min(gh - 1, y0 + 1)
                let tx = min(1, max(0, fx - Float(x0))), ty = min(1, max(0, fy - Float(y0)))
                let a = grid[y0 * gw + x0] * (1 - tx) + grid[y0 * gw + x1] * tx
                let b = grid[y1 * gw + x0] * (1 - tx) + grid[y1 * gw + x1] * tx
                return a * (1 - ty) + b * ty
            }
            model.pixels.replaceSubrange((c * n)..<((c + 1) * n), with: plane)
        }
        return model
    }

    /// Removes the model, keeping the background level (neutral when asked).
    static func correct(_ img: AstroImage, model: AstroImage, _ p: NativeBGParams) -> AstroImage {
        let n = img.planeSize
        var levels: [Float] = []
        for c in 0..<img.channels {
            var s = stride(from: 0, to: n, by: max(1, n / 50_000)).map { model.pixels[c * n + $0] }
            levels.append(median(&s))
        }
        let common = levels.reduce(0, +) / Float(max(1, levels.count))
        var out = img
        let divide = p.correction == "Division"
        for c in 0..<img.channels {
            let ped = p.neutralize ? common : levels[c]
            let off = c * n
            let m = model.pixels
            out.pixels.withUnsafeMutableBufferPointer { ob in
                guard let o = ob.baseAddress else { return }
                Par.ranges(n) { r in
                    for i in r {
                        let v = o[off + i], b = m[off + i]
                        let x = divide ? v / max(b, 1e-6) * ped : v - b + ped
                        o[off + i] = v <= 0 ? 0 : min(1, max(0, x))   // empty border stays empty
                    }
                }
            }
        }
        return out
    }

    /// The whole extraction: samples (given or automatic), model, correction.
    static func run(_ img: AstroImage, manual: [BGSample]?, _ p: NativeBGParams,
                    working: AstroImage? = nil) throws -> Result {
        let work = working ?? workingCopy(img)
        let half = halfBox(work, p)
        let given = (manual?.isEmpty == false) ? manual! : autoSamples(work, p)
        var used: [BGSample] = [], values: [[Float]] = []
        for s in given {
            if let v = measure(work, s, half: half) { used.append(s); values.append(v) }
        }
        let m = try model(width: img.width, height: img.height, channels: img.channels,
                          samples: used, values: values, p)
        let out = correct(img, model: m, p)
        let how = p.model == .spline ? String(format: LS("thin-plate spline, smoothing %.2f"), p.smoothing)
                                     : "polynomial degree \(p.degree)"
        let source = (manual?.isEmpty == false) ? "manual" : "automatic"
        let summary = "\(used.count) \(source) samples (\(given.count - used.count) unusable), \(how), \(p.correction.lowercased())"
        return Result(image: out, model: m, samples: used, summary: summary)
    }
}

// MARK: - Surface fits

enum Polynomial {
    static func terms(_ d: Int) -> Int { (d + 1) * (d + 2) / 2 }

    private static func basis(_ x: Double, _ y: Double, _ d: Int) -> [Double] {
        var b: [Double] = []
        b.reserveCapacity(terms(d))
        for total in 0...d {
            for j in 0...total { b.append(pow(x, Double(total - j)) * pow(y, Double(j))) }
        }
        return b
    }

    /// Least-squares polynomial of degree `d` through (x, y) → value; coordinates centred and scaled to
    /// −1…1 along the longer side. Returns an evaluator in image proportions.
    static func fit(points: [BGSample], values: [Double], degree d: Int, aspect: Double) -> ((Double, Double) -> Double)? {
        let k = terms(d)
        guard points.count >= k else { return nil }
        let sx = aspect >= 1 ? 1.0 : aspect, sy = aspect >= 1 ? 1 / aspect : 1.0
        func uv(_ x: Double, _ y: Double) -> (Double, Double) { ((x - 0.5) * 2 * sx, (y - 0.5) * 2 * sy) }
        var ata = [Double](repeating: 0, count: k * k)
        var atb = [Double](repeating: 0, count: k)
        for (p, v) in zip(points, values) {
            let (u, w) = uv(p.x, p.y)
            let b = basis(u, w, d)
            for i in 0..<k {
                atb[i] += b[i] * v
                for j in 0..<k { ata[i * k + j] += b[i] * b[j] }
            }
        }
        for i in 0..<k { ata[i * k + i] += 1e-9 }
        guard let coef = LinearSolve.solve(ata, [atb], n: k)?.first else { return nil }
        return { x, y in
            let (u, w) = uv(x, y)
            let b = basis(u, w, d)
            var s = 0.0
            for i in 0..<k { s += coef[i] * b[i] }
            return s
        }
    }
}

enum ThinPlateSpline {
    @inline(__always) static func phi(_ r2: Double) -> Double { r2 < 1e-12 ? 0 : 0.5 * r2 * log(r2) }   // r² ln r

    /// Smoothing thin-plate spline: [K + λI  P; Pᵀ  0] [w; a] = [v; 0], P = [1, x, y]. Coordinates are in
    /// proportions of the longer side, so the bending is the same in both directions.
    static func fit(points: [BGSample], values: [Double], smoothing: Double, aspect: Double) -> ((Double, Double) -> Double)? {
        let n = points.count
        guard n >= 3 else { return nil }
        let sx = aspect >= 1 ? 1.0 : aspect, sy = aspect >= 1 ? 1 / aspect : 1.0
        let px = points.map { $0.x * sx }, py = points.map { $0.y * sy }
        let m = n + 3
        var a = [Double](repeating: 0, count: m * m)
        let lambda = pow(10, -5 + 5 * min(1, max(0, smoothing))) * Double(n) / 100
        for i in 0..<n {
            for j in 0..<n {
                let dx = px[i] - px[j], dy = py[i] - py[j]
                a[i * m + j] = phi(dx * dx + dy * dy)
            }
            a[i * m + i] += lambda
            a[i * m + n] = 1; a[i * m + n + 1] = px[i]; a[i * m + n + 2] = py[i]
            a[n * m + i] = 1; a[(n + 1) * m + i] = px[i]; a[(n + 2) * m + i] = py[i]
        }
        let rhs = values + [0, 0, 0]
        guard let sol = LinearSolve.solve(a, [rhs], n: m)?.first else { return nil }
        let w = Array(sol[0..<n]), c0 = sol[n], c1 = sol[n + 1], c2 = sol[n + 2]
        return { x, y in
            let u = x * sx, v = y * sy
            var s = c0 + c1 * u + c2 * v
            for i in 0..<n {
                let dx = u - px[i], dy = v - py[i]
                s += w[i] * phi(dx * dx + dy * dy)
            }
            return s
        }
    }
}

enum LinearSolve {
    /// Solves A·x = b for each right-hand side (Gaussian elimination with partial pivoting).
    static func solve(_ a0: [Double], _ bs: [[Double]], n: Int) -> [[Double]]? {
        var a = a0
        var b = bs
        for col in 0..<n {
            var piv = col
            var best = abs(a[col * n + col])
            for r in (col + 1)..<max(col + 1, n) where abs(a[r * n + col]) > best { best = abs(a[r * n + col]); piv = r }
            guard best > 1e-14 else { return nil }
            if piv != col {
                for k in 0..<n { a.swapAt(col * n + k, piv * n + k) }
                for j in b.indices { b[j].swapAt(col, piv) }
            }
            let d = a[col * n + col]
            for r in (col + 1)..<max(col + 1, n) {
                let f = a[r * n + col] / d
                if f == 0 { continue }
                for k in col..<n { a[r * n + k] -= f * a[col * n + k] }
                for j in b.indices { b[j][r] -= f * b[j][col] }
            }
        }
        var xs: [[Double]] = []
        for j in b.indices {
            var x = [Double](repeating: 0, count: n)
            for r in stride(from: n - 1, through: 0, by: -1) {
                var s = b[j][r]
                for k in (r + 1)..<max(r + 1, n) { s -= a[r * n + k] * x[k] }
                x[r] = s / a[r * n + r]
            }
            xs.append(x)
        }
        return xs
    }
}
