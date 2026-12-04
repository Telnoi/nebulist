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

/// The pages of the Settings window.
enum SettingsCategory: String, CaseIterable, Identifiable {
    case tools, storage, catalogue, ai, social, glossary, about
    var id: String { rawValue }

    var title: String {
        switch self {
        case .tools: return "External tools"
        case .storage: return "Work files"
        case .catalogue: return "Star catalogue"
        case .ai: return "Signature AI"
        case .social: return "Social media"
        case .glossary: return "Glossary"
        case .about: return "About & credits"
        }
    }

    var icon: String {
        switch self {
        case .tools: return "wrench.and.screwdriver"
        case .storage: return "externaldrive"
        case .catalogue: return "star.circle"
        case .ai: return "signature"
        case .social: return "square.and.arrow.up"
        case .glossary: return "book"
        case .about: return "info.circle"
        }
    }

    /// What the page is for, in plain words, shown at its top.
    var intro: String {
        switch self {
        case .tools:
            return "Some workflow steps use separate programs made by others: GraXpert removes gradients, RC-Astro's tools sharpen (deconvolution), reduce noise and remove stars, and SyQon Starless is an alternative for star removal. Nebulist starts them in the background, so it needs to know where they are installed. A green check means the program was found."
        case .storage:
            return "Every workflow step saves its result as a work file. That is what lets you go back a step, compare before and after, and continue later without waiting again. They take a few GB per image; delete them when you are done."
        case .catalogue:
            return "To give stars their true colours, Star composer recognises which part of the sky your image shows (plate solving) and looks up each star in the Gaia catalogue. By default this uses the online Gaia service. If you have PixInsight's offline Gaia files, add their folder here to work without internet."
        case .ai:
            return "An optional small AI model that runs on this Mac and turns a description such as “elegant gold handwriting” into signature designs in step 12. Without it, the Signature builder still works with its built-in designs."
        case .social:
            return "Choose where you share your results. Step 13 writes the caption from your image's data, prepares the images and opens each channel's page. Nothing is ever posted automatically: you check and press Post yourself."
        case .about:
            return "Version, licence, and the people and projects Nebulist is based on, with links to their original sources."
        case .glossary:
            return "Plain explanations of the technical terms used in Nebulist. The ⓘ pop-ups next to every setting also show the short meaning of the terms they mention."
        }
    }
}

/// Remembers which Settings page is shown, so other parts of the app can open a specific one.
@MainActor final class SettingsNavigation: ObservableObject {
    static let shared = SettingsNavigation()
    @Published var category: SettingsCategory {
        didSet { UserDefaults.standard.set(category.rawValue, forKey: "settingsCategory") }
    }
    private init() {
        category = SettingsCategory(rawValue: UserDefaults.standard.string(forKey: "settingsCategory") ?? "") ?? .tools
    }
}

/// Opens the app's Settings window (⌘,), optionally on a given page.
@MainActor func openSettings(_ category: SettingsCategory? = nil) {
    if let category { SettingsNavigation.shared.category = category }
    NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
    NSApp.activate(ignoringOtherApps: true)
}

struct SettingsView: View {
    @EnvironmentObject var pipe: Pipeline
    @EnvironmentObject var proc: Processor
    @EnvironmentObject var comp: StarComposerModel
    @ObservedObject private var nav = SettingsNavigation.shared

