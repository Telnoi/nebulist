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
    case general, control, tools, storage, catalogue, ai, social, glossary, changes, about
    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return LS("General")
        case .control: return LS("Smart telescope control")
        case .tools: return LS("External tools")
        case .storage: return LS("Work files")
        case .catalogue: return LS("Star catalogue")
        case .ai: return LS("Signature AI")
        case .social: return LS("Social media")
        case .glossary: return LS("Glossary")
        case .changes: return LS("Version changelist")
        case .about: return LS("About & credits")
        }
    }

    var icon: String {
        switch self {
        case .general: return "globe"
        case .control: return "dot.scope"
        case .tools: return "wrench.and.screwdriver"
        case .storage: return "externaldrive"
        case .catalogue: return "star.circle"
        case .ai: return "signature"
        case .social: return "square.and.arrow.up"
        case .glossary: return "book"
        case .changes: return "clock.arrow.circlepath"
        case .about: return "info.circle"
        }
    }

    /// What the page is for, in plain words, shown at its top.
    var intro: String {
        switch self {
        case .general:
            return LS("The language of Nebulist, update checks and a few small touches in the window. The language changes at once, in every window; your settings and results stay as they are. The log stays in English.")
        case .control:
            return LS("Control a smart telescope and plan the night from Nebulist. Off by default; when on, a Control category appears above Workflow. Direct control of a Vespera is unofficial (Vaonis does not support it), so it may stop working after a Vespera update; the night planner, forecast and horizon work for any telescope.")
        case .tools:
            return LS("Some workflow steps use separate programs made by others: GraXpert, RC-Astro's tools, SyQon Studio and StarNet2. Each step lets you choose which one to use for background extraction, deconvolution, noise reduction and star removal. Nebulist starts them in the background, so it needs to know where they are installed. A green check means the program was found.")
        case .storage:
            return LS("Every workflow step saves its result as a work file. That is what lets you go back a step, compare before and after, and continue later without waiting again. They take a few GB per image; delete them when you are done.")
        case .catalogue:
            return LS("Nebulist plate solves images from a local star catalogue, including images without coordinates. Gaia supplies star colours and spectra for colour calibration.")
        case .ai:
            return LS("An optional small AI model that runs on this Mac and turns a description such as “elegant gold handwriting” into signature designs in step 13. Without it, the Signature builder still works with its built-in designs.")
        case .social:
            return LS("Choose where you share your results. Step 14 (Social Media) writes the caption from your image's data, prepares the images and opens each channel's page. Nothing is ever posted automatically: you check and press Post yourself.")
        case .changes:
            return LS("What is new in each version of Nebulist, newest first. You are using version {0}.", Credits.shortVersion)
        case .about:
            return LS("Version, licence, and the people and projects Nebulist is based on, with links to their original sources.")
        case .glossary:
            return LS("Plain explanations of the technical terms used in Nebulist. The ⓘ pop-ups next to every setting also show the short meaning of the terms they mention.")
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
    if #available(macOS 14, *) {
        // macOS 14 and later ignore the old menu action; SwiftUI's own action (in SettingsOpener) opens the
        // window, or brings it to the front when it is already open
        NotificationCenter.default.post(name: .nebulistOpenSettings, object: nil)
    } else {
        NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
    }
    NSApp.activate(ignoringOtherApps: true)
}

extension Notification.Name {
    static let nebulistOpenSettings = Notification.Name("nebulistOpenSettings")
}

/// Sits invisibly in the main window and opens Settings when asked (macOS 14 and later).
struct SettingsOpener: View {
    var body: some View {
        if #available(macOS 14, *) { SettingsOpener14() } else { EmptyView() }
    }
}

@available(macOS 14, *)
private struct SettingsOpener14: View {
    @Environment(\.openSettings) private var open

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onReceive(NotificationCenter.default.publisher(for: .nebulistOpenSettings)) { _ in
                open()
                NSApp.activate(ignoringOtherApps: true)
            }
    }
}

