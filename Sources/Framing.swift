// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation
import SwiftUI

// MARK: - Framing: aspect presets, rotation with crop, crop handles
//
// Step 2 (Crop) works on the linear stacks: its frame only cuts pixels away (nothing is resampled before
// background extraction and deconvolution). Turning by any angle resamples the image, so it is done once,
// at the end (Signature builder), on the finished picture.

/// The shape a crop frame keeps (width : height).
enum CropAspect: String, Codable, CaseIterable, Identifiable {
    case free = "Free"
    case original = "Original"
    case square = "1:1"
    case r3x2 = "3:2"
    case r2x3 = "2:3"
    case r4x3 = "4:3"
    case r3x4 = "3:4"
    case r16x9 = "16:9"
    case r9x16 = "9:16"
    case r5x4 = "5:4"
    case r4x5 = "4:5"
    var id: String { rawValue }
    var title: String { self == .free || self == .original ? LS(rawValue) : rawValue }

    /// Width / height, or nil (free). `original`: the image's own.
    func ratio(original: Double) -> Double? {
        switch self {
        case .free: return nil
        case .original: return original
        case .square: return 1
        case .r3x2: return 3.0 / 2
        case .r2x3: return 2.0 / 3
        case .r4x3: return 4.0 / 3
        case .r3x4: return 3.0 / 4
        case .r16x9: return 16.0 / 9
        case .r9x16: return 9.0 / 16
        case .r5x4: return 5.0 / 4
        case .r4x5: return 4.0 / 5
        }
    }

    /// The largest frame of this shape inside `r`, around its centre.
    static func fit(_ a: Double, in r: CGRect) -> CGRect {
        guard a > 0, r.width > 0, r.height > 0 else { return r }
        var w = r.width, h = r.height
        if w / h > CGFloat(a) { w = h * CGFloat(a) } else { h = w / CGFloat(a) }
        return CGRect(x: r.midX - w / 2, y: r.midY - h / 2, width: w, height: h)
    }
}

/// The frame of the finished picture: turned by any angle, then cropped (corners without image are
/// always left out).
struct FrameSpec: Codable, Equatable {
    /// Degrees, clockwise on screen.
    var angle = 0.0
    /// Centre of the crop relative to the centre of the turned image, and its size (image pixels).
    /// Size 0: the largest frame of the chosen shape.
    var cx = 0.0, cy = 0.0, w = 0.0, h = 0.0
    var aspect: CropAspect = .original

    func ratio(width: Double, height: Double) -> Double? {
        let turns = Int((angle / 90).rounded())
        let quarterTurn = abs(angle - Double(turns) * 90) < 1e-6 && turns % 2 != 0
        return aspect.ratio(original: quarterTurn ? height / width : width / height)
    }

    var isIdentity: Bool { abs(angle) < 1e-6 && w <= 0 && (aspect == .original || aspect == .free) }

    func scaled(_ f: Double) -> FrameSpec {
        var s = self
        s.cx *= f; s.cy *= f; s.w *= f; s.h *= f
        return s
    }
}

enum Frame {
    /// Size of the image turned by `angle` (its bounding box).
    static func canvas(_ W: Double, _ H: Double, angle: Double) -> CGSize {
        let a = angle * .pi / 180
        return CGSize(width: abs(W * cos(a)) + abs(H * sin(a)), height: abs(W * sin(a)) + abs(H * cos(a)))
    }

    /// A point of the turned image → the same point in the image as it is.
    static func toSource(_ p: CGPoint, _ W: Double, _ H: Double, angle: Double) -> CGPoint {
        let c = canvas(W, H, angle: angle)
        let a = angle * .pi / 180, co = cos(a), si = sin(a)
        let dx = Double(p.x) - Double(c.width) / 2, dy = Double(p.y) - Double(c.height) / 2
        return CGPoint(x: co * dx + si * dy + W / 2, y: -si * dx + co * dy + H / 2)
    }

