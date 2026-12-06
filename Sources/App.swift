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

@main
struct DracoSHOApp: App {
    @StateObject private var pipe = Pipeline()
    @StateObject private var proc = Processor()
    @StateObject private var comp = StarComposerModel()
    @StateObject private var auto = AutomationModel()

    init() {
        // Always show scroll bars in this app, so long lists show that they scroll.
        UserDefaults.standard.set("Always", forKey: "AppleShowScrollBars")
    }

    var body: some Scene {
        WindowGroup("Nebulist") {
            ContentView()
                .environmentObject(pipe)
                .environmentObject(proc)
                .environmentObject(comp)
                .environmentObject(auto)
                .jobStatus()
                .frame(minWidth: 1180, minHeight: 720)
        }
        .defaultSize(width: 1400, height: 860)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Nebulist") { openSettings(.about) }
            }
            CommandGroup(replacing: .newItem) {
                Button("New") {
                    pipe.newSession()
                    proc.reset()
                    comp.reset()
                }
                .keyboardShortcut("n")
                .disabled(pipe.running)
                Button("Open Stacks…") {
                    let panel = NSOpenPanel()
                    panel.allowsMultipleSelection = true
                    panel.message = "Choose a Draco file, a colour stack, a three-plane file or mono stacks (several together)"
                    panel.allowedContentTypes = StackFile.contentTypes
                    if panel.runModal() == .OK, !panel.urls.isEmpty {
                        pipe.assign(urls: panel.urls)
                    }
                }
                .keyboardShortcut("o")
                Menu("Open Recent") {
                    ForEach(pipe.recentFiles, id: \.self) { url in
                        Button(recentTitle(url)) {
                            if let folder = Pipeline.projectFolder(url) {
                                Task { await ProjectManager.shared.open(folder, pipe: pipe, proc: proc, comp: comp) }
                            } else {
                                pipe.openRecent(url)
                            }
                        }
                    }
                    if !pipe.recentFiles.isEmpty { Divider() }
                    Button("Clear Menu") { pipe.clearRecent() }
                        .disabled(pipe.recentFiles.isEmpty)
                }
                .disabled(pipe.running)
                Divider()
                Button("Open Project…") {
                    ProjectManager.shared.openWithPanel(pipe: pipe, proc: proc, comp: comp)
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(pipe.running)
                Button("Save Project…") {
                    ProjectManager.shared.saveWithPanel(pipe: pipe, proc: proc, comp: comp)
                }
                .keyboardShortcut("s")
                .disabled(pipe.running)
                Divider()
                Button("Clear Cache…") { WorkCache.clear(pipe: pipe, proc: proc, comp: comp) }
            }
        }

        Settings {
            SettingsView().environmentObject(pipe).environmentObject(proc).environmentObject(comp)
        }

        Window("NarrowbandNormalization", id: ProcDialog.nbn.rawValue) {
            NBNDialog().environmentObject(pipe).environmentObject(proc).jobStatus()
        }
        .defaultSize(width: 1300, height: 820)

        Window("Curves", id: ProcDialog.curves.rawValue) {
            CurvesDialog().environmentObject(pipe).environmentObject(proc).jobStatus()
        }
        .defaultSize(width: 1300, height: 820)

        Window("Vector Color Grading", id: ProcDialog.vectra.rawValue) {
            VectraDialog().environmentObject(pipe).environmentObject(proc).jobStatus()
        }
        .defaultSize(width: 1300, height: 860)

        Window("Local Contrast & Texture", id: ProcDialog.lct.rawValue) {
            LCTDialog().environmentObject(pipe).environmentObject(proc).jobStatus()
        }
        .defaultSize(width: 1300, height: 820)

        Window("Green Cast Removal", id: ProcDialog.scnr.rawValue) {
            SCNRDialog().environmentObject(pipe).environmentObject(proc).jobStatus()
        }
        .defaultSize(width: 1300, height: 820)

        Window("Social Media", id: "social-browser") {
            SocialBrowser().jobStatus()
        }
        .defaultSize(width: 1300, height: 900)

        Window("AstroBin", id: "astrobin") {
            AstroBinBrowser().environmentObject(pipe).environmentObject(proc).jobStatus()
        }
        .defaultSize(width: 1300, height: 860)

        Window("Match Reference", id: "match") {
            MatchDialog().environmentObject(proc).environmentObject(pipe).jobStatus()
        }
        .defaultSize(width: 1300, height: 760)

        Window("Noise Reduction", id: ProcDialog.nxt.rawValue) {
            NXTDialog().environmentObject(pipe).environmentObject(proc).jobStatus()
        }
        .defaultSize(width: 1300, height: 860)
    }

    /// File name, plus the folder when two recent files share a name.
    private func recentTitle(_ url: URL) -> String {
        let name = url.lastPathComponent
        if let folder = Pipeline.projectFolder(url) { return "\(folder.lastPathComponent) (project)" }
        // the stack inside a project: name it after the project
        if url.deletingLastPathComponent().lastPathComponent == "Input",
           Pipeline.isProject(url.deletingLastPathComponent().deletingLastPathComponent()) {
            return "\(name) — \(url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent)"
        }
        let same = pipe.recentFiles.filter { $0.lastPathComponent == name }.count
        return same > 1 ? "\(name) — \(url.deletingLastPathComponent().lastPathComponent)" : name
    }
}
