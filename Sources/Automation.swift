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
        for tool in [ProcDialog.nbn, .curves, .vectra, .lct, .nxt] {
            if let c = counts[tool] { parts.append(c == 1 ? tool.title : "\(tool.title) ×\(c)") }
        }
        if parts.isEmpty { parts.append(LS("no processing actions")) }
        if let s = starComposer { parts.append(LS("star colors: {0}", LS(s.colorMode.rawValue))) }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Automation

@MainActor
final class AutomationModel: ObservableObject {
    @Published var lastStage: Stage = .starComposer
    @Published private(set) var recipe: Recipe?
    @Published private(set) var recipeName: String?
    @Published private(set) var running = false
    @Published private(set) var status: String?

    func loadRecipe() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType.json]
        panel.message = LS("Choose a Nebulist recipe")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            let r = try dec.decode(Recipe.self, from: data)
            recipe = r
            recipeName = url.deletingPathExtension().lastPathComponent
            status = LS("Recipe loaded: {0}.", r.summary)
        } catch {
            status = LS("Could not read the recipe: {0}", error.localizedDescription)
        }
    }

    func clearRecipe() {
        recipe = nil
        recipeName = nil
        status = nil
    }

    /// Records the actions applied in Processing and the current Star composer settings.
    func saveRecipe(proc: Processor, comp: StarComposerModel, pipe: Pipeline) {
        let r = Recipe(processing: proc.steps.map(\.op), starComposer: comp.params)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType.json]
        let base = Pipeline.outputBase(pipe.settings.outputName, palette: pipe.palette)
        panel.nameFieldStringValue = "\(base) recipe.json"
        panel.message = LS("Save the Processing actions and Star composer settings as a recipe")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            enc.dateEncodingStrategy = .iso8601
            try enc.encode(r).write(to: url)
            recipe = r
            recipeName = url.deletingPathExtension().lastPathComponent
            status = LS("Recipe saved: {0}.", r.summary)
        } catch {
            status = LS("Could not save the recipe: {0}", error.localizedDescription)
        }
    }

    /// Runs steps 1…lastStage one after another; Processing and Star composer use the recipe.
    func run(from start: Stage = .input, pipe: Pipeline, proc: Processor, comp: StarComposerModel) async {
        guard !running, pipe.canRun else { return }
        running = true
        let job = Jobs.shared.begin(LS("Automatic run")) { pipe.cancel() }
        defer { running = false; Jobs.shared.end(job) }
        func stopped() -> Bool {
            guard job.cancelled else { return false }
            status = LS("Stopped with Esc.")
            pipe.addLog("■ Automatic run stopped with Esc")
            return true
        }
        let end = max(lastStage, start)
        status = LS("Running steps {0}–{1}…", start.rawValue + 1, end.rawValue + 1)
        pipe.addLog("▶▶ Automatic run of steps \(start.rawValue + 1)–\(end.rawValue + 1)\(recipeName.map { " with recipe “\($0)”" } ?? "")")

        if start <= .combine {
            let ok = await pipe.runAllAndWait(from: start, through: min(end, .combine))
            if stopped() { return }
            guard ok else {
                status = LS("Stopped: a step failed or was cancelled (see the log).")
                return
            }
        }

        if end >= .processing && start <= .processing {
            pipe.selectedStage = .processing
            await proc.loadCombined(from: pipe)
            if stopped() { return }
            // the main view's Undo / Redo wait until the recipe's steps are all applied
            proc.recipeRunning = true
            defer { proc.recipeRunning = false }
            for op in recipe?.processing ?? [] {
                if stopped() { return }
                var step = op
                if case .nxt(let args, _) = op { step = .nxt(args, pipe.settings.tools.rcAstro) }
                status = LS("Processing: {0}…", step.tool.title)
                pipe.addLog("Processing: \(step.tool.title) — \(step.summary)")
                let applied = await proc.apply(step)
                if stopped() { return }
                guard applied else {
                    status = LS("Stopped in Processing: {0}.", proc.status ?? LS("{0} failed", step.tool.title))
                    return
                }
            }
            await proc.flush()
        }

        if end >= .starComposer {
            if !proc.hasImage { await proc.loadCombined(from: pipe) }
            pipe.selectedStage = .starComposer
            status = LS("Star composer…")
            await comp.prepare(pipe: pipe, force: true)
            if stopped() { return }
            guard comp.ready, let starless = proc.full else {
                status = LS("Stopped in Star composer: {0}.", comp.requirements(pipe) ?? comp.status ?? LS("the stars could not be prepared"))
                return
            }
            if var p = recipe?.starComposer {
                if comp.calibration == nil { p.whiteRef = .fieldAverage }
                // broadband stars keep their true colours, whatever the recipe was made with
                if pipe.colourWorkflow { p.colorMode = .keep }
                comp.params = p
            }
            if comp.params.colorMode == .catalog { await comp.buildCatalogMap(pipe: pipe) }
            if stopped() { return }
            let folder = pipe.outputFolder ?? pipe.inputFolder ?? FileManager.default.temporaryDirectory
            let base = Pipeline.outputBase(pipe.settings.outputName, palette: pipe.palette)
            let url = folder.appendingPathComponent("\(base)_final_stars.fits")
            await comp.save(starless: starless, to: url, tiff: false, layerOnly: false, pipe: pipe)
            if stopped() { return }
            status = LS("Done. Final image: {0}.", url.lastPathComponent)
        } else if end >= .processing, proc.hasImage {
            let folder = pipe.outputFolder ?? pipe.inputFolder ?? FileManager.default.temporaryDirectory
            let base = Pipeline.outputBase(pipe.settings.outputName, palette: pipe.palette)
            let url = folder.appendingPathComponent("\(base)_processed.fits")
            await proc.save(to: url, tiff: false)
            if stopped() { return }
            status = LS("Done. Processed image: {0}.", url.lastPathComponent)
        } else {
            status = LS("Done.")
        }
        pipe.addLog("✔ Automatic run finished. " + (status ?? ""))
    }
}

