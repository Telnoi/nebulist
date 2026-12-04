// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.
// Star colours after the idea of PixInsight's CatalogStarColor, written from scratch; star data from
// ESA Gaia DR3 (see THIRD_PARTY_NOTICES.md for the Gaia acknowledgement).

import Foundation

// MARK: - Catalog star colors (after PixInsight's CatalogStarColor)
//
// Each star that matches a Gaia DR3 star gets the color that star would show through RGB filters,
// relative to a white reference. Only the color changes: the luminance (CIE Y) of every pixel is kept,
// so brightness, profile and size stay the same.

enum StarColorMode: String, CaseIterable, Identifiable, Codable {
    case planck = "Planck (PSCM)"
    case catalog = "Catalog (Gaia)"
    case keep = "Keep"
    var id: String { rawValue }
}

enum UnmatchedStars: String, CaseIterable, Identifiable, Codable {
    case leave = "Leave unchanged"
    case fieldAverage = "Field average"
    case white = "White"
    var id: String { rawValue }
}

/// One recolored star.
struct CatalogStar {
    var x: Double
    var y: Double
    /// Recoloring radius (pixels, before growth).
    var radius: Double
    /// Median luminance on rings 0…radius (star light above the background).
    var profile: [Float]
    /// Linear sRGB of the catalog star(s) with luminance 1, before the white reference (nil = unmatched).
    var color: (Float, Float, Float)?
}

struct CatalogStarMap {
    var width: Int
    var height: Int
    var stars: [CatalogStar]
    var matched: Int
    var fieldAverage: (Float, Float, Float)
}

enum StarRGB {
    /// Rec.709 luminance weights (linear).
    static let wr: Float = 0.2126, wg: Float = 0.7152, wb: Float = 0.0722

    @inline(__always) static func lobe(_ l: Double, _ mu: Double, _ s1: Double, _ s2: Double) -> Double {
        let t = (l - mu) / (l < mu ? s1 : s2)
        return exp(-0.5 * t * t)
    }

    /// CIE 1931 color matching functions (Wyman, Sloan & Shirley 2013 multi-lobe fit).
    static func cmf(_ l: Double) -> (Double, Double, Double) {
        let x = 1.056 * lobe(l, 599.8, 37.9, 31.0) + 0.362 * lobe(l, 442.0, 16.0, 26.7) - 0.065 * lobe(l, 501.1, 20.4, 26.2)
        let y = 0.821 * lobe(l, 568.8, 46.9, 40.5) + 0.286 * lobe(l, 530.9, 16.3, 31.1)
        let z = 1.217 * lobe(l, 437.0, 11.8, 36.0) + 0.681 * lobe(l, 459.0, 26.0, 13.8)
        return (x, y, z)
    }

    /// Linear sRGB of a blackbody (energy spectrum through the CIE observer).
    static func blackbody(_ T: Double) -> (Double, Double, Double) {
        let c2 = 1.438_776_9e7 // nm·K
        var X = 0.0, Y = 0.0, Z = 0.0
        var l = 380.0
        while l <= 780 {
            let b = pow(l, -5) / (exp(c2 / (l * T)) - 1)
            let m = cmf(l)
            X += b * m.0; Y += b * m.1; Z += b * m.2
            l += 5
        }
        let r = 3.2406 * X - 1.5372 * Y - 0.4986 * Z
        let g = -0.9689 * X + 1.8758 * Y + 0.0415 * Z
        let bl = 0.0557 * X - 0.2040 * Y + 1.0570 * Z
        return (max(0, r), max(0, g), max(0, bl))
    }

    static func normalized(_ c: (Float, Float, Float)) -> (Float, Float, Float) {
        let y = wr * c.0 + wg * c.1 + wb * c.2
        guard y > 0 else { return (1, 1, 1) }
        return (c.0 / y, c.1 / y, c.2 / y)
    }

    /// Linear sRGB of a Gaia sampled spectrum (energy units) through the CIE observer, luminance 1.
    static func color(spectrum sp: [Float]) -> (Float, Float, Float)? {
        let start = Double(GaiaLocal.spectrumStart), step = Double(GaiaLocal.spectrumStep)
        var X = 0.0, Y = 0.0, Z = 0.0
        for (k, f) in sp.enumerated() {
            let l = start + Double(k) * step
            if l < 380 || l > 780 { continue }
            let m = cmf(l)
            let v = Double(max(0, f))
            X += v * m.0; Y += v * m.1; Z += v * m.2
        }
        guard Y > 0 else { return nil }
        let r = 3.2406 * X - 1.5372 * Y - 0.4986 * Z
        let g = -0.9689 * X + 1.8758 * Y + 0.0415 * Z
        let b = 0.0557 * X - 0.2040 * Y + 1.0570 * Z
        return normalized((Float(max(0, r)), Float(max(0, g)), Float(max(0, b))))
    }

    /// Blackbody color with luminance 1.
    static func color(temperature T: Double) -> (Float, Float, Float) {
        let s = blackbody(T)
        return normalized((Float(s.0), Float(s.1), Float(s.2)))
    }

