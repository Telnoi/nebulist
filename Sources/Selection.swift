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

// MARK: - Selection masks (Curves, Vector Color Grading, Local Contrast & Texture)
//
// A selection limits where a tool works. It is kept as geometry in image proportions (0…1 from the top
// left), so it lands on the same place in the reduced preview and in the full-resolution image. Its
// weights (0…1 per pixel, feathered) multiply the tool's own mask: range limiting, colour range,
// automatic masking or Shadow Authority are then restricted to the selected area.

enum SelectionShape: String, Codable, CaseIterable, Identifiable {
    case rectangle = "Rectangle"
    case ellipse = "Ellipse"
    case lasso = "Custom"
    case magicFill = "Magic Fill"
    var id: String { rawValue }

    var icon: String {
        switch self {
        case .rectangle: return "rectangle.dashed"
        case .ellipse: return "circle.dashed"
        case .lasso: return "lasso"
        case .magicFill: return "wand.and.stars"
        }
    }
}

/// One drawn or filled area of a selection. Parts combine in order: an added part joins the selection,
/// a subtracted one is cut out of what is selected so far.
struct SelectionPart: Equatable, Codable {
    var shape: SelectionShape
    /// Image proportions: rectangle / ellipse: two opposite corners; Custom: the closed, smoothed outline;
    /// Magic Fill: the clicked spots (each adds its connected area).
    var points: [CGPoint] = []
    var subtract = false

    var isEmpty: Bool {
        switch shape {
        case .rectangle, .ellipse: return points.count < 2
        case .lasso: return points.count < 3
        case .magicFill: return points.isEmpty
        }
    }

    /// 0…1 per pixel, unfeathered.
    func mask(_ img: AstroImage, tolerance: Double) -> [Float] {
        let w = img.width, h = img.height
        switch shape {
        case .rectangle:
            let r = rect(w, h)
            return SelectionMask.raster(w, h) { x, y in r.contains(CGPoint(x: x, y: y)) }
        case .ellipse:
            let r = rect(w, h)
            let cx = r.midX, cy = r.midY, rx = max(0.5, r.width / 2), ry = max(0.5, r.height / 2)
            return SelectionMask.raster(w, h) { x, y in
                let dx = (x - cx) / rx, dy = (y - cy) / ry
                return dx * dx + dy * dy <= 1
            }
        case .lasso:
            return SelectionMask.polygon(points.map { CGPoint(x: $0.x * CGFloat(w), y: $0.y * CGFloat(h)) }, w, h)
        case .magicFill:
            return SelectionMask.magicFill(img, points: points, tolerance: tolerance)
        }
    }

    private func rect(_ w: Int, _ h: Int) -> CGRect {
        let a = points[0], b = points[1]
        return CGRect(x: min(a.x, b.x) * CGFloat(w), y: min(a.y, b.y) * CGFloat(h),
                      width: abs(a.x - b.x) * CGFloat(w), height: abs(a.y - b.y) * CGFloat(h))
    }
}

struct SelectionMask: Equatable, Codable {
    /// The areas, combined in order (empty = no selection: the whole image). Shift adds a part, Control
    /// (or Option) subtracts one; drawing without either starts a new selection.
    var parts: [SelectionPart] = []
    /// Magic Fill: how different a colour may be from the clicked one (0…1).
    var tolerance = 0.12
    /// Soft edge, % of the shorter image side.
    var feather = 1.0
    var invert = false

    init() {}

    /// Nothing selected: no part adds anything (a selection of subtractions only selects nothing).
    var isEmpty: Bool { !parts.contains { !$0.subtract && !$0.isEmpty } }

    /// The shape when the selection is one added area (drawn as that exact shape); nil otherwise.
    var shape: SelectionShape? {
        let used = parts.filter { !$0.isEmpty }
        guard used.count == 1, !used[0].subtract else { return nil }
        return used[0].shape
    }

    /// One plain rectangle, ellipse or custom outline: drawn from its geometry; anything else is drawn
    /// as the outline of its weights.
    var isSimpleShape: Bool { shape != nil && shape != .magicFill }

    var usesMagicFill: Bool { parts.contains { $0.shape == .magicFill } }

    var label: String {
        guard !isEmpty else { return "" }
        let what: String
        if let shape { what = shape.rawValue.lowercased() + " selection" }
        else { what = "combined selection (\(parts.filter { !$0.isEmpty }.count) parts)" }
        return (invert ? "outside the \(what)" : "in a \(what)") + String(format: ", feather %.1f %%", feather)
    }

