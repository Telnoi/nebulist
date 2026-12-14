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

/// A saved project: a folder holding `project.json` and the images needed to continue.
///
///     <Project>/project.json
///     <Project>/Input/         the stacks that were loaded (as they are)
///     <Project>/Workflow/      results of the workflow's steps (tile-compressed FITS, lossless)
///     <Project>/Processing/    the image Processing started from and every few actions' results
///     <Project>/Stars/         the last final image from the Star composer
///
/// Version 4 keeps less: results that are quick to make again exactly (input copies, Crop, the lines,
/// the stretch, background models) are listed in `rebuild` and made again after opening; Processing
/// keeps every action's settings but only some results (the rest are computed again when needed).
struct ProjectFile: Codable {
    /// 2: stacks as a list of sources, lines separated right after Crop.
    /// 3: Colour calibration became its own step (5), after Background extraction; later steps moved up one.
    /// 4: compressed images; quick results made again on opening; Processing keeps only some results.
    /// 5: the project's own Work folder holds the results as plain files (see ProjectIO.save); older
    /// projects, and compacted ones, hold them compressed in Workflow, Processing and Stars.
    var version = 5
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
    /// Results (pipeline keys) left out of the project, made again after opening.
    var rebuild: [String]?

    struct Processing: Codable {
        var base: String
        var lines: [String]?
        var steps: [Step]
    }
    struct Step: Codable {
        var op: ToolOp
        /// nil: only the settings are kept; the result is computed again when needed.
        var file: String?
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
        for tool in [ProcDialog.nbn, .curves, .vectra, .lct, .scnr, .residue, .finalTouch, .nxt, .lut] {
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

// MARK: - The open project's work folder

/// Where an open project's images are expanded and new results are written (in the app's caches, so the
/// project folder only changes on Save), and which expanded files are still unchanged (Save skips them).
enum ProjectCache {
    /// Expanded copy → (the project file it came from, the copy's date when it was made).
    @MainActor private static var expanded: [String: (dest: String, modified: Date)] = [:]

    static func folder(for project: URL) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        var hash: UInt64 = 5381
        for b in project.standardizedFileURL.path.utf8 { hash = (hash &* 33) &+ UInt64(b) }
        let name = project.lastPathComponent + "-" + String(hash % 0xFFFF_FFFF, radix: 16)
        return caches.appendingPathComponent("DracoSHO/Open projects", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
    }

    private static func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    @MainActor static func reset() { expanded = [:] }

    /// `copy` was made from the project file `dest`.
    @MainActor static func note(_ copy: URL, from dest: URL) {
        guard let m = modified(copy) else { return }
        expanded[copy.standardizedFileURL.path] = (dest.standardizedFileURL.path, m)
    }

    /// True when `src` is an unchanged expansion of `dest` and `dest` is still there: nothing to write.
    @MainActor static func unchanged(_ src: URL, as dest: URL) -> Bool {
        guard let e = expanded[src.standardizedFileURL.path], e.dest == dest.standardizedFileURL.path,
              FileManager.default.fileExists(atPath: dest.path), let m = modified(src) else { return false }
        return m == e.modified
    }

    /// Writes an image compressed, through a temporary file (an existing file is replaced only once the
    /// new one is complete).
    nonisolated static func writePacked(_ img: AstroImage, to dest: URL, history: [String] = []) throws {
        let part = dest.appendingPathExtension("part")
        try FITS.writeCompressed(img, to: part, history: history)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: part, to: dest)
    }

    /// Copies a FITS file compressed, with its values exactly as stored (floating-point files) and its
    /// header.
    nonisolated static func pack(_ src: URL, to dest: URL) throws {
        let float = ((try? FITS.hdus(src))?.first(where: { $0.isImage })?.bitpix ?? 0) < 0
        let img = try FITS.read(src, normalize: !float)
        try writePacked(img, to: dest)
    }

    /// Expands a compressed project file into the work folder (plain FITS, for the external tools).
    nonisolated static func expand(_ src: URL, to dest: URL) throws {
        let img = try FITS.read(src, normalize: false)
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FITS.write(img, to: dest)
    }
}

// MARK: - Saving and opening a project

/// The part of saving and opening a project that does not depend on the user interface.
@MainActor
enum ProjectIO {
    /// Steps whose results are quick to make again exactly from the step before.
    static let rebuildStages: Set<Stage> = [.input, .crop, .extract, .stretch]