    /// The frame lies wholly on the image (no empty corners).
    static func fits(_ r: CGRect, _ W: Double, _ H: Double, angle: Double) -> Bool {
        guard r.width >= 1, r.height >= 1 else { return false }
        let e = 1e-3
        for p in [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                  CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)] {
            let s = toSource(p, W, H, angle: angle)
            if s.x < -e || s.y < -e || Double(s.x) > W + e || Double(s.y) > H + e { return false }
        }
        return true
    }

    /// The largest frame of shape `a` around `center` that lies on the image.
    static func largest(_ a: Double, center: CGPoint, _ W: Double, _ H: Double, angle: Double) -> CGRect {
        var lo = 0.0, hi = Double(canvas(W, H, angle: angle).height) * 2
        for _ in 0..<40 {
            let m = (lo + hi) / 2
            let r = CGRect(x: Double(center.x) - m * a / 2, y: Double(center.y) - m / 2, width: m * a, height: m)
            if fits(r, W, H, angle: angle) { lo = m } else { hi = m }
        }
        return CGRect(x: Double(center.x) - lo * a / 2, y: Double(center.y) - lo / 2, width: lo * a, height: lo)
    }

    /// `r` made smaller around its centre until it lies on the image.
    static func shrunk(_ r: CGRect, _ W: Double, _ H: Double, angle: Double) -> CGRect {
        if fits(r, W, H, angle: angle) { return r }
        var lo = 0.0, hi = 1.0
        func at(_ k: Double) -> CGRect {
            CGRect(x: Double(r.midX) - Double(r.width) * k / 2, y: Double(r.midY) - Double(r.height) * k / 2,
                   width: Double(r.width) * k, height: Double(r.height) * k)
        }
        for _ in 0..<40 {
            let m = (lo + hi) / 2
            if fits(at(m), W, H, angle: angle) { lo = m } else { hi = m }
        }
        return at(lo)
    }

    /// The frame in the turned image's pixels.
    static func rect(_ s: FrameSpec, width: Int, height: Int) -> CGRect {
        let W = Double(width), H = Double(height)
        let c = canvas(W, H, angle: s.angle)
        let centre = CGPoint(x: Double(c.width) / 2 + s.cx, y: Double(c.height) / 2 + s.cy)
        var r: CGRect
        if s.w <= 0 || s.h <= 0 {
            r = largest(s.ratio(width: W, height: H) ?? Double(c.width / c.height), center: CGPoint(x: c.width / 2, y: c.height / 2),
                        W, H, angle: s.angle)
        } else {
            r = shrunk(CGRect(x: Double(centre.x) - s.w / 2, y: Double(centre.y) - s.h / 2, width: s.w, height: s.h),
                       W, H, angle: s.angle)
        }
        // whole pixels, inside the frame
        let x0 = ceil(r.minX - 1e-6), y0 = ceil(r.minY - 1e-6)
        let x1 = floor(r.maxX + 1e-6), y1 = floor(r.maxY + 1e-6)
        return CGRect(x: x0, y: y0, width: max(1, x1 - x0), height: max(1, y1 - y0))
    }

    /// The finished picture: turned (resampled once) and cropped. Without a turn only cropped.
    static func apply(_ img: AstroImage, _ s: FrameSpec, imageScale: Double = 1,
                      imageOffset: CGSize = .zero) -> AstroImage {
        let scale = min(1, max(0.01, imageScale))
        if s.isIdentity && scale == 1 && imageOffset == .zero { return img }
        let r = rect(s, width: img.width, height: img.height)
        if abs(s.angle) < 1e-6 && scale == 1 && imageOffset == .zero {
            let left = Int(r.minX), top = Int(r.minY)
            return Crop.apply(img, CropRect(left: max(0, left), top: max(0, top),
                                            right: max(0, img.width - Int(r.maxX)),
                                            bottom: max(0, img.height - Int(r.maxY))))
        }
        var out = render(img, angle: s.angle, rect: r, imageScale: scale, imageOffset: imageOffset)
        out.header = withoutWCS(img.header)
        return out
    }

    /// The image turned by `angle`, the part `rect` of it (black where there is no image). Bicubic
    /// (Catmull-Rom), held within the four nearest pixels so stars get no dark rings.
    static func render(_ img: AstroImage, angle: Double, rect: CGRect,
                       imageScale: Double = 1, scaleCenter: CGPoint? = nil, imageOffset: CGSize = .zero) -> AstroImage {
        let W = img.width, H = img.height, n = img.planeSize, ch = img.channels
        let ow = max(1, Int(rect.width.rounded())), oh = max(1, Int(rect.height.rounded()))
        var out = AstroImage(width: ow, height: oh, channels: ch)
        out.header = img.header
        let c = canvas(Double(W), Double(H), angle: angle)
        let a = angle * .pi / 180, co = cos(a), si = sin(a)
        let cxc = Double(c.width) / 2, cyc = Double(c.height) / 2
        let x0 = Double(rect.minX - imageOffset.width), y0 = Double(rect.minY - imageOffset.height)
        let anchorX = Double(scaleCenter?.x ?? rect.midX)
        let anchorY = Double(scaleCenter?.y ?? rect.midY)
        let inverseScale = 1 / min(1, max(0.01, imageScale))
        @inline(__always) func cr(_ t: Double) -> (Double, Double, Double, Double) {
            let t2 = t * t, t3 = t2 * t
            return (-0.5 * t3 + t2 - 0.5 * t, 1.5 * t3 - 2.5 * t2 + 1, -1.5 * t3 + 2 * t2 + 0.5 * t, 0.5 * t3 - 0.5 * t2)
        }
        img.pixels.withUnsafeBufferPointer { src in
            out.pixels.withUnsafeMutableBufferPointer { dst in
                Par.ranges(oh) { rows in
                    for j in rows {
                        for i in 0..<ow {
                            let dx = anchorX + (x0 + Double(i) + 0.5 - anchorX) * inverseScale - cxc
                            let dy = anchorY + (y0 + Double(j) + 0.5 - anchorY) * inverseScale - cyc
                            let sx = co * dx + si * dy + Double(W) / 2 - 0.5
                            let sy = -si * dx + co * dy + Double(H) / 2 - 0.5
                            let d = j * ow + i
                            if sx < -0.5 || sy < -0.5 || sx > Double(W) - 0.5 || sy > Double(H) - 0.5 {
                                for k in 0..<ch { dst[k * ow * oh + d] = 0 }
                                continue
                            }
                            let fx = floor(sx), fy = floor(sy)
                            let ix = Int(fx), iy = Int(fy)
                            let (wx0, wx1, wx2, wx3) = cr(sx - fx)
                            let (wy0, wy1, wy2, wy3) = cr(sy - fy)
                            let x0i = min(W - 1, max(0, ix - 1)), x1i = min(W - 1, max(0, ix))
                            let x2i = min(W - 1, max(0, ix + 1)), x3i = min(W - 1, max(0, ix + 2))
                            let r0 = min(H - 1, max(0, iy - 1)) * W, r1 = min(H - 1, max(0, iy)) * W
                            let r2 = min(H - 1, max(0, iy + 1)) * W, r3 = min(H - 1, max(0, iy + 2)) * W
                            for k in 0..<ch {
                                let b = k * n
                                @inline(__always) func row(_ r: Int) -> Double {
                                    wx0 * Double(src[b + r + x0i]) + wx1 * Double(src[b + r + x1i])
                                        + wx2 * Double(src[b + r + x2i]) + wx3 * Double(src[b + r + x3i])
                                }
                                let v = wy0 * row(r0) + wy1 * row(r1) + wy2 * row(r2) + wy3 * row(r3)
                                // no overshoot beyond the four nearest pixels
                                let a1 = src[b + r1 + x1i], a2 = src[b + r1 + x2i]
                                let a3 = src[b + r2 + x1i], a4 = src[b + r2 + x2i]
                                let lo = Double(min(min(a1, a2), min(a3, a4))), hi = Double(max(max(a1, a2), max(a3, a4)))
                                dst[k * ow * oh + d] = Float(min(hi, max(lo, v)))
                            }
                        }
                    }
                }
            }
        }
        return out
    }

    /// The header without its sky coordinates per pixel, which no longer hold after a turn.
    static func withoutWCS(_ header: [String]) -> [String] {
        let keys: Set<String> = ["CRPIX1", "CRPIX2", "CD1_1", "CD1_2", "CD2_1", "CD2_2", "PC1_1", "PC1_2", "PC2_1",
                                 "PC2_2", "CDELT1", "CDELT2", "CROTA1", "CROTA2", "CTYPE1", "CTYPE2", "CUNIT1",
                                 "CUNIT2", "LONPOLE", "LATPOLE", "A_ORDER", "B_ORDER", "AP_ORDER", "BP_ORDER"]
        return header.filter { card in
            let k = card.prefix(8).trimmingCharacters(in: .whitespaces)
            if keys.contains(k) { return false }
            // SIP distortion terms (A_1_2, BP_0_1…)
            for p in ["A_", "B_", "AP_", "BP_"] where k.hasPrefix(p) && k.dropFirst(p.count).first?.isNumber == true { return false }
            return true
        }
    }
}