    mutating func clear() { parts = [] }

    private enum CodingKeys: String, CodingKey { case parts, shape, points, tolerance, feather, invert }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SelectionMask()
        if let p = try? c.decodeIfPresent([SelectionPart].self, forKey: .parts) {
            parts = p
        } else if let shape = (try? c.decodeIfPresent(SelectionShape.self, forKey: .shape)) ?? nil {
            // saved before selections had parts: one shape
            let pts = (try? c.decodeIfPresent([CGPoint].self, forKey: .points)) ?? []
            parts = [SelectionPart(shape: shape, points: pts)]
        }
        tolerance = (try? c.decodeIfPresent(Double.self, forKey: .tolerance)) ?? d.tolerance
        feather = (try? c.decodeIfPresent(Double.self, forKey: .feather)) ?? d.feather
        invert = (try? c.decodeIfPresent(Bool.self, forKey: .invert)) ?? d.invert
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(parts, forKey: .parts)
        try c.encode(tolerance, forKey: .tolerance)
        try c.encode(feather, forKey: .feather)
        try c.encode(invert, forKey: .invert)
    }

    // MARK: Weights

    /// Weight per pixel (0…1) for an image of this size, or nil without a selection.
    func weights(_ img: AstroImage) -> [Float]? {
        guard !isEmpty else { return nil }
        let w = img.width, h = img.height
        guard w > 1, h > 1 else { return nil }
        var m = [Float](repeating: 0, count: w * h)
        for part in parts where !part.isEmpty {
            let pm = part.mask(img, tolerance: tolerance)
            guard pm.count == m.count else { continue }
            if part.subtract {
                Par.update(&m) { i, v in min(v, 1 - pm[i]) }
            } else {
                Par.update(&m) { i, v in max(v, pm[i]) }
            }
        }
        // feather: three box blurs ≈ a Gaussian with the feather as its width
        let r = Int((feather / 100 * Double(min(w, h)) / 1.7).rounded())
        if r >= 1 {
            let kv = 1 / Float(2 * r + 1)
            for _ in 0..<3 { m = Filters.boxBlur(m, width: w, height: h, radius: r, weight: kv) }
        }
        if invert { Par.update(&m) { _, v in 1 - v } }
        return m
    }

    /// 1 where `inside(pixel centre)` holds, else 0.
    static func raster(_ w: Int, _ h: Int, _ inside: (CGFloat, CGFloat) -> Bool) -> [Float] {
        Par.fill(w * h) { i in inside(CGFloat(i % w) + 0.5, CGFloat(i / w) + 0.5) ? 1 : 0 }
    }

    /// Scanline fill of a closed polygon (even–odd rule), in pixels.
    static func polygon(_ pts: [CGPoint], _ w: Int, _ h: Int) -> [Float] {
        var m = [Float](repeating: 0, count: w * h)
        let n = pts.count
        guard n >= 3 else { return m }
        let xs = pts.map { Double($0.x) }, ys = pts.map { Double($0.y) }
        m.withUnsafeMutableBufferPointer { mb in
            guard let o = mb.baseAddress else { return }
            Par.rows(h) { rows in
                var cross: [Double] = []
                for y in rows {
                    let sy = Double(y) + 0.5
                    cross.removeAll(keepingCapacity: true)
                    var j = n - 1
                    for i in 0..<n {
                        let yi = ys[i], yj = ys[j]
                        if (yi > sy) != (yj > sy) {
                            cross.append(xs[i] + (sy - yi) / (yj - yi) * (xs[j] - xs[i]))
                        }
                        j = i
                    }
                    guard cross.count >= 2 else { continue }
                    cross.sort()
                    var k = 0
                    while k + 1 < cross.count {
                        let x0 = max(0, Int((cross[k] - 0.5).rounded(.up)))
                        let x1 = min(w - 1, Int((cross[k + 1] - 0.5).rounded(.down)))
                        if x0 <= x1 { for x in x0...x1 { o[y * w + x] = 1 } }
                        k += 2
                    }
                }
            }
        }
        return m
    }

    /// Magic Fill: the connected area around the clicked spot whose colour is within the tolerance. It is
    /// found on a reduced copy (at most 1024 px wide), so preview and full resolution select the same area
    /// and noise does not break it up, then scaled up smoothly.
    static func magicFill(_ img: AstroImage, points: [CGPoint], tolerance: Double) -> [Float] {
        let w = img.width, h = img.height, n = img.planeSize
        let step = max(1, Int((Double(max(w, h)) / 1024).rounded(.up)))
        let gw = max(1, w / step), gh = max(1, h / step)
        let ch = min(3, img.channels)
        // block averages
        var grid = [Float](repeating: 0, count: gw * gh * ch)
        img.pixels.withUnsafeBufferPointer { sb in
            grid.withUnsafeMutableBufferPointer { gb in
                guard let s = sb.baseAddress, let g = gb.baseAddress else { return }
                Par.rows(gh) { rows in
                    for gy in rows {
                        for gx in 0..<gw {
                            for c in 0..<ch {
                                var acc: Float = 0
                                for yy in 0..<step {
                                    let row = (min(h - 1, gy * step + yy)) * w
                                    for xx in 0..<step { acc += s[c * n + row + min(w - 1, gx * step + xx)] }
                                }
                                g[(gy * gw + gx) * ch + c] = acc / Float(step * step)
                            }
                        }
                    }
                }
            }
        }
        let tol = Float(max(0.005, tolerance))
        let tol2 = tol * tol * Float(ch)
        var small = [Float](repeating: 0, count: gw * gh)
        var visited = [Bool](repeating: false, count: gw * gh)
        // every clicked spot adds the area connected to it with a colour close to that spot's
        for pt in points {
            let sx = min(gw - 1, max(0, Int(pt.x * CGFloat(gw))))
            let sy = min(gh - 1, max(0, Int(pt.y * CGFloat(gh))))
            if small[sy * gw + sx] > 0 { continue }   // already selected by an earlier spot
            // seed colour: 3×3 average
            var seed = [Float](repeating: 0, count: ch)
            var cnt: Float = 0
            for dy in -1...1 { for dx in -1...1 {
                let x = sx + dx, y = sy + dy
                guard x >= 0, y >= 0, x < gw, y < gh else { continue }
                for c in 0..<ch { seed[c] += grid[(y * gw + x) * ch + c] }
                cnt += 1
            } }
            for c in 0..<ch { seed[c] /= max(1, cnt) }
            for k in visited.indices { visited[k] = small[k] > 0 }
            var stack = [sy * gw + sx]
            visited[sy * gw + sx] = true
            while let p = stack.popLast() {
                var d2: Float = 0
                for c in 0..<ch { let d = grid[p * ch + c] - seed[c]; d2 += d * d }
                guard d2 <= tol2 else { continue }
                small[p] = 1
                let x = p % gw, y = p / gw
                if x > 0, !visited[p - 1] { visited[p - 1] = true; stack.append(p - 1) }
                if x < gw - 1, !visited[p + 1] { visited[p + 1] = true; stack.append(p + 1) }
                if y > 0, !visited[p - gw] { visited[p - gw] = true; stack.append(p - gw) }
                if y < gh - 1, !visited[p + gw] { visited[p + gw] = true; stack.append(p + gw) }
            }
        }
        if step == 1 && gw == w && gh == h { return small }
        // bilinear up to the full size
        let sm = small
        return Par.fill(n) { i in
            let fx = (Float(i % w) + 0.5) / Float(step) - 0.5, fy = (Float(i / w) + 0.5) / Float(step) - 0.5
            let x0 = min(gw - 1, max(0, Int(fx.rounded(.down)))), y0 = min(gh - 1, max(0, Int(fy.rounded(.down))))
            let x1 = min(gw - 1, x0 + 1), y1 = min(gh - 1, y0 + 1)
            let tx = min(1, max(0, fx - Float(x0))), ty = min(1, max(0, fy - Float(y0)))
            let a = sm[y0 * gw + x0] * (1 - tx) + sm[y0 * gw + x1] * tx
            let b = sm[y1 * gw + x0] * (1 - tx) + sm[y1 * gw + x1] * tx
            return a * (1 - ty) + b * ty
        }
    }

    // MARK: Custom outline

    /// Turns a drawn stroke into a smooth closed outline: the points are thinned, then a closed centripetal
    /// Catmull–Rom spline runs through them. Where the stroke was not finished, the gap from its end back
    /// to its start is bridged by a curve that follows both ends' direction, not by a straight cut.
    /// `aspect` = image width / height, so the curve is smooth on screen, not in stretched proportions.
    static func closedSpline(_ raw: [CGPoint], aspect: CGFloat) -> [CGPoint] {
        let a = max(0.01, aspect)
        var pts: [CGPoint] = []
        for p in raw.map({ CGPoint(x: $0.x * a, y: $0.y) }) {
            if let last = pts.last, hypot(p.x - last.x, p.y - last.y) < 0.006 { continue }
            pts.append(p)
        }
        // the end lying on top of the start would make a knot: drop it
        while pts.count > 3, let f = pts.first, let l = pts.last, hypot(f.x - l.x, f.y - l.y) < 0.004 { pts.removeLast() }
        guard pts.count >= 3 else { return raw }
        let n = pts.count
        var out: [CGPoint] = []
        out.reserveCapacity(n * 6)
        func knot(_ t: CGFloat, _ p: CGPoint, _ q: CGPoint) -> CGFloat {
            t + max(1e-4, hypot(q.x - p.x, q.y - p.y).squareRoot())
        }
        for i in 0..<n {
            let p0 = pts[(i - 1 + n) % n], p1 = pts[i], p2 = pts[(i + 1) % n], p3 = pts[(i + 2) % n]
            let t0: CGFloat = 0, t1 = knot(t0, p0, p1), t2 = knot(t1, p1, p2), t3 = knot(t2, p2, p3)
            // more samples on the long (closing) segment
            let seg = hypot(p2.x - p1.x, p2.y - p1.y)
            let samples = max(2, min(64, Int(seg / 0.004)))
            for s in 0..<samples {
                let t = t1 + (t2 - t1) * CGFloat(s) / CGFloat(samples)
                func lerp(_ a: CGPoint, _ b: CGPoint, _ ta: CGFloat, _ tb: CGFloat) -> CGPoint {
                    let k = (t - ta) / max(1e-6, tb - ta)
                    return CGPoint(x: a.x + (b.x - a.x) * k, y: a.y + (b.y - a.y) * k)
                }
                let a1 = lerp(p0, p1, t0, t1), a2 = lerp(p1, p2, t1, t2), a3 = lerp(p2, p3, t2, t3)
                let b1 = lerp(a1, a2, t0, t2), b2 = lerp(a2, a3, t1, t3)
                out.append(lerp(b1, b2, t1, t2))
            }
        }
        return out.map { CGPoint(x: min(1, max(0, $0.x / a)), y: min(1, max(0, $0.y))) }
    }

    /// Whether a spot (image proportions) lies inside the selection, judged on the preview weights.
    func contains(_ p: CGPoint, preview: SelectionPreview?) -> Bool {
        guard !isEmpty else { return false }
        if let preview, preview.width > 0, preview.height > 0 {
            let x = min(preview.width - 1, max(0, Int(p.x * CGFloat(preview.width))))
            let y = min(preview.height - 1, max(0, Int(p.y * CGFloat(preview.height))))
            return preview.weights[y * preview.width + x] >= 0.5
        }
        return false
    }
}