    /// The project's own work folder: plain FITS, where the open session writes its results.
    static func workFolder(of project: URL) -> URL { project.appendingPathComponent("Work", isDirectory: true) }

    /// True for the Work folder of a saved project (its parent holds project.json).
    nonisolated static func isProjectWork(_ u: URL) -> Bool {
        u.lastPathComponent == "Work"
            && FileManager.default.fileExists(atPath: u.deletingLastPathComponent().appendingPathComponent("project.json").path)
    }

    /// Makes `work` the session's work folder. The first save moves the work folder there (a rename on the
    /// same disk: no copy, no extra space), leaving a link at the old place so open files stay valid until
    /// the app quits; saving another project's session under a new name copies it instead (the other
    /// project keeps its files).
    static func adoptWork(into work: URL, pipe: Pipeline, progress: @escaping (String) -> Void) async throws {
        let fm = FileManager.default
        let target = work.standardizedFileURL
        defer { pipe.workDirOverride = target }
        guard let cur = pipe.workDir?.standardizedFileURL, fm.fileExists(atPath: cur.path) else {
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            return
        }
        if cur.resolvingSymlinksInPath().path == target.resolvingSymlinksInPath().path { return }
        // a project saved here before: its old work files make way
        if fm.fileExists(atPath: target.path) { try? fm.trashItem(at: target, resultingItemURL: nil) }
        if isProjectWork(cur) {
            progress(LS("Copying the work files…"))
            try await Task.detached { try FileManager.default.copyItem(at: cur, to: target) }.value
        } else {
            progress(LS("Moving the work files into the project…"))
            try await Task.detached {
                try FileManager.default.moveItem(at: cur, to: target)
                try? FileManager.default.createSymbolicLink(at: cur, withDestinationURL: target)
            }.value
            pipe.relocate(from: cur, to: target)
        }
    }

