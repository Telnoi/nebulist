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
        case .missing(let p): return LS("Tool not found: {0}. Check the path under Settings.", p)
        case .failed(let t, let code, let tail): return LS("{0} failed (exit {1}). {2}", t, code, tail)
        case .notLicensed(let t): return LS("{0} is not licensed on this Mac. Activate it in AstroWizard, Siril or with rc-astro.", t)
        case .noOutput(let t): return LS("{0} finished but its output file was not found.", t)
        case .cancelled: return LS("Cancelled")
        }
    }
}

/// Paths to the external programs (editable in Settings).
struct ToolPaths: Codable, Equatable {
    var graxpert = "/Applications/GraXpert.app/Contents/MacOS/GraXpert"
    var rcAstro = "/Applications/RC-Astro/CLI/rc-astro"
    /// The older stand-alone SyQon Starless app.
    var syqon = "/Applications/SyQonStarless.app/Contents/MacOS/SyQonStarless"
    /// SyQon Studio's command line, which runs all SyQon models (Axiom, Prism, Parallax, DeepGradient).
    var syqonStudio = ToolPaths.firstExisting([
        "/Applications/SyQon Studio.app/Contents/MacOS/syqon-cli",
        NSHomeDirectory() + "/Applications/SyQon Studio.app/Contents/MacOS/syqon-cli",
    ])
    /// StarNet2 (current: starnet2; the older v2 tool is called starnet++).
    var starnet = ToolPaths.firstExisting([
        "/usr/local/bin/starnet2",
        "/opt/homebrew/bin/starnet2",
        "/Applications/StarNet2/starnet2",
        "/Applications/StarNetv2CLI_MacOS/starnet++",
        "/usr/local/bin/starnet++",
        "/opt/homebrew/bin/starnet++",
    ])

    init() {}

    /// The first path that exists, else the first one (shown as the expected place).
    static func firstExisting(_ paths: [String]) -> String {
        paths.first { FileManager.default.isExecutableFile(atPath: $0) } ?? paths[0]
    }

    private enum CodingKeys: String, CodingKey { case graxpert, rcAstro, syqon, syqonStudio, starnet }
    /// Tolerant: paths saved by an older version are kept when new tools are added.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ToolPaths()
        func v(_ k: CodingKeys, _ def: String) -> String { (try? c.decodeIfPresent(String.self, forKey: k)) ?? def }
        graxpert = v(.graxpert, d.graxpert)
        rcAstro = v(.rcAstro, d.rcAstro)
        syqon = v(.syqon, d.syqon)
        syqonStudio = v(.syqonStudio, d.syqonStudio)
        starnet = v(.starnet, d.starnet)
    }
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

/// Wrappers for the external tools.
enum Tools {
    /// GraXpert AI background extraction (sample-free: the AI model finds the background itself, no
    /// sample points). Returns the corrected image and, if GraXpert saved it, the background model.
    static func graxpert(path: String, input: URL, outputBase: URL, smoothing: Double, correction: String,
                         aiVersion: String, gpu: Bool = true, sampleFree: [String]? = nil,
                         log: @escaping @Sendable (String) -> Void) async throws -> (image: URL, background: URL?) {
        var args: [String]
        if let sampleFree {
            // Sample-free (GraXpert 4): its own options; AI smoothing and model version do not apply.
            args = sampleFree + ["-correction", correction, "-bg"]
        } else {
            args = ["-interpolation", "AI", "-correction", correction, "-smoothing", String(format: "%.2f", smoothing), "-bg"]
            if !aiVersion.trimmingCharacters(in: .whitespaces).isEmpty {
                args += ["-ai_version", aiVersion.trimmingCharacters(in: .whitespaces)]
            }
        }
        let produced: (main: URL, all: [URL])
        do {
            produced = try await graxpertRun(path: path, command: "background-extraction", input: input,
                                             outputBase: outputBase, args: args, gpu: gpu, log: log)
        } catch ToolError.failed(let name, let code, let tail) where Self.graxpertTooOld(tail) {
            if sampleFree != nil {
                throw ToolError.failed(name, code, LS("This GraXpert does not have sample-free background extraction: it needs GraXpert 4.0 or newer. Update GraXpert, or choose “GraXpert (AI)”. {0}", tail))
            }
            // GraXpert before 4.0 does not know -interpolation: run the AI method the old way.
            log("GraXpert: older version, running the AI method without -interpolation.")
            var old = ["-correction", correction, "-smoothing", String(format: "%.2f", smoothing), "-bg"]
            if !aiVersion.trimmingCharacters(in: .whitespaces).isEmpty {
                old += ["-ai_version", aiVersion.trimmingCharacters(in: .whitespaces)]
            }
            produced = try await graxpertRun(path: path, command: "background-extraction", input: input,
                                             outputBase: outputBase, args: old, gpu: gpu, log: log)
        }
        func isBackground(_ u: URL) -> Bool { u.lastPathComponent.lowercased().contains("background") }
        let base = outputBase.lastPathComponent
        let image = produced.main
        let bg = produced.all.first { $0.lastPathComponent.hasPrefix(base) && isBackground($0) && $0 != image }
        if bg == nil { log("GraXpert did not save a separate background file; the app computes it as before − after.") }
        return (image, bg)
    }

