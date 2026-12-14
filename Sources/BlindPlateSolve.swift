// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation

/// Gaia position catalogues in the published 1476 packed-record format.
enum BlindCatalogue {
    static let folderKey = "astapCatalogFolder" // Reuse the folder already selected for the database.
    static var folder: String {
        UserDefaults.standard.string(forKey: folderKey).flatMap { $0.isEmpty ? nil : $0 }
            ?? detect() ?? ""
    }

    static func detect() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let locations = ["/opt/astap", "/usr/local/share/astap", "/opt/homebrew/share/astap",
                         "/Applications/ASTAP.app/Contents/Resources", "/Applications/astap",
                         home + "/Library/Application Support/ASTAP", home + "/.config/astap",
                         home + "/Library/Application Support/SyQon AI/SyQon Studio/astrometry/catalogs",
                         home + "/Applications/ASTAP.app/Contents/Resources"]
        var partial: String?
        for location in locations {
            let count = tiles(in: location).count
            if count == 1476 { return location }
            if count != 0, partial == nil { partial = location }
        }
        return partial
    }

    static func tiles(in folder: String) -> [URL] {
        guard !folder.isEmpty,
              let urls = try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: folder),
                    includingPropertiesForKeys: [.fileSizeKey], options: .skipsHiddenFiles) else { return [] }
        let usable = urls.filter { url in
            url.pathExtension.lowercased() == "1476"
                && url.lastPathComponent.range(of: #"^[dDvV][0-9]+_[0-9]{4}\.1476$"#, options: .regularExpression) != nil
                && ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 110
        }
        let groups = Dictionary(grouping: usable) { $0.lastPathComponent.prefix(while: { $0 != "_" }).lowercased() }
        // Never mix tiles from different catalogues, which would duplicate stars.
        return groups.sorted {
            if $0.value.count != $1.value.count { return $0.value.count > $1.value.count }
            return $0.key.localizedStandardCompare($1.key) == .orderedAscending
        }.first?.value.sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []
    }

    struct Star {
        let ra: Double
        let dec: Double
        let magnitude: UInt8
    }

    /// The records are sorted by magnitude. A sentinel changes the high declination byte and magnitude.
    static func readTile(_ url: URL, limit: Int) throws -> [Star] {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        // Most records are stars. Read in blocks to avoid loading all the faint stars.
        guard let header = try file.read(upToCount: 110), header.count == 110,
              let size = header.last.map(Int.init), size == 5 || size == 6 else { return [] }
        var result: [Star] = []
        result.reserveCapacity(limit)
        var magnitude: UInt8 = 0
        var highDec: Int?
        while result.count < limit, let block = try file.read(upToCount: size * 1024), block.count >= size {
            block.withUnsafeBytes { bytes in
                let b = bytes.bindMemory(to: UInt8.self)
                for i in stride(from: 0, through: b.count - size, by: size) {
                    if b[i] == 255, b[i + 1] == 255, b[i + 2] == 255 {
                        highDec = (Int(b[i + 3]) - 128) << 16
                        magnitude = b[i + 4]
                    } else if let highDec {
                        let ra = Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16
                        let dec = highDec + Int(b[i + 3]) + (Int(b[i + 4]) << 8)
                        result.append(Star(ra: Double(ra) * (360 / 16_777_215.0),
                                           dec: Double(dec) * (90 / 8_388_607.0), magnitude: magnitude))
                        if result.count == limit { break }
                    }
                }
            }
        }
        return result
    }
}

enum BlindPlateSolver {
    /// A quad's six sorted pairwise distances, divided by the longest side.
    struct Quad {
        let vertices: [Int]  // the longest side's endpoints, then the two other vertices
        let ratios: [Double]
        let size: Double
    }

    private static let bucket = 0.018
    private static let tolerance = 0.011

    private struct Key: Hashable {
        let a: Int, b: Int, c: Int
        init(_ q: Quad) { self.init(Int(q.ratios[0] / bucket), Int(q.ratios[2] / bucket), Int(q.ratios[4] / bucket)) }
        init(_ a: Int, _ b: Int, _ c: Int) { self.a = a; self.b = b; self.c = c }
    }