    var body: some View {
        HStack(spacing: 0) {
            List(selection: Binding(get: { Optional(nav.category) },
                                    set: { if let c = $0 { nav.category = c } })) {
                ForEach(SettingsCategory.allCases) { c in
                    Label(c.title, systemImage: c.icon).tag(c)
                }
            }
            .listStyle(.sidebar)
            .frame(width: 190)

            Divider()

            VStack(alignment: .leading, spacing: 0) {
                header
                Divider()
                page
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .frame(width: 860, height: 680)
        .task { await comp.refreshGaiaSummary() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(nav.category.title, systemImage: nav.category.icon)
                .font(.title2.weight(.semibold))
            Text(nav.category.intro)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    @ViewBuilder private var page: some View {
        switch nav.category {
        case .tools:
            Form { toolsSection }.formStyle(.grouped)
        case .storage:
            Form { storageSection }.formStyle(.grouped)
        case .catalogue:
            Form { catalogueSection }.formStyle(.grouped)
        case .ai:
            Form { LocalAISettingsSection() }.formStyle(.grouped)
        case .social:
            Form { SocialSettingsSection() }.formStyle(.grouped)
        case .glossary:
            GlossaryView()
        case .about:
            AboutView()
        }
    }

    @ViewBuilder private var toolsSection: some View {
        Section {
            ToolPathRow(label: "GraXpert", detail: "Background extraction (step 3)",
                        path: $pipe.settings.tools.graxpert,
                        defaultPath: ToolPaths().graxpert)
        } footer: {
            footnote("Removes light pollution and other gradients. Free, from graxpert.com.")
        }
        Section {
            ToolPathRow(label: "rc-astro", detail: "BlurXTerminator, NoiseXTerminator, StarXTerminator",
                        path: $pipe.settings.tools.rcAstro,
                        defaultPath: ToolPaths().rcAstro)
        } footer: {
            footnote("Deconvolution (step 4, sharper and rounder stars), noise reduction (step 5 and Processing) and star removal (step 7). Paid tools with their own licence, from rc-astro.com.")
        }
        Section {
            ToolPathRow(label: "SyQon Starless", detail: "Star removal (step 7, alternative)",
                        path: $pipe.settings.tools.syqon,
                        defaultPath: ToolPaths().syqon)
        } footer: {
            footnote("Only needed if you choose SyQon Starless as the star removal method.")
        }
        Section {
            Text("Paste or edit a path, or use Choose… to pick the program (choosing an .app finds the program inside it). Default puts back the usual install location.")
                .font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var storageSection: some View {
        Section {
            HStack {
                Image(systemName: "folder")
                Text(pipe.settings.workFolder.isEmpty
                     ? "Next to the output (a “DracoSHO work” folder)"
                     : pipe.settings.workFolder)
                    .font(.callout)
                    .textSelection(.enabled)
                Spacer()
                InfoButton(text: HelpTexts.lookup("Work folder") ?? "")
            }
            HStack {
                Button("Choose folder…") { chooseWorkFolder() }
                Button("Use default") { pipe.settings.workFolder = "" }
                    .disabled(pipe.settings.workFolder.isEmpty)
                Button("Show in Finder") {
                    if let w = pipe.workDir {
                        try? FileManager.default.createDirectory(at: w, withIntermediateDirectories: true)
                        NSWorkspace.shared.activateFileViewerSelecting([w])
                    }
                }
                .disabled(pipe.workDir == nil)
                Spacer()
            }
        } header: {
            Text("Where work files are kept")
        } footer: {
            footnote("About 140–290 MB per step, a few GB per image. With a chosen folder (for example on an external drive), each image gets its own subfolder named after the input file. A change applies to the next run; files from earlier runs stay where they are.")
        }
        Section {
            HStack {
                Button("Clear cache…") { WorkCache.clear(pipe: pipe, proc: proc, comp: comp) }
                InfoButton(text: HelpTexts.lookup("Clear cache") ?? "")
                Spacer()
            }
        } header: {
            Text("Free disk space")
        } footer: {
            footnote("Shows how much space will be freed and asks before deleting anything. Your stacks and finished images are never deleted.")
        }
    }

    @ViewBuilder private var catalogueSection: some View {
        Section {
            if GaiaLocal.folders.isEmpty {
                Text("No offline database added. Plate solving and star colours use the online Gaia service (needs internet).")
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(zip(GaiaLocal.folders, comp.gaiaSummary)), id: \.0) { folder, line in
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: line.contains("no Gaia") ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(line.contains("no Gaia") ? .orange : .green)
                    Text(line).font(.callout).textSelection(.enabled)
                    Spacer()
                    Button("Remove") { comp.removeGaiaFolder(folder) }
                }
            }
            HStack {
                Button("Choose folder…") { chooseGaiaFolder() }
                InfoButton(text: HelpTexts.lookup("Gaia catalog folder") ?? "")
                Spacer()
            }
        } header: {
            Text("Offline Gaia catalogue (PixInsight .xpsd files)")
        } footer: {
            footnote("Choose the folder with PixInsight's Gaia DR3 or DR3/SP database files. They are used before the online service, so plate solving and colour calibration also work offline and faster. With DR3/SP, the stars' measured spectra are used for the most accurate colours.")
        }
    }

    private func footnote(_ s: String) -> some View {
        Text(s)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chooseWorkFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use folder"
        panel.message = "Choose where Nebulist keeps its work files"
        if panel.runModal() == .OK, let url = panel.url {
            pipe.settings.workFolder = url.path
        }
    }

    private func chooseGaiaFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Use folder"
        panel.message = "Choose the folder with the Gaia .xpsd database files"
        if panel.runModal() == .OK, let url = panel.url {
            Task { await comp.addGaiaFolder(url) }
        }
    }
}

struct ToolPathRow: View {
    let label: String
    let detail: String
    @Binding var path: String
    let defaultPath: String

    private var found: Bool { FileManager.default.isExecutableFile(atPath: path) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label).font(.headline)
                Text(detail).font(.caption).foregroundStyle(.secondary)
                if let t = HelpTexts.lookup(label) { InfoButton(text: t) }
                Spacer()
                Image(systemName: found ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(found ? .green : .orange)
                Text(found ? "Found" : "Not found").font(.caption).foregroundStyle(found ? .green : .orange)
            }
            HStack {
                TextField("", text: $path, prompt: Text("Path to \(label)"))
                    .labelsHidden()
                    .multilineTextAlignment(.leading)
                    .font(.system(.callout, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Choose…") { choose() }
                Button("Default") { path = defaultPath }
                    .disabled(path == defaultPath)
            }
        }
        .padding(.vertical, 2)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        panel.message = "Choose \(label)"
        if !path.isEmpty { panel.directoryURL = URL(fileURLWithPath: path).deletingLastPathComponent() }
        if panel.runModal() == .OK, let url = panel.url {
            if url.pathExtension == "app", let exe = Bundle(url: url)?.executableURL {
                path = exe.path
            } else {
                path = url.path
            }
        }
    }
}
