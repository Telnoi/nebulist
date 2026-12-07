// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation

// MARK: - FITS header hints

struct SolveHints {
    var ra: Double?       // degrees
    var dec: Double?      // degrees
    var scale: Double?    // arcsec per pixel

    static func from(header: [String]) -> SolveHints {
        func value(_ key: String) -> Double? {
            for card in header where card.count >= 10 {
                let k = card.prefix(8).trimmingCharacters(in: .whitespaces)
                guard k == key, card.dropFirst(8).hasPrefix("=") else { continue }
                var v = String(card.dropFirst(10))
                if let slash = v.firstIndex(of: "/") { v = String(v[..<slash]) }
                v = v.trimmingCharacters(in: CharacterSet(charactersIn: " '"))
                if let d = Double(v) { return d }
                // Sexagesimal (HH MM SS / DD MM SS)
                let parts = v.split(whereSeparator: { $0 == " " || $0 == ":" }).compactMap { Double($0) }
                if parts.count == 3 {
                    let sign: Double = v.hasPrefix("-") ? -1 : 1
                    return sign * (abs(parts[0]) + parts[1] / 60 + parts[2] / 3600)
                }
            }
            return nil
        }
        var h = SolveHints()
        h.ra = value("RA") ?? value("CRVAL1") ?? value("OBJCTRA").map { $0 * 15 }
        h.dec = value("DEC") ?? value("CRVAL2") ?? value("OBJCTDEC")
        if let pix = value("XPIXSZ") ?? value("PIXSIZE1"), let fl = value("FOCALLEN"), fl > 0, pix > 0 {
            h.scale = 206.264806 * pix / fl
        }
        return h
    }
}

// MARK: - Gaia DR3 (ESA archive TAP)

struct GaiaStar {
    var id: Int64
    var ra: Double
    var dec: Double
    var g: Double
    var bpRp: Double?
    /// Gaia BP/RP sampled mean spectrum, W·m⁻²·nm⁻¹ from 336 nm in 2 nm steps (local DR3/SP databases only).
    var spectrum: [Float]? = nil
}

enum Gaia {
    /// A TAP service that serves Gaia DR3, with its own table and column names.
    struct Provider {
        var name: String
        var url: URL
        var table: String
        var id: String, ra: String, dec: String, g: String, bpRp: String
    }

    static let providers: [Provider] = [
        Provider(name: LS("ESA Gaia archive"), url: URL(string: "https://gea.esac.esa.int/tap-server/tap/sync")!,
                 table: "gaiadr3.gaia_source", id: "source_id", ra: "ra", dec: "dec", g: "phot_g_mean_mag", bpRp: "bp_rp"),
        Provider(name: LS("CDS VizieR (Gaia DR3, I/355)"), url: URL(string: "https://tapvizier.cds.unistra.fr/TAPVizieR/tap/sync")!,
                 table: "\"I/355/gaiadr3\"", id: "Source", ra: "RA_ICRS", dec: "DE_ICRS", g: "Gmag", bpRp: "\"BP-RP\""),
        Provider(name: LS("GAVO Data Center (Gaia DR3 lite)"), url: URL(string: "https://dc.g-vo.org/tap/sync")!,
                 table: "gaia.dr3lite", id: "source_id", ra: "ra", dec: "dec", g: "phot_g_mean_mag",
                 bpRp: "phot_bp_mean_mag - phot_rp_mean_mag"),
    ]

