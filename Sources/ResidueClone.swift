// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation

// MARK: - Clone stamp for Retouch
//
// Copies a round, soft-edged piece of the image from a source spot onto a destination spot. Seamless
// (the default) is Poisson cloning (Pérez, Gangnet & Blake, "Poisson image editing", 2003): the source's
// detail is copied, but its overall level is bent to meet the destination's surroundings all around the
// edge, so a piece of nebulosity taken from a brighter or differently coloured area still fits.

/// One stamp: where it goes and where it copies from (0…1 of the image, from the top left), and its
/// radius (pixels of the image the settings refer to).
struct CloneStamp: Codable, Equatable, Hashable {
    var x: Double
    var y: Double
    var sx: Double
    var sy: Double
    var r: Double
}

enum CloneOp {
    /// One stamp's result: the box it changes (pixels of the image) and the new values there, channel
    /// after channel, already blended with what was there before.
    struct Box {
        var x: Int
        var y: Int
        var w: Int
        var h: Int
        var values: [Float]
    }

    /// The image with every stamp applied, in order (a later stamp may copy from an earlier one).
    static func apply(_ img: AstroImage, _ stamps: [CloneStamp], scale s: Double, seamless: Bool, feather: Double,
                      changed: (CGRect) -> Void = { _ in }) -> AstroImage {
        guard !stamps.isEmpty else { return img }
        var out = img
        let w = img.width, h = img.height, n = w * h, ch = img.channels
        for st in stamps {
            guard let b = stamp(out, st, scale: s, seamless: seamless, feather: feather) else { continue }
            changed(CGRect(x: b.x, y: b.y, width: b.w, height: b.h))
            out.pixels.withUnsafeMutableBufferPointer { ob in
                guard let o = ob.baseAddress else { return }
                for c in 0..<ch {
                    for y in 0..<b.h {
                        for x in 0..<b.w { o[c * n + (b.y + y) * w + b.x + x] = b.values[(c * b.h + y) * b.w + x] }
                    }
                }
            }
        }
        return out
    }

    /// The box one stamp changes, without touching the rest of the image (also for the live preview
    /// under the pointer before a click). `quick` does fewer finishing sweeps (a difference too small to see);
    /// `cancelled` lets a preview stop early, and it then returns nil.
    static func stamp(_ img: AstroImage, _ st: CloneStamp, scale s: Double, seamless: Bool, feather: Double,
                      quick: Bool = false, cancelled: () -> Bool = { false }) -> Box? {
        let w = img.width, h = img.height, n = w * h, ch = img.channels
        let r = max(1.5, st.r * s)
        let f = max(1, max(feather, r * 0.35))
        let cx = st.x * Double(w) - 0.5, cy = st.y * Double(h) - 0.5
        let dx = Int(((st.sx - st.x) * Double(w)).rounded()), dy = Int(((st.sy - st.y) * Double(h)).rounded())
        if dx == 0 && dy == 0 { return nil }
        let reach = r + f + 1
        let bx0 = max(0, Int((cx - reach).rounded(.down))), by0 = max(0, Int((cy - reach).rounded(.down)))
        let bx1 = min(w - 1, Int((cx + reach).rounded(.up))), by1 = min(h - 1, Int((cy + reach).rounded(.up)))
        guard bx0 < bx1, by0 < by1 else { return nil }
        let bw = bx1 - bx0 + 1, bh = by1 - by0 + 1, bn = bw * bh
        // how much of each pixel is replaced: 1 inside the brush, a smooth fall-off over the soft edge
        var wt = [Float](repeating: 0, count: bn)
        for y in 0..<bh {
            for x in 0..<bw {
                let d = ((Double(bx0 + x) - cx) * (Double(bx0 + x) - cx) + (Double(by0 + y) - cy) * (Double(by0 + y) - cy)).squareRoot()
                if d <= r { wt[y * bw + x] = 1 }
                else if d < r + f { let u = (d - r) / f; wt[y * bw + x] = Float(1 - u * u * (3 - 2 * u)) }
            }
        }
        let inside = wt.map { $0 > 0 }
        var values = [Float](repeating: 0, count: ch * bn)
        var stopped = false
        let lock = NSLock()
        img.pixels.withUnsafeBufferPointer { sb in
            values.withUnsafeMutableBufferPointer { vb in
                guard let src = sb.baseAddress, let out = vb.baseAddress else { return }
                // the channels at the same time
                DispatchQueue.concurrentPerform(iterations: ch) { c in
                    let plane = src + c * n
                    @inline(__always) func source(_ x: Int, _ y: Int) -> Float {
                        let sx = min(w - 1, max(0, x + dx)), sy = min(h - 1, max(0, y + dy))
                        return plane[sy * w + sx]
                    }
                    // Poisson cloning: the copy plus the smoothest correction that makes it meet the
                    // destination all around the edge of the stamp
                    var corr = [Float](repeating: 0, count: bn)
                    if seamless {
                        for y in 0..<bh {
                            for x in 0..<bw {
                                let gx = bx0 + x, gy = by0 + y
                                corr[y * bw + x] = plane[gy * w + gx] - source(gx, gy)
                            }
                        }
                        if !harmonic(&corr, bw, bh, inside, fine: quick ? 60 : 400, cancelled: cancelled) {
                            lock.lock(); stopped = true; lock.unlock()
                            return
                        }
                    }
                    for y in 0..<bh {
                        for x in 0..<bw {
                            let k = y * bw + x
                            let gx = bx0 + x, gy = by0 + y
                            let old = plane[gy * w + gx]
                            let copy = max(0, min(1, source(gx, gy) + corr[k]))
                            out[(c * bh + y) * bw + x] = old + wt[k] * (copy - old)
                        }
                    }
                }
            }
        }
        if stopped { return nil }
        return Box(x: bx0, y: by0, w: bw, h: bh, values: values)
    }

