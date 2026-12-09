// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation
import AppKit

/// Keeps track of the work folders the app has created, so they can be removed safely.
enum WorkCache {
    private static let key = "KnownWorkFolders"
    static let marker = ".dracosho-work"

    /// Remembers a work folder (and marks it as ours). A saved project's Work folder is the project's
    /// own: it is not a cache and is never offered for removal.
    static func register(_ url: URL) {
        if ProjectIO.isProjectWork(url) { return }
        let m = url.appendingPathComponent(marker)
        if !FileManager.default.fileExists(atPath: m.path) {
            FileManager.default.createFile(atPath: m.path, contents: Data(LS("Nebulist work files").utf8))
        }
        var list = UserDefaults.standard.stringArray(forKey: key) ?? []
        if !list.contains(url.path) {
            list.append(url.path)
            UserDefaults.standard.set(list, forKey: key)
        }
    }

    /// Everything that can be removed: work folders, temporary files and the online Gaia cache.
    @MainActor static func candidates(pipe: Pipeline) -> [URL] {
        let fm = FileManager.default
        var paths = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        if let w = pipe.workDir { paths.insert(w.path) }
        if let input = pipe.inputFolder {
            paths.insert(input.appendingPathComponent("DracoSHO work", isDirectory: true).path)
        }
        var urls = paths.map { URL(fileURLWithPath: $0, isDirectory: true) }.filter { url in
            // Only folders the app created: named "DracoSHO work" or carrying the marker file; never a
            // saved project's Work folder, nor a link left where a work folder moved into a project.
            !ProjectIO.isProjectWork(url) && !isLink(url) &&
            fm.fileExists(atPath: url.path) &&
                (url.lastPathComponent == "DracoSHO work" || fm.fileExists(atPath: url.appendingPathComponent(marker).path))
        }
        let tmp = fm.temporaryDirectory
        if let items = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) {
            urls += items.filter { $0.lastPathComponent == "DracoSHO" || $0.lastPathComponent.hasPrefix("DracoSHO-") }
        }
        let gaia = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("DracoSHO", isDirectory: true)
        if fm.fileExists(atPath: gaia.path) { urls.append(gaia) }
        return urls
    }

    static func isLink(_ url: URL) -> Bool {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    /// At launch: the links left where work folders moved into projects are removed, as is the old place
    /// where opened projects were expanded; work folders of sessions never saved as a project and unused
    /// for two weeks are listed once, to remove or keep.
    @MainActor static func launchCleanup() async {
        let fm = FileManager.default
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        try? fm.removeItem(at: caches.appendingPathComponent("DracoSHO/Open projects", isDirectory: true))
        var list = UserDefaults.standard.stringArray(forKey: key) ?? []
        let kept = Set(UserDefaults.standard.stringArray(forKey: keptKey) ?? [])
        var stale: [URL] = []
        let limit = Date().addingTimeInterval(-14 * 24 * 3600)
        for path in list {
            let u = URL(fileURLWithPath: path, isDirectory: true)
            if isLink(u) {
                try? fm.removeItem(at: u)
                list.removeAll { $0 == path }
                continue
            }
            guard fm.fileExists(atPath: path), !ProjectIO.isProjectWork(u) else { list.removeAll { $0 == path }; continue }
            if kept.contains(path) { continue }
            if lastChange(u) < limit { stale.append(u) }
        }
        UserDefaults.standard.set(list, forKey: key)
        guard !stale.isEmpty else { return }
        try? await Task.sleep(nanoseconds: 1_500_000_000)   // after the window is up
        let bytes = size(of: stale)
        let alert = NSAlert()
        alert.messageText = LS("Remove old work files?")
        let names = stale.prefix(8).map { "• " + $0.path }.joined(separator: "\n") + (stale.count > 8 ? "\n• …" : "")
        alert.informativeText = LS("These work folders belong to sessions that were never saved as a project and have not been used for two weeks. Removing them frees {0}:", ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) + "\n\n" + names
        alert.addButton(withTitle: LS("Remove"))
        alert.addButton(withTitle: LS("Keep"))
        if alert.runModal() == .alertFirstButtonReturn {
            for u in stale { try? fm.removeItem(at: u) }
            UserDefaults.standard.set(list.filter { p in !stale.contains { $0.path == p } }, forKey: key)
        } else {
            UserDefaults.standard.set(Array(kept) + stale.map(\.path), forKey: keptKey)
        }
    }
    private static let keptKey = "KeptWorkFolders"

    /// The newest modification date of anything in a folder.
    static func lastChange(_ url: URL) -> Date {
        var newest = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date ?? .distantPast
        if let en = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for case let f as URL in en {
                if let d = try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, d > newest { newest = d }
            }
        }
        return newest
    }

    static func size(of urls: [URL]) -> Int64 {
        var total: Int64 = 0
        for u in urls {
            guard let en = FileManager.default.enumerator(at: u, includingPropertiesForKeys: [.fileSizeKey]) else { continue }
            for case let f as URL in en {
                total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
        return total
    }

    /// Asks, then removes the work files and resets the results that pointed to them.
    @MainActor static func clear(pipe: Pipeline, proc: Processor, comp: StarComposerModel) {
        guard !pipe.running else {
            let a = NSAlert()
            a.messageText = LS("Stop the running steps first.")
            a.runModal()
            return
        }
        let urls = candidates(pipe: pipe)
        let bytes = size(of: urls)
        let alert = NSAlert()
        if urls.isEmpty {
            alert.messageText = LS("There are no work files to remove.")
            alert.runModal()
            return
        }
        alert.messageText = LS("Remove all work files?")
        let list = urls.prefix(8).map { "• " + $0.path }.joined(separator: "\n") + (urls.count > 8 ? "\n• …" : "")
        alert.informativeText = "This frees \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)):\n\n\(list)\n\nYour input files, final images and saved files are kept. Steps will have to be run again."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        var failed: [String] = []
        for u in urls {
            do { try FileManager.default.removeItem(at: u) } catch { failed.append(u.lastPathComponent) }
        }
        UserDefaults.standard.removeObject(forKey: key)
        pipe.resetAll()
        proc.reset()
        comp.reset()
        pipe.addLog("Work files removed (\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)))"
                    + (failed.isEmpty ? "." : "; could not remove: " + failed.joined(separator: ", ")))
    }
}