    static func formEncode(_ s: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    struct HTTPError: LocalizedError {
        var code: Int
        var retryAfter: Double?
        var body: String
        var errorDescription: String? { "HTTP \(code): \(body.prefix(160))" }
    }

    /// Runs a synchronous ADQL query; returns the raw CSV text.
    static func post(_ adql: String, to url: URL, maxRows: Int) async throws -> String {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 90
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("Nebulist/1.0 (macOS; plate solving and color calibration)", forHTTPHeaderField: "User-Agent")
        let params: [(String, String)] = [("REQUEST", "doQuery"), ("LANG", "ADQL"), ("FORMAT", "csv"),
                                          ("RESPONSEFORMAT", "csv"), ("MAXREC", String(maxRows)), ("QUERY", adql)]
        req.httpBody = params.map { "\($0.0)=\(formEncode($0.1))" }.joined(separator: "&").data(using: .utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let text = String(decoding: data, as: UTF8.self)
        guard let http = resp as? HTTPURLResponse else { throw HTTPError(code: 0, retryAfter: nil, body: text) }
        guard http.statusCode == 200 else {
            let ra = (http.value(forHTTPHeaderField: "Retry-After")).flatMap { Double($0) }
            throw HTTPError(code: http.statusCode, retryAfter: ra, body: text)
        }
        return text
    }

    static func parseCSV(_ text: String) -> [[String: String]] {
        var lines = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).map(String.init)
        guard !lines.isEmpty else { return [] }
        let header = lines.removeFirst().split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")) }
        return lines.map { line in
            let cols = line.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")) }
            var row: [String: String] = [:]
            for (i, key) in header.enumerated() where i < cols.count { row[key] = cols[i] }
            return row
        }
    }

    /// On-disk cache so repeated runs do not hit the archives again.
    static func cacheURL(_ key: String) -> URL {
        var h: UInt64 = 1469598103934665603
        for b in key.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DracoSHO/Gaia", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(String(h, radix: 16) + ".csv")
    }

    /// Cone search in Gaia DR3, brightest first. Tries the ESA archive (with retries), then CDS VizieR.
    static func cone(ra: Double, dec: Double, radius: Double, maxMag: Double, top: Int,
                     log: ((String) -> Void)? = nil) async throws -> [GaiaStar] {
        // Local PixInsight Gaia databases first.
        do {
            if let local = try GaiaLocal.cone(ra: ra, dec: dec, radius: radius, maxMag: maxMag, top: top) {
                if !local.isEmpty {
                    log?("Gaia DR3: \(local.count) stars from the local database\(GaiaLocal.hasSpectra ? " (with BP/RP spectra)" : "").")
                    return local
                }
                log?("The local Gaia database has no stars here; asking the online services…")
            }
        } catch {
            log?("Local Gaia database: \(error.localizedDescription); asking the online services…")
        }
        let key = String(format: "cone %.5f %.5f %.4f %.2f %d", ra, dec, radius, maxMag, top)
        let cache = cacheURL(key)
        if let text = try? String(contentsOf: cache, encoding: .utf8), let stars = decode(text) {
            return stars
        }
        var lastError: Error?
        var failures: [String] = []
        for p in providers {
            lastError = nil
            let q = "SELECT TOP \(top) \(p.id) AS sid, \(p.ra) AS ra_deg, \(p.dec) AS dec_deg, \(p.g) AS gmag, \(p.bpRp) AS bprp " +
                "FROM \(p.table) WHERE 1 = CONTAINS(POINT('ICRS', \(p.ra), \(p.dec)), CIRCLE('ICRS', \(ra), \(dec), \(radius))) " +
                "AND \(p.g) < \(maxMag) ORDER BY \(p.g) ASC"
            for attempt in 0..<3 {
                do {
                    let text = try await post(q, to: p.url, maxRows: top)
                    guard let stars = decode(text) else {
                        throw HTTPError(code: 200, retryAfter: nil, body: LS("Unexpected answer: ") + String(text.prefix(120)))
                    }
                    try? ("sid,ra_deg,dec_deg,gmag,bprp\n" + encode(stars)).write(to: cache, atomically: true, encoding: .utf8)
                    return stars
                } catch let e as HTTPError where e.code == 429 || e.code >= 500 {
                    lastError = e
                    let wait = min(20, e.retryAfter ?? Double(3 * (attempt + 1)))
                    log?("\(p.name) is busy (HTTP \(e.code)); retrying in \(Int(wait)) s…")
                    try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                } catch {
                    lastError = error
                    break
                }
            }
            let reason = lastError?.localizedDescription ?? "unknown"
            failures.append("\(p.name): \(reason.prefix(120))")
            log?("\(p.name) failed (\(reason.prefix(160))); trying the next Gaia service…")
        }
        throw ImageFileError.unsupported(LS("No Gaia service answered. ") + failures.joined(separator: " · "))
    }

    static func decode(_ text: String) -> [GaiaStar]? {
        let firstLine = text.prefix { $0 != "\n" && $0 != "\r" }
        guard firstLine.contains("ra_deg") else { return nil }
        return parseCSV(text).compactMap { r in
            guard let ra = r["ra_deg"].flatMap({ Double($0) }),
                  let dec = r["dec_deg"].flatMap({ Double($0) }),
                  let g = r["gmag"].flatMap({ Double($0) }) else { return nil }
            return GaiaStar(id: r["sid"].flatMap { Int64($0) } ?? 0, ra: ra, dec: dec, g: g,
                            bpRp: r["bprp"].flatMap { Double($0) })
        }
    }

    static func encode(_ stars: [GaiaStar]) -> String {
        stars.map { s in
            "\(s.id),\(s.ra),\(s.dec),\(s.g),\(s.bpRp.map { String($0) } ?? "")"
        }.joined(separator: "\n")
    }
}

// MARK: - Geometry helpers

struct Pt {
    var x: Double
    var y: Double
}

/// Gnomonic (tangent-plane) projection, in arcseconds; ξ toward east, η toward north.
enum Tangent {
    static let arcsec = 206_264.806

