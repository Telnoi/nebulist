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

// MARK: - Automatic panorama calibration from one regular photo
//
// A panorama has no reliable field of view in its data, so normally the user clicks two points of known
// compass bearing to fix its width and offset. Instead, the user can hand over one ordinary photo of the
// same spot. That photo IS absolutely placed — plate-solved (exact) or by its compass and lens — so every
// pixel of it has a known azimuth and altitude.
//
// We reproject that photo into an azimuth/altitude picture (a "template") and slide it across the panorama
// over a range of angular scales, scoring each position by normalized cross-correlation (contrast- and
// brightness-invariant, so the two can differ in exposure). The scale and offset that line them up give the
// panorama's degrees-per-pixel, its compass offset and the horizon row — the whole calibration — from the
// one photo, with no landmark clicking. Both pictures are taken from the same tripod spot, so there is no
// parallax and the match is clean when the two were shot in similar light.

enum HorizonRegister {

    /// The calibration recovered from the match.
    struct Result {
        /// Two normalized-x points for `PhotoSky.fromPanorama`.
        var calibration: [(x: Double, az: Double)]
        /// Normalized image row (0…1) at altitude 0.
        var horizonY: Double
        /// Panorama width in degrees, for the status line.
        var azWidth: Double
        /// NCC peak at the best match, 0…1.
        var confidence: Double
    }

    // Working sizes and the altitude band compared (around the horizon and treeline, where both pictures
    // have detail). Kept small: this runs once, and cross-correlation over the whole search is O(pixels²).
    private static let panoWork = 256
    private static let altMin = -6.0, altMax = 20.0
    /// Plausible panorama widths to search, in degrees (iPhone panoramas run from a wide shot to a sweep).
    private static let azTotalRange = (lo: 45.0, hi: 270.0)
    private static let scaleSteps = 18
    /// Below this NCC peak the match is not trusted and the manual calibration is kept.
    static let minConfidence = 0.35

    /// Match the placed anchor photo to the panorama and return the calibration, or nil when no confident
    /// match is found (too few shared features, or the pictures look too different).
    static func register(anchor: CGImage, sky: PhotoSky, panorama pano: CGImage) -> Result? {
        // the panorama, grayscale, at the working width
        let wp = min(panoWork, pano.width)
        guard wp >= 32 else { return nil }
        let hp = max(16, Int((Double(wp) * Double(pano.height) / Double(max(1, pano.width))).rounded()))
        let panoGray = gray(pano, wp, hp)
        guard !panoGray.isEmpty else { return nil }

        // the anchor reprojected into an azimuth/altitude template (built once, at a fine canonical scale)
        guard let can = buildTemplate(anchor: anchor, sky: sky) else { return nil }

        var best = (peak: Float(-2), rWork: 0.0, xoff: 0, yoff: 0)
        for s in 0..<scaleSteps {
            // log-spaced panorama width → degrees per working pixel
            let f = Double(s) / Double(scaleSteps - 1)
            let azTotal = azTotalRange.lo * pow(azTotalRange.hi / azTotalRange.lo, f)
            let rWork = azTotal / Double(wp)                       // degrees per working pixel
            let tw = Int((can.azSpan / rWork).rounded())
            let th = Int(((altMax - altMin) / rWork).rounded())
            guard tw >= 10, tw < wp, th >= 8, th < hp else { continue }
            let t = resample(can.t, can.w, can.h, tw, th)
            let m = resampleMask(can.mask, can.w, can.h, tw, th)
            let r = ncc(t, m, tw, th, panoGray, wp, hp)
            if r.peak > best.peak { best = (r.peak, rWork, r.x, r.y) }
        }
        guard best.peak >= Float(minConfidence) else { return nil }

        // panorama working column X ↔ azimuth = (left edge of template) + (X − xoff) · rWork
        func az(atX xNorm: Double) -> Double { can.azLeft + (xNorm * Double(wp) - Double(best.xoff)) * best.rWork }
        let horizonY = (Double(best.yoff) + altMax / best.rWork) / Double(hp)   // template top row = altMax
        return Result(calibration: [(x: 0.25, az: az(atX: 0.25)), (x: 0.75, az: az(atX: 0.75))],
                      horizonY: min(0.98, max(0.02, horizonY)),
                      azWidth: best.rWork * Double(wp),
                      confidence: Double(best.peak))
    }