    /// Saves the project: its work folder is the project's Work folder, so only project.json and what
    /// lives elsewhere (the stacks, an image opened in Processing from another folder) are written.
    /// Results that are quick to make again are listed, so they may be left out when the app quits.
    /// Returns how many images the project holds.
    static func save(to folder: URL, pipe: Pipeline, proc: Processor,
                     starParams: StarParams?, starFile: URL?,
                     progress: @escaping (String) -> Void) async throws -> Int {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let work = workFolder(of: folder)
        try await adoptWork(into: work, pipe: pipe, progress: progress)
        let workPath = work.resolvingSymlinksInPath().standardizedFileURL.path

        let st = pipe.projectState()
        var file = ProjectFile(settings: st.settings)
        file.input = st.sources.first?.url.path
        file.sources = st.sources
        file.inputStretched = st.inputStretched
        file.done = st.done.map(\.rawValue)
        file.skipped = st.skipped.map(\.rawValue)
        file.selectedStage = st.selectedStage.rawValue

        var placed: [String: String] = [:]
        /// The project-relative path of a file: inside Work as it is; elsewhere a copy is put in Work/External
        /// (a clone on APFS).
        func place(_ src: URL) async throws -> String {
            let real = src.resolvingSymlinksInPath().standardizedFileURL
            if let r = placed[real.path] { return r }
            let rel: String
            if real.path.hasPrefix(workPath + "/") {
                rel = "Work/" + String(real.path.dropFirst(workPath.count + 1))
            } else {
                let ext = work.appendingPathComponent("External", isDirectory: true)
                try fm.createDirectory(at: ext, withIntermediateDirectories: true)
                let dest = ext.appendingPathComponent(src.lastPathComponent)
                if !Self.sameFile(src, dest) {
                    progress(LS("Saving {0}…", src.lastPathComponent))
                    try await Task.detached {
                        try? FileManager.default.removeItem(at: dest)
                        try FileManager.default.copyItem(at: src, to: dest)
                    }.value
                }
                rel = "Work/External/" + src.lastPathComponent
            }
            placed[real.path] = rel
            return rel
        }

        // the stacks: copied as they are (a clone on APFS), once
        let inputDir = folder.appendingPathComponent("Input", isDirectory: true)
        var rels: [String] = []
        for src in st.sources {
            guard fm.fileExists(atPath: src.url.path) else { rels.append(""); continue }
            let dest = inputDir.appendingPathComponent(src.url.lastPathComponent)
            if src.url.standardizedFileURL.path != dest.standardizedFileURL.path && !Self.sameFile(src.url, dest) {
                try fm.createDirectory(at: inputDir, withIntermediateDirectories: true)
                progress(LS("Saving {0}…", src.url.lastPathComponent))
                let from = src.url
                try await Task.detached {
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.copyItem(at: from, to: dest)
                }.value
            }
            rels.append("Input/" + src.url.lastPathComponent)
        }
        file.sourceFiles = rels
        file.inputFile = rels.first(where: { !$0.isEmpty })

        let sourcesThere = st.sources.filter { $0.kind != .ignore }.allSatisfy { fm.fileExists(atPath: $0.url.path) }
        func rebuildable(_ key: String) -> Bool {
            guard let stage = Int(key.split(separator: "|").first ?? "").flatMap(Stage.init(rawValue:)) else { return false }
            // background models are stored small: always kept
            if key.hasSuffix(" background") { return false }
            guard rebuildStages.contains(stage) else { return false }
            return stage != .input || sourcesThere
        }
        var needed = Set<String>()
        let isSurvey: (String) -> Bool = { $0.hasSuffix(" survey") }
        for (key, url) in st.outputs where !rebuildable(key) && !isSurvey(key) { needed.insert(url.standardizedFileURL.path) }
        for u in [st.finalFile, proc.projectBase, starFile].compactMap({ $0 }) + (proc.projectLines ?? []) {
            needed.insert(u.standardizedFileURL.path)
        }
        var rebuild: [String] = []
        for (key, url) in st.outputs.sorted(by: { $0.key < $1.key }) where fm.fileExists(atPath: url.path) && !isSurvey(key) {
            file.outputs[key] = try await place(url)
            if rebuildable(key) && !needed.contains(url.standardizedFileURL.path) { rebuild.append(key) }
        }
        // results left out to save space (Load stacks, Crop, Generate S, H, O): made again when needed
        for k in pipe.droppedKeys.sorted() where !rebuild.contains(k) { rebuild.append(k) }
        file.rebuild = rebuild.isEmpty ? nil : rebuild
        if let f = st.finalFile, fm.fileExists(atPath: f.path) { file.finalFile = try await place(f) }

        let processing = folder.appendingPathComponent("Processing", isDirectory: true)
        if let base = proc.projectBase, fm.fileExists(atPath: base.path) {
            progress(LS("Saving processing steps…"))
            let baseRel = try await place(base)
            var lines: [String]? = nil
            if let ls = proc.projectLines {
                var lr: [String] = []
                for l in ls where fm.fileExists(atPath: l.path) { lr.append(try await place(l)) }
                lines = lr.count == ls.count ? lr : nil
            }
            let steps = try await proc.exportSteps(to: processing, progress: progress)
            file.processing = .init(base: baseRel, lines: lines,
                                    steps: steps.map { ProjectFile.Step(op: $0.0, file: $0.1.map { "Processing/" + $0 }) })
        }
        file.starParams = starParams
        if let s = starFile, fm.fileExists(atPath: s.path) { file.starFile = try await place(s) }

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(file).write(to: folder.appendingPathComponent("project.json"), options: .atomic)

        // compressed copies of an earlier (compacted) save that the project no longer uses: to the Trash
        var used = Set<String>()
        if let p = file.processing { for s in p.steps { if let f = s.file { used.insert(f) } } }
        var live = Set<String>()
        for u in Array(st.outputs.values) + [st.finalFile, proc.projectBase, starFile].compactMap({ $0 })
            + (proc.projectLines ?? []) + proc.stepFiles {
            live.insert(u.resolvingSymlinksInPath().standardizedFileURL.path)
        }
        var trashed = 0
        for sub in ["Workflow", "Processing", "Stars"] {
            let dir = folder.appendingPathComponent(sub, isDirectory: true)
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for name in names where !used.contains(sub + "/" + name) {
                let u = dir.appendingPathComponent(name)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: u.path, isDirectory: &isDir), !isDir.boolValue,
                      !live.contains(u.resolvingSymlinksInPath().standardizedFileURL.path) else { continue }
                if (try? fm.trashItem(at: u, resultingItemURL: nil)) != nil { trashed += 1 }
            }
            if (try? fm.contentsOfDirectory(atPath: dir.path))?.isEmpty == true { try? fm.removeItem(at: dir) }
        }
        if trashed > 0 { pipe.addLog("\(trashed) compressed file\(trashed == 1 ? "" : "s") of an earlier save no longer used by the project moved to the Trash.") }
        pipe.noteRecentProject(folder)
        return placed.count + rels.filter { !$0.isEmpty }.count
    }

