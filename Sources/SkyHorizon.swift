// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation
import AppKit
import ImageIO

// MARK: - The horizon the user observes under
//
// Trees, roofs and hills block part of the sky. The horizon is the altitude of that skyline at each
// azimuth. It is traced from a photo taken at the telescope's spot, two ways:
//
//   1. A daytime photo: the phone records the direction it faced (compass) and its focal length, so each
//      pixel maps to an azimuth and altitude by the camera's geometry. Quick, but the compass can be
//      several degrees off.
//   2. A dusk or night photo with stars: Nebulist plate-solves it, so every pixel has an exact direction.
//      The traced skyline becomes an exact horizon, with no compass error. Several photos join into 360°.
//
// The user traces the treeline on the photo in the app; the points are stored and converted to the horizon
// profile.

/// One azimuth → altitude sample of the skyline.
struct HorizonPoint: Codable, Equatable { var az: Double; var alt: Double }

/// A horizon profile: the altitude of the skyline every degree of azimuth (−1 where unknown).
struct Horizon: Codable, Equatable {
    /// 360 samples, index = azimuth in whole degrees. −1 marks an azimuth never traced (open sky assumed).
    var altitudes: [Double] = Array(repeating: -1, count: 360)
    var name = ""

    /// The skyline altitude at an azimuth (degrees), linearly between the nearest traced samples; 0 where
    /// nothing was traced nearby (open horizon).
    func altitude(at az: Double) -> Double {
        let a = ((az.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360)
        let i0 = Int(a.rounded(.down)) % 360
        // nearest traced samples on each side
        func near(_ start: Int, _ step: Int) -> (idx: Int, dist: Int)? {
            var k = 0
            while k < 180 {
                let idx = ((start + step * k) % 360 + 360) % 360
                if altitudes[idx] >= 0 { return (idx, k) }
                k += 1
            }
            return nil
        }
        let lo = near(i0, -1), hi = near((i0 + 1) % 360, 1)
        switch (lo, hi) {
        case let (l?, h?):
            let span = Double(l.dist + h.dist + 1)
            let t = (Double(l.dist) + a - Double(i0)) / span
            return altitudes[l.idx] * (1 - t) + altitudes[h.idx] * t
        case let (l?, nil): return altitudes[l.idx]
        case let (nil, h?): return altitudes[h.idx]
        default: return 0
        }
    }

    /// True when a point of the sky is blocked by the skyline (below it) or below the horizon.
    func blocks(alt: Double, az: Double) -> Bool { alt <= altitude(at: az) }

    /// Fills the profile from traced (az, alt) points: each whole-degree azimuth takes the highest skyline
    /// traced within ±1°, so overlapping photos combine and the tallest tree in a cell wins.
    mutating func set(from points: [HorizonPoint]) {
        var acc = altitudes
        for p in points {
            let i = ((Int(p.az.rounded()) % 360) + 360) % 360
            for d in -1...1 {
                let j = ((i + d) % 360 + 360) % 360
                acc[j] = max(acc[j], p.alt)
            }
        }
        altitudes = acc
    }
}

/// Maps a point of a photo (normalized 0…1, origin top-left) to an azimuth and altitude. Two makers: from
/// the photo's own metadata (method 1) or from a plate solution (method 2).
struct PhotoSky {
    /// image point (0…1) → (azimuth, altitude) in degrees, or nil when it points below −20° / is invalid.
    let map: (CGPoint) -> (az: Double, alt: Double)?
    let width: Int
    let height: Int
    /// What was used, for the interface.
    let basis: String