    static func project(ra: Double, dec: Double, ra0: Double, dec0: Double) -> Pt? {
        let r = ra * .pi / 180, d = dec * .pi / 180, r0 = ra0 * .pi / 180, d0 = dec0 * .pi / 180
        let cosc = sin(d0) * sin(d) + cos(d0) * cos(d) * cos(r - r0)
        guard cosc > 0.2 else { return nil }
        let xi = cos(d) * sin(r - r0) / cosc
        let eta = (cos(d0) * sin(d) - sin(d0) * cos(d) * cos(r - r0)) / cosc
        return Pt(x: xi * arcsec, y: eta * arcsec)
    }

    static func deproject(_ p: Pt, ra0: Double, dec0: Double) -> (ra: Double, dec: Double) {
        let xi = p.x / arcsec, eta = p.y / arcsec
        let r0 = ra0 * .pi / 180, d0 = dec0 * .pi / 180
        let rho = (xi * xi + eta * eta).squareRoot()
        if rho < 1e-12 { return (ra0, dec0) }
        let c = atan(rho)
        let dec = asin(cos(c) * sin(d0) + eta * sin(c) * cos(d0) / rho)
        let ra = r0 + atan2(xi * sin(c), rho * cos(d0) * cos(c) - eta * sin(d0) * sin(c))
        var raDeg = ra * 180 / .pi
        raDeg = raDeg.truncatingRemainder(dividingBy: 360)
        if raDeg < 0 { raDeg += 360 }
        return (raDeg, dec * 180 / .pi)
    }
}

/// x = c0 + c1 ξ + c2 η, y = d0 + d1 ξ + d2 η (pixels from arcseconds).
struct Affine {
    var c: (Double, Double, Double)
    var d: (Double, Double, Double)

    func apply(_ p: Pt) -> Pt {
        Pt(x: c.0 + c.1 * p.x + c.2 * p.y, y: d.0 + d.1 * p.x + d.2 * p.y)
    }

    var det: Double { c.1 * d.2 - c.2 * d.1 }

    /// The inverse transform.
    var inverted: Affine {
        let dt = det
        let a = d.2 / dt, b = -c.2 / dt, e = -d.1 / dt, f = c.1 / dt
        return Affine(c: (-(a * c.0 + b * d.0), a, b), d: (-(e * c.0 + f * d.0), e, f))
    }

    func inverse(_ q: Pt) -> Pt {
        let x = q.x - c.0, y = q.y - d.0
        let dt = det
        return Pt(x: (d.2 * x - c.2 * y) / dt, y: (-d.1 * x + c.1 * y) / dt)
    }

    /// Least-squares fit from pairs (catalog ξη → image xy).
    static func fit(_ pairs: [(Pt, Pt)]) -> Affine? {
        guard pairs.count >= 3 else { return nil }
        var m = [[Double]](repeating: [Double](repeating: 0, count: 3), count: 3)
        var bx = [Double](repeating: 0, count: 3), by = [Double](repeating: 0, count: 3)
        for (s, t) in pairs {
            let v = [1, s.x, s.y]
            for i in 0..<3 {
                for j in 0..<3 { m[i][j] += v[i] * v[j] }
                bx[i] += v[i] * t.x
                by[i] += v[i] * t.y
            }
        }
        guard let cx = solve3(m, bx), let cy = solve3(m, by) else { return nil }
        return Affine(c: (cx[0], cx[1], cx[2]), d: (cy[0], cy[1], cy[2]))
    }

    static func solve3(_ m: [[Double]], _ b: [Double]) -> [Double]? {
        func det3(_ a: [[Double]]) -> Double {
            a[0][0] * (a[1][1] * a[2][2] - a[1][2] * a[2][1])
                - a[0][1] * (a[1][0] * a[2][2] - a[1][2] * a[2][0])
                + a[0][2] * (a[1][0] * a[2][1] - a[1][1] * a[2][0])
        }
        let d = det3(m)
        guard abs(d) > 1e-18 else { return nil }
        var out = [Double](repeating: 0, count: 3)
        for k in 0..<3 {
            var a = m
            for i in 0..<3 { a[i][k] = b[i] }
            out[k] = det3(a) / d
        }
        return out
    }
}

// MARK: - Plate solving

struct DetectedStar {
    var x: Double
    var y: Double
    var flux: Double
}

struct PlateSolution {
    var ra0: Double
    var dec0: Double
    var affine: Affine
    var matched: Int
    var rms: Double
    var centerRA: Double
    var centerDec: Double
    var scale: Double        // arcsec / pixel
    var rotation: Double     // degrees, angle of north from image "up", counter-clockwise
    var flipped: Bool

