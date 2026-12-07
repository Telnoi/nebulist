//
//  ProjectModel.swift
//  Nebulist
//
//  What a saved project and a recipe hold, and how they are written and read. Shared by the Mac app and
//  the Windows / Linux builds, so a project or recipe saved on one opens on the other.
//

import Foundation

// MARK: - Star composer settings (kept in projects and recipes)

enum StarBlendMode: String, CaseIterable, Identifiable, Codable {
    case screen = "Screen"
    case linearAdd = "Linear add"
    var id: String { rawValue }
}

struct StarParams: Equatable, Codable {
    // Planck Star Color Mapping (PSCM)
    var colorMode: StarColorMode = .planck
    // Catalog star colors
    var catAmount = 1.0
    var catSaturation = 2.5
    var starGrowth = 1.0
    var sensitivity = 0.5
    var matchTolerance = 3.0
    var unmatched: UnmatchedStars = .leave
    var limitMag = 16.0
    var saturation = 1.0
    var protectBackground = 1.5
    var unphysical = false
    var spread = 1.0
    // VeraLux StarComposer
    var logD = 7.0
    var hardness = 50.0
    var colorGrip = 0.5
    var shadowConvergence = 0.0
    var starReduction = 0.0
    var opticalHealing = 0.0
    var blend: StarBlendMode = .screen
    var whiteRef: WhiteReference = .averageGalaxy
}

// MARK: - Project file

/// A saved project: a folder holding `project.json` and every image the workflow produced.
///
///     <Project>/project.json
///     <Project>/Input/         the stacks that were loaded
///     <Project>/Workflow/      results of steps 1–9 (and the S, H, O lines)
///     <Project>/Processing/    the image Processing started from and every applied action's result
///     <Project>/Stars/         the last final image from the Star composer
struct ProjectFile: Codable {
    /// 2: stacks as a list of sources, lines separated right after Crop.
    /// 3: Colour calibration became its own step (5), after Background extraction; later steps moved up one.
    var version = 3
    var savedAt = Date()
    var app = "Nebulist"
    /// The Draco stack, copied into the project (relative path).
    var inputFile: String?
    /// Where the Draco stack originally was (absolute path), used if the copy is missing.
    var input: String?
    /// Version 1 only (one Draco file with an SO and an HO image).
    var hoOnly = false
    var soLayer: Int?
    var hoLayer: Int?
    /// The stacks (version 2), with where each file was copied in the project (relative paths).
    var sources: [InputSource]?
    var sourceFiles: [String]?
    var inputStretched: Bool?
    var settings: PipelineSettings
    /// Step results: pipeline key ("stage|item") → path relative to the project folder.
    var outputs: [String: String] = [:]
    var done: [Int] = []
    var skipped: [Int] = []
    var finalFile: String?
    var selectedStage = 0
    var processing: Processing?
    var starParams: StarParams?
    var starFile: String?

    struct Processing: Codable {
        var base: String
        var lines: [String]?
        var steps: [Step]
    }
    struct Step: Codable {
        var op: ToolOp
        var file: String
    }
}

// MARK: - Recipe (recorded Processing actions and Star composer settings)

struct Recipe: Codable {
    var format = LS("DracoSHO recipe")   // format name kept, so older recipes still load
    var version = 1
    var created = Date()
    /// Processing actions in the order they were applied.
    var processing: [ToolOp]
    /// Star composer settings (nil = keep the current ones).
    var starComposer: StarParams?

    var summary: String {
        var parts: [String] = []
        let counts = Dictionary(grouping: processing, by: { $0.tool }).mapValues(\.count)
        for tool in [ProcDialog.nbn, .curves, .vectra, .lct, .scnr, .residue, .nxt] {
            if let c = counts[tool] { parts.append(c == 1 ? tool.title : "\(tool.title) ×\(c)") }
        }
        if parts.isEmpty { parts.append(LS("no processing actions")) }
        if let s = starComposer { parts.append(LS("star colors: {0}", LS(s.colorMode.rawValue))) }
        return parts.joined(separator: ", ")
    }
}

