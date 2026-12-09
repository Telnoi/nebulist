// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation
import Combine

// MARK: - Smart telescopes (Control)
//
// Optional, off by default. When turned on in Settings, a Control category appears above Workflow: the
// night planner (what is in view over your horizon tonight, and exactly when), the cloud and Moon
// forecast, the horizon you trace from a photo, and direct control of a Vaonis Vespera.
//
// Vaonis does not support third-party control, so the Vespera driver speaks to the telescope over its own
// local Wi-Fi, the way the open-source pyvaonis project does. It is unofficial: it may stop working after
// a Vespera software update, and Vaonis gives no support for it. The planner, forecast and horizon work
// for any telescope and carry no such risk.

/// A smart telescope model and the field of view of its camera.
enum ScopeModel: String, CaseIterable, Identifiable, Codable {
    case passengers, vespera, vesperaII, vesperaIII, vesperaPro, vesperaPro2, stellina
    var id: String { rawValue }

    var name: String {
        switch self {
        case .passengers: return "Vespera Passengers"
        case .vespera: return "Vespera (first)"
        case .vesperaII: return "Vespera II"
        case .vesperaIII: return "Vespera III"
        case .vesperaPro: return "Vespera Pro"
        case .vesperaPro2: return "Vespera Pro 2"
        case .stellina: return "Stellina"
        }
    }

    /// The native field of view (width × height, degrees).
    var fov: (w: Double, h: Double) {
        switch self {
        case .passengers: return (2.4, 1.8)
        case .vespera: return (1.6, 0.9)
        case .vesperaII, .vesperaIII: return (2.5, 1.4)
        case .vesperaPro, .vesperaPro2: return (1.6, 1.6)
        case .stellina: return (1.0, 0.7)
        }
    }

    /// The largest field of view with the live mosaic (CovalENS), where published; else nil.
    var mosaicFov: (w: Double, h: Double)? {
        switch self {
        case .passengers: return (4.8, 3.6)
        case .vesperaII, .vesperaIII: return (4.3, 2.4)
        case .vesperaPro, .vesperaPro2: return (3.2, 3.2)
        case .vespera: return (3.2, 1.8)
        case .stellina: return (2.0, 1.4)
        }
    }

    /// The largest field the mosaic can reach (CovalENS enlarges the field to up to four times the area of
    /// the native frame, i.e. twice in each direction, and the frame can be rotated). Always defined.
    var maxMosaic: (w: Double, h: Double) { mosaicFov ?? (fov.w * 2, fov.h * 2) }

    /// The identifier Vaonis's own software uses for the model (for the local control protocol).
    var vaonisKind: String {
        switch self {
        case .passengers: return "vespera"      // Passengers is a Vespera (first) variant
        case .vespera: return "vespera"
        case .vesperaII: return "vespera2"
        case .vesperaIII: return "vespera3"
        case .vesperaPro: return "vesperapro"
        case .vesperaPro2: return "vesperapro2"
        case .stellina: return "stellina"
        }
    }
}

/// An azimuth window (degrees, clockwise from `start` to `end`): the sector of the compass the telescope is
/// allowed to shoot in. It is the hard start/stop fence — nothing outside it is captured — with the traced
/// treeline as the altitude cutoff inside it. A full turn (span 360°) means no azimuth limit.
struct AzCone: Equatable, Codable {
    var start = 0.0
    var end = 360.0
    /// Width of the allowed sector, degrees (360 when it is a full turn).
    var span: Double {
        let s = (end - start).truncatingRemainder(dividingBy: 360)
        let v = s < 0 ? s + 360 : s
        return v == 0 ? 360 : v
    }
    var isFull: Bool { span >= 359.5 }
    /// True when an azimuth lies inside the allowed sector.
    func allows(_ az: Double) -> Bool {
        if isFull { return true }
        let a = (((az - start).truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360)
        return a <= span
    }
}

/// Where the user observes from, and which parts of the sky are worth capturing.
struct Observer: Equatable, Codable {
    /// Degrees, north positive.
    var latitude = 50.0
    /// Degrees, east positive.
    var longitude = 8.0
    /// Metres above sea level (small effect; for refraction at the horizon).
    var elevation = 100.0
    /// The lowest altitude worth imaging at (horizon haze and air mass below it).
    var minAltitude = 20.0
}

/// The Control feature's settings, shared across its views and the planner. Stored in UserDefaults so it
/// is remembered and reachable without a View.
@MainActor final class ScopeSettings: ObservableObject {
    static let shared = ScopeSettings()
    private let d = UserDefaults.standard