    func pixel(ra: Double, dec: Double) -> Pt? {
        Tangent.project(ra: ra, dec: dec, ra0: ra0, dec0: dec0).map { affine.apply($0) }
    }

    var summary: String {
        let raH = centerRA / 15
        let h = Int(raH), m = Int((raH - Double(h)) * 60), s = ((raH - Double(h)) * 60 - Double(m)) * 60
        let sign = centerDec < 0 ? "-" : "+"
        let ad = abs(centerDec)
        let dd = Int(ad), dm = Int((ad - Double(dd)) * 60), ds = ((ad - Double(dd)) * 60 - Double(dm)) * 60
        return String(format: LS("RA %02dh%02dm%04.1fs, Dec %@%02d°%02d′%02.0f″, %.3f″/px, rotation %.1f°%@, %d stars matched (rms %.2f px)"),
                      h, m, s, sign, dd, dm, ds, scale, rotation, flipped ? " (mirrored)" : "", matched, rms)
    }
}

enum PlateSolver {
    /// Finds stars: local maxima well above the noise, centroided in a 7×7 box.
    static func detect(_ L: [Float], width w: Int, height h: Int, maxStars: Int, sigmas: Float = 12) -> [DetectedStar] {
        let sorted = Filters.sortedSample(L)
        let med = Filters.quantile(sorted, 0.5)
        var dev = sorted.map { abs($0 - med) }
        dev.sort()
        let sigma = max(1.4826 * Filters.quantile(dev, 0.5), 1e-7)
        let thr = med + sigmas * sigma
        let margin = 12
        var found: [DetectedStar] = []
        guard w > 2 * margin, h > 2 * margin else { return [] }
        L.withUnsafeBufferPointer { b in
            guard let p = b.baseAddress else { return }
            for y in margin..<(h - margin) {
                let row = y * w
                for x in margin..<(w - margin) {
                    let v = p[row + x]
                    if v <= thr { continue }
                    if v < p[row + x - 1] || v <= p[row + x + 1] || v < p[row - w + x] || v <= p[row + w + x]
                        || v < p[row - w + x - 1] || v < p[row - w + x + 1] || v <= p[row + w + x - 1] || v <= p[row + w + x + 1] {
                        continue
                    }
                    var sum: Double = 0, sx: Double = 0, sy: Double = 0
                    for dy in -3...3 {
                        for dx in -3...3 {
                            let q = Double(max(0, p[row + dy * w + x + dx] - med))
                            sum += q; sx += q * Double(x + dx); sy += q * Double(y + dy)
                        }
                    }
                    if sum > 0 { found.append(DetectedStar(x: sx / sum, y: sy / sum, flux: sum)) }
                }
            }
        }
        found.sort { $0.flux > $1.flux }
        var out: [DetectedStar] = []
        // Grid of 5-px cells for quick duplicate checks.
        var cells: [Int: [Int]] = [:]
        let cw = w / 5 + 2
        for s in found {
            let cx = Int(s.x / 5), cy = Int(s.y / 5)
            var dup = false
            check: for yy in (cy - 1)...(cy + 1) {
                for xx in (cx - 1)...(cx + 1) {
                    for k in cells[yy * cw + xx] ?? [] where abs(out[k].x - s.x) < 5 && abs(out[k].y - s.y) < 5 {
                        dup = true
                        break check
                    }
                }
            }
            if dup { continue }
            cells[cy * cw + cx, default: []].append(out.count)
            out.append(s)
            if out.count >= maxStars { break }
        }
        return out
    }

    struct Tri {
        var v: (Int, Int, Int)   // vertices opposite the longest, middle and shortest side
        var r1: Double           // middle / longest
        var r2: Double           // shortest / longest
        var size: Double
    }