    /// Replaces the values inside with the smoothest surface that meets those around. Coarse to fine:
    /// the surface is first solved on a grid half the size (and so on down), which gives a close start,
    /// so a few over-relaxation sweeps at full size finish it. False when `cancelled` stopped it.
    @discardableResult
    private static func harmonic(_ v: inout [Float], _ w: Int, _ h: Int, _ inside: [Bool], fine: Int,
                                 cancelled: () -> Bool) -> Bool {
        let cells = (0..<(w * h)).filter { inside[$0] }
        guard !cells.isEmpty else { return true }
        let sweeps: Int
        if max(w, h) > 24 {
            // the half-size grid: a cell is known when any of its pixels is, with their mean
            let cw = (w + 1) / 2, chh = (h + 1) / 2
            var cv = [Float](repeating: 0, count: cw * chh)
            var cin = [Bool](repeating: false, count: cw * chh)
            for cy in 0..<chh {
                for cx in 0..<cw {
                    var sum: Float = 0, cnt: Float = 0
                    for yy in (2 * cy)..<min(h, 2 * cy + 2) {
                        for xx in (2 * cx)..<min(w, 2 * cx + 2) where !inside[yy * w + xx] { sum += v[yy * w + xx]; cnt += 1 }
                    }
                    if cnt > 0 { cv[cy * cw + cx] = sum / cnt } else { cin[cy * cw + cx] = true }
                }
            }
            if !harmonic(&cv, cw, chh, cin, fine: fine, cancelled: cancelled) { return false }
            // start from the half-size surface, sampled bilinearly
            for k in cells {
                let x = k % w, y = k / w
                let fx = min(Double(cw - 1), max(0, (Double(x) - 0.5) / 2)), fy = min(Double(chh - 1), max(0, (Double(y) - 0.5) / 2))
                let x0 = Int(fx), y0 = Int(fy), x1 = min(cw - 1, x0 + 1), y1 = min(chh - 1, y0 + 1)
                let ax = Float(fx - Double(x0)), ay = Float(fy - Double(y0))
                let top = cv[y0 * cw + x0] * (1 - ax) + cv[y0 * cw + x1] * ax
                let bottom = cv[y1 * cw + x0] * (1 - ax) + cv[y1 * cw + x1] * ax
                v[k] = top * (1 - ay) + bottom * ay
            }
            sweeps = fine
        } else {
            var ring: Float = 0, rc: Float = 0
            for k in 0..<(w * h) where !inside[k] { ring += v[k]; rc += 1 }
            let start = rc > 0 ? ring / rc : 0
            for k in cells { v[k] = start }
            sweeps = max(60, 4 * max(w, h))
        }
        var stopped = false
        v.withUnsafeMutableBufferPointer { vb in
            guard let p = vb.baseAddress else { return }
            for i in 0..<sweeps {
                if i % 8 == 0 && cancelled() { stopped = true; return }
                var change: Float = 0
                for k in cells {
                    let x = k % w
                    var sum: Float = 0, cnt: Float = 0
                    if x > 0 { sum += p[k - 1]; cnt += 1 }
                    if x < w - 1 { sum += p[k + 1]; cnt += 1 }
                    if k >= w { sum += p[k - w]; cnt += 1 }
                    if k + w < w * h { sum += p[k + w]; cnt += 1 }
                    let nv = p[k] + 1.8 * (sum / cnt - p[k])
                    change = max(change, abs(nv - p[k]))
                    p[k] = nv
                }
                if change < 1e-6 { break }
            }
        }
        return !stopped
    }
}