// MARK: - Crop handles

/// A crop frame over an image, with handles: drag the inside to move it, an edge or a corner to resize
/// it. `rect` is in the image's pixels, `display` is where the image is drawn (same coordinate space as
/// this view's parent), `fits` says which frames are allowed (on the image).
struct CropHandlesView: View {
    @Binding var rect: CGRect
    let display: CGRect
    let canvas: CGSize
    /// Width / height to keep, or nil (free).
    let aspect: Double?
    let fits: (CGRect) -> Bool
    var freeInCanvas = false
    var onBegin: () -> Void = {}
    var onEnd: () -> Void = {}
    /// Receives screen-space movement while Shift is held at the start of a drag.
    var onImageDrag: ((CGSize, Bool) -> Void)? = nil

    @Namespace private var dragSpace
    @State private var start: (rect: CGRect, scale: CGFloat, movesImage: Bool)?
    /// The frame while a handle is dragged (written to `rect` when it is let go).
    @State private var live: CGRect?

    private enum Handle: CaseIterable { case move, n, s, e, w, ne, nw, se, sw }

    private var k: CGFloat { canvas.width > 0 ? display.width / canvas.width : 1 }

    private var shown: CGRect {
        let rect = live ?? self.rect
        return CGRect(x: display.minX + rect.minX * k, y: display.minY + rect.minY * k,
               width: rect.width * k, height: rect.height * k)
    }

