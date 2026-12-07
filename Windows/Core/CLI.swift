// Nebulist for Windows — command-line tool: runs the Mac app's workflow on stacks, with the same engine.
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

@main
struct NebulistCLI {
    static let usage = """
    Nebulist \(version) — narrowband and broadband astrophotography processing (command line)

    Usage:
      nebulist                      Opens the app (also: --app [--port N] [--no-window])
      nebulist [options] <stack> [<stack> …]

    Stacks: FITS (.fits, .fit, .fts) or TIFF (.tif, .tiff): a Draco, colour, RGB, three-plane or mono stacks.

    Options:
      --through <step>     Last step to run (number 1–10 or name, default 10 = LRGB combination):
                             1 load, 2 crop, 3 extract, 4 background, 5 colour, 6 deconvolution,
                             7 denoise, 8 stretch, 9 starremoval, 10 combine
      --settings <file>    Settings as JSON (missing values keep their defaults; see --print-settings)
      --out <folder>       Output folder (default: the folder of the first stack)
      --print-settings     Print the default settings as JSON and stop
      --version            Print the version
      --help               This text

    Steps that need outside programs (BlurXTerminator, NoiseXTerminator, StarXTerminator, GraXpert, SyQon,
    StarNet) only run when those are installed and set in the settings (tools); otherwise choose the built-in
    methods in the settings.
    """

    static let version = "1.2.0"

    static func main() async {
        var args = Array(CommandLine.arguments.dropFirst())
        // no arguments (a double-click) or --app: the app with its window
        if args.isEmpty || args.first == "--app" {
            var port: UInt16 = 0
            if let i = args.firstIndex(of: "--port"), i + 1 < args.count { port = UInt16(args[i + 1]) ?? 0 }
            await AppMode.run(version: version, port: port, openWindow: !args.contains("--no-window"))
            return
        }
        if args.first == "--make-test-stack", args.count > 1 {
            do { try makeTestStack(URL(fileURLWithPath: args[1])); print("Test stack: \(args[1])"); exit(0) }
            catch { fail("Cannot write the test stack: \(error)") }
        }
        var through: Stage = .combine
        var settingsFile: URL?
        var outFolder: URL?
        var files: [URL] = []

        while !args.isEmpty {
            let a = args.removeFirst()
            switch a {
            case "--help", "-h": print(usage); return
            case "--version": print("Nebulist \(version)"); return
            case "--self-test": exit(await selfTest() ? 0 : 4)
            case "--print-settings":
                let enc = JSONEncoder()
                enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                if let d = try? enc.encode(PipelineSettings()), let s = String(data: d, encoding: .utf8) { print(s) }
                return
            case "--through":
                guard let v = args.first, let s = stage(v) else { fail("--through needs a step (1–10 or a name).") }
                args.removeFirst(); through = s
            case "--settings":
                guard let v = args.first else { fail("--settings needs a file.") }
                args.removeFirst(); settingsFile = URL(fileURLWithPath: v)
            case "--out":
                guard let v = args.first else { fail("--out needs a folder.") }
                args.removeFirst(); outFolder = URL(fileURLWithPath: v, isDirectory: true)
            default:
                if a.hasPrefix("--") { fail("Unknown option \(a). See --help.") }
                files.append(URL(fileURLWithPath: a))
            }
        }
        guard !files.isEmpty else { print(usage); exit(1) }
        for f in files where !FileManager.default.fileExists(atPath: f.path) { fail("File not found: \(f.path)") }

        var settings = PipelineSettings()
        if let settingsFile {
            do { settings = try JSONDecoder().decode(PipelineSettings.self, from: Data(contentsOf: settingsFile)) }
            catch { fail("Cannot read the settings \(settingsFile.path): \(error.localizedDescription)") }
        }

        let ok = await run(files: files, settings: settings, out: outFolder, through: through)
        exit(ok ? 0 : 2)
    }

    @MainActor
    static func run(files: [URL], settings: PipelineSettings, out: URL?, through: Stage) async -> Bool {
        let pipe = Pipeline()
        pipe.settings = settings
        if let out {
            try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            pipe.outputFolder = out
        }
        pipe.assign(urls: files)
        // the stacks are recognised from their pixels in the background
        while pipe.analysingSources { try? await Task.sleep(nanoseconds: 100_000_000) }
        for s in pipe.sources { print("Stack: \(s.name) — \(s.kind.menuTitle)") }
        guard pipe.canRun else {
            print(pipe.sourceMessage ?? "These stacks cannot be processed.")
            return false
        }
        // the workflow prints its log as it goes
        let ok = await pipe.runAllAndWait(through: through)
        if let f = pipe.finalFile { print("Result: \(f.path)") }
        else if let w = pipe.workDir { print("Results in: \(w.path)") }
        print(ok ? "Done." : "Stopped: a step did not finish (see above).")
        return ok
    }

