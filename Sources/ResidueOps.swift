// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation

// MARK: - Star Residue Removal
//
// Removes what star removal leaves behind: small, bright, round remnants of star cores (and other small
// blemishes such as hot pixels). It finds them automatically and heals spots you click.
//
//  1. Finding: the lightness minus its morphological opening (a "top-hat") keeps only bright features
//     smaller than Max size. A feature counts when it stands out from the local noise by Threshold, is
//     no larger than Max size and round enough: real fine structure (filaments, knots) is long or large.
//  2. Healing: each spot (with its halo, Grow) is filled smoothly from the pixels around it: a harmonic
//     fill that follows any brightness gradient across the spot, not a flat disc.
//  3. Noise matching: noise like the surroundings' is added to the fill, so healed spots do not look
//     smoother than the rest; the edge is feathered.

/// A spot healed by hand: its centre (0…1 of the image width and height, from the top left) and radius
/// (pixels of the image the settings refer to, see `ResidueParams.refWidth`).
struct ResidueSpot: Codable, Equatable, Hashable {
    var x: Double
    var y: Double
    var r: Double
}

/// How the healed spots are filled.
enum ResidueFill: String, CaseIterable, Identifiable, Codable {
    /// Structure and texture continued from the surroundings (patches of the nearby nebulosity).
    case texture = "Nebulosity (texture)"
    /// A smooth surface from the edge, with matching noise (faster; fine on plain sky).
    case smooth = "Smooth"
    var id: String { rawValue }
}

struct ResidueParams: Codable, Equatable {
    /// Find small residues automatically (no longer offered in Retouch; kept for older settings and tests).
    var automatic = false
    /// How far (in noise) a spot has to stand out above its surroundings to count.
    var threshold: Double = 6
    /// Largest residue radius, in pixels of the full image. Larger bright features are kept.
    var maxSize: Double = 8
    /// 0…1: how round a feature has to be (0 = any shape, 1 = only perfectly round spots).
    var roundness: Double = 0.45
    /// The halo around each found core that is healed too, as a share of its size.
    var grow: Double = 1.0
    /// Soft edge around each healed spot (pixels of the full image).
    var feather: Double = 2
    /// 0…1.5: how much noise like the surroundings' is added to the healed spots.
    var noise: Double = 1
    /// How the spots are filled.
    var fill: ResidueFill = .texture
    /// Texture fill: search every patch where that is affordable (small spots), more rounds elsewhere.
    var thorough = false
    /// Spots healed by hand (always healed, whatever the switches and masks).
    var spots: [ResidueSpot] = []
    /// Brush radius for the next spot healed by hand (pixels of the full image).
    var brush: Double = 8
    /// Bright stars whose glow is subtracted (clicked by hand).
    var halos: [HaloSpot] = []
    /// How much of each measured glow is subtracted (1 = all of it).
    var haloStrength: Double = 1
    /// The largest glow radius looked at, in pixels of the full image.
    var haloMax: Double = 250
    /// How softly a halo's filled centre fades into its surroundings, as a share of its size.
    var haloEdge: Double = 0.6
    /// Areas filled content-aware (each a selection drawn with the selection tools).
    var fills: [SelectionMask] = []
    /// Clone stamps, applied in order.
    var clones: [CloneStamp] = []
    /// Clone stamp: Poisson cloning, so the copy meets the destination's brightness and colour.
    var cloneSeamless = true
    /// Brush radius for the next clone stamp (pixels of the full image).
    var cloneBrush: Double = 20
    /// Brush strokes (noise smoothing, colour blotches, soften), applied last, in order.
    var strokes: [BrushStroke] = []
    /// The image width the sizes refer to (the full image); 0 = the image worked on.
    var refWidth: Double = 0
    /// Range limiting on the lightness around each found spot.
    var rangeEnabled = false
    var rangeMin: Double = 0
    var rangeMax: Double = 1
    var rangeFeather: Double = 0.1
    /// Drawn selection: only residues inside are healed automatically.
    var selection = SelectionMask()

    init() {}

    var changesImage: Bool { automatic || !spots.isEmpty || !halos.isEmpty || !fills.isEmpty || !clones.isEmpty || !strokes.isEmpty }

