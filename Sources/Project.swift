// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import SwiftUI
import AppKit
import UniformTypeIdentifiers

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

@MainActor
final class ProjectManager: ObservableObject {
    static let shared = ProjectManager()
    @Published private(set) var busy: String?
    @Published private(set) var current: URL?

    // MARK: Save

    func saveWithPanel(pipe: Pipeline, proc: Processor, comp: StarComposerModel) {
        let panel = NSSavePanel()
        panel.title = LS("Save Project")
        panel.message = LS("Choose where to save the project. A folder with this name is created, holding every image the workflow produced.")
        panel.prompt = "Save"
        let name = pipe.settings.outputName.trimmingCharacters(in: .whitespaces)
        panel.nameFieldStringValue = current?.lastPathComponent
            ?? (name.isEmpty ? (pipe.combinedURL?.deletingPathExtension().lastPathComponent ?? LS("Nebulist project")) : name)
        panel.canCreateDirectories = true
        panel.directoryURL = defaultSaveFolder(pipe: pipe, proc: proc)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await save(to: url, pipe: pipe, proc: proc, comp: comp) }
    }

    /// Where the Save dialog opens: the folder holding the stacks (not inside an open project's own folder),
    /// else next to the open project, else next to the image in Processing.
    private func defaultSaveFolder(pipe: Pipeline, proc: Processor) -> URL? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        func exists(_ u: URL) -> Bool { fm.fileExists(atPath: u.path, isDirectory: &isDir) && isDir.boolValue }
        if let stacks = pipe.combinedURL?.deletingLastPathComponent().standardizedFileURL, exists(stacks) {
            // stacks kept inside the open project's folder: save beside the project, not into it
            if let proj = current?.standardizedFileURL, stacks.path == proj.path || stacks.path.hasPrefix(proj.path + "/") {
                return proj.deletingLastPathComponent()
            }
            return stacks
        }
        if let proj = current?.deletingLastPathComponent(), exists(proj) { return proj }
        if let img = proc.sourceURL?.deletingLastPathComponent(), exists(img) { return img }
        return nil
    }

    func save(to folder: URL, pipe: Pipeline, proc: Processor, comp: StarComposerModel) async {
        busy = LS("Saving project…")
        defer { busy = nil }
        pipe.addLog("Saving project to \(folder.path)…")
        let fm = FileManager.default
        do {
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
                    busy = LS("Saving {0}…", src.lastPathComponent)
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
                busy = LS("Saving processing steps…")
                let baseRel = try await store(base, in: processing, sub: "Processing")
                var lines: [String]? = nil
                if let ls = proc.projectLines {
                    var rels: [String] = []
                    for l in ls where fm.fileExists(atPath: l.path) { rels.append(try await store(l, in: workflow, sub: "Workflow")) }
                    lines = rels.count == ls.count ? rels : nil
                }
                let steps = try await proc.exportSteps(to: processing)
                file.processing = .init(base: baseRel, lines: lines,
                                        steps: steps.map { ProjectFile.Step(op: $0.0, file: "Processing/" + $0.1) })
            }

            file.starParams = comp.params
            if let s = comp.savedURL, fm.fileExists(atPath: s.path) {
                try fm.createDirectory(at: stars, withIntermediateDirectories: true)
                file.starFile = try await store(s, in: stars, sub: "Stars")
            }

            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            enc.dateEncodingStrategy = .iso8601
            try enc.encode(file).write(to: folder.appendingPathComponent("project.json"), options: .atomic)
            current = folder
            pipe.noteRecentProject(folder)
            pipe.addLog("Project saved to \(folder.path) (\(copied.count) images).")
        } catch {
            pipe.addLog("Saving the project failed: \(error.localizedDescription)")
            let alert = NSAlert()
            alert.messageText = LS("The project could not be saved")
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    // MARK: Load

    func openWithPanel(pipe: Pipeline, proc: Processor, comp: StarComposerModel) {
        let panel = NSOpenPanel()
        panel.title = LS("Open Project")
        panel.message = LS("Choose a project folder (or its project.json)")
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.json, .folder]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, var url = panel.url else { return }
        if url.lastPathComponent == "project.json" { url = url.deletingLastPathComponent() }
        Task { await open(url, pipe: pipe, proc: proc, comp: comp) }
    }

    func open(_ folder: URL, pipe: Pipeline, proc: Processor, comp: StarComposerModel) async {
        busy = LS("Opening project…")
        defer { busy = nil }
        do {
            let data = try Data(contentsOf: folder.appendingPathComponent("project.json"))
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            let file = try dec.decode(ProjectFile.self, from: data)
            func url(_ rel: String) -> URL { folder.appendingPathComponent(rel) }

            proc.reset()
            comp.reset()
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
            if let sp = file.starParams { comp.params = sp }
            current = folder
            pipe.noteRecentProject(folder)
            pipe.addLog("Opened project \(folder.lastPathComponent) (saved \(file.savedAt.formatted(date: .abbreviated, time: .shortened))).")
        } catch {
            let alert = NSAlert()
            alert.messageText = LS("The project could not be opened")
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
}
