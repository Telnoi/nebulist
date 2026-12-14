// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation

/// A typed parameter value (number, bool or enum string), stored in the settings.
enum RCValue: Equatable, Codable, Hashable {
    case number(Double)
    case bool(Bool)
    case string(String)

    init(any: Any?) {
        if let b = any as? Bool, (any as? NSNumber).map({ CFGetTypeID($0) == CFBooleanGetTypeID() }) ?? true {
            self = .bool(b)
        } else if let n = any as? NSNumber {
            self = .number(n.doubleValue)
        } else if let s = any as? String {
            self = .string(s)
        } else {
            self = .number(0)
        }
    }

    var number: Double {
        switch self {
        case .number(let d): return d
        case .bool(let b): return b ? 1 : 0
        case .string(let s): return Double(s) ?? 0
        }
    }

    var bool: Bool {
        switch self {
        case .bool(let b): return b
        case .number(let d): return d != 0
        case .string(let s): return !s.isEmpty && s != "0" && s.lowercased() != "false"
        }
    }

    var string: String {
        switch self {
        case .string(let s): return s
        case .number(let d): return d == d.rounded() ? String(Int(d)) : String(d)
        case .bool(let b): return b ? "true" : "false"
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let d = try? c.decode(Double.self) { self = .number(d) }
        else { self = .string(try c.decode(String.self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .number(let d): try c.encode(d)
        case .bool(let b): try c.encode(b)
        case .string(let s): try c.encode(s)
        }
    }
}

struct RCOption: Hashable {
    let value: String
    let label: String
}

struct RCParameter: Identifiable {
    let name: String
    let label: String
    let flag: String?
    let description: String
    let type: String          // float | int | bool | enum
    let precision: Int
    let defaultValue: RCValue
    let min: Double?
    let max: Double?
    let unit: String
    let logarithmic: Bool
    let disabledIf: String?
    let disabledValue: RCValue?
    let visibleIf: String?
    let guiOnly: Bool
    let options: [RCOption]
    var id: String { name }
}

struct RCGroup: Identifiable {
    let name: String
    let label: String
    let description: String
    let visibleIf: String?
    let params: [String]
    let modes: [String]
    var id: String { name }
}

struct RCMode: Identifiable {
    let name: String
    let flag: String
    let label: String
    let description: String
    let pins: [String: RCValue]
    var id: String { name }
}

/// The self-describing parameter document of one rc-astro product.
struct RCProduct {
    let key: String
    let displayName: String
    let mlVersion: String
    let licenseValid: Bool?
    let licenseText: String
    let parameters: [RCParameter]
    let groups: [RCGroup]
    let modes: [RCMode]

    func param(_ name: String) -> RCParameter? { parameters.first { $0.name == name } }
    func mode(_ name: String) -> RCMode? { modes.first { $0.name == name } }

    /// Groups to show; falls back to one "Parameters" group (section 4 of the guide).
    var layout: [RCGroup] {
        if !groups.isEmpty { return groups }
        return [RCGroup(name: "parameters", label: LS("Parameters"), description: "", visibleIf: nil,
                        params: parameters.map(\.name), modes: modes.map(\.name))]
    }

    static func parse(_ data: Data) -> RCProduct? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let params: [RCParameter] = (root["parameters"] as? [[String: Any]] ?? []).compactMap { p in
            guard let name = p["name"] as? String else { return nil }
            let type = (p["type"] as? String) ?? "float"
            let opts: [RCOption] = (p["options"] as? [Any] ?? []).map { o in
                if let d = o as? [String: Any] {
                    let v = RCValue(any: d["value"] ?? d["name"] ?? d["label"]).string
                    let l = (d["label"] as? String) ?? (d["name"] as? String) ?? v
                    return RCOption(value: v, label: l)
                }
                let v = RCValue(any: o).string
                return RCOption(value: v, label: v)
            }
            var def = RCValue(any: p["default"])
            if type == "bool" { def = .bool(def.bool) }
            if type == "enum" { def = .string(def.string) }
            return RCParameter(
                name: name,
                label: (p["label"] as? String) ?? name,
                flag: p["flag"] as? String,
                description: (p["description"] as? String) ?? "",
                type: type,
                precision: (p["precision"] as? NSNumber)?.intValue ?? (type == "int" ? 0 : 2),
                defaultValue: def,
                min: (p["min"] as? NSNumber)?.doubleValue,
                max: (p["max"] as? NSNumber)?.doubleValue,
                unit: (p["unit"] as? String) ?? "",
                logarithmic: (p["logarithmic"] as? Bool) ?? false,
                disabledIf: p["disabledIf"] as? String,
                disabledValue: p["disabledValue"].map { RCValue(any: $0) },
                visibleIf: p["visibleIf"] as? String,
                guiOnly: (p["guiOnly"] as? Bool) ?? (p["flag"] == nil),
                options: opts)
        }
        let groups: [RCGroup] = (root["groups"] as? [[String: Any]] ?? []).compactMap { g in
            guard let name = g["name"] as? String else { return nil }
            return RCGroup(name: name, label: (g["label"] as? String) ?? name,
                           description: (g["description"] as? String) ?? "",
                           visibleIf: g["visibleIf"] as? String,
                           params: g["params"] as? [String] ?? [],
                           modes: g["modes"] as? [String] ?? [])
        }
        let modes: [RCMode] = (root["modes"] as? [[String: Any]] ?? []).compactMap { m in
            guard let name = m["name"] as? String, let flag = m["flag"] as? String else { return nil }
            var pins: [String: RCValue] = [:]
            for (k, v) in (m["pins"] as? [String: Any] ?? [:]) { pins[k] = RCValue(any: v) }
            return RCMode(name: name, flag: flag, label: (m["label"] as? String) ?? name,
                          description: (m["description"] as? String) ?? "", pins: pins)
        }
        let license = root["license"] as? [String: Any]
        let ml: String = {
            if let n = root["mlVersion"] as? NSNumber { return n.stringValue }
            return (root["mlVersion"] as? String) ?? ""
        }()
        return RCProduct(
            key: (root["key"] as? String) ?? "",
            displayName: (root["displayName"] as? String) ?? (root["name"] as? String) ?? "",
            mlVersion: ml,
            licenseValid: license?["valid"] as? Bool,
            licenseText: (license?["status"] as? String) ?? (license?["message"] as? String) ?? "",
            parameters: params, groups: groups, modes: modes)
    }
}

/// The user's choices for one product.
struct RCSettings: Codable, Equatable {
    var values: [String: RCValue] = [:]
    var mode: String? = nil
}

enum RCLogic {
    /// Current value of a parameter (mode pin > disabledIf > user value > default).
    static func value(_ p: RCParameter, product: RCProduct, settings: RCSettings) -> RCValue {
        if let m = settings.mode, let mode = product.mode(m), let pin = mode.pins[p.name] { return pin }
        if let cond = p.disabledIf, evaluate(cond, product: product, settings: settings) {
            return p.disabledValue ?? p.defaultValue
        }
        return settings.values[p.name] ?? p.defaultValue
    }

    static func isPinned(_ p: RCParameter, product: RCProduct, settings: RCSettings) -> Bool {
        if let m = settings.mode, let mode = product.mode(m), mode.pins[p.name] != nil { return true }
        if let cond = p.disabledIf, evaluate(cond, product: product, settings: settings) { return true }
        return false
    }

    static func isVisible(_ expr: String?, product: RCProduct, settings: RCSettings) -> Bool {
        guard let e = expr, !e.trimmingCharacters(in: .whitespaces).isEmpty else { return true }
        return evaluate(e, product: product, settings: settings)
    }

    /// Builds the options for the command line (section 8 of the guide).
    static func arguments(product: RCProduct, settings: RCSettings) -> [String] {
        var args: [String] = []
        let mode = settings.mode.flatMap { product.mode($0) }
        if let mode { args.append(mode.flag) }
        for p in product.parameters {
            // NoiseXTerminator uses visibleIf to declare which overlapping noise bands are active.
            // Keep hidden slider values in settings so they return when the separation mode changes.
            guard let flag = p.flag, !p.guiOnly,
                  product.key != "nxt" || isVisible(p.visibleIf, product: product, settings: settings) else { continue }
            if let mode, mode.pins[p.name] != nil { continue }
            if let cond = p.disabledIf, evaluate(cond, product: product, settings: settings) { continue }
            let v = settings.values[p.name] ?? p.defaultValue
            if v == p.defaultValue { continue }
            switch p.type {
            case "bool":
                if v.bool { args.append(flag) } else { args.append("\(flag)=false") }
            case "int":
                args += [flag, String(Int(v.number.rounded()))]
            case "enum":
                args += [flag, v.string]
            default:
                args += [flag, String(format: "%.\(max(0, p.precision))f", v.number)]
            }
        }
        return args
    }

    // MARK: Expressions: identifiers with ! && || and parentheses

    static func evaluate(_ expr: String, product: RCProduct, settings: RCSettings) -> Bool {
        var tokens: [String] = []
        var cur = ""
        let chars = Array(expr)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "&" || c == "|" {
                if !cur.isEmpty { tokens.append(cur); cur = "" }
                if i + 1 < chars.count && chars[i + 1] == c { tokens.append(String([c, c])); i += 2; continue }
                tokens.append(String(c)); i += 1; continue
            }
            if c == "!" || c == "(" || c == ")" {
                if !cur.isEmpty { tokens.append(cur); cur = "" }
                tokens.append(String(c)); i += 1; continue
            }
            if c == " " || c == "\t" {
                if !cur.isEmpty { tokens.append(cur); cur = "" }
                i += 1; continue
            }
            cur.append(c); i += 1
        }
        if !cur.isEmpty { tokens.append(cur) }

        var pos = 0
        func ident(_ name: String) -> Bool {
            if settings.mode == name { return true }
            guard let p = product.param(name) else { return false }
            let v = settings.values[p.name] ?? p.defaultValue
            if let m = settings.mode, let mode = product.mode(m), let pin = mode.pins[p.name] { return pin.bool }
            return v.bool
        }
        func primary() -> Bool {
            guard pos < tokens.count else { return false }
            let t = tokens[pos]; pos += 1
            if t == "!" { return !primary() }
            if t == "(" {
                let v = orExpr()
                if pos < tokens.count && tokens[pos] == ")" { pos += 1 }
                return v
            }
            return ident(t)
        }
        func andExpr() -> Bool {
            var v = primary()
            while pos < tokens.count && tokens[pos] == "&&" { pos += 1; let r = primary(); v = v && r }
            return v
        }
        func orExpr() -> Bool {
            var v = andExpr()
            while pos < tokens.count && tokens[pos] == "||" { pos += 1; let r = andExpr(); v = v || r }
            return v
        }
        return orExpr()
    }
}
