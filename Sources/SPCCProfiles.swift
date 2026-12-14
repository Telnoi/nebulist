// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation

struct SPCCOptics: Codable, Equatable {
    enum Mode: String, CaseIterable, Identifiable, Codable {
        case generic = "Generic colour camera"
        case osc = "One-shot colour camera"
        case mono = "Monochrome camera with RGB filters"
        var id: String { rawValue }
    }

    var mode: Mode = .generic
    var monoSensor = ""
    var oscSensor = ""
    var redFilter = ""
    var greenFilter = ""
    var blueFilter = ""
    var colourFilter = ""
    var lowPassFilter = ""
}

final class SPCCProfiles {
    static let directoryKey = "spccResponseDirectory"
    private static let cache = NSCache<NSString, SPCCProfiles>()

    struct Curve {
        let wavelength: [Double]
        let response: [Double]

        func at(_ x: Double) -> Double {
            guard let first = wavelength.first, let last = wavelength.last, x >= first, x <= last else { return 0 }
            var lower = 0, upper = wavelength.count - 1
            while upper - lower > 1 {
                let mid = (lower + upper) / 2
                if x < wavelength[mid] { upper = mid } else { lower = mid }
            }
            let t = (x - wavelength[lower]) / (wavelength[upper] - wavelength[lower])
            return response[lower] + t * (response[upper] - response[lower])
        }
    }

    private struct Entry: Decodable {
        struct Wavelength: Decodable { let value: [Double]; let units: String }
        struct Values: Decodable { let value: [Double]; let range: Double? }
        let name: String
        let model: String
        let type: String
        let channel: String?
        let wavelength: Wavelength
        let values: Values

        var curve: Curve? {
            guard wavelength.value.count == values.value.count else { return nil }
            let unit: Double
            switch wavelength.units.lowercased() {
            case "nanometer", "nanometers", "nm": unit = 1
            case "angstrom", "angstroms", "å": unit = 0.1
            case "um", "µm", "micron": unit = 1000
            default: return nil
            }
            let range = max(values.range ?? 1, 1)
            let pairs = zip(wavelength.value, values.value).filter { $0.isFinite && $1.isFinite }
                .sorted { $0.0 < $1.0 }
            var wave: [Double] = [], signal: [Double] = []
            for (x, y) in pairs where x * unit != wave.last {
                wave.append(x * unit)
                signal.append(max(0, y / range))
            }
            guard wave.count >= 2 else { return nil }
            return Curve(wavelength: wave, response: signal)
        }
    }

    static var directory: String {
        if let configured = UserDefaults.standard.string(forKey: directoryKey), !configured.isEmpty { return configured }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [home + "/Library/Application Support/org.siril.Siril/siril-spcc-database",
                home + "/Library/Application Support/Siril/siril-spcc-database",
                home + "/.local/share/siril/siril-spcc-database"].first { FileManager.default.fileExists(atPath: $0) } ?? ""
    }

    static func load(directory: String) -> SPCCProfiles {
        let key = directory as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let profiles = SPCCProfiles(directory: directory)
        if !profiles.entries.isEmpty { cache.setObject(profiles, forKey: key) }
        return profiles
    }

    private let entries: [Entry]
    private static let channels = ["RED", "GREEN", "BLUE"]

    private init(directory: String) {
        guard !directory.isEmpty else { entries = []; return }
        let root = URL(fileURLWithPath: directory)
        let folders = ["mono_sensors", "osc_sensors", "mono_filters", "osc_filters", "wb_refs"]
        let decoder = JSONDecoder()
        entries = folders.flatMap { folder -> [Entry] in
            let files = (try? FileManager.default.contentsOfDirectory(at: root.appendingPathComponent(folder),
                            includingPropertiesForKeys: nil)) ?? []
            return files.filter { $0.pathExtension.lowercased() == "json" }.flatMap { url -> [Entry] in
                guard let data = try? Data(contentsOf: url) else { return [] }
                return (try? decoder.decode([Entry].self, from: data)) ?? []
            }
        }
    }

