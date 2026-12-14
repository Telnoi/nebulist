// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import SwiftUI
import AppKit
import CoreText
import ImageIO
import UniformTypeIdentifiers

// MARK: - Signature builder (step 13)
//
// Adds a signature (name, optional second line, ornament) to the finished image. Designs come from a
// prompt: on Macs with Apple Intelligence the on-device language model (Foundation Models) proposes them
// as JSON; elsewhere a built-in generator reads the prompt's style words. Every design can then be edited.

enum SignaturePosition: String, Codable, CaseIterable, Identifiable {
    case bottomRight = "Bottom right", bottomLeft = "Bottom left", bottomCenter = "Bottom centre"
    case topRight = "Top right", topLeft = "Top left"
    var id: String { rawValue }
}

enum SignatureOrnament: String, Codable, CaseIterable, Identifiable {
    case none = "None", star = "Star", sparkle = "Sparkle", comet = "Comet"
    case constellation = "Constellation", line = "Line"
    var id: String { rawValue }
}

/// How a loaded signature image is separated from its background.
enum SignatureImageBackground: String, Codable, CaseIterable, Identifiable {
    case auto = "Automatic"
    case alpha = "Use its transparency"
    case white = "Remove white paper"
    case black = "Remove black background"
    var id: String { rawValue }
}

enum SignatureSource: String, CaseIterable, Identifiable {
    case final = "Final image (with stars)"
    case starless = "Starless image"
    /// Signs both: the preview shows the version with stars, saving writes both files.
    case both = "Both"
    var id: String { rawValue }
}

struct SignatureSpec: Codable, Equatable, Identifiable {
    var id = UUID()
    var title = "Your Name"
    var subtitle = ""
    var font = "Snell Roundhand"
    var subtitleFont = "Avenir Next"
    var italic = false
    var uppercase = false
    /// Height of the main line, % of the image height.
    var size = 4.0
    /// Second line relative to the main line.
    var subtitleScale = 0.45
    var color = "#FFFFFF"
    var opacity = 0.85
    /// 0…1
    var glow = 0.3
    var glowColor = "#9FC8FF"
    var shadow = true
    /// Size of the glow and of the shadow, relative to the standard size (1).
    var glowSize = 1.0
    var shadowSize = 1.0
    /// Letter spacing, em.
    var tracking = 0.02
    var position: SignaturePosition = .bottomRight
    /// Distance from the edges, % of the image height.
    var margin = 3.0
    var ornament: SignatureOrnament = .sparkle
    /// Placed by dragging: centre of the signature as a share of the image width and height (from the
    /// top left), so it lands in the same place at any resolution. Nil = at `position`.
    var centerX: Double?
    var centerY: Double?
    /// A signature loaded from a file (PNG with transparency, or a scan / photo on paper) instead of text.
    var imagePath: String?
    /// Width of the signature image, % of the image width.
    var imageWidth = 22.0
    var imageBackground: SignatureImageBackground = .auto
    /// How different from the paper a pixel must be to count as ink (0…1), and how soft the edge is.
    var inkThreshold = 0.2
    var inkSoftness = 0.25
    /// Paint the ink in `color` (else keep the image's own colours).
    var recolour = true
    /// Degrees, counter-clockwise.
    var rotation = 0.0

    var usesImage: Bool { imagePath != nil }

    var isPlacedFreely: Bool { centerX != nil && centerY != nil }
    /// Same look, placement taken from `other`.
    func placed(like other: SignatureSpec) -> SignatureSpec {
        var s = self
        s.position = other.position; s.margin = other.margin
        s.centerX = other.centerX; s.centerY = other.centerY
        return s
    }

    private enum CodingKeys: String, CodingKey {
        case title, subtitle, font, subtitleFont, italic, uppercase, size, subtitleScale, color, opacity
        case glow, glowColor, shadow, tracking, position, margin, ornament, centerX, centerY
        case imagePath, imageWidth, imageBackground, inkThreshold, inkSoftness, recolour, rotation
        case glowSize, shadowSize
    }
    init() {}
    /// Lenient decoding (the language model may leave things out or use other spellings).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SignatureSpec()
        func v<T: Decodable>(_ k: CodingKeys, _ def: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? def }
        title = v(.title, d.title); subtitle = v(.subtitle, d.subtitle)
        font = v(.font, d.font); subtitleFont = v(.subtitleFont, d.subtitleFont)
        italic = v(.italic, d.italic); uppercase = v(.uppercase, d.uppercase)
        size = min(12, max(1, v(.size, d.size))); subtitleScale = min(1, max(0.25, v(.subtitleScale, d.subtitleScale)))
        color = v(.color, d.color); opacity = min(1, max(0.2, v(.opacity, d.opacity)))
        glow = min(1, max(0, v(.glow, d.glow))); glowColor = v(.glowColor, d.glowColor)
        shadow = v(.shadow, d.shadow); tracking = min(0.6, max(-0.05, v(.tracking, d.tracking)))
        margin = min(12, max(0.5, v(.margin, d.margin)))
        let pos = (try? c.decodeIfPresent(String.self, forKey: .position)) ?? ""
        position = SignaturePosition.allCases.first { $0.rawValue.lowercased().replacingOccurrences(of: "centre", with: "center")
            == pos.lowercased().replacingOccurrences(of: "centre", with: "center").replacingOccurrences(of: "_", with: " ") } ?? d.position
        let orn = (try? c.decodeIfPresent(String.self, forKey: .ornament)) ?? ""
        ornament = SignatureOrnament.allCases.first { $0.rawValue.lowercased() == orn.lowercased() } ?? d.ornament
        font = SignatureFonts.resolve(font)
        subtitleFont = SignatureFonts.resolve(subtitleFont)
        centerX = (try? c.decodeIfPresent(Double.self, forKey: .centerX)).flatMap { $0 }.map { min(1, max(0, $0)) }
        centerY = (try? c.decodeIfPresent(Double.self, forKey: .centerY)).flatMap { $0 }.map { min(1, max(0, $0)) }
        imagePath = (try? c.decodeIfPresent(String.self, forKey: .imagePath)).flatMap { $0 }
        imageWidth = min(80, max(2, v(.imageWidth, d.imageWidth)))
        imageBackground = v(.imageBackground, d.imageBackground)
        inkThreshold = min(0.95, max(0, v(.inkThreshold, d.inkThreshold)))
        inkSoftness = min(1, max(0.01, v(.inkSoftness, d.inkSoftness)))
        recolour = v(.recolour, d.recolour)
        rotation = min(180, max(-180, v(.rotation, d.rotation)))
        glowSize = min(3, max(0.2, v(.glowSize, d.glowSize)))
        shadowSize = min(3, max(0.2, v(.shadowSize, d.shadowSize)))
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(title, forKey: .title); try c.encode(subtitle, forKey: .subtitle)
        try c.encode(font, forKey: .font); try c.encode(subtitleFont, forKey: .subtitleFont)
        try c.encode(italic, forKey: .italic); try c.encode(uppercase, forKey: .uppercase)
        try c.encode(size, forKey: .size); try c.encode(subtitleScale, forKey: .subtitleScale)
        try c.encode(color, forKey: .color); try c.encode(opacity, forKey: .opacity)
        try c.encode(glow, forKey: .glow); try c.encode(glowColor, forKey: .glowColor)
        try c.encode(shadow, forKey: .shadow); try c.encode(tracking, forKey: .tracking)
        try c.encode(position.rawValue, forKey: .position); try c.encode(margin, forKey: .margin)
        try c.encode(ornament.rawValue, forKey: .ornament)
        try c.encodeIfPresent(centerX, forKey: .centerX); try c.encodeIfPresent(centerY, forKey: .centerY)
        try c.encodeIfPresent(imagePath, forKey: .imagePath)
        try c.encode(imageWidth, forKey: .imageWidth); try c.encode(imageBackground, forKey: .imageBackground)
        try c.encode(inkThreshold, forKey: .inkThreshold); try c.encode(inkSoftness, forKey: .inkSoftness)
        try c.encode(recolour, forKey: .recolour); try c.encode(rotation, forKey: .rotation)
        try c.encode(glowSize, forKey: .glowSize); try c.encode(shadowSize, forKey: .shadowSize)
    }
}

enum SignatureFonts {
    /// Fonts that come with macOS and suit signatures (only installed ones are offered).
    static let candidates = ["Snell Roundhand", "Zapfino", "Savoye LET", "Apple Chancery", "Bradley Hand",
                             "Noteworthy", "Didot", "Bodoni 72", "Baskerville", "Optima", "Futura",
                             "Avenir Next", "Helvetica Neue", "Gill Sans", "Copperplate", "Trattatello",
                             "Party LET", "Marker Felt", "Menlo", "American Typewriter"]
    static var installed: [String] {
        let fam = Set(NSFontManager.shared.availableFontFamilies)
        let list = candidates.filter { fam.contains($0) }
        return list.isEmpty ? ["Helvetica Neue"] : list
    }
    static func resolve(_ name: String) -> String {
        let fam = NSFontManager.shared.availableFontFamilies
        if let f = fam.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { return f }
        if let f = fam.first(where: { $0.lowercased().hasPrefix(name.lowercased()) || name.lowercased().hasPrefix($0.lowercased()) }) { return f }
        return installed.first ?? "Helvetica Neue"
    }
    static func font(_ family: String, size: CGFloat, italic: Bool) -> NSFont {
        let traits: NSFontTraitMask = italic ? .italicFontMask : []
        return NSFontManager.shared.font(withFamily: family, traits: traits, weight: 5, size: size)
            ?? NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size)
            ?? NSFont.systemFont(ofSize: size)
    }
}

extension NSColor {
    convenience init(hex: String, alpha: CGFloat = 1) {
        var h = hex.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "#", with: "")
        if h.count == 3 { h = h.map { "\($0)\($0)" }.joined() }
        let v = UInt32(h, radix: 16) ?? 0xFFFFFF
        self.init(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                  blue: CGFloat(v & 0xFF) / 255, alpha: alpha)
    }
    var hexString: String {
        let c = usingColorSpace(.sRGB) ?? self
        return String(format: "#%02X%02X%02X", Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
    }
}

// MARK: - Rendering

enum SignatureRenderer {
    /// The signature drawn into an RGBA layer (premultiplied, 8 bit) the size of the image.
    static func layer(_ s: SignatureSpec, width w: Int, height h: Int) -> [UInt8]? {
        rgbaLayer(width: w, height: h) { draw(s, in: $0, width: CGFloat(w), height: CGFloat(h)) }
    }

