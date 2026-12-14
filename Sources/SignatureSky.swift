import SwiftUI
import CoreText

struct SignatureSkyStyle: Equatable {
    enum Preset: String, CaseIterable, Identifiable {
        case minimal = "Minimal", chart = "Star chart", custom = "Custom"
        var id: String { rawValue }
    }

    var enabled = false
    var preset: Preset = .minimal
    var objects = true
    var stars = false
    var constellations = false
    var grid = false
    var density = 5
    var size = 1.0
    var color = "#E7EAF2"
    var opacity = 0.78

    mutating func select(_ preset: Preset) {
        self.preset = preset
        guard preset != .custom else { return }
        let chart = preset == .chart
        objects = true
        stars = chart
        constellations = chart
        grid = chart
        density = chart ? 12 : 5
        size = 1
        color = chart ? "#AADBFF" : "#E7EAF2"
        opacity = chart ? 0.85 : 0.78
    }
}

struct SignatureSkyFrame {
    let source: CGSize
    let crop: CGRect
    let angle: Double
    let scale: Double
    let turn: Int

    var size: CGSize {
        turn == 90 || turn == 270 ? CGSize(width: crop.height, height: crop.width) : crop.size
    }

    func rotate(_ p: CGPoint) -> CGPoint {
        switch turn {
        case 90: return CGPoint(x: crop.height - p.y, y: p.x)
        case 180: return CGPoint(x: crop.width - p.x, y: crop.height - p.y)
        case 270: return CGPoint(x: p.y, y: crop.width - p.x)
        default: return p
        }
    }

    func project(_ p: CGPoint, offset: CGSize) -> CGPoint {
        let canvas = Frame.canvas(source.width, source.height, angle: angle)
        let a = angle * Double.pi / 180
        let dx = Double(p.x - source.width / 2), dy = Double(p.y - source.height / 2)
        let x = cos(a) * dx - sin(a) * dy + Double(canvas.width / 2 - crop.midX)
        let y = sin(a) * dx + cos(a) * dy + Double(canvas.height / 2 - crop.midY)
        return rotate(CGPoint(x: crop.width / 2 + offset.width + x * scale,
                              y: crop.height / 2 + offset.height + y * scale))
    }

    func rotatedBounds(_ r: CGRect) -> CGRect {
        let a = rotate(r.origin), b = rotate(CGPoint(x: r.maxX, y: r.maxY))
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x-b.x), height: abs(a.y-b.y))
    }
}

/// A query follows the solved source image. Reframing it never requires another catalogue lookup.
struct SignatureGaiaField: Hashable {
    let ra: Double, dec: Double, radius: Double

    init(solution: PlateSolution, size: CGSize) {
        ra = solution.centerRA
        dec = solution.centerDec
        let footprint = (solution: solution, size: size)
        let corners = [CGPoint.zero, CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 1)]
        radius = max(0.01, (corners.map { point in
            let sky = SkyCatalog.sky(at: point, footprint)
            return SkyCatalog.separation(solution.centerRA, solution.centerDec, sky.ra, sky.dec)
        }.max() ?? 0) * 1.05)
    }

    func stars(log: ((String) -> Void)? = nil) async throws -> [GaiaStar] {
        let result = try await Gaia.cone(ra: ra, dec: dec, radius: radius, maxMag: 13, top: 4000,
                                         requireSourceIDs: true, log: log)
        return result.filter { $0.id > 0 }
    }
}

/// Sky data is projected once per preview render. Dragging only moves projected points.
struct SignatureSkyOverlay {
    private struct Marker {
        let point: CGPoint
        let name: String
        let star: Bool
    }

    private struct SkyData: Decodable {
        struct Star: Decodable {
            let name: String
            let ra: Double, dec: Double, mag: Double
        }
        let stars: [Star]
        let lines: [[[Double]]]
    }

    private static let data: SkyData? = {
        guard let url = Bundle.main.url(forResource: "SignatureSky", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SkyData.self, from: data)
    }()

    let frame: SignatureSkyFrame
    let style: SignatureSkyStyle
    let signatureBounds: CGRect
    private let markers: [Marker]
    private let grid: [(label: String, points: [CGPoint])]
    private let constellations: [[CGPoint]]