    var summary: String {
        var parts: [String] = []
        if automatic {
            parts.append(String(format: LS("automatic: threshold %.1f, max size %.0f px, roundness %.2f"), threshold, maxSize, roundness))
        }
        if !spots.isEmpty { parts.append(LS("{0} spots by hand", spots.count)) }
        if !halos.isEmpty { parts.append(String(format: LS("%d halos removed (strength %.2f)"), halos.count, haloStrength)) }
        if !fills.isEmpty { parts.append(LS("{0} areas filled", fills.count)) }
        if !clones.isEmpty { parts.append(LS("{0} clone stamps", clones.count) + (cloneSeamless ? "" : LS(" (not seamless)"))) }
        if !strokes.isEmpty { parts.append(LS("{0} brush strokes", strokes.count)) }
        var text = parts.isEmpty ? LS("no change") : parts.joined(separator: ", ")
        if automatic && rangeEnabled { text += String(format: " (range %.2f–%.2f)", rangeMin, rangeMax) }
        if automatic && !selection.isEmpty { text += " (" + selection.label + ")" }
        return text
    }

    private enum CodingKeys: String, CodingKey {
        case automatic, threshold, maxSize, roundness, grow, feather, noise, fill, thorough, spots, brush, halos, haloStrength, haloMax, haloEdge, fills, clones, cloneSeamless, cloneBrush, strokes, refWidth
        case rangeEnabled, rangeMin, rangeMax, rangeFeather, selection
    }
    /// Tolerant: settings saved by another version keep the defaults for what they lack.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ResidueParams()
        func v<T: Decodable>(_ k: CodingKeys, _ def: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? def }
        automatic = v(.automatic, d.automatic)
        threshold = v(.threshold, d.threshold)
        maxSize = v(.maxSize, d.maxSize)
        roundness = v(.roundness, d.roundness)
        grow = v(.grow, d.grow)
        feather = v(.feather, d.feather)
        noise = v(.noise, d.noise)
        fill = v(.fill, d.fill)
        thorough = v(.thorough, d.thorough)
        spots = v(.spots, d.spots)
        brush = v(.brush, d.brush)
        halos = v(.halos, d.halos)
        haloStrength = v(.haloStrength, d.haloStrength)
        haloMax = v(.haloMax, d.haloMax)
        haloEdge = v(.haloEdge, d.haloEdge)
        fills = v(.fills, d.fills)
        clones = v(.clones, d.clones)
        cloneSeamless = v(.cloneSeamless, d.cloneSeamless)
        cloneBrush = v(.cloneBrush, d.cloneBrush)
        strokes = v(.strokes, d.strokes)
        refWidth = v(.refWidth, d.refWidth)
        rangeEnabled = v(.rangeEnabled, d.rangeEnabled)
        rangeMin = v(.rangeMin, d.rangeMin)
        rangeMax = v(.rangeMax, d.rangeMax)
        rangeFeather = v(.rangeFeather, d.rangeFeather)
        selection = v(.selection, d.selection)
    }
}

enum ResidueOp {
    /// One spot to heal: centre and radius in pixels of the image worked on, and how strongly (0…1).
    struct Disk {
        var x: Double
        var y: Double
        var r: Double
        var weight: Float
        /// Its own soft edge (pixels of the image worked on), instead of the general Feather.
        var feather: Double? = nil
    }

    /// Pixels of the image worked on per pixel the settings refer to.
    static func scale(_ img: AstroImage, _ p: ResidueParams) -> Double {
        p.refWidth > 0 ? Double(img.width) / p.refWidth : 1
    }

    // MARK: Finding

