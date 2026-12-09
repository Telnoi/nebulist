// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import SwiftUI

// MARK: - Sensor tilt
//
// A sensor that is not square to the light path has one side of the image in focus and the other not.
// Measured as Siril's and ASTAP's tilt tools do: the stars' size (FWHM) in the four corners of the linear
// stack, compared with each other (tilt) and with the centre (backfocus or field curvature: all edges
// alike softer). The stack is the night's average, so tilt that changes during the night (a loose
// connection) only shows in the single frames.

struct TiltResult: Equatable {
    /// Median FWHM in pixels: top left, top right, bottom left, bottom right (as the image is shown).
    var corners: [Double]
    var center: Double
    /// Stars measured in each of those regions (corners, then the centre).
    var counts: [Int]
    /// Median elongation of the stars in each corner (0 round … 1 a line).
    var elongation: [Double]
    /// (largest − smallest corner) / mean of the corners.
    var tilt: Double
    /// (mean of the corners − centre) / centre.
    var curvature: Double
    var verdict: String
    var stars: Int
}

enum SensorTilt {
    /// One measured star: position, FWHM (pixels) and elongation.
    struct Star { var x: Double; var y: Double; var fwhm: Double; var elongation: Double }

    /// Measures the stars of a linear stack and judges the tilt. nil when too few usable stars.
    static func measure(_ img: AstroImage) -> TiltResult? {
        let w = img.width, h = img.height, n = img.planeSize
        guard w > 200, h > 200 else { return nil }
        var L = [Float](repeating: 0, count: n)
        for c in 0..<img.channels { let p = img.plane(c); for i in 0..<n { L[i] += p[i] / Float(img.channels) } }
        let sorted = Filters.sortedSample(L)
        let med = Filters.quantile(sorted, 0.5)
        var dev = sorted.map { abs($0 - med) }
        dev.sort()
        let sigma = max(1.4826 * Filters.quantile(dev, 0.5), 1e-7)
        let top = Filters.quantile(sorted, 0.9999)
        let found = PlateSolver.detect(L, width: w, height: h, maxStars: 4000, sigmas: 10)
        var stars: [Star] = []
        L.withUnsafeBufferPointer { b in
            guard let p = b.baseAddress else { return }
            for s in found {
                let cx = Int(s.x.rounded()), cy = Int(s.y.rounded())
                let r = 10
                guard cx >= r, cy >= r, cx < w - r, cy < h - r else { continue }
                // local background: median of the ring 7…10 px out
                var ring: [Float] = []
                for dy in -r...r {
                    for dx in -r...r {
                        let d2 = dx * dx + dy * dy
                        if d2 >= 49 && d2 <= 100 { ring.append(p[(cy + dy) * w + cx + dx]) }
                    }
                }
                ring.sort()
                let bg = ring[ring.count / 2]
                var peak: Float = 0
                for dy in -1...1 { for dx in -1...1 { peak = max(peak, p[(cy + dy) * w + cx + dx]) } }
                let amp = peak - bg
                // bright enough to measure well, not saturated (flat tops measure too wide)
                guard amp > 15 * sigma, peak < top * 0.98 else { continue }
                // half-maximum area → FWHM; second moments of that area → elongation
                let half = bg + amp / 2
                var area = 0.0, sx = 0.0, sy = 0.0, sxx = 0.0, syy = 0.0, sxy = 0.0
                for dy in -7...7 {
                    for dx in -7...7 where dx * dx + dy * dy <= 49 {
                        let v = p[(cy + dy) * w + cx + dx]
                        if v >= half {
                            area += 1
                            sx += Double(dx); sy += Double(dy)
                            sxx += Double(dx * dx); syy += Double(dy * dy); sxy += Double(dx * dy)
                        }
                    }
                }
                guard area >= 3 else { continue }
                let fwhm = 2 * (area / Double.pi).squareRoot()
                guard fwhm < 12 else { continue }   // blends and galaxies
                let mx = sx / area, my = sy / area
                let vxx = sxx / area - mx * mx, vyy = syy / area - my * my, vxy = sxy / area - mx * my
                let tr = vxx + vyy, det = vxx * vyy - vxy * vxy
                let disc = max(0, tr * tr / 4 - det).squareRoot()
                let l1 = tr / 2 + disc, l2 = max(0, tr / 2 - disc)
                let el = l1 > 0 ? 1 - (l2 / l1).squareRoot() : 0
                stars.append(Star(x: s.x, y: s.y, fwhm: fwhm, elongation: el))
            }
        }
        guard stars.count >= 40 else { return nil }
        // regions: the four corners and the centre of a 3 × 3 grid
        func region(_ s: Star) -> Int? {
            let gx = min(2, Int(s.x / Double(w) * 3)), gy = min(2, Int(s.y / Double(h) * 3))
            switch (gx, gy) {
            case (0, 0): return 0
            case (2, 0): return 1
            case (0, 2): return 2
            case (2, 2): return 3
            case (1, 1): return 4
            default: return nil
            }
        }
        var groups = [[Star]](repeating: [], count: 5)
        for s in stars { if let r = region(s) { groups[r].append(s) } }
        guard groups.allSatisfy({ $0.count >= 8 }) else { return nil }
        func median(_ v: [Double]) -> Double { let s = v.sorted(); return s[s.count / 2] }
        let size = groups.map { median($0.map(\.fwhm)) }
        let elong = groups.prefix(4).map { median($0.map(\.elongation)) }
        let corners = Array(size.prefix(4)), center = size[4]
        let mean = corners.reduce(0, +) / 4
        let tilt = ((corners.max() ?? 0) - (corners.min() ?? 0)) / max(1e-9, mean)
        let curvature = (mean - center) / max(1e-9, center)
        return TiltResult(corners: corners, center: center, counts: groups.map(\.count), elongation: elong,
                          tilt: tilt, curvature: curvature,
                          verdict: verdict(corners: corners, tilt: tilt, curvature: curvature), stars: stars.count)
    }