extension Recipe {
    static func read(_ url: URL) throws -> Recipe {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try dec.decode(Recipe.self, from: Data(contentsOf: url))
    }
    func write(to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(self).write(to: url, options: .atomic)
    }
}

// MARK: - Saving and opening a project

/// The part of saving and opening a project that does not depend on the user interface.
@MainActor
enum ProjectIO {
    /// Writes the project folder: project.json and every image the workflow, Processing and the Star
    /// composer produced. Returns how many images were stored. `progress` gets a short status text.
    static func save(to folder: URL, pipe: Pipeline, proc: Processor,
                     starParams: StarParams?, starFile: URL?,
                     progress: @escaping (String) -> Void) async throws -> Int {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let workflow = folder.appendingPathComponent("Workflow", isDirectory: true)
        let processing = folder.appendingPathComponent("Processing", isDirectory: true)
        let stars = folder.appendingPathComponent("Stars", isDirectory: true)
        try fm.createDirectory(at: workflow, withIntermediateDirectories: true)

        let st = pipe.projectState()
        var file = ProjectFile(settings: st.settings)
        file.input = st.sources.first?.url.path
        file.sources = st.sources
        file.inputStretched = st.inputStretched
        file.done = st.done.map(\.rawValue)
        file.skipped = st.skipped.map(\.rawValue)
        file.selectedStage = st.selectedStage.rawValue

        /// Copies a file into the project once (by source path) and returns its relative path.
        var copied: [String: String] = [:]
        func store(_ src: URL, in dir: URL, sub: String) async throws -> String {
            if let r = copied[src.standardizedFileURL.path] { return r }
            let dest = dir.appendingPathComponent(src.lastPathComponent)
            if src.standardizedFileURL.path != dest.standardizedFileURL.path {
                progress(LS("Saving {0}…", src.lastPathComponent))
                try await Task.detached {
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.copyItem(at: src, to: dest)   // APFS: a fast clone
                }.value
            }
            let rel = sub + "/" + src.lastPathComponent
            copied[src.standardizedFileURL.path] = rel
            return rel
        }

        let inputDir = folder.appendingPathComponent("Input", isDirectory: true)
        var rels: [String] = []
        for src in st.sources {
            if fm.fileExists(atPath: src.url.path) {
                try fm.createDirectory(at: inputDir, withIntermediateDirectories: true)
                rels.append(try await store(src.url, in: inputDir, sub: "Input"))
            } else {
                rels.append("")
            }
        }
        file.sourceFiles = rels
        file.inputFile = rels.first(where: { !$0.isEmpty })
        for (key, url) in st.outputs where fm.fileExists(atPath: url.path) {
            file.outputs[key] = try await store(url, in: workflow, sub: "Workflow")
        }
        if let f = st.finalFile, fm.fileExists(atPath: f.path) {
            file.finalFile = try await store(f, in: workflow, sub: "Workflow")
        }

        if let base = proc.projectBase, fm.fileExists(atPath: base.path) {
            try fm.createDirectory(at: processing, withIntermediateDirectories: true)
            progress(LS("Saving processing steps…"))
            let baseRel = try await store(base, in: processing, sub: "Processing")
            var lines: [String]? = nil
            if let ls = proc.projectLines {
                var lr: [String] = []
                for l in ls where fm.fileExists(atPath: l.path) { lr.append(try await store(l, in: workflow, sub: "Workflow")) }
                lines = lr.count == ls.count ? lr : nil
            }
            let steps = try await proc.exportSteps(to: processing)
            file.processing = .init(base: baseRel, lines: lines,
                                    steps: steps.map { ProjectFile.Step(op: $0.0, file: "Processing/" + $0.1) })
        }

        file.starParams = starParams
        if let s = starFile, fm.fileExists(atPath: s.path) {
            try fm.createDirectory(at: stars, withIntermediateDirectories: true)
            file.starFile = try await store(s, in: stars, sub: "Stars")
        }

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(file).write(to: folder.appendingPathComponent("project.json"), options: .atomic)
        pipe.noteRecentProject(folder)
        return copied.count
    }