    static func triangles(_ pts: [Pt], neighbors k: Int) -> [Tri] {
        var seen = Set<Int>()
        var out: [Tri] = []
        let n = pts.count
        func dist(_ a: Int, _ b: Int) -> Double { hypot(pts[a].x - pts[b].x, pts[a].y - pts[b].y) }
        for i in 0..<n {
            let near = (0..<n).filter { $0 != i }.sorted { dist(i, $0) < dist(i, $1) }.prefix(k)
            let nb = Array(near)
            for a in 0..<nb.count {
                for b in (a + 1)..<nb.count {
                    let tri = [i, nb[a], nb[b]].sorted()
                    let key = (tri[0] * n + tri[1]) * n + tri[2]
                    if seen.contains(key) { continue }
                    seen.insert(key)
                    // side opposite each vertex
                    var sides = [(dist(tri[1], tri[2]), tri[0]), (dist(tri[0], tri[2]), tri[1]), (dist(tri[0], tri[1]), tri[2])]
                    sides.sort { $0.0 > $1.0 }
                    let Lg = sides[0].0
                    guard Lg > 0 else { continue }
                    let r1 = sides[1].0 / Lg, r2 = sides[2].0 / Lg
                    if r2 < 0.12 || (r1 > 0.98 && r2 > 0.98) { continue }
                    out.append(Tri(v: (sides[0].1, sides[1].1, sides[2].1), r1: r1, r2: r2, size: Lg))
                }
            }
        }
        return out
    }

    /// Similarity transform (optionally mirrored) from catalog to image, least squares.
    static func similarity(_ src: [Pt], _ dst: [Pt], flip: Bool) -> (Affine, Double) {
        let s = src.map { Pt(x: $0.x, y: flip ? -$0.y : $0.y) }
        let n = Double(s.count)
        let sx = s.map(\.x).reduce(0, +) / n, sy = s.map(\.y).reduce(0, +) / n
        let tx = dst.map(\.x).reduce(0, +) / n, ty = dst.map(\.y).reduce(0, +) / n
        var num = Pt(x: 0, y: 0)
        var den: Double = 0
        for (p, q) in zip(s, dst) {
            let a = Pt(x: p.x - sx, y: p.y - sy), b = Pt(x: q.x - tx, y: q.y - ty)
            // b * conj(a)
            num.x += b.x * a.x + b.y * a.y
            num.y += b.y * a.x - b.x * a.y
            den += a.x * a.x + a.y * a.y
        }
        let ar = den > 0 ? num.x / den : 0, ai = den > 0 ? num.y / den : 0
        let f: Double = flip ? -1 : 1
        // x = ar ξ − ai (f η) + bx ; y = ai ξ + ar (f η) + by
        let bx = tx - (ar * sx - ai * sy), by = ty - (ai * sx + ar * sy)
        let aff = Affine(c: (bx, ar, -ai * f), d: (by, ai, ar * f))
        var err: Double = 0
        for (p, q) in zip(src, dst) {
            let m = aff.apply(p)
            err += (m.x - q.x) * (m.x - q.x) + (m.y - q.y) * (m.y - q.y)
        }
        return (aff, (err / n).squareRoot())
    }

    static func matches(_ aff: Affine, catalog: [Pt], image: [DetectedStar], tolerance: Double,
                        width: Int, height: Int) -> [(Int, Int)] {
        var pairs: [(Int, Int)] = []
        var used = Set<Int>()
        for (ci, c) in catalog.enumerated() {
            let p = aff.apply(c)
            if p.x < 0 || p.y < 0 || p.x >= Double(width) || p.y >= Double(height) { continue }
            var best = -1
            var bestD = tolerance
            for (ii, s) in image.enumerated() where !used.contains(ii) {
                let d = hypot(s.x - p.x, s.y - p.y)
                if d < bestD { bestD = d; best = ii }
            }
            if best >= 0 {
                used.insert(best)
                pairs.append((ci, best))
            }
        }
        return pairs
    }