    /// Same file already there (same size and date): nothing to copy.
    nonisolated static func sameFile(_ a: URL, _ b: URL) -> Bool {
        let fm = FileManager.default
        guard let x = try? fm.attributesOfItem(atPath: a.path), let y = try? fm.attributesOfItem(atPath: b.path) else { return false }
        return (x[.size] as? Int) == (y[.size] as? Int)
            && (x[.modificationDate] as? Date) == (y[.modificationDate] as? Date)
    }

    /// Compact project: the images needed to continue are written compressed (Workflow, Processing,
    /// Stars), and the plain Work folder is removed; quick results are made again when it is opened.
    /// For archiving or moving a project. The caller opens it again afterwards.
    static func compact(_ folder: URL, pipe: Pipeline, proc: Processor,
                        starParams: StarParams?, starFile: URL?,
                        progress: @escaping (String) -> Void) async throws -> Int {
        _ = try await save(to: folder, pipe: pipe, proc: proc, starParams: starParams, starFile: starFile, progress: progress)
        let n = try await writeCompressed(to: folder, pipe: pipe, proc: proc, starParams: starParams, starFile: starFile,
                                          progress: progress)
        let work = workFolder(of: folder)
        progress(LS("Removing the plain work files…"))
        try? FileManager.default.removeItem(at: work)
        return n
    }