    private func names(_ matches: (Entry) -> Bool) -> [String] {
        Array(Set(entries.filter(matches).map(\.name)))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var monoSensors: [String] { names { $0.type == "MONO_SENSOR" } }
    var oscSensors: [String] {
        let grouped = Dictionary(grouping: entries.filter { $0.type == "OSC_SENSOR" }, by: \.model)
        return grouped.keys.filter { model in
            let channels = Set(grouped[model]?.compactMap(\.channel) ?? [])
            return Self.channels.allSatisfy(channels.contains)
        }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func monoFilters(channel: String) -> [String] {
        names { $0.type == "MONO_FILTER" && ($0.channel == channel || $0.channel == nil) }
    }

    var oscFilters: [String] { names { $0.type == "OSC_FILTER" } }
    var lowPassFilters: [String] { names { $0.type == "OSC_LPF" || $0.type == "LPF" } }

    struct Response {
        let weights: [[Double]]
        let whiteFlux: [Double]
        let label: String

        func flux(_ spectrum: [Float]) -> [Double] {
            weights.map { band in
                zip(band, spectrum).reduce(0.0) { $0 + $1.0 * Double(max(0, $1.1)) }
            }
        }
    }

    func response(for optics: SPCCOptics, white: WhiteReference) throws -> Response? {
        guard optics.mode != .generic else { return nil }
        func required(_ type: String, name: String, channel: String? = nil, useModel: Bool = false) throws -> Curve {
            guard let curve = entries.first(where: { entry in
                entry.type == type && (useModel ? entry.model : entry.name) == name
                    && (channel == nil || entry.channel == channel || (!useModel && entry.channel == nil))
            })?.curve else {
                throw ImageFileError.unsupported(LS("Select a valid SPCC sensor and filters from the response database. Missing response: {0}", name))
            }
            return curve
        }

        let sensors: [Curve]
        let filters: [[Curve]]
        let label: String
        switch optics.mode {
        case .generic:
            return nil
        case .mono:
            let sensor = try required("MONO_SENSOR", name: optics.monoSensor)
            sensors = [sensor, sensor, sensor]
            let filterNames = [optics.redFilter, optics.greenFilter, optics.blueFilter]
            filters = try zip(filterNames, Self.channels).map { name, channel in
                try name.isEmpty ? [] : [required("MONO_FILTER", name: name, channel: channel)]
            }
            label = ([optics.monoSensor] + filterNames).filter { !$0.isEmpty }.joined(separator: " / ")
        case .osc:
            sensors = try Self.channels.map { try required("OSC_SENSOR", name: optics.oscSensor, channel: $0, useModel: true) }
            let filterNames = [optics.colourFilter, optics.lowPassFilter].filter { !$0.isEmpty }
            let curves = try filterNames.map { name -> Curve in
                guard let curve = entries.first(where: {
                    $0.name == name && ["OSC_FILTER", "OSC_LPF", "LPF"].contains($0.type)
                })?.curve else { throw ImageFileError.unsupported(LS("SPCC filter response is missing: {0}", name)) }
                return curve
            }
            filters = Array(repeating: curves, count: 3)
            label = ([optics.oscSensor] + filterNames).joined(separator: " / ")
        }

        let wavelength = (0..<343).map { Double(GaiaLocal.spectrumStart) + Double($0) * Double(GaiaLocal.spectrumStep) }
        let weights = zip(sensors, filters).map { sensor, bandFilters in
            wavelength.map { x in bandFilters.reduce(x * sensor.at(x)) { $0 * $1.at(x) } }
        }
        let whiteCurve = entries.first {
            $0.type == "WB_REF" && (white == .averageGalaxy ? $0.model == "avgspiral" : $0.name == "Star, type G2(v)")
        }?.curve
        let reference = wavelength.map { x -> Double in
            if let whiteCurve { return whiteCurve.at(x) }
            let temperature = white.temperature ?? 4500
            return 1 / (pow(x / 550, 5) * expm1(1.438_776_9e7 / (x * temperature)))
        }
        let whiteFlux = weights.map { band in zip(band, reference).reduce(0.0) { $0 + $1.0 * $1.1 } }
        guard whiteFlux.allSatisfy({ $0.isFinite && $0 > 0 }) else {
            throw ImageFileError.unsupported(LS("The selected sensor and filters have no response in one or more channels."))
        }
        return Response(weights: weights, whiteFlux: whiteFlux, label: label)
    }
}