    /// GraXpert's argument parser refused an option (an older version without it).
    static func graxpertTooOld(_ tail: String) -> Bool {
        let t = tail.lowercased()
        return t.contains("unrecognized arguments") || t.contains("usage: graxpert")
            || (t.contains("invalid") && t.contains("interpolation"))
    }

    /// GraXpert AI denoising of a linear image.
    static func graxpertDenoise(path: String, input: URL, outputBase: URL, strength: Double, batchSize: Int,
                                aiVersion: String, gpu: Bool,
                                log: @escaping @Sendable (String) -> Void) async throws -> URL {
        var args = ["-strength", String(format: "%.2f", strength), "-batch_size", String(max(1, min(32, batchSize)))]
        if !aiVersion.trimmingCharacters(in: .whitespaces).isEmpty { args += ["-ai_version", aiVersion] }
        return try await graxpertRun(path: path, command: "denoising", input: input, outputBase: outputBase,
                                     args: args, gpu: gpu, log: log).main
    }

    /// GraXpert AI deconvolution: "deconv-obj" (nebula detail) or "deconv-stellar" (star shapes).
    static func graxpertDeconvolve(path: String, command: String, input: URL, outputBase: URL, strength: Double,
                                   psfSize: Double, batchSize: Int, gpu: Bool,
                                   log: @escaping @Sendable (String) -> Void) async throws -> URL {
        let args = ["-strength", String(format: "%.2f", strength), "-psfsize", String(format: "%.2f", psfSize),
                    "-batch_size", String(max(1, min(32, batchSize)))]
        return try await graxpertRun(path: path, command: command, input: input, outputBase: outputBase,
                                     args: args, gpu: gpu, log: log).main
    }

