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

// MARK: - Reference gradient correction (in the manner of PixInsight's MultiscaleGradientCorrection)
//
// A gradient is what the image has at large scales and a gradient-free reference of the same sky does
// not. The method follows the idea of PixInsight's MultiscaleGradientCorrection (PixInsight 1.9, with
// the MARS survey), written from its published description, with public reference data instead of MARS:
//
// 1. The image is plate-solved, and a survey of the same field is fetched through CDS's hips2fits
//    service and placed on the image's pixels: the Digitized Sky Survey (DSS2; red plates for Hα, SII
//    and broadband red, blue plates for OIII and broadband blue, both for green; compared at 2′) or
//    Douglas Finkbeiner's full-sky Hα map (2003; 6′, Hα only).
// 2. Stars are taken out of the image (and of DSS2) and both are blurred to the comparison resolution,
//    so both show the same large-scale structures.
// 3. The image is fitted as  Σ aₖ · referenceₖ + smooth surface  (robustly: stars, satellites and edges
//    get little weight; every aₖ ≥ 0). The aₖ put the references on the image's brightness scale.
// 4. Image − Σ aₖ · referenceₖ is what the references do not have: smoothed at the gradient scale, it
//    is the gradient model, subtracted with the background level kept. A colour image is corrected plane
//    by plane, as light pollution has a colour of its own.
//
// Nebulosity the references show stays, however large and faint, which is where models made from the
// image alone take it for gradient. Lines without a reference use another method, or (Hα-guided) the
// corrected Hα line as their reference.

struct ReferenceBGParams: Codable, Equatable {
    /// Structures larger than this (arcminutes) that the reference does not have count as gradient.
    var gradientScale = 60.0
    /// The gradient scale set from the field and the reference (see `ReferenceGradient.autoScale`).
    var autoScale = true
    /// Degree of the smooth surface fitted with the reference (1 = tilted plane, 2 = curved, 3).
    var degree = 2
    /// What the lines without a reference get.
    var otherLines = OtherLines.graxpert
    /// What a line gets when the reference cannot be used (no plate solution, no download, or the survey
    /// does not match the image).
    var fallback = Fallback.graxpert
    /// The reference: the Digitized Sky Survey (red plates for Hα, SII and red, blue plates for OIII and
    /// blue, both for green), or Finkbeiner's Hα map (Hα only).
    var survey = Survey.automatic

    enum Survey: String, Codable, CaseIterable, Identifiable {
        case automatic, nsns, dss2, halpha
        var id: String { rawValue }
        var title: String {
            switch self {
            case .automatic: return LS("Automatic (best for each line)")
            case .nsns: return LS("NSNS (Hα, OIII, SII maps)")
            case .dss2: return LS("DSS2 (red and blue plates)")
            case .halpha: return LS("Finkbeiner Hα map")
            }
        }
    }

    enum OtherLines: String, Codable, CaseIterable, Identifiable {
        case graxpert, graxpertSampleFree, native, haGuided
        var id: String { rawValue }
        var title: String {
            switch self {
            case .graxpert: return LS("GraXpert AI")
            case .graxpertSampleFree: return LS("GraXpert sample-free")
            case .native: return LS("Built-in (samples)")
            case .haGuided: return LS("Hα-guided (experimental)")
            }
        }
    }

    enum Fallback: String, Codable, CaseIterable, Identifiable {
        case graxpert, graxpertSampleFree
        var id: String { rawValue }
        var title: String { self == .graxpert ? LS("GraXpert AI") : LS("GraXpert sample-free") }
        var method: BackgroundMethod { self == .graxpert ? .graxpert : .graxpertSampleFree }
    }

    init() {}
    private enum CodingKeys: String, CodingKey { case gradientScale, autoScale, degree, otherLines, survey, fallback }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ReferenceBGParams()
        func v<T: Decodable>(_ k: CodingKeys, _ x: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? x }
        gradientScale = v(.gradientScale, d.gradientScale)
        autoScale = v(.autoScale, d.autoScale)
        degree = v(.degree, d.degree)
        otherLines = v(.otherLines, d.otherLines)
        survey = v(.survey, d.survey)
        fallback = v(.fallback, d.fallback)
    }
}

enum ReferenceGradient {
    static let work = 512

    /// One survey band as a reference: its HiPS at CDS, its name, the resolution both images are compared
    /// at (FWHM, arcminutes), and whether it is sharp (stars to take out, as in the image).
    struct Band {
        let hips: String
        let name: String
        let fwhm: Double
        let sharp: Bool
        /// Other names the same survey may be listed under at CDS (tried in turn when the first is refused).
        var alternates: [String] = []
        /// Southern limit of the survey (declination, degrees), when it covers only part of the sky.
        var minDec: Double = -90
    }

    static let dssRed = Band(hips: "CDS/P/DSS2/red", name: "DSS2 red", fwhm: 2.0, sharp: true)
    static let dssBlue = Band(hips: "CDS/P/DSS2/blue", name: "DSS2 blue", fwhm: 2.0, sharp: true)
    static let finkbeiner = Band(hips: "CDS/P/Finkbeiner", name: "Finkbeiner's Hα map", fwhm: 6.0, sharp: false)
    // Northern Sky Narrowband Survey DR0.2 (Ziegenbalg 2025): the emission lines themselves, without
    // continuum (except the brightest stars), about 10″, zero point calibrated to WHAM; north of −16°.
    // Compared at 1′ (well above its resolution and noise, well below any gradient scale).
    static let nsnsHa = Band(hips: "simg.de/P/NSNS/DR0_2/halpha", name: "NSNS Hα", fwhm: 1.0, sharp: true,
                             alternates: ["simg.de/P/NSNS/DR0_2/ha", "simg.de/P/NSNS/DR0_2/h"], minDec: -16)
    static let nsnsO = Band(hips: "simg.de/P/NSNS/DR0_2/oiii", name: "NSNS [OIII]", fwhm: 1.0, sharp: true, minDec: -16)
    static let nsnsS = Band(hips: "simg.de/P/NSNS/DR0_2/sii", name: "NSNS [SII]", fwhm: 1.0, sharp: true, minDec: -16)