    static func rgbaLayer(width w: Int, height h: Int, draw: (CGContext) -> Void) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let ok: Bool = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            draw(ctx)
            return true
        }
        return ok ? buf : nil
    }

    /// Where the signature sits, in image pixels from the top left (text and ornament, without glow).
    static func blockRect(_ s: SignatureSpec, width W: CGFloat, height H: CGFloat) -> CGRect {
        draw(s, in: nil, width: W, height: H)
    }

    /// The signature's centre (image pixels from the top left) and its size before turning, for the
    /// preview's frame with handles.
    static func frame(_ s: SignatureSpec, width W: CGFloat, height H: CGFloat) -> (center: CGPoint, size: CGSize) {
        let r = blockRect(s, width: W, height: H)
        var flat = s
        flat.rotation = 0
        let f = blockRect(flat, width: W, height: H)
        return (CGPoint(x: r.midX, y: r.midY), f.size)
    }

    /// The signature alone on a transparent image of the given size (the preview lays it over the image).
    static func overlay(_ s: SignatureSpec, width w: Int, height h: Int) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        draw(s, in: ctx, width: CGFloat(w), height: CGFloat(h))
        return ctx.makeImage()
    }

    /// Draws the signature (or, with no context, only measures it); returns its rectangle in image pixels
    /// from the top left.
    @discardableResult
    static func draw(_ s: SignatureSpec, in ctx: CGContext?, width W: CGFloat, height H: CGFloat) -> CGRect {
        if let ctx {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        }
        defer { if ctx != nil { NSGraphicsContext.restoreGraphicsState() } }
        if s.usesImage, let sigImg = SignatureImages.processed(s) {
            return drawImage(s, sigImg, in: ctx, width: W, height: H)
        }

        let mainSize = max(6, H * CGFloat(s.size) / 100)
        let subSize = mainSize * CGFloat(s.subtitleScale)
        let color = NSColor(hex: s.color, alpha: CGFloat(s.opacity))
        let title = s.uppercase ? s.title.uppercased() : s.title
        let sub = s.uppercase ? s.subtitle.uppercased() : s.subtitle
        let mainFont = SignatureFonts.font(s.font, size: mainSize, italic: s.italic)
        let subFont = SignatureFonts.font(s.subtitleFont, size: subSize, italic: false)
        let mainAttr: [NSAttributedString.Key: Any] = [.font: mainFont, .foregroundColor: color, .kern: CGFloat(s.tracking) * mainSize]
        let subAttr: [NSAttributedString.Key: Any] = [.font: subFont, .foregroundColor: color.withAlphaComponent(CGFloat(s.opacity) * 0.9),
                                                      .kern: CGFloat(max(0.05, s.tracking)) * subSize * 1.6]
        let mainStr = NSAttributedString(string: title, attributes: mainAttr)
        let subStr = NSAttributedString(string: sub, attributes: subAttr)
        let mSize = mainStr.size()
        let sSize = sub.isEmpty ? .zero : subStr.size()
        let gap = sub.isEmpty ? 0 : subSize * 0.35
        // ornament space (left of the text, or a line between the lines)
        let ornW: CGFloat = {
            switch s.ornament {
            case .none, .line: return 0
            case .constellation: return mainSize * 1.6
            default: return mainSize * 0.9
            }
        }()
        let lineH: CGFloat = s.ornament == .line && !sub.isEmpty ? subSize * 0.5 : 0
        let blockW = max(mSize.width, sSize.width) + ornW
        let blockH = mSize.height + gap + lineH + sSize.height
        // turned: its bounding box is placed (at `position`, or where it was dragged, inside the image)
        let a = CGFloat(s.rotation) * .pi / 180
        let bw = abs(blockW * cos(a)) + abs(blockH * sin(a)), bh = abs(blockW * sin(a)) + abs(blockH * cos(a))
        let (bx, by) = place(s, blockW: bw, blockH: bh, width: W, height: H)
        let rect = CGRect(x: bx, y: H - by - bh, width: bw, height: bh)
        guard let ctx else { return rect }
        // draw in the block's own (turned) frame, bottom-left at 0,0
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.translateBy(x: bx + bw / 2, y: by + bh / 2)
        ctx.rotate(by: a)
        ctx.translateBy(x: -blockW / 2, y: -blockH / 2)
        let x: CGFloat = 0, y: CGFloat = 0
        let alignRight = s.position == .bottomRight || s.position == .topRight
        let textX = x + ornW
        let textW = blockW - ornW
        func xFor(_ w: CGFloat) -> CGFloat {
            if s.position == .bottomCenter { return textX + (textW - w) / 2 }
            return alignRight ? textX + textW - w : textX
        }

        // glow and shadow
        func drawText() {
            if !sub.isEmpty { subStr.draw(at: CGPoint(x: xFor(sSize.width), y: y)) }
            mainStr.draw(at: CGPoint(x: xFor(mSize.width), y: y + sSize.height + gap + lineH))
            drawOrnament(s, ctx: ctx, x: x, y: y + sSize.height + gap + lineH, mainSize: mainSize, color: color)
            if lineH > 0 {
                let ly = y + sSize.height + gap * 0.5 + lineH * 0.5
                let lw = max(mSize.width, sSize.width) * 0.8
                let lx = xFor(lw)
                ctx.setStrokeColor(color.withAlphaComponent(CGFloat(s.opacity) * 0.7).cgColor)
                ctx.setLineWidth(max(1, mainSize * 0.03))
                ctx.move(to: CGPoint(x: lx, y: ly)); ctx.addLine(to: CGPoint(x: lx + lw, y: ly)); ctx.strokePath()
            }
        }
        if s.shadow {
            ctx.saveGState()
            let k = CGFloat(s.shadowSize)
            ctx.setShadow(offset: CGSize(width: mainSize * 0.03 * k, height: -mainSize * 0.04 * k), blur: mainSize * 0.12 * k,
                          color: NSColor.black.withAlphaComponent(0.65).cgColor)
            drawText()
            ctx.restoreGState()
        }
        if s.glow > 0.01 {
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: mainSize * CGFloat((0.15 + 0.6 * s.glow) * s.glowSize),
                          color: NSColor(hex: s.glowColor, alpha: CGFloat(0.4 + 0.6 * s.glow)).cgColor)
            drawText()
            ctx.restoreGState()
        }
        drawText()
        return rect
    }

    /// Bottom-left corner (y up) of a block of the given size: at `position`, or where it was dragged.
    static func place(_ s: SignatureSpec, blockW: CGFloat, blockH: CGFloat, width W: CGFloat, height H: CGFloat) -> (CGFloat, CGFloat) {
        let m = H * CGFloat(s.margin) / 100
        var x: CGFloat, y: CGFloat
        switch s.position {
        case .bottomRight: x = W - m - blockW; y = m
        case .bottomLeft: x = m; y = m
        case .bottomCenter: x = (W - blockW) / 2; y = m
        case .topRight: x = W - m - blockW; y = H - m - blockH
        case .topLeft: x = m; y = H - m - blockH
        }
        if let cx = s.centerX, let cy = s.centerY {
            x = min(max(0, CGFloat(cx) * W - blockW / 2), max(0, W - blockW))
            y = min(max(0, H - CGFloat(cy) * H - blockH / 2), max(0, H - blockH))
        }
        return (x, y)
    }

    /// A signature loaded from a file: the prepared ink image, scaled, turned, with glow and shadow.
    static func drawImage(_ s: SignatureSpec, _ img: CGImage, in ctx: CGContext?, width W: CGFloat, height H: CGFloat) -> CGRect {
        let w = max(4, W * CGFloat(s.imageWidth) / 100)
        let h = w * CGFloat(img.height) / CGFloat(max(1, img.width))
        // the turned image's bounding box decides the placement
        let a = CGFloat(s.rotation) * .pi / 180
        let bw = abs(w * cos(a)) + abs(h * sin(a)), bh = abs(w * sin(a)) + abs(h * cos(a))
        let (x, y) = place(s, blockW: bw, blockH: bh, width: W, height: H)
        let rect = CGRect(x: x, y: H - y - bh, width: bw, height: bh)
        guard let ctx else { return rect }
        func paint() {
            ctx.saveGState()
            ctx.translateBy(x: x + bw / 2, y: y + bh / 2)
            ctx.rotate(by: a)
            ctx.draw(img, in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h))
            ctx.restoreGState()
        }
        ctx.saveGState()
        ctx.setAlpha(CGFloat(s.opacity))
        ctx.interpolationQuality = .high
        if s.shadow {
            ctx.saveGState()
            let k = CGFloat(s.shadowSize)
            ctx.setShadow(offset: CGSize(width: h * 0.02 * k, height: -h * 0.03 * k), blur: h * 0.08 * k,
                          color: NSColor.black.withAlphaComponent(0.65).cgColor)
            paint()
            ctx.restoreGState()
        }
        if s.glow > 0.01 {
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: h * CGFloat((0.08 + 0.35 * s.glow) * s.glowSize),
                          color: NSColor(hex: s.glowColor, alpha: CGFloat(0.4 + 0.6 * s.glow)).cgColor)
            paint()
            ctx.restoreGState()
        }
        paint()
        ctx.restoreGState()
        return rect
    }

    static func drawOrnament(_ s: SignatureSpec, ctx: CGContext, x: CGFloat, y: CGFloat, mainSize: CGFloat, color: NSColor) {
        let cy = y + mainSize * 0.45
        let cx = x + mainSize * 0.4
        switch s.ornament {
        case .none, .line: return
        case .star, .sparkle:
            // four- or five-pointed star as a path
            let points = s.ornament == .star ? 5 : 4
            let r1 = mainSize * (s.ornament == .star ? 0.32 : 0.36), r2 = r1 * (s.ornament == .star ? 0.42 : 0.18)
            let path = CGMutablePath()
            for k in 0..<(points * 2) {
                let a = CGFloat(k) * .pi / CGFloat(points) + .pi / 2
                let r = k % 2 == 0 ? r1 : r2
                let p = CGPoint(x: cx + r * cos(a), y: cy + r * sin(a))
                if k == 0 { path.move(to: p) } else { path.addLine(to: p) }
            }
            path.closeSubpath()
            ctx.setFillColor(color.cgColor); ctx.addPath(path); ctx.fillPath()
        case .comet:
            ctx.setFillColor(color.cgColor)
            let r = mainSize * 0.11
            ctx.fillEllipse(in: CGRect(x: cx + mainSize * 0.12 - r, y: cy + mainSize * 0.12 - r, width: 2 * r, height: 2 * r))
            for k in 0..<10 {   // tail
                let t = CGFloat(k) / 10
                let rr = r * (1 - t) * 0.9
                ctx.setFillColor(color.withAlphaComponent(color.alphaComponent * (1 - t)).cgColor)
                ctx.fillEllipse(in: CGRect(x: cx + mainSize * 0.12 - mainSize * 0.45 * t - rr,
                                           y: cy + mainSize * 0.12 - mainSize * 0.3 * t - rr, width: 2 * rr, height: 2 * rr))
            }
        case .constellation:
            let pts: [CGPoint] = [(0.0, 0.1), (0.35, 0.55), (0.7, 0.35), (1.05, 0.8), (1.35, 0.5)].map {
                CGPoint(x: x + mainSize * CGFloat($0.0), y: y + mainSize * CGFloat($0.1) * 0.9)
            }
            ctx.setStrokeColor(color.withAlphaComponent(color.alphaComponent * 0.55).cgColor)
            ctx.setLineWidth(max(1, mainSize * 0.02))
            ctx.move(to: pts[0]); for p in pts.dropFirst() { ctx.addLine(to: p) }; ctx.strokePath()
            ctx.setFillColor(color.cgColor)
            for (k, p) in pts.enumerated() {
                let r = mainSize * (k == 1 || k == 3 ? 0.07 : 0.045)
                ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
            }
        }
    }

    /// The image with the signature on it (0…1 floats, RGB).
    static func apply(_ s: SignatureSpec, to img: AstroImage) -> AstroImage {
        guard let layer = layer(s, width: img.width, height: img.height) else { return img }
        return composite(layer, over: img)
    }

    static func composite(_ layer: [UInt8], over img: AstroImage) -> AstroImage {
        let w = img.width, h = img.height, n = img.planeSize
        var out = img
        if out.channels < 3 {
            out = AstroImage(width: w, height: h, channels: 3, pixels: img.pixels + img.pixels + img.pixels, header: img.header)
        }
        out.pixels.withUnsafeMutableBufferPointer { pb in
            let p = pb.baseAddress!
            Par.rows(h) { rows in
                for y in rows {
                    // the bitmap's first row is the top of the image
                    for x in 0..<w {
                        let li = (y * w + x) * 4
                        let a = Float(layer[li + 3]) / 255
                        guard a > 0 else { continue }
                        let i = y * w + x
                        for c in 0..<3 {
                            let col = Float(layer[li + c]) / 255   // premultiplied (sRGB, display values)
                            p[c * n + i] = p[c * n + i] * (1 - a) + col
                        }
                    }
                }
            }
        }
        return out
    }
}

// MARK: - Signature from a file

/// Loads signature images and turns them into ink on a transparent background (cached).
enum SignatureImages {
    private static let lock = NSLock()
    private static var sources: [String: CGImage] = [:]
    private static var prepared: [String: CGImage] = [:]

    /// The file, at most 2400 px wide, as premultiplied RGBA.
    static func source(_ path: String) -> CGImage? {
        lock.lock(); if let c = sources[path] { lock.unlock(); return c }; lock.unlock()
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 2400,
                                     kCGImageSourceCreateThumbnailWithTransform: true]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        lock.lock(); sources[path] = img; lock.unlock()
        return img
    }

    private static func rgba(_ img: CGImage) -> (buf: [UInt8], w: Int, h: Int)? {
        let w = img.width, h = img.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let ok: Bool = buf.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? (buf, w, h) : nil
    }

    /// What `Automatic` decides for this file: its transparency if it has any, else light or dark paper
    /// judged from the border.
    private static var detectedCache: [String: SignatureImageBackground] = [:]

    static func detected(_ path: String) -> SignatureImageBackground {
        lock.lock(); if let d = detectedCache[path] { lock.unlock(); return d }; lock.unlock()
        let d = detect(path)
        lock.lock(); detectedCache[path] = d; lock.unlock()
        return d
    }

    private static func detect(_ path: String) -> SignatureImageBackground {
        guard let img = source(path), let px = rgba(img) else { return .alpha }
        let buf = px.buf, w = px.w, h = px.h
        var transparent = 0
        for i in stride(from: 3, to: buf.count, by: 4) where buf[i] < 230 { transparent += 1 }
        if transparent > w * h / 50 { return .alpha }
        var sum = 0.0, n = 0
        for y in 0..<h {
            for x in 0..<w where y < 4 || y >= h - 4 || x < 4 || x >= w - 4 {
                let i = (y * w + x) * 4
                sum += (0.2126 * Double(buf[i]) + 0.7152 * Double(buf[i + 1]) + 0.0722 * Double(buf[i + 2])) / 255
                n += 1
            }
        }
        return n > 0 && sum / Double(n) < 0.5 ? .black : .white
    }

    /// The ink on a transparent background, in its own or the chosen colour.
    static func processed(_ s: SignatureSpec) -> CGImage? {
        guard let path = s.imagePath else { return nil }
        let mode = s.imageBackground == .auto ? detected(path) : s.imageBackground
        let key = "\(path)|\(mode.rawValue)|\(s.inkThreshold)|\(s.inkSoftness)|\(s.recolour)|\(s.color)"
        lock.lock(); if let c = prepared[key] { lock.unlock(); return c }; lock.unlock()
        guard let img = source(path), let px = rgba(img) else { return nil }
        var buf = px.buf
        let w = px.w, h = px.h
        let tint = NSColor(hex: s.color).usingColorSpace(.sRGB) ?? .white
        let tr = Float(tint.redComponent), tg = Float(tint.greenComponent), tb = Float(tint.blueComponent)
        let t0 = Float(s.inkThreshold), soft = Float(max(0.01, s.inkSoftness))
        for p in stride(from: 0, to: w * h * 4, by: 4) {
            let a0 = Float(buf[p + 3]) / 255
            // un-premultiply
            let r = a0 > 0 ? Float(buf[p]) / 255 / a0 : 0
            let g = a0 > 0 ? Float(buf[p + 1]) / 255 / a0 : 0
            let b = a0 > 0 ? Float(buf[p + 2]) / 255 / a0 : 0
            let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
            var a: Float
            switch mode {
            case .white: a = a0 * min(1, max(0, (1 - lum - t0) / soft))
            case .black: a = a0 * min(1, max(0, (lum - t0) / soft))
            default: a = a0 * min(1, max(0, (a0 - t0 * 0.5) / max(0.01, 1 - t0 * 0.5)))
            }
            var (cr, cg, cb) = s.recolour ? (tr, tg, tb) : (r, g, b)
            if !s.recolour && mode == .white {
                // dark ink kept in its own hue but lifted, or it would vanish on the dark sky
                let k = min(4, 0.85 / max(lum, 0.21))
                (cr, cg, cb) = (min(1, r * k), min(1, g * k), min(1, b * k))
            }
            buf[p] = UInt8(min(255, max(0, cr * a * 255)))
            buf[p + 1] = UInt8(min(255, max(0, cg * a * 255)))
            buf[p + 2] = UInt8(min(255, max(0, cb * a * 255)))
            buf[p + 3] = UInt8(min(255, max(0, a * 255)))
        }
        let out: CGImage? = buf.withUnsafeMutableBytes { raw in
            CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
        if let out {
            lock.lock()
            if prepared.count > 24 { prepared.removeAll() }
            prepared[key] = out
            lock.unlock()
        }
        return out
    }
}