    /// Runs one GraXpert command line operation; returns the result image and every FITS file it wrote.
    private static func graxpertRun(path: String, command: String, input: URL, outputBase: URL, args: [String],
                                    gpu: Bool, log: @escaping @Sendable (String) -> Void) async throws -> (main: URL, all: [URL]) {
        let dir = outputBase.deletingLastPathComponent()
        let base = outputBase.lastPathComponent
        // Remove results of an earlier run so we never pick up stale files.
        if let old = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for f in old where f.lastPathComponent.hasPrefix(base) { try? FileManager.default.removeItem(at: f) }
        }
        let all = [input.path, "-cli", "-cmd", command, "-output", outputBase.path, "-gpu", gpu ? "true" : "false"] + args
        let r = try await ToolProcess.run(path, all, cwd: dir) { log("GraXpert: \($0)") }
        guard r.code == 0 else { throw ToolError.failed(LS("GraXpert"), r.code, r.tail) }
        let fitsExt: Set<String> = ["fits", "fit", "fts"]
        let produced = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { fitsExt.contains($0.pathExtension.lowercased()) && $0.lastPathComponent.hasPrefix(base) }
        var image: URL? = nil
        for ext in ["fits", "fit", "fts"] {
            let u = dir.appendingPathComponent("\(base).\(ext)")
            if FileManager.default.fileExists(atPath: u.path) { image = u; break }
        }
        if image == nil { image = produced.first { !$0.lastPathComponent.lowercased().contains("background") } }
        guard let img = image else { throw ToolError.noOutput(LS("GraXpert")) }
        return (img, produced)
    }

    // MARK: StarNet2

    /// StarNet's two command-line styles: current starnet2 (--input/--output flags) and the older
    /// starnet++ v2 (INPUT OUTPUT STRIDE, run from its own folder for its libraries).
    static func starnetUsesFlags(_ path: String) -> Bool {
        !URL(fileURLWithPath: path).lastPathComponent.lowercased().hasPrefix("starnet++")
    }

    /// Removes the stars from a stretched 16-bit TIFF. With the current version, `stars` also receives
    /// the stars layer (unscreen), which keeps star cores on nebulosity better than a subtraction.
    static func starnet(path: String, input: URL, output: URL, stars: URL?, stride: Int, upsample: Bool,
                        progress: @escaping @Sendable (Double) -> Void,
                        log: @escaping @Sendable (String) -> Void) async throws {
        try? FileManager.default.removeItem(at: output)
        if let stars { try? FileManager.default.removeItem(at: stars) }
        let st = String(max(2, min(512, stride / 2 * 2)))
        let args: [String]
        let cwd: URL
        if starnetUsesFlags(path) {
            var a = ["--input", input.path, "--output", output.path, "--stride", st]
            if upsample { a.append("--upsample") }
            if let stars { a += ["--unscreen", stars.path] }
            args = a
            cwd = output.deletingLastPathComponent()
        } else {
            args = [input.path, output.path, st]
            cwd = URL(fileURLWithPath: path).deletingLastPathComponent()
        }
        let r = try await ToolProcess.run(path, args, cwd: cwd) { line in
            if let pct = Tools.percent(in: line) { progress(min(1, max(0, pct / 100))) } else { log("StarNet: \(line)") }
        }
        guard r.code == 0 else { throw ToolError.failed(LS("StarNet"), r.code, r.tail) }
        guard FileManager.default.fileExists(atPath: output.path) else { throw ToolError.noOutput(LS("StarNet")) }
    }

    // MARK: SyQon Studio

    /// Runs one SyQon model through SyQon Studio's command line (`syqon-cli --model MODEL … INPUT OUTPUT`).
    /// `domain` is "linear" or "nonlinear". Sign-in and licences are handled by SyQon Studio.
    static func syqonStudio(path: String, model: String, input: URL, output: URL, domain: String,
                            options: [String] = [], progress: @escaping @Sendable (Double) -> Void = { _ in },
                            log: @escaping @Sendable (String) -> Void) async throws {
        try? FileManager.default.removeItem(at: output)
        let name = syqonModelNames[model] ?? model
        let args = ["--model", model, "--domain", domain, "--precision", "f32", "--overwrite"] + options
            + [input.path, output.path]
        let r = try await ToolProcess.run(path, args, cwd: output.deletingLastPathComponent()) { line in
            if let pct = Tools.percent(in: line) { progress(min(1, max(0, pct / 100))) }
            else if !line.hasPrefix("/") { log("\(name): \(line)") }
        }
        switch r.code {
        case 0: break
        case 4: throw ToolError.failed(name, 4, LS("Not signed in or no licence for {0}. Open SyQon Studio, sign in, and check that the product is in your account.", name))
        case 2: throw ToolError.failed(name, 2, LS("The image does not suit this model or an option is not accepted. {0}", r.tail))
        default: throw ToolError.failed(name, r.code, r.tail)
        }
        guard FileManager.default.fileExists(atPath: output.path) else { throw ToolError.noOutput(name) }
    }

    static let syqonModelNames: [String: String] = [
        "axiom-mini": LS("Axiom Mini"), "axiom": LS("Axiom V4"),
        "prism-essential": LS("Prism Essential"), "prism-advanced": LS("Prism Deep Advanced"),
        "prism-ultra": LS("Prism Deep Ultra"), "prism-max": LS("Prism Deep Max"),
        "parallax-nano": LS("Parallax Nano"), "parallax": "Parallax",
        "deep-gradient": "DeepGradient",
    ]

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
            throw ToolError.failed(LS("SyQon Starless"), r.code, LS("Open SyQon Starless once and sign in, then run again."))
        }
        guard r.code == 0 else { throw ToolError.failed(LS("SyQon Starless"), r.code, r.tail) }
        guard FileManager.default.fileExists(atPath: output.path) else { throw ToolError.noOutput(LS("SyQon Starless")) }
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