    var body: some View {
        let r = shown
        ZStack(alignment: .topLeading) {
            Path { p in
                p.addRect(display)
                p.addRect(r)
            }
            .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
            .allowsHitTesting(false)
            // thirds, to help composing
            Path { p in
                for f in [1.0 / 3, 2.0 / 3] {
                    p.move(to: CGPoint(x: r.minX + r.width * f, y: r.minY))
                    p.addLine(to: CGPoint(x: r.minX + r.width * f, y: r.maxY))
                    p.move(to: CGPoint(x: r.minX, y: r.minY + r.height * f))
                    p.addLine(to: CGPoint(x: r.maxX, y: r.minY + r.height * f))
                }
            }
            .stroke(Color.white.opacity(0.25), lineWidth: 0.5)
            .allowsHitTesting(false)
            Rectangle()
                .fill(Color.white.opacity(0.001))
                .frame(width: max(1, r.width - 16), height: max(1, r.height - 16))
                .position(x: r.midX, y: r.midY)
                .gesture(drag(.move))
            Rectangle()
                .stroke(Color.yellow, lineWidth: 1.5)
                .frame(width: max(1, r.width), height: max(1, r.height))
                .position(x: r.midX, y: r.midY)
                .allowsHitTesting(false)
            ForEach(Array(Handle.allCases.dropFirst().enumerated()), id: \.offset) { _, h in
                handle(h, r)
            }
        }
        .coordinateSpace(name: dragSpace)
    }