    /// Solves with the header position as a starting point; rotation, mirroring and offset are free,
    /// the scale may be off by ±30 %.
    static func solve(image: AstroImage, hints: SolveHints, log: @escaping (String) -> Void) async throws -> PlateSolution {
        guard let ra0 = hints.ra, let dec0 = hints.dec else {
            throw ImageFileError.unsupported(LS("The FITS header has no RA/DEC, so there is no starting point for the search."))
        }
        let w = image.width, h = image.height, n = image.planeSize
        // Luminance of the star layer
        var L = [Float](repeating: 0, count: n)
        for c in 0..<min(3, image.channels) {
            for i in 0..<n { L[i] += image.pixels[c * n + i] }
        }
        let detected = detect(L, width: w, height: h, maxStars: 150)
        guard detected.count >= 8 else { throw ImageFileError.unsupported(LS("Only {0} stars found in the image.", detected.count)) }
        let scaleHint = hints.scale
        let fovDeg = Double(max(w, h)) * (scaleHint ?? 2.0) / 3600
        let radius = min(5, max(1.0, fovDeg * 1.2))
        // About as many catalog stars per square degree as detected in the image, times the search area.
        let fovArea = Double(w * h) * pow((scaleHint ?? 2.0) / 3600, 2)
        let searchArea = Double.pi * radius * radius
        let top = Int(min(1200, max(120, 45 * searchArea / max(fovArea, 0.01))))
        log(String(format: LS("Plate solve: %d stars detected, querying Gaia DR3 within %.1f° of RA %.3f Dec %.3f…"),
                   detected.count, radius, ra0, dec0))
        let gaia = try await Gaia.cone(ra: ra0, dec: dec0, radius: radius, maxMag: 15, top: top, log: log)
        guard gaia.count >= 10 else { throw ImageFileError.unsupported(LS("Gaia returned only {0} stars.", gaia.count)) }
        let cat: [Pt] = gaia.compactMap { Tangent.project(ra: $0.ra, dec: $0.dec, ra0: ra0, dec0: dec0) }
        let imgTop = Array(detected.prefix(45))
        let imgPts = imgTop.map { Pt(x: $0.x, y: $0.y) }
        let imgTris = triangles(imgPts, neighbors: 6).filter { $0.size > 25 }
        let catTris = triangles(cat, neighbors: 6).sorted { $0.r1 < $1.r1 }
        let r1s = catTris.map(\.r1)
        let tol = 0.008
        var best: (Affine, Int)? = nil
        func lower(_ v: Double) -> Int {
            var lo = 0, hi = r1s.count
            while lo < hi { let mid = (lo + hi) / 2; if r1s[mid] < v { lo = mid + 1 } else { hi = mid } }
            return lo
        }
        search: for t in imgTris {
            var j = lower(t.r1 - tol)
            while j < catTris.count && catTris[j].r1 <= t.r1 + tol {
                let c = catTris[j]
                j += 1
                if abs(c.r2 - t.r2) > tol { continue }
                let src = [cat[c.v.0], cat[c.v.1], cat[c.v.2]]
                let dst = [imgPts[t.v.0], imgPts[t.v.1], imgPts[t.v.2]]
                for flip in [false, true] {
                    let (aff, rms) = similarity(src, dst, flip: flip)
                    if rms > max(1.5, 0.02 * t.size) { continue }
                    let pxPerArcsec = abs(aff.det).squareRoot()
                    guard pxPerArcsec > 0 else { continue }
                    if let s0 = scaleHint {
                        let s = 1 / pxPerArcsec
                        if s < 0.7 * s0 || s > 1.4 * s0 { continue }
                    }
                    let m = matches(aff, catalog: cat, image: imgTop, tolerance: 4, width: w, height: h).count
                    if m > (best?.1 ?? 0) { best = (aff, m) }
                    if m >= 20 { break search }
                }
            }
        }
        guard let start = best, start.1 >= 6 else {
            throw ImageFileError.unsupported(LS("No consistent star pattern found near the header position."))
        }
        // Refine with an affine fit over all detected stars.
        var aff = start.0
        var pairs: [(Int, Int)] = []
        for tolerance in [4.0, 2.5, 2.0] {
            pairs = matches(aff, catalog: cat, image: detected, tolerance: tolerance, width: w, height: h)
            let fitPairs = pairs.map { (cat[$0.0], Pt(x: detected[$0.1].x, y: detected[$0.1].y)) }
            if let a = Affine.fit(fitPairs) { aff = a }
        }
        var err: Double = 0
        for (ci, ii) in pairs {
            let p = aff.apply(cat[ci])
            err += pow(p.x - detected[ii].x, 2) + pow(p.y - detected[ii].y, 2)
        }
        let rms = pairs.isEmpty ? 0 : (err / Double(pairs.count)).squareRoot()
        let center = Tangent.deproject(aff.inverse(Pt(x: Double(w) / 2, y: Double(h) / 2)), ra0: ra0, dec0: dec0)
        let scale = 1 / abs(aff.det).squareRoot()
        // Direction of north (η increasing) in the image; image y grows downward.
        let north = Pt(x: aff.c.2, y: aff.d.2)
        let rotation = atan2(north.x, -north.y) * 180 / .pi
        return PlateSolution(ra0: ra0, dec0: dec0, affine: aff, matched: pairs.count, rms: rms,
                             centerRA: center.ra, centerDec: center.dec, scale: scale, rotation: rotation,
                             flipped: aff.det > 0)
    }
}

// MARK: - Spectrophotometric color calibration (narrowband, Gaia DR3)

enum WhiteReference: String, CaseIterable, Identifiable, Codable {
    case averageGalaxy = "Average galaxy (≈4500 K)"
    case g2v = "G2V star (5780 K)"
    case fieldAverage = "Average star in the field (no Gaia)"
    var id: String { rawValue }