    /// Star color relative to the white reference (the white reference maps to R = G = B), luminance 1.
    static func relative(_ c: (Float, Float, Float), white: (Float, Float, Float)) -> (Float, Float, Float) {
        normalized((c.0 / max(white.0, 1e-9), c.1 / max(white.1, 1e-9), c.2 / max(white.2, 1e-9)))
    }
}

enum CatalogColor {
    /// Detects the stars, matches them to Gaia and measures each star's recoloring radius.
    static func buildMap(linear img: AstroImage, solution: PlateSolution, catalog: [GaiaStar],
                         sensitivity: Double, tolerance: Double) -> CatalogStarMap {
        let w = img.width, h = img.height, n = img.planeSize
        var Y = [Float](repeating: 0, count: n)
        img.pixels.withUnsafeBufferPointer { s in
            for i in 0..<n {
                Y[i] = max(0, StarRGB.wr * s[i] + StarRGB.wg * s[n + i] + StarRGB.wb * s[2 * n + i])
            }
        }
        let sigmas = Float(25 - 20 * min(1, max(0, sensitivity)))
        let detected = PlateSolver.detect(Y, width: w, height: h, maxStars: 60_000, sigmas: sigmas)
        // Noise of the star layer, to know where a profile has reached the background.
        let sorted = Filters.sortedSample(Y)
        let med = Filters.quantile(sorted, 0.5)
        var dev = sorted.map { abs($0 - med) }
        dev.sort()
        let noise = max(1.4826 * Filters.quantile(dev, 0.5), 1e-7)

        // Catalog positions in a grid for quick lookups.
        let cell = 16
        let gw = w / cell + 1, gh = h / cell + 1
        var grid = [[Int]](repeating: [], count: gw * gh)
        var pos: [Pt] = []
        for (k, s) in catalog.enumerated() {
            let p = solution.pixel(ra: s.ra, dec: s.dec) ?? Pt(x: -1e9, y: -1e9)
            pos.append(p)
            guard p.x >= 0, p.y >= 0, p.x < Double(w), p.y < Double(h) else { continue }
            grid[Int(p.y) / cell * gw + Int(p.x) / cell].append(k)
        }

        var stars: [CatalogStar] = []
        var matched = 0
        var sumR: Float = 0, sumG: Float = 0, sumB: Float = 0
        let maxR = min(1024, min(w, h) / 3, 300)
        // Pixel offsets of each ring (radius r ± 0.5).
        var rings = [[(Int, Int)]](repeating: [], count: maxR + 1)
        for dy in -maxR...maxR {
            for dx in -maxR...maxR {
                let r = Int((Double(dx * dx + dy * dy)).squareRoot().rounded())
                if r <= maxR { rings[r].append((dx, dy)) }
            }
        }
        for d in detected {
            // All catalog stars within the tolerance (unresolved pairs get their combined light).
            var cr: Double = 0, cg: Double = 0, cb: Double = 0, total: Double = 0
            let gx = Int(d.x) / cell, gy = Int(d.y) / cell
            for yy in max(0, gy - 1)...min(gh - 1, gy + 1) {
                for xx in max(0, gx - 1)...min(gw - 1, gx + 1) {
                    for k in grid[yy * gw + xx] {
                        let p = pos[k]
                        guard hypot(p.x - d.x, p.y - d.y) <= tolerance else { continue }
                        let c: (Float, Float, Float)
                        if let sp = catalog[k].spectrum, let sc = StarRGB.color(spectrum: sp) {
                            c = sc
                        } else if let bpRp = catalog[k].bpRp {
                            c = StarRGB.color(temperature: SPCC.temperature(bpRp: bpRp))
                        } else {
                            continue
                        }
                        let flux = pow(10, -0.4 * catalog[k].g)
                        cr += Double(c.0) * flux; cg += Double(c.1) * flux; cb += Double(c.2) * flux
                        total += flux
                    }
                }
            }
            var color: (Float, Float, Float)? = nil
            if total > 0 {
                color = StarRGB.normalized((Float(cr / total), Float(cg / total), Float(cb / total)))
                matched += 1
                sumR += color!.0; sumG += color!.1; sumB += color!.2
            }
            // Radius: walk outward on ring medians until the profile stops falling.
            let cx = Int(d.x.rounded()), cy = Int(d.y.rounded())
            var profile: [Float] = []
            var prev = Float.greatestFiniteMagnitude
            var radius = 1
            for r in 0...maxR {
                var ring: [Float] = []
                ring.reserveCapacity(rings[r].count)
                for (dx, dy) in rings[r] {
                    let x = cx + dx, y = cy + dy
                    if x < 0 || y < 0 || x >= w || y >= h { continue }
                    ring.append(Y[y * w + x])
                }
                if ring.isEmpty { break }
                ring.sort()
                let m = max(0, ring[ring.count / 2] - med)
                if r > 1 && (m >= prev || m <= noise) {
                    radius = r
                    break
                }
                profile.append(m)
                prev = m
                radius = r + 1
            }
            stars.append(CatalogStar(x: d.x, y: d.y, radius: Double(max(2, radius)), profile: profile, color: color))
        }
        let avg = matched > 0
            ? StarRGB.normalized((sumR / Float(matched), sumG / Float(matched), sumB / Float(matched)))
            : (Float(1), Float(1), Float(1))
        return CatalogStarMap(width: w, height: h, stars: stars, matched: matched, fieldAverage: avg)
    }