    /// Writes the project folder compressed: project.json and the images needed to continue (see
    /// ProjectFile). Files of an earlier save that are no longer used go to the Trash. Returns how many
    /// images the project holds. `progress` gets a short status text.
    static func writeCompressed(to folder: URL, pipe: Pipeline, proc: Processor,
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

        /// Puts a file into the project once (by source path) and returns its relative path. FITS
        /// results are stored compressed (skipped when the project already has them unchanged); the
        /// stacks and other files are copied as they are.
        var copied: [String: String] = [:]
        func store(_ src: URL, in dir: URL, sub: String) async throws -> String {
            if let r = copied[src.standardizedFileURL.path] { return r }
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent(src.lastPathComponent)
            let same = src.standardizedFileURL.path == dest.standardizedFileURL.path
            let fits = ["fits", "fit", "fts"].contains(src.pathExtension.lowercased())
            if sub != "Input" && fits {
                let done = ProjectCache.unchanged(src, as: dest) || (same && FITS.isCompressed(dest))
                if !done {
                    progress(LS("Saving {0}…", src.lastPathComponent))
                    try await Task.detached { try ProjectCache.pack(src, to: dest) }.value
                }
            } else if !same {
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
                rels.append(try await store(src.url, in: inputDir, sub: "Input"))
            } else {
                rels.append("")
            }
        }
        file.sourceFiles = rels
        file.inputFile = rels.first(where: { !$0.isEmpty })

        // Results that are quick to make again are left out, unless something else needs the file itself
        // (a skipped step passing it on, the final image, Processing's base or lines, the Star composer).
        let sourcesThere = st.sources.filter { $0.kind != .ignore }.allSatisfy { fm.fileExists(atPath: $0.url.path) }
        func rebuildable(_ key: String) -> Bool {
            guard let stage = Int(key.split(separator: "|").first ?? "").flatMap(Stage.init(rawValue:)) else { return false }
            if key.hasSuffix(" background") { return stage == .background }
            guard rebuildStages.contains(stage) else { return false }
            return stage != .input || sourcesThere
        }
        var needed = Set<String>()
        // the reference survey as used (a view to compare with) is not kept: it comes with the step
        let isSurvey: (String) -> Bool = { $0.hasSuffix(" survey") }
        for (key, url) in st.outputs where !rebuildable(key) && !isSurvey(key) { needed.insert(url.standardizedFileURL.path) }
        for u in [st.finalFile, proc.projectBase, starFile].compactMap({ $0 }) + (proc.projectLines ?? []) {
            needed.insert(u.standardizedFileURL.path)
        }
        var rebuild: [String] = []
        for (key, url) in st.outputs.sorted(by: { $0.key < $1.key }) where fm.fileExists(atPath: url.path) && !isSurvey(key) {
            if rebuildable(key) && !needed.contains(url.standardizedFileURL.path) {
                rebuild.append(key)
                continue
            }
            file.outputs[key] = try await store(url, in: workflow, sub: "Workflow")
        }
        file.rebuild = rebuild.isEmpty ? nil : rebuild
        if let f = st.finalFile, fm.fileExists(atPath: f.path) {
            file.finalFile = try await store(f, in: workflow, sub: "Workflow")
        }

        if let base = proc.projectBase, fm.fileExists(atPath: base.path) {
            progress(LS("Saving processing steps…"))
            let baseRel = try await store(base, in: processing, sub: "Processing")
            var lines: [String]? = nil
            if let ls = proc.projectLines {
                var lr: [String] = []
                for l in ls where fm.fileExists(atPath: l.path) { lr.append(try await store(l, in: workflow, sub: "Workflow")) }
                lines = lr.count == ls.count ? lr : nil
            }
            let steps = try await proc.exportSteps(to: processing, progress: progress)
            file.processing = .init(base: baseRel, lines: lines,
                                    steps: steps.map { ProjectFile.Step(op: $0.0, file: $0.1.map { "Processing/" + $0 }) })
        }

        file.starParams = starParams
        if let s = starFile, fm.fileExists(atPath: s.path) {
            file.starFile = try await store(s, in: stars, sub: "Stars")
        }

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(file).write(to: folder.appendingPathComponent("project.json"), options: .atomic)

        // files of earlier saves that this project no longer uses: to the Trash (not deleted)
        var used = Set(copied.values)
        if let p = file.processing {
            used.insert(p.base)
            for l in p.lines ?? [] { used.insert(l) }
            for s in p.steps { if let f = s.file { used.insert(f) } }
        }
        // files the open session still uses stay until a later save (an older project opened in place)
        var live = Set(st.outputs.values.map { $0.standardizedFileURL.path })
        for u in [st.finalFile, proc.projectBase, starFile].compactMap({ $0 }) + (proc.projectLines ?? []) + proc.stepFiles {
            live.insert(u.standardizedFileURL.path)
        }
        var trashed = 0
        for sub in ["Workflow", "Processing", "Stars"] {
            let dir = folder.appendingPathComponent(sub, isDirectory: true)
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for name in names where !name.hasPrefix(".") && !used.contains(sub + "/" + name) {
                let u = dir.appendingPathComponent(name)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: u.path, isDirectory: &isDir), !isDir.boolValue,
                      !live.contains(u.standardizedFileURL.path) else { continue }
                if (try? fm.trashItem(at: u, resultingItemURL: nil)) != nil { trashed += 1 }
            }
        }
        if trashed > 0 { pipe.addLog("\(trashed) file\(trashed == 1 ? "" : "s") of an earlier save no longer used by the project moved to the Trash.") }
        if !rebuild.isEmpty { pipe.addLog("\(rebuild.count) quick result\(rebuild.count == 1 ? " is" : "s are") not stored; they are made again when the project is opened.") }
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
        // the project's own work folder: results are used where they are, new results go there;
        // compressed images (a compacted or older project) are expanded into it once
        let cache = workFolder(of: folder)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        ProjectCache.reset()
        var expandedTo: [String: URL] = [:]
        /// The file to use for a project file: an expanded copy when it is compressed (kept from an
        /// earlier opening when it is newer than the compressed file), else the file itself.
        func usable(_ rel: String, sub: String) async throws -> URL {
            let src = url(rel)
            if let e = expandedTo[src.path] { return e }
            guard FITS.isCompressed(src) else { expandedTo[src.path] = src; return src }
            let dest = cache.appendingPathComponent(sub, isDirectory: true).appendingPathComponent(src.lastPathComponent)
            let fm = FileManager.default
            let srcDate = (try? fm.attributesOfItem(atPath: src.path))?[.modificationDate] as? Date
            let destDate = (try? fm.attributesOfItem(atPath: dest.path))?[.modificationDate] as? Date
            if let s = srcDate, let d = destDate, d >= s {
                // expanded at an earlier opening
            } else {
                try await Task.detached { try ProjectCache.expand(src, to: dest) }.value
            }
            ProjectCache.note(dest, from: src)
            expandedTo[src.path] = dest
            return dest
        }
        var outputs: [String: URL] = [:]
        var missingResults: [String] = []
        for (k, rel) in file.outputs {
            // a result removed since the save (quick results dropped at quit, or a step run again after
            // the save without saving): made again, or its step to be run again
            if rel.hasPrefix("Work/") && !FileManager.default.fileExists(atPath: url(rel).path) {
                missingResults.append(k)
                continue
            }
            outputs[k] = try await usable(rel, sub: "Workflow")
        }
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
        // results gone that are not quick to make again: their step and the later ones are to run again
        let rebuildKeys = Set(file.rebuild ?? [])
        let lostFrom = missingResults.filter { !rebuildKeys.contains($0) }
            .compactMap { Int($0.split(separator: "|").first ?? "") }.min()
        if let first = lostFrom {
            done = done.filter { $0 < first }
            skipped = skipped.filter { $0 < first }
            outputs = outputs.filter { (Int($0.key.split(separator: "|").first ?? "") ?? 0) < first }
        }
        var finalURL: URL? = nil
        if let f = file.finalFile, !(f.hasPrefix("Work/") && !fm.fileExists(atPath: url(f).path)), lostFrom == nil {
            finalURL = try await usable(f, sub: "Workflow")
        }
        pipe.restoreProject(.init(sources: sources, inputStretched: file.inputStretched ?? false,
                                  settings: file.settings, outputs: legacy ? [:] : outputs,
                                  done: legacy ? [] : done.compactMap(Stage.init(rawValue:)),
                                  skipped: legacy ? [] : skipped.compactMap(Stage.init(rawValue:)),
                                  finalFile: finalURL,
                                  selectedStage: legacy ? .input : (Stage(rawValue: selected) ?? .input)))
        if let first = lostFrom, let st = Stage(rawValue: first) {
            pipe.addLog("Some results of this project were removed after it was saved (a step run again without saving): \(st.title) and the steps after it have to run again.")
        }
        if legacy {
            pipe.addLog("This project was saved by an older version, whose steps ran in a different order: its stacks and settings are loaded, the workflow has to run again. Processing and the Star composer are kept.")
        }
        pipe.workDirOverride = cache
        if let p = file.processing, !(p.base.hasPrefix("Work/") && !fm.fileExists(atPath: url(p.base).path)) {
            let base = try await usable(p.base, sub: "Processing")
            var lines: [URL]? = nil
            if let ls = p.lines {
                var l: [URL] = []
                for rel in ls { l.append(try await usable(rel, sub: "Workflow")) }
                lines = l
            }
            var steps: [(ToolOp, URL?)] = []
            for s in p.steps {
                if let f = s.file { steps.append((s.op, try await usable(f, sub: "Processing"))) } else { steps.append((s.op, nil)) }
            }
            await proc.restoreProject(base: base, lines: lines, steps: steps, folder: cache)
        }
        pipe.noteRecentProject(folder)
        if let r = file.rebuild, !r.isEmpty, !legacy {
            // Load stacks, Crop and Generate S, H, O: made when a step or a view needs them; the rest now
            let quick: Set<Stage> = [.input, .crop, .extract]
            let later = r.filter { k in !(Pipeline.stageOfKey(k).map(quick.contains) ?? false) || k.hasSuffix(" background") }
            pipe.markDropped(r.filter { !later.contains($0) })
            if !later.isEmpty { Task { await pipe.rebuildMissing(later) } }
        }
        return file
    }
}