    /// The references to try for an item, best first, for a field at `dec` (nil: not known yet). Automatic:
    /// the line's own NSNS map, then Finkbeiner's calibrated Hα map (Hα), then the DSS2 plate holding the
    /// line; broadband gets DSS2. The next is tried when one does not cover the field or does not match.
    static func candidates(for item: String, survey: ReferenceBGParams.Survey, dec: Double? = nil) -> [[[Band]]] {
        func covers(_ set: [[Band]]) -> Bool {
            guard let dec else { return true }
            return set.joined().allSatisfy { dec >= $0.minDec }
        }
        func nsns(_ item: String) -> [[Band]]? {
            switch item {
            case Line.H.rawValue: return [[nsnsHa]]
            case Line.O.rawValue: return [[nsnsO]]
            case Line.S.rawValue: return [[nsnsS]]
            default: return nil
            }
        }
        let list: [[[Band]]]
        switch survey {
        case .automatic:
            var l: [[[Band]]] = []
            if let n = nsns(item) { l.append(n) }
            if item == Line.H.rawValue { l.append([[finkbeiner]]) }
            if let d = bands(for: item, survey: .dss2) { l.append(d) }
            list = l
        case .nsns:
            list = nsns(item).map { [$0] } ?? []
        case .dss2, .halpha:
            list = bands(for: item, survey: survey).map { [$0] } ?? []
        }
        return list.filter(covers)
    }


    /// The references for each plane of an item, if the survey has any: DSS2's red plates (about
    /// 590–700 nm) hold Hα, SII and broadband red, its blue plates (about 390–540 nm) OIII and broadband
    /// blue; broadband green lies between them and is fitted with both. Finkbeiner's map is Hα only.
    /// "RGB" (a broadband colour image) gets one list per plane.
    static func bands(for item: String, survey: ReferenceBGParams.Survey) -> [[Band]]? {
        switch survey {
        case .automatic, .nsns:
            return candidates(for: item, survey: survey).first
        case .dss2:
            switch item {
            case Line.H.rawValue, Line.S.rawValue, Line.R.rawValue: return [[dssRed]]
            case Line.O.rawValue, Line.B.rawValue: return [[dssBlue]]
            case Line.G.rawValue: return [[dssRed, dssBlue]]
            case "RGB": return [[dssRed], [dssRed, dssBlue], [dssBlue]]
            default: return nil
            }
        case .halpha:
            return item == Line.H.rawValue ? [[finkbeiner]] : nil
        }
    }

    struct Result {
        var image: AstroImage
        var model: AstroImage
        var summary: String
        /// The corrected image at the working size (the reference for Hα-guided lines).
        var correctedWork: [Float]
        var workSize: (Int, Int)
        /// The survey as it was used, on the image's brightness scale (Σ aₖ·referenceₖ, full size), to be
        /// compared with the image; black where it records nothing.
        var survey: AstroImage
    }

    enum Failure: LocalizedError {
        case message(String)
        /// The reference was there but does not explain the image; the survey as fetched comes along, so
        /// it can still be looked at (Survey view).
        case noMatch(String, AstroImage)
        var errorDescription: String? {
            switch self {
            case .message(let m), .noMatch(let m, _): return m
            }
        }
    }

    // MARK: The reference, fetched for the field