// MARK: - Design generation

enum SignatureAI {
    /// The local neural network (llama.cpp + Qwen2.5 1.5B) is installed and can be used.
    static var available: Bool { LocalAI.ready }
    static var engineName: String { available ? "local AI model (\(LocalAI.modelName), llama.cpp)" : LS("built-in generator") }

    static func instructions(fonts: [String]) -> String {
        """
        You are a graphic designer who designs signatures (watermarks) for astrophotographs of nebulae.
        Design 4 clearly different signatures that follow the user's style request.
        Rules:
        - "title" is exactly the photographer's name as given; "subtitle" is the given second line (you may shorten it, or use "").
        - Choose "font" and "subtitleFont" only from: \(fonts.joined(separator: ", ")).
          Script fonts (Snell Roundhand, Zapfino, Savoye LET, Apple Chancery, Bradley Hand) look handwritten; use a clean font such as Avenir Next, Optima or Didot for the second line with them.
          Didot, Bodoni 72, Baskerville, Copperplate, Trattatello look classic; Futura, Avenir Next, Helvetica Neue, Gill Sans look modern.
        - "size" is the main text height in % of the image height: 2.5 to 6 (script fonts 4 to 6, capitals 2.5 to 4).
        - "subtitleScale" 0.3 to 0.7 of the main text. "opacity" 0.6 to 1.
        - "color" and "glowColor" are hex colours such as "#FFFFFF", "#F2D38A" (gold), "#BFE3FF" (ice blue), "#FFB3A7" (soft red).
        - "glow" 0 to 1 (0.2 to 0.4 is subtle), "shadow" true keeps it readable over bright gas.
        - "tracking" is letter spacing 0 to 0.4 (wide spacing suits capitals, 0 suits script).
        - "ornament" is one of: None, Star, Sparkle, Comet, Constellation, Line.
        The signature always sits in the bottom right corner (the photographer can move it), so do not choose a position.
        Keep every design tasteful and readable on a dark nebula. Vary fonts, colours, sizes and ornaments between the 4 designs.
        """
    }

    /// JSON schema the model's answer must follow (llama.cpp turns it into a grammar).
    static func schema(fonts: [String]) -> [String: Any] {
        let design: [String: Any] = [
            "type": "object",
            "properties": [
                "title": ["type": "string"], "subtitle": ["type": "string"],
                "font": ["type": "string", "enum": fonts], "subtitleFont": ["type": "string", "enum": fonts],
                "italic": ["type": "boolean"], "uppercase": ["type": "boolean"],
                "size": ["type": "number"], "subtitleScale": ["type": "number"],
                "color": ["type": "string"], "opacity": ["type": "number"],
                "glow": ["type": "number"], "glowColor": ["type": "string"], "shadow": ["type": "boolean"],
                "tracking": ["type": "number"],
                "ornament": ["type": "string", "enum": SignatureOrnament.allCases.map(\.rawValue)],
            ],
            "required": ["title", "subtitle", "font", "subtitleFont", "italic", "uppercase", "size", "subtitleScale",
                         "color", "opacity", "glow", "glowColor", "shadow", "tracking", "ornament"],
        ]
        return ["type": "object",
                "properties": ["designs": ["type": "array", "items": design, "minItems": 4, "maxItems": 4]],
                "required": ["designs"]]
    }

    /// The model's raw answer (JSON) for the request; parse it with `parse` on the main thread.
    static func ask(prompt: String, name: String, subtitle: String, fonts: [String]) async throws -> String {
        let user = "Photographer's name: \(name)\nSecond line: \(subtitle)\nStyle request: \(prompt.isEmpty ? "elegant and subtle" : prompt)"
        return try await LocalAI.chat(system: instructions(fonts: fonts), user: user, schema: schema(fonts: fonts))
    }

    static func parse(_ text: String, name: String) -> [SignatureSpec]? {
        guard let a = text.firstIndex(of: "["), let b = text.lastIndex(of: "]"), a < b,
              let data = String(text[a...b]).data(using: .utf8),
              var specs = try? JSONDecoder().decode([SignatureSpec].self, from: data) else { return nil }
        for i in specs.indices {
            specs[i].id = UUID()
            if specs[i].title.trimmingCharacters(in: .whitespaces).isEmpty { specs[i].title = name }
        }
        return Array(specs.prefix(6))
    }

    /// Without a language model: style words in the prompt choose fonts, colours and ornaments; the
    /// four designs vary around them.
    static func builtIn(prompt: String, name: String, subtitle: String, fonts: [String]) -> [SignatureSpec] {
        let p = prompt.lowercased()
        func has(_ words: [String]) -> Bool { words.contains { p.contains($0) } }
        var fontPool: [String]
        if has(["script", "hand", "elegant", "signature", "calligraph", "cursive", "romantic"]) {
            fontPool = ["Snell Roundhand", "Zapfino", "Savoye LET", "Apple Chancery", "Bradley Hand"]
        } else if has(["modern", "minimal", "clean", "simple", "sleek", "thin"]) {
            fontPool = ["Avenir Next", "Futura", "Helvetica Neue", "Gill Sans", "Optima"]
        } else if has(["classic", "serif", "vintage", "old", "museum", "fine art"]) {
            fontPool = ["Didot", "Bodoni 72", "Baskerville", "Copperplate", "Trattatello"]
        } else if has(["tech", "sci", "code", "mono", "futur"]) {
            fontPool = ["Menlo", "Futura", "Avenir Next", "American Typewriter"]
        } else if has(["playful", "fun", "comic", "casual"]) {
            fontPool = ["Noteworthy", "Marker Felt", "Party LET", "Bradley Hand"]
        } else {
            fontPool = ["Snell Roundhand", "Avenir Next", "Didot", "Optima"]
        }
        fontPool = fontPool.map(SignatureFonts.resolve)
        let colours: [(String, String)] = {
            if has(["gold", "golden", "warm", "amber"]) { return [("#F2D38A", "#FFB347"), ("#E8C77A", "#FFD27F")] }
            if has(["silver", "grey", "gray", "subtle"]) { return [("#D9DEE6", "#9FB4D0"), ("#C9CED6", "#FFFFFF")] }
            if has(["blue", "cyan", "ice", "cold"]) { return [("#BFE3FF", "#5FB3FF"), ("#9FD4FF", "#3E8EFF")] }
            if has(["red", "crimson", "ha", "hydrogen"]) { return [("#FFB3A7", "#FF4D3D"), ("#FFC9BF", "#FF6A4D")] }
            return [("#FFFFFF", "#9FC8FF"), ("#F2E6C9", "#FFD9A0")]
        }()
        let ornaments: [SignatureOrnament] = {
            if has(["comet"]) { return [.comet, .comet, .sparkle, .none] }
            if has(["constellation"]) { return [.constellation, .constellation, .star, .line] }
            if has(["star", "sparkle", "twinkle"]) { return [.sparkle, .star, .sparkle, .line] }
            if has(["line", "minimal", "clean"]) { return [.line, .none, .line, .none] }
            return [.sparkle, .line, .none, .constellation]
        }()
        let glowy = has(["glow", "neon", "luminous", "shine", "bright"])
        let big = has(["large", "big", "bold", "prominent"]), small = has(["small", "tiny", "discreet", "subtle"])
        var out: [SignatureSpec] = []
        for k in 0..<4 {
            var s = SignatureSpec()
            s.title = name; s.subtitle = subtitle
            s.font = fontPool[k % fontPool.count]
            let script = ["Snell Roundhand", "Zapfino", "Savoye LET", "Apple Chancery", "Bradley Hand"].contains(s.font)
            s.subtitleFont = SignatureFonts.resolve(script ? ["Avenir Next", "Optima", "Didot", "Gill Sans"][k % 4] : s.font)
            s.uppercase = !script && k % 2 == 1
            s.italic = !script && k == 3
            s.size = (script ? 4.5 : 3.0) * (big ? 1.4 : small ? 0.7 : 1) * [1.0, 0.85, 1.15, 0.95][k]
            s.subtitleScale = script ? 0.4 : 0.55
            let c = colours[k % colours.count]
            s.color = c.0; s.glowColor = c.1
            s.opacity = [0.9, 0.8, 0.95, 0.75][k]
            s.glow = glowy ? [0.6, 0.8, 0.5, 0.7][k] : [0.25, 0.1, 0.35, 0.0][k]
            s.tracking = script ? 0.0 : [0.15, 0.3, 0.08, 0.2][k]
            s.position = .bottomRight
            s.margin = 3
            s.ornament = ornaments[k]
            out.append(s)
        }
        return out
    }
}

// MARK: - Model

/// Transforms the source bitmap directly into the fixed frame while the pointer moves.
struct SignatureDragGeometry {
    let source: CGImage
    let crop: CGRect
    let turnedSize: CGSize
    let angle: Double
    let scale: Double
    let offset: CGSize
}

struct SignatureDragSurface {
    let image: SignatureDragGeometry
    let mark: CGImage?
    let turn: Int
    var sky: SignatureSkyOverlay? = nil

    var outputSize: CGSize {
        turn == 90 || turn == 270 ? CGSize(width: image.crop.height, height: image.crop.width) : image.crop.size
    }

    /// The caller's drawing context has its origin at the top left.
    func draw(in ctx: CGContext, rect: CGRect, offset: CGSize) {
        let size = outputSize, crop = image.crop
        guard size.width > 0, size.height > 0 else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: rect)
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.fill(rect)
        ctx.translateBy(x: rect.minX, y: rect.minY)
        ctx.scaleBy(x: rect.width / size.width, y: rect.height / size.height)
        ctx.saveGState()
        switch turn {
        case 90: ctx.translateBy(x: crop.height, y: 0)
        case 180: ctx.translateBy(x: crop.width, y: crop.height)
        case 270: ctx.translateBy(x: 0, y: crop.width)
        default: break
        }
        ctx.rotate(by: CGFloat(turn) * .pi / 180)
        ctx.saveGState()
        ctx.interpolationQuality = .low
        ctx.translateBy(x: crop.width / 2 + offset.width, y: crop.height / 2 + offset.height)
        ctx.scaleBy(x: image.scale, y: image.scale)
        ctx.translateBy(x: image.turnedSize.width / 2 - crop.midX, y: image.turnedSize.height / 2 - crop.midY)
        ctx.rotate(by: CGFloat(image.angle) * .pi / 180)
        let w = CGFloat(image.source.width), h = CGFloat(image.source.height)
        drawBitmap(image.source, in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h), using: ctx)
        ctx.restoreGState()
        if let mark { drawBitmap(mark, in: CGRect(origin: .zero, size: crop.size), using: ctx) }
        ctx.restoreGState()
        sky?.draw(ctx, offset: offset)
    }

    private func drawBitmap(_ bitmap: CGImage, in rect: CGRect, using ctx: CGContext) {
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(bitmap, in: CGRect(origin: .zero, size: rect.size))
        ctx.restoreGState()
    }
}

/// Mouse-event state lives outside SwiftUI's view updates. Only the overlay is redrawn during a drag.
private final class SignatureImageDrag {
    var start: CGPoint?
    var surface: SignatureDragSurface?
    var initialOffset: CGSize = .zero
    var offset: CGSize = .zero

    func clear() {
        start = nil
        surface = nil
    }
}

@MainActor
final class SignatureModel: ObservableObject {
    static let shared = SignatureModel()
    @Published var source: SignatureSource = .final
    @Published var spec = SignatureModel.savedDefault ?? SignatureSpec()
    @Published var designs: [SignatureSpec] = []
    @Published var thumbnails: [UUID: CGImage] = [:]
    /// The image (preview size) and the signature on its own, laid over it; the overlay can be dragged.
    @Published private(set) var preview: CGImage?
    @Published private(set) var overlay: CGImage?
    @Published private(set) var overlayRevision = 0
    @Published private(set) var busy: String?
    @Published private(set) var status: String?
    @Published private(set) var saved = false
    /// The frame of the finished picture (turned by any angle, cropped), applied before the signature.
    @Published var frame = FrameSpec()
    @Published var skyStyle = SignatureSkyStyle()
    @Published private(set) var skyStatus: String?
    @Published private(set) var skyRevision = 0
    @Published private(set) var gaiaStatus: String?
    @Published private(set) var gaiaLoading = false
    @Published private(set) var gaiaRetry = 0
    private var gaiaFields: [SignatureGaiaField: [GaiaStar]] = [:]
    private var gaiaRequest = 0

    var gaiaPreviewField: SignatureGaiaField? {
        guard skyStyle.enabled, skyStyle.stars, let solution = skySolutions[previewSkyKey],
              let size = rawSize else { return nil }
        return SignatureGaiaField(solution: solution, size: size)
    }

    private func catalogueStars(_ field: SignatureGaiaField, pipe: Pipeline) async throws -> [GaiaStar] {
        if let stars = gaiaFields[field] { return stars }
        let log: @Sendable (String) -> Void = { message in
            Task { @MainActor in pipe.addLog(message) }
        }
        let stars = try await Jobs.run(LS("Looking up Gaia DR3 labels")) { try await field.stars(log: log) }
        try Task.checkCancellation()
        gaiaFields[field] = stars
        return stars
    }

    var canRetryGaia: Bool {
        guard let field = gaiaPreviewField else { return false }
        return !gaiaLoading && gaiaFields[field] == nil
    }

    func retryGaia() { gaiaRetry += 1 }