    /// For the closed menu button (the menu lists the full names).
    var short: String {
        switch self {
        case .averageGalaxy: return LS("Average galaxy")
        case .g2v: return "G2V star"
        case .fieldAverage: return LS("Field average")
        }
    }

    var temperature: Double? {
        switch self {
        case .averageGalaxy: return 4500
        case .g2v: return 5780
        case .fieldAverage: return nil
        }
    }
}

struct StarCalibration {
    /// True ratio = k × measured ratio, for SII/Hα and OIII/Hα.
    var kS: Double
    var kO: Double
    var stars: Int
}

enum SPCC {
    /// Draco SHO edition duo-band filters: 13 nm bandpass at SII 671.6, Hα 656.3 and OIII 500.7 nm.
    static let bandwidth = 13.0
    static let centerS = 671.6, centerH = 656.3, centerO = 500.7

    /// Photon flux of a blackbody through a top-hat filter (relative units).
    static func bandFlux(_ T: Double, center: Double, width: Double = bandwidth) -> Double {
        let hcOverK = 1.438_776_9e7  // nm·K
        var sum: Double = 0
        let steps = 26
        for i in 0..<steps {
            let l = center - width / 2 + width * (Double(i) + 0.5) / Double(steps)
            // photons ∝ λ · B_λ ∝ λ^-4 / (e^{hc/λkT} − 1)
            sum += pow(l, -4) / (exp(hcOverK / (l * T)) - 1)
        }
        return sum * width / Double(steps)
    }

    /// Photon flux of a Gaia sampled spectrum through a top-hat filter (relative units).
    static func bandFlux(spectrum s: [Float], center: Double, width: Double = bandwidth) -> Double {
        let start = Double(GaiaLocal.spectrumStart), step = Double(GaiaLocal.spectrumStep)
        var sum: Double = 0
        let steps = 26
        for i in 0..<steps {
            let l = center - width / 2 + width * (Double(i) + 0.5) / Double(steps)
            let p = (l - start) / step
            let k = Int(p)
            guard k >= 0, k + 1 < s.count else { continue }
            let f = Double(s[k]) + (Double(s[k + 1]) - Double(s[k])) * (p - Double(k))
            sum += max(0, f) * l   // photons ∝ λ·F_λ
        }
        return sum * width / Double(steps)
    }

    /// Color temperature from the observed Gaia BP − RP (Mucciarelli & Bellazzini 2020, dwarfs).
    static func temperature(bpRp: Double) -> Double {
        let c = min(3.0, max(-0.2, bpRp))
        let theta = 0.4929 + 0.5092 * c - 0.0353 * c * c
        return min(40_000, max(2500, 5040 / max(0.1, theta)))
    }

    /// Channel factors so that the white reference comes out neutral: S′ = S·fS, O′ = O·fO.
    static func factors(_ cal: StarCalibration, white T: Double) -> (Float, Float) {
        let eS = bandFlux(T, center: centerS), eH = bandFlux(T, center: centerH), eO = bandFlux(T, center: centerO)
        return (Float(cal.kS * eH / eS), Float(cal.kO * eH / eO))
    }

    /// A filter band (centre and width in nm).
    struct Band { var center: Double; var width: Double }

    /// The Draco SHO duo-band lines.
    static let dracoBands = [Band(center: centerS, width: bandwidth), Band(center: centerH, width: bandwidth),
                             Band(center: centerO, width: bandwidth)]

    /// A one-shot colour camera (Sony IMX type) behind a UV/IR-cut filter, approximated by top-hat bands:
    /// blue 400–500, green 490–580, red 590–690 nm.
    static let colourCameraBands = [Band(center: 640, width: 100), Band(center: 535, width: 90), Band(center: 450, width: 100)]