    // MARK: Template from the placed anchor

    private struct Template { var t: [Float]; var mask: [Bool]; var w: Int; var h: Int; var azLeft: Double; var azSpan: Double }

    /// Scatter the anchor's grayscale into an (azimuth, altitude) grid using its known per-pixel direction.
    private static func buildTemplate(anchor: CGImage, sky: PhotoSky) -> Template? {
        let aw = min(1000, anchor.width)
        let ah = max(1, Int((Double(anchor.height) * Double(aw) / Double(max(1, anchor.width))).rounded()))
        let g = gray(anchor, aw, ah)
        guard !g.isEmpty else { return nil }

        // azimuth span the photo covers (unwrapped around the first valid sample)
        var ref = Double.nan, azMin = Double.greatestFiniteMagnitude, azMax = -Double.greatestFiniteMagnitude
        for ry in stride(from: 0.1, through: 0.9, by: 0.1) {
            for cx in stride(from: 0.0, through: 1.0, by: 0.02) {
                guard let aa = sky.map(CGPoint(x: cx, y: ry)) else { continue }
                var a = aa.az
                if ref.isNaN { ref = a }
                while a - ref > 180 { a -= 360 }
                while a - ref < -180 { a += 360 }
                azMin = min(azMin, a); azMax = max(azMax, a)
            }
        }
        guard azMax - azMin > 2, azMax - azMin < 180 else { return nil }
        let azSpan = azMax - azMin

        // canonical template resolution (about 320 px wide)
        let deg = azSpan / 320
        let tw = max(16, Int((azSpan / deg).rounded()))
        let th = max(12, Int(((altMax - altMin) / deg).rounded()))
        var acc = [Float](repeating: 0, count: tw * th)
        var cnt = [Float](repeating: 0, count: tw * th)
        for yy in 0..<ah {
            let ny = (Double(yy) + 0.5) / Double(ah)
            for xx in 0..<aw {
                let nx = (Double(xx) + 0.5) / Double(aw)
                guard let aa = sky.map(CGPoint(x: nx, y: ny)), aa.alt >= altMin, aa.alt <= altMax else { continue }
                var a = aa.az
                while a - azMin > 180 { a -= 360 }
                while a - azMin < -180 { a += 360 }
                guard a >= azMin, a <= azMax else { continue }
                let tx = Int((a - azMin) / deg), ty = Int((altMax - aa.alt) / deg)
                guard tx >= 0, tx < tw, ty >= 0, ty < th else { continue }
                let i = ty * tw + tx
                acc[i] += g[yy * aw + xx]; cnt[i] += 1
            }
        }
        var t = [Float](repeating: 0, count: tw * th)
        var mask = [Bool](repeating: false, count: tw * th)
        for i in 0..<tw * th where cnt[i] > 0 { t[i] = acc[i] / cnt[i]; mask[i] = true }
        // fill small gaps left by the scatter (two 1-pixel dilation passes)
        for _ in 0..<2 {
            var t2 = t, m2 = mask
            for y in 0..<th {
                for x in 0..<tw where !mask[y * tw + x] {
                    var s: Float = 0, n: Float = 0
                    for dy in -1...1 { for dx in -1...1 {
                        let yy = y + dy, xx = x + dx
                        if yy >= 0, yy < th, xx >= 0, xx < tw, mask[yy * tw + xx] { s += t[yy * tw + xx]; n += 1 }
                    } }
                    if n > 0 { t2[y * tw + x] = s / n; m2[y * tw + x] = true }
                }
            }
            t = t2; mask = m2
        }
        return Template(t: t, mask: mask, w: tw, h: th, azLeft: azMin, azSpan: azSpan)
    }

    // MARK: Cross-correlation

