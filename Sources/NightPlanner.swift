// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation

// MARK: - The night planner
//
// For a target and tonight, when is the whole camera frame clear of the trees and high enough, in the dark?
// The frame, not just the target's centre, is tested: an alt-azimuth telescope like Vespera turns the frame
// as the target moves, so the frame is sampled on a grid and turned by the parallactic angle, and a capture
// is allowed while no more than a chosen share of it is behind the skyline. The start and stop times follow
// from that, together with astronomical darkness.

struct SkyWindow: Identifiable, Equatable {
    var id = UUID()
    var start: Date
    var end: Date
    var maxAltitude: Double
    /// Minutes of clear, dark sky.
    var minutes: Int { Int(end.timeIntervalSince(start) / 60) }
}

struct TargetPlan: Identifiable {
    var id: String { name }
    var name: String
    var common: String
    var ra: Double
    var dec: Double
    var windows: [SkyWindow]
    var totalMinutes: Int
    var maxAltitude: Double
    var moonSeparation: Double
    /// The target's altitude/azimuth over the night, every few minutes, for the sky path.
    var track: [(time: Date, alt: Double, az: Double)]
}

enum NightPlanner {
    /// Points of the frame tested against the horizon: the centre, the four corners and the four edge
    /// middles, as fractions of half the field (−1…1 in each axis).
    private static let frameGrid: [(Double, Double)] = [
        (0, 0), (-1, -1), (1, -1), (-1, 1), (1, 1), (0, -1), (0, 1), (-1, 0), (1, 0),
    ]

    /// The dark window (astronomical night, Sun below −18°) that contains or follows `from`, within 24 h.
    static func darkWindow(from: Date, observer: Observer) -> (start: Date, end: Date)? {
        let step = 300.0
        var start: Date? = isDark(from, observer: observer) ? from : nil
        var previous = from
        let limit = from.addingTimeInterval(24 * 3600)
        while previous < limit {
            let time = min(previous.addingTimeInterval(step), limit)
            let dark = isDark(time, observer: observer)
            if let begin = start, !dark {
                return (begin, boundary(from: previous, to: time, initiallyClear: true) {
                    isDark($0, observer: observer)
                })
            }
            if start == nil, dark {
                start = boundary(from: previous, to: time, initiallyClear: false) {
                    isDark($0, observer: observer)
                }
            }
            previous = time
        }
        return start.map { ($0, limit) }
    }

    static func isDark(_ date: Date, observer: Observer) -> Bool {
        let jd = Astro.julianDate(date)
        let sun = Astro.sun(jd)
        return Astro.altAz(ra: sun.ra, dec: sun.dec, jd: jd, lat: observer.latitude, lon: observer.longitude).alt < -18
    }

    private static func boundary(from: Date, to: Date, initiallyClear: Bool,
                                 clear: (Date) -> Bool) -> Date {
        var low = from, high = to
        while high.timeIntervalSince(low) > 1 {
            let mid = low.addingTimeInterval(high.timeIntervalSince(low) / 2)
            if clear(mid) == initiallyClear { low = mid } else { high = mid }
        }
        return initiallyClear ? low : high
    }

    /// The parallactic angle (degrees) at a position: how much the frame is turned from equatorial on an
    /// alt-azimuth mount.
    static func parallactic(ra: Double, dec: Double, jd: Double, observer: Observer) -> Double {
        let lst = Astro.lst(jd, longitude: observer.longitude)
        let h = ((lst - ra).truncatingRemainder(dividingBy: 360)) * Astro.deg
        let lat = observer.latitude * Astro.deg, d = dec * Astro.deg
        return atan2(sin(h), tan(lat) * cos(d) - sin(d) * cos(h)) / Astro.deg
    }

    /// The share of the frame (0…1) hidden by the skyline at a moment, with the frame centred on the target,
    /// sized to the field of view and turned by the parallactic angle.
    static func blockedShare(ra: Double, dec: Double, jd: Double, fov: (w: Double, h: Double),
                             observer: Observer, horizon: Horizon, cone: AzCone = AzCone(),
                             skyline: [Double]? = nil, rotation: Double = 0) -> (share: Double, centreAlt: Double, centreAz: Double) {
        let centre = Astro.altAz(ra: ra, dec: dec, jd: jd, lat: observer.latitude, lon: observer.longitude)
        let q = (parallactic(ra: ra, dec: dec, jd: jd, observer: observer) + rotation) * Astro.deg
        let hw = fov.w / 2, hh = fov.h / 2
        let cosd = max(0.05, cos(dec * Astro.deg))
        var blocked = 0
        for (gx, gy) in frameGrid {
            // offset in the tangent plane, turned by the field rotation
            let ox = gx * hw, oy = gy * hh
            let rx = ox * cos(q) - oy * sin(q)
            let ry = ox * sin(q) + oy * cos(q)
            let pra = ra + rx / cosd
            let pdec = dec + ry
            let aa = Astro.altAz(ra: pra, dec: pdec, jd: jd, lat: observer.latitude, lon: observer.longitude)
            if !cone.allows(aa.az) || aa.alt <= observer.minAltitude {
                blocked += 1
            } else if let skyline {
                let index = Int(aa.az.rounded(.down)) % 360
                if aa.alt <= skyline[index] {
                    blocked += 1
                }
            } else if horizon.blocks(alt: aa.alt, az: aa.az) {
                blocked += 1
            }
        }
        return (Double(blocked) / Double(frameGrid.count), centre.alt, centre.az)
    }

