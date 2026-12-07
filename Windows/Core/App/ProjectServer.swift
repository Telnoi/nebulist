// Nebulist for Windows — projects and recipes, in the same files as the Mac app: a project saved on a Mac
// opens here and the other way round, and recipes run the same Processing actions.
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// The open project and the loaded recipe. The Star composer is not part of this build, so its settings
/// and final image from a project or recipe are kept as they are and written back when saving again.
final class ProjectSession {
    var folder: URL?
    var starParams: StarParams?
    var starFile: URL?
    var recipe: Recipe?
    var recipeName: String?
    var status: String?
    var busy: String?
    var autoRunning = false
}

extension AppServer {
    func handleProject(_ r: HTTPRequest) -> HTTPResponse? {
        switch (r.method, r.path) {
        case ("POST", "/api/project/save"):
            let (name, folder) = onMain { () -> (String, String?) in
                let pipe = self.pipe
                let n = pipe.settings.outputName.trimmingCharacters(in: .whitespaces)
                let name = self.session.folder?.lastPathComponent
                    ?? (n.isEmpty ? (pipe.combinedURL?.deletingPathExtension().lastPathComponent ?? "Nebulist project") : n)
                return (name, self.defaultSaveFolder()?.path)
            }
            guard let path = FileDialog.saveProject(name: name, in: folder) else { return .json(["cancelled": true]) }
            let url = URL(fileURLWithPath: path, isDirectory: true)
            onMainAsync { await self.saveProject(to: url) }
            return .ok
        case ("POST", "/api/project/open"):
            guard let path = FileDialog.openProject() else { return .json(["cancelled": true]) }
            let url = URL(fileURLWithPath: path, isDirectory: true)
            onMainAsync { await self.openProject(url) }
            return .ok
        case ("POST", "/api/recipe/load"):
            guard let path = FileDialog.openRecipe() else { return .json(["cancelled": true]) }
            let url = URL(fileURLWithPath: path)
            do {
                let rec = try Recipe.read(url)
                session.recipe = rec
                session.recipeName = url.deletingPathExtension().lastPathComponent
                session.status = LS("Recipe loaded: {0}.", rec.summary)
            } catch {
                session.status = LS("Could not read the recipe: {0}", error.localizedDescription)
            }
            return .ok
        case ("POST", "/api/recipe/save"):
            let (rec, base) = onMain { () -> (Recipe, String) in
                // the Star composer settings of a loaded recipe or project are kept
                (Recipe(processing: self.proc.steps.map(\.op), starComposer: self.session.recipe?.starComposer ?? self.session.starParams),
                 Pipeline.outputBase(self.pipe.settings.outputName, palette: self.pipe.palette))
            }
            guard let path = FileDialog.save(name: "\(base) recipe", ext: "json") else { return .json(["cancelled": true]) }
            let url = URL(fileURLWithPath: path)
            do {
                try rec.write(to: url)
                session.recipe = rec
                session.recipeName = url.deletingPathExtension().lastPathComponent
                session.status = LS("Recipe saved: {0}.", rec.summary)
            } catch {
                session.status = LS("Could not save the recipe: {0}", error.localizedDescription)
            }
            return .ok
        case ("POST", "/api/recipe/clear"):
            session.recipe = nil; session.recipeName = nil; session.status = nil
            return .ok
        default: return nil
        }
    }

    /// What the page shows of projects and recipes (part of /api/state).
    func projectInfo() -> [String: Any] {
        var out: [String: Any] = ["autoRunning": session.autoRunning]
        if let f = session.folder { out["project"] = f.lastPathComponent; out["projectPath"] = f.path }
        if let n = session.recipeName { out["recipe"] = n }
        if let r = session.recipe { out["recipeSummary"] = r.summary; out["recipeSteps"] = r.processing.count }
        if let s = session.status { out["status"] = s }
        if let b = session.busy { out["busy"] = b }
        return out
    }