    private static func quads(_ points: [Pt], anchors: Int, minSize: Double, maxSize: Double) -> [Quad] {
        let n = points.count
        guard n >= 6 else { return [] }
        var seen = Set<Int64>()
        var output: [Quad] = []
        for i in 0..<min(anchors, n) {
            var near: [(Int, Double)] = []
            let anchor = points[i]
            for j in points.indices where j != i {
                let x = points[j].x - anchor.x, y = points[j].y - anchor.y
                let d = x * x + y * y
                if d > maxSize * maxSize || (near.count == 6 && d >= near[5].1) { continue }
                let index = near.firstIndex { d < $0.1 } ?? near.count
                near.insert((j, d), at: index)
                if near.count > 6 { near.removeLast() }
            }
            guard near.count >= 3 else { continue }
            for a in 0..<(near.count - 2) {
                for b in (a + 1)..<(near.count - 1) {
                    for c in (b + 1)..<near.count {
                        let ids = [i, near[a].0, near[b].0, near[c].0].sorted()
                        let key = ids.reduce(Int64(0)) { $0 * Int64(n) + Int64($1) }
                        guard seen.insert(key).inserted else { continue }
                        var sides: [(length: Double, a: Int, b: Int)] = []
                        for x in 0..<3 {
                            for y in (x + 1)..<4 {
                                let u = points[ids[x]], v = points[ids[y]]
                                sides.append((hypot(u.x - v.x, u.y - v.y), ids[x], ids[y]))
                            }
                        }
                        sides.sort { $0.length < $1.length }
                        let end = sides[5], length = end.length
                        guard length >= minSize, length <= maxSize, sides[0].length > length * 0.12,
                              sides[4].length < length * 0.97 else { continue }
                        let other = ids.filter { $0 != end.a && $0 != end.b }
                        let u = points[end.a], v = points[end.b]
                        // Nearly collinear patterns are ambiguous and cannot constrain an affine fit.
                        let dx = v.x - u.x, dy = v.y - u.y
                        let area = other.map { idx -> Double in
                            let p = points[idx]
                            return abs(dx * (p.y - u.y) - dy * (p.x - u.x))
                        }.max() ?? 0
                        let height = area / length
                        if height < length * 0.12 { continue }
                        output.append(Quad(vertices: [end.a, end.b] + other,
                                           ratios: sides.prefix(5).map { $0.length / length }, size: length))
                    }
                }
            }
        }
        return output
    }

    private struct ImageGrid {
        let stars: [DetectedStar]
        let bins: [Int: [Int]]
        let columns: Int
        let width: Int, height: Int
        init(_ stars: [DetectedStar], width: Int, height: Int) {
            self.stars = stars
            self.width = width; self.height = height
            let columns = width / 8 + 3
            self.columns = columns
            var bins: [Int: [Int]] = [:]
            for (i, star) in stars.enumerated() {
                bins[Int(star.y / 8) * columns + Int(star.x / 8), default: []].append(i)
            }
            self.bins = bins
        }

        func nearest(_ p: Pt, tolerance: Double) -> Int? {
            guard p.x >= 0, p.y >= 0, p.x < Double(width), p.y < Double(height) else { return nil }
            let col = Int(p.x / 8), row = Int(p.y / 8)
            var found: Int?
            var best = tolerance * tolerance
            for y in (row - 1)...(row + 1) {
                for x in (col - 1)...(col + 1) {
                    for i in bins[y * columns + x] ?? [] {
                        let s = stars[i], dx = p.x - s.x, dy = p.y - s.y
                        let d = dx * dx + dy * dy
                        if d < best { best = d; found = i }
                    }
                }
            }
            return found
        }
    }

    static func solve(image: AstroImage, hints: SolveHints, log: @escaping @Sendable (String) -> Void) throws -> PlateSolution {
        let tiles = BlindCatalogue.tiles(in: BlindCatalogue.folder)
        guard !tiles.isEmpty else {
            throw ImageFileError.unsupported(LS("Choose a local .1476 star catalogue in Settings → Star catalogue."))
        }
        let w = image.width, h = image.height, n = image.planeSize
        var luminance = Array(repeating: Float(0), count: n)
        for channel in 0..<min(image.channels, 3) {
            for i in 0..<n { luminance[i] += image.pixels[channel * n + i] }
        }
        let stars = PlateSolver.detect(luminance, width: w, height: h, maxStars: 450, sigmas: 7)
        guard stars.count >= 10 else {
            throw ImageFileError.unsupported(LS("Only {0} stars found in the image.", stars.count))
        }
        log("Native plate solving with \(stars.count) image stars and \(tiles.count) catalogue tiles…")
        return try solve(stars: stars, width: w, height: h, tiles: tiles, hints: hints, log: log)
    }

