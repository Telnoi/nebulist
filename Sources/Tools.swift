// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation

enum ToolError: LocalizedError {
    case missing(String)
    case failed(String, Int32, String)
    case notLicensed(String)
    case noOutput(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .missing(let p): return "Tool not found: \(p). Check the path under Settings."
        case .failed(let t, let code, let tail): return "\(t) failed (exit \(code)). \(tail)"
        case .notLicensed(let t): return "\(t) is not licensed on this Mac. Activate it in AstroWizard, Siril or with rc-astro."
        case .noOutput(let t): return "\(t) finished but its output file was not found."
        case .cancelled: return "Cancelled"
        }
    }
}

/// Paths to the external programs (editable in Settings).
struct ToolPaths: Codable, Equatable {
    var graxpert = "/Applications/GraXpert.app/Contents/MacOS/GraXpert"
    var rcAstro = "/Applications/RC-Astro/CLI/rc-astro"
    var syqon = "/Applications/SyQonStarless.app/Contents/MacOS/SyQonStarless"
}

/// Runs a command-line program, streaming its output lines and stopping it on cancellation.
final class ToolProcess: @unchecked Sendable {
    private let process = Process()
    private let lock = NSLock()
    private var buffer = Data()
    private var errBuffer = Data()
    private var lastLines: [String] = []

    static func run(_ executable: String, _ args: [String], cwd: URL? = nil,
                    onLine: @escaping @Sendable (String) -> Void) async throws -> (code: Int32, tail: String) {
        guard FileManager.default.isExecutableFile(atPath: executable) else { throw ToolError.missing(executable) }
        let tp = ToolProcess()
        return try await withTaskCancellationHandler {
            try await tp.start(executable, args, cwd: cwd, onLine: onLine)
        } onCancel: {
            tp.terminate()
        }
    }

    private func tailText() -> String {
        lock.withLock { lastLines.suffix(4).joined(separator: " | ") }
    }

    private func terminate() {
        if process.isRunning { process.terminate() }
    }

    private func consume(_ data: Data, isError: Bool, onLine: (String) -> Void) {
        lock.lock()
        var lines: [String] = []
        if isError { errBuffer.append(data) } else { buffer.append(data) }
        while true {
            let b = isError ? errBuffer : buffer
            guard let nl = b.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) else { break }
            let lineData = b[b.startIndex..<nl]
            let rest = b[b.index(after: nl)...]
            if isError { errBuffer = Data(rest) } else { buffer = Data(rest) }
            let line = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            if !line.isEmpty { lines.append(line) }
        }
        lastLines.append(contentsOf: lines)
        if lastLines.count > 12 { lastLines.removeFirst(lastLines.count - 12) }
        lock.unlock()
        for l in lines { onLine(l) }
    }

    private func start(_ executable: String, _ args: [String], cwd: URL?,
                       onLine: @escaping @Sendable (String) -> Void) async throws -> (code: Int32, tail: String) {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        if let cwd { process.currentDirectoryURL = cwd }
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if !d.isEmpty { self?.consume(d, isError: false, onLine: onLine) }
        }
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if !d.isEmpty { self?.consume(d, isError: true, onLine: onLine) }
        }
        let code: Int32 = try await withCheckedThrowingContinuation { cont in
            process.terminationHandler = { p in
                out.fileHandleForReading.readabilityHandler = nil
                err.fileHandleForReading.readabilityHandler = nil
                cont.resume(returning: p.terminationStatus)
            }
            do { try process.run() } catch {
                process.terminationHandler = nil
                cont.resume(throwing: error)
            }
        }
        // Flush whatever is still in the pipes.
        let restOut = out.fileHandleForReading.readDataToEndOfFile()
        if !restOut.isEmpty { consume(restOut + Data([0x0A]), isError: false, onLine: onLine) }
        let restErr = err.fileHandleForReading.readDataToEndOfFile()
        if !restErr.isEmpty { consume(restErr + Data([0x0A]), isError: true, onLine: onLine) }
        if Task.isCancelled { throw ToolError.cancelled }
        return (code, tailText())
    }
}

/// Collects output lines from a tool (thread-safe).
final class LineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ l: String) { lock.withLock { lines.append(l) } }
    var text: String { lock.withLock { lines.joined(separator: "\n") } }
}