    init(solution: PlateSolution, frame: SignatureSkyFrame, style: SignatureSkyStyle, signature: SignatureSpec,
         gaia: [GaiaStar] = []) {
        self.frame = frame
        self.style = style
        signatureBounds = frame.rotatedBounds(SignatureRenderer.blockRect(signature, width: frame.crop.width,
                                                                            height: frame.crop.height))
        let width = Double(frame.source.width), height = Double(frame.source.height)
        let rawBounds = CGRect(origin: .zero, size: frame.source)
        func pixel(_ ra: Double, _ dec: Double) -> CGPoint? {
            guard let p = solution.pixel(ra: ra, dec: dec), p.x.isFinite, p.y.isFinite else { return nil }
            return CGPoint(x: p.x + 0.5, y: p.y + 0.5)
        }

        let objects = style.objects ? SkyCatalog.objects.sorted {
            let a = !$0.common.isEmpty, b = !$1.common.isEmpty
            return a == b ? $0.radius > $1.radius : a
        } : []
        var labels = objects.compactMap { item -> Marker? in
            guard let p = pixel(item.ra, item.dec), rawBounds.contains(p) else { return nil }
            return Marker(point: p, name: item.common.isEmpty ? item.name : item.common, star: false)
        }
        if style.stars {
            let named = (Self.data?.stars ?? []).sorted { $0.mag < $1.mag }.compactMap { star -> Marker? in
                guard let p = pixel(star.ra, star.dec), rawBounds.contains(p) else { return nil }
                return Marker(point: p, name: star.name, star: true)
            }
            labels += named
            let separation = max(4, 3 / max(0.01, solution.scale))
            var seen = Set<Int64>()
            for star in gaia.sorted(by: { $0.g < $1.g }) where star.id > 0 {
                guard seen.insert(star.id).inserted, let p = pixel(star.ra, star.dec), rawBounds.contains(p),
                      !named.contains(where: { hypot($0.point.x - p.x, $0.point.y - p.y) < separation }) else { continue }
                labels.append(Marker(point: p, name: "Gaia DR3 \(star.id)", star: true))
            }
        }
        markers = labels

        // Sample coordinate curves in a neighbourhood of the solved image.
        let field = min(90, max(0.01, hypot(width, height) * solution.scale / 3600))
        let raSpan = min(180, field / max(0.08, abs(cos(solution.centerDec * Double.pi / 180))))
        let lowDec = max(-89.999, solution.centerDec - field)
        let highDec = min(89.999, solution.centerDec + field)
        func ticks(center: Double, span: Double) -> [Double] {
            let target = span / 4
            let step = [0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2, 5, 10, 15, 30, 45]
                .first { $0 >= target } ?? 45
            let anchor = floor(center / step) * step
            return (-6...6).map { anchor + Double($0) * step }.filter { abs($0 - center) <= span }
        }
        if style.grid {
            let raGrid = ticks(center: solution.centerRA, span: raSpan).map { ra in
                let minutes = Int((ra / 15 * 60).rounded())
                let wrapped = (minutes % 1440 + 1440) % 1440
                let caption = String(format: "%02dh %02dm", wrapped / 60, wrapped % 60)
                return (caption, (0...60).compactMap { i in pixel(ra, lowDec + Double(i) / 60 * (highDec - lowDec)) })
            }
            let decGrid = ticks(center: solution.centerDec, span: field).filter { abs($0) < 90 }.map { dec in
                let minutes = Int((abs(dec) * 60).rounded())
                let caption = String(format: "%@%02d° %02d′", dec < 0 ? "−" : "+", minutes / 60, minutes % 60)
                return (caption, (0...60).compactMap { i in
                    pixel(solution.centerRA + (Double(i) / 30 - 1) * raSpan, dec)
                })
            }
            grid = raGrid + decGrid
        } else {
            grid = []
        }
        if style.constellations {
            constellations = (Self.data?.lines ?? []).flatMap { line in
                zip(line, line.dropFirst()).compactMap { a, b -> [CGPoint]? in
                    guard a.count == 2, b.count == 2, let p = pixel(a[0], a[1]), let q = pixel(b[0], b[1]) else { return nil }
                    // Gnomonic edges are straight. Discard edges unable to reach the original image.
                    let bounds = CGRect(x: min(p.x, q.x), y: min(p.y, q.y),
                                        width: max(1, abs(q.x - p.x)), height: max(1, abs(q.y - p.y)))
                    return rawBounds.intersects(bounds) ? [p, q] : nil
                }
            }
        } else {
            constellations = []
        }
    }