    func loadGaiaForPreview(pipe: Pipeline) async {
        gaiaRequest += 1
        let request = gaiaRequest
        gaiaLoading = false
        gaiaStatus = nil
        guard let field = gaiaPreviewField else { return }
        gaiaLoading = gaiaFields[field] == nil
        defer { if gaiaRequest == request { gaiaLoading = false } }
        do {
            let stars = try await catalogueStars(field, pipe: pipe)
            guard !Task.isCancelled, gaiaRequest == request, gaiaPreviewField == field else { return }
            gaiaStatus = stars.isEmpty ? LS("No Gaia DR3 sources returned for this field.")
                : LS("Gaia DR3 source designations ready.")
            await renderPreview()
        } catch {
            guard !Task.isCancelled, gaiaRequest == request else { return }
            gaiaStatus = LS("Gaia DR3 lookup failed: {0}", error.localizedDescription)
        }
    }

    @Published private(set) var previewWork = 0
    var solvingSky: Bool { skyStyle.enabled && skyStatus == LS("Plate solving…") }
    var processingPreview: Bool { previewWork > 0 || busy != nil || solvingSky || gaiaLoading }
    var processingDetail: String? { busy ?? (solvingSky ? skyStatus : (gaiaLoading ? LS("Looking up Gaia DR3 labels…") : nil)) }
    private var skySolutions: [String: PlateSolution] = [:]
    private var previewSkyKey = ""

    private func skyKey(_ which: SignatureSource, proc: Processor, comp: StarComposerModel) -> String {
        if which == .starless { return "starless|\(proc.revision)|\(comp.importedStarlessRevision)" }
        return "\(comp.savedURL?.path ?? "")|\(comp.savedWith?.revision ?? -1)|\(comp.savedWith?.imported ?? -1)"
    }

    private func finalMatchesStarless(proc: Processor, comp: StarComposerModel) -> Bool {
        comp.savedWith?.revision == proc.revision
            && comp.savedWith?.imported == comp.importedStarlessRevision
    }

    private func existingSky(_ which: SignatureSource, proc: Processor, comp: StarComposerModel) -> PlateSolution? {
        if let solved = skySolutions[skyKey(which, proc: proc, comp: comp)] { return solved }
        if which == .final { return comp.savedPlateSolution }
        guard finalMatchesStarless(proc: proc, comp: comp) else { return nil }
        return comp.savedPlateSolution ?? skySolutions[skyKey(.final, proc: proc, comp: comp)]
    }

    func resolveSky(for which: SignatureSource, image: AstroImage, proc: Processor, comp: StarComposerModel,
                    pipe: Pipeline, force: Bool = false) async throws -> PlateSolution {
        if !force, let existing = existingSky(which, proc: proc, comp: comp) { return existing }
        let key = skyKey(which, proc: proc, comp: comp)
        let sharesWorkflow = which == .starless || finalMatchesStarless(proc: proc, comp: comp)
        let matchingFinal = which == .starless && finalMatchesStarless(proc: proc, comp: comp) ? comp.savedURL : nil
        let linearStars = sharesWorkflow ? comp.linear : nil
        let stretchFiles = sharesWorkflow ? pipe.workItems(.stretch).compactMap { pipe.output(.stretch, $0) } : []
        let hint = pipe.skySolution?.solution
        let log: @Sendable (String) -> Void = { message in
            Task { @MainActor in pipe.addLog(message) }
        }
        let solution = try await Jobs.run(LS("Plate solving annotation image")) {
            guard !BlindCatalogue.tiles(in: BlindCatalogue.folder).isEmpty else {
                throw ImageFileError.unsupported(LS("Choose a local .1476 star catalogue in Settings → Star catalogue."))
            }
            var firstFailure: Error?
            func attempt(_ reference: AstroImage, label: String) async throws -> PlateSolution? {
                try Task.checkCancellation()
                guard reference.width == image.width, reference.height == image.height else { return nil }
                let header = SolveHints.from(header: reference.header)
                let search = SolveHints(ra: header.ra ?? hint?.centerRA, dec: header.dec ?? hint?.centerDec,
                                        scale: header.scale ?? hint?.scale)
                log(LS("Sky annotations: solving {0}…", label))
                do {
                    return try await PlateSolver.solve(image: reference, hints: search, log: log)
                } catch {
                    try Task.checkCancellation()
                    if firstFailure == nil { firstFailure = error }
                    log(LS("Sky annotations: {0}: {1}", label, error.localizedDescription))
                    return nil
                }
            }

            // Solve on real stars from the same pixel grid. Imported starless images are aligned
            // replacements for the workflow image and don't provide reliable star centroids.
            if which == .final, let result = try await attempt(image, label: LS("the final image with stars")) {
                return result
            }
            if let matchingFinal, let reference = await Self.readImage(matchingFinal),
               let result = try await attempt(reference, label: LS("the matching saved image with stars")) {
                return result
            }
            if let linearStars, let result = try await attempt(linearStars, label: LS("the extracted star layer")) {
                return result
            }
            for url in stretchFiles {
                try Task.checkCancellation()
                if let reference = try? FITS.read(url),
                   let result = try await attempt(reference, label: url.lastPathComponent) {
                    return result
                }
            }
            if let firstFailure { throw firstFailure }
            throw ImageFileError.unsupported(LS("No aligned image with stars is available. Prepare the stars in Star Composer first."))
        }
        try Task.checkCancellation()
        guard key == skyKey(which, proc: proc, comp: comp) else { throw CancellationError() }
        skySolutions[key] = solution
        if finalMatchesStarless(proc: proc, comp: comp) {
            skySolutions[skyKey(which == .final ? .starless : .final, proc: proc, comp: comp)] = solution
        }
        skyRevision += 1
        return solution
    }

    func prepareSky(proc: Processor, comp: StarComposerModel, pipe: Pipeline, force: Bool = false) async {
        guard skyStyle.enabled, let image = rawPreview else { return }
        let which = previewSource
        let key = skyKey(which, proc: proc, comp: comp)
        previewSkyKey = key
        skyStatus = nil
        if let solution = existingSky(which, proc: proc, comp: comp), !force {
            skySolutions[key] = solution
            skyStatus = LS("Plate solution ready.")
            await renderPreview()
            return
        }
        skyStatus = LS("Plate solving…")
        do {
            _ = try await resolveSky(for: which, image: image, proc: proc, comp: comp, pipe: pipe, force: force)
            guard !Task.isCancelled, previewSkyKey == key else { return }
            skyStatus = LS("Plate solution ready.")
            await renderPreview()
        } catch {
            guard !Task.isCancelled, previewSkyKey == key else { return }
            skyStatus = LS("Could not solve the image: {0}", error.localizedDescription)
        }
    }

    @Published var imageScale = 1.0
    @Published var imageOffset: CGSize = .zero
    @Published private(set) var frameCanvasRevision = 0
    @Published var showStarlessWhenSavingBoth = false
    @Published var signedTurn = 0
    @Published private(set) var signedPreview: CGImage?
    private(set) var dragSurface: SignatureDragSurface?
    private var dragGeometry: SignatureDragGeometry?
    private var rawBitmap: CGImage?
    private var signaturePreviewRevision = 0

    private nonisolated static func readImage(_ url: URL) async -> AstroImage? {
        await Task.detached {
            let ext = url.pathExtension.lowercased()
            return ext == "tif" || ext == "tiff" ? try? TIFF.read(url) : try? FITS.read(url)
        }.value
    }

    /// The frame is being adjusted on the image (the preview shows the whole turned image).
    @Published var editingFrame = false
    /// The whole turned image at preview size, for adjusting the frame.
    @Published private(set) var frameCanvas: CGImage?
    /// The image to sign as it is (preview size), and its full size.
    private var rawPreview: AstroImage?
    @Published private(set) var rawSize: CGSize?
    /// The signature and image choice the signed files were made with (to tell when they are outdated).
    private var signedWith: (spec: SignatureSpec, source: SignatureSource, base: String)?

    /// A signature has been designed, loaded from a file or saved (so step 14 can post signed versions).
    var hasDesign: Bool {
        saved || spec.usesImage || Self.savedDefault != nil || spec.title != SignatureSpec().title
    }

    /// Step 13: signed versions of the images to post that match the current signature, saved now (as in
    /// Next step) when missing or out of date. False when an image to sign is missing or saving failed.
    func ensureSigned(stars: Bool, starless: Bool, proc: Processor, comp: StarComposerModel, pipe: Pipeline) async -> Bool {
        let need: SignatureSource = stars && starless ? .both : (starless ? .starless : .final)
        if signedIsCurrent(proc: proc, comp: comp), source == need || source == .both { return true }
        if source != need && !(source == .both && sourceAvailable(.both, proc: proc, comp: comp)) { source = need }
        return await saveForNextStep(proc: proc, comp: comp, pipe: pipe)
    }

    /// The signed file(s) match the current signature, image choice and images.
    func signedIsCurrent(proc: Processor, comp: StarComposerModel) -> Bool {
        guard saved, let w = signedWith, w.spec == spec, w.source == source,
              w.base == baseIdentity(proc: proc, comp: comp) else { return false }
        let files: [URL?] = source == .both ? [signedFinal, signedStarless] : [source == .starless ? signedStarless : signedFinal]
        return files.allSatisfy { $0.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }
    }

    private func baseIdentity(proc: Processor, comp: StarComposerModel) -> String {
        "\(comp.savedURL?.path ?? "")|\(proc.revision)|\(comp.importedStarlessRevision)|\(frame)|\(imageScale)|\(imageOffset)|\(signedTurn)|\(skyStyle)|\(skyStyle.enabled ? skyRevision : 0)"
    }

    /// Next step: saves the signed image(s) as 16-bit TIFF next to the final image (never over another
    /// file) unless the saved ones are current, so step 14 gets them.
    func saveForNextStep(proc: Processor, comp: StarComposerModel, pipe: Pipeline) async -> Bool {
        if signedIsCurrent(proc: proc, comp: comp) { return true }
        guard sourceAvailable(source, proc: proc, comp: comp) else { return false }
        let dir = comp.savedURL?.deletingLastPathComponent() ?? pipe.outputFolder ?? proc.sourceURL?.deletingLastPathComponent()
            ?? FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
        let name = pipe.settings.outputName.trimmingCharacters(in: .whitespaces)
        let stem = "\(name.isEmpty ? "SHO" : name)_signed" + (source == .starless ? "_starless" : "")
        var url = dir.appendingPathComponent(stem + ".tif")
        var n = 2
        func taken(_ u: URL) -> Bool {
            let starless = u.deletingPathExtension().lastPathComponent + "_starless"
            return FileManager.default.fileExists(atPath: u.path)
                || (source == .both && FileManager.default.fileExists(atPath: u.deletingLastPathComponent()
                        .appendingPathComponent(starless).appendingPathExtension("tif").path))
        }
        while taken(url) { url = dir.appendingPathComponent("\(stem) \(n).tif"); n += 1 }
        await save(proc: proc, comp: comp, pipe: pipe, to: url)
        return signedIsCurrent(proc: proc, comp: comp)
    }
    @Published private(set) var baseSize: CGSize?
    private var basePreview: AstroImage?
    private var baseKey = ""

    /// The image to sign: the final image from Star composer (with stars) or the starless result of
    /// Processing.
    func loadBase(proc: Processor, comp: StarComposerModel, _ which: SignatureSource? = nil) async -> AstroImage? {
        let img: AstroImage?
        switch which ?? (source == .both ? .final : source) {
        case .starless:
            img = comp.starlessImage(proc.full)
        case .final, .both:
            guard let url = comp.savedURL else { return nil }
            img = await Self.readImage(url)
        }
        return img
    }

    /// The frame on the preview: the framed image to sign, and (while adjusting) the whole turned image.
    func applyFrame() async {
        guard let raw = rawPreview else { return }
        previewWork += 1
        defer { previewWork -= 1 }
        let source = rawBitmap
        let spec = frame, editing = editingFrame, scale = imageScale, offset = imageOffset
        let (framed, bitmap, canvas) = await Task.detached { () -> (AstroImage, CGImage?, CGImage?) in
            let image = Frame.apply(raw, spec, imageScale: scale, imageOffset: offset)
            let bitmap = Preview.render(image, display: .none)
            guard editing else { return (image, bitmap, nil) }
            let reduced = Preview.downsample(raw, maxSide: 1600)
            let c = Frame.canvas(Double(reduced.width), Double(reduced.height), angle: spec.angle)
            let bounds = Frame.rect(spec, width: raw.width, height: raw.height)
            let fullCanvas = Frame.canvas(Double(raw.width), Double(raw.height), angle: spec.angle)
            let anchor = CGPoint(x: bounds.midX * c.width / fullCanvas.width,
                                 y: bounds.midY * c.height / fullCanvas.height)
            let previewOffset = CGSize(width: offset.width * c.width / fullCanvas.width,
                                       height: offset.height * c.height / fullCanvas.height)
            let canvas = Frame.render(reduced, angle: spec.angle, rect: CGRect(origin: .zero, size: c),
                                      imageScale: scale, scaleCenter: anchor, imageOffset: previewOffset)
            return (image, bitmap, Preview.render(canvas, display: .none))
        }.value
        guard !Task.isCancelled, frame == spec, editingFrame == editing,
              imageScale == scale, imageOffset == offset else { return }
        let crop = Frame.rect(spec, width: raw.width, height: raw.height)
        let turned = Frame.canvas(Double(raw.width), Double(raw.height), angle: spec.angle)
        dragGeometry = source.map {
            SignatureDragGeometry(source: $0, crop: crop, turnedSize: turned,
                                  angle: spec.angle, scale: scale, offset: offset)
        }
        baseSize = CGSize(width: framed.width, height: framed.height)
        frameCanvas = canvas
        frameCanvasRevision += 1
        basePreview = framed
        preview = bitmap
        await renderPreview()
        await renderThumbnails()
    }