    /// The survey band for the field around `sol` (cached), as a plain TAN image with its header.
    static func fetchReference(_ sol: PlateSolution, width: Int, height: Int, band: Band,
                               log: @escaping (String) -> Void) async throws -> AstroImage {
        let diag = Double(hypot(Double(width), Double(height))) * sol.scale / 3600
        let fov = max(0.3, diag * 1.15)
        // a quarter of the comparison resolution per pixel (DSS: 30″, the Hα map: 1.5′)
        let size = min(2048, max(96, Int(fov * 60 / (band.fwhm / 4))))
        let tag = band.hips.replacingOccurrences(of: "/", with: "_")
        let key = String(format: "%@_%.4f_%.4f_%.3f_%d", tag, sol.centerRA, sol.centerDec, fov, size)
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DracoSHO/References", isDirectory: true)
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let file = cache.appendingPathComponent(key + ".fits")
        // from the cache, unless it is blank (a fetch that failed quietly once)
        if let img = try? FITS.read(file, normalize: false) {
            let finite = img.pixels.lazy.filter { $0.isFinite }
            if let lo = finite.min(), let hi = finite.max(), hi > lo { return img }
            try? FileManager.default.removeItem(at: file)
        }
        var c = URLComponents(string: "https://alasky.cds.unistra.fr/hips-image-services/hips2fits")!
        c.queryItems = [
            URLQueryItem(name: "hips", value: band.hips),
            URLQueryItem(name: "width", value: "\(size)"), URLQueryItem(name: "height", value: "\(size)"),
            URLQueryItem(name: "projection", value: "TAN"),
            URLQueryItem(name: "fov", value: String(format: "%.5f", fov)),
            URLQueryItem(name: "ra", value: String(format: "%.6f", sol.centerRA)),
            URLQueryItem(name: "dec", value: String(format: "%.6f", sol.centerDec)),
            URLQueryItem(name: "coordsys", value: "icrs"),
            URLQueryItem(name: "format", value: "fits"),
        ]
        log(String(format: LS("Fetching %@ for the field (%.2f°, through CDS hips2fits)…"), band.name, fov))
        // the survey under its name at CDS, or one of its other names
        for hips in [band.hips] + band.alternates {
            var cc = c
            cc.queryItems = c.queryItems?.map { $0.name == "hips" ? URLQueryItem(name: "hips", value: hips) : $0 }
            var req = URLRequest(url: cc.url!, timeoutInterval: 90)
            req.setValue("Nebulist", forHTTPHeaderField: "User-Agent")
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false, data.count > 2880 else { continue }
            let part = file.appendingPathExtension("part")
            try data.write(to: part, options: .atomic)
            defer { try? FileManager.default.removeItem(at: part) }
            let img = try FITS.read(part, normalize: false)
            // a field the survey does not cover comes back blank: not kept, so a later release can fill it
            let finite = img.pixels.lazy.filter { $0.isFinite }
            guard let lo = finite.min(), let hi = finite.max(), hi > lo else {
                throw Failure.message(String(format: LS("%@ has no data for this field"), band.name))
            }
            try? FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: part, to: file)
            return img
        }
        throw Failure.message(LS("The reference could not be fetched from CDS (hips2fits)."))
    }

    /// Simple TAN header reading: pixel position (internal, top-down, 0-based) of a sky position.
    struct TanGrid {
        let crval1: Double, crval2: Double, crpix1: Double, crpix2: Double
        let inv: (Double, Double, Double, Double)   // inverse of the CD matrix
        let height: Int

        init?(_ img: AstroImage) {
            var kv: [String: Double] = [:]
            for card in img.header where card.count > 10 {
                let k = card.prefix(8).trimmingCharacters(in: .whitespaces)
                guard card.dropFirst(8).hasPrefix("=") else { continue }
                var v = String(card.dropFirst(10))
                if let s = v.firstIndex(of: "/") { v = String(v[..<s]) }
                if let d = Double(v.trimmingCharacters(in: CharacterSet(charactersIn: " '"))) { kv[k] = d }
            }
            guard let a = kv["CRVAL1"], let b = kv["CRVAL2"], let p1 = kv["CRPIX1"], let p2 = kv["CRPIX2"] else { return nil }
            var cd = (kv["CD1_1"] ?? 0, kv["CD1_2"] ?? 0, kv["CD2_1"] ?? 0, kv["CD2_2"] ?? 0)
            if cd.0 == 0 && cd.3 == 0, let d1 = kv["CDELT1"], let d2 = kv["CDELT2"] {
                let rot = (kv["CROTA2"] ?? 0) * .pi / 180
                cd = (d1 * cos(rot), -d2 * sin(rot), d1 * sin(rot), d2 * cos(rot))
                if let p = kv["PC1_1"] {   // PC matrix with CDELT
                    cd = (d1 * p, d1 * (kv["PC1_2"] ?? 0), d2 * (kv["PC2_1"] ?? 0), d2 * (kv["PC2_2"] ?? 1))
                }
            }
            let det = cd.0 * cd.3 - cd.1 * cd.2
            guard det != 0 else { return nil }
            crval1 = a; crval2 = b; crpix1 = p1; crpix2 = p2
            inv = (cd.3 / det, -cd.1 / det, -cd.2 / det, cd.0 / det)
            height = img.height
        }

        func pixel(ra: Double, dec: Double) -> (Double, Double)? {
            guard let t = Tangent.project(ra: ra, dec: dec, ra0: crval1, dec0: crval2) else { return nil }
            let x = t.x / 3600, y = t.y / 3600       // degrees: x east, y north
            let i = crpix1 + inv.0 * x + inv.1 * y    // FITS pixel (1-based, rows bottom-up)
            let j = crpix2 + inv.2 * x + inv.3 * y
            return (i - 1, Double(height) - j)        // internal: 0-based, rows top-down
        }
    }

    /// The reference placed on the work grid of an image of `width` × `height` (box-reduced by `f`).
    static func sample(_ ref: AstroImage, sol: PlateSolution, ww: Int, wh: Int, f: Int) throws -> [Float] {
        guard let grid = TanGrid(ref) else { throw Failure.message(LS("The reference has no usable coordinates.")) }
        let rw = ref.width, rh = ref.height
        var out = [Float](repeating: .nan, count: ww * wh)
        ref.pixels.withUnsafeBufferPointer { r in
        out.withUnsafeMutableBufferPointer { o in
            Par.rows(wh) { rows in
                for v in rows {
                    for u in 0..<ww {
                        let x = (Double(u) + 0.5) * Double(f) - 0.5, y = (Double(v) + 0.5) * Double(f) - 0.5
                        let sky = Tangent.deproject(sol.affine.inverse(Pt(x: x, y: y)), ra0: sol.ra0, dec0: sol.dec0)
                        guard let p = grid.pixel(ra: sky.ra, dec: sky.dec) else { continue }
                        let fx = p.0, fy = p.1
                        guard fx >= 0, fy >= 0, fx <= Double(rw - 1), fy <= Double(rh - 1) else { continue }
                        let x0 = Int(fx), y0 = Int(fy), x1 = min(rw - 1, x0 + 1), y1 = min(rh - 1, y0 + 1)
                        let tx = Float(fx - Double(x0)), ty = Float(fy - Double(y0))
                        let a = r[y0 * rw + x0], b = r[y0 * rw + x1], c = r[y1 * rw + x0], d = r[y1 * rw + x1]
                        guard a.isFinite, b.isFinite, c.isFinite, d.isFinite else { continue }
                        let top = a + (b - a) * tx, bot = c + (d - c) * tx
                        o[v * ww + u] = top + (bot - top) * ty
                    }
                }
            }
        }
        }
        return out
    }

    // MARK: The correction

    /// Bilinear resampling (pixel centres onto each other).
    static func resize(_ v: [Float], _ w: Int, _ h: Int, _ nw: Int, _ nh: Int) -> [Float] {
        let sx = Double(w) / Double(nw), sy = Double(h) / Double(nh)
        var out = [Float](repeating: 0, count: nw * nh)
        v.withUnsafeBufferPointer { s in
        out.withUnsafeMutableBufferPointer { d in
            Par.rows(nh) { rows in
                for y in rows {
                    let fy = max(0, min(Double(h - 1), (Double(y) + 0.5) * sy - 0.5))
                    let y0 = Int(fy), y1 = min(h - 1, y0 + 1), ty = Float(fy - Double(y0))
                    for x in 0..<nw {
                        let fx = max(0, min(Double(w - 1), (Double(x) + 0.5) * sx - 0.5))
                        let x0 = Int(fx), x1 = min(w - 1, x0 + 1), tx = Float(fx - Double(x0))
                        let a = s[y0 * w + x0] + (s[y0 * w + x1] - s[y0 * w + x0]) * tx
                        let b = s[y1 * w + x0] + (s[y1 * w + x1] - s[y1 * w + x0]) * tx
                        d[y * nw + x] = a + (b - a) * ty
                    }
                }
            }
        }
        }
        return out
    }

    /// Gaussian blur that ignores missing pixels (weight 0) and fills them from around.
    static func normalizedBlur(_ v: [Float], _ weight: [Float], _ w: Int, _ h: Int, sigma: Double) -> [Float] {
        var num = [Float](repeating: 0, count: v.count)
        for i in 0..<v.count { num[i] = weight[i] > 0 ? v[i] * weight[i] : 0 }
        let n = BrushOp.gaussian(num, w, h, sigma: sigma)
        let d = BrushOp.gaussian(weight, w, h, sigma: sigma)
        var out = [Float](repeating: 0, count: v.count)
        for i in 0..<v.count { out[i] = d[i] > 1e-4 ? n[i] / d[i] : 0 }
        return out
    }

    /// The gradient scale (arcminutes), chosen from this field's own nebulosity: the smallest scale at which
    /// the gradient model would take up at most 10 % of the nebulosity the reference records, if the
    /// reference had missed it. Small, compact objects allow a small scale (more of a local gradient is
    /// removed); large, diffuse nebulosity needs a large one (so it is not taken for gradient). The share is
    /// measured in place (the part of the nebulosity's own variance the smoothed model keeps), after the
    /// smooth surface is taken out of both, as in the correction. Never below ten times the reference's
    /// resolution (at least 15′), never above 1.5× the field's diagonal (at most 240′). The reference is
    /// smooth at its comparison resolution, so noise does not move the choice.
    static func chooseScale(reference R: [Float], valid: [Float], _ ww: Int, _ wh: Int, scaleWork: Double,
                            sigRes: Double, refFWHM: Double, degree: Int) -> (scale: Double, low: Double, high: Double, share: Double) {
        let perArcmin = 60 / max(1e-6, scaleWork)              // work pixels per arcminute
        let lo = max(15, 10 * refFWHM / perArcmin)
        let diagArcmin = hypot(Double(ww), Double(wh)) / perArcmin
        let hi = max(lo, min(240, diagArcmin * 1.5))
        let wn = ww * wh
        // the smooth surface (as in the fit), taken out by weighted least squares on a grid of pixels
        let step = max(1, Int((Double(wn) / 20_000).squareRoot()))
        var pts: [(Int, [Double])] = []
        for v in Swift.stride(from: 0, to: wh, by: step) {
            for u in Swift.stride(from: 0, to: ww, by: step) where valid[v * ww + u] > 0 {
                pts.append((v * ww + u, terms(u, v, ww, wh, degree: degree)))
            }
        }
        let nt = terms(0, 0, ww, wh, degree: degree).count
        guard pts.count > nt * 4 else { return (min(hi, max(lo, diagArcmin / 2)), lo, hi, 0) }
        var A = [[Double]](repeating: [Double](repeating: 0, count: nt), count: nt)
        for (_, t) in pts { for r in 0..<nt { for c in 0..<nt { A[r][c] += t[r] * t[c] } } }
        func flatten(_ x: [Float]) -> [Float] {
            var b = [Double](repeating: 0, count: nt)
            for (i, t) in pts { for r in 0..<nt { b[r] += t[r] * Double(x[i]) } }
            guard let c = solve(A, b) else { return x }
            var out = x
            for v in 0..<wh {
                for u in 0..<ww {
                    let i = v * ww + u
                    out[i] = x[i] - Float(zip(terms(u, v, ww, wh, degree: degree), c).reduce(0) { $0 + $1.0 * $1.1 })
                }
            }
            return out
        }
        let Rn = flatten(R)
        var energy = 0.0
        for i in 0..<wn where valid[i] > 0 { energy += Double(Rn[i]) * Double(Rn[i]) }
        guard energy > 1e-20 else { return (min(hi, max(lo, diagArcmin / 2)), lo, hi, 0) }
        var s = lo
        var last = 1.0
        while true {
            let kept = flatten(normalizedBlur(Rn, valid, ww, wh, sigma: max(sigRes, s * perArcmin / 2.355)))
            var dot = 0.0
            for i in 0..<wn where valid[i] > 0 { dot += Double(Rn[i]) * Double(kept[i]) }
            last = dot / energy
            if last <= 0.10 || s >= hi { return ((min(s, hi)).rounded(), lo, hi, max(0, last)) }
            s *= 1.15
        }
    }

    /// Smooths `v` at `sigma` as the sky under it: pixels that rise clearly above the smooth model (judged
    /// on `v` lightly smoothed at `detail`, so faint extended light counts too) are left out, and the model
    /// is made again from the rest, a few times. Light that only nebulosity adds stays out of the model;
    /// a gradient, smooth and of either sign, is followed.
    static func smoothClipped(_ v: [Float], _ mask: [Float], _ w: Int, _ h: Int, sigma: Double, detail: Double) -> [Float] {
        let n = v.count
        let vs = normalizedBlur(v, mask, w, h, sigma: detail)
        var wgt = mask
        let total = mask.reduce(0, +)
        for _ in 0..<4 {
            // light standing out of its surroundings (a third of the scale): an arc or a knot, not a gradient
            // (a gradient is as smooth as the scale, so it does not stand out at a third of it)
            let local = normalizedBlur(v, wgt, w, h, sigma: max(detail, sigma / 3))
            var r: [Float] = []
            r.reserveCapacity(n / 4)
            for i in Swift.stride(from: 0, to: n, by: 4) where mask[i] > 0 { r.append(vs[i] - local[i]) }
            guard r.count > 100 else { break }
            let med = r.sorted()[r.count / 2]
            let mad = max(1e-9, r.map { abs($0 - med) }.sorted()[r.count / 2] * 1.4826)
            var next = mask
            for i in 0..<n where mask[i] > 0 && vs[i] - local[i] - med > 2.5 * mad { next[i] = 0 }
            // never less than a third of the field to model from
            if next.reduce(0, +) < total / 3 { break }
            var changed = 0
            for i in 0..<n where next[i] != wgt[i] { changed += 1 }
            wgt = next
            if changed < n / 1000 { break }
        }
        return normalizedBlur(v, wgt, w, h, sigma: sigma)
    }

    /// 0…1: where any of the maps (the references of this field, other lines' maps) shows emission, widened
    /// by `spread` work pixels. A map counts as showing emission above a tenth of its range (2nd to 98th
    /// percentile), as for the survey floor.
    static func emissionMap(_ maps: [[Float]], _ valid: [Float], _ w: Int, _ h: Int, spread: Double) -> [Float] {
        let n = w * h
        var e = [Float](repeating: 0, count: n)
        for m in maps where m.count == n {
            var vals: [Float] = []
            for i in Swift.stride(from: 0, to: n, by: 3) where valid[i] > 0 && m[i].isFinite { vals.append(m[i]) }
            guard vals.count > 100 else { continue }
            vals.sort()
            let lo = vals[vals.count * 2 / 100], hi = vals[vals.count * 98 / 100]
            guard hi > lo else { continue }
            for i in 0..<n where m[i].isFinite {
                let x = (m[i] - lo) / (hi - lo)
                // soft step from 0.05 to 0.15 of the range
                e[i] = max(e[i], min(1, max(0, (x - 0.05) / 0.10)))
            }
        }
        let wide = BrushOp.gaussian(e, w, h, sigma: spread)
        return wide.enumerated().map { min(1, max($0.element * 2, e[$0.offset])) }
    }

    /// Polynomial terms at a work pixel (coordinates scaled to −1…1).
    static func terms(_ u: Int, _ v: Int, _ ww: Int, _ wh: Int, degree: Int) -> [Double] {
        let x = 2 * (Double(u) + 0.5) / Double(ww) - 1, y = 2 * (Double(v) + 0.5) / Double(wh) - 1
        var t: [Double] = []
        for total in 0...max(0, min(3, degree)) {
            for i in 0...total { t.append(pow(x, Double(total - i)) * pow(y, Double(i))) }
        }
        return t
    }

    /// Solves the normal equations (small, symmetric) by Gaussian elimination.
    static func solve(_ a: [[Double]], _ b: [Double]) -> [Double]? {
        let n = b.count
        var m = a, r = b
        for col in 0..<n {
            guard let p = (col..<n).max(by: { abs(m[$0][col]) < abs(m[$1][col]) }), abs(m[p][col]) > 1e-12 else { return nil }
            m.swapAt(col, p); r.swapAt(col, p)
            for row in 0..<n where row != col {
                let f = m[row][col] / m[col][col]
                if f == 0 { continue }
                for k in col..<n { m[row][k] -= f * m[col][k] }
                r[row] -= f * r[col]
            }
        }
        return (0..<n).map { r[$0] / m[$0][$0] }
    }

    /// Corrects `img` against `reference` (on the work grid; NaN where there is none).
    /// `refFWHM`: the resolution both are compared at, in work pixels (0: as sharp as the image).
    /// `sharpReference`: the reference has stars too (a photographic survey): they are taken out alike.
    static func correct(_ img: AstroImage, reference ref: [Float], refFWHM: Double, scaleWork: Double,
                        params p: ReferenceBGParams, label: String, sharpReference: Bool = false,
                        evidence: [[Float]] = []) throws -> Result {
        try correct(img, references: [ref], refFWHM: refFWHM, scaleWork: scaleWork, params: p, label: label,
                    sharpReference: sharpReference, evidence: evidence)
    }

    /// Corrects each plane of a colour image against its own references (`references[c]`), as the gradient
    /// of light pollution has a colour of its own. A one-plane image takes `references[0]`.
    static func correctChannels(_ img: AstroImage, references: [[[Float]]], names: [String], refFWHM: Double,
                                scaleWork: Double, params p: ReferenceBGParams, label: String,
                                sharpReference: Bool, evidence: [[Float]] = []) throws -> Result {
        let ch = img.channels, n = img.planeSize
        guard ch > 1 else {
            return try correct(img, references: references[0], refFWHM: refFWHM, scaleWork: scaleWork, params: p,
                               label: label, sharpReference: sharpReference, evidence: evidence)
        }
        guard references.count == ch else { throw Failure.message(LS("The reference does not match the image.")) }
        var out = img
        var model = AstroImage(width: img.width, height: img.height, channels: ch)
        var survey = AstroImage(width: img.width, height: img.height, channels: ch)
        var summaries: [String] = []
        var corrected: [Float] = []
        var size = (0, 0)
        for c in 0..<ch {
            let plane = AstroImage(width: img.width, height: img.height, channels: 1,
                                   pixels: Array(img.pixels[c * n ..< (c + 1) * n]))
            let name = c < names.count ? names[c] : "\(c + 1)"
            let r = try correct(plane, references: references[c], refFWHM: refFWHM, scaleWork: scaleWork, params: p,
                                label: "\(label), \(name)", sharpReference: sharpReference, evidence: evidence)
            out.pixels.replaceSubrange(c * n ..< (c + 1) * n, with: r.image.pixels)
            model.pixels.replaceSubrange(c * n ..< (c + 1) * n, with: r.model.pixels)
            survey.pixels.replaceSubrange(c * n ..< (c + 1) * n, with: r.survey.pixels)
            summaries.append(r.summary)
            if corrected.isEmpty { corrected = [Float](repeating: 0, count: r.correctedWork.count) }
            for i in corrected.indices { corrected[i] += r.correctedWork[i] / Float(ch) }
            size = r.workSize
        }
        return Result(image: out, model: model, summary: summaries.joined(separator: "; "), correctedWork: corrected,
                      workSize: size, survey: survey)
    }

    /// Corrects `img` against one or more references at once (`T = Σ aₖ·Rₖ + surface`, every aₖ ≥ 0).
    /// `evidence`: other maps of the field (other lines' surveys, the corrected Hα line), on the work grid:
    /// where any shows emission, local departures are not taken for gradient.
    static func correct(_ img: AstroImage, references refs: [[Float]], refFWHM: Double, scaleWork: Double,
                        params p: ReferenceBGParams, label: String, sharpReference: Bool = false,
                        evidence: [[Float]] = []) throws -> Result {
        let W = img.width, H = img.height, ch = img.channels, n = img.planeSize
        let workImg = Preview.downsample(img, maxSide: work)
        let ww = workImg.width, wh = workImg.height, wn = ww * wh
        guard !refs.isEmpty, refs.allSatisfy({ $0.count == wn }) else {
            throw Failure.message(LS("The reference does not match the image."))
        }
        let nr = refs.count
        var L = [Float](repeating: 0, count: wn)
        for c in 0..<ch { let pl = workImg.plane(c); for i in 0..<wn { L[i] += pl[i] / Float(ch) } }

        // the same large-scale structures in both: stars out, both at the reference's resolution
        let starless = ResidueOp.withoutStars(L, ww, wh, radius: 2)
        let sigRes = max(1.0, refFWHM / 2.355)
        var valid = [Float](repeating: 0, count: wn)
        for i in 0..<wn where L[i] > 0 && refs.allSatisfy({ $0[i].isFinite }) { valid[i] = 1 }
        // edges without data (stacking borders) and saturated areas stay out
        let validShare = valid.reduce(0, +) / Float(wn)
        guard validShare > 0.25 else { throw Failure.message(LS("The reference covers too little of the image.")) }
        let T = normalizedBlur(starless, valid, ww, wh, sigma: sigRes)
        let Rs: [[Float]] = refs.map { ref in
            var R0 = ref.map { $0.isFinite ? $0 : 0 }
            if sharpReference { R0 = ResidueOp.withoutStars(R0, ww, wh, radius: 2) }
            return normalizedBlur(R0, valid, ww, wh, sigma: sharpReference || refFWHM <= 0 ? sigRes : 1.0)
        }

        // A photographic survey records nothing below its plates' threshold: where it is at its floor,
        // faint nebulosity in a deep image and gradient look the same to it. Those parts stay out of the
        // fit, and the gradient there follows from the parts the survey does record. (A field that is
        // mostly empty sky in the survey keeps all of it: there the empty sky is what tells the gradient.)
        var fitMask = valid
        var leftOut = 0.0
        if sharpReference {
            var seen = [Bool](repeating: false, count: wn)
            for Rk in Rs {
                let vals = (0..<wn).filter { valid[$0] > 0 }.map { Rk[$0] }.sorted()
                guard vals.count > 100 else { continue }
                let lo = vals[vals.count * 2 / 100], hi = vals[vals.count * 98 / 100]
                let thr = lo + 0.1 * (hi - lo)
                for i in 0..<wn where Rk[i] > thr { seen[i] = true }
            }
            var nValid = 0, nSeen = 0
            for i in 0..<wn where valid[i] > 0 { nValid += 1; if seen[i] { nSeen += 1 } }
            if nValid > 0 && Double(nSeen) / Double(nValid) >= 0.35 {
                for i in 0..<wn where !seen[i] { fitMask[i] = 0 }
                leftOut = 1 - Double(nSeen) / Double(nValid)
            }
        }

        // fit  T = Σ aₖ·Rₖ + polynomial, robustly (iteratively reweighted)
        let deg = max(1, min(3, p.degree))
        let step = max(1, Int((Double(wn) / 40_000).squareRoot()))
        var samples: [(Int, Int)] = []
        for v in Swift.stride(from: step / 2, to: wh, by: step) {
            for u in Swift.stride(from: step / 2, to: ww, by: step) where fitMask[v * ww + u] > 0 { samples.append((u, v)) }
        }
        let nt = terms(0, 0, ww, wh, degree: deg).count
        var wts = [Double](repeating: 1, count: samples.count)
        var coef = [Double](repeating: 0, count: nt + nr)
        var use = [Bool](repeating: true, count: nr)
        var iterations = 0
        while iterations < 6 {
            iterations += 1
            let active = (0..<nr).filter { use[$0] }
            let k = active.count + nt
            var A = [[Double]](repeating: [Double](repeating: 0, count: k), count: k)
            var b = [Double](repeating: 0, count: k)
            for (si, (u, v)) in samples.enumerated() where wts[si] > 0 {
                let i = v * ww + u
                let row = active.map { Double(Rs[$0][i]) } + terms(u, v, ww, wh, degree: deg)
                let wgt = wts[si], y = Double(T[i])
                for a in 0..<k {
                    b[a] += wgt * row[a] * y
                    for c in a..<k { A[a][c] += wgt * row[a] * row[c] }
                }
            }
            for a in 0..<k { for c in 0..<a { A[a][c] = A[c][a] } }
            guard let sol = solve(A, b) else { throw Failure.message(LS("The gradient fit failed for {0}.", label)) }
            // a reference cannot add negative brightness: the most negative one is left out, and the fit
            // runs again
            if let worst = active.indices.filter({ sol[$0] < 0 }).min(by: { sol[$0] < sol[$1] }) {
                use[active[worst]] = false
                iterations -= 1
                if !use.contains(true) { coef = [Double](repeating: 0, count: nt + nr); break }
                continue
            }
            coef = [Double](repeating: 0, count: nr) + Array(sol[active.count...])
            for (j, r) in active.enumerated() { coef[r] = sol[j] }
            // Tukey weights from the residuals
            var res = [Double](repeating: 0, count: samples.count)
            for (si, (u, v)) in samples.enumerated() {
                let i = v * ww + u
                let poly = zip(terms(u, v, ww, wh, degree: deg), coef.dropFirst(nr)).reduce(0) { $0 + $1.0 * $1.1 }
                let rp = (0..<nr).reduce(0.0) { $0 + coef[$1] * Double(Rs[$1][i]) }
                res[si] = Double(T[i]) - rp - poly
            }
            var absr = res.map { abs($0) }.sorted()
            let mad = max(1e-12, absr[absr.count / 2] * 1.4826)
            absr.removeAll()
            let cTukey = 4.685 * mad
            for si in res.indices {
                let z = res[si] / cTukey
                wts[si] = abs(z) < 1 ? (1 - z * z) * (1 - z * z) : 0
            }
        }
        let a = Array(coef.prefix(nr))
        // the references' part of the image, at the working size
        var R = [Float](repeating: 0, count: wn)
        for k in 0..<nr where a[k] != 0 { for i in 0..<wn { R[i] += Float(a[k]) * Rs[k][i] } }

        // the gradient: what the reference does not have, smoothed at the gradient scale
        var poly = [Float](repeating: 0, count: wn)
        var diff = [Float](repeating: 0, count: wn)
        for v in 0..<wh {
            for u in 0..<ww {
                let i = v * ww + u
                let pv = zip(terms(u, v, ww, wh, degree: deg), coef.dropFirst(nr)).reduce(0) { $0 + $1.0 * $1.1 }
                poly[i] = Float(pv)
                diff[i] = T[i] - R[i] - poly[i]
            }
        }
        // the gradient scale: as set, or (automatic) chosen from the data by cross-validation
        var scaleUsed = p.gradientScale
        var scaleNote = ""
        if p.autoScale {
            let c = chooseScale(reference: R, valid: valid, ww, wh, scaleWork: scaleWork, sigRes: sigRes,
                                refFWHM: refFWHM, degree: deg)
            scaleUsed = c.scale
            scaleNote = String(format: LS(" (automatic: would take up %.0f %% of the nebulosity the reference shows; %.0f′–%.0f′ possible)"),
                               c.share * 100, c.low, c.high)
        }
        let perArcmin = 60 / max(1e-6, scaleWork)
        let sigG = max(sigRes, scaleUsed * perArcmin / 2.355)
        // what the reference does not show, but rises above the smooth sky (a faint arc the survey missed),
        // is left out of the gradient model: nebulosity only adds light
        var rest = smoothClipped(diff, fitMask, ww, wh, sigma: sigG, detail: max(1.5, sigRes))
        // local departures (a light-pollution dome, a dark corner) followed at the smallest safe scale where
        // they cannot be nebulosity: below the sky (nebulosity is never negative), or where no survey of
        // this field shows any emission
        var localNote = ""
        let loScale = max(15, 10 * refFWHM / perArcmin)
        if p.autoScale && scaleUsed > loScale * 1.2 {
            let small = smoothClipped(diff, fitMask, ww, wh, sigma: max(sigRes, loScale * perArcmin / 2.355),
                                      detail: max(1.5, sigRes))
            // other maps without their stars, at the comparison resolution (stars are no emission)
            let maps = evidence.filter { $0.count == wn }.map { m -> [Float] in
                let clean = ResidueOp.withoutStars(m.map { $0.isFinite ? $0 : 0 }, ww, wh, radius: 2)
                return normalizedBlur(clean, valid, ww, wh, sigma: sigRes)
            }
            let emission = emissionMap([R] + maps, valid, ww, wh, spread: max(sigRes, loScale * perArcmin / 4))
            var d = [Float](repeating: 0, count: wn)
            for i in 0..<wn {
                let dep = small[i] - rest[i]
                d[i] = dep < 0 ? dep : dep * (1 - emission[i])
            }
            // no seams: the accepted departures, smoothed a little
            let dS = normalizedBlur(d, [Float](repeating: 1, count: wn), ww, wh, sigma: max(sigRes, loScale * perArcmin / 6))
            var moved = 0.0, total = 0.0
            for i in 0..<wn where fitMask[i] > 0 { moved += Double(abs(dS[i])); total += 1 }
            for i in 0..<wn { rest[i] += dS[i] }
            if total > 0 {
                localNote = String(format: LS("; local departures followed at %.0f′ where no survey shows emission (mean %.2f %% of the range)"),
                                   loScale, moved / total * 100)
            }
        }
        scaleNote += localNote
        var gW = [Float](repeating: 0, count: wn)
        for i in 0..<wn { gW[i] = poly[i] + rest[i] }

        // full size, subtracted with the background level kept (per channel the same model)
        let gFull = resize(gW, ww, wh, W, H)
        let mean = gFull.reduce(0.0) { $0 + Double($1) } / Double(max(1, gFull.count))
        var out = img
        var model = AstroImage(width: W, height: H, channels: ch)
        for c in 0..<ch {
            out.pixels.withUnsafeMutableBufferPointer { o in
            model.pixels.withUnsafeMutableBufferPointer { m in
            img.pixels.withUnsafeBufferPointer { s in
            gFull.withUnsafeBufferPointer { g in
                Par.ranges(n) { r in
                    for i in r {
                        let k = c * n + i
                        m[k] = g[i]
                        o[k] = max(0, min(1, s[k] - g[i] + Float(mean)))
                    }
                }
            }
            }
            }
            }
        }
        // corrected work image (for Hα-guided lines)
        var corrected = [Float](repeating: 0, count: wn)
        for i in 0..<wn { corrected[i] = L[i] - gW[i] + Float(mean) }

        // how much of the large-scale signal the reference explains
        var sT = 0.0, sR = 0.0, sTT = 0.0, sRR = 0.0, sTR = 0.0, m = 0.0
        for (u, v) in samples {
            let i = v * ww + u
            let t = Double(T[i]) - Double(poly[i]), r = Double(R[i])
            sT += t; sR += r; sTT += t * t; sRR += r * r; sTR += t * r; m += 1
        }
        let corr = m > 2 ? (sTR / m - sT / m * sR / m) / max(1e-18, ((sTT / m - pow(sT / m, 2)) * (sRR / m - pow(sR / m, 2))).squareRoot()) : 0
        // a reference that does not explain the image is no reference: without it this would only be a
        // smooth model of the image itself, which takes large faint nebulosity for gradient
        if !a.contains(where: { $0 > 0 }) || corr < 0.3 {
            // the survey as fetched (each reference scaled to 0…1), to look at, and how much it varies
            var raw = [Float](repeating: 0, count: wn)
            var notes: [String] = []
            for k in 0..<nr {
                let finite = refs[k].filter { $0.isFinite }
                guard let lo = finite.min(), let hi = finite.max() else { notes.append(LS("empty")); continue }
                let span = max(1e-12, hi - lo)
                for i in 0..<wn where refs[k][i].isFinite { raw[i] += (refs[k][i] - lo) / span }
                let blank = 1 - Double(finite.count) / Double(max(1, wn))
                notes.append(String(format: LS("values %.3g…%.3g, %.0f %% blank"), Double(lo), Double(hi), blank * 100))
            }
            let shown = AstroImage(width: W, height: H, channels: 1, pixels: resize(raw.map { $0 / Float(max(1, nr)) }, ww, wh, W, H))
            let why = a.contains(where: { $0 > 0 })
                ? String(format: LS("the reference does not match this field (correlation %.2f), so it cannot tell nebulosity from gradient"), corr)
                : LS("the reference adds nothing beyond the smooth surface at this gradient scale, so it cannot tell nebulosity from gradient")
            throw Failure.noMatch(why + " (" + notes.joined(separator: "; ") + ")", shown)
        }
        let range = (gW.max() ?? 0) - (gW.min() ?? 0)
        // the survey as used, at full size (stars kept, so it can be recognised)
        var sW = [Float](repeating: 0, count: wn)
        for k in 0..<nr where a[k] > 0 {
            for i in 0..<wn where refs[k][i].isFinite { sW[i] += Float(a[k]) * refs[k][i] }
        }
        let sMin = sW.min() ?? 0
        let survey = AstroImage(width: W, height: H, channels: 1,
                                pixels: resize(sW.map { max(0, $0 - sMin) }, ww, wh, W, H))
        let scales = a.map { String(format: "%.3g", $0) }.joined(separator: " / ")
        let summary = String(format: LS("%@: reference scale %@, correlation with the reference %.2f, surface of degree %d, gradient scale %.0f′, gradient across the image %.2f %% of the range"),
                             label, scales, corr, deg, scaleUsed, Double(range) * 100)
            + scaleNote
            + (leftOut > 0.005 ? String(format: LS(", %.0f %% left out of the fit where the survey records nothing"), leftOut * 100) : "")
        return Result(image: out, model: model, summary: summary, correctedWork: corrected, workSize: (ww, wh),
                      survey: survey)
    }

    /// The image's resolution at the working size, arcseconds per pixel.
    static func workScale(_ sol: PlateSolution, width: Int, height: Int) -> (scale: Double, factor: Int) {
        let f = max(1, Int(ceil(Double(max(width, height)) / Double(work))))
        return (sol.scale * Double(f), f)
    }
}