    private func point(_ h: Handle, _ r: CGRect) -> CGPoint {
        switch h {
        case .n: return CGPoint(x: r.midX, y: r.minY)
        case .s: return CGPoint(x: r.midX, y: r.maxY)
        case .e: return CGPoint(x: r.maxX, y: r.midY)
        case .w: return CGPoint(x: r.minX, y: r.midY)
        case .ne: return CGPoint(x: r.maxX, y: r.minY)
        case .nw: return CGPoint(x: r.minX, y: r.minY)
        case .se: return CGPoint(x: r.maxX, y: r.maxY)
        case .sw: return CGPoint(x: r.minX, y: r.maxY)
        case .move: return CGPoint(x: r.midX, y: r.midY)
        }
    }

    private func handle(_ h: Handle, _ r: CGRect) -> some View {
        let corner = h == .ne || h == .nw || h == .se || h == .sw
        return ZStack {
            Color.white.opacity(0.001).frame(width: 22, height: 22)
            RoundedRectangle(cornerRadius: 2)
                .fill(Color.yellow)
                .frame(width: corner ? 10 : 8, height: corner ? 10 : 8)
                .overlay(RoundedRectangle(cornerRadius: 2).stroke(Color.black.opacity(0.6), lineWidth: 0.5))
        }
        .position(point(h, r))
        .gesture(drag(h))
    }