    func sourceAvailable(_ s: SignatureSource, proc: Processor, comp: StarComposerModel) -> Bool {
        switch s {
        case .starless: return comp.starlessImage(proc.full) != nil
        case .final: return comp.savedURL != nil
        case .both: return comp.starlessImage(proc.full) != nil && comp.savedURL != nil
        }
    }

    /// The signed files written last (for Social media): with stars, starless.
    @Published private(set) var signedFinal: URL?
    @Published private(set) var signedStarless: URL?

    var previewSource: SignatureSource {
        source == .both ? (showStarlessWhenSavingBoth ? .starless : .final) : source
    }

    func previewKey(proc: Processor, comp: StarComposerModel) -> String {
        "\(previewSource.rawValue)|\(comp.savedURL?.path ?? "")|\(proc.revision)|\(comp.importedStarlessRevision)"
    }

    func refreshBase(proc: Processor, comp: StarComposerModel) async {
        let key = previewKey(proc: proc, comp: comp)
        guard key != baseKey else { return }
        previewWork += 1
        defer { previewWork -= 1 }
        let loaded = await loadBase(proc: proc, comp: comp, previewSource)
        let bitmap = await renderPlain(loaded)
        guard !Task.isCancelled, key == previewKey(proc: proc, comp: comp) else { return }
        baseKey = key
        rawBitmap = bitmap
        guard let img = loaded else {
            basePreview = nil; baseSize = nil; preview = nil; overlay = nil; thumbnails = [:]
            rawPreview = nil; rawSize = nil; frameCanvas = nil
            signedPreview = nil
            dragGeometry = nil
            dragSurface = nil
            signaturePreviewRevision += 1
            return
        }
        rawSize = CGSize(width: img.width, height: img.height)
        rawPreview = img
        previewSkyKey = skyKey(previewSource, proc: proc, comp: comp)
        await applyFrame()
    }

    /// Renders the signature layer for the preview (the image itself is rendered once).
    func renderPreview() async {
        guard let base = basePreview else { overlay = nil; signedPreview = nil; return }
        previewWork += 1
        defer { previewWork -= 1 }
        signaturePreviewRevision += 1
        let revision = signaturePreviewRevision
        let s = spec, turn = signedTurn, geometry = dragGeometry
        let style = skyStyle, solution = style.enabled ? skySolutions[previewSkyKey] : nil
        let gaia = gaiaPreviewField.flatMap { gaiaFields[$0] } ?? []
        let result = await Task.detached { () -> (CGImage?, CGImage?, SignatureSkyOverlay?) in
            let mark = SignatureRenderer.overlay(s, width: base.width, height: base.height)
            var signed = SignedImageRotation.turn(SignatureRenderer.apply(s, to: base), degrees: turn)
            var sky: SignatureSkyOverlay?
            if let solution, let geometry {
                let frame = SignatureSkyFrame(source: CGSize(width: geometry.source.width, height: geometry.source.height),
                                              crop: geometry.crop, angle: geometry.angle, scale: geometry.scale, turn: turn)
                let overlay = SignatureSkyOverlay(solution: solution, frame: frame, style: style, signature: s, gaia: gaia)
                signed = overlay.apply(to: signed, offset: geometry.offset)
                sky = overlay
            }
            return (mark, Preview.render(signed, display: .none), sky)
        }.value
        guard !Task.isCancelled, revision == signaturePreviewRevision else { return }
        overlay = result.0
        dragSurface = geometry.map { SignatureDragSurface(image: $0, mark: result.0, turn: turn, sky: result.2) }
        signedPreview = result.1
        overlayRevision += 1
    }

    /// An earlier workflow step was processed again: the signed image is out of date.
    func reset() {
        saved = false
        signedWith = nil
        signedFinal = nil
        signedStarless = nil
        baseKey = ""
        skySolutions.removeAll()
        gaiaFields.removeAll()
        gaiaRequest += 1
        gaiaStatus = nil
        gaiaLoading = false
        previewSkyKey = ""
        skyStatus = nil
        basePreview = nil
        baseSize = nil
        preview = nil
        overlay = nil
        thumbnails = [:]
        rawPreview = nil
        rawSize = nil
        frameCanvas = nil
        signedPreview = nil
        rawBitmap = nil
        dragGeometry = nil
        dragSurface = nil
        signaturePreviewRevision += 1
    }

    // MARK: Default

    private static let defaultKey = "signatureDefault"
    static var savedDefault: SignatureSpec? {
        guard let d = UserDefaults.standard.data(forKey: defaultKey) else { return nil }
        return try? JSONDecoder().decode(SignatureSpec.self, from: d)
    }
    var hasDefault: Bool { Self.savedDefault != nil }

    /// The current signature (look and place) becomes the default: it is shown when the Signature builder
    /// opens, and new designs are placed where it is.
    func saveAsDefault() {
        guard let d = try? JSONEncoder().encode(spec) else { return }
        UserDefaults.standard.set(d, forKey: Self.defaultKey)
        status = LS("Saved as the default signature (look and position). It is used next time, and new designs are placed there.")
        objectWillChange.send()
    }

    func useDefault() {
        guard var d = Self.savedDefault else { return }
        d.id = UUID()
        spec = d
        status = LS("Default signature restored.")
    }

    /// New designs sit in the bottom right, or where the saved default sits.
    private func placeNew(_ list: [SignatureSpec]) -> [SignatureSpec] {
        var home = SignatureSpec()
        if let d = Self.savedDefault { home = d }
        return list.map { $0.placed(like: home) }
    }

    func renderThumbnails() async {
        guard let base = basePreview, !designs.isEmpty else { thumbnails = [:]; return }
        let small = await Task.detached { Preview.downsample(base, maxSide: 420) }.value
        var t: [UUID: CGImage] = [:]
        for d in designs {
            let img = await Task.detached { SignatureRenderer.apply(d, to: small) }.value
            if let cg = await renderPlain(img) { t[d.id] = cg }
        }
        thumbnails = t
    }

    func generate(prompt: String, name: String, subtitle: String) async {
        let fonts = SignatureFonts.installed
        guard SignatureAI.available else {
            designs = placeNew(SignatureAI.builtIn(prompt: prompt, name: name, subtitle: subtitle, fonts: fonts))
            status = LS("{0} designs by the built-in generator (install the local AI model for AI designs).", designs.count)
            if let first = designs.first { spec = first }
            await renderThumbnails()
            await renderPreview()
            return
        }
        busy = LS("Designing signatures with the local AI model…")
        defer { busy = nil }
        do {
            let text = try await Jobs.run(LS("Designing signatures (local AI)")) {
                try await SignatureAI.ask(prompt: prompt, name: name, subtitle: subtitle, fonts: fonts)
            }
            if let specs = SignatureAI.parse(text, name: name), !specs.isEmpty {
                designs = specs
                status = LS("{0} designs by the {1}. Pick one, then fine-tune it. Generate again for new ideas.", designs.count, SignatureAI.engineName)
            } else {
                designs = SignatureAI.builtIn(prompt: prompt, name: name, subtitle: subtitle, fonts: fonts)
                status = LS("The local AI model gave no usable answer; designs by the built-in generator.")
            }
        } catch is AbortError {
            status = LS("Stopped with Esc.")
            return
        } catch {
            designs = SignatureAI.builtIn(prompt: prompt, name: name, subtitle: subtitle, fonts: fonts)
            status = LS("The local AI model could not run ({0}); designs by the built-in generator.", error.localizedDescription)
        }
        designs = placeNew(designs)
        if let first = designs.first { spec = first }
        await renderThumbnails()
        await renderPreview()
    }

    func save(proc: Processor, comp: StarComposerModel, pipe: Pipeline, to url: URL) async {
        if source == .both {
            // with stars under the chosen name, the starless one next to it
            let ext = url.pathExtension
            let starlessURL = url.deletingPathExtension().deletingLastPathComponent()
                .appendingPathComponent(url.deletingPathExtension().lastPathComponent + "_starless")
                .appendingPathExtension(ext)
            await save(proc: proc, comp: comp, pipe: pipe, to: url, which: .final)
            guard saved, signedFinal == url else { return }
            await save(proc: proc, comp: comp, pipe: pipe, to: starlessURL, which: .starless)
            if signedStarless == starlessURL { status = LS("Saved {0} and {1}.", url.lastPathComponent, starlessURL.lastPathComponent) }
        } else {
            await save(proc: proc, comp: comp, pipe: pipe, to: url, which: source)
        }
    }

    private func save(proc: Processor, comp: StarComposerModel, pipe: Pipeline, to url: URL, which: SignatureSource) async {
        guard let base = await loadBase(proc: proc, comp: comp, which) else { status = LS("No image to sign."); return }
        busy = LS("Rendering full resolution…")
        defer { busy = nil }
        let s = spec, f = frame, turn = signedTurn, scale = imageScale, offset = imageOffset
        let savedSource = source, style = skyStyle
        do {
            let solution = style.enabled
                ? try await resolveSky(for: which, image: base, proc: proc, comp: comp, pipe: pipe) : nil
            let gaia: [GaiaStar]
            if let solution, style.stars {
                let field = SignatureGaiaField(solution: solution, size: CGSize(width: base.width, height: base.height))
                gaia = try await catalogueStars(field, pipe: pipe)
            } else {
                gaia = []
            }
            let savedIdentity = baseIdentity(proc: proc, comp: comp)
            try await Jobs.run(LS("Rendering the signed image")) {
                let framed = Frame.apply(base, f, imageScale: scale, imageOffset: offset)
                var img = SignedImageRotation.turn(SignatureRenderer.apply(s, to: framed), degrees: turn)
                if let solution {
                    let frame = SignatureSkyFrame(source: CGSize(width: base.width, height: base.height),
                                                  crop: Frame.rect(f, width: base.width, height: base.height),
                                                  angle: f.angle, scale: scale, turn: turn)
                    img = SignatureSkyOverlay(solution: solution, frame: frame, style: style, signature: s, gaia: gaia)
                        .apply(to: img, offset: offset)
                }
                switch url.pathExtension.lowercased() {
                case "tif", "tiff": try TIFF.write16(img, to: url)
                case "fits", "fit": try FITS.write(img, to: url, history: ["Nebulist signature builder"])
                default: try SignatureModel.write8(img, to: url, jpeg: ["jpg", "jpeg"].contains(url.pathExtension.lowercased()))
                }
            }
            saved = true
            if which == .starless { signedStarless = url } else { signedFinal = url }
            signedWith = (s, savedSource, savedIdentity)
            status = LS("Saved {0}.", url.lastPathComponent)
            pipe.addLog("Signature builder: saved \(url.path)")
        } catch is AbortError {
            status = LS("Saving stopped with Esc (the file may be incomplete).")
        } catch {
            status = LS("Saving failed: {0}", error.localizedDescription)
        }
    }

    nonisolated static func write8(_ img: AstroImage, to url: URL, jpeg: Bool) throws {
        guard let cg = Preview.render(img, display: .none) else { throw ImageFileError.io(LS("Could not render the image.")) }
        let type = (jpeg ? UTType.jpeg : UTType.png).identifier as CFString
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type, 1, nil) else { throw ImageFileError.io(LS("Could not write {0}.", url.lastPathComponent)) }
        CGImageDestinationAddImage(dest, cg, jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary : nil)
        guard CGImageDestinationFinalize(dest) else { throw ImageFileError.io(LS("Could not write {0}.", url.lastPathComponent)) }
    }
}

// MARK: - View

private struct GaiaPreviewKey: Equatable {
    let field: SignatureGaiaField?
    let retry: Int
}