/// Step 4's settings for the reference method.
struct ReferenceBGSettingsSection: View {
    @Binding var params: ReferenceBGParams

    var body: some View {
        Section {
            IToggle("Automatic gradient scale", isOn: $params.autoScale,
                    info: LS("Chosen for each line from the nebulosity of this field that the reference shows: the smallest scale at which the gradient model would take up at most 10 % of it, had the reference missed it. Compact objects allow a small scale, so more of a local gradient goes; large, diffuse nebulosity gets a large one, so it is not taken for gradient. Between ten times the reference's resolution (at least 15′) and 1.5× the field's diagonal; the log gives the scale used."))
            if !params.autoScale {
                SliderRow(label: LS("Gradient scale (′)"), value: $params.gradientScale, range: 15...240, format: "%.0f",
                          info: LS("Structures larger than this, in arcminutes, that the reference does not show are taken as gradient. Larger: only broad gradients are removed. Smaller: also more local ones, but the reference's 6′ resolution sets a limit."))
            }
            Picker(LS("Surface"), selection: $params.degree) {
                Text(LS("Plane")).tag(1)
                Text(LS("Curved")).tag(2)
                Text(LS("More curved")).tag(3)
            }
            .info(LS("The smooth surface fitted together with the reference. Curved suits most light pollution; Plane for small fields."))
            Picker(LS("Reference"), selection: $params.survey) {
                ForEach(ReferenceBGParams.Survey.allCases) { Text($0.title).tag($0) }
            }
            .info(LS("Automatic: each line gets the best reference that covers the field and matches the image, tried in turn: its own NSNS map, then (Hα) Finkbeiner's map, then the DSS2 plate holding it; the log says which was used. NSNS: the Northern Sky Narrowband Survey's Hα, [OIII] and [SII] maps, without continuum, about 10″, north of −16°; each line gets its own. ") + LS("DSS2: the Digitized Sky Survey's photographic plates, scanned at STScI. The red plates hold Hα, SII and broadband red, the blue plates OIII and broadband blue; green is fitted with both. Colour images are corrected channel by channel; compared at 2′. Finkbeiner Hα map: a calibrated Hα survey at 6′, for Hα only; in some regions it has stitching stripes, and the method then falls back to GraXpert."))
            Picker(LS("Lines without a reference"), selection: $params.otherLines) {
                ForEach(ReferenceBGParams.OtherLines.allCases) { Text($0.title).tag($0) }
            }
            .info(LS("Lines the survey has no plates for (with the Hα map: OIII, SII and broadband) get GraXpert (AI or sample-free) or the built-in method, or (Hα-guided, experimental) the corrected Hα line as their reference, which assumes they are found where Hα is at large scales."))
            Picker(LS("Fallback"), selection: $params.fallback) {
                ForEach(ReferenceBGParams.Fallback.allCases) { Text($0.title).tag($0) }
            }
            .info(LS("What a line gets when the reference cannot be used: plate solving or the download failed, or the survey does not match the image well enough. The log says why."))
        } header: {
            Text(LS("Reference survey"))
        } footer: {
            Text(LS("The image's header needs RA and DEC for plate solving, and the survey is fetched through CDS's hips2fits service, so an internet connection is needed. DSS2 may be used freely for non-profit purposes, with credit; commercial use needs permission from its copyright holders.") + " " + LS("NSNS is licensed CC BY-NC-SA 4.0 (non-commercial use, with credit)."))
        }
    }
}