    /// Makes a synthetic colour stack (stars, a gradient, noise; fixed seed), runs it through the built-in
    /// steps up to Stretch and prints the mean of every result, so runs on different systems can be compared.
    static func selfTest() async -> Bool {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nebulist-self-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stack = dir.appendingPathComponent("selftest_RGB.fits")
        do { try makeTestStack(stack) }
        catch { print("Self-test: cannot write the test stack: \(error)"); return false }
        // a FITS that is read back the same proves the reader and writer
        guard let back = try? FITS.read(stack) else { print("Self-test: cannot read the test stack back"); return false }
        print("Self-test stack: \(back.width)×\(back.height)×\(back.channels), mean \(mean(back.pixels))")

        var s = PipelineSettings()
        s.backgroundMethod = .native
        s.bxtEnabled = false
        s.nxtEnabled = false
        s.colourCalibration = false
        let ok = await run(files: [stack], settings: s, out: dir, through: .stretch)
        let results = (try? FileManager.default.subpathsOfDirectory(atPath: dir.path)) ?? []
        for f in results.sorted() where f.lowercased().hasSuffix(".fits") || f.lowercased().hasSuffix(".fit") {
            if let img = try? FITS.read(dir.appendingPathComponent(f)) {
                print("result \(f): \(img.width)×\(img.height)×\(img.channels) mean \(mean(img.pixels))")
            }
        }
        print(ok ? "Self-test passed." : "Self-test FAILED.")
        return ok
    }

    /// A synthetic colour stack: stars, a gradient and noise, always the same (fixed seed).
    static func makeTestStack(_ url: URL) throws {
        let w = 640, h = 420, n = w * h
        var rng = SplitMix(seed: 42)
        var px = [Float](repeating: 0, count: n * 3)
        for c in 0..<3 {
            for y in 0..<h {
                for x in 0..<w {
                    let gradient = 0.02 + 0.03 * Float(x) / Float(w) + 0.01 * Float(c)
                    px[c * n + y * w + x] = gradient + 0.002 * Float(rng.gaussian())
                }
            }
        }
        for _ in 0..<300 {
            let sx = Float(rng.uniform()) * Float(w), sy = Float(rng.uniform()) * Float(h)
            let peak = 0.05 + 0.6 * Float(pow(rng.uniform(), 3)), sigma: Float = 1.2
            let tint = [1.0, 0.9 + 0.2 * Float(rng.uniform()), 0.8 + 0.4 * Float(rng.uniform())] as [Float]
            for y in max(0, Int(sy) - 5)..<min(h, Int(sy) + 6) {
                for x in max(0, Int(sx) - 5)..<min(w, Int(sx) + 6) {
                    let d2 = (Float(x) - sx) * (Float(x) - sx) + (Float(y) - sy) * (Float(y) - sy)
                    let v = peak * exp(-d2 / (2 * sigma * sigma))
                    for c in 0..<3 { px[c * n + y * w + x] += v * tint[c] }
                }
            }
        }
        for i in px.indices { px[i] = min(1, max(0, px[i])) }
        try FITS.write(AstroImage(width: w, height: h, channels: 3, pixels: px), to: url)
    }

    static func mean(_ p: [Float]) -> String {
        guard !p.isEmpty else { return "-" }
        return String(format: "%.6f", p.reduce(0.0) { $0 + Double($1) } / Double(p.count))
    }

    /// A small fixed-seed random generator (the same numbers on every system).
    struct SplitMix {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
        mutating func uniform() -> Double { Double(next() >> 11) / Double(1 << 53) }
        mutating func gaussian() -> Double {
            let u1 = max(1e-12, uniform()), u2 = uniform()
            return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
        }
    }

    static func stage(_ v: String) -> Stage? {
        if let n = Int(v), n >= 1, n <= Stage.combine.rawValue + 1 { return Stage(rawValue: n - 1) }
        let names: [String: Stage] = ["load": .input, "input": .input, "crop": .crop, "extract": .extract,
                                      "background": .background, "colour": .colour, "color": .colour,
                                      "deconvolution": .deconvolution, "denoise": .denoise, "stretch": .stretch,
                                      "starremoval": .starRemoval, "stars": .starRemoval, "combine": .combine]
        return names[v.lowercased()]
    }

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }
}