struct SettingsView: View {
    @AppStorage("dropQuickResults") private var dropQuickResults = false
    @AppStorage(BlindCatalogue.folderKey) private var blindCatalogue = ""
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
        case .general:
            Form { LanguagePicker(); UpdateSettingsSection(); TouchesSettingsSection() }.formStyle(.grouped)
        case .control:
            Form { SmartControlSettingsSection() }.formStyle(.grouped)
        case .tools:
            Form { toolsSection }.formStyle(.grouped)
        case .storage:
            Form { storageSection }.formStyle(.grouped)
        case .catalogue:
            Form { blindCatalogueSection; catalogueSection }
                .formStyle(.grouped)
                .onAppear { if blindCatalogue.isEmpty { detectBlindCatalogue() } }
        case .ai:
            Form { LocalAISettingsSection() }.formStyle(.grouped)
        case .social:
            Form { SocialSettingsSection() }.formStyle(.grouped)
        case .glossary:
            GlossaryView()
        case .changes:
            ChangelogView()
        case .about:
            AboutView()
        }
    }

    @ViewBuilder private var toolsSection: some View {
        Section {
            ToolPathRow(label: "GraXpert", detail: LS("Background (3), deconvolution (4), noise (5)"),
                        path: $pipe.settings.tools.graxpert,
                        defaultPath: ToolPaths().graxpert)
        } footer: {
            footnote(LS("Free, from graxpert.com. Install it, open it once so macOS allows it, and let it download its AI models (background extraction, denoising, deconvolution). Nebulist uses its command line. Two background methods need no sample points: the AI model, and the Siril-style sample-free model, which needs GraXpert 4.0 “Charon” or newer."))
        }
        Section {
            ToolPathRow(label: "rc-astro", detail: LS("BlurXTerminator (4), NoiseXTerminator (5), StarXTerminator (7)"),
                        path: $pipe.settings.tools.rcAstro,
                        defaultPath: ToolPaths().rcAstro)
        } footer: {
            footnote(LS("Paid tools from rc-astro.com with their own licence. Install RC-Astro's command-line tools and activate your licence; Nebulist then reads each tool's settings from rc-astro and shows them in its step."))
        }
        Section {
            ToolPathRow(label: "SyQon Studio", detail: LS("DeepGradient (3), Parallax (4), Prism (5), Axiom (7)"),
                        path: $pipe.settings.tools.syqonStudio,
                        defaultPath: ToolPaths().syqonStudio)
        } footer: {
            footnote(LS("Free app from syqon.eu that contains the command line (syqon-cli) for all SyQon models. Install it in Applications, open it once and sign in with your SyQon account: the command line uses that sign-in. Axiom Mini, Parallax Nano and DeepGradient are free; Axiom V4, Parallax and the Deep Prism models need a licence in your SyQon account."))
        }
        Section {
            ToolPathRow(label: "StarNet2", detail: LS("Star removal (7)"),
                        path: $pipe.settings.tools.starnet,
                        defaultPath: ToolPaths().starnet)
        } footer: {
            footnote(LS("Free command-line tool by Mikita Misiura, from starnetastro.com (choose the Apple Silicon or Intel package). The installer puts starnet2 in /usr/local/bin. The older StarNet++ v2 command-line tool (starnet++) works too: after unzipping it, open it once from Finder (right-click → Open) so macOS allows it."))
        }
        Section {
            ToolPathRow(label: "SyQon Starless", detail: LS("Star removal (7, older app)"),
                        path: $pipe.settings.tools.syqon,
                        defaultPath: ToolPaths().syqon)
        } footer: {
            footnote(LS("Only needed for the older stand-alone SyQon Starless app. SyQon Studio's Axiom replaces it."))
        }
        Section {
            Text(LS("Paste or edit a path, or use Choose… to pick the program (choosing an .app finds the program inside it). Default puts back the usual install location. Each step shows whether its program is found, with a link back here."))
                .font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var storageSection: some View {
        LibraryHomeSettingsSection()
        Section {
            HStack {
                Image(systemName: "folder")
                Text(pipe.settings.workFolder.isEmpty
                     ? LS("Next to the output (a “DracoSHO work” folder)")
                     : pipe.settings.workFolder)
                    .font(.callout)
                    .textSelection(.enabled)
                Spacer()
                InfoButton(text: HelpTexts.lookup("Work folder") ?? "")
            }
            HStack {
                Button(LS("Choose folder…")) { chooseWorkFolder() }
                Button(LS("Use default")) { pipe.settings.workFolder = "" }
                    .disabled(pipe.settings.workFolder.isEmpty)
                Button(LS("Show in Finder")) {
                    if let w = pipe.workDir {
                        try? FileManager.default.createDirectory(at: w, withIntermediateDirectories: true)
                        NSWorkspace.shared.activateFileViewerSelecting([w])
                    }
                }
                .disabled(pipe.workDir == nil)
                Spacer()
            }
        } header: {
            Text(LS("Where work files are kept"))
        } footer: {
            footnote(LS("About 140–290 MB per step, a few GB per image. With a chosen folder (for example on an external drive), each image gets its own subfolder named after the input file. A change applies to the next run; files from earlier runs stay where they are."))
        }
        Section {
            IToggle("Leave out quick results when quitting", isOn: $dropQuickResults,
                    info: LS("When Nebulist quits, the open project's results that are quick to make again exactly (Load stacks, Crop, Generate S, H, O, Stretch) are removed from its Work folder; they are made again when the project is opened. Saves a few hundred MB per project."))
            HStack {
                Button(LS("Clear cache…")) { WorkCache.clear(pipe: pipe, proc: proc, comp: comp) }
                InfoButton(text: HelpTexts.lookup("Clear cache") ?? "")
                Spacer()
            }
        } header: {
            Text(LS("Free disk space"))
        } footer: {
            footnote(LS("Shows how much space will be freed and asks before deleting anything. Your stacks and finished images are never deleted."))
        }
    }

    private var blindCatalogueSection: some View {
        let tiles = BlindCatalogue.tiles(in: blindCatalogue)
        let complete = tiles.count == 1476
        let name = tiles.first?.lastPathComponent.split(separator: "_").first.map(String.init)?.uppercased() ?? ""
        return Section {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: complete ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(complete ? .green : .orange)
                    .accessibilityLabel(complete ? LS("Found") : LS("Incomplete or missing"))
                VStack(alignment: .leading, spacing: 3) {
                    Text(tiles.isEmpty ? LS("No local plate-solving catalogue found")
                         : LS("{0}: {1} of 1476 sky tiles", name, tiles.count))
                    if !blindCatalogue.isEmpty {
                        Text((blindCatalogue as NSString).abbreviatingWithTildeInPath)
                            .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                Spacer()
            }
            HStack {
                Button(LS("Choose folder…")) { chooseBlindCatalogue() }
                Button(LS("Detect automatically")) { detectBlindCatalogue() }
                Spacer()
                Link(LS("Star catalogue downloads"),
                     destination: URL(string: "https://sourceforge.net/projects/astap-program/files/star_databases/")!)
            }
        } header: {
            Text(LS("Offline blind plate solving"))
        } footer: {
            footnote(LS("Choose a folder containing a D-series or V50 .1476 star catalogue. Nebulist reads the catalogue directly and solves without an internet connection."))
        }
    }

    private func detectBlindCatalogue() {
        if BlindCatalogue.tiles(in: blindCatalogue).count != 1476, let detected = BlindCatalogue.detect() {
            blindCatalogue = detected
        }
    }

    private func chooseBlindCatalogue() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = LS("Use folder")
        panel.message = LS("Choose the folder with the .1476 star catalogue")
        if panel.runModal() == .OK, let url = panel.url { blindCatalogue = url.path }
    }

    @ViewBuilder private var catalogueSection: some View {
        Section {
            if GaiaLocal.folders.isEmpty {
                Text(LS("No offline Gaia database added. Colour calibration uses the online Gaia service."))
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(zip(GaiaLocal.folders, comp.gaiaSummary)), id: \.0) { folder, line in
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: line.contains("no Gaia") ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(line.contains("no Gaia") ? .orange : .green)
                    Text(line).font(.callout).textSelection(.enabled)
                    Spacer()
                    Button(LS("Remove")) { comp.removeGaiaFolder(folder) }
                }
            }
            HStack {
                Button(LS("Choose folder…")) { chooseGaiaFolder() }
                InfoButton(text: HelpTexts.lookup("Gaia catalog folder") ?? "")
                Spacer()
            }
        } header: {
            Text(LS("Offline Gaia catalogue (PixInsight .xpsd files)"))
        } footer: {
            footnote(LS("Choose the folder with PixInsight's Gaia DR3 or DR3/SP database files for offline colour calibration. DR3/SP includes the stars' measured spectra."))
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
        panel.message = LS("Choose where Nebulist keeps its work files")
        if panel.runModal() == .OK, let url = panel.url {
            pipe.settings.workFolder = url.path
        }
    }

    private func chooseGaiaFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Use folder"
        panel.message = LS("Choose the folder with the Gaia .xpsd database files")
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
                Text(found ? LS("Found") : LS("Not found")).font(.caption).foregroundStyle(found ? .green : .orange)
            }
            HStack {
                TextField("", text: $path, prompt: Text(LS("Path to {0}", label)))
                    .labelsHidden()
                    .multilineTextAlignment(.leading)
                    .font(.system(.callout, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(LS("Choose…")) { choose() }
                Button(LS("Default")) { path = defaultPath }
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
        panel.message = LS("Choose {0}", label)
        if !path.isEmpty { panel.directoryURL = URL(fileURLWithPath: path).deletingLastPathComponent() }
        if panel.runModal() == .OK, let url = panel.url {
            if url.pathExtension == "app",
               case let cli = url.appendingPathComponent("Contents/MacOS/syqon-cli"),
               FileManager.default.isExecutableFile(atPath: cli.path) {
                path = cli.path   // SyQon Studio: its command line, not the app window
            } else if url.pathExtension == "app", let exe = Bundle(url: url)?.executableURL {
                path = exe.path
            } else {
                path = url.path
            }
        }
    }
}

/// Small touches in the window, each of which can be turned off.
struct TouchesSettingsSection: View {
    @AppStorage("showSkyPosition") private var showSkyPosition = true
    @AppStorage("shootingStar") private var shootingStar = true

    var body: some View {
        Section {
            Toggle(LS("Sky position under the pointer"), isOn: $showSkyPosition)
            Toggle(LS("Shooting star when a process finishes"), isOn: $shootingStar)
        } header: {
            Text(LS("In the window"))
        } footer: {
            Text(LS("Sky position: once the image is plate-solved, the preview's corner shows the right ascension and declination under the pointer, and the deep-sky object there (from the OpenNGC catalogue). Shooting star: when a process finishes or a tool is applied, a faint shooting star crosses the constellation in the title bar."))
        }
    }
}


/// Destinations for user-managed files kept independently of the workflow cache.
enum LibraryHomes {
    static let schedulesKey = "captureSchedulesHome"
    static let referencesKey = "referenceImagesHome"
    static let lutsKey = "colorLUTsHome"

    static func customFolder(_ key: String) -> URL? {
        guard let path = UserDefaults.standard.string(forKey: key), !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    static var schedules: URL {
        customFolder(schedulesKey) ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Nebulist/Schedules", isDirectory: true)
    }
}

private struct LibraryHomeSettingsSection: View {
    @AppStorage(LibraryHomes.schedulesKey) private var schedules = ""
    @AppStorage(LibraryHomes.referencesKey) private var references = ""
    @AppStorage(LibraryHomes.lutsKey) private var lutFolder = ""

    var body: some View {
        Section {
            folderRow(LS("Schedules"), path: $schedules, fallback: LibraryHomes.schedules.path)
            folderRow(LS("References"), path: $references, fallback: LS("Default reference folders by target"))
        } header: {
            Text(LS("Schedule and reference folders"))
        } footer: {
            Text(LS("Changes apply to new saves. Existing files stay in their current folders."))
        }
        Section {
            folderRow(LS("LUT library"), path: $lutFolder, fallback: LS("No folder selected"))
        } header: {
            Text(LS("LUT files"))
        } footer: {
            Text(LS("Color LUT lists 3D .cube presets from this folder and its subfolders."))
        }
    }

    private func folderRow(_ name: String, path: Binding<String>, fallback: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(name, systemImage: "folder").font(.callout.weight(.medium))
            Text(path.wrappedValue.isEmpty ? fallback : path.wrappedValue)
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            HStack {
                Button(LS("Choose folder…")) {
                    let panel = NSOpenPanel()
                    panel.title = name
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.canCreateDirectories = true
                    panel.allowsMultipleSelection = false
                    if !path.wrappedValue.isEmpty {
                        panel.directoryURL = URL(fileURLWithPath: path.wrappedValue, isDirectory: true)
                    }
                    if panel.runModal() == .OK, let url = panel.url { path.wrappedValue = url.path }
                }
                Button(LS("Use default")) { path.wrappedValue = "" }.disabled(path.wrappedValue.isEmpty)
            }
        }
    }
}