    private func drag(_ h: Handle) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named(dragSpace))
            .onChanged { v in
                if start == nil {
                    guard k > 0 else { return }
                    let movesImage = onImageDrag != nil && NSEvent.modifierFlags.contains(.shift)
                    start = (rect, k, movesImage)
                    if !movesImage { onBegin() }
                }
                guard let start else { return }
                if start.movesImage {
                    onImageDrag?(v.translation, false)
                    return
                }
                let dx = v.translation.width / start.scale, dy = v.translation.height / start.scale
                let target = resized(start.rect, h, dx, dy)
                live = freeInCanvas && h != .move ? clamped(target)
                    : limited(from: start.rect, to: target, move: h == .move)
            }
            .onEnded { v in
                if start?.movesImage == true {
                    start = nil
                    onImageDrag?(v.translation, true)
                    return
                }
                if let l = live { rect = l }
                live = nil
                start = nil
                onEnd()
            }
    }

    /// On the rectangular crop canvas, reaching an edge on one axis leaves the other axis free.
    private func clamped(_ rect: CGRect) -> CGRect {
        let x = max(0, rect.minX), y = max(0, rect.minY)
        return CGRect(x: x, y: y, width: min(canvas.width, rect.maxX) - x,
                      height: min(canvas.height, rect.maxY) - y)
    }

    private func resized(_ r: CGRect, _ h: Handle, _ dx: CGFloat, _ dy: CGFloat) -> CGRect {
        let minWidth = min(16, canvas.width), minHeight = min(16, canvas.height)
        var x0 = r.minX, y0 = r.minY, x1 = r.maxX, y1 = r.maxY
        switch h {
        case .move: return r.offsetBy(dx: dx, dy: dy)
        case .n: y0 = min(y1 - minHeight, y0 + dy)
        case .s: y1 = max(y0 + minHeight, y1 + dy)
        case .w: x0 = min(x1 - minWidth, x0 + dx)
        case .e: x1 = max(x0 + minWidth, x1 + dx)
        case .nw: x0 = min(x1 - minWidth, x0 + dx); y0 = min(y1 - minHeight, y0 + dy)
        case .ne: x1 = max(x0 + minWidth, x1 + dx); y0 = min(y1 - minHeight, y0 + dy)
        case .sw: x0 = min(x1 - minWidth, x0 + dx); y1 = max(y0 + minHeight, y1 + dy)
        case .se: x1 = max(x0 + minWidth, x1 + dx); y1 = max(y0 + minHeight, y1 + dy)
        }
        guard let a = aspect.map({ CGFloat($0) }), a > 0 else {
            return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        }
        var w = x1 - x0, hgt = y1 - y0
        switch h {
        case .e, .w:
            hgt = w / a
            return CGRect(x: x0, y: r.midY - hgt / 2, width: w, height: hgt)
        case .n, .s:
            w = hgt * a
            return CGRect(x: r.midX - w / 2, y: y0, width: w, height: hgt)
        default:
            // the side dragged further sets the size; the opposite corner stays
            if abs(w - r.width) >= abs(hgt - r.height) * a { hgt = w / a } else { w = hgt * a }
            let left = h == .nw || h == .sw, top = h == .nw || h == .ne
            let nx = left ? r.maxX - w : r.minX, ny = top ? r.maxY - hgt : r.minY
            return CGRect(x: nx, y: ny, width: w, height: hgt)
        }
    }

    /// As far towards `to` as is allowed (a move slides along the edge it meets).
    private func limited(from a: CGRect, to b: CGRect, move: Bool) -> CGRect {
        if fits(b) { return b }
        guard fits(a) else { return a }
        func search(_ f: (CGFloat) -> CGRect) -> CGRect {
            var lo: CGFloat = 0, hi: CGFloat = 1
            for _ in 0..<24 {
                let m = (lo + hi) / 2
                if fits(f(m)) { lo = m } else { hi = m }
            }
            return f(lo)
        }
        if move {
            let ddx = b.minX - a.minX, ddy = b.minY - a.minY
            let mx = search { a.offsetBy(dx: ddx * $0, dy: 0) }
            return search { mx.offsetBy(dx: 0, dy: ddy * $0) }
        }
        return search { t in
            CGRect(x: a.minX + (b.minX - a.minX) * t, y: a.minY + (b.minY - a.minY) * t,
                   width: a.width + (b.width - a.width) * t, height: a.height + (b.height - a.height) * t)
        }
    }
}

/// Exact quarter turns for a signed image and its signature.
enum SignedImageRotation {
    private static func quarterTurns(_ degrees: Int) -> Int {
        ((degrees / 90) % 4 + 4) % 4
    }

    /// Converts movement in the signed preview to movement inside the unrotated frame.
    static func frameOffset(_ movement: CGSize, degrees: Int) -> CGSize {
        switch quarterTurns(degrees) {
        case 1: return CGSize(width: movement.height, height: -movement.width)
        case 2: return CGSize(width: -movement.width, height: -movement.height)
        case 3: return CGSize(width: -movement.height, height: movement.width)
        default: return movement
        }
    }

    static func turn(_ image: AstroImage, degrees: Int) -> AstroImage {
        let turns = quarterTurns(degrees)
        guard turns != 0 else { return image }
        let w = image.width, h = image.height
        var result = AstroImage(width: turns == 2 ? w : h, height: turns == 2 ? h : w, channels: image.channels)
        result.header = Frame.withoutWCS(image.header)
        let width = result.width, plane = image.planeSize
        result.pixels = Par.fill(image.pixels.count) { i in
            let x = i % width, y = (i % plane) / width, channel = i / plane
            let source: Int
            switch turns {
            case 1: source = (h - 1 - x) * w + y
            case 2: source = (h - 1 - y) * w + w - 1 - x
            default: source = x * w + w - 1 - y
            }
            return image.pixels[channel * plane + source]
        }
        return result
    }
}