    /// Channel factors so that a white reference of temperature T comes out neutral (channel 1 unchanged).
    static func factors(_ cal: StarCalibration, white T: Double, bands b: [Band]) -> (Float, Float) {
        let e0 = bandFlux(T, center: b[0].center, width: b[0].width)
        let e1 = bandFlux(T, center: b[1].center, width: b[1].width)
        let e2 = bandFlux(T, center: b[2].center, width: b[2].width)
        return (Float(cal.kS * e1 / e0), Float(cal.kO * e1 / e2))
    }

    /// Aperture photometry of Gaia stars in the linear S, H, O star images.
    static func calibrate(lines: AstroImage, solution: PlateSolution, bands: [Band] = dracoBands,
                          log: @escaping (String) -> Void) async throws -> StarCalibration {
        let w = lines.width, h = lines.height, n = lines.planeSize
        let halfDiag = Double(max(w, h)) * solution.scale / 3600 * 0.75
        let stars = try await Gaia.cone(ra: solution.centerRA, dec: solution.centerDec, radius: halfDiag,
                                        maxMag: 14.5, top: 3000, log: log)
        var pos: [(Pt, GaiaStar)] = []
        for s in stars {
            guard s.bpRp != nil || s.spectrum != nil, let p = solution.pixel(ra: s.ra, dec: s.dec),
                  p.x > 20, p.y > 20, p.x < Double(w - 20), p.y < Double(h - 20) else { continue }
            pos.append((p, s))
        }
        var ratiosS: [Double] = [], ratiosO: [Double] = []
        var usedSpectra = 0
        let px = lines.pixels
        let r = 6, r0 = 10, r1 = 15
        for (k, (p, star)) in pos.enumerated() {
            // Skip crowded stars (another catalog star within 10 px).
            var crowded = false
            for (j, (q, _)) in pos.enumerated() where j != k {
                if abs(q.x - p.x) < 10 && abs(q.y - p.y) < 10 { crowded = true; break }
            }
            if crowded { continue }
            let cx = Int(p.x.rounded()), cy = Int(p.y.rounded())
            var flux = [Double](repeating: 0, count: 3)
            var ok = true
            for c in 0..<3 {
                var ring: [Float] = []
                var sum: Double = 0, cnt = 0
                var peak: Float = 0
                for dy in -r1...r1 {
                    for dx in -r1...r1 {
                        let d2 = dx * dx + dy * dy
                        let v = px[c * n + (cy + dy) * w + cx + dx]
                        if d2 <= r * r {
                            sum += Double(v); cnt += 1; peak = max(peak, v)
                        } else if d2 >= r0 * r0 && d2 <= r1 * r1 {
                            ring.append(v)
                        }
                    }
                }
                ring.sort()
                let bg = ring.isEmpty ? 0 : Double(ring[ring.count / 2])
                flux[c] = sum - bg * Double(cnt)
                if peak > 0.8 || flux[c] <= 0 { ok = false }
            }
            guard ok else { continue }
            let eS: Double, eH: Double, eO: Double
            if let spec = star.spectrum {
                // Real Gaia BP/RP spectrum through the bands.
                eS = bandFlux(spectrum: spec, center: bands[0].center, width: bands[0].width)
                eH = bandFlux(spectrum: spec, center: bands[1].center, width: bands[1].width)
                eO = bandFlux(spectrum: spec, center: bands[2].center, width: bands[2].width)
                usedSpectra += 1
            } else if let bpRp = star.bpRp {
                let T = temperature(bpRp: bpRp)
                eS = bandFlux(T, center: bands[0].center, width: bands[0].width)
                eH = bandFlux(T, center: bands[1].center, width: bands[1].width)
                eO = bandFlux(T, center: bands[2].center, width: bands[2].width)
            } else {
                continue
            }
            guard eS > 0, eH > 0, eO > 0 else { continue }
            ratiosS.append((eS / eH) / (flux[0] / flux[1]))
            ratiosO.append((eO / eH) / (flux[2] / flux[1]))
        }
        guard ratiosS.count >= 5 else {
            throw ImageFileError.unsupported(LS("Only {0} usable Gaia stars for color calibration.", ratiosS.count))
        }
        ratiosS.sort(); ratiosO.sort()
        let cal = StarCalibration(kS: ratiosS[ratiosS.count / 2], kO: ratiosO[ratiosO.count / 2], stars: ratiosS.count)
        let bandText = bands.map { String(format: "%.0f±%.0f", $0.center, $0.width / 2) }.joined(separator: " / ")
        log(String(format: LS("SPCC: %d Gaia DR3 stars measured, %d with BP/RP spectra (bands %@ nm)."),
                   cal.stars, usedSpectra, bandText))
        return cal
    }
}