    /// The judgement in words: how much tilt, and which side of the image is out of focus.
    static func verdict(corners c: [Double], tilt: Double, curvature: Double) -> String {
        let mean = c.reduce(0, +) / 4
        let lr = ((c[1] + c[3]) - (c[0] + c[2])) / 2 / mean     // > 0: the right side is softer
        let tb = ((c[2] + c[3]) - (c[0] + c[1])) / 2 / mean     // > 0: the bottom is softer
        let pct = Int((tilt * 100).rounded())
        if tilt < 0.10 {
            if curvature > 0.20 {
                return LS("No significant tilt ({0} %), but every corner is about {1} % softer than the centre: that points to backfocus (the spacing to the sensor) or field curvature, not tilt.",
                          pct, Int((curvature * 100).rounded()))
            }
            return LS("No significant tilt ({0} %): the corners are within 10 % of each other.", pct)
        }
        var side: String
        let horizontal = abs(lr) >= 0.05, vertical = abs(tb) >= 0.05
        switch (horizontal, vertical) {
        case (true, true):
            side = tb > 0 ? (lr > 0 ? LS("bottom right") : LS("bottom left")) : (lr > 0 ? LS("top right") : LS("top left"))
        case (true, false): side = lr > 0 ? LS("right side") : LS("left side")
        case (false, true): side = tb > 0 ? LS("bottom") : LS("top")
        case (false, false):
            // one corner alone
            let worst = c.indices.max { c[$0] < c[$1] } ?? 0
            side = [LS("top left"), LS("top right"), LS("bottom left"), LS("bottom right")][worst]
        }
        let strength = tilt < 0.20 ? LS("Slight tilt") : LS("Tilt")
        return LS("{0} ({1} %): the {2} of the image is out of focus, the opposite side is sharpest. The sensor leans away from the focal plane on that side.",
                  strength, pct, side)
    }
}

/// Step 1's sensor tilt check: per stack, on the linear data as loaded.
struct SensorTiltSection: View {
    @EnvironmentObject var pipe: Pipeline
    @State private var stack = ""
    @State private var results: [String: TiltResult] = [:]
    @State private var failed: [String: String] = [:]
    @State private var running = false

    private var stacks: [InputSource] { pipe.activeSources }
    private var chosen: String { stacks.contains { $0.name == stack } ? stack : (stacks.first?.name ?? "") }