struct SignatureView: View {
    @EnvironmentObject var pipe: Pipeline
    @EnvironmentObject var proc: Processor
    @EnvironmentObject var comp: StarComposerModel
    @ObservedObject private var sig = SignatureModel.shared
    @ObservedObject private var installer = LocalAIInstaller.shared
    @State private var askInstall = false
    /// Generate was pressed without the model: generate after the question is answered.
    @State private var generateAfterAsk = false
    @AppStorage("signatureName") private var name = ""
    @AppStorage("signaturePrompt") private var prompt = "elegant handwritten signature with a small sparkle, subtle warm white glow"
    @State private var subtitle = ""
    @State private var placingSignature = false
    @State private var imageDrag = SignatureImageDrag()

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                StarPreviewBar(selection: imageChoice, views: [.stars, .starless])
                Divider()
                if sig.editingFrame && sig.frameCanvas != nil {
                    FrameEditorView(sig: sig)
                        .processingOverlay(sig.processingPreview, detail: sig.processingDetail,
                                           cancellableJob: sig.busy != nil || sig.solvingSky || sig.gaiaLoading)
                } else if placingSignature {
                    SignaturePlacementView(sig: sig, placeholder: LS("Loading…"))
                        .processingOverlay(sig.processingPreview, detail: sig.processingDetail,
                                           cancellableJob: sig.busy != nil || sig.solvingSky || sig.gaiaLoading)
                } else {
                    ZoomPreview(image: sig.signedPreview, fullSize: nil,
                                placeholder: sig.sourceAvailable(sig.previewSource, proc: proc, comp: comp)
                                    ? LS("Loading…") : LS("Choose an available image to sign."),
                                input: ZoomInput(cursor: .openHand, handler: moveImageInPreview,
                                                 redrawOverlayOnDrag: true),
                                overlay: drawImageDrag, processing: sig.processingPreview,
                                processingDetail: sig.processingDetail, cancellableJob: sig.busy != nil || sig.solvingSky || sig.gaiaLoading)
                }
                Divider()
                HStack {
                    Button(sig.editingFrame || placingSignature ? LS("Done") : LS("Place signature")) {
                        if sig.editingFrame || placingSignature {
                            sig.editingFrame = false
                            placingSignature = false
                        } else {
                            placingSignature = true
                        }
                    }
                    .disabled(sig.preview == nil)
                    if placingSignature && sig.signedTurn != 0 {
                        Text(LS("Signature placement is shown before rotation.")).font(.caption)
                    }
                    Spacer()
                }
                .padding(8)
            }
            Divider()
            Form { controls }
                .formStyle(.grouped)
                .frame(width: 360)
        }
        .task(id: sig.previewKey(proc: proc, comp: comp)) {
            imageDrag.clear()
            if subtitle.isEmpty { subtitle = defaultSubtitle }
            if sig.spec.title == SignatureSpec().title, !name.isEmpty { sig.spec.title = name }
            await sig.refreshBase(proc: proc, comp: comp)
            if sig.skyStyle.enabled { await sig.prepareSky(proc: proc, comp: comp, pipe: pipe) }
        }
        .onAppear {
            if !sig.spec.usesImage && !LocalAI.ready && !installer.installing && !Self.askedThisSession {
                Self.askedThisSession = true
                askInstall = true
            }
        }
        .alert(LS("Download the local AI model now?"), isPresented: $askInstall) {
            Button(LS("Download now")) {
                generateAfterAsk = false
                Task { await installer.install() }
            }
            Button(LS("Not now"), role: .cancel) {
                if generateAfterAsk { generateAfterAsk = false; generateNow() }
            }
        } message: {
            Text(LS("The Signature builder designs signatures with a small neural network that runs on this computer ({0} with llama.cpp). It is downloaded once, about 1.2 GB, and then works offline. Without it a simple built-in generator is used.\n\nYou can also install or remove it later in Settings.", LocalAI.modelName))
        }
        .task(id: sig.spec) {
            try? await Task.sleep(nanoseconds: 120_000_000)
            if !Task.isCancelled { await sig.renderPreview() }
        }
        .task(id: GaiaPreviewKey(field: sig.gaiaPreviewField, retry: sig.gaiaRetry)) {
            await sig.loadGaiaForPreview(pipe: pipe)
        }
        .task(id: sig.skyStyle) {
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            await sig.renderPreview()
        }
        .task(id: sig.signedTurn) {
            if !Task.isCancelled { await sig.renderPreview() }
        }
        .task(id: "\(sig.frame)|\(sig.editingFrame)|\(sig.imageScale)|\(sig.imageOffset)") {
            try? await Task.sleep(nanoseconds: 120_000_000)
            if !Task.isCancelled { await sig.applyFrame() }
        }
    }

    /// The frame of the finished picture: turned by any angle, then cropped.
    @ViewBuilder private var frameSection: some View {
        Section {
            Toggle(LS("Adjust the frame on the image"), isOn: $sig.editingFrame)
            HStack {
                Button { turnImage(-90) } label: { Label(LS("Rotate image left"), systemImage: "rotate.left").labelStyle(.iconOnly) }
                Button { turnImage(90) } label: { Label(LS("Rotate image right"), systemImage: "rotate.right").labelStyle(.iconOnly) }
                Spacer()
                Text(LS("Rotate image"))
            }
            SliderRow(label: LS("Angle (°)"), value: $sig.frame.angle, range: -180...180, format: "%.1f")
            Stepper(LS("Fine: {0}°", String(format: "%.1f", sig.frame.angle)), value: $sig.frame.angle, in: -180...180, step: 0.1)
            IPicker("Shape", selection: Binding(get: { sig.frame.aspect }, set: { a in
                sig.frame.aspect = a
                // the largest frame of the new shape
                sig.frame.cx = 0; sig.frame.cy = 0; sig.frame.w = 0; sig.frame.h = 0
            })) {
                ForEach(CropAspect.allCases) { Text($0.title).tag($0) }
            }
            SliderRow(label: LS("Image scale"), value: $sig.imageScale, range: 0.1...1, format: "%.2f",
                      info: LS("Scales the image uniformly around the center of the frame. 1.00 is native size. Uncovered canvas is black."))
            HStack {
                Button { turnSignedImage(-90) } label: { Label(LS("Rotate signed image left"), systemImage: "rotate.left").labelStyle(.iconOnly) }
                Button { turnSignedImage(90) } label: { Label(LS("Rotate signed image right"), systemImage: "rotate.right").labelStyle(.iconOnly) }
                Spacer()
                Text(LS("Rotate with signature"))
            }
            HStack {
                if let r = sig.baseSize {
                    Text(LS("{0} × {1} px", Int(r.width), Int(r.height))).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(LS("Reset frame")) {
                    sig.frame = FrameSpec()
                    sig.imageScale = 1
                    sig.imageOffset = .zero
                    sig.signedTurn = 0
                }
                .disabled(sig.frame == FrameSpec() && sig.imageScale == 1 && sig.imageOffset == .zero && sig.signedTurn == 0)
            }
        } header: {
            Text(LS("Frame"))
        } footer: {
            Text(LS("Turn and crop the finished picture before it is signed. Turn on “Adjust the frame on the image” to drag the frame: its inside moves it, an edge or a corner resizes it. Turning resamples the image once, at full resolution (bicubic, without dark rings around stars). The frame applies to the signed images saved here and to what Social Media posts."))
        }
    }

    private var skySection: some View {
        Section(LS("Sky annotations")) {
            Toggle(LS("Show sky annotations"), isOn: Binding(get: { sig.skyStyle.enabled }, set: { enabled in
                sig.skyStyle.enabled = enabled
                if enabled { Task { await sig.prepareSky(proc: proc, comp: comp, pipe: pipe) } }
            }))
            if sig.skyStyle.enabled {
                IPicker("Style", selection: Binding(get: { sig.skyStyle.preset }, set: { sig.skyStyle.select($0) })) {
                    ForEach(SignatureSkyStyle.Preset.allCases) { Text(LS($0.rawValue)).tag($0) }
                }
                if sig.skyStyle.preset == .custom {
                    Toggle(LS("Deep-sky objects"), isOn: $sig.skyStyle.objects)
                    Toggle(LS("Star labels (names and Gaia DR3)"), isOn: $sig.skyStyle.stars)
                        .help(LS("Shows proper names where available, then labels bright stars by Gaia DR3 source ID. Source IDs may require an online catalogue lookup."))
                    Toggle(LS("Constellation lines"), isOn: $sig.skyStyle.constellations)
                    Toggle(LS("Coordinate grid"), isOn: $sig.skyStyle.grid)
                    Stepper(LS("Maximum labels: {0}", sig.skyStyle.density), value: $sig.skyStyle.density, in: 1...40)
                    SliderRow(label: LS("Label size"), value: $sig.skyStyle.size, range: 0.6...1.8, format: "%.2f")
                    SliderRow(label: LS("Opacity"), value: $sig.skyStyle.opacity, range: 0.15...1, format: "%.2f")
                    ColorPicker(LS("Annotation color"), selection: Binding(
                        get: { Color(nsColor: NSColor(hex: sig.skyStyle.color)) },
                        set: { sig.skyStyle.color = NSColor($0).hexString }
                    ), supportsOpacity: false)
                }
                Button(LS("Solve image")) { Task { await sig.prepareSky(proc: proc, comp: comp, pipe: pipe, force: true) } }
                    .disabled(sig.skyStatus == LS("Plate solving…"))
                if let status = sig.skyStatus { Text(status).font(.caption).foregroundStyle(.secondary) }
                if sig.skyStyle.stars, let status = sig.gaiaStatus {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                    if sig.canRetryGaia {
                        Button(LS("Retry Gaia DR3 lookup")) { sig.retryGaia() }
                    }
                }
            }
        }
    }

    private func moveImageInPreview(_ event: ZoomMouse) -> Bool {
        switch event.phase {
        case .down:
            guard NSEvent.modifierFlags.contains(.shift), let surface = sig.dragSurface else { return false }
            imageDrag.surface = surface
            imageDrag.start = event.point
            imageDrag.initialOffset = sig.imageOffset
            imageDrag.offset = sig.imageOffset
            return true
        case .drag, .up:
            guard let start = imageDrag.start, let surface = imageDrag.surface else { return false }
            if event.moved {
                let size = surface.outputSize
                let delta = CGSize(width: (event.point.x - start.x) * size.width,
                                   height: (event.point.y - start.y) * size.height)
                let offset = SignedImageRotation.frameOffset(delta, degrees: surface.turn)
                imageDrag.offset = CGSize(width: imageDrag.initialOffset.width + offset.width,
                                          height: imageDrag.initialOffset.height + offset.height)
            }
            if event.phase == .up {
                imageDrag.start = nil
                sig.imageOffset = imageDrag.offset
            }
            return true
        case .click, .secondary:
            return false
        }
    }

    private func drawImageDrag(_ rect: CGRect) {
        guard let surface = imageDrag.surface, let ctx = NSGraphicsContext.current?.cgContext else { return }
        if imageDrag.start == nil && sig.dragSurface?.image.offset == imageDrag.offset {
            imageDrag.clear()
            return
        }
        surface.draw(in: ctx, rect: rect, offset: imageDrag.offset)
    }

    private func turnImage(_ degrees: Double) {
        sig.frame.angle = (sig.frame.angle + degrees + 540).truncatingRemainder(dividingBy: 360) - 180
        sig.frame.cx = 0; sig.frame.cy = 0; sig.frame.w = 0; sig.frame.h = 0
    }

    private var imageChoice: Binding<StarView> {
        Binding(get: { sig.previewSource == .starless ? .starless : .stars }, set: { choice in
            if sig.source == .both {
                sig.showStarlessWhenSavingBoth = choice == .starless
            } else {
                sig.source = choice == .starless ? .starless : .final
            }
        })
    }

    private func turnSignedImage(_ degrees: Int) {
        sig.editingFrame = false
        placingSignature = false
        sig.signedTurn = (sig.signedTurn + degrees + 360) % 360
    }

    private var defaultSubtitle: String {
        let target = AstroBinSearch.defaultTerms(header: proc.full?.header ?? [],
                                                 fileName: pipe.combinedURL?.deletingPathExtension().lastPathComponent,
                                                 hoOnly: pipe.hoOnly).target
        let year = Calendar.current.component(.year, from: Date())
        return [target, pipe.palette, String(year)].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @ViewBuilder private var controls: some View {
        Section {
            Button {
                Task {
                    // the signed version(s) go to step 14: saved now unless already saved as they are
                    if sig.sourceAvailable(sig.source, proc: proc, comp: comp) {
                        guard await sig.saveForNextStep(proc: proc, comp: comp, pipe: pipe) else { return }
                    }
                    SocialModel.shared.images = sig.source == .both ? .both : (sig.source == .starless ? .starless : .stars)
                    SocialModel.shared.withSignature = true
                    SocialModel.shared.signatureChosen = true
                    pipe.selectedStage = .social
                    pipe.selectedItem = "Final"
                }
            } label: {
                Label(LS("Next step: Social Media"), systemImage: "arrow.right").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(sig.sourceAvailable(sig.source, proc: proc, comp: comp) ? Color.accentColor : Color.gray)
            .disabled(sig.busy != nil)
            .info(LS("Saves the signed image(s) as 16-bit TIFF next to the final image (unless you already saved them as they are now; nothing is overwritten) and opens Social Media (step 14) with them. With “Both”, both signed versions go on. The Save buttons below stay for other formats."))
        }
        frameSection
        skySection
        Section(LS("Image")) {
            Toggle(LS("Save both versions"), isOn: Binding(get: { sig.source == .both }, set: { both in
                let preview = sig.previewSource
                if both { sig.showStarlessWhenSavingBoth = preview == .starless }
                sig.source = both ? .both : preview
            }))
            .disabled(!sig.sourceAvailable(.both, proc: proc, comp: comp))
            if !sig.sourceAvailable(sig.source, proc: proc, comp: comp) {
                Text(sig.source == .starless ? LS("No processed image yet (step 11).")
                     : sig.source == .final || proc.full != nil ? LS("No final image yet: save it in Star composer (step 12).")
                     : LS("Both need the final image (step 12) and the starless image (step 11)."))
                    .font(.caption).foregroundStyle(.orange)
            }
            // label and buttons on one line, the file name on its own line below (never squeezed)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(LS("Signature file"))
                        .lineLimit(1)
                        .fixedSize()
                    InfoButton(text: LS("Use your own signature instead of a designed one: a PNG with a transparent background works best, but a scan or photo of a signature on white paper (or on black) works too; the paper is removed. The AI design options are hidden while a file is used; remove the file to get them back."))
                    Spacer(minLength: 8)
                    // the last signature files used (at most 5, by file name), then loading another
                    Menu {
                        let recent = RecentSignatures.list(including: sig.spec.imagePath)
                        if !recent.isEmpty {
                            Section(LS("Recently used")) {
                                ForEach(recent, id: \.self) { (p: String) in
                                    Button {
                                        useSignatureFile(p)
                                    } label: {
                                        if sig.spec.imagePath == p {
                                            Label(URL(fileURLWithPath: p).lastPathComponent, systemImage: "checkmark")
                                        } else {
                                            Text(URL(fileURLWithPath: p).lastPathComponent)
                                        }
                                    }
                                    .help(p)
                                }
                            }
                            Divider()
                        }
                        Button(LS("Load from file…")) { loadSignatureFile() }
                        if sig.spec.imagePath != nil {
                            Button(LS("Remove")) { sig.spec.imagePath = nil }
                        }
                    } label: {
                        Text(sig.spec.imagePath == nil ? LS("Choose…") : LS("Change…"))
                    }
                    .fixedSize()
                    .help(LS("Your last signature files (up to 5) for a quick choice, or load another one"))
                }
                if let p = sig.spec.imagePath {
                    Text(URL(fileURLWithPath: p).lastPathComponent)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .help(p)
                }
            }
            if let p = sig.spec.imagePath, !FileManager.default.fileExists(atPath: p) {
                Text(LS("The signature file was moved or deleted; load it again.")).font(.caption).foregroundStyle(.orange)
            }
        }
        if sig.spec.usesImage {
            imageControls
        } else {
            designControls
        }
        placementControls
        Section(LS("Save")) {
            HStack {
                Button(LS("TIFF (16 bit)…")) { save("tif") }
                Button(LS("PNG…")) { save("png") }
                Button(LS("JPEG…")) { save("jpg") }
            }
            .disabled(sig.busy != nil || !sig.sourceAvailable(sig.source, proc: proc, comp: comp))
            if let b = sig.busy { Text(b).font(.caption) }
            if let s = sig.status { Text(s).font(.caption).foregroundStyle(.secondary) }
        }
    }

    // MARK: Designed signature (AI / fonts)

    @ViewBuilder private var designControls: some View {
        Section {
            ITextField("Your name", text: $name)
            ITextField("Second line", text: $subtitle)
            ITextField("Describe the style", text: $prompt, axis: .vertical).lineLimit(2...4)
            Button {
                if !LocalAI.ready && !installer.installing && !Self.askedThisSession {
                    Self.askedThisSession = true
                    generateAfterAsk = true
                    askInstall = true
                } else {
                    generateNow()
                }
            } label: {
                Label(LS("Generate designs"), systemImage: "wand.and.stars").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(sig.busy != nil)
            Text(LS("Designs by: {0}", SignatureAI.engineName)).font(.caption).foregroundStyle(.secondary)
            localAIControls
        } header: {
            Text(LS("AI signature designs"))
        } footer: {
            Text(SignatureAI.available
                 ? LS("A small open neural network ({0}, Apache-2.0) runs on this computer with llama.cpp and turns your description into four designs. It works on any recent Mac, without Apple Intelligence, and nothing leaves the computer. Each Generate gives new ideas.", LocalAI.modelName)
                 : LS("The local AI model is installed once in Settings (about 1.2 GB). Until then a built-in generator reads the style words of your description (e.g. script, modern, classic, gold, blue, glow, comet, constellation, left, small)."))
        }
        if !sig.designs.isEmpty {
            Section(LS("Designs")) {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    ForEach(sig.designs) { d in
                        Button {
                            sig.spec = d
                        } label: {
                            Group {
                                if let t = sig.thumbnails[d.id] {
                                    Image(decorative: t, scale: 1).resizable().aspectRatio(contentMode: .fit)
                                } else {
                                    Rectangle().fill(Color.secondary.opacity(0.2)).aspectRatio(4 / 3, contentMode: .fit)
                                }
                            }
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(sig.spec.id == d.id ? Color.accentColor : Color.clear, lineWidth: 2))
                        }
                        .buttonStyle(.plain)
                        .help("\(d.font), \(d.ornament.rawValue), \(d.position.rawValue)")
                    }
                }
            }
        }
        Section(LS("Fine-tune")) {
            ITextField("Text", text: $sig.spec.title)
            ITextField("Second line", text: $sig.spec.subtitle)
            IPicker("Font", selection: $sig.spec.font) {
                ForEach(SignatureFonts.installed + (SignatureFonts.installed.contains(sig.spec.font) ? [] : [sig.spec.font]), id: \.self) { Text($0).tag($0) }
            }
            IPicker("Second-line font", selection: $sig.spec.subtitleFont) {
                ForEach(SignatureFonts.installed + (SignatureFonts.installed.contains(sig.spec.subtitleFont) ? [] : [sig.spec.subtitleFont]), id: \.self) { Text($0).tag($0) }
            }
            IToggle("Italic", isOn: $sig.spec.italic)
            IToggle("Capitals", isOn: $sig.spec.uppercase)
            SliderRow(label: LS("Size (% of height)"), value: $sig.spec.size, range: 1...12, format: "%.1f")
            SliderRow(label: LS("Second line size"), value: $sig.spec.subtitleScale, range: 0.25...1, format: "%.2f")
            ColorPicker(LS("Colour"), selection: Binding(
                get: { Color(nsColor: NSColor(hex: sig.spec.color)) },
                set: { sig.spec.color = NSColor($0).hexString }), supportsOpacity: false)
            SliderRow(label: LS("Rotation (°)"), value: $sig.spec.rotation, range: -90...90, format: "%.0f")
            SliderRow(label: LS("Opacity"), value: $sig.spec.opacity, range: 0.2...1, format: "%.2f")
            SliderRow(label: LS("Glow"), value: $sig.spec.glow, range: 0...1, format: "%.2f")
            SliderRow(label: LS("Glow size"), value: sig.glowSizeBinding, range: 0...3, format: "%.2f")
            ColorPicker(LS("Glow colour"), selection: Binding(
                get: { Color(nsColor: NSColor(hex: sig.spec.glowColor)) },
                set: { sig.spec.glowColor = NSColor($0).hexString }), supportsOpacity: false)
            IToggle("Shadow", isOn: $sig.spec.shadow)
            SliderRow(label: LS("Shadow size"), value: sig.shadowSizeBinding, range: 0...3, format: "%.2f")
            SliderRow(label: LS("Letter spacing"), value: $sig.spec.tracking, range: 0...0.6, format: "%.2f")
            IPicker("Ornament", selection: $sig.spec.ornament) {
                ForEach(SignatureOrnament.allCases) { Text(LS($0.rawValue)).tag($0) }
            }
        }
    }

    // MARK: Signature from a file

    @ViewBuilder private var imageControls: some View {
        Section {
            IPicker("Background", selection: $sig.spec.imageBackground,
                    info: LS("How the signature is cut out of its picture. Automatic uses the file's transparency if it has any, otherwise it removes the paper (white or black, judged from the border).")) {
                ForEach(SignatureImageBackground.allCases) { Text(LS($0.rawValue)).tag($0) }
            }
            if let p = sig.spec.imagePath, sig.spec.imageBackground == .auto {
                Text(LS("Detected: ") + SignatureImages.detected(p).rawValue.lowercased())
                    .font(.caption).foregroundStyle(.secondary)
            }
            SliderRow(label: LS("Paper removal"), value: $sig.spec.inkThreshold, range: 0...0.9, format: "%.2f",
                      info: LS("How strongly the background is removed. Raise it if grey paper, shadows or JPEG noise remain around the signature; lower it if thin or light strokes disappear."))
            SliderRow(label: LS("Edge softness"), value: $sig.spec.inkSoftness, range: 0.02...1, format: "%.2f",
                      info: LS("Low values give crisp, hard stroke edges; higher values keep the soft, anti-aliased edges and light pen pressure."))
            IToggle("Recolour the ink", isOn: $sig.spec.recolour,
                    info: "Paints the signature in one colour (usually white, silver or gold so it reads on the dark sky). Off keeps the colours of the file; dark ink from paper is then lifted so it stays visible.")
            if sig.spec.recolour {
                ColorPicker(LS("Ink colour"), selection: Binding(
                    get: { Color(nsColor: NSColor(hex: sig.spec.color)) },
                    set: { sig.spec.color = NSColor($0).hexString }), supportsOpacity: false)
                    .info(LS("Colour the signature is painted in."))
            }
            SliderRow(label: LS("Size (% of width)"), value: $sig.spec.imageWidth, range: 3...60, format: "%.0f",
                      info: LS("Width of the signature as a share of the image width, so it looks the same at any resolution."))
            SliderRow(label: LS("Rotation (°)"), value: $sig.spec.rotation, range: -90...90, format: "%.0f",
                      info: LS("Turns the signature, for example to level a scanned signature or give it a slight upward slant."))
            SliderRow(label: LS("Opacity"), value: $sig.spec.opacity, range: 0.2...1, format: "%.2f")
            SliderRow(label: LS("Glow"), value: $sig.spec.glow, range: 0...1, format: "%.2f")
            SliderRow(label: LS("Glow size"), value: sig.glowSizeBinding, range: 0...3, format: "%.2f")
            ColorPicker(LS("Glow colour"), selection: Binding(
                get: { Color(nsColor: NSColor(hex: sig.spec.glowColor)) },
                set: { sig.spec.glowColor = NSColor($0).hexString }), supportsOpacity: false)
                .info(key: LS("Glow colour"))
            IToggle("Shadow", isOn: $sig.spec.shadow)
            SliderRow(label: LS("Shadow size"), value: sig.shadowSizeBinding, range: 0...3, format: "%.2f")
        } header: {
            Text(LS("Signature image"))
        }
    }

    // MARK: Placement and default (both kinds)

    @ViewBuilder private var placementControls: some View {
        Section(LS("Placement")) {
            IPicker("Position", selection: Binding(
                get: { sig.spec.position },
                set: { sig.spec.position = $0; sig.spec.centerX = nil; sig.spec.centerY = nil })) {
                ForEach(SignaturePosition.allCases) { Text(LS($0.rawValue)).tag($0) }
            }
            if sig.spec.isPlacedFreely {
                HStack {
                    Text(LS("Placed by dragging.")).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(LS("Back to bottom right")) {
                        sig.spec.position = .bottomRight; sig.spec.centerX = nil; sig.spec.centerY = nil
                    }
                    .font(.caption)
                }
            } else {
                SliderRow(label: LS("Margin (% of height)"), value: $sig.spec.margin, range: 0.5...12, format: "%.1f")
            }
            HStack {
                Button {
                    sig.saveAsDefault()
                } label: {
                    Label(LS("Save as default"), systemImage: "star")
                }
                .info(LS("Keeps this signature (text and fonts, or the signature file with its settings, plus colours, effects and position) as your default. It is shown when you open the Signature builder, and newly generated designs are placed where it sits."))
                if sig.hasDefault {
                    Button(LS("Use default")) { sig.useDefault() }
                }
            }
        }
    }

    /// Shown under the Generate button while the local AI model is missing or downloading.
    @ViewBuilder private var localAIControls: some View {
        let _ = installer.revision
        if let p = installer.progress {
            ProgressView(value: p) { Text(installer.status ?? LS("Installing…")).font(.caption) }
        } else if !LocalAI.ready {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(LS("The local AI model is not installed, so the designs come from the simple built-in generator."))
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(LS("Download now…")) { askInstall = true }
                Button(LS("Settings…")) { openSettings(.ai) }
            }
            .font(.caption)
        } else if let s = installer.status {
            Text(s).font(.caption).foregroundStyle(.secondary)
        }
    }

    /// "Download now?" — asked once per session (on opening the step or on Generate), and from the button.
    static var askedThisSession = false

    private func loadSignatureFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .tiff, .heic, .image]
        panel.message = LS("Choose your signature (PNG with transparency, or a scan / photo on paper)")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        useSignatureFile(url.path)
    }

    /// Uses a signature file and puts it at the top of the recent list.
    private func useSignatureFile(_ path: String) {
        if sig.spec.imagePath != path {
            sig.spec.imagePath = path
            sig.spec.imageBackground = .auto
        }
        if sig.spec.color.isEmpty { sig.spec.color = "#FFFFFF" }
        RecentSignatures.add(path)
    }

    private func generateNow() {
        let n = name.isEmpty ? "Your Name" : name
        Task { await sig.generate(prompt: prompt, name: n, subtitle: subtitle) }
    }

    private func save(_ ext: String) {
        let panel = NSSavePanel()
        if let t = UTType(filenameExtension: ext) { panel.allowedContentTypes = [t] }
        let base = pipe.settings.outputName.trimmingCharacters(in: .whitespaces)
        panel.nameFieldStringValue = "\(base.isEmpty ? "SHO" : base)_signed.\(ext)"
        if sig.source == .both {
            panel.message = LS("The version with stars is saved under this name, the starless one next to it with “_starless” added.")
        }
        if let dir = comp.savedURL?.deletingLastPathComponent() ?? proc.sourceURL?.deletingLastPathComponent() { panel.directoryURL = dir }
        if panel.runModal() == .OK, let url = panel.url {
            Task { await sig.save(proc: proc, comp: comp, pipe: pipe, to: url) }
        }
    }
}