    static func solve(stars: [DetectedStar], width: Int, height: Int, tiles: [URL], hints: SolveHints,
                      log: @escaping @Sendable (String) -> Void) throws -> PlateSolution {
        let grid = ImageGrid(stars, width: width, height: height)
        let imagePoints = stars.map { Pt(x: $0.x, y: $0.y) }
        let maxImageSide = Double(max(width, height))
        let tileCentres = tiles.compactMap { tile -> (URL, BlindCatalogue.Star)? in
            guard let brightest = (try? BlindCatalogue.readTile(tile, limit: 1))?.first else { return nil }
            return (tile, brightest)
        }
        let ordered: [(URL, BlindCatalogue.Star)]
        if let ra = hints.ra, let dec = hints.dec, ra.isFinite, dec.isFinite, abs(dec) <= 90 {
            ordered = tileCentres.map { ($0, proximity($0.1, ra: ra, dec: dec)) }
                .sorted { $0.1 > $1.1 }.map { $0.0 }
        } else {
            ordered = tileCentres
        }
        let tiers = [(16, 200), (35, 450), (75, 900), (160, 1600), (450, 2500)]
        let hasPointing = hints.ra.map(\.isFinite) == true && hints.dec.map { $0.isFinite && abs($0) <= 90 } == true
        let nearby = hasPointing ? ordered.prefix(12) : ordered.prefix(0)
        // Try denser patterns near the hint before spending a full-sky pass at each density.
        // If that fails, search every remaining tile at every density.
        for region in [nearby, ordered.dropFirst(nearby.count)] where !region.isEmpty {
            for (imageCount, catalogCount) in tiers {
                let frame = Array(imagePoints.prefix(imageCount))
                let imageQuads = quads(frame, anchors: imageCount, minSize: max(20, maxImageSide * 0.018), maxSize: maxImageSide * 0.7)
                let patterns = Dictionary(grouping: imageQuads, by: Key.init)
                if patterns.isEmpty { continue }
                let workers = min(10, max(1, ProcessInfo.processInfo.activeProcessorCount))
                let batchSize = region.count <= 12 ? 1 : workers * 2
                for start in stride(from: region.startIndex, to: region.endIndex, by: batchSize) {
                    try Task.checkCancellation()
                    let count = min(batchSize, region.endIndex - start)
                    var matches = [VerifiedTile?](repeating: nil, count: count)
                    matches.withUnsafeMutableBufferPointer { results in
                        DispatchQueue.concurrentPerform(iterations: min(workers, count)) { worker in
                            for offset in stride(from: worker, to: count, by: min(workers, count)) {
                                let (tile, anchor) = region[start + offset]
                                guard let source = try? BlindCatalogue.readTile(tile, limit: catalogCount),
                                      source.count >= 10 else { continue }
                                let points = source.compactMap {
                                    Tangent.project(ra: $0.ra, dec: $0.dec, ra0: anchor.ra, dec0: anchor.dec)
                                }
                                let result = try? match(points: points, image: imagePoints, patterns: patterns, grid: grid) { seed in
                                    try refine(seed, anchor: anchor, grid: grid, tiles: tileCentres)
                                }
                                if let result {
                                    results[offset] = VerifiedTile(tile: tile, solution: result.solution,
                                                                   stars: result.stars, rms: result.rms)
                                    break
                                }
                            }
                        }
                    }
                    try Task.checkCancellation()
                    if let result = matches.compactMap({ $0 }).first {
                        log("Native plate solver matched catalogue tile \(result.tile.lastPathComponent), \(result.stars) stars (rms \(String(format: "%.2f", result.rms)) px).")
                        return result.solution
                    }
                }
            }
        }
        throw ImageFileError.unsupported(LS("No verified match was found in the local star catalogue."))
    }

    private struct VerifiedTile {
        let tile: URL
        let solution: PlateSolution
        let stars: Int
        let rms: Double
    }