    /// Recolors the star light; the luminance of every pixel stays the same.
    static func apply(_ img: AstroImage, map: CatalogStarMap, amount: Double, saturation: Double,
                      growth: Double, unmatched: UnmatchedStars, whiteT: Double) -> AstroImage {
        guard img.channels >= 3, map.width > 0 else { return img }
        let w = img.width, h = img.height, n = img.planeSize
        let scale = Double(w) / Double(map.width)
        let sat = Float(max(0, saturation))
        let white = StarRGB.color(temperature: whiteT)
        // Weighted color per pixel: Σ weight·color, Σ weight·fade, Σ weight.
        var wSum = [Float](repeating: 0, count: n)
        var fSum = [Float](repeating: 0, count: n)
        var cR = [Float](repeating: 0, count: n), cG = [Float](repeating: 0, count: n), cB = [Float](repeating: 0, count: n)
        // Light of stars that keep their color (unmatched, left unchanged): counted so that a neighbor's
        // footprint does not recolor them.
        var keep = [Float](repeating: 0, count: n)
        for s in map.stars {
            var col: (Float, Float, Float) = (1, 1, 1)
            var keepColor = false
            if let c = s.color {
                col = StarRGB.relative(c, white: white)
            } else {
                switch unmatched {
                case .leave: keepColor = true
                case .fieldAverage: col = StarRGB.relative(map.fieldAverage, white: white)
                case .white: col = (1, 1, 1)
                }
            }
            // Saturation about the gray of the same luminance (hue preserved).
            col = (1 + (col.0 - 1) * sat, 1 + (col.1 - 1) * sat, 1 + (col.2 - 1) * sat)
            col = (max(0, col.0), max(0, col.1), max(0, col.2))
            let R = s.radius * (keepColor ? 1 : growth) * scale
            let R0 = s.radius * scale
            guard R >= 1 else { continue }
            let cx = s.x * scale, cy = s.y * scale
            let x0 = max(0, Int(cx - R)), x1 = min(w - 1, Int(cx + R) + 1)
            let y0 = max(0, Int(cy - R)), y1 = min(h - 1, Int(cy + R) + 1)
            if x0 > x1 || y0 > y1 { continue }
            let profScale = Double(s.profile.count) / max(1, R0)
            for y in y0...y1 {
                for x in x0...x1 {
                    let d = hypot(Double(x) - cx, Double(y) - cy)
                    if d > R { continue }
                    let fade: Float = d > 0.75 * R ? Float((R - d) / (0.25 * R)) : 1
                    // The star's own light at this distance: its measured profile, then an inverse-square tail.
                    var weight: Float = 1e-6
                    if let last = s.profile.last {
                        let pi = Int(d * profScale)
                        if pi < s.profile.count {
                            weight = max(1e-6, s.profile[pi])
                        } else {
                            let k = Float(R0 / max(d, 1e-6))
                            weight = max(1e-6, last * k * k)
                        }
                    }
                    let i = y * w + x
                    if keepColor {
                        keep[i] += weight
                        continue
                    }
                    wSum[i] += weight
                    fSum[i] += weight * fade
                    cR[i] += weight * col.0
                    cG[i] += weight * col.1
                    cB[i] += weight * col.2
                }
            }
        }
        var out = img
        let a = Float(min(1, max(0, amount)))
        out.pixels.withUnsafeMutableBufferPointer { ob in
            guard let o = ob.baseAddress else { return }
            Par.ranges(n) { range in
                for i in range {
                    let ws = wSum[i]
                    if ws <= 0 { continue }
                    // Share of this pixel's star light that belongs to recolored stars.
                    let share = ws / (ws + keep[i])
                    let r0 = max(0, o[i]), g0 = max(0, o[n + i]), b0 = max(0, o[2 * n + i])
                    let Y = StarRGB.wr * r0 + StarRGB.wg * g0 + StarRGB.wb * b0
                    var tr = cR[i] / ws * Y, tg = cG[i] / ws * Y, tb = cB[i] / ws * Y
                    // Clipped cores: move toward the gray of the same luminance until in gamut.
                    let top = max(tr, tg, tb)
                    if top > 1 && Y < 1 {
                        let k = (1 - Y) / max(top - Y, 1e-9)
                        tr = Y + (tr - Y) * k; tg = Y + (tg - Y) * k; tb = Y + (tb - Y) * k
                    }
                    let f = a * min(1, fSum[i] / ws) * share
                    o[i] = r0 + (tr - r0) * f
                    o[n + i] = g0 + (tg - g0) * f
                    o[2 * n + i] = b0 + (tb - b0) * f
                }
            }
        }
        return out
    }
}