// MARK: - Placement by dragging

extension SignatureModel {
    /// Glow size for the sliders: 0 switches the glow off; moving up from 0 switches it on again.
    var glowSizeBinding: Binding<Double> {
        Binding(get: { self.spec.glow < 0.01 ? 0 : self.spec.glowSize },
                set: { v in
                    if v < 0.02 { self.spec.glow = 0; return }
                    self.spec.glowSize = min(3, max(0.2, v))
                    if self.spec.glow < 0.05 { self.spec.glow = 0.3 }
                })
    }
    /// Shadow size for the sliders: 0 switches the shadow off.
    var shadowSizeBinding: Binding<Double> {
        Binding(get: { self.spec.shadow ? self.spec.shadowSize : 0 },
                set: { v in
                    if v < 0.02 { self.spec.shadow = false; return }
                    self.spec.shadowSize = min(3, max(0.2, v))
                    self.spec.shadow = true
                })
    }
}

/// The image with the signature laid over it, in a frame with handles: drag inside the frame to move
/// the signature, a corner to resize it, the round handle on top to turn it (⇧ snaps to 15°). A small
/// panel under the frame, always level, sets opacity, glow size and shadow size. Everything is kept as
/// shares of the image, so the saved file matches.
struct SignaturePlacementView: View {
    @ObservedObject var sig: SignatureModel
    let placeholder: String

    /// A move, resize or turn in progress (screen points, factor, screen degrees clockwise). After letting
    /// go, the old overlay keeps it until the re-rendered one arrives (no jump back).
    private struct Pending: Equatable {
        var dx: CGFloat = 0, dy: CGFloat = 0
        var scale: CGFloat = 1
        var rot: Double = 0
    }
    @State private var t = Pending()
    @State private var active = false
    @State private var startDist: CGFloat = 0
    @State private var startAngle: CGFloat = 0
    @State private var settleID = 0

    private static let space = "signatureCanvas"

    /// Where everything sits on screen (worked out once per redraw, outside the view expressions).
    private struct Layout {
        var k: CGFloat = 1, iw: CGFloat = 1, ih: CGFloat = 1
        var dw: CGFloat = 0, dh: CGFloat = 0, ox: CGFloat = 0, oy: CGFloat = 0
        var f: (center: CGPoint, size: CGSize) = (.zero, .zero)
        /// Centre of the frame before any gesture, and while one runs.
        var c: CGPoint = .zero, bc: CGPoint = .zero
        var bw: CGFloat = 0, bh: CGFloat = 0
        var angle: Double = 0
        var anchor: UnitPoint = .center
        var panel: CGPoint = .zero
    }

