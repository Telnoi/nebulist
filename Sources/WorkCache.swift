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

    /// Remembers a work folder (and marks it as ours).
    static func register(_ url: URL) {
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
            // Only folders the app created: named "DracoSHO work" or carrying the marker file.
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