// MARK: - Sidebar section

struct AutomationSection: View {
    @EnvironmentObject var pipe: Pipeline
    @EnvironmentObject var proc: Processor
    @EnvironmentObject var comp: StarComposerModel
    @EnvironmentObject var auto: AutomationModel

    var body: some View {
        Section(LS("Automatic processing")) {
            IPicker("Run through", selection: $auto.lastStage) {
                ForEach(Stage.allCases.filter { $0 != .input && $0 != .signature && $0 != .social && (!pipe.notApplicable($0) || $0 == auto.lastStage) }) { s in
                    Text("\(s.rawValue + 1). \(s.title)").tag(s)
                }
            }
            .help(LS("Steps 1 up to this one run one after another; each starts when the previous one has finished"))
            HStack(spacing: 6) {
                Image(systemName: "doc.text")
                    .foregroundStyle(.secondary)
                Text(auto.recipeName ?? LS("No recipe"))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(auto.recipe == nil ? .secondary : .primary)
                Spacer(minLength: 0)
                Menu {
                    Button(LS("Load recipe…")) { auto.loadRecipe() }
                    Button(LS("Save current as recipe…")) { auto.saveRecipe(proc: proc, comp: comp, pipe: pipe) }
                        .disabled(proc.steps.isEmpty && !comp.ready)
                    Divider()
                    Button(LS("Clear recipe")) { auto.clearRecipe() }
                        .disabled(auto.recipe == nil)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "ellipsis.circle").font(.system(size: 14))
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    }
                }
                .quietMenu()
            }
            .help(auto.recipe?.summary ?? LS("A recipe holds the Processing actions and Star composer settings to apply"))
            Button {
                var later: Set<Stage> = []
                if !proc.steps.isEmpty { later.insert(.processing) }
                if comp.saved { later.insert(.starComposer) }
                pipe.confirmRerun(from: .input, through: auto.lastStage, alsoDone: later) {
                    Task { await auto.run(pipe: pipe, proc: proc, comp: comp) }
                }
            } label: {
                Label(auto.running ? LS("Running…") : LS("Run automatically"), systemImage: "play.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(auto.running || !pipe.canRun)
            if let s = auto.status {
                Text(s).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