    /// The residues found automatically (none when Automatic is off), with their halo.
    static func detect(_ img: AstroImage, _ p: ResidueParams) -> [Disk] {
        guard p.automatic, img.width > 8, img.height > 8 else { return [] }
        let w = img.width, h = img.height, n = w * h
        let s = scale(img, p)
        let maxR = max(1.0, p.maxSize * s)
        let L = lightness(img)
        // the opening removes every bright feature narrower than the structuring element
        let rad = max(1, Int((maxR + 1).rounded(.up)))
        let opened = dilate(erode(L, w, h, rad), w, h, rad)
        var top = [Float](repeating: 0, count: n)
        top.withUnsafeMutableBufferPointer { tb in
            guard let tp = tb.baseAddress else { return }
            Par.ranges(n) { r in for i in r { tp[i] = max(0, L[i] - opened[i]) } }
        }
        // the top-hat's own level and spread per tile: what noise alone gives
        let (level, spread) = tileNoise(top, w, h, tile: 64)
        let k = Float(max(1, p.threshold))
        var seed = [UInt8](repeating: 0, count: n)
        seed.withUnsafeMutableBufferPointer { sb in
            guard let sp = sb.baseAddress else { return }
            Par.rows(h) { rows in
                for y in rows {
                    let ty = min(level.h - 1, y / 64)
                    for x in 0..<w {
                        let t = ty * level.w + min(level.w - 1, x / 64)
                        if top[y * w + x] > level.v[t] + k * spread.v[t] { sp[y * w + x] = 1 }
                    }
                }
            }
        }
        let sel = p.selection.weights(img)
        var disks: [Disk] = []
        var stack: [Int] = []
        let minRound = max(0, min(1, p.roundness))
        for start in 0..<n where seed[start] == 1 {
            // one connected feature (8-connected)
            seed[start] = 2
            stack.removeAll(keepingCapacity: true)
            stack.append(start)
            var area = 0, sx = 0.0, sy = 0.0, sw = 0.0
            var x0 = w, x1 = -1, y0 = h, y1 = -1
            var peak: Float = 0
            var members: [Int] = []
            var tooBig = false
            while let i = stack.popLast() {
                members.append(i)
                let x = i % w, y = i / w
                area += 1
                let t = Double(top[i])
                sx += Double(x) * t; sy += Double(y) * t; sw += t
                x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
                peak = max(peak, top[i])
                for dy in -1...1 {
                    let yy = y + dy
                    if yy < 0 || yy >= h { continue }
                    for dx in -1...1 {
                        let xx = x + dx
                        if xx < 0 || xx >= w || (dx == 0 && dy == 0) { continue }
                        let j = yy * w + xx
                        if seed[j] == 1 { seed[j] = 2; stack.append(j) }
                    }
                }
                if members.count > Int(16 * maxR * maxR) + 64 { tooBig = true; break }   // far too large: real structure
            }
            // drain what is left of a feature that was stopped as too large
            while let i = stack.popLast() {
                let x = i % w, y = i / w
                for dy in -1...1 {
                    let yy = y + dy
                    if yy < 0 || yy >= h { continue }
                    for dx in -1...1 {
                        let xx = x + dx
                        if xx < 0 || xx >= w { continue }
                        let j = yy * w + xx
                        if seed[j] == 1 { seed[j] = 2; stack.append(j) }
                    }
                }
            }
            if tooBig { continue }
            // a single pixel counts only when it stands out clearly (hot pixel, tiny core)
            if area < 2 {
                let x = start % w, y = start / w
                let t = min(level.h - 1, y / 64) * level.w + min(level.w - 1, x / 64)
                if peak < level.v[t] + 2 * k * spread.v[t] { continue }
            }
            let bw = Double(x1 - x0 + 1), bh = Double(y1 - y0 + 1)
            let extent = max(bw, bh) / 2
            let req = (Double(area) / Double.pi).squareRoot()
            if req > maxR || extent > maxR * 1.6 { continue }
            if extent > 1.5 {
                let round = Double(area) / (Double.pi * extent * extent)
                if round < minRound * 0.9 { continue }
            }
            guard sw > 0 else { continue }
            let cx = sx / sw, cy = sy / sw
            var far = 0.0
            for i in members {
                let dx = Double(i % w) - cx, dy = Double(i / w) - cy
                far = max(far, (dx * dx + dy * dy).squareRoot())
            }
            let core = max(far + 0.5, req)
            let radius = core + max(1, core * max(0, p.grow))
            var weight: Float = 1
            if p.rangeEnabled {
                let ci = min(h - 1, max(0, Int(cy.rounded()))) * w + min(w - 1, max(0, Int(cx.rounded())))
                weight *= rangeWeight(Double(opened[ci]), p)
            }
            if let sel {
                let ci = min(h - 1, max(0, Int(cy.rounded()))) * w + min(w - 1, max(0, Int(cx.rounded())))
                weight *= sel[ci]
            }
            if weight > 0.001 { disks.append(Disk(x: cx, y: cy, r: radius, weight: weight)) }
        }
        return disks
    }

    /// A halo's damaged centre (the clipped disc and the ring around it): filled, its brightness from the
    /// surroundings and its fine detail from nearby nebulosity, fading out over a share of its size (Halo edge).
    static func haloCore(_ f: HaloOp.Found, feather: Double, soft: Double = 0.6) -> Disk {
        Disk(x: f.x, y: f.y, r: f.core, weight: 1, feather: max(feather, f.core * max(0.05, soft)))
    }