    /// Method 1 — from the photo's EXIF: the direction it faced (GPSImgDirection), the 35 mm-equivalent
    /// focal length (field of view), and, where present, the pitch. A pinhole camera is assumed.
    static func fromMetadata(_ url: URL) -> PhotoSky? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
        let w = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        guard w > 0, h > 0 else { return nil }
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any]
        // horizontal field of view from the 35 mm-equivalent focal length (sensor 36 mm wide)
        let f35 = (exif?[kCGImagePropertyExifFocalLenIn35mmFilm] as? Double) ?? 0
        guard f35 > 1 else { return nil }
        let hfov = 2 * atan(36 / 2 / f35) / Astro.deg
        let vfov = hfov * Double(h) / Double(w)
        let heading = (gps?[kCGImagePropertyGPSImgDirection] as? Double) ?? 0
        // pitch is rarely stored; assume the camera was held level (centre on the horizon) unless a maker
        // note gives it. The user can nudge the whole trace up or down afterwards.
        let pitch = 0.0
        let hf = hfov * Astro.deg, vf = vfov * Astro.deg
        return PhotoSky(map: { p in
            // angle from the image centre, small-angle pinhole
            let dx = (Double(p.x) - 0.5) * hf
            let dy = (0.5 - Double(p.y)) * vf
            let az = (heading + dx / Astro.deg).truncatingRemainder(dividingBy: 360)
            let alt = pitch + dy / Astro.deg
            guard alt > -20 else { return nil }
            return ((az + 360).truncatingRemainder(dividingBy: 360), alt)
        }, width: w, height: h, basis: String(format: LS("photo metadata (%.0f° field, facing %.0f°)"), hfov, heading))
    }

    /// Method 2 — from a plate solution of the photo and the moment it was taken: each pixel's RA/Dec is
    /// turned into an azimuth and altitude for the observer, so the skyline is exact.
    static func fromSolve(_ solution: PlateSolution, size: CGSize, date: Date, observer: Observer) -> PhotoSky {
        let jd = Astro.julianDate(date)
        let w = Int(size.width), h = Int(size.height)
        return PhotoSky(map: { p in
            let px = Pt(x: Double(p.x) * size.width, y: Double(p.y) * size.height)
            // invert the affine to get the sky coordinate (small search is overkill; use the stored solve)
            guard let sky = inverse(solution, pixel: px) else { return nil }
            let aa = Astro.altAz(ra: sky.ra, dec: sky.dec, jd: jd, lat: observer.latitude, lon: observer.longitude)
            guard aa.alt > -20 else { return nil }
            return (aa.az, aa.alt)
        }, width: w, height: h, basis: LS("plate solution (exact direction per pixel)"))
    }

    /// The compass direction the photo faced (GPSImgDirection), degrees, if recorded.
    static func heading(_ url: URL) -> Double? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any] else { return nil }
        return gps[kCGImagePropertyGPSImgDirection] as? Double
    }

    /// A panorama (auto-detected from its wide aspect) mapped cylindrically: azimuth is linear across the
    /// width, altitude linear with height at the same angular scale per pixel (as an iPhone panorama is).
    /// Two calibration points of known azimuth fix the width and the compass offset; `horizonY` (0…1) is the
    /// image row at altitude 0 (the level centre by default).
    static func fromPanorama(width: Int, height: Int, calibration cal: [(x: Double, az: Double)],
                             horizonY: Double) -> PhotoSky? {
        guard cal.count == 2, abs(cal[0].x - cal[1].x) > 1e-3 else { return nil }
        var daz = cal[1].az - cal[0].az
        while daz > 180 { daz -= 360 }
        while daz < -180 { daz += 360 }
        let degPerX = daz / (cal[1].x - cal[0].x)                 // degrees per unit of normalized width
        let degPerPx = abs(degPerX) / Double(max(1, width))       // equal angular scale on both axes
        return PhotoSky(map: { p in
            let az = cal[0].az + (Double(p.x) - cal[0].x) * degPerX
            let alt = (horizonY - Double(p.y)) * Double(height) * degPerPx
            guard alt > -30 else { return nil }
            return (((az).truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360), alt)
        }, width: width, height: height,
        basis: String(format: LS("panorama, %.0f° wide (2-point calibration)"), abs(degPerX)))
    }

    /// Sky position of a pixel from a plate solution (the solution maps sky→pixel; this inverts it near the
    /// point by one Newton step on the tangent plane, enough at a phone lens's scale).
    private static func inverse(_ s: PlateSolution, pixel: Pt) -> (ra: Double, dec: Double)? {
        // start from the field centre, step towards the pixel in tangent-plane coordinates
        var ra = s.centerRA, dec = s.centerDec
        for _ in 0..<12 {
            guard let proj = s.pixel(ra: ra, dec: dec) else { return nil }
            let ex = pixel.x - proj.x, ey = pixel.y - proj.y
            if abs(ex) < 0.5 && abs(ey) < 0.5 { break }
            // the affine's linear part relates sky tangent to pixels; nudge with the plate scale
            let scaleDeg = s.scale / 3600
            ra += (ex * cos(0) * scaleDeg) / max(1e-6, cos(dec * Astro.deg))
            dec += -ey * scaleDeg
        }
        return (ra, dec)
    }
}

