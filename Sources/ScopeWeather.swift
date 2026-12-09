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

// MARK: - Cloud, seeing and Moon forecast
//
// The clouds come from Open-Meteo (free, no account): low, middle and high cloud separately, so thin high
// cloud can be told from a solid low deck. Seeing has no direct forecast; it is estimated from the wind
// high in the atmosphere (the jet stream), the main driver of steady or shaky stars, and marked as an
// estimate. The Moon is computed on the spot (altitude, phase, illumination, and its distance from the
// target), with no network.

struct NightHour: Identifiable {
    var id: Date { time }
    var time: Date
    var cloudLow: Double      // %
    var cloudMid: Double
    var cloudHigh: Double
    var cloudTotal: Double
    var humidity: Double      // %
    var dewSpread: Double     // °C, temperature − dew point (low: dew/frost risk on the lens)
    var wind: Double          // m/s at the ground
    var jetWind: Double       // m/s at 250 hPa, for the seeing estimate
    var moonAlt: Double       // ° (negative: below the horizon)

    /// A seeing estimate from the upper-level wind: light jet → steady, strong jet → poor. Arcseconds.
    var seeing: Double {
        // 0 m/s → ~1.0″, 50 m/s → ~4″, roughly linear; a rule of thumb, not a measurement.
        max(0.8, 0.9 + jetWind * 0.06)
    }
    var seeingLabel: String {
        switch seeing {
        case ..<1.5: return LS("excellent")
        case ..<2.2: return LS("good")
        case ..<3.2: return LS("average")
        default: return LS("poor")
        }
    }
    /// A one-glance verdict for the hour.
    var verdict: SkyVerdict {
        if cloudLow > 60 || cloudTotal > 85 { return .clouded }
        if cloudTotal > 40 || cloudHigh > 70 { return .mixed }
        if dewSpread < 2 { return .mixed }
        return .clear
    }
}

enum SkyVerdict { case clear, mixed, clouded }

struct MoonNow {
    var altitude: Double
    var illumination: Double
    var phase: String
    /// Distance from the target in degrees (nil when no target is set).
    var separation: Double?
    var up: Bool { altitude > 0 }
}

@MainActor final class WeatherModel: ObservableObject {
    @Published var hours: [NightHour] = []
    @Published var status: String?
    @Published var loading = false

    /// Fetches the forecast for the observer's location for the coming two nights.
    func load(observer: Observer) async {
        loading = true
        status = nil
        defer { loading = false }
        var c = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        c.queryItems = [
            .init(name: "latitude", value: String(format: "%.4f", observer.latitude)),
            .init(name: "longitude", value: String(format: "%.4f", observer.longitude)),
            .init(name: "hourly", value: "cloud_cover_low,cloud_cover_mid,cloud_cover_high,cloud_cover,"
                  + "relative_humidity_2m,temperature_2m,dew_point_2m,wind_speed_10m,wind_speed_250hPa"),
            .init(name: "wind_speed_unit", value: "ms"),
            .init(name: "forecast_days", value: "3"),
            .init(name: "timezone", value: "auto"),
        ]
        do {
            let (data, resp) = try await URLSession.shared.data(from: c.url!)
            guard (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false else {
                status = LS("The forecast could not be fetched."); return
            }
            let decoded = try JSONDecoder().decode(OpenMeteo.self, from: data)
            hours = decoded.toHours(observer: observer)
            if hours.isEmpty { status = LS("No forecast data for this location.") }
        } catch {
            status = error.localizedDescription
        }
    }

    /// The Moon right now for the observer, and its distance from a target when one is given.
    static func moon(observer: Observer, target: (ra: Double, dec: Double)?, date: Date = Date()) -> MoonNow {
        let jd = Astro.julianDate(date)
        let m = Astro.moon(jd)
        let before = Astro.moon(jd - 0.02).illumination
        let aa = Astro.altAz(ra: m.ra, dec: m.dec, jd: jd, lat: observer.latitude, lon: observer.longitude)
        let sep = target.map { SkyCatalog.separation(m.ra, m.dec, $0.ra, $0.dec) }
        return MoonNow(altitude: aa.alt, illumination: m.illumination,
                       phase: Astro.moonPhaseName(illumination: m.illumination, waxing: m.illumination > before),
                       separation: sep)
    }
}

/// The parts of Open-Meteo's answer that are used.
private struct OpenMeteo: Decodable {
    struct Hourly: Decodable {
        var time: [String]
        var cloud_cover_low: [Double]
        var cloud_cover_mid: [Double]
        var cloud_cover_high: [Double]
        var cloud_cover: [Double]
        var relative_humidity_2m: [Double]
        var temperature_2m: [Double]
        var dew_point_2m: [Double]
        var wind_speed_10m: [Double]
        var wind_speed_250hPa: [Double]?
    }
    var hourly: Hourly
    var utc_offset_seconds: Int

    func toHours(observer: Observer) -> [NightHour] {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd'T'HH:mm"
        fmt.timeZone = TimeZone(secondsFromGMT: utc_offset_seconds)
        var out: [NightHour] = []
        for i in hourly.time.indices {
            guard let t = fmt.date(from: hourly.time[i]) else { continue }
            let jd = Astro.julianDate(t)
            let m = Astro.moon(jd)
            let aa = Astro.altAz(ra: m.ra, dec: m.dec, jd: jd, lat: observer.latitude, lon: observer.longitude)
            out.append(NightHour(
                time: t,
                cloudLow: hourly.cloud_cover_low[i], cloudMid: hourly.cloud_cover_mid[i],
                cloudHigh: hourly.cloud_cover_high[i], cloudTotal: hourly.cloud_cover[i],
                humidity: hourly.relative_humidity_2m[i],
                dewSpread: hourly.temperature_2m[i] - hourly.dew_point_2m[i],
                wind: hourly.wind_speed_10m[i],
                jetWind: hourly.wind_speed_250hPa?[safe: i] ?? 0,
                moonAlt: aa.alt))
        }
        return out
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