    /// The spots healed by hand, in pixels of the image worked on.
    static func handDisks(_ img: AstroImage, _ p: ResidueParams) -> [Disk] {
        let s = scale(img, p)
        return p.spots.map {
            Disk(x: $0.x * Double(img.width) - 0.5, y: $0.y * Double(img.height) - 0.5, r: max(1, $0.r * s), weight: 1)
        }
    }

    private static func rangeWeight(_ v: Double, _ p: ResidueParams) -> Float {
        let lo = min(p.rangeMin, p.rangeMax), hi = max(p.rangeMin, p.rangeMax)
        let f = max(1e-4, p.rangeFeather)
        if v >= lo && v <= hi { return 1 }
        let d = v < lo ? lo - v : v - hi
        return Float(max(0, 1 - d / f))
    }

    // MARK: Healing

    /// The image with everything applied: the healing (see `applyCore`), then the brush strokes.
    static func apply(_ img: AstroImage, _ p: ResidueParams) -> AstroImage {
        BrushOp.apply(applyCore(img, p), p.strokes, scale: scale(img, p))
    }

    /// Everything but the brush strokes (the preview keeps this, so painting only reruns the strokes).
    static func applyCore(_ img: AstroImage, _ p: ResidueParams, changed: (CGRect) -> Void = { _ in }) -> AstroImage {
        let s = scale(img, p)
        // the glows of bright stars are subtracted first; then the clone stamps; then everything to be filled
        // (healed spots, the halos' damaged centres, the content-aware fills) in one go
        let halos = HaloOp.measure(img, p)
        var base = HaloOp.subtract(img, halos, strength: p.haloStrength)
        base = CloneOp.apply(base, p.clones, scale: s, seamless: p.cloneSeamless, feather: p.feather * s)
        let disks = detect(base, p) + handDisks(base, p) + halos.map { haloCore($0, feather: p.feather * s, soft: p.haloEdge) }
        return heal(base, disks, extra: fillWeights(base, p), feather: max(0, p.feather * s), noise: Float(max(0, p.noise)),
                    texture: p.fill == .texture, thorough: p.thorough, changed: changed)
    }

    /// How strongly each pixel belongs to an area filled content-aware (the selections' own soft edges).
    static func fillWeights(_ img: AstroImage, _ p: ResidueParams) -> [Float]? {
        guard !p.fills.isEmpty else { return nil }
        var m = [Float](repeating: 0, count: img.planeSize)
        for f in p.fills {
            guard let w = f.weights(img), w.count == m.count else { continue }
            for i in m.indices where w[i] > m[i] { m[i] = w[i] }
        }
        return m
    }

    /// White where the image is healed (grey: partly, at the feathered edges), on the dimmed image.
    static func mask(_ img: AstroImage, _ p: ResidueParams) -> AstroImage {
        let halos = HaloOp.measure(img, p)
        let sub = HaloOp.subtract(img, halos, strength: p.haloStrength)
        let disks = detect(sub, p) + handDisks(sub, p) + halos.map { haloCore($0, feather: p.feather * scale(img, p), soft: p.haloEdge) }
        var wmap = weightMap(img.width, img.height, disks, feather: max(0, p.feather * scale(img, p)))
        if let fw = fillWeights(img, p) { for i in wmap.indices where fw[i] > wmap[i] { wmap[i] = fw[i] } }
        let s = scale(img, p)
        for c in p.clones {
            // the stamps' destinations
            let r = max(1.5, c.r * s), cx = c.x * Double(img.width) - 0.5, cy = c.y * Double(img.height) - 0.5
            let ya = max(0, Int(cy - r)), yb = min(img.height - 1, Int(cy + r)), xa = max(0, Int(cx - r)), xb = min(img.width - 1, Int(cx + r))
            guard ya <= yb, xa <= xb else { continue }
            for y in ya...yb { for x in xa...xb where (Double(x) - cx) * (Double(x) - cx) + (Double(y) - cy) * (Double(y) - cy) <= r * r {
                wmap[y * img.width + x] = max(wmap[y * img.width + x], 0.9)
            } }
        }
        if let bw = BrushOp.weights(img.width, img.height, p.strokes, scale: s) {
            for i in wmap.indices where bw[i] > wmap[i] { wmap[i] = bw[i] }
        }
        let hmap = HaloOp.weights(img.width, img.height, halos)
        let L = lightness(img)
        let px = Par.fill(img.planeSize) { i in max(wmap[i], hmap[i] * 0.8, L[i] * 0.25) }
        return AstroImage(width: img.width, height: img.height, channels: 1, pixels: px)
    }