    /// Keep the four coordinates in value storage while testing vertex order and reflection.
    private struct QuadPoints {
        let x: SIMD4<Double>
        let y: SIMD4<Double>

        init(_ ids: [Int], in points: [Pt], swapEnds: Bool = false, swapOthers: Bool = false) {
            let a = points[ids[swapEnds ? 1 : 0]], b = points[ids[swapEnds ? 0 : 1]]
            let c = points[ids[swapOthers ? 3 : 2]], d = points[ids[swapOthers ? 2 : 3]]
            x = SIMD4(a.x, b.x, c.x, d.x)
            y = SIMD4(a.y, b.y, c.y, d.y)
        }

        private func total(_ v: SIMD4<Double>) -> Double { v[0] + v[1] + v[2] + v[3] }

        func fit(to dest: Self, flip: Bool, rmsLimit: Double) -> Affine? {
            let sign = flip ? -1.0 : 1.0
            let fy = y * sign
            let sx = total(x) / 4, sy = total(fy) / 4
            let tx = total(dest.x) / 4, ty = total(dest.y) / 4
            let ax = x - sx, ay = fy - sy
            let bx = dest.x - tx, by = dest.y - ty
            let denominator = total(ax * ax + ay * ay)
            guard denominator > 0 else { return nil }
            let ar = total(bx * ax + by * ay) / denominator
            let ai = total(by * ax - bx * ay) / denominator
            let ox = tx - (ar * sx - ai * sy), oy = ty - (ai * sx + ar * sy)
            let dx = (ox + ar * x - (ai * sign) * y) - dest.x
            let dy = (oy + ai * x + (ar * sign) * y) - dest.y
            guard total(dx * dx + dy * dy) < 4 * rmsLimit * rmsLimit else { return nil }
            return Affine(c: (ox, ar, -ai * sign), d: (oy, ai, ar * sign))
        }
    }