    @Published var enabled: Bool { didSet { d.set(enabled, forKey: "scopeEnabled") } }
    @Published var model: ScopeModel { didSet { d.set(model.rawValue, forKey: "scopeModel") } }
    @Published var useMosaic: Bool { didSet { d.set(useMosaic, forKey: "scopeUseMosaic") } }
    @Published var observer: Observer { didSet { if let e = try? JSONEncoder().encode(observer) { d.set(e, forKey: "scopeObserver") } } }
    /// How much of the frame may be behind the horizon (trees) before a target counts as blocked.
    @Published var blockedFraction: Double { didSet { d.set(blockedFraction, forKey: "scopeBlockedFraction") } }
    /// The telescope's address on its own Wi-Fi (the default is Vaonis's fixed address).
    @Published var host: String { didSet { d.set(host, forKey: "scopeHost") } }
    /// The authentication key the Vespera driver signs its requests with (see VesperaClient); the user
    /// supplies it, Nebulist ships none.
    @Published var authKey: String { didSet { d.set(authKey, forKey: "scopeAuthKey") } }
    /// The allowed azimuth sector (the hard shooting fence). Start/end stored separately so old settings
    /// without them still load.
    @Published var coneStart: Double { didSet { d.set(coneStart, forKey: "scopeConeStart") } }
    @Published var coneEnd: Double { didSet { d.set(coneEnd, forKey: "scopeConeEnd") } }
    /// Park the arm automatically once the night's planned windows are finished.
    @Published var parkWhenDone: Bool { didSet { d.set(parkWhenDone, forKey: "scopeParkWhenDone") } }

    private init() {
        enabled = d.bool(forKey: "scopeEnabled")
        model = ScopeModel(rawValue: d.string(forKey: "scopeModel") ?? "") ?? .passengers
        useMosaic = d.bool(forKey: "scopeUseMosaic")
        observer = (d.data(forKey: "scopeObserver").flatMap { try? JSONDecoder().decode(Observer.self, from: $0) }) ?? Observer()
        blockedFraction = d.object(forKey: "scopeBlockedFraction") as? Double ?? 0.05
        host = d.string(forKey: "scopeHost") ?? "10.0.0.1"
        authKey = d.string(forKey: "scopeAuthKey") ?? ""
        coneStart = d.object(forKey: "scopeConeStart") as? Double ?? 0
        coneEnd = d.object(forKey: "scopeConeEnd") as? Double ?? 360
        parkWhenDone = d.bool(forKey: "scopeParkWhenDone")
    }

    /// The allowed azimuth sector as a value type the planner and the watcher can use off the main actor.
    var cone: AzCone { AzCone(start: coneStart, end: coneEnd) }

    /// The field of view in use (native, or the mosaic when turned on and known), degrees.
    var fov: (w: Double, h: Double) {
        if useMosaic, let m = model.mosaicFov { return m }
        return model.fov
    }
}

// MARK: - Celestial coordinates
//
// Enough positional astronomy to plan a night: where a point of the sky is in the observer's sky (altitude
// and azimuth) at a given time, the Sun for twilight, and the Moon for its light. Low precision (a few
// arcminutes for the Moon), which is far better than the horizon and framing need.

enum Astro {
    static let deg = Double.pi / 180

    /// Julian Date (days) for a moment in UTC.
    static func julianDate(_ date: Date) -> Double {
        date.timeIntervalSince1970 / 86400 + 2440587.5
    }

    /// Greenwich mean sidereal time, degrees.
    static func gmst(_ jd: Double) -> Double {
        let t = jd - 2451545.0
        return (280.46061837 + 360.98564736629 * t).truncatingRemainder(dividingBy: 360)
    }