extension PhotoSky {
    /// The location the photo was taken at (from its GPS tag), as degrees north/east and metres; nil when
    /// the photo has no GPS. The horizon photo is taken at the telescope's spot, so this is the observing
    /// location.
    static func location(_ url: URL) -> (lat: Double, lon: Double, elevation: Double)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any],
              let lat = gps[kCGImagePropertyGPSLatitude] as? Double,
              let lon = gps[kCGImagePropertyGPSLongitude] as? Double else { return nil }
        let latRef = (gps[kCGImagePropertyGPSLatitudeRef] as? String) ?? "N"
        let lonRef = (gps[kCGImagePropertyGPSLongitudeRef] as? String) ?? "E"
        var alt = (gps[kCGImagePropertyGPSAltitude] as? Double) ?? 0
        if (gps[kCGImagePropertyGPSAltitudeRef] as? Int) == 1 { alt = -alt }
        return (latRef == "S" ? -lat : lat, lonRef == "W" ? -lon : lon, alt)
    }
}

/// The photos and traced treelines that make up a horizon, kept so the user can re-trace or add photos.
struct HorizonProject: Codable, Equatable {
    struct ElevationAnchor: Codable, Equatable {
        var point: Point2
        var azimuth: Double
        var coordinate: Point2?
        var base: Double?
        var source: String
        var entry: String
    }
    struct ElevationCalibration: Codable, Equatable {
        var anchors: [ElevationAnchor]
        var base: Double?
        var source: String
        var entry: String
        var fallbackRow: Double
    }
    struct Trace: Codable, Equatable {
        var photoPath: String
        /// Points traced along the skyline, normalized to the photo (0…1).
        var points: [Point2]
        /// Method 2: the capture time and the solved field; nil for method 1.
        var solvedDate: Date?
        var basis = ""
        /// The azimuth→altitude samples this trace contributed to the horizon, computed when it was added.
        /// Kept so the horizon can be rebuilt from scratch when a trace is removed (the running max in
        /// `Horizon.set(from:)` cannot be undone otherwise). Empty for traces saved before this was stored.
        var samples: [HorizonPoint] = []
        var elevationCalibration: ElevationCalibration? = nil
    }
    var traces: [Trace] = []
    var horizon = Horizon()

    var tracedCoverage: [Bool] {
        var covered = horizon.altitudes.map { $0 >= 0 }
        // Fill between adjacent points within the same trace, including across north.
        for trace in traces {
            for (a, b) in zip(trace.samples, trace.samples.dropFirst()) {
                let from = Int(a.az.rounded())
                let to = Int(b.az.rounded())
                let delta = ((to - from + 540) % 360) - 180
                guard abs(delta) <= 45 else { continue }
                for step in 0...abs(delta) {
                    let az = from + (delta < 0 ? -step : step)
                    covered[(az % 360 + 360) % 360] = true
                }
            }
        }
        return covered
    }

    /// Recomputes the whole horizon profile from the current traces' stored samples, from a blank slate, so a
    /// removed (or re-added) trace no longer leaves its coverage behind. Traces saved before samples were
    /// stored keep their coverage, since it cannot be reconstructed without the photo.
    mutating func rebuildHorizon() {
        var h = Horizon(altitudes: Array(repeating: -1, count: 360), name: horizon.name)
        for t in traces { h.set(from: t.samples) }
        horizon = h
    }
}

/// A normalized photo point (0…1), Codable without leaning on CGPoint's own conformance.
struct Point2: Codable, Equatable { var x: Double; var y: Double
    var cg: CGPoint { CGPoint(x: x, y: y) }
    init(_ p: CGPoint) { x = Double(p.x); y = Double(p.y) }
    init(x: Double, y: Double) { self.x = x; self.y = y }
}