/// Wrappers for the three external tools.
enum Tools {
    /// GraXpert AI background extraction. Returns the corrected image and, if GraXpert saved it, the background model.
    static func graxpert(path: String, input: URL, outputBase: URL, smoothing: Double, correction: String,
                         aiVersion: String, log: @escaping @Sendable (String) -> Void) async throws -> (image: URL, background: URL?) {
        let dir = outputBase.deletingLastPathComponent()
        let base = outputBase.lastPathComponent
        // Remove results of an earlier run so we never pick up stale files.
        if let old = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for f in old where f.lastPathComponent.hasPrefix(base) { try? FileManager.default.removeItem(at: f) }
        }
        var args = [input.path, "-cli", "-cmd", "background-extraction",
                    "-output", outputBase.path,
                    "-correction", correction,
                    "-smoothing", String(format: "%.2f", smoothing),
                    "-gpu", "true",
                    "-bg"]
        if !aiVersion.trimmingCharacters(in: .whitespaces).isEmpty {
            args += ["-ai_version", aiVersion.trimmingCharacters(in: .whitespaces)]
        }
        let r = try await ToolProcess.run(path, args, cwd: dir) { log("GraXpert: \($0)") }
        guard r.code == 0 else { throw ToolError.failed("GraXpert", r.code, r.tail) }

        let fitsExt: Set<String> = ["fits", "fit", "fts"]
        let produced = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { fitsExt.contains($0.pathExtension.lowercased()) }
        func isBackground(_ u: URL) -> Bool { u.lastPathComponent.lowercased().contains("background") }