/// The selection's weights at preview size, for drawing it and for clicks inside / outside.
struct SelectionPreview {
    let width: Int
    let height: Int
    let weights: [Float]
    /// Black where nothing is selected (drawn with the chosen opacity, so the selected area stands out).
    let image: CGImage?
    /// Magic Fill: the edge of the selected area as closed outlines (image proportions).
    var outline: [[CGPoint]] = []

    static func make(_ sel: SelectionMask, for img: AstroImage) -> SelectionPreview? {
        guard let m = sel.weights(img) else { return nil }
        let w = img.width, h = img.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for i in 0..<(w * h) {
            rgba[i * 4 + 3] = UInt8(min(255, max(0, (1 - m[i]) * 255)))   // premultiplied black
        }
        var cg: CGImage?
        if let provider = CGDataProvider(data: Data(rgba) as CFData),
           let space = CGColorSpace(name: CGColorSpace.sRGB) {
            cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                         space: space,
                         bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                         provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
        var pv = SelectionPreview(width: w, height: h, weights: m, image: cg)
        if !sel.isSimpleShape { pv.outline = contours(m, w, h) }
        return pv
    }

    /// Outlines where the weights cross ½ (marching squares on a grid of at most 600 px, padded with
    /// "not selected" so every outline closes), joined into continuous loops for a striped line.
    static func contours(_ m: [Float], _ w: Int, _ h: Int) -> [[CGPoint]] {
        let step = max(1, Int((Double(max(w, h)) / 600).rounded(.up)))
        let gw = max(1, w / step), gh = max(1, h / step)
        let pw = gw + 2, ph = gh + 2
        var g = [Float](repeating: 0, count: pw * ph)
        for y in 0..<gh {
            let sy = min(h - 1, y * step + step / 2)
            for x in 0..<gw { g[(y + 1) * pw + x + 1] = m[sy * w + min(w - 1, x * step + step / 2)] }
        }
        // edges: horizontal (between (x,y) and (x+1,y)) = 2·idx, vertical (between (x,y) and (x,y+1)) = 2·idx+1
        var pos: [Int: CGPoint] = [:]
        var links: [Int: [Int]] = [:]
        func unit(_ gx: Double, _ gy: Double) -> CGPoint {
            CGPoint(x: min(1, max(0, (gx - 1 + 0.5) / Double(gw))), y: min(1, max(0, (gy - 1 + 0.5) / Double(gh))))
        }
        func edge(_ x: Int, _ y: Int, horizontal: Bool) -> Int {
            let key = (y * pw + x) * 2 + (horizontal ? 0 : 1)
            if pos[key] == nil {
                let a = g[y * pw + x], b = horizontal ? g[y * pw + x + 1] : g[(y + 1) * pw + x]
                let t = Double(abs(b - a) < 1e-6 ? 0.5 : (0.5 - a) / (b - a))
                pos[key] = horizontal ? unit(Double(x) + t, Double(y)) : unit(Double(x), Double(y) + t)
            }
            return key
        }
        func link(_ a: Int, _ b: Int) {
            links[a, default: []].append(b)
            links[b, default: []].append(a)
        }
        for y in 0..<(ph - 1) {
            for x in 0..<(pw - 1) {
                let tl = g[y * pw + x] >= 0.5, tr = g[y * pw + x + 1] >= 0.5
                let br = g[(y + 1) * pw + x + 1] >= 0.5, bl = g[(y + 1) * pw + x] >= 0.5
                let code = (tl ? 8 : 0) | (tr ? 4 : 0) | (br ? 2 : 0) | (bl ? 1 : 0)
                if code == 0 || code == 15 { continue }
                let top = edge(x, y, horizontal: true), bottom = edge(x, y + 1, horizontal: true)
                let left = edge(x, y, horizontal: false), right = edge(x + 1, y, horizontal: false)
                switch code {
                case 1, 14: link(left, bottom)
                case 2, 13: link(bottom, right)
                case 3, 12: link(left, right)
                case 4, 11: link(top, right)
                case 6, 9: link(top, bottom)
                case 7, 8: link(left, top)
                case 5: link(left, top); link(bottom, right)
                case 10: link(top, right); link(left, bottom)
                default: break
                }
            }
        }
        var used = Set<Int>()
        var loops: [[CGPoint]] = []
        for start in links.keys where !used.contains(start) {
            var loop: [CGPoint] = []
            var prev = -1, cur = start
            while !used.contains(cur) {
                used.insert(cur)
                if let p = pos[cur] { loop.append(p) }
                guard let next = links[cur]?.first(where: { $0 != prev && !used.contains($0) }) else { break }
                prev = cur
                cur = next
            }
            if loop.count >= 3 { loops.append(loop) }
        }
        return loops
    }
}

/// The selection tools in the toolbar: none (pointer) or one of the shapes.
enum SelectionTool: String, CaseIterable, Identifiable {
    case none = "Pointer"
    case rectangle = "Rectangle"
    case ellipse = "Ellipse"
    case lasso = "Custom"
    case magicFill = "Magic Fill"
    var id: String { rawValue }

