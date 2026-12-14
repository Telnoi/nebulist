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
    /// The menus and window titles follow the interface language.
    @ObservedObject private var lang = Lang.shared

    init() {
        if CommandLine.arguments.contains("--affine-probe") {
            let args = CommandLine.arguments
            let lights = URL(fileURLWithPath:args[2],isDirectory:true)
            let base = lights.deletingLastPathComponent()
            let output = URL(fileURLWithPath:args[3],isDirectory:true)
            var options = StackOptions()
            options.drizzle = true
            options.drop = 0.95
            do {
                _ = try StackEngine.run(folders:[.lights:lights,.darks:base.appendingPathComponent("Darks_180s"),
                    .flats:base.appendingPathComponent("Flats_HOO_3s")],output:output,options:options) { event in
                    if event.phase != nil { print(event.message); fflush(stdout) }
                }
                exit(0)
            } catch {
                print(error)
                exit(1)
            }
        }
        // `Nebulist --selftest`: check the core operations, time the heavy ones, and quit
        if CommandLine.arguments.contains("--selftest") { SelfTest.runAndExit() }
        // Always show scroll bars in this app, so long lists show that they scroll.
        UserDefaults.standard.set("Always", forKey: "AppleShowScrollBars")
    }

    var body: some Scene {
        WindowGroup(LS("Nebulist"), id:"workflow") {
            MainWindowContent().languageRoot()
                .environmentObject(pipe)
                .environmentObject(proc)
                .environmentObject(comp)
                .environmentObject(auto)
                .jobStatus()
                .background(SettingsOpener())
                .frame(minWidth: 1180, minHeight: 720)
                .task { await UpdateChecker.shared.checkAtLaunch() }
                .task { await WorkCache.launchCleanup() }
        }
        .defaultSize(width: 1400, height: 860)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button(LS("About Nebulist")) { openSettings(.about) }
                Button(LS("Check for Updates…")) { Task { await UpdateChecker.shared.check(manual: true) } }
            }
            CommandGroup(after: .help) { BugTrackerMenuItems() }
            CommandGroup(replacing: .newItem) {
                Button(LS("New")) {
                    pipe.newSession()
                    proc.reset()
                    comp.reset()
                }
                .keyboardShortcut("n")
                .disabled(pipe.running)
                Button(LS("Open Stacks…")) {
                    let panel = NSOpenPanel()
                    panel.allowsMultipleSelection = true
                    panel.message = LS("Choose a Draco file, a colour stack, a three-plane file or mono stacks (several together)")
                    panel.allowedContentTypes = StackFile.contentTypes
                    if panel.runModal() == .OK, !panel.urls.isEmpty {
                        pipe.assign(urls: panel.urls)
                    }
                }
                .keyboardShortcut("o")
                Menu(LS("Open Recent")) {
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
                    Button(LS("Clear Menu")) { pipe.clearRecent() }
                        .disabled(pipe.recentFiles.isEmpty)
                }
                .disabled(pipe.running)
                Divider()
                Button(LS("Open Project…")) {
                    ProjectManager.shared.openWithPanel(pipe: pipe, proc: proc, comp: comp)
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(pipe.running)
                Button(LS("Save Project…")) {
                    ProjectManager.shared.saveWithPanel(pipe: pipe, proc: proc, comp: comp)
                }
                .keyboardShortcut("s")
                .disabled(pipe.running)
                Button(LS("Compact Project…")) {
                    Task { await ProjectManager.shared.compact(pipe: pipe, proc: proc, comp: comp) }
                }
                .disabled(pipe.running)
                Divider()
                Button(LS("Clear Cache…")) { WorkCache.clear(pipe: pipe, proc: proc, comp: comp) }
            }
        }

        Settings {
            SettingsView().shortcutFooter(Shortcuts.settings).languageRoot().environmentObject(pipe).environmentObject(proc).environmentObject(comp)
        }

        Window(LS("NarrowbandNormalization"), id: ProcDialog.nbn.rawValue) {
            NBNDialog().languageRoot().environmentObject(pipe).environmentObject(proc).jobStatus()
        }
        .defaultSize(width: 1300, height: 820)

        Window(LS("Curves"), id: ProcDialog.curves.rawValue) {
            CurvesDialog().languageRoot().environmentObject(pipe).environmentObject(proc).jobStatus()
        }
        .defaultSize(width: 1300, height: 820)

        Window(LS("Vector Color Grading"), id: ProcDialog.vectra.rawValue) {
            VectraDialog().languageRoot().environmentObject(pipe).environmentObject(proc).jobStatus()
        }
        .defaultSize(width: 1300, height: 860)

        Window(LS("Local Contrast & Texture"), id: ProcDialog.lct.rawValue) {
            LCTDialog().languageRoot().environmentObject(pipe).environmentObject(proc).jobStatus()
        }
        .defaultSize(width: 1300, height: 820)

        Window(LS("Color LUT"), id: ProcDialog.lut.rawValue) {
            ColorLUTDialog().languageRoot().environmentObject(proc).jobStatus()
        }
        .defaultSize(width: 1200, height: 800)
        Window(LS("Green Cast Removal"), id: ProcDialog.scnr.rawValue) {
            SCNRDialog().languageRoot().environmentObject(pipe).environmentObject(proc).jobStatus()
        }
        .defaultSize(width: 1300, height: 820)

        Window(LS("Retouch"), id: ProcDialog.residue.rawValue) {
            ResidueDialog().languageRoot().environmentObject(pipe).environmentObject(proc).jobStatus()
        }
        .defaultSize(width: 1300, height: 820)

        Window("Finaltouch", id: ProcDialog.finalTouch.rawValue) {
            FinalTouchDialog().languageRoot().environmentObject(pipe).environmentObject(proc).jobStatus()
        }
        .defaultSize(width: 1320, height: 900)

        Window(LS("Social Media"), id: "social-browser") {
            SocialBrowser().shortcutFooter(Shortcuts.browser).languageRoot().jobStatus()
        }
        .defaultSize(width: 1300, height: 900)

        Window(LS("AstroBin"), id: "astrobin") {
            AstroBinBrowser().shortcutFooter(Shortcuts.browser).languageRoot().environmentObject(pipe).environmentObject(proc).jobStatus()
        }
        .defaultSize(width: 1300, height: 860)

        Window(LS("Match Reference"), id: "match") {
            MatchDialog().shortcutFooter(Shortcuts.match).languageRoot().environmentObject(proc).environmentObject(pipe).jobStatus()
                .background(ToolWindowBehavior())
        }
        .defaultSize(width: 1300, height: 760)

        Window(LS("Bug tracker"), id: "bugs") {
            BugTrackerView().shortcutFooter(Shortcuts.bugs).languageRoot().environmentObject(pipe).jobStatus()
        }
        .defaultSize(width: 1100, height: 720)

        Window(LS("Noise Reduction"), id: ProcDialog.nxt.rawValue) {
            NXTDialog().languageRoot().environmentObject(pipe).environmentObject(proc).jobStatus()
        }
        .defaultSize(width: 1300, height: 860)

        Window(LS("Smart telescope"), id: "control") {
            ControlView().languageRoot().environmentObject(pipe).environmentObject(proc).environmentObject(comp)
                .background(ToolWindowBehavior())
                .jobStatus()
        }
        .defaultSize(width: 1180, height: 820)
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