    /// Opens a project folder into the workflow and Processing (the caller resets and fills the Star
    /// composer from the returned file).
    static func open(_ folder: URL, pipe: Pipeline, proc: Processor) async throws -> ProjectFile {
        let data = try Data(contentsOf: folder.appendingPathComponent("project.json"))
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let file = try dec.decode(ProjectFile.self, from: data)
        func url(_ rel: String) -> URL { folder.appendingPathComponent(rel) }

        proc.reset()
        var outputs: [String: URL] = [:]
        for (k, rel) in file.outputs { outputs[k] = url(rel) }
        var done = file.done, skipped = file.skipped, selected = file.selectedStage
        if file.version == 2 {
            // saved before Colour calibration was a step of its own: steps after Background extraction
            // move up one, and the new step passes the background-extracted images on
            let bg = Stage.background.rawValue
            func shift(_ n: Int) -> Int { n > bg ? n + 1 : n }
            var moved: [String: URL] = [:]
            for (k, u) in outputs {
                let parts = k.split(separator: "|", maxSplits: 1).map(String.init)
                guard parts.count == 2, let n = Int(parts[0]) else { moved[k] = u; continue }
                moved["\(shift(n))|\(parts[1])"] = u
                if n == bg { moved["\(bg + 1)|\(parts[1])"] = u }
            }
            outputs = moved
            let bgDone = done.contains(bg) || skipped.contains(bg)
            done = done.map(shift)
            skipped = skipped.map(shift) + (bgDone ? [bg + 1] : [])
            selected = shift(selected)
        }
        let fm = FileManager.default
        var sources: [InputSource] = []
        var legacy = false
        if file.version >= 2, var list = file.sources {
            // the copy inside the project first, else where the stack originally was
            for i in list.indices {
                if let rels = file.sourceFiles, i < rels.count, !rels[i].isEmpty, fm.fileExists(atPath: url(rels[i]).path) {
                    list[i].url = url(rels[i])
                }
            }
            sources = list
        } else {
            // version 1: one Draco file with SO and HO; its step results belong to the old order of steps
            legacy = true
            var input = file.inputFile.map(url)
            if input.map({ !fm.fileExists(atPath: $0.path) }) ?? true { input = file.input.map { URL(fileURLWithPath: $0) } }
            if let input, var found = try? SourceScanner.scan(input) {
                for i in found.indices {
                    if found[i].hdu == file.hoLayer { found[i].kind = .ho }
                    else if found[i].hdu == file.soLayer && !file.hoOnly { found[i].kind = .so }
                    else if found.count > 1 { found[i].kind = .ignore }
                    found[i].guessed = false
                }
                sources = found
            }
        }
        pipe.restoreProject(.init(sources: sources, inputStretched: file.inputStretched ?? false,
                                  settings: file.settings, outputs: legacy ? [:] : outputs,
                                  done: legacy ? [] : done.compactMap(Stage.init(rawValue:)),
                                  skipped: legacy ? [] : skipped.compactMap(Stage.init(rawValue:)),
                                  finalFile: file.finalFile.map(url),
                                  selectedStage: legacy ? .input : (Stage(rawValue: selected) ?? .input)))
        if legacy {
            pipe.addLog("This project was saved by an older version, whose steps ran in a different order: its stacks and settings are loaded, the workflow has to run again. Processing and the Star composer are kept.")
        }
        if let p = file.processing {
            await proc.restoreProject(base: url(p.base), lines: p.lines?.map(url),
                                      steps: p.steps.map { ($0.op, url($0.file)) }, folder: folder)
        }
        pipe.noteRecentProject(folder)
        return file
    }
}