    var icon: String {
        switch self {
        case .none: return "cursorarrow"
        case .rectangle: return SelectionShape.rectangle.icon
        case .ellipse: return SelectionShape.ellipse.icon
        case .lasso: return SelectionShape.lasso.icon
        case .magicFill: return SelectionShape.magicFill.icon
        }
    }

    var shape: SelectionShape? {
        switch self {
        case .none: return nil
        case .rectangle: return .rectangle
        case .ellipse: return .ellipse
        case .lasso: return .lasso
        case .magicFill: return .magicFill
        }
    }

    var help: String {
        switch self {
        case .none: return LS("No selection tool: clicks go to the tool itself (for example the colour picker).")
        case .rectangle: return LS("Drag to select a rectangle. Shift adds to the selection, Control (or Option) subtracts.")
        case .ellipse: return LS("Drag to select an ellipse. Shift adds to the selection, Control (or Option) subtracts.")
        case .lasso: return LS("Draw around an area. Let go anywhere: the outline closes itself with a smooth curve back to where you started. Shift adds to the selection, Control (or Option) subtracts.")
        case .magicFill: return LS("Click an area: everything connected to it with a similar colour is selected; hold the button and drag across more areas to take them too. Shift-click adds to the selection, Control-click (or Option) subtracts. Tolerance sets how similar.")
        }
    }
}