    /// Draw in final image coordinates with a top-left origin. Labels stay upright even when the image turns.
    func draw(_ ctx: CGContext, offset: CGSize) {
        let bounds = CGRect(origin: .zero, size: frame.size)
        let unit = max(0.5, min(bounds.width, bounds.height) / 1000)
        let fontSize = max(8, 12 * unit * style.size)
        let color = NSColor(hex: style.color, alpha: CGFloat(style.opacity))
        let ink = color.cgColor
        let luminance = 0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent
        let contrast = CGColor(gray: luminance < 0.48 ? 1 : 0, alpha: CGFloat(style.opacity) * 0.75)
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: bounds)
        func mapped(_ p: CGPoint) -> CGPoint { frame.project(p, offset: offset) }
        func stroke(_ paths: [[CGPoint]], width: CGFloat, dashed: Bool) {
            ctx.saveGState()
            defer { ctx.restoreGState() }
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            if dashed { ctx.setLineDash(phase: 0, lengths: [7 * unit, 5 * unit]) }
            let path = CGMutablePath()
            for points in paths {
                guard let first = points.first else { continue }
                path.move(to: mapped(first))
                for p in points.dropFirst() { path.addLine(to: mapped(p)) }
            }
            ctx.setStrokeColor(contrast)
            ctx.setLineWidth(width + 2 * unit)
            ctx.addPath(path)
            ctx.strokePath()
            ctx.setStrokeColor(ink)
            ctx.setLineWidth(width)
            ctx.addPath(path)
            ctx.strokePath()
        }
        ctx.saveGState()
        let corners = [CGPoint.zero, CGPoint(x: frame.source.width, y: 0),
                       CGPoint(x: frame.source.width, y: frame.source.height),
                       CGPoint(x: 0, y: frame.source.height)].map(mapped)
        ctx.addLines(between: corners)
        ctx.closePath()
        ctx.clip()
        stroke(grid.map(\.points), width: 1.15 * unit, dashed: true)
        stroke(constellations, width: 1.45 * unit, dashed: false)
        ctx.restoreGState()

        let margin = 8 * unit
        var occupied = [signatureBounds.insetBy(dx: -margin, dy: -margin)]
        let labelBounds = bounds.insetBy(dx: margin, dy: margin)
        let font = CTFontCreateWithName("AvenirNext-Medium" as CFString, fontSize, nil)
        func label(_ name: String, at p: CGPoint, radius: CGFloat) -> Bool {
            guard labelBounds.contains(p), !occupied.contains(where: { $0.contains(p) }) else { return false }
            let text = NSAttributedString(string: name, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): ink
            ])
            let line = CTLineCreateWithAttributedString(text)
            let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let gap = radius + 5 * unit
            let proposals = [p.x + gap, p.x - gap - width].map {
                CGRect(x: $0, y: p.y - fontSize * 0.55, width: width, height: fontSize * 1.15)
            }
            guard let box = proposals.first(where: { r in
                labelBounds.contains(r) && !occupied.contains(where: { $0.intersects(r) })
            }) else { return false }
            if radius > 0 {
                let ring = CGRect(x: p.x - radius, y: p.y - radius, width: 2 * radius, height: 2 * radius)
                ctx.setStrokeColor(contrast)
                ctx.setLineWidth(3.2 * unit)
                ctx.strokeEllipse(in: ring)
                ctx.setStrokeColor(ink)
                ctx.setLineWidth(1.25 * unit)
                ctx.strokeEllipse(in: ring)
            }
            ctx.saveGState()
            ctx.translateBy(x: box.minX, y: box.minY + fontSize)
            ctx.scaleBy(x: 1, y: -1)
            ctx.textMatrix = .identity
            ctx.textPosition = .zero
            ctx.setStrokeColor(contrast)
            ctx.setLineWidth(2 * unit)
            ctx.setLineJoin(.round)
            ctx.setTextDrawingMode(.stroke)
            CTLineDraw(line, ctx)
            ctx.textPosition = .zero
            ctx.setTextDrawingMode(.fill)
            CTLineDraw(line, ctx)
            ctx.restoreGState()
            occupied.append(box.insetBy(dx: -margin, dy: -margin / 2))
            return true
        }
        var count = 0
        for marker in markers {
            guard count < style.density else { break }
            let radius = (marker.star ? 2.4 : 4.0) * unit
            if label(marker.name, at: mapped(marker.point), radius: radius) { count += 1 }
        }
        // Give the grid its own labels even when the frame includes no catalogued object centers.
        for axis in grid {
            for point in axis.points where CGRect(origin: .zero, size: frame.source).contains(point) {
                if label(axis.label, at: mapped(point), radius: 0) { break }
            }
        }
    }

    func apply(to image: AstroImage, offset: CGSize) -> AstroImage {
        guard let layer = SignatureRenderer.rgbaLayer(width: image.width, height: image.height, draw: { ctx in
            ctx.translateBy(x: 0, y: CGFloat(image.height))
            ctx.scaleBy(x: 1, y: -1)
            draw(ctx, offset: offset)
        }) else { return image }
        return SignatureRenderer.composite(layer, over: image)
    }
}