    private static let panelSize = CGSize(width: 240, height: 86)

    private func layout(_ base: CGImage, in size: CGSize) -> Layout {
        var L = Layout()
        L.iw = CGFloat(base.width); L.ih = CGFloat(base.height)
        L.k = max(1e-6, min((size.width - 24) / L.iw, (size.height - 24) / L.ih))
        L.dw = L.iw * L.k; L.dh = L.ih * L.k
        L.ox = (size.width - L.dw) / 2; L.oy = (size.height - L.dh) / 2
        L.f = SignatureRenderer.frame(sig.spec, width: L.iw, height: L.ih)
        L.c = CGPoint(x: L.ox + L.f.center.x * L.k, y: L.oy + L.f.center.y * L.k)
        let pad: CGFloat = 8
        let live = active ? t : Pending()
        L.bw = (L.f.size.width * L.k + 2 * pad) * live.scale
        L.bh = (L.f.size.height * L.k + 2 * pad) * live.scale
        L.angle = -sig.spec.rotation + live.rot
        L.bc = CGPoint(x: L.c.x + live.dx, y: L.c.y + live.dy)
        L.anchor = UnitPoint(x: L.f.center.x / L.iw, y: L.f.center.y / L.ih)
        // the panel: below the (turned) frame, or above it when there is no room below
        let a = CGFloat(L.angle * .pi / 180)
        let half = (abs(L.bw * sin(a)) + abs(L.bh * cos(a))) / 2
        let ph = Self.panelSize.height, pw = Self.panelSize.width
        let below = L.bc.y + half + 14 + ph / 2
        let y = below + ph / 2 <= size.height ? below : max(ph / 2, L.bc.y - half - 40 - ph / 2)
        let x = min(max(pw / 2 + 4, L.bc.x), size.width - pw / 2 - 4)
        L.panel = CGPoint(x: x, y: y)
        return L
    }

    var body: some View {
        GeometryReader { geo in
            content(size: geo.size)
        }
        .background(Color(nsColor: .underPageBackgroundColor))
        .onChange(of: sig.overlayRevision) { _ in if !active { t = Pending() } }
        .overlay(alignment: .bottomLeading) { hint }
    }

    @ViewBuilder private var hint: some View {
        if sig.preview != nil {
            Text(LS("Drag to move · corners to resize · top handle to turn (⇧ snaps to 15°)"))
                .font(.caption)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(.regularMaterial, in: Capsule())
                .padding(10)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder private func content(size: CGSize) -> some View {
        if let base = sig.preview {
            canvas(base, layout(base, in: size), size: size)
        } else {
            Text(placeholder)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding()
                .frame(width: size.width, height: size.height)
        }
    }

    private func canvas(_ base: CGImage, _ L: Layout, size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            Color.black.opacity(0.0001)
            Image(decorative: base, scale: 1)
                .resizable()
                .frame(width: L.dw, height: L.dh)
                .offset(x: L.ox, y: L.oy)
            overlayImage(L)
            frameWithHandles(L)
            if !active {
                quickPanel
                    .frame(width: Self.panelSize.width)
                    .position(L.panel)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .coordinateSpace(name: Self.space)
        .clipped()
    }

    @ViewBuilder private func overlayImage(_ L: Layout) -> some View {
        if let ov = sig.overlay {
            Image(decorative: ov, scale: 1)
                .resizable()
                .frame(width: L.dw, height: L.dh)
                .scaleEffect(t.scale, anchor: L.anchor)
                .rotationEffect(.degrees(t.rot), anchor: L.anchor)
                .offset(x: L.ox + t.dx, y: L.oy + t.dy)
                .allowsHitTesting(false)
        }
    }

    // MARK: Frame and handles

    private func frameWithHandles(_ L: Layout) -> some View {
        ZStack {
            moveArea(L)
            ForEach(0..<4, id: \.self) { i in cornerHandle(i, L) }
            turnHandle(L)
        }
        .frame(width: L.bw, height: L.bh)
        .rotationEffect(.degrees(L.angle))
        .position(L.bc)
    }

    /// The signature's area: drag to move.
    private func moveArea(_ L: Layout) -> some View {
        let outline = RoundedRectangle(cornerRadius: 4)
            .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            .foregroundStyle(Color.white.opacity(0.75))
            .shadow(color: .black.opacity(0.6), radius: 1)
        return RoundedRectangle(cornerRadius: 4)
            .fill(Color.white.opacity(0.001))
            .overlay(outline)
            .hoverCursor(.openHand)
            .gesture(moveGesture(L))
            .help(LS("Drag to move the signature"))
    }

    /// Resize handle in corner `i` (0 top left, 1 top right, 2 bottom left, 3 bottom right).
    private func cornerHandle(_ i: Int, _ L: Layout) -> some View {
        let sx: CGFloat = i % 2 == 0 ? -1 : 1
        let sy: CGFloat = i < 2 ? -1 : 1
        let square = RoundedRectangle(cornerRadius: 2)
        return square
            .fill(Color.white)
            .overlay(square.stroke(Color.accentColor, lineWidth: 1.5))
            .frame(width: 10, height: 10)
            .contentShape(Rectangle().inset(by: -5))
            .offset(x: sx * L.bw / 2, y: sy * L.bh / 2)
            .hoverCursor(.crosshair)
            .gesture(scaleGesture(origin: L.c))
            .help(LS("Drag to make the signature larger or smaller"))
    }

    /// Turn handle above the top edge, on a short stem.
    private func turnHandle(_ L: Layout) -> some View {
        let knob = Circle()
            .fill(Color.white)
            .overlay(Circle().stroke(Color.accentColor, lineWidth: 1.5))
            .overlay(Image(systemName: "arrow.clockwise")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundStyle(Color.accentColor))
            .frame(width: 14, height: 14)
            .contentShape(Circle().inset(by: -5))
        return ZStack {
            Rectangle()
                .fill(Color.white.opacity(0.8))
                .frame(width: 1, height: 16)
                .offset(y: -L.bh / 2 - 8)
                .allowsHitTesting(false)
            knob
                .offset(y: -L.bh / 2 - 23)
                .hoverCursor(.pointingHand)
                .gesture(rotateGesture(origin: L.c))
                .help(LS("Drag to turn the signature (hold ⇧ for 15° steps)"))
        }
    }

    private func moveGesture(_ L: Layout) -> some Gesture {
        let k = L.k, f = L.f, iw = L.iw, ih = L.ih
        return DragGesture(minimumDistance: 1, coordinateSpace: .named(Self.space))
            .onChanged { v in
                if !active { active = true; t = Pending() }
                t.dx = v.translation.width
                t.dy = v.translation.height
            }
            .onEnded { v in
                let cx = (f.center.x + v.translation.width / k) / iw
                let cy = (f.center.y + v.translation.height / k) / ih
                sig.spec.centerX = Double(min(1, max(0, cx)))
                sig.spec.centerY = Double(min(1, max(0, cy)))
                finish()
            }
    }

    private func scaleGesture(origin c: CGPoint) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named(Self.space))
            .onChanged { v in
                if !active {
                    active = true; t = Pending()
                    startDist = max(4, hypot(v.startLocation.x - c.x, v.startLocation.y - c.y))
                }
                t.scale = min(10, max(0.1, hypot(v.location.x - c.x, v.location.y - c.y) / startDist))
            }
            .onEnded { _ in
                // within the size limits; the preview keeps the factor that was really applied
                if sig.spec.usesImage {
                    let old = sig.spec.imageWidth
                    let new = min(80, max(2, old * Double(t.scale)))
                    sig.spec.imageWidth = new
                    t.scale = CGFloat(new / old)
                } else {
                    let old = sig.spec.size
                    let new = min(12, max(1, old * Double(t.scale)))
                    sig.spec.size = new
                    t.scale = CGFloat(new / old)
                }
                finish()
            }
    }

    private func rotateGesture(origin c: CGPoint) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named(Self.space))
            .onChanged { v in
                if !active {
                    active = true; t = Pending()
                    startAngle = atan2(v.startLocation.y - c.y, v.startLocation.x - c.x)
                }
                var d = Double(atan2(v.location.y - c.y, v.location.x - c.x) - startAngle) * 180 / .pi
                if NSEvent.modifierFlags.contains(.shift) {
                    // snap the resulting angle (not the change) to 15° steps
                    let target = (sig.spec.rotation - d) / 15
                    d = sig.spec.rotation - target.rounded() * 15
                }
                t.rot = d
            }
            .onEnded { _ in
                var r = sig.spec.rotation - t.rot
                while r > 180 { r -= 360 }
                while r < -180 { r += 360 }
                sig.spec.rotation = (r * 10).rounded() / 10
                finish()
            }
    }

    /// Gesture done: the overlay keeps its pending change until the re-rendered one arrives
    /// (or a moment later, if nothing visible changed).
    private func finish() {
        active = false
        settleID += 1
        let id = settleID
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if id == settleID && !active { t = Pending() }
        }
    }

    // MARK: Quick settings under the frame

    private var quickPanel: some View {
        VStack(alignment: .leading, spacing: 3) {
            quickSlider("Opacity", $sig.spec.opacity, 0.2...1)
            quickSlider(LS("Glow size"), sig.glowSizeBinding, 0...3)
            quickSlider(LS("Shadow size"), sig.shadowSizeBinding, 0...3)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25)))
    }

    private func quickSlider(_ label: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        HStack(spacing: 6) {
            Text(label).font(.caption).frame(width: 72, alignment: .leading)
            Slider(value: value, in: range).controlSize(.mini)
            Text(String(format: "%.2f", value.wrappedValue))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 30, alignment: .trailing)
        }
        .help(HelpTexts.lookup(label) ?? label)
    }
}

private extension View {
    /// Shows `cursor` while the pointer is over the view.
    func hoverCursor(_ cursor: NSCursor) -> some View {
        onHover { inside in
            if inside { cursor.push() } else { NSCursor.pop() }
        }
    }
}

/// The signature files used last, kept with the app's workflow settings (newest first). The menu shows
/// the five newest that still exist, by file name.
enum RecentSignatures {
    private static let key = "RecentSignatureFiles"
    static let shown = 5

    /// The newest files that still exist; the one in use is always among them.
    static func list(including current: String? = nil) -> [String] {
        var all = (UserDefaults.standard.stringArray(forKey: key) ?? []).filter { FileManager.default.fileExists(atPath: $0) }
        if let c = current, FileManager.default.fileExists(atPath: c), !all.prefix(shown).contains(c) {
            all.insert(c, at: 0)
        }
        return Array(all.prefix(shown))
    }

    static func add(_ path: String) {
        var all = UserDefaults.standard.stringArray(forKey: key) ?? []
        all.removeAll { $0 == path }
        all.insert(path, at: 0)
        // a few more than shown are kept, so a file that is moved away and back is not lost at once
        UserDefaults.standard.set(Array(all.prefix(shown * 2)), forKey: key)
    }
}

/// Adjusting the frame of the finished picture: the whole turned image, with the frame's handles.
struct FrameEditorView: View {
    @ObservedObject var sig: SignatureModel
    @State private var imageTranslation: CGSize = .zero
    @State private var committedTranslation: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            if let img = sig.frameCanvas, let full = sig.rawSize {
                let W = Double(full.width), H = Double(full.height)
                let canvas = Frame.canvas(W, H, angle: sig.frame.angle)
                let k = min((geo.size.width - 32) / canvas.width, (geo.size.height - 32) / canvas.height)
                let dw = canvas.width * k, dh = canvas.height * k
                let display = CGRect(x: (geo.size.width - dw) / 2, y: (geo.size.height - dh) / 2, width: dw, height: dh)
                ZStack(alignment: .topLeading) {
                    Color.clear
                    Image(decorative: img, scale: 1)
                        .resizable()
                        .frame(width: dw, height: dh)
                        .position(x: display.midX, y: display.midY)
                        .offset(x: imageTranslation.width + committedTranslation.width,
                                y: imageTranslation.height + committedTranslation.height)
                        .allowsHitTesting(false)
                    CropHandlesView(rect: rectBinding(W, H), display: display, canvas: canvas,
                                    aspect: sig.frame.ratio(width: W, height: H),
                                    fits: { Frame.fits($0, W, H, angle: sig.frame.angle) },
                                    onImageDrag: { translation, ended in
                        guard k > 0 else { return }
                        if ended {
                            sig.imageOffset.width += translation.width / k
                            sig.imageOffset.height += translation.height / k
                            committedTranslation.width += translation.width
                            committedTranslation.height += translation.height
                            imageTranslation = .zero
                        } else {
                            imageTranslation = translation
                        }
                    })
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
            }
        }
        .background(Color(nsColor: .underPageBackgroundColor))
        .onChange(of: sig.frameCanvasRevision) { _ in committedTranslation = .zero }
        .overlay(alignment: .bottomLeading) {
            Text(LS("Drag the frame to move it · ⇧-drag to move the image inside it"))
                .font(.caption)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(.regularMaterial, in: Capsule())
                .padding(10)
                .allowsHitTesting(false)
        }
    }

    /// The frame in the turned image's full-size pixels.
    private func rectBinding(_ W: Double, _ H: Double) -> Binding<CGRect> {
        Binding(get: {
            sig.frame.isIdentity ? CGRect(origin: .zero, size: CGSize(width: W, height: H))
                : Frame.rect(sig.frame, width: Int(W), height: Int(H))
        }, set: { r in
            let c = Frame.canvas(W, H, angle: sig.frame.angle)
            var f = sig.frame
            f.cx = Double(r.midX - c.width / 2)
            f.cy = Double(r.midY - c.height / 2)
            f.w = Double(r.width)
            f.h = Double(r.height)
            if f != sig.frame { sig.frame = f }
        })
    }
}