        var image: URL? = nil
        for ext in ["fits", "fit", "fts"] {
            let u = dir.appendingPathComponent("\(base).\(ext)")
            if FileManager.default.fileExists(atPath: u.path) { image = u; break }
        }
        if image == nil {
            image = produced.first { $0.lastPathComponent.hasPrefix(base) && !isBackground($0) }
        }
        guard let img = image else { throw ToolError.noOutput("GraXpert") }
        let bg = produced.first { $0.lastPathComponent.hasPrefix(base) && isBackground($0) && $0 != img }
        if bg == nil { log("GraXpert did not save a separate background file; the app computes it as before − after.") }
        return (img, bg)
    }

    /// rc-astro product: "bxt", "nxt" or "sxt". Extra arguments are passed through verbatim.
    static func rcAstro(path: String, product: String, input: URL, output: URL, extraArgs: [String],
                        progress: @escaping @Sendable (Double) -> Void,
                        log: @escaping @Sendable (String) -> Void) async throws {
        try? FileManager.default.removeItem(at: output)
        var args = [product, input.path, "-o", output.path, "--json", "--host", "DracoSHO-1.0"]
        args += extraArgs
        let name = ["bxt": "BlurXTerminator", "nxt": "NoiseXTerminator", "sxt": "StarXTerminator"][product] ?? product
        let r = try await ToolProcess.run(path, args) { line in
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let event = obj["event"] as? String else {
                log("\(name): \(line)")
                return
            }
            switch event {
            case "progress":
                if let done = obj["done"] as? Double { progress(done / 100) }
            case "status":
                if let msg = obj["message"] as? String { log("\(name): \(msg)") }
            case "warning", "error":
                if let msg = obj["message"] as? String { log("\(name) \(event): \(msg)") }
            case "info":
                if (obj["topic"] as? String) == "device", let dev = obj["device"] as? String {
                    log("\(name): using \(dev.uppercased())")
                } else if (obj["topic"] as? String) == "license", let msg = obj["message"] as? String {
                    log("\(name): \(msg)")
                }
            default:
                break
            }
        }
        if r.code == 77 { throw ToolError.notLicensed(name) }
        // --host needs a recent CLI; retry once without it if the option is unknown.
        if r.code >= 100 && r.code <= 114 && r.tail.contains("host") {
            let retry = args.filter { $0 != "--host" && $0 != "DracoSHO-1.0" }
            let r2 = try await ToolProcess.run(path, retry) { log("\(name): \($0)") }
            guard r2.code == 0 else { throw ToolError.failed(name, r2.code, r2.tail) }
        } else if r.code != 0 {
            throw ToolError.failed(name, r.code, r.tail)
        }
        guard FileManager.default.fileExists(atPath: output.path) else { throw ToolError.noOutput(name) }
    }

    /// The last percentage in a line of tool output ("45%", "Processing 12.5 %"), if any.
    static func percent(in line: String) -> Double? {
        guard let re = try? NSRegularExpression(pattern: "(\\d{1,3}(?:[.,]\\d+)?)\\s*%") else { return nil }
        let ns = line as NSString
        guard let m = re.matches(in: line, range: NSRange(location: 0, length: ns.length)).last else { return nil }
        let v = Double(ns.substring(with: m.range(at: 1)).replacingOccurrences(of: ",", with: "."))
        guard let v, v <= 100 else { return nil }
        return v
    }

    /// SyQon Starless command line (TIFF in, TIFF out). Needs one sign-in through its own window first.
    static func syqon(path: String, input: URL, output: URL, device: String,
                      progress: @escaping @Sendable (Double) -> Void = { _ in },
                      log: @escaping @Sendable (String) -> Void) async throws {
        try? FileManager.default.removeItem(at: output)
        var args = ["-i", input.path, "-o", output.path, "-d", device]
        if let model = syqonModel(executable: path) {
            args += ["-m", model.path]
        } else {
            log("SyQon: no model (.mlmodelc) found next to the app; trying without -m")
        }
        // SyQon prints its progress as a percentage: drive the progress ring with it, and only log
        // every 10 % so the log is not flooded.
        let lastLogged = LockedValue(-10.0)
        let r = try await ToolProcess.run(path, args, cwd: output.deletingLastPathComponent()) { line in
            if let pct = Tools.percent(in: line) {
                progress(min(1, max(0, pct / 100)))
                let shouldLog: Bool = lastLogged.update { (last: Double) -> (Double, Bool) in
                    if pct >= 100 || pct >= last + 10 { return (pct, true) }
                    return (last, false)
                }
                if shouldLog { log("SyQon: \(line)") }
            } else {
                log("SyQon: \(line)")
            }
        }
        if r.tail.contains("log in via the GUI") {
            throw ToolError.failed("SyQon Starless", r.code, "Open SyQon Starless once and sign in, then run again.")
        }
        guard r.code == 0 else { throw ToolError.failed("SyQon Starless", r.code, r.tail) }
        guard FileManager.default.fileExists(atPath: output.path) else { throw ToolError.noOutput("SyQon Starless") }
    }

    /// The compiled CoreML model shipped inside SyQonStarless.app (Contents/Resources/*.mlmodelc),
    /// or the copy Siril installs in ~/.siril/syqon_starless.
    static func syqonModel(executable: String) -> URL? {
        let fm = FileManager.default
        let resources = URL(fileURLWithPath: executable)
            .deletingLastPathComponent()            // MacOS
            .deletingLastPathComponent()            // Contents
            .appendingPathComponent("Resources", isDirectory: true)
        let preferred = resources.appendingPathComponent("axiom3.mlmodelc")
        if fm.fileExists(atPath: preferred.path) { return preferred }
        if let any = (try? fm.contentsOfDirectory(at: resources, includingPropertiesForKeys: nil))?
            .first(where: { ["mlmodelc", "mlpackage"].contains($0.pathExtension.lowercased()) }) {
            return any
        }
        let siril = fm.homeDirectoryForCurrentUser.appendingPathComponent(".siril/syqon_starless/axiom3.mlmodelc")
        return fm.fileExists(atPath: siril.path) ? siril : nil
    }

    /// Splits a user-entered argument string, honoring simple quotes.
    static func splitArgs(_ s: String) -> [String] {
        var out: [String] = []
        var cur = ""
        var quote: Character? = nil
        for ch in s {
            if let q = quote {
                if ch == q { quote = nil } else { cur.append(ch) }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == " " || ch == "\t" {
                if !cur.isEmpty { out.append(cur); cur = "" }
            } else {
                cur.append(ch)
            }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }
}


/// A value shared between threads (tool output arrives off the main thread).
final class LockedValue<T>: @unchecked Sendable {
    private var value: T
    private let lock = NSLock()
    init(_ v: T) { value = v }
    /// Replaces the value and returns a result, atomically.
    func update<R>(_ f: (T) -> (T, R)) -> R {
        lock.lock(); defer { lock.unlock() }
        let (nv, r) = f(value)
        value = nv
        return r
    }
}