    /// How strongly each pixel is replaced: 1 inside a spot, falling to 0 over the feather.
    private static func weightMap(_ w: Int, _ h: Int, _ disks: [Disk], feather f: Double) -> [Float] {
        var m = [Float](repeating: 0, count: w * h)
        for d in disks {
            let fe = d.feather ?? f
            let reach = d.r + fe + 1
            let ya = max(0, Int((d.y - reach).rounded(.down))), yb = min(h - 1, Int((d.y + reach).rounded(.up)))
            let xa = max(0, Int((d.x - reach).rounded(.down))), xb = min(w - 1, Int((d.x + reach).rounded(.up)))
            if ya > yb || xa > xb { continue }
            for y in ya...yb {
                for x in xa...xb {
                    let dist = ((Double(x) - d.x) * (Double(x) - d.x) + (Double(y) - d.y) * (Double(y) - d.y)).squareRoot()
                    var v: Float
                    if dist <= d.r { v = 1 }
                    else if fe > 0 && dist < d.r + fe {
                        // smooth fall-off (no kink at either end of the edge)
                        let u = (dist - d.r) / fe
                        v = Float(1 - u * u * (3 - 2 * u))
                    }
                    else { continue }
                    v *= d.weight
                    let i = y * w + x
                    if v > m[i] { m[i] = v }
                }
            }
        }
        return m
    }