    /// Plans one target across tonight's dark window. The cone is the hard azimuth fence (nothing outside it
    /// is counted); the frame-vs-treeline test is the altitude cutoff inside it.
    static func plan(name: String, common: String, ra: Double, dec: Double, observer: Observer,
                     horizon: Horizon, fov: (w: Double, h: Double), maxBlocked: Double,
                     cone: AzCone = AzCone(), from: Date = Date(),
                     darkness: (start: Date, end: Date)? = nil, skyline: [Double]? = nil, rotation: Double = 0) -> TargetPlan {
        guard let dark = darkness ?? darkWindow(from: from, observer: observer) else {
            return TargetPlan(name: name, common: common, ra: ra, dec: dec, windows: [], totalMinutes: 0,
                              maxAltitude: 0, moonSeparation: 0, track: [])
        }
        let step = 60.0
        var windows: [SkyWindow] = []
        var track: [(Date, Double, Double)] = []
        var openStart: Date?
        var openMax = 0.0
        var maxAlt = -90.0
        func frameIsClear(_ date: Date) -> Bool {
            blockedShare(ra: ra, dec: dec, jd: Astro.julianDate(date), fov: fov,
                         observer: observer, horizon: horizon, cone: cone, skyline: skyline, rotation: rotation).share <= maxBlocked
        }
        var previous = dark.start
        var t = dark.start
        while true {
            let jd = Astro.julianDate(t)
            let b = blockedShare(ra: ra, dec: dec, jd: jd, fov: fov, observer: observer, horizon: horizon, cone: cone, skyline: skyline, rotation: rotation)
            track.append((t, b.centreAlt, b.centreAz))
            maxAlt = max(maxAlt, b.centreAlt)
            // primary: the target's azimuth must be inside the cone; secondary: the frame clear of the trees
            let clear = cone.allows(b.centreAz) && b.share <= maxBlocked
            if clear {
                if openStart == nil { openStart = boundary(from: previous, to: t, initiallyClear: false, clear: frameIsClear); openMax = b.centreAlt }
                openMax = max(openMax, b.centreAlt)
            } else if let s = openStart {
                windows.append(SkyWindow(start: s, end: boundary(from: previous, to: t, initiallyClear: true, clear: frameIsClear), maxAltitude: openMax))
                openStart = nil
            }
            if t == dark.end { break }
            previous = t
            t = min(t.addingTimeInterval(step), dark.end)
        }
        if let s = openStart { windows.append(SkyWindow(start: s, end: dark.end, maxAltitude: openMax)) }
        let total = windows.reduce(0) { $0 + $1.minutes }
        let moon = Astro.moon(Astro.julianDate(dark.start))
        let sep = SkyCatalog.separation(ra, dec, moon.ra, moon.dec)
        return TargetPlan(name: name, common: common, ra: ra, dec: dec, windows: windows,
                          totalMinutes: total, maxAltitude: maxAlt, moonSeparation: sep,
                          track: track.map { (time: $0.0, alt: $0.1, az: $0.2) })
    }

    /// Ranks the catalogue's objects by how long they are in view tonight, longest first. Only objects with
    /// at least `minMinutes` of clear sky are returned.
    static func inViewTonight(observer: Observer, horizon: Horizon, fov: (w: Double, h: Double),
                              maxBlocked: Double, cone: AzCone = AzCone(), minMinutes: Int = 1, limit: Int = .max,
                              from: Date = Date()) -> [TargetPlan] {
        guard let dark = darkWindow(from: from, observer: observer) else { return [] }
        let skyline = (0..<360).map { horizon.altitude(at: Double($0)) }
        var plans: [TargetPlan] = []
        for o in SkyCatalog.objects {
            let p = plan(name: o.name, common: o.common, ra: o.ra, dec: o.dec, observer: observer,
                         horizon: horizon, fov: fov, maxBlocked: maxBlocked, cone: cone, from: from, darkness: dark, skyline: skyline)
            if p.totalMinutes >= minMinutes { plans.append(p) }
        }
        plans.sort { $0.totalMinutes != $1.totalMinutes ? $0.totalMinutes > $1.totalMinutes : $0.maxAltitude > $1.maxAltitude }
        return Array(plans.prefix(limit))
    }
}