    /// Where Save Project opens, as on the Mac: the folder holding the stacks (not inside an open project's
    /// own folder), else next to the open project, else next to the image in Processing.
    @MainActor
    private func defaultSaveFolder() -> URL? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        func exists(_ u: URL) -> Bool { fm.fileExists(atPath: u.path, isDirectory: &isDir) && isDir.boolValue }
        if let stacks = pipe.combinedURL?.deletingLastPathComponent().standardizedFileURL, exists(stacks) {
            if let proj = session.folder?.standardizedFileURL, stacks.path == proj.path || stacks.path.hasPrefix(proj.path + "/") {
                return proj.deletingLastPathComponent()
            }
            return stacks
        }
        if let proj = session.folder?.deletingLastPathComponent(), exists(proj) { return proj }
        if let img = proc.sourceURL?.deletingLastPathComponent(), exists(img) { return img }
        return nil
    }

    @MainActor
    func saveProject(to folder: URL) async {
        session.busy = LS("Saving project…")
        defer { session.busy = nil }
        pipe.addLog("Saving project to \(folder.path)…")
        do {
            let n = try await ProjectIO.save(to: folder, pipe: pipe, proc: proc,
                                             starParams: session.starParams, starFile: session.starFile,
                                             progress: { [weak self] in self?.session.busy = $0 })
            session.folder = folder
            if let s = session.starFile, s.lastPathComponent.isEmpty == false {
                session.starFile = folder.appendingPathComponent("Stars").appendingPathComponent(s.lastPathComponent)
            }
            session.status = LS("Project saved.")
            pipe.addLog("Project saved to \(folder.path) (\(n) images).")
        } catch {
            pipe.addLog("Saving the project failed: \(error.localizedDescription)")
            session.status = LS("The project could not be saved") + ": " + error.localizedDescription
        }
    }

    @MainActor
    func openProject(_ folder: URL) async {
        session.busy = LS("Opening project…")
        defer { session.busy = nil }
        do {
            let file = try await ProjectIO.open(folder, pipe: pipe, proc: proc)
            session.folder = folder
            session.starParams = file.starParams
            session.starFile = file.starFile.map { folder.appendingPathComponent($0) }
            session.status = nil
            let f = DateFormatter()
            f.dateStyle = .medium; f.timeStyle = .short
            pipe.addLog("Opened project \(folder.lastPathComponent) (saved \(f.string(from: file.savedAt))).")
        } catch {
            session.status = LS("The project could not be opened") + ": " + error.localizedDescription
            pipe.addLog("Opening the project failed: \(error.localizedDescription)")
        }
    }

    /// The automatic run through Processing, as on the Mac: steps up to LRGB combination, then the combined
    /// result in Processing with the recipe's actions applied, saved as <name>_processed.fits.
    @MainActor
    func autoRun(from start: Stage) async {
        guard !session.autoRunning, pipe.canRun else { return }
        session.autoRunning = true
        defer { session.autoRunning = false }
        let pipe = self.pipe, proc = self.proc
        let job = Jobs.shared.begin(LS("Automatic run")) { pipe.cancel() }
        defer { Jobs.shared.end(job) }
        func stopped() -> Bool {
            guard job.cancelled else { return false }
            session.status = LS("Stopped with Esc.")
            pipe.addLog("■ Automatic run stopped")
            return true
        }
        session.status = LS("Running steps {0}–{1}…", start.rawValue + 1, Stage.processing.rawValue + 1)
        pipe.addLog("▶▶ Automatic run of steps \(start.rawValue + 1)–\(Stage.processing.rawValue + 1)\(session.recipeName.map { " with recipe “\($0)”" } ?? "")")
        if start <= .combine {
            let ok = await pipe.runAllAndWait(from: start, through: .combine)
            if stopped() { return }
            guard ok else { session.status = LS("Stopped: a step failed or was cancelled (see the log)."); return }
        }
        pipe.selectedStage = .processing
        await proc.loadCombined(from: pipe)
        if stopped() { return }
        proc.recipeRunning = true
        defer { proc.recipeRunning = false }
        for op in session.recipe?.processing ?? [] {
            if stopped() { return }
            var step = op
            if case .nxt(let args, _) = op { step = .nxt(args, pipe.settings.tools.rcAstro) }
            session.status = LS("Processing: {0}…", step.tool.title)
            pipe.addLog("Processing: \(step.tool.title) — \(step.summary)")
            let applied = await proc.apply(step)
            if stopped() { return }
            guard applied else {
                session.status = LS("Stopped in Processing: {0}.", proc.status ?? LS("{0} failed", step.tool.title))
                return
            }
        }
        await proc.flush()
        guard proc.hasImage else { session.status = LS("Done."); return }
        let folder = pipe.outputFolder ?? pipe.inputFolder ?? FileManager.default.temporaryDirectory
        let base = Pipeline.outputBase(pipe.settings.outputName, palette: pipe.palette)
        let url = folder.appendingPathComponent("\(base)_processed.fits")
        await proc.save(to: url, tiff: false)
        if stopped() { return }
        session.status = LS("Done. Processed image: {0}.", url.lastPathComponent)
        pipe.addLog("✔ Automatic run finished. " + (session.status ?? ""))
    }
}