    private static func heal(_ img: AstroImage, _ disks: [Disk], extra: [Float]? = nil, feather: Double, noise: Float,
                             texture: Bool, thorough: Bool = false, changed: (CGRect) -> Void) -> AstroImage {
        guard !disks.isEmpty || extra != nil else { return img }
        let w = img.width, h = img.height, n = w * h, ch = img.channels
        var wmap = weightMap(w, h, disks, feather: feather)
        if let extra, extra.count == wmap.count { for i in wmap.indices where extra[i] > wmap[i] { wmap[i] = extra[i] } }
        // the areas to fill: connected pixels with a weight
        var label = [Int32](repeating: -1, count: n)
        var regions: [[Int]] = []
        var stack: [Int] = []
        for start in 0..<n where wmap[start] > 0 && label[start] < 0 {
            let id = Int32(regions.count)
            var members: [Int] = []
            label[start] = id
            stack.append(start)
            while let i = stack.popLast() {
                members.append(i)
                let x = i % w, y = i / w
                if x > 0, wmap[i - 1] > 0, label[i - 1] < 0 { label[i - 1] = id; stack.append(i - 1) }
                if x < w - 1, wmap[i + 1] > 0, label[i + 1] < 0 { label[i + 1] = id; stack.append(i + 1) }
                if y > 0, wmap[i - w] > 0, label[i - w] < 0 { label[i - w] = id; stack.append(i - w) }
                if y < h - 1, wmap[i + w] > 0, label[i + w] < 0 { label[i + w] = id; stack.append(i + w) }
            }
            regions.append(members)
        }
        if texture {
            // astro tuning: star-like spots around the areas are never used as examples for the texture, so a
            // fill cannot copy a star (or a residue) into the gap
            var starParams = ResidueParams()
            starParams.automatic = true
            for d in detect(img, starParams) {
                let r = d.r * 1.5 + 1
                let ya = max(0, Int(d.y - r)), yb = min(h - 1, Int(d.y + r)), xa = max(0, Int(d.x - r)), xb = min(w - 1, Int(d.x + r))
                guard ya <= yb, xa <= xb else { continue }
                for y in ya...yb {
                    for x in xa...xb where label[y * w + x] == -1 && (Double(x) - d.x) * (Double(x) - d.x) + (Double(y) - d.y) * (Double(y) - d.y) <= r * r {
                        label[y * w + x] = -2
                    }
                }
            }
        }
        let src = img.pixels
        // each area is filled on its own (they do not touch), in parallel
        let fills: [[Float]] = Par.map(regions.count) { k -> [Float] in
            let smooth = fillRegion(src, w, h, ch, regions[k], id: Int32(k), label: label, noise: texture ? 0 : noise)
            if texture, let t = TextureFill.fill(src, w, h, ch, regions[k], id: Int32(k), label: label, base: smooth, thorough: thorough) { return t }
            return texture ? fillRegion(src, w, h, ch, regions[k], id: Int32(k), label: label, noise: noise) : smooth
        }
        var out = img
        out.pixels.withUnsafeMutableBufferPointer { ob in
            guard let o = ob.baseAddress else { return }
            for (k, members) in regions.enumerated() {
                let f = fills[k]
                guard f.count == members.count * ch else { continue }
                var minX = w, minY = h, maxX = 0, maxY = 0
                for (m, i) in members.enumerated() {
                    let x = i % w, y = i / w
                    minX = min(minX, x); minY = min(minY, y)
                    maxX = max(maxX, x); maxY = max(maxY, y)
                    let a = wmap[i]
                    for c in 0..<ch {
                        let j = c * n + i
                        o[j] = o[j] + a * (f[c * members.count + m] - o[j])
                    }
                }
                changed(CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1))
            }
        }
        return out
    }

    /// The harmonic (smooth) fill of one area from the pixels around it, with matched noise added.
    /// Returns the values per channel, in the order of `members`.
    private static func fillRegion(_ src: [Float], _ w: Int, _ h: Int, _ ch: Int, _ members: [Int],
                                   id: Int32, label: [Int32], noise: Float) -> [Float] {
        let n = w * h
        var x0 = w, x1 = 0, y0 = h, y1 = 0
        for i in members { let x = i % w, y = i / w; x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y) }
        // a frame of one pixel around the area holds the known values
        let bx0 = max(0, x0 - 1), by0 = max(0, y0 - 1), bx1 = min(w - 1, x1 + 1), by1 = min(h - 1, y1 + 1)
        let bw = bx1 - bx0 + 1, bh = by1 - by0 + 1
        var inside = [Bool](repeating: false, count: bw * bh)
        for i in members { inside[(i / w - by0) * bw + (i % w - bx0)] = true }
        // Each contiguous run shares the same outside neighbours. Find them once
        // for the region so the three colour planes can reuse the same boundaries.
        var left = [Int32](repeating: -1, count: bw * bh)
        var right = left, top = left, bottom = left
        for y in 0..<bh {
            var x = 0
            while x < bw {
                guard inside[y * bw + x] else { x += 1; continue }
                let first = x
                repeat { x += 1 } while x < bw && inside[y * bw + x]
                for column in first..<x {
                    left[y * bw + column] = Int32(first - 1)
                    right[y * bw + column] = Int32(x)
                }
            }
        }
        for x in 0..<bw {
            var y = 0
            while y < bh {
                guard inside[y * bw + x] else { y += 1; continue }
                let first = y
                repeat { y += 1 } while y < bh && inside[y * bw + x]
                for row in first..<y {
                    top[row * bw + x] = Int32(first - 1)
                    bottom[row * bw + x] = Int32(y)
                }
            }
        }
        let iterations = min(400, max(24, 2 * max(bw, bh)))
        var result = [Float](repeating: 0, count: members.count * ch)
        // a fixed random sequence per area: the same image gives the same result
        var rng = UInt64(truncatingIfNeeded: members[0] &* 2654435761) | 1
        func gauss() -> Float {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            let u1 = max(1e-7, Double(rng >> 11) / Double(1 << 53))
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            let u2 = Double(rng >> 11) / Double(1 << 53)
            return Float((-2 * log(u1)).squareRoot() * cos(2 * .pi * u2))
        }
        for c in 0..<ch {
            let off = c * n
            var v = [Float](repeating: 0, count: bw * bh)
            // known values around the area; their mean starts the fill
            var ring: [Float] = []
            for yy in 0..<bh {
                for xx in 0..<bw {
                    let gi = (by0 + yy) * w + (bx0 + xx)
                    v[yy * bw + xx] = src[off + gi]
                    if !inside[yy * bw + xx] {
                        let x = xx, y = yy
                        var touches = false
                        if x > 0, inside[yy * bw + x - 1] { touches = true }
                        if x < bw - 1, inside[yy * bw + x + 1] { touches = true }
                        if y > 0, inside[(y - 1) * bw + xx] { touches = true }
                        if y < bh - 1, inside[(y + 1) * bw + xx] { touches = true }
                        if touches { ring.append(src[off + gi]) }
                    }
                }
            }
            let start = ring.isEmpty ? 0 : ring.reduce(0, +) / Float(ring.count)
            // start from interpolation along the rows and columns (fewer iterations needed)
            for yy in 0..<bh {
                for xx in 0..<bw where inside[yy * bw + xx] {
                    let k = yy * bw + xx
                    let l = Int(left[k]), r = Int(right[k]), u = Int(top[k]), d = Int(bottom[k])
                    var sum: Float = 0, cnt: Float = 0
                    if l >= 0 && r < bw {
                        let t = Float(xx - l) / Float(r - l)
                        sum += v[yy * bw + l] * (1 - t) + v[yy * bw + r] * t; cnt += 1
                    }
                    if u >= 0 && d < bh {
                        let t = Float(yy - u) / Float(d - u)
                        sum += v[u * bw + xx] * (1 - t) + v[d * bw + xx] * t; cnt += 1
                    }
                    v[yy * bw + xx] = cnt > 0 ? sum / cnt : start
                }
            }
            // Laplace equation by over-relaxation: the smoothest surface that meets the surroundings
            let omega: Float = 1.85
            for _ in 0..<iterations {
                var change: Float = 0
                for yy in 0..<bh {
                    for xx in 0..<bw where inside[yy * bw + xx] {
                        var sum: Float = 0, cnt: Float = 0
                        if xx > 0 { sum += v[yy * bw + xx - 1]; cnt += 1 }
                        if xx < bw - 1 { sum += v[yy * bw + xx + 1]; cnt += 1 }
                        if yy > 0 { sum += v[(yy - 1) * bw + xx]; cnt += 1 }
                        if yy < bh - 1 { sum += v[(yy + 1) * bw + xx]; cnt += 1 }
                        guard cnt > 0 else { continue }
                        let k = yy * bw + xx
                        let nv = v[k] + omega * (sum / cnt - v[k])
                        change = max(change, abs(nv - v[k]))
                        v[k] = nv
                    }
                }
                if change < 1e-6 { break }
            }
            // the noise of the surroundings: from differences of neighbouring pixels outside the area
            var diffs: [Float] = []
            let mx0 = max(0, x0 - 6), mx1 = min(w - 1, x1 + 6), my0 = max(0, y0 - 6), my1 = min(h - 1, y1 + 6)
            for y in my0...my1 {
                for x in mx0..<mx1 {
                    let i = y * w + x
                    if label[i] == id || label[i + 1] == id || label[i] == -2 || label[i + 1] == -2 { continue }
                    diffs.append(abs(src[off + i] - src[off + i + 1]))
                }
            }
            var sigma: Float = 0
            if diffs.count >= 8 {
                diffs.sort()
                sigma = 1.4826 * diffs[diffs.count / 2] / Float(2).squareRoot()
            }
            for (m, i) in members.enumerated() {
                let k = (i / w - by0) * bw + (i % w - bx0)
                let value = v[k] + noise * sigma * gauss()
                result[c * members.count + m] = min(1, max(0, value))
            }
        }
        return result
    }

    // MARK: Helpers

    /// Lightness: the mean of the channels.
    static func lightness(_ img: AstroImage) -> [Float] {
        let n = img.planeSize, ch = max(1, img.channels)
        if ch == 1 { return img.pixels }
        var out = [Float](repeating: 0, count: n)
        img.pixels.withUnsafeBufferPointer { pb in
            guard let p = pb.baseAddress else { return }
            out.withUnsafeMutableBufferPointer { ob in
                guard let o = ob.baseAddress else { return }
                Par.ranges(n) { r in
                    for i in r {
                        var s: Float = 0
                        for c in 0..<ch { s += p[c * n + i] }
                        o[i] = s / Float(ch)
                    }
                }
            }
        }
        return out
    }

    /// The plane with its stars taken out (a morphological opening: every bright feature narrower than
    /// 2·radius+1 pixels is removed, extended nebulosity stays). The stretch measures its bright end on
    /// this, so stars do not decide how the nebula is stretched.
    static func withoutStars(_ a: [Float], _ w: Int, _ h: Int, radius r: Int) -> [Float] {
        guard r > 0, w > 2 * r + 1, h > 2 * r + 1, a.count == w * h else { return a }
        return dilate(erode(a, w, h, r), w, h, r)
    }

    private static func erode(_ a: [Float], _ w: Int, _ h: Int, _ r: Int) -> [Float] { filter(a, w, h, r, min: true) }
    private static func dilate(_ a: [Float], _ w: Int, _ h: Int, _ r: Int) -> [Float] { filter(a, w, h, r, min: false) }

    /// Minimum (or maximum) over a square of side 2r+1: rows, then columns, each in linear time.
    private static func filter(_ a: [Float], _ w: Int, _ h: Int, _ r: Int, min isMin: Bool) -> [Float] {
        var tmp = [Float](repeating: 0, count: w * h)
        var out = [Float](repeating: 0, count: w * h)
        a.withUnsafeBufferPointer { ab in
        tmp.withUnsafeMutableBufferPointer { tb in
            guard let ap = ab.baseAddress, let tp = tb.baseAddress else { return }
            // rows are contiguous: filtered straight from the source into place (one queue per thread)
            Par.rows(h) { rows in
                let q = UnsafeMutablePointer<Int>.allocate(capacity: w)
                defer { q.deallocate() }
                for y in rows { slide(ap + y * w, w, r, isMin, tp + y * w, q) }
            }
        }
        }
        tmp.withUnsafeBufferPointer { tb in
        out.withUnsafeMutableBufferPointer { ob in
            guard let tp = tb.baseAddress, let op = ob.baseAddress else { return }
            Par.ranges(w) { cols in
                // one column buffer, result buffer and queue per thread, reused for every column
                let line = UnsafeMutablePointer<Float>.allocate(capacity: h)
                let res = UnsafeMutablePointer<Float>.allocate(capacity: h)
                let q = UnsafeMutablePointer<Int>.allocate(capacity: h)
                defer { line.deallocate(); res.deallocate(); q.deallocate() }
                for x in cols {
                    for y in 0..<h { line[y] = tp[y * w + x] }
                    slide(line, h, r, isMin, res, q)
                    for y in 0..<h { op[y * w + x] = res[y] }
                }
            }
        }
        }
        return out
    }

    /// Sliding minimum / maximum over a window of 2r+1 (a monotonic queue; edges use what is inside),
    /// from `a` (n values) into `out`, with `q` (room for n) as the queue.
    private static func slide(_ a: UnsafePointer<Float>, _ n: Int, _ r: Int, _ isMin: Bool,
                              _ out: UnsafeMutablePointer<Float>, _ q: UnsafeMutablePointer<Int>) {
        var head = 0, tail = 0
        var next = 0
        for i in 0..<n {
            let hi = min(n - 1, i + r)
            while next <= hi {
                let v = a[next]
                while tail > head && (isMin ? a[q[tail - 1]] >= v : a[q[tail - 1]] <= v) { tail -= 1 }
                q[tail] = next; tail += 1
                next += 1
            }
            while q[head] < i - r { head += 1 }
            out[i] = a[q[head]]
        }
    }

    /// Per tile: the median of the values (their usual level) and their spread (from the median absolute
    /// deviation), as a noise reference that follows the image.
    private static func tileNoise(_ a: [Float], _ w: Int, _ h: Int, tile: Int)
        -> (level: (v: [Float], w: Int, h: Int), spread: (v: [Float], w: Int, h: Int)) {
        let tw = max(1, (w + tile - 1) / tile), th = max(1, (h + tile - 1) / tile)
        let res: [(Float, Float)] = Par.map(tw * th) { t -> (Float, Float) in
            let tx = t % tw, ty = t / tw
            var vals: [Float] = []
            vals.reserveCapacity(tile * tile / 4)
            let ya = ty * tile, yb = min(h, ya + tile), xa = tx * tile, xb = min(w, xa + tile)
            var y = ya
            while y < yb { var x = xa; while x < xb { vals.append(a[y * w + x]); x += 2 }; y += 2 }
            guard !vals.isEmpty else { return (0, 0) }
            vals.sort()
            let med = vals[vals.count / 2]
            var dev = vals.map { abs($0 - med) }
            dev.sort()
            return (med, 1.4826 * dev[dev.count / 2])
        }
        var level = res.map(\.0), spread = res.map(\.1)
        // flat or clipped tiles: never less than half the typical spread
        let typical = spread.sorted()[spread.count / 2]
        for i in spread.indices { spread[i] = max(spread[i], typical * 0.5, 1e-5) }
        if level.isEmpty { level = [0] }
        return ((level, tw, th), (spread, tw, th))
    }
}
