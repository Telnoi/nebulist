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
        do {
            let n = try await ProjectIO.save(to: folder, pipe: pipe, proc: proc,
                                             starParams: comp.params, starFile: comp.savedURL,
                                             progress: { [weak self] in self?.busy = $0 })
            current = folder
            pipe.addLog("Project saved to \(folder.path) (\(n) images).")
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
            let file = try await ProjectIO.open(folder, pipe: pipe, proc: proc)
            comp.reset()
            if let sp = file.starParams { comp.params = sp }
            current = folder
            pipe.addLog("Opened project \(folder.lastPathComponent) (saved \(file.savedAt.formatted(date: .abbreviated, time: .shortened))).")
        } catch {
            let alert = NSAlert()
            alert.messageText = LS("The project could not be opened")
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
}