    /// Local sidereal time, degrees, at an east longitude.
    static func lst(_ jd: Double, longitude: Double) -> Double {
        ((gmst(jd) + longitude).truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
    }

    /// Altitude and azimuth (degrees; azimuth from north through east) of an equatorial position.
    static func altAz(ra: Double, dec: Double, jd: Double, lat: Double, lon: Double) -> (alt: Double, az: Double) {
        let lstDeg = lst(jd, longitude: lon)
        let h = ((lstDeg - ra).truncatingRemainder(dividingBy: 360)) * deg
        let d = dec * deg, p = lat * deg
        let sinAlt = sin(d) * sin(p) + cos(d) * cos(p) * cos(h)
        let alt = asin(max(-1, min(1, sinAlt)))
        let cosAz = (sin(d) - sin(p) * sinAlt) / max(1e-9, cos(p) * cos(alt))
        var az = acos(max(-1, min(1, cosAz)))
        if sin(h) > 0 { az = 2 * Double.pi - az }
        return (alt / deg, az / deg)
    }

    /// The Sun's equatorial position (low precision), degrees.
    static func sun(_ jd: Double) -> (ra: Double, dec: Double) {
        let n = jd - 2451545.0
        let L = (280.460 + 0.9856474 * n).truncatingRemainder(dividingBy: 360)
        let g = (357.528 + 0.9856003 * n).truncatingRemainder(dividingBy: 360) * deg
        let lambda = (L + 1.915 * sin(g) + 0.020 * sin(2 * g)) * deg
        let eps = (23.439 - 0.0000004 * n) * deg
        let ra = atan2(cos(eps) * sin(lambda), cos(lambda)) / deg
        let dec = asin(sin(eps) * sin(lambda)) / deg
        return ((ra + 360).truncatingRemainder(dividingBy: 360), dec)
    }

    /// The Moon's equatorial position and distance (Earth radii), low precision (Schlyter), good to a few
    /// arcminutes — ample for its altitude and its distance from a target.
    static func moon(_ jd: Double) -> (ra: Double, dec: Double, elongation: Double, illumination: Double) {
        let d = jd - 2451543.5
        func norm(_ x: Double) -> Double { let m = x.truncatingRemainder(dividingBy: 360); return m < 0 ? m + 360 : m }
        // Moon elements
        let N = norm(125.1228 - 0.0529538083 * d) * deg
        let i = 5.1454 * deg
        let w = norm(318.0634 + 0.1643573223 * d) * deg
        let a = 60.2666
        let e = 0.054900
        let M = norm(115.3654 + 13.0649929509 * d) * deg
        // Sun elements (for perturbations and elongation)
        let Ms = norm(356.0470 + 0.9856002585 * d) * deg
        let ws = norm(282.9404 + 4.70935e-5 * d)
        let Ls = norm(ws + Ms / deg)
        // eccentric anomaly
        var E = M + e * sin(M) * (1 + e * cos(M))
        for _ in 0..<6 { E -= (E - e * sin(E) - M) / (1 - e * cos(E)) }
        let xv = a * (cos(E) - e), yv = a * (sqrt(1 - e * e) * sin(E))
        let v = atan2(yv, xv), r = hypot(xv, yv)
        // position in the ecliptic
        let xh = r * (cos(N) * cos(v + w) - sin(N) * sin(v + w) * cos(i))
        let yh = r * (sin(N) * cos(v + w) + cos(N) * sin(v + w) * cos(i))
        let zh = r * (sin(v + w) * sin(i))
        var lon = atan2(yh, xh) / deg
        var lat = atan2(zh, hypot(xh, yh)) / deg
        // main perturbations
        let Lm = norm(N / deg + w / deg + v / deg)
        let D = norm(Lm - Ls) * deg
        let F = norm(Lm - N / deg) * deg
        lon += -1.274 * sin((M - 2 * D)) // evection... (M here already defined; use angles)
        lon += +0.658 * sin(2 * D)
        lon += -0.186 * sin(Ms)
        lon += -0.059 * sin(2 * M - 2 * D)
        lon += -0.057 * sin(M - 2 * D + Ms)
        lon += +0.053 * sin(M + 2 * D)
        lon += +0.046 * sin(2 * D - Ms)
        lon += +0.041 * sin(M - Ms)
        lon += -0.035 * sin(D)
        lon += -0.031 * sin(M + Ms)
        lat += -0.173 * sin(F - 2 * D)
        lat += -0.055 * sin(M - F - 2 * D)
        lat += -0.046 * sin(M + F - 2 * D)
        lat += +0.033 * sin(F + 2 * D)
        let eps = (23.4393 - 3.563e-7 * d) * deg
        let lr = lon * deg, br = lat * deg
        let xe = cos(br) * cos(lr)
        let ye = cos(br) * sin(lr) * cos(eps) - sin(br) * sin(eps)
        let ze = cos(br) * sin(lr) * sin(eps) + sin(br) * cos(eps)
        let ra = norm(atan2(ye, xe) / deg)
        let dec = atan2(ze, hypot(xe, ye)) / deg
        // elongation from the Sun → illuminated fraction
        let s = sun(jd)
        let elong = SkyCatalog.separation(ra, dec, s.ra, s.dec)
        let illum = (1 - cos(elong * deg)) / 2
        return (ra, dec, elong, illum)
    }

    /// A short name for the Moon's phase from the Sun–Moon elongation and whether it is waxing.
    static func moonPhaseName(illumination: Double, waxing: Bool) -> String {
        switch illumination {
        case ..<0.03: return LS("new moon")
        case ..<0.47: return waxing ? LS("waxing crescent") : LS("waning crescent")
        case ..<0.53: return waxing ? LS("first quarter") : LS("last quarter")
        case ..<0.97: return waxing ? LS("waxing gibbous") : LS("waning gibbous")
        default: return LS("full moon")
        }
    }
}