    /// Best normalized cross-correlation of a masked template over the image; returns the peak and its
    /// top-left position. Only template cells in the mask take part, so gaps and the sky above the trees
    /// do not drag the score down.
    private static func ncc(_ t: [Float], _ m: [Bool], _ tw: Int, _ th: Int,
                            _ img: [Float], _ iw: Int, _ ih: Int) -> (peak: Float, x: Int, y: Int) {
        var tmean: Float = 0; var valid = 0
        for i in 0..<tw * th where m[i] { tmean += t[i]; valid += 1 }
        guard valid > tw * th / 2 else { return (-1, 0, 0) }
        tmean /= Float(valid)
        var tvar: Float = 0
        for i in 0..<tw * th where m[i] { let d = t[i] - tmean; tvar += d * d }
        guard tvar > 1e-6 else { return (-1, 0, 0) }
        let tstd = tvar.squareRoot()

        var best: Float = -2, bx = 0, by = 0
        var oy = 0
        while oy + th <= ih {
            var ox = 0
            while ox + tw <= iw {
                var wmean: Float = 0
                for ty in 0..<th {
                    let irow = (oy + ty) * iw + ox, trow = ty * tw
                    for tx in 0..<tw where m[trow + tx] { wmean += img[irow + tx] }
                }
                wmean /= Float(valid)
                var num: Float = 0, wvar: Float = 0
                for ty in 0..<th {
                    let irow = (oy + ty) * iw + ox, trow = ty * tw
                    for tx in 0..<tw where m[trow + tx] {
                        let a = t[trow + tx] - tmean, b = img[irow + tx] - wmean
                        num += a * b; wvar += b * b
                    }
                }
                if wvar > 1e-6 {
                    let c = num / (tstd * wvar.squareRoot())
                    if c > best { best = c; bx = ox; by = oy }
                }
                ox += 1
            }
            oy += 1
        }
        return (best, bx, by)
    }

    // MARK: Pixels

    /// Grayscale float buffer (0…1), row-major, origin top-left, at a target size.
    private static func gray(_ cg: CGImage, _ w: Int, _ h: Int) -> [Float] {
        var bytes = [UInt8](repeating: 0, count: w * h)
        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return [] }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        // CGContext's origin is bottom-left; flip rows so index 0 is the top of the picture
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            let src = (h - 1 - y) * w, dst = y * w
            for x in 0..<w { out[dst + x] = Float(bytes[src + x]) / 255 }
        }
        return out
    }

    private static func resample(_ src: [Float], _ sw: Int, _ sh: Int, _ dw: Int, _ dh: Int) -> [Float] {
        var out = [Float](repeating: 0, count: dw * dh)
        for y in 0..<dh {
            let fy = (Double(y) + 0.5) * Double(sh) / Double(dh) - 0.5
            let y0 = max(0, min(sh - 1, Int(fy.rounded(.down)))), y1 = min(sh - 1, y0 + 1)
            let ty = Float(max(0, min(1, fy - Double(y0))))
            for x in 0..<dw {
                let fx = (Double(x) + 0.5) * Double(sw) / Double(dw) - 0.5
                let x0 = max(0, min(sw - 1, Int(fx.rounded(.down)))), x1 = min(sw - 1, x0 + 1)
                let tx = Float(max(0, min(1, fx - Double(x0))))
                let a = src[y0 * sw + x0] * (1 - tx) + src[y0 * sw + x1] * tx
                let b = src[y1 * sw + x0] * (1 - tx) + src[y1 * sw + x1] * tx
                out[y * dw + x] = a * (1 - ty) + b * ty
            }
        }
        return out
    }

    private static func resampleMask(_ src: [Bool], _ sw: Int, _ sh: Int, _ dw: Int, _ dh: Int) -> [Bool] {
        var out = [Bool](repeating: false, count: dw * dh)
        for y in 0..<dh {
            let sy = max(0, min(sh - 1, Int(((Double(y) + 0.5) * Double(sh) / Double(dh)).rounded(.down))))
            for x in 0..<dw {
                let sx = max(0, min(sw - 1, Int(((Double(x) + 0.5) * Double(sw) / Double(dw)).rounded(.down))))
                out[y * dw + x] = src[sy * sw + sx]
            }
        }
        return out
    }
}