    var body: some View {
        Section {
            if stacks.count > 1 {
                Picker(LS("Stack"), selection: Binding(get: { chosen }, set: { stack = $0 })) {
                    ForEach(stacks) { Text($0.name).tag($0.name) }
                }
            }
            HStack {
                Button(running ? LS("Measuring…") : LS("Check sensor tilt")) { Task { await run() } }
                    .disabled(running || stacks.isEmpty)
                if running { ProgressView().controlSize(.small) }
                Spacer()
            }
            if let r = results[chosen] {
                TiltDiagram(result: r)
                    .frame(height: 150)
                Text(r.verdict)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Text(LS("{0} stars measured; star size (FWHM) in pixels, median per region.", r.stars))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let f = failed[chosen] {
                Text(f).font(.callout).foregroundStyle(.secondary)
            }
        } header: {
            HStack(spacing: 4) {
                Text(LS("Sensor tilt"))
                InfoButton(text: LS("Measures the stars' size (FWHM) in the four corners and the centre of the stack, as loaded (linear, before any processing evens star sizes out). Tilt: the largest corner against the smallest; under 10 % is fine, above 20 % visible. A tilted sensor leaves one side of the image out of focus; a camera tilt adapter or the adjusting screws on the sensor flange correct it. If all corners are alike softer than the centre, that is backfocus or field curvature instead. The stack is the night's average: tilt that changes during the night (a loose connection) only shows in single frames."))
            }
        }
    }

    private func run() async {
        guard let src = stacks.first(where: { $0.name == chosen }) else { return }
        running = true
        defer { running = false }
        let name = src.name
        do {
            let r = try await Task.detached { () -> TiltResult? in SensorTilt.measure(try src.read()) }.value
            if let r {
                results[name] = r
                failed[name] = nil
                pipe.addLog("Sensor tilt (\(name)): " + r.verdict + String(format: " Corners %.2f / %.2f / %.2f / %.2f px, centre %.2f px.",
                                                                          r.corners[0], r.corners[1], r.corners[2], r.corners[3], r.center))
            } else {
                failed[name] = LS("Too few single, unsaturated stars in some corner to measure the tilt.")
            }
        } catch {
            failed[name] = error.localizedDescription
        }
    }
}

/// The frame with each corner's star size, coloured from the sharpest (green) to the softest (red).
struct TiltDiagram: View {
    let result: TiltResult

    var body: some View {
        GeometryReader { geo in
            let c = result.corners
            let lo = min(c.min() ?? 0, result.center), hi = max(c.max() ?? 1, result.center)
            let rect = CGRect(x: 8, y: 8, width: geo.size.width - 16, height: geo.size.height - 16)
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.secondary.opacity(0.6), lineWidth: 1)
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
                ForEach(0..<5, id: \.self) { i in
                    let v = i < 4 ? c[i] : result.center
                    let t = hi > lo ? (v - lo) / (hi - lo) : 0
                    let pos: CGPoint = [
                        CGPoint(x: rect.minX + rect.width * 0.17, y: rect.minY + rect.height * 0.2),
                        CGPoint(x: rect.maxX - rect.width * 0.17, y: rect.minY + rect.height * 0.2),
                        CGPoint(x: rect.minX + rect.width * 0.17, y: rect.maxY - rect.height * 0.2),
                        CGPoint(x: rect.maxX - rect.width * 0.17, y: rect.maxY - rect.height * 0.2),
                        CGPoint(x: rect.midX, y: rect.midY),
                    ][i]
                    VStack(spacing: 1) {
                        Text(String(format: "%.2f", v))
                            .font(.system(.callout, design: .rounded).monospacedDigit().bold())
                        if i < 4 && result.elongation.count == 4 {
                            Text(String(format: LS("elong. %.2f"), result.elongation[i]))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(Color(hue: 0.33 * (1 - t), saturation: 0.75, brightness: 0.8).opacity(0.35),
                                in: RoundedRectangle(cornerRadius: 5))
                    .position(pos)
                }
                Text(String(format: LS("tilt %.0f %%"), result.tilt * 100))
                    .font(.caption.bold())
                    .position(x: rect.midX, y: rect.minY + 12)
            }
        }
    }
}