    private static func match(points: [Pt], image: [Pt], patterns: [Key: [Quad]], grid: ImageGrid,
                              confirm: (Match) throws -> (solution: PlateSolution, stars: Int, rms: Double)?) throws
        -> (solution: PlateSolution, stars: Int, rms: Double)? {
        for q in quads(points, anchors: points.count, minSize: 12, maxSize: 18_000) {
            let a = q.ratios[0], b = q.ratios[2], c = q.ratios[4]
            let source = QuadPoints(q.vertices, in: points)
            for i in Int((a - tolerance) / bucket)...Int((a + tolerance) / bucket) {
                for j in Int((b - tolerance) / bucket)...Int((b + tolerance) / bucket) {
                    for k in Int((c - tolerance) / bucket)...Int((c + tolerance) / bucket) {
                        guard let candidates = patterns[Key(i, j, k)] else { continue }
                        for target in candidates {
                            guard zip(q.ratios, target.ratios).allSatisfy({ abs($0 - $1) <= tolerance }) else { continue }
                            let scale = q.size / target.size
                            if scale < 0.05 || scale > 240 { continue }
                            let rmsLimit = max(2, min(5, target.size * 0.012))
                            for swapEnds in [false, true] {
                                for swapOthers in [false, true] {
                                    let dest = QuadPoints(target.vertices, in: image, swapEnds: swapEnds, swapOthers: swapOthers)
                                    for flip in [false, true] {
                                        guard let candidate = source.fit(to: dest, flip: flip, rmsLimit: rmsLimit) else { continue }
                                        if let seed = verify(candidate, points: points, grid: grid, minimumMatches: 6),
                                           let result = try confirm(seed) { return result }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        return nil
    }

    private struct Match {
        let affine: Affine
        let pairs: [(Pt, Pt)]

        var rms: Double {
            (pairs.reduce(0.0) { total, pair in
                let p = affine.apply(pair.0)
                let dx = p.x - pair.1.x, dy = p.y - pair.1.y
                return total + dx * dx + dy * dy
            } / Double(pairs.count)).squareRoot()
        }
    }

    private static func proximity(_ star: BlindCatalogue.Star, ra: Double, dec: Double) -> Double {
        let rad = Double.pi / 180
        let a = star.dec * rad, b = dec * rad
        return sin(a) * sin(b) + cos(a) * cos(b) * cos((star.ra - ra) * rad)
    }

    private static func refine(_ seed: Match, anchor: BlindCatalogue.Star, grid: ImageGrid,
                               tiles: [(URL, BlindCatalogue.Star)]) throws
        -> (solution: PlateSolution, stars: Int, rms: Double)? {
        let pixelCenter = Pt(x: Double(grid.width - 1) / 2, y: Double(grid.height - 1) / 2)
        let center = Tangent.deproject(seed.affine.inverse(pixelCenter), ra0: anchor.ra, dec0: anchor.dec)
        let radius = hypot(Double(grid.width), Double(grid.height)) / (7200 * abs(seed.affine.det).squareRoot())
        let oldPairs = seed.pairs.compactMap { (p, xy) -> (Pt, Pt)? in
            let sky = Tangent.deproject(p, ra0: anchor.ra, dec0: anchor.dec)
            return Tangent.project(ra: sky.ra, dec: sky.dec, ra0: center.ra, dec0: center.dec).map { ($0, xy) }
        }
        guard let recentred = Affine.fit(oldPairs), abs(recentred.det) > 1e-8 else { return nil }

        // Recheck the fit against the denser catalogue across the entire projected field.
        let tileLimit = cos(min(90, radius + 9) * .pi / 180)
        let starLimit = cos(min(90, radius * 1.15) * .pi / 180)
        var around: [Pt] = []
        for (url, star) in tiles where proximity(star, ra: center.ra, dec: center.dec) >= tileLimit {
            try Task.checkCancellation()
            let stars = (try? BlindCatalogue.readTile(url, limit: 4000)) ?? []
            for star in stars where proximity(star, ra: center.ra, dec: center.dec) >= starLimit {
                if let p = Tangent.project(ra: star.ra, dec: star.dec, ra0: center.ra, dec0: center.dec) {
                    around.append(p)
                }
            }
        }
        guard let result = verify(recentred, points: around, grid: grid, minimumMatches: 12),
              result.pairs.count >= max(12, grid.stars.count / 9, oldPairs.count),
              result.rms <= 1.65 else { return nil }
        let affine = result.affine
        let sky = Tangent.deproject(affine.inverse(pixelCenter), ra0: center.ra, dec0: center.dec)
        let sol = PlateSolution(ra0: center.ra, dec0: center.dec, affine: affine,
                                centerRA: sky.ra, centerDec: sky.dec,
                                scale: 1 / abs(affine.det).squareRoot(),
                                rotation: atan2(affine.c.2, -affine.d.2) * 180 / .pi, flipped: affine.det > 0)
        return (sol, result.pairs.count, result.rms)
    }

    private static func verify(_ initial: Affine, points: [Pt], grid: ImageGrid, minimumMatches: Int) -> Match? {
        var affine = initial
        var pairs: [(Pt, Pt)] = []
        for tolerance in [7.0, 4.0, 3.0] {
            var used = Set<Int>()
            var inside = 0
            pairs.removeAll(keepingCapacity: true)
            for p in points {
                let q = affine.apply(p)
                guard q.x >= 0, q.y >= 0, q.x < Double(grid.width), q.y < Double(grid.height) else { continue }
                inside += 1
                if let i = grid.nearest(q, tolerance: tolerance), used.insert(i).inserted {
                    let s = grid.stars[i]
                    pairs.append((p, Pt(x: s.x, y: s.y)))
                }
            }
            let chance = Double(inside) * Double(grid.stars.count) * .pi * tolerance * tolerance
                / (Double(grid.width) * Double(grid.height))
            let minimum = max(minimumMatches, Int(ceil(chance + 6 * chance.squareRoot() + 2)))
            guard pairs.count >= minimum, let fit = Affine.fit(pairs), abs(fit.det) > 1e-8 else { return nil }
            affine = fit
        }
        // Require independent matches spanning the frame so a tight asterism cannot pass on its own.
        let minX = pairs.map { $0.1.x }.min() ?? 0, maxX = pairs.map { $0.1.x }.max() ?? 0
        let minY = pairs.map { $0.1.y }.min() ?? 0, maxY = pairs.map { $0.1.y }.max() ?? 0
        guard maxX - minX > Double(grid.width) * 0.25, maxY - minY > Double(grid.height) * 0.25 else { return nil }
        return Match(affine: affine, pairs: pairs)
    }
}
