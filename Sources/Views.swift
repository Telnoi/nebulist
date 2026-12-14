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

struct ContentView: View {
    @EnvironmentObject var pipe: Pipeline
    @EnvironmentObject var proc: Processor
    @EnvironmentObject var comp: StarComposerModel
    /// Height of the window's shortcut footer: the split view's columns run underneath it.
    @Environment(\.footerInset) private var footerInset

    var body: some View {
        workflow
            .alert(rerunTitle, isPresented: Binding(get: { pipe.rerunRequest != nil },
                                                    set: { if !$0 { pipe.rerunRequest = nil } })) {
                Button((pipe.rerunRequest?.later.isEmpty ?? true) ? LS("Process again") : LS("Process again and delete later results"),
                       role: (pipe.rerunRequest?.later.isEmpty ?? true) ? nil : .destructive) {
                    let action = pipe.rerunRequest?.action
                    pipe.rerunRequest = nil
                    action?()
                }
                Button(LS("Cancel"), role: .cancel) { pipe.rerunRequest = nil }
            } message: {
                Text(rerunMessage)
            }
            .onAppear {
                // Processing, Star composer and Signature builder keep their own results
                pipe.laterResults = { [weak proc, weak comp] in
                    var s: Set<Stage> = []
                    if let proc, !proc.steps.isEmpty { s.insert(.processing) }
                    if let comp, comp.saved { s.insert(.starComposer) }
                    if SignatureModel.shared.saved { s.insert(.signature) }
                    if SocialModel.shared.posted { s.insert(.social) }
                    return s
                }
                pipe.clearLaterResults = { [weak proc, weak comp] stage in
                    if stage < .processing { proc?.reset() }
                    if stage < .starComposer { comp?.reset() }
                    if stage < .signature { SignatureModel.shared.reset() }
                    if stage < .social { SocialModel.shared.reset() }
                }
            }
    }

    private var rerunTitle: String {
        guard let r = pipe.rerunRequest else { return "" }
        if r.steps.isEmpty { return LS("Later steps have results") }
        if r.steps.count == 1 { return LS("“{0}” has already been processed", r.steps[0]) }
        return LS("{0} steps have already been processed: ", r.steps.count) + r.steps.joined(separator: ", ")
    }

    private var rerunMessage: String {
        guard let r = pipe.rerunRequest else { return "" }
        var t = r.steps.isEmpty ? "" : LS("Its result will be replaced. ")
        if !r.later.isEmpty {
            t += "This also deletes the results of the later workflow step\(r.later.count == 1 ? "" : "s"): "
                + r.later.joined(separator: ", ")
                + ". They are made from this step's result, so they must be processed again; their files in the work folder go to the Trash. Images you saved yourself are kept."
        }
        return t + LS("\n\nPress Process again to continue, or Cancel to keep everything.")
    }

    @ViewBuilder private var detailContent: some View {
        if pipe.selectedStage == .processing {
            ProcessingView()
        } else if pipe.selectedStage == .starComposer {
            StarComposerView()
        } else if pipe.selectedStage == .signature {
            SignatureView()
        } else if pipe.selectedStage == .social {
            SocialView()
        } else {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    centre
                    Divider()
                    LogView().frame(height: 120)
                }
                Divider()
                Inspector().frame(width: 320)
            }
        }
    }

    private var workflow: some View {
        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: StageRow.minSidebarWidth, ideal: max(280, StageRow.minSidebarWidth))
        } detail: {
            detailContent
                // the detail column runs under the window's shortcut footer too (like the sidebar): keep
                // the settings panels' last buttons and the log above it
                .padding(.bottom, footerInset)
        }
        .navigationTitle("")
        .toolbar {
            // the app's name, then the language switch and the bug tracker (the window's own title is hidden)
            ToolbarItem(placement: .navigation) {
                HStack(spacing: 10) {
                    Text("Nebulist").font(.system(size: 15, weight: .bold)).fixedSize()
                    LanguageMenu()
                    BugTrackerButton()
                }
            }
            ToolbarItem(placement: .primaryAction) { HeaderMark(step: pipe.selectedStage.rawValue) }
        }
    }

    /// The middle of the window follows the step and, in Background extraction, the method: the built-in
    /// method places samples there; the other methods compare before, after and the removed background.
    @ViewBuilder private var centre: some View {
        PreviewPane()
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in StackDrop.handle(providers, pipe: pipe) }
    }


    static func backgroundBanner(_ pipe: Pipeline) -> String {
        guard pipe.settings.backgroundEnabled else { return LS("Background extraction is off: ") + (pipe.colourWorkflow ? "the colour image goes on unchanged." : LS("the lines go on unchanged.")) }
        switch pipe.settings.backgroundMethod {
        case .graxpert: return LS("GraXpert (AI) finds the background by itself, no samples needed. Run the step, then compare Before, After and the removed Background.")
        case .graxpertSampleFree: return LS("GraXpert (sample-free) models the background without samples. Run the step, then compare Before, After and the removed Background.")
        case .deepGradient: return LS("SyQon DeepGradient removes the gradient by itself, no samples needed. Run the step, then compare Before, After and the removed Background.")
        case .reference: return LS("The reference survey method compares each line with a sky survey of the same field (fetched after plate solving): what the image has at large scales and the survey does not is the gradient. Run the step, then compare Before, After and the removed Background.")
        case .native: return ""
        }
    }
    // (used by the preview's note strip)
}

// MARK: - Sidebar

struct Sidebar: View {
    @Environment(\.footerInset) private var footerInset
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var scope = ScopeSettings.shared
    @EnvironmentObject var pipe: Pipeline
    @EnvironmentObject var proc: Processor
    @EnvironmentObject var comp: StarComposerModel
    @ObservedObject private var sigModel = SignatureModel.shared
    @ObservedObject private var social = SocialModel.shared
    @EnvironmentObject var auto: AutomationModel

    /// Processing and Star composer keep their own state.
    private var laterDone: Set<Stage> {
        var s: Set<Stage> = []
        if !proc.steps.isEmpty { s.insert(.processing) }
        if comp.saved { s.insert(.starComposer) }
        if sigModel.saved { s.insert(.signature) }
        if social.posted { s.insert(.social) }
        return s
    }

    private func canRunFrom(_ stage: Stage) -> Bool {
        if stage >= .processing { return pipe.output(.combine, "SHO") != nil || pipe.finalFile != nil }
        return pipe.prerequisitesDone(for: stage)
    }

    private func rowState(_ stage: Stage) -> StageState {
        switch stage {
        case .processing: return proc.steps.isEmpty ? .pending : .done
        case .starComposer: return comp.saved ? .done : .pending
        case .signature: return sigModel.saved ? .done : .pending
        case .social: return social.posted ? .done : .pending
        default: return pipe.states[stage] ?? .pending
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
            List(selection: Binding(get: { pipe.selectedStage }, set: { pipe.selectedStage = $0 ?? .input })) {
                if scope.enabled {
                    Section(LS("Control")) {
                        Button {
                            openWindow(id: "control")
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "scope")
                                    .foregroundStyle(.primary)
                                    .frame(width: 20)
                                    .accessibilityHidden(true)
                                Text(LS("Smart telescope"))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                                Spacer(minLength: 4)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                AutomationSection()
                Section {
                    SourcesList()
                    FolderRow(url: pipe.outputFolder, fallback: pipe.inputFolder) { pipe.outputFolder = $0 }
                } header: {
                    HStack(spacing: 4) {
                        Text(LS("Stacks"))
                        InfoButton(text: SourcesList.explanation)
                    }
                }
                Section(LS("Workflow")) {
                    ForEach(Stage.allCases) { stage in
                        StageRow(stage: stage, state: rowState(stage), tool: pipe.stageTool(stage),
                                 notApplicable: pipe.notApplicable(stage))
                            .tag(stage)
                            .id(stage)
                    }
                }
            }
            .listStyle(.sidebar)
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in StackDrop.handle(providers, pipe: pipe) }
            // Keep the selected step, and the one after it, in view (Next step, automatic runs): scrolls only
            // as far as needed, and not at all when they are already visible.
            .onChange(of: pipe.selectedStage) { stage in
                let next = pipe.nextStage(after: stage)
                withAnimation(.easeInOut(duration: 0.25)) {
                    proxy.scrollTo(next ?? stage)
                    if next != nil { proxy.scrollTo(stage) }
                }
            }
            }

            Divider()
            VStack(spacing: 8) {
                if pipe.running {
                    Button(role: .cancel) { pipe.cancel() } label: {
                        Label(LS("Cancel"), systemImage: "stop.fill").frame(maxWidth: .infinity)
                    }
                } else {
                    Button {
                        pipe.confirmRerun(from: .input, through: auto.lastStage, alsoDone: laterDone) {
                            Task { await auto.run(pipe: pipe, proc: proc, comp: comp) }
                        }
                    } label: {
                        Label(LS("Run steps 1–{0}", auto.lastStage.rawValue + 1), systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    .keyboardShortcut("r")
                    .buttonStyle(.borderedProminent)
                    .disabled(!pipe.canRun || auto.running)
                    .help(LS("Runs every step up to the one chosen under Automatic processing, with the loaded recipe"))
                    Button {
                        let stage = pipe.selectedStage
                        pipe.confirmRerun(from: stage, through: auto.lastStage, alsoDone: laterDone) {
                            Task { await auto.run(from: stage, pipe: pipe, proc: proc, comp: comp) }
                        }
                    } label: {
                        Label(LS("Run from “{0}”", pipe.selectedStage.title), systemImage: "forward.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!pipe.canRun || auto.running || !canRunFrom(pipe.selectedStage))
                }
                if pipe.finalFile != nil {
                    Button { pipe.revealFinal() } label: {
                        Label(LS("Show final FIT in Finder"), systemImage: "folder").frame(maxWidth: .infinity)
                    }
                }
            }
            .padding(10)
            // the sidebar runs under the window's shortcut footer: keep its buttons above it
            .padding(.bottom, footerInset)
        }
        // the top bar runs across the sidebar too, in one colour
        .background(UnifiedTitlebar().frame(width: 0, height: 0))
        .background(alignment: .top) { TitlebarBackdrop() }
    }
}

/// Keeps the sidebar below the title bar, so the toolbar is one even bar across the whole window, in a
/// window and in full screen (where the toolbar moves into its own window when the menu bar shows).
/// SwiftUI's split view lets the sidebar run up under the title bar with its own tint; this turns that off.
struct UnifiedTitlebar: NSViewRepresentable {
    final class Probe: NSView {
        static weak var workflowWindow: NSWindow?
        private var observers: [NSObjectProtocol] = []
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            Self.workflowWindow = window
            apply()
            let names: [Notification.Name] = [NSWindow.willEnterFullScreenNotification, NSWindow.didEnterFullScreenNotification,
                                              NSWindow.didExitFullScreenNotification, NSWindow.didResizeNotification,
                                              NSWindow.didBecomeKeyNotification]
            for n in names {
                observers.append(NotificationCenter.default.addObserver(forName: n, object: window, queue: .main) { [weak self] _ in
                    self?.apply()
                })
            }
            // in full screen the toolbar has a window of its own, which moves and resizes as the menu bar shows
            for n in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didUpdateNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: n, object: nil, queue: .main) { note in
                    guard let w = note.object as? NSWindow,
                          String(describing: type(of: w)).contains("ToolbarFullScreen") else { return }
                    Self.evenFullScreenToolbar(log: false)
                })
            }
        }
        deinit { observers.forEach(NotificationCenter.default.removeObserver) }

        func apply() {
            guard let window else { return }
            if !loggedWindow {
                loggedWindow = true
                let splits = Self.splitControllers(window.contentViewController)
                print("[titlebar] split controllers: \(splits.count), full height: \(splits.map { $0.splitViewItems.map(\.allowsFullHeightLayout) })")
            }
            window.titlebarSeparatorStyle = .line
            // the name is drawn in the toolbar, before the language and bug buttons; the window's own title stays
            // (empty) so the toolbar keeps its gap and the header graphic stays on the right
            window.titleVisibility = .visible
            if !window.title.isEmpty { window.title = "" }
            NSApp.changeWindowsItem(window, title: "Nebulist", filename: false)
            if window.styleMask.contains(.fullScreen) {
                Self.evenFullScreenToolbar(log: !loggedFullScreen); loggedFullScreen = true
                // the toolbar's own window may only be set up after the switch
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { Self.evenFullScreenToolbar(log: false) }
            }
            for split in Self.splitControllers(window.contentViewController) {
                if let first = split.splitViewItems.first, first.allowsFullHeightLayout {
                    first.allowsFullHeightLayout = false
                }
                for item in split.splitViewItems { item.titlebarSeparatorStyle = .line }
            }
            // SwiftUI can set it again while it lays out the window
            DispatchQueue.main.async { [weak self] in
                guard let window = self?.window else { return }
                for split in Self.splitControllers(window.contentViewController) {
                    if let first = split.splitViewItems.first, first.allowsFullHeightLayout { first.allowsFullHeightLayout = false }
                }
            }
        }

        private var loggedFullScreen = false
        private var loggedWindow = false

        /// In full screen the toolbar lives in a window of its own, which gives the sidebar's part the sidebar's
        /// tint when the menu bar slides down: give that part the title bar material too.
        static func evenFullScreenToolbar(log: Bool) {
            for w in NSApp.windows where String(describing: type(of: w)).contains("ToolbarFullScreen") {
                var found: [String] = []
                func walk(_ v: NSView) {
                    if let e = v as? NSVisualEffectView {
                        found.append("\(e.material.rawValue)/\(e.blendingMode.rawValue)@\(Int(e.frame.minX))-\(Int(e.frame.maxX))")
                        // every part the same title bar material, blended only within the toolbar's own window:
                        // blending with what lies behind it would let the sidebar's tint show through on the left
                        EvenEffect.fix(e)
                        EvenEffect.watch(e)
                    }
                    v.subviews.forEach(walk)
                }
                if let root = w.contentView?.superview ?? w.contentView { walk(root) }
                if log { print("[titlebar] full-screen toolbar window \(type(of: w)): effect views \(found)") }
            }
        }

        static func splitControllers(_ vc: NSViewController?) -> [NSSplitViewController] {
            guard let vc else { return [] }
            var out: [NSSplitViewController] = []
            if let s = vc as? NSSplitViewController { out.append(s) }
            for c in vc.children { out += splitControllers(c) }
            return out
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ v: Probe, context: Context) { v.apply() }
}

struct FileRow: View {
    let label: String
    let url: URL?
    let onPick: (URL) -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                Text(url?.lastPathComponent ?? LS("Not chosen"))
                    .lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(url == nil ? .secondary : .primary)
            }
            Spacer()
            Button(LS("Choose…")) {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [UTType(filenameExtension: "fits"), UTType(filenameExtension: "fit"),
                                             UTType(filenameExtension: "fts")].compactMap { $0 }
                panel.allowsMultipleSelection = false
                if panel.runModal() == .OK, let u = panel.url { onPick(u) }
            }
            .controlSize(.small)
        }
    }
}

/// A one-line note above the preview saying how the chosen method works.
struct MethodBanner: View {
    let text: String
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
            Text(text).font(.caption).foregroundStyle(.secondary)
                .lineLimit(2)
                .help(text)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.bar)
    }
}

/// Collects the URLs of several dropped files (each arrives on its own thread).
final class DropBox: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [URL] = []
    func add(_ u: URL) { lock.lock(); list.append(u); lock.unlock() }
    var urls: [URL] { lock.lock(); defer { lock.unlock() }; return list }
}

/// The loaded stacks: what each one is (recognised from its header, or chosen) and which lines it gives.
struct SourcesList: View {
    @EnvironmentObject var pipe: Pipeline

    static let explanation = "Drop or open your stacks (several files can be chosen together): a Draco file with SO and HO, a dual-band colour stack, a broadband RGB stack, a file with S, H and O planes, mono Hα, OIII and SII stacks, or any mix.\n\nEach stack is recognised from its header (FILTER, EXTNAME), its file name or, failing those, the image itself; the label next to its name says which. You can always correct what a stack is in its menu.\n\nStacks from different files are aligned on their stars, and the data is checked to be linear. Open… replaces the stacks, Add… adds more (for example a mono SII stack next to a Draco file)."

    var body: some View {
        ForEach(pipe.sources) { src in
            SourceRow(src: src)
        }
        if pipe.analysingSources {
            Text(LS("Recognising the stacks…")).font(.caption).foregroundStyle(.secondary)
        }
        if let m = pipe.sourceMessage {
            Text(m).font(.caption).foregroundStyle(.orange)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        if !pipe.sources.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(LS("Lines")).font(.caption).foregroundStyle(.secondary)
                Text(pipe.lines.isEmpty ? "none" : pipe.lines.map(\.name).joined(separator: " · "))
                    .font(.caption.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(LS("Result: ") + pipe.paletteName).font(.caption).foregroundStyle(.secondary)
            }
        }
        HStack {
            Button(LS("Open…")) { if let urls = choose() { pipe.assign(urls: urls) } }
                .help(LS("Opens stacks in place of the current ones (several files can be chosen together)"))
            Button("Add…") { if let urls = choose() { pipe.add(urls: urls) } }
                .help(LS("Adds stacks to the current ones, for example a mono SII stack next to a Draco file"))
                .disabled(pipe.sources.isEmpty)
        }
        .controlSize(.small)
        .disabled(pipe.running)
    }

    private func choose() -> [URL]? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = StackFile.contentTypes
        panel.allowsMultipleSelection = true
        panel.message = LS("Choose one or more stacks")
        return panel.runModal() == .OK && !panel.urls.isEmpty ? panel.urls : nil
    }
}

/// One stack: name, how it was recognised, what it is (menu) and the file. Everything wraps, so the
/// sidebar never has to be widened.
struct SourceRow: View {
    @EnvironmentObject var pipe: Pipeline
    let src: InputSource

    private var basisText: (String, Color) {
        if src.kind == .ignore { return (LS("not used"), .secondary) }
        switch src.basis {
        case "header": return (LS("from the header"), .green)
        case "file name": return (LS("from the file name"), .green)
        case "you": return (LS("set by you"), .secondary)
        case "image": return (src.guessed ? "from the image · please check" : LS("recognised from the image"), src.guessed ? .orange : .blue)
        default: return (LS("please check"), .orange)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(src.name).font(.caption.weight(.semibold))
                Text(basisText.0).font(.caption2).foregroundStyle(basisText.1)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                Button {
                    pipe.removeSource(src.id)
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .help(LS("Remove this stack"))
                .disabled(pipe.running)
            }
            Picker("", selection: Binding(get: { src.kind }, set: { pipe.setKind($0, for: src.id) })) {
                ForEach(SourceKind.choices(planes: src.effectivePlanes)) { Text($0.menuTitle).tag($0) }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(LS(src.kind.rawValue))
            .disabled(pipe.running)
            wrapped(src.label)
                .help(src.url.path)
            if let note = src.note {
                wrapped(note)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 2)
    }

    /// Text that breaks onto as many lines as the sidebar's width needs (sidebar rows would otherwise
    /// keep it on one line and cut it off).
    private func wrapped(_ t: String) -> some View {
        Text(t)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(nil)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)
    }
}

/// Read-only line showing which image of the Draco file is used for SO or HO.
struct DetectedLayerRow: View {
    let label: String
    let layer: DracoLayer?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label).font(.caption).foregroundStyle(.secondary)
                if let l = layer, l.role != nil {
                    Text(LS("detected from header")).font(.caption2).foregroundStyle(.green)
                }
            }
            if let l = layer {
                Text(l.label).font(.callout).lineLimit(1).truncationMode(.tail)
            } else {
                Text(LS("Not found")).font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

struct LayerPicker: View {
    let label: String
    @Binding var selection: Int?
    let layers: [DracoLayer]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label).font(.caption).foregroundStyle(.secondary)
                if let sel = selection, let l = layers.first(where: { $0.index == sel }), l.role != nil {
                    Text(LS("detected from header")).font(.caption2).foregroundStyle(.green)
                }
            }
            Picker("", selection: $selection) {
                ForEach(layers) { l in Text(l.label).tag(Optional(l.index)) }
            }
            .labelsHidden()
        }
    }
}

/// Dropped files (on the sidebar or the preview): all of them together (for example three mono stacks)
/// are collected, then opened at once. Next to stacks already loaded they are added (an H stack, then an
/// O stack…); a file that is already loaded is not added twice. Open… starts afresh.
enum StackDrop {
    @MainActor static func handle(_ providers: [NSItemProvider], pipe: Pipeline) -> Bool {
        let box = DropBox()
        let group = DispatchGroup()
        for p in providers {
            group.enter()
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                if let url { box.add(url) }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let urls = box.urls.sorted { $0.lastPathComponent < $1.lastPathComponent }
            Task { @MainActor in
                guard !urls.isEmpty else { return }
                let loaded = Set(pipe.sources.map { $0.url.standardizedFileURL })
                let new = urls.filter { !loaded.contains($0.standardizedFileURL) }
                if pipe.sources.isEmpty {
                    pipe.assign(urls: urls)
                } else if !new.isEmpty {
                    pipe.add(urls: new)
                }
            }
        }
        return true
    }
}

struct FolderRow: View {
    let url: URL?
    /// Where results go when no folder was chosen (the stacks' folder).
    var fallback: URL? = nil
    let onPick: (URL) -> Void

    /// The folder results actually go to.
    private var folder: URL? { url ?? fallback }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(LS("Default output folder")).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 5) {
                Image(systemName: folder?.standardizedFileURL.path == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
                      ? "house" : "folder")
                    .foregroundStyle(.secondary)
                Text(folder?.lastPathComponent ?? LS("The folder of your stacks"))
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if let f = folder {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([f])
                    } label: {
                        Image(systemName: "arrow.up.forward.square")
                    }
                    .buttonStyle(.borderless)
                    .help(LS("Show in Finder"))
                }
            }
            .help(folder.map { $0.path + (url == nil ? " (the folder your stacks are in)" : "") }
                  ?? LS("Results are saved in the folder your stacks are in, unless you choose another"))
            Button(LS("Alternative output folder…")) {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.canCreateDirectories = true
                if panel.runModal() == .OK, let u = panel.url { onPick(u) }
            }
            .controlSize(.small)
            .help(LS("Save the results in another folder instead of the folder your stacks are in"))
        }
    }
}

struct StageRow: View {
    let stage: Stage
    let state: StageState
    var tool: String? = nil
    /// Nothing to do for this data (shown greyed out; passed through when run).
    var notApplicable = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: stage.icon).frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(stage.rawValue + 1). \(stage.title)")
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                // wraps onto more lines (between words) when the sidebar is narrow, instead of being cut off
                Text(tool ?? stage.tool).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(nil)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .opacity(notApplicable ? 0.45 : 1)
            .layoutPriority(1)
            Spacer(minLength: 4)
            statusMark
                .frame(width: 18, alignment: .center)
        }
        .padding(.vertical, 2)
        .help(helpText)
    }

    @ViewBuilder private var statusMark: some View {
            switch state {
            case .pending:
                EmptyView()
            case .running:
                Image(systemName: "circle.dotted").foregroundStyle(.secondary)
                    .accessibilityLabel(LS("Processing…"))
            case .done:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .skipped:
                Image(systemName: "arrow.uturn.down.circle").foregroundStyle(.secondary)
            case .failed:
                Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
            }
    }

    /// The narrowest the sidebar may get: the longest step title ("4. Background extraction") on one
    /// line, plus the icon, the status mark and the list's margins.
    /// Measured in the interface language (German titles are longer), so computed each time.
    static var minSidebarWidth: CGFloat {
        // sidebars can use a larger font (System Settings → Sidebar icon size): measure at the largest
        let font = NSFont.systemFont(ofSize: 15)
        let widest = Stage.allCases.map { s -> CGFloat in
            ("\(s.rawValue + 1). \(s.title)" as NSString).size(withAttributes: [.font: font]).width
        }.max() ?? 180
        // icon 20 + spacing 10 + spacing 4 + status mark 18 + spacing 10 + row, selection and list insets
        // and the scroll bar ~ 60
        return ceil(widest + 20 + 10 + 4 + 18 + 10 + 60)
    }

    private var helpText: String {
        if case .failed(let m) = state { return m }
        if notApplicable { return (tool ?? stage.tool) + LS(". This step passes the image on unchanged.") }
        return tool ?? stage.tool
    }
}

// MARK: - Preview

enum BackgroundView: String, CaseIterable, Identifiable {
    case after = "After"
    case before = "Before"
    case model = "Background"
    /// The reference survey as it was used (reference method only).
    case survey = "Survey"
    var id: String { rawValue }

    /// Steps with a before/after comparison, and the step whose output is "before".
    static func previous(of stage: Stage) -> Stage? {
        switch stage {
        case .crop: return .input
        case .background: return .extract
        case .colour: return .background
        case .deconvolution: return .colour
        case .denoise: return .deconvolution
        case .starRemoval: return .stretch
        default: return nil
        }
    }

    static func options(for stage: Stage) -> [BackgroundView] {
        switch stage {
        case .background: return [.after, .before, .model]
        case .crop: return [.after, .before]
        case .colour, .deconvolution, .denoise, .starRemoval: return [.after, .before]
        default: return []
        }
    }
}


/// Height of the preview's note strip.
private struct StripHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct ShownImage: Identifiable {
    let label: String
    /// The image and its curves (drawn by the graphics chip).
    let frame: DisplayFrame
    /// Rendered at full resolution (for the zoomable view) rather than as a downsampled preview.
    var full = false
    /// A quick smaller copy standing in for the full image: the size it is shown at.
    var logical: CGSize? = nil
    var id: String { label }
    var size: CGSize { logical ?? CGSize(width: frame.width, height: frame.height) }
}

struct PreviewPane: View {
    @EnvironmentObject var pipe: Pipeline
    @ObservedObject private var jobs = Jobs.shared
    @ObservedObject private var samples = BackgroundSamples.shared
    @State private var display: DisplayStretch = .auto
    @State private var channel: ChannelView = .rgb
    @State private var zoomFit = true
    @State private var magnification: CGFloat = 1.0
    @State private var linkViews = true
    @State private var pinchScale: CGFloat = 1
    /// Where the image was drawn when the pinch began (in Fit, or already enlarged while the
    /// full-resolution image loads): the pinch scales this around the pointer.
    @State private var pinchBase: CGRect?
    /// Where the pointer is over the fitted image (0…1 of the image); zooming in from Fit grows around it.
    @State private var hoverPoint: UnitPoint?
    /// The pointer over the image (fraction of it), for the sky position readout.
    @State private var skyPointer: CGPoint?
    @AppStorage("showSkyPosition") private var showSkyPosition = true
    /// Clipped pixels marked (red: white, blue: black), and their share per image shown.
    @AppStorage("showClipping") private var showClipping = false
    /// Clipping is shown in Stretch only (where the black and white points are set).
    private var workflowProgress: Double? {
        if case .running(let progress)? = pipe.states[pipe.selectedStage] { return progress }
        return nil
    }
    private var clipOn: Bool { showClipping && pipe.selectedStage == .stretch }
    @State private var clipShares: [String: String] = [:]
    @State private var zoomAnchor: UnitPoint = .center
    /// After pinching out of Fit: the on-screen size of the image relative to its fitted size. It is turned
    /// into the zoom level once the full-resolution image is there, from that image's real size (the size
    /// expected from the crop settings can differ, e.g. after an automatic crop, and made the view jump).
    @State private var fromFitScale: CGFloat?
    /// Height of the note strip over the top of the preview (Background extraction), so the image
    /// labels go below it instead of under it.
    @State private var stripHeight: CGFloat = 0
    /// Just left Fit: the zoom view is being placed (see `panel`).
    @State private var handoff = false
    @State private var areaSize = CGSize(width: 800, height: 600)
    @State private var sharedCenter = CGPoint(x: 0.5, y: 0.5)
    @State private var liveStretch = true
    @State private var liveCombine = true
    @State private var lastFallback = false
    @State private var bgView: BackgroundView = .after
    /// Open Crop on the uncropped image so its handles are immediately available.
    private func defaultView(_ stage: Stage) -> BackgroundView {
        stage == .crop || (stage == .background && !backgroundDone) ? .before : .after
    }

    /// Background extraction has its result: the preview shows it (After), without the sample boxes,
    /// which belong on Before, where they are placed.
    private var backgroundDone: Bool {
        if case .done = pipe.states[.background] ?? .pending { return true }
        return false
    }

    /// Stretch with Live stretch off: the linear Noise reduction results are shown (the step's input), so
    /// the display method applies; the result of the last run is seen with Live stretch on and in later steps.
    private var stretchFallback: Bool {
        pipe.selectedStage == .stretch && !isLiveStretch && !pipe.inputStretched
            && itemsToShow.contains { pipe.output(.denoise, $0) != nil }
    }

    /// From Stretch on (or with a stretched input) the images are non-linear: shown as they are.
    private func isNonLinear(_ stage: Stage) -> Bool {
        if pipe.inputStretched || stage > .stretch { return true }
        return stage == .stretch && !(pipe.selectedStage == .stretch && stretchFallback)
    }

    /// The image shown is already stretched (and no live preview replaces the display): Auto = None.
    private var autoIsNone: Bool { !isLive && isNonLinear(pipe.selectedStage) }

    /// None for non-linear steps, Auto (Siril's autostretch for linear data) before them.
    private func defaultDisplay(_ stage: Stage) -> DisplayStretch { isNonLinear(stage) ? .none : .auto }
    /// Automatically placed samples per line (shown in Background extraction, built-in method).
    @ObservedObject private var sampleModel = BackgroundSamples.shared
    @State private var dragSample: Int?
    /// The last press on a sample (for removing it with a double click).
    @State private var lastSamplePress: (index: Int, time: Date)?
    @State private var fitDragging = false
    @State private var fitCaptured = false
    @State private var sideBySide = false
    @State private var shown: [ShownImage] = []
    /// Rendered previews of the selected step (after, before, background model…), kept in memory so
    /// switching between them (e.g. holding the space bar) is instant. Cleared when another step is
    /// selected or a step produces a new result.
    @State private var renderCache: [String: DisplayFrame] = [:]
    /// The clipped shares per frame and channel in view (worked out once).
    @State private var clipShareCache: [String: String] = [:]
    /// Live HyperMetric stretch: the prepared linear image (Hα, green cast), kept while only the sliders move.
    @State private var linearCache: [String: AstroImage]?
    /// Layout (images + fit/zoom) of what is on screen, to tell when a new layout is still being prepared.
    @State private var shownLayout = ""
    private var layoutKey: String { itemsToShow.joined(separator: "+") + (zoomFit ? "|fit" : "|full") }
    /// The same images are on screen (only the zoom changes): no "loading" dimming, the zoom stays smooth.
    private var sameImages: Bool { shownLayout.split(separator: "|").first == layoutKey.split(separator: "|").first }
    @State private var loading = false
    @State private var message = "Open or drop your stacks to begin."

    /// The main images of the step (stacks or lines, without star layers and single measurements).
    private var baseItems: [String] {
        pipe.items(pipe.selectedStage).filter { !$0.hasSuffix(" stars") && !$0.contains(" from ") }
    }

    // MARK: Help that follows what is on screen

    /// The name shown in the Image menu (the combined image carries its palette's name).
    private func itemTitle(_ item: String) -> String {
        pipe.selectedStage == .combine && item == "SHO" ? pipe.palette : item
    }

    private func lineWords(_ lines: [Line]) -> String {
        let parts = lines.map { (l: Line) -> String in "\(l.rawValue) (\(l.name))" }
        if parts.count <= 1 { return parts.first ?? "" }
        return parts.dropLast().joined(separator: ", ") + " and " + parts.last!
    }

    private var stageLines: [Line] {
        pipe.selectedStage == .combine ? pipe.combineLines : pipe.lines
    }

    private var imageHelp: String {
        let stage = pipe.selectedStage
        switch stage {
        case .input, .crop:
            let names = pipe.activeSources.map(\.name)
            let what = names.count == 1 ? "There is one stack: \(names[0])." : LS("The stacks: ") + names.joined(separator: ", ") + "."
            return LS("Which loaded stack is shown in the preview. ") + what
                + (stage == .crop ? " All stacks are cropped to the same area, so they stay aligned." : "")
        case .combine where pipe.colourWorkflow:
            return LS("The final colour image: a broadband stack is a colour image from the start, so there is nothing to combine. It is saved as the final FIT unchanged.")
        case .combine:
            return LS("The combined colour image ({0}) made from the starless lines. ", pipe.palette) + pipe.combineMappingText
        case _ where pipe.colourWorkflow && stage >= .extract && pipe.selectedItem != "H":
            let what: String
            switch stage {
            case .extract: what = pipe.activeSources.count == 1 ? " With one colour stack there is nothing to separate: it goes on as it is." : " The broadband stacks are merged channel by channel."
            case .stretch: what = (pipe.haRGB ? " The Hα is added to its red first; then it" : " It") + " is stretched with the HyperMetric stretch, which keeps every pixel's colour."
            case .starRemoval: what = " “RGB stars” shows the stars on their own; they are put back in the Star composer."
            default: what = " \(stage.title) works on the colour image as a whole, as the tools are made for colour."
            }
            return LS("The broadband colour image (RGB).") + what
        case .starRemoval:
            return LS("Which line is shown: {0}. Each comes as the starless image and as its stars alone (“{1} stars”); the stars are put back later in the Star composer.", lineWords(stageLines), stageLines.first?.rawValue ?? "H")
        case .extract where pipe.monoLinesOnly:
            return LS("Which line is shown: {0}. Each comes from its own mono stack and is passed on unchanged here.", lineWords(stageLines))
        case .extract:
            return LS("Which line is shown: {0}. Here the lines are taken out of the stacks; entries such as “O from HO” show one stack's contribution before the stacks are merged.", lineWords(stageLines))
        default:
            let per = stage == .stretch
                ? (pipe.settings.stretch.linkLines ? " The lines share one stretch curve (linked)." : " Each line gets its own stretch curve and settings.")
                : LS(" {0} works on each line separately; every line is a black-and-white image.", stage.title)
            return LS("Which line is shown: {0}.", lineWords(stageLines)) + per
        }
    }

    private var sideBySideHelp: String {
        if !canSideBySide {
            return pipe.selectedStage > .starRemoval
                ? LS("Not used here: this step has one combined image.")
                : LS("Shows the stacks or lines next to each other; this step has only one.")
        }
        let names = baseItems.map(itemTitle).joined(separator: ", ")
        return LS("Shows {0} next to each other instead of one at a time, so you can compare them. Link views keeps them at the same zoom and position.", names)
    }

    private var displayHelp: String {
        let stage = pipe.selectedStage
        let explicit = LS("\n\nAutostretch (linked / unlinked): always applies Siril's autostretch, the same for all colour channels or each channel on its own.")
        if isLive {
            return LS("Not used while the live preview is on: the preview shows the ") + (stage == .stretch ? "stretch" : "combination") + " itself, as the step will save it."
        }
        if isNonLinear(stage) {
            let why = pipe.inputStretched && stage < .stretch
                ? LS("Your stacks are already stretched")
                : LS("The images in this step are already stretched")
            return why + LS(", so Display is None: you see the actual pixel values, as they will be saved. Auto shows them the same way (it never stretches a stretched image again).") + explicit + " On a stretched image that is only useful to look into the darkest parts."
        }
        let fallback = stage == .stretch ? LS("Live stretch is off, so the unstretched results of Noise reduction (the input of this step) are shown. ") : ""
        return fallback + LS("The data in this step is linear (dark, straight from stacking), so Auto shows it with Siril's autostretch: black point 2.8 σ below the median, background at 0.25, linked when the channels' backgrounds agree and unlinked when they differ. The file itself is not changed.\n\nNone: the pixel values as they are (mostly black for linear data).") + explicit
    }

    private var channelHelp: String {
        let stage = pipe.selectedStage
        switch stage {
        case .input, .crop:
            let item = pipe.selectedItem
            if let src = pipe.activeSources.first(where: { $0.name == item }) {
                let l = src.kind.lines
                if src.kind.isColourDualBand && l.count == 2 {
                    return LS("Show all colours, or one channel as a grey image. In {0}: R holds {1}, G and B hold {2}.", src.name, l[0].name, l[1].name)
                }
                if src.kind == .rgb {
                    return LS("Show all colours, or one channel as a grey image. {0} is a broadband colour stack: R, G and B are red, green and blue light.", src.name)
                }
                if l.count == 1 && !src.kind.isColourStack {
                    return LS("{0} is a mono stack ({1}): R, G and B all show the same.", src.name, l[0].name)
                }
            }
            return LS("Show all colours, or one colour channel on its own as a grey image.")
        case .combine:
            return LS("Show all colours, or one channel as a grey image. ") + pipe.combineMappingText + " So each channel shows which line it came from."
        default:
            if pipe.colourWorkflow && pipe.selectedItem != "H" {
                return LS("Show all colours, or one colour channel (red, green or blue light) as a grey image, for example to check a colour gradient or noise in blue.")
            }
            return LS("Each line is a black-and-white image in this step, so R, G and B all show the same. The channels matter again from LRGB combination on.")
        }
    }

    /// Steps with several stacks or lines can show them side by side.
    private var canSideBySide: Bool { baseItems.count > 1 && pipe.selectedStage <= .starRemoval }

    private var showingBoth: Bool { sideBySide && canSideBySide }

    /// The images to display: the selected one, or all stacks / lines together.
    private var itemsToShow: [String] {
        guard showingBoth else { return [pipe.selectedItem] }
        if pipe.selectedItem.hasSuffix(" stars") { return baseItems.map { "\($0) stars" } }
        return baseItems
    }

    private var isLiveStretch: Bool {
        pipe.selectedStage == .stretch && liveStretch
            && itemsToShow.contains { pipe.output(.denoise, $0) != nil }
    }

    /// LRGB combination worked out live from the starless lines and the current settings.
    private var isLiveCombine: Bool {
        pipe.selectedStage == .combine && liveCombine && !pipe.colourWorkflow && !pipe.combineLines.isEmpty
            && pipe.combineLines.allSatisfy { pipe.output(.starRemoval, $0.rawValue) != nil }
    }

    /// The preview is worked out live (not read from a saved result).
    private var isLive: Bool { isLiveStretch || isLiveCombine }

    private var reloadKey: String {
        let stage = pipe.selectedStage
        var parts: [String] = []
        parts.append(String(stage.rawValue))
        parts.append(itemsToShow.joined(separator: "+"))
        parts.append(display.rawValue)
        parts.append(channel.rawValue)
        parts.append(bgView.rawValue)
        for item in itemsToShow {
            parts.append(pipe.output(stage, item)?.path ?? "-")
            parts.append(pipe.output(stage, item + " background")?.path ?? "-")
            parts.append(pipe.output(stage, item + " survey")?.path ?? "-")
        }
        parts.append(String(pipe.outputRevision))
        parts.append(pipe.sources.map { "\($0.url.path)#\($0.hdu)#\($0.kind.rawValue)" }.joined(separator: ","))
        if bgView != .before { for item in itemsToShow { parts.append(liveSignature(item)) } }
        parts.append(clipOn ? "clip" : "")
        if isLiveStretch {
            parts.append(String(pipe.settings.stretch.hashValue))
            parts.append("\(pipe.settings.haStrength)|\(pipe.settings.greenRemoval.rawValue)|\(pipe.haRGB)")
            for item in itemsToShow { parts.append(String(pipe.stretchParams(for: item).hashValue)) }
        }
        if isLiveCombine {
            parts.append("combine:" + String(describing: pipe.settings.lrgb))
            for l in pipe.combineLines { parts.append(pipe.output(.starRemoval, l.rawValue)?.path ?? "-") }
        }
        return parts.joined(separator: "#")
    }

    /// Background extraction: the sample strip (built-in method) or a note on how the method works.
    @ViewBuilder private var stageStrip: some View {
        if pipe.selectedStage == .background {
            if nativeLive {
                SampleStrip()
                Divider()
            } else {
                MethodBanner(text: ContentView.backgroundBanner(pipe))
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
                .padding(8)
            Divider()
            ZStack {
                Color(nsColor: .underPageBackgroundColor)
                if shown.isEmpty {
                    Text(message).foregroundStyle(.secondary).padding()
                } else {
                    HStack(spacing: 2) {
                        ForEach(shown) { s in
                            panel(s, labeled: shown.count > 1)
                        }
                    }
                }
                GeometryReader { geo in
                    Color.clear
                        .onAppear { areaSize = geo.size }
                        .onChange(of: geo.size) { areaSize = $0 }
                }
                .allowsHitTesting(false)
            }
            // Background extraction: the sample strip or the method note lies over the top edge of the
            // image (an overlay never changes the size of the window's parts)
            .overlay(alignment: .top) {
                stageStrip
                    .background(GeometryReader { g in
                        Color.clear.preference(key: StripHeightKey.self, value: g.size.height)
                    })
            }
            .processingOverlay(pipe.running || pipe.detectingCrop || pipe.analysingSources || loading || !sameImages ||
                               (pipe.selectedStage == .background && samples.busy),
                               detail: pipe.running ? jobs.currentName : nil, progress: workflowProgress,
                               cancellableJob: pipe.running)
            .onPreferenceChange(StripHeightKey.self) { h in stripHeight = h }
            // the sky position under the pointer, once the image is plate-solved
            .overlay(alignment: .bottomTrailing) {
                if showSkyPosition, skyValid, let p = skyPointer, let sol = pipe.skySolution {
                    SkyReadout(point: p, solution: sol).padding(10)
                }
            }
            .task(id: "\(pipe.selectedStage.rawValue)|\(showSkyPosition)|\(pipe.outputRevision)|\(bgView.rawValue)") {
                if showSkyPosition && skyValid { pipe.ensureSkySolution() }
            }
        }
        .onChange(of: pipe.outputRevision) { _ in renderCache = [:]; linearCache = nil }
        // when Background extraction finishes, show its result
        .onChange(of: backgroundDone) { (done: Bool) in
            if done && pipe.selectedStage == .background { bgView = .after }
        }
        .onChange(of: pipe.selectedStage) { stage in
            renderCache = [:]
            linearCache = nil
            // linear steps: Auto (Siril's autostretch, linked or unlinked chosen per image); from Stretch on
            // (or with a stretched input) None, as the images are already stretched
            display = defaultDisplay(stage)
            bgView = defaultView(stage)
            lastFallback = stretchFallback
            if !pipe.items(stage).contains(pipe.selectedItem) { pipe.selectedItem = pipe.items(stage).first ?? "" }
        }
        .onChange(of: pipe.detectingCrop) { detecting in
            if detecting && pipe.selectedStage == .crop {
                bgView = .before
                zoomFit = true
            }
        }
        .task(id: reloadKey) { await reload() }
        // Stretch: switching between the linear inputs (not run yet) and stretched results changes the display
        .onChange(of: stretchFallback) { (f: Bool) in
            if f != lastFallback { lastFallback = f; display = defaultDisplay(pipe.selectedStage) }
        }
        // Hold the space bar to see the image before this step; release to return to after.
        // In Stretch, a press of the space bar switches Live stretch on or off.
        .holdSpace(enabled: BackgroundView.options(for: pipe.selectedStage).contains(.before)
                   || pipe.selectedStage == .stretch || pipe.selectedStage == .combine) { down in
            if pipe.selectedStage == .stretch {
                if down { liveStretch.toggle() }
                return
            }
            if pipe.selectedStage == .combine {
                if down { liveCombine.toggle() }
                return
            }
            let normal = defaultView(pipe.selectedStage)
            bgView = down ? (normal == .before ? .after : .before) : normal
        }
        .onAppear {
            bgView = defaultView(pipe.selectedStage)
            display = defaultDisplay(pipe.selectedStage)
        }
        .task(id: sampleKey) { await refreshSamples() }
        .onChange(of: magnification) { m in
            // Zooming out past the fit size returns to Fit.
            if !zoomFit, let fit = fitMagnification(), m < fit * 0.97 { zoomFit = true }
        }
    }

    /// The image shown covers the plate-solved field: every result from Crop on (not the uncropped stacks).
    private var skyValid: Bool {
        let stage = pipe.selectedStage
        if stage > .crop { return true }
        return stage == .crop && bgView != .before && pipe.items(.crop).contains { pipe.output(.crop, $0) != nil }
    }

    /// Size of the full-resolution image being shown: read from the file shown when there is one (the
    /// crop settings may have changed since the step ran), else worked out from the stacks and the crop.
    private var fullPixelSize: CGSize? {
        let stage = pipe.selectedStage, item = baseItem(pipe.selectedItem)
        if bgView == .before, let prev = BackgroundView.previous(of: stage), let s = pipe.pixelSize(prev, item) { return s }
        if bgView != .before, let s = pipe.pixelSize(stage, item) { return s }
        return estimatedPixelSize
    }

    private var estimatedPixelSize: CGSize? {
        guard var size = pipe.inputSize else { return nil }
        let c = pipe.settings.crop
        let cropped = pipe.selectedStage > .crop
            || (pipe.selectedStage == .crop && bgView != .before && pipe.items(.crop).contains { pipe.output(.crop, $0) != nil })
        if cropped && pipe.settings.cropEnabled {
            size.width -= CGFloat(c.left + c.right)
            size.height -= CGFloat(c.top + c.bottom)
        }
        return size.width > 0 && size.height > 0 ? size : nil
    }

    /// The zoom level (1 = 100 %) at which the full image just fits one preview panel.
    private func fitMagnification() -> CGFloat? {
        guard let full = shown.first(where: { $0.full })?.size ?? fullPixelSize, full.width > 0, full.height > 0 else { return nil }
        let panelWidth = areaSize.width / CGFloat(max(1, shown.count))
        return min(panelWidth / full.width, areaSize.height / full.height)
    }

    /// Two rows so nothing gets squeezed when the window is narrow.
    private var toolbar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                IPicker("Image", selection: $pipe.selectedItem, info: imageHelp) {
                    ForEach(pipe.items(pipe.selectedStage), id: \.self) { (it: String) in Text(itemTitle(it)).tag(it) }
                }
                .frame(minWidth: 150, maxWidth: 220)
                .fixedSize(horizontal: false, vertical: true)
                .disabled(showingBoth && pipe.selectedStage != .starRemoval)
                IToggle("Side by side", isOn: $sideBySide, info: sideBySideHelp)
                    .fixedSize()
                    .disabled(!canSideBySide)
                    .help(LS("Show the stacks or lines next to each other"))
                if showingBoth {
                    IToggle("Link views", isOn: $linkViews)
                        .fixedSize()
                        .help(LS("Keep both images at the same zoom and position while you pan or zoom"))
                }
                if pipe.selectedStage == .stretch {
                    IToggle("Live stretch", isOn: $liveStretch)
                        .fixedSize()
                    IToggle("Clipping", isOn: $showClipping, info: LS("Marks clipped pixels: red where the image is at full white, blue where it is at pure black, judged on its values (in Stretch with Live stretch: on the stretched values). The share of each is shown in the image's corner. A blue sky means the black point cuts into it."))
                        .fixedSize()
                }
                if pipe.selectedStage == .combine && !pipe.colourWorkflow {
                    IToggle("Live combination", isOn: $liveCombine)
                        .fixedSize()
                }
                if !BackgroundView.options(for: pipe.selectedStage).isEmpty {
                    Picker("", selection: $bgView) {
                        ForEach(BackgroundView.options(for: pipe.selectedStage)
                                    + (pipe.selectedStage == .background && pipe.settings.backgroundMethod == .reference ? [.survey] : [])) {
                            Text(LS($0.rawValue)).tag($0)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .info(LS("Compare the result of this step (After) with its input (Before). For background extraction, Background shows the gradient model that was removed, and the step opens on Before, where the samples are placed (built-in method), until it has run; then it shows the result (After). The samples are kept: switch to Before to see or change them. Hold the space bar to see the other side; release it to return. With the reference survey method, Survey shows the survey as it was used, on the image's brightness scale: black where it records nothing, and those parts were left out of the fit."))
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 12) {
                IPicker("Display", selection: $display, info: displayHelp) {
                    ForEach(DisplayStretch.allCases) { d in
                        // on a stretched image Auto shows it as it is: the same as None
                        if d == .auto && autoIsNone {
                            Text(LS("Auto (same as None here)")).tag(d).disabled(true)
                        } else {
                            Text(LS(d.rawValue)).tag(d)
                        }
                    }
                }
                .frame(minWidth: 180, maxWidth: 220)
                .disabled(isLive)
                if autoIsNone {
                    Text(LS("Already stretched: shown as it is"))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                        .help(LS("These images are already stretched, so Auto and None both show the actual pixel values. Autostretch (linked / unlinked) still applies Siril's autostretch on top, to look into the darkest parts. In Stretch, press the space bar (Live stretch off) to see the unstretched input, where Auto applies."))
                }
                Picker("", selection: $channel) {
                    ForEach(ChannelView.allCases) { Text(LS($0.rawValue)).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .info(channelHelp)
                zoomControls
                Spacer(minLength: 0)
            }
        }
    }

    private var zoomControls: some View {
        HStack(spacing: 4) {
            Button(LS("Fit")) { fromFitScale = nil; zoomFit = true }
                .buttonStyle(.bordered)
                .tint(zoomFit ? .accentColor : nil)
            Button {
                setZoom((zoomFit ? (fitMagnification() ?? 1) : magnification) / 2)
            } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .help(LS("Zoom out"))
            Text(zoomFit ? LS("Fit") : "\(Int((magnification * 100).rounded())) %")
                .monospacedDigit()
                .frame(minWidth: 52)
                .help(LS("Zoom: pinch on the trackpad, or hold ⌘ and scroll. Drag to move around."))
            Button {
                setZoom((zoomFit ? (fitMagnification() ?? 0.5) : magnification) * 2)
            } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .help(LS("Zoom in"))
            Button("1:1") { setZoom(1) }
                .help(LS("100 %: one image pixel per screen point"))
        }
        .fixedSize()
    }

    private func setZoom(_ z: CGFloat) {
        fromFitScale = nil
        if zoomFit {
            // leaving Fit with the buttons: zoom into the middle of the image
            zoomAnchor = .center
            sharedCenter = CGPoint(x: 0.5, y: 0.5)
        }
        magnification = min(ZoomableImage.maxZoom, max(ZoomableImage.minZoom, z))
        zoomFit = false
    }

    /// Leaving Fit by pinching: the full-resolution view opens at the same on-screen size, with the image
    /// point under the pointer staying under the pointer (no jump). Everything here is in screen terms, so
    /// it does not depend on the full image's pixel size.
    /// `base` scaled by `scale` around the pointer (`zoomAnchor`, a fraction of the image), never smaller
    /// than the fitted image.
    private func pinchRect(base: CGRect, scale: CGFloat, fitted: CGRect) -> CGRect {
        guard base.width > 0, base.height > 0 else { return fitted }
        let w = base.width * scale, h = base.height * scale
        if w <= fitted.width { return fitted }
        let a = zoomAnchor
        let px = base.minX + a.x * base.width, py = base.minY + a.y * base.height
        return CGRect(x: px - a.x * w, y: py - a.y * h, width: w, height: h)
    }

    /// Leaving Fit by pinching (or pinching again while the full image loads): the zoom view opens with the
    /// image where the pinch left it, `r`. Everything here is in screen terms, so it does not depend on
    /// the full image's pixel size.
    private func zoomFromFit(to r: CGRect, fitted: CGRect, panel: CGSize) {
        guard fitted.width > 0, fitted.height > 0, r.width > 0, r.height > 0 else {
            setZoom((fitMagnification() ?? 0.25) * max(1, r.width / max(1, fitted.width))); return
        }
        // not beyond the zoom limits (16× of 100 %), judged from the expected size until the real one is known
        var scale = r.width / fitted.width
        if let full = fullPixelSize, full.width > 0 {
            let fit = fitted.width / full.width
            scale = min(ZoomableImage.maxZoom, max(ZoomableImage.minZoom, fit * scale)) / fit
        }
        // the image fraction in the middle of the panel
        let cx = (panel.width / 2 - r.minX) / r.width
        let cy = (panel.height / 2 - r.minY) / r.height
        // the point under the pointer stays there, also near an edge (the zoom view takes this centre as
        // it is, past the image's edge if need be)
        sharedCenter = CGPoint(x: cx, y: cy)
        fromFitScale = scale
        if let fit = fitMagnification() { magnification = fit * scale }   // provisional, for the % label
        zoomFit = false
    }

    /// Where the image is drawn at `scale` × its fitted size: the same place the zoom view will put it
    /// (centred where it is smaller than the panel, never leaving a gap at an edge where it is larger),
    /// so going from the fitted preview to the zoom view does not move the image.
    private func scaledRect(fitted: CGRect, panel: CGSize, scale: CGFloat) -> CGRect {
        guard scale > 1.0001, fitted.width > 0, fitted.height > 0 else { return fitted }
        let w = fitted.width * scale, h = fitted.height * scale
        let c: CGPoint
        if !zoomFit {
            c = sharedCenter
        } else {
            // pinching in Fit: the point under the pointer stays under it
            let a = zoomAnchor
            let px = fitted.minX + a.x * fitted.width, py = fitted.minY + a.y * fitted.height
            c = CGPoint(x: a.x - (px - panel.width / 2) / w, y: a.y - (py - panel.height / 2) / h)
        }
        // the point under the pointer stays under it (as the zoom view does, within half a panel)
        func axis(_ len: CGFloat, _ view: CGFloat, _ frac: CGFloat) -> CGFloat {
            let usual = len <= view ? (view - len) / 2 : min(0, max(view - len, view / 2 - frac * len))
            let wanted = view / 2 - frac * len
            return min(usual + view / 2, max(usual - view / 2, wanted))
        }
        return CGRect(x: axis(w, panel.width, c.x), y: axis(h, panel.height, c.y), width: w, height: h)
    }

    @ViewBuilder
    private func panel(_ s: ShownImage, labeled: Bool) -> some View {
        ZStack(alignment: .top) {
            // The Crop step's framing works on the fitted picture; everywhere else one zoom view shows the
            // image in Fit and zoomed alike (drawn by the graphics chip), so zooming never swaps views.
            if zoomFit && pipe.selectedStage == .crop, let cg = s.frame.cgImage(channel: channel, clipping: clipOn) {
                GeometryReader { geo in
                    let fitted = fitRect(s.size, in: geo.size)
                    // while pinching, and while the full-resolution image loads after it, the fitted image
                    // is shown at the new zoom around the pointer, so the change is one smooth movement
                    let fitScale: CGFloat = {
                        if !zoomFit, let f = fromFitScale { return max(1, f) }
                        if !zoomFit, let full = fullPixelSize, full.width > 0, fitted.width > 0 {
                            return max(1, magnification / (fitted.width / full.width))
                        }
                        return 1
                    }()
                    let restRect = scaledRect(fitted: fitted, panel: geo.size, scale: fitScale)
                    // a pinch in progress: from where the image was when it began (so a second pinch while
                    // the full-resolution image loads continues from there, not from Fit)
                    let shownRect = pinchScale != 1
                        ? pinchRect(base: pinchBase ?? restRect, scale: pinchScale, fitted: fitted) : restRect
                    ZStack(alignment: .topLeading) {
                        Image(decorative: cg, scale: 1)
                            .resizable()
                            .interpolation(.medium)
                            .frame(width: shownRect.width, height: shownRect.height)
                            .position(x: shownRect.midX, y: shownRect.midY)
                        // Only the Crop step shows the crop frame, and only on the uncropped image (Before,
                        // or before the step has run).
                        if pipe.selectedStage == .crop && (pipe.output(.crop, baseItem(s.label)) == nil || bgView == .before) {
                            cropOverlay(in: fitted)
                        }
                        if showsSamples {
                            sampleBoxes(s.label, in: fitted, aspect: s.size)
                        }
                    }
                    .clipped()
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        if case .active(let p) = phase, fitted.width > 0, fitted.height > 0 {
                            // the pointer's place on the image as drawn (enlarged while the full image loads)
                            let u = (p.x - shownRect.minX) / shownRect.width, v = (p.y - shownRect.minY) / shownRect.height
                            hoverPoint = UnitPoint(x: min(1, max(0, u)), y: min(1, max(0, v)))
                            skyPointer = (0...1).contains(u) && (0...1).contains(v) && zoomFit ? CGPoint(x: u, y: v) : nil
                        } else {
                            skyPointer = nil
                        }
                    }
                    // Pinching out leaves Fit and continues in the zoomable full-resolution view, around the pointer.
                    .gesture(
                        MagnificationGesture()
                            .onChanged { v in
                                if pinchScale == 1 {
                                    zoomAnchor = hoverPoint ?? .center
                                    pinchBase = restRect
                                }
                                pinchScale = v
                            }
                            .onEnded { value in
                                let r = pinchRect(base: pinchBase ?? restRect, scale: value, fitted: fitted)
                                pinchScale = 1
                                pinchBase = nil
                                if r.width > fitted.width * 1.02 {
                                    zoomFromFit(to: r, fitted: fitted, panel: geo.size)
                                } else if !zoomFit {
                                    // pinched back down while the full image was loading
                                    fromFitScale = nil
                                    zoomFit = true
                                }
                            }
                    )
                    .simultaneousGesture(sampleDrag(s.label, fitted: fitted), including: editsSamples ? .all : .subviews)
                }
            } else {
                // Full resolution: pinch or use the buttons to zoom, drag with the mouse to move around.
                ZStack {
                    zoomedPanel(s)
                }
            }
            if clipOn, let share = clipShares[s.label] {
                VStack {
                    Spacer()
                    HStack {
                        Text(share)
                            .font(.caption.monospacedDigit())
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color.black.opacity(0.6), in: Capsule())
                            .foregroundStyle(.white)
                        Spacer()
                    }
                }
                .padding(8)
                .allowsHitTesting(false)
            }
            if labeled {
                Text(s.label)
                    .font(.caption.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.6), in: Capsule())
                    .foregroundStyle(.white)
                    .padding(6)
                    .padding(.top, pipe.selectedStage == .background ? stripHeight : 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Background samples (built-in method)

    /// The built-in background extraction's samples are shown on Before.
    private var showsSamples: Bool {
        pipe.selectedStage == .background && pipe.settings.backgroundMethod == .native
            && pipe.settings.backgroundEnabled && bgView == .before && !showingBoth
    }

    /// …and placed, moved and removed there (with the mouse).
    private var editsSamples: Bool { showsSamples && !pipe.running }

    private func samples(_ item: String) -> [BGSample] { sampleModel.samples(pipe, item) }

    private func setSamples(_ item: String, _ list: [BGSample]) { sampleModel.set(pipe, item, list) }

    private struct SampleKey: Equatable {
        var on: Bool
        var item: String
        var revision: Int
        var params: NativeBGParams
    }

    private var sampleKey: SampleKey {
        let on = pipe.selectedStage == .background && pipe.settings.backgroundMethod == .native && pipe.settings.backgroundEnabled
        return SampleKey(on: on, item: pipe.selectedItem, revision: pipe.outputRevision, params: pipe.settings.nativeBG)
    }

    /// Automatic positions and the check for nebulosity (after a short pause, so dragging stays smooth).
    private func refreshSamples() async {
        let key = sampleKey
        guard key.on, !key.item.isEmpty else { return }
        try? await Task.sleep(nanoseconds: 250_000_000)
        if Task.isCancelled { return }
        await sampleModel.refresh(pipe, line: key.item)
    }

    /// Half a sample box in image proportions (x, y).
    private func halfBox(_ aspect: CGSize) -> CGSize {
        guard aspect.width > 0, aspect.height > 0 else { return CGSize(width: 0.005, height: 0.005) }
        let half = pipe.settings.nativeBG.sampleSize / 100 * Double(min(aspect.width, aspect.height)) / 2
        return CGSize(width: half / Double(aspect.width), height: half / Double(aspect.height))
    }

    private func sampleBoxes(_ item: String, in r: CGRect, aspect: CGSize) -> some View {
        let hb = halfBox(aspect)
        let list = samples(item)
        let bad = sampleModel.bad(list.count)
        func boxes(_ which: (Int) -> Bool) -> Path {
            Path { p in
                for (k, s) in list.enumerated() where which(k) {
                    let hw = max(3, hb.width * r.width), hh = max(3, hb.height * r.height)
                    p.addRect(CGRect(x: r.minX + s.x * r.width - hw, y: r.minY + s.y * r.height - hh, width: 2 * hw, height: 2 * hh))
                }
            }
        }
        let good = boxes { !bad.contains($0) }, wrong = boxes { bad.contains($0) }
        return ZStack {
            good.stroke(Color.black.opacity(0.8), lineWidth: 3)
            good.stroke(Color.green, lineWidth: 1.5)
            wrong.stroke(Color.black.opacity(0.8), lineWidth: 3)
            wrong.stroke(Color.orange, lineWidth: 1.5)
        }
        .allowsHitTesting(false)
    }

    /// The boxes on the zoomed view (plain values: this runs in AppKit's drawing).
    private func drawBoxes(_ r: CGRect, samples: [BGSample], half hb: CGSize, bad: Set<Int>, dragging: Int?) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let hw = max(3, hb.width * r.width), hh = max(3, hb.height * r.height)
        ctx.setLineDash(phase: 0, lengths: [])
        for (k, s) in samples.enumerated() {
            let box = CGRect(x: r.minX + s.x * r.width - hw, y: r.minY + s.y * r.height - hh, width: 2 * hw, height: 2 * hh)
            ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.8).cgColor)
            ctx.setLineWidth(3)
            ctx.stroke(box)
            let colour: NSColor = k == dragging ? .systemYellow : (bad.contains(k) ? .systemOrange : .systemGreen)
            ctx.setStrokeColor(colour.cgColor)
            ctx.setLineWidth(1.5)
            ctx.stroke(box)
        }
    }

    /// The zoomed view; in Background extraction (built-in) with the samples drawn on it and the mouse
    /// placing them (pinch and scroll still zoom; drag on empty sky pans).
    @ViewBuilder
    private func zoomedPanel(_ s: ShownImage) -> some View {
        let center = (showingBoth && !linkViews) ? nil : $sharedCenter
        // One view in every case: when the sky solution arrived (or samples were switched on) a different
        // branch built a new zoom view, which started from the shared place as it was a moment before.
        let item = s.label, aspect = s.size
        let list = showsSamples ? samples(item) : []
        let hb = halfBox(aspect), drag = dragSample
        let bad = sampleModel.bad(list.count)
        let input: ZoomInput? = showsSamples
            ? (editsSamples ? ZoomInput(cursor: .crosshair, handler: { e in sampleMouse(e, item: item, aspect: aspect) }) : nil)
            : (showSkyPosition && skyValid
               // the pointer's place, for the sky position readout (panning works as before)
               ? ZoomInput(cursor: .openHand, handler: { _ in false }, hover: { p in skyPointer = p })
               : nil)
        let overlay: ((CGRect) -> Void)? = showsSamples
            ? { r in drawBoxes(r, samples: list, half: hb, bad: bad, dragging: drag) } : nil
        ZoomableImage(image: nil, magnification: $magnification, center: center,
                      overlay: overlay,
                      input: input,
                      logicalSize: s.logical,
                      frame: s.frame, fit: $zoomFit, channel: channel, clipping: clipOn)
    }

    private func hitSample(_ e: ZoomMouse, item: String, aspect: CGSize) -> Int? {
        let hb = halfBox(aspect)
        let hw = max(6, hb.width * e.pointsPerUnit.width), hh = max(6, hb.height * e.pointsPerUnit.height)
        var best: Int?
        var bestD = Double.infinity
        for (k, s) in samples(item).enumerated() {
            let dx = abs(s.x - e.point.x) * e.pointsPerUnit.width, dy = abs(s.y - e.point.y) * e.pointsPerUnit.height
            guard dx <= hw, dy <= hh else { continue }
            if dx * dx + dy * dy < bestD { bestD = dx * dx + dy * dy; best = k }
        }
        return best
    }

    /// Click empty sky: add a sample. Drag a sample: move it. Right-click or ⌥-click: remove it.
    private func sampleMouse(_ e: ZoomMouse, item: String, aspect: CGSize) -> Bool {
        let inside = e.point.x >= 0 && e.point.x <= 1 && e.point.y >= 0 && e.point.y <= 1
        var list = samples(item)
        switch e.phase {
        case .down:
            guard let k = hitSample(e, item: item, aspect: aspect) else { lastSamplePress = nil; return false }
            // a double click (or ⌥-click) on a sample removes it
            if e.option || (lastSamplePress.map { $0.index == k && Date().timeIntervalSince($0.time) < NSEvent.doubleClickInterval } ?? false) {
                list.remove(at: k)
                setSamples(item, list)
                lastSamplePress = nil
            } else {
                dragSample = k
                lastSamplePress = (k, Date())
            }
            return true
        case .drag:
            if let k = dragSample, k < list.count {
                list[k] = BGSample(x: min(1, max(0, e.point.x)), y: min(1, max(0, e.point.y)))
                setSamples(item, list)
            }
            return true
        case .up:
            dragSample = nil
            return true
        case .click:
            guard inside else { return false }
            list.append(BGSample(x: e.point.x, y: e.point.y))
            setSamples(item, list)
            return true
        case .secondary:
            guard let k = hitSample(e, item: item, aspect: aspect) else { return false }
            list.remove(at: k)
            setSamples(item, list)
            return true
        }
    }

    /// Fit view: the same mouse handling from a drag gesture.
    private func sampleDrag(_ item: String, fitted: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { g in
                let aspect = shown.first(where: { $0.label == item })?.size ?? fitted.size
                let ppu = fitted.size
                func unit(_ p: CGPoint) -> CGPoint {
                    CGPoint(x: (p.x - fitted.minX) / max(1, fitted.width), y: (p.y - fitted.minY) / max(1, fitted.height))
                }
                let option = NSEvent.modifierFlags.contains(.option)
                if !fitDragging {
                    fitDragging = true
                    fitCaptured = sampleMouse(ZoomMouse(phase: .down, point: unit(g.startLocation), moved: false,
                                                        option: option, pointsPerUnit: ppu), item: item, aspect: aspect)
                }
                if fitCaptured, hypot(g.translation.width, g.translation.height) >= 3 {
                    _ = sampleMouse(ZoomMouse(phase: .drag, point: unit(g.location), moved: true, option: option,
                                              pointsPerUnit: ppu), item: item, aspect: aspect)
                }
            }
            .onEnded { g in
                let aspect = shown.first(where: { $0.label == item })?.size ?? fitted.size
                let p = CGPoint(x: (g.location.x - fitted.minX) / max(1, fitted.width),
                                y: (g.location.y - fitted.minY) / max(1, fitted.height))
                let moved = hypot(g.translation.width, g.translation.height) >= 3
                if fitCaptured {
                    _ = sampleMouse(ZoomMouse(phase: .up, point: p, moved: moved, option: false, pointsPerUnit: fitted.size),
                                    item: item, aspect: aspect)
                } else if !moved {
                    _ = sampleMouse(ZoomMouse(phase: .click, point: p, moved: false, option: false, pointsPerUnit: fitted.size),
                                    item: item, aspect: aspect)
                }
                fitDragging = false
                fitCaptured = false
            }
    }

    /// "SO stars" → "SO"
    private func baseItem(_ label: String) -> String {
        label.replacingOccurrences(of: " stars", with: "")
    }

    private func fitRect(_ size: CGSize, in box: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0, box.width > 0, box.height > 0 else { return .zero }
        let s = min(box.width / size.width, box.height / size.height)
        let w = size.width * s, h = size.height * s
        return CGRect(x: (box.width - w) / 2, y: (box.height - h) / 2, width: w, height: h)
    }

    @ViewBuilder private func cropOverlay(in r: CGRect) -> some View {
        if pipe.settings.cropEnabled, let full = fullSize, full.width > 0, full.height > 0 {
            let W = full.width, H = full.height
            CropHandlesView(rect: cropRectBinding(W, H), display: r, canvas: full,
                            aspect: nil,
                            fits: { $0.minX >= -0.5 && $0.minY >= -0.5 && $0.maxX <= W + 0.5 && $0.maxY <= H + 0.5 },
                            freeInCanvas: true, onBegin: { pipe.beginManualCrop(freeShape: true) })
                .allowsHitTesting(!pipe.running)
        }
    }

    /// The crop insets as a frame in the stack's pixels (the whole image when none is set).
    private func cropRectBinding(_ W: CGFloat, _ H: CGFloat) -> Binding<CGRect> {
        Binding(get: {
            let c = pipe.settings.crop
            return CGRect(x: CGFloat(c.left), y: CGFloat(c.top),
                          width: max(1, W - CGFloat(c.left + c.right)), height: max(1, H - CGFloat(c.top + c.bottom)))
        }, set: { r in
            var c = CropRect()
            c.left = max(0, Int(r.minX.rounded()))
            c.top = max(0, Int(r.minY.rounded()))
            c.right = max(0, Int((W - r.maxX).rounded()))
            c.bottom = max(0, Int((H - r.maxY).rounded()))
            pipe.setManualCrop(c)
        })
    }

    /// Full-resolution size of the input stacks (for the crop overlay).
    private var fullSize: CGSize? { pipe.inputSize }

    /// Loads the small preview copy for one item, following the before/after/background and live-stretch choices.
    /// Built-in background extraction: After and Background are worked out live from the current samples
    /// and settings (what the step will produce), so every change shows at once.
    private var nativeLive: Bool {
        pipe.selectedStage == .background && pipe.settings.backgroundMethod == .native && pipe.settings.backgroundEnabled
    }

    /// Changes whenever the live result would change.
    private func liveSignature(_ item: String) -> String {
        guard nativeLive else { return "" }
        return "\(pipe.settings.nativeBG.hashValue)|\(sampleModel.samples(pipe, item).hashValue)"
    }

    private func source(for item: String, stage: Stage, live: Bool, view: BackgroundView, quick: Bool = false,
                        fullRes: Bool? = nil) async -> AstroImage? {
        let full = (fullRes ?? true) && !quick
        if live && stage == .combine { return await liveCombination(full: full) }
        if live { return await pipe.previewImage(.denoise, item, full: full) }
        if nativeLive && (view == .after || view == .model) {
            guard let img = await pipe.previewImage(.extract, item, full: full) else { return nil }
            let p = pipe.settings.nativeBG
            let list = sampleModel.samples(pipe, item)
            // samples cleared: nothing is removed (the step does the same)
            if p.placement == .manual && list.isEmpty {
                if view == .after { return img }
                return AstroImage(width: img.width, height: img.height, channels: img.channels)
            }
            // a short pause, so dragging a sample does not start a calculation for every step of the drag
            try? await Task.sleep(nanoseconds: 120_000_000)
            if Task.isCancelled { return nil }
            let r = await Task.detached { () -> AstroImage? in
                guard let res = try? GradientEngine.run(img, manual: list.isEmpty ? nil : list, p) else { return nil }
                return view == .model ? res.model : res.image
            }.value
            return r
        }
        if stage == .crop && pipe.output(.crop, item) == nil { return await pipe.previewImage(.input, item, full: full) }
        // Stretch not run yet, or Live stretch off: the unstretched results of Noise reduction
        if stage == .stretch && (pipe.output(.stretch, item) == nil || stretchFallback) { return await pipe.previewImage(.denoise, item, full: full) }
        if view == .before, let prev = BackgroundView.previous(of: stage) {
            // star removal: before is the stretched image with its stars (for the stars layer too)
            let base = item.hasSuffix(" stars") ? String(item.dropLast(6)) : item
            return await pipe.previewImage(prev, base, full: full)
        }
        if stage == .background && view == .model { return await pipe.previewImage(.background, "\(item) background", full: full) }
        if stage == .background && view == .survey { return await pipe.previewImage(.background, "\(item) survey", full: full) }
        return await pipe.previewImage(stage, item, full: full)
    }

    /// Live stretch of linked lines (R, G, B, or S, H, O when linked): the one curve from all of them.
    private func linkedLiveCurve(_ item: String, current: AstroImage, quick: Bool = false, fullRes: Bool? = nil) async -> Stretch.Curve? {
        guard let group = pipe.linkedGroup(for: item) else { return nil }
        let full = (fullRes ?? true) && !quick
        var planes: [AstroImage] = []
        for g in group {
            if g == item { planes.append(current); continue }
            guard let img = await pipe.previewImage(.denoise, g, full: full),
                  img.width == current.width, img.height == current.height else { return nil }
            planes.append(img)
        }
        let p = pipe.settings.stretch
        let all = planes
        guard let k = group.firstIndex(of: item) else { return nil }
        let own = !["R", "G", "B"].contains(item)
        if own && p.matchLines {
            // matched lines (LinearFit), as the step does
            let names = group
            return await Task.detached { () -> Stretch.Curve? in
                var notes: [String] = []
                return Stretch.matchedCurves(for: all, names: names, params: p, notes: &notes).flatMap { k < $0.count ? $0[k] : nil }
            }.value
        }
        return await Task.detached { Stretch.linkedCurves(for: all, params: p, ownBlackPoints: own).flatMap { k < $0.count ? $0[k] : nil } }.value
    }

    /// The LRGB combination of the preview copies of the starless lines, with the current settings
    /// (chrominance blur scaled to the preview size, so it looks as in the result).
    private func liveCombination(full: Bool) async -> AstroImage? {
        let have = pipe.combineLines
        var img: [Line: AstroImage] = [:]
        for l in have {
            guard let i = await pipe.previewImage(.starRemoval, l.rawValue, full: full) else { return nil }
            img[l] = i
        }
        guard let first = img.values.first,
              img.values.allSatisfy({ (i: AstroImage) -> Bool in i.width == first.width && i.height == first.height }) else { return nil }
        // a short pause, so moving a slider does not start a calculation for every step
        try? await Task.sleep(nanoseconds: 120_000_000)
        if Task.isCancelled { return nil }
        var params = pipe.settings.lrgb
        if !full, let fullWidth = pipe.sources.first?.width, fullWidth > first.width {
            params.chromaSigma *= Double(first.width) / Double(fullWidth)
        }
        let p = params
        let lines = img
        return await Task.detached { () -> AstroImage in
            Pipeline.combineLines(lines, have: have, params: p).0
        }.value
    }

    private func cacheKey(_ item: String, _ stage: Stage, _ view: BackgroundView, fullRes: Bool? = nil) -> String {
        "\(stage.rawValue)|\(item)|\(view.rawValue)|\(display.rawValue)|\(fullRes ?? true)|\(pipe.outputRevision)|\(view == .before ? "" : liveSignature(item))|\(stage == .stretch && stretchFallback ? "linear" : "")"
    }

    /// The render cache's key: as `cacheKey`, plus, for Live stretch, the settings it is stretched with
    /// (so going from Fit to zoom and back needs no new render).
    private func imageKey(_ item: String, _ stage: Stage, _ view: BackgroundView, live: Bool,
                          fullRes: Bool? = nil, quick: Bool = false) -> String {
        let liveStretchKey = live && stage == .stretch
            ? "|L\(pipe.settings.stretch.hashValue)|\(pipe.stretchParams(for: item).hashValue)|\(pipe.settings.haStrength)|\(pipe.settings.greenRemoval.rawValue)|\(pipe.haRGB)"
            : ""
        return cacheKey(item, stage, view, fullRes: fullRes) + liveStretchKey + (quick ? "|quick" : "")
    }

    /// Renders one image, from memory when it was rendered before.
    private func rendered(_ item: String, stage: Stage, live: Bool, view: BackgroundView, quick: Bool = false,
                          fullRes: Bool? = nil) async -> DisplayFrame? {
        let fr = fullRes ?? true
        let key = imageKey(item, stage, view, live: live, fullRes: fr, quick: quick)
        let cacheable = (!live || stage == .stretch) && !quick
        if cacheable, let c = renderCache[key] { return c }
        guard let src = await source(for: item, stage: stage, live: live, view: view, quick: quick, fullRes: fr) else { return nil }
        // Auto never stretches a non-linear image a second time
        let disp: DisplayStretch = (display == .auto && isNonLinear(stage)) ? .none : display
        let liveStretching = live && stage == .stretch
        let hms = liveStretching && pipe.colourWorkflow
        // core compression is one setting for every line (as in the step)
        let sp: Stretch.Params? = liveStretching && !hms ? {
            var q = pipe.stretchParams(for: item)
            q.compressCores = pipe.settings.stretch.compressCores
            q.coreStrength = pipe.settings.stretch.coreStrength
            return q
        }() : nil
        let curve: Stretch.Curve? = liveStretching && !hms ? await linkedLiveCurve(item, current: src, quick: quick, fullRes: fr) : nil
        let hp: Stretch.Params? = hms ? pipe.settings.stretch : nil
        var source = src
        if hms {
            // the same preparation as the step: Hα added (HaRGB), green cast removed. It only depends on the
            // image and these settings, not on the stretch sliders, so it is kept while they move.
            let st = pipe.settings
            let lk = "\(item)|\(fr && !quick)|\(pipe.outputRevision)|\(pipe.haRGB)|\(st.haStrength)|\(st.greenRemoval.rawValue)|\(st.stretch.scientific)|\(src.width)x\(src.height)"
            if let c = linearCache?[lk] {
                source = c
            } else {
                let ha: AstroImage? = pipe.haRGB ? await pipe.previewImage(.denoise, "H", full: fr && !quick) : nil
                let base = src
                source = await Task.detached { () -> AstroImage in Pipeline.colourLinear(base, ha: ha, settings: st).0 }.value
                var cache = linearCache ?? [:]
                if cache.count >= 2 { cache = [:] }   // the quick and the full-size copy at most
                cache[lk] = source
                linearCache = cache
            }
        }
        let shownSource = source
        // the curves stay curves (applied by the graphics chip as it draws); the image goes to it here,
        // off the main thread
        let img: DisplayFrame? = await Task.detached { () -> DisplayFrame in
            let f = Preview.prepare(shownSource, display: disp, stretch: sp, curve: curve, hyperMetric: hp)
            f.prepareGPU()
            return f
        }.value
        if cacheable, let img {
            if renderCache.count >= 6 { renderCache = [:] }   // full images: a few at a time
            renderCache[key] = img
        }
        return img
    }

    private func reload() async {
        let stage = pipe.selectedStage
        // a step whose results were left out to save space (Load stacks, Crop, Generate S, H, O, and the
        // background step's before view and samples): made again first; the new results reload the view
        if !pipe.droppedKeys.isEmpty && stage <= .background && !pipe.running && pipe.inputsReady {
            loading = true
            await pipe.restoreDropped()
            loading = false
            return
        }
        let items = itemsToShow
        let fit = zoomFit
        let layout = layoutKey
        let live = isLive
        let view = bgView
        let cached = (!live || stage == .stretch) && items.allSatisfy { renderCache[imageKey($0, stage, view, live: live)] != nil }
        if !cached { loading = true }
        defer { loading = false }
        // zoomed live preview: a quick pass from the small preview copy first, shown at the full image's
        // size, then full resolution once the sliders rest for a moment (dragging only runs quick passes)
        // (a curve alone is drawn by the graphics chip at once: no quick pass needed)
        let heavyLive = stage == .combine || pipe.colourWorkflow || pipe.settings.stretch.compressCores
            || pipe.settings.stretch.bgContrast > 0
        if live && heavyLive && !cached {
            var sizes: [String: CGSize] = [:]
            for s in shown where s.full { sizes[s.label] = s.size }
            if !items.isEmpty, items.allSatisfy({ sizes[$0] != nil }) {
                var quickSet: [ShownImage] = []
                for item in items {
                    guard let q = await rendered(item, stage: stage, live: true, view: view, quick: true) else { break }
                    quickSet.append(ShownImage(label: item, frame: q, full: true, logical: sizes[item]))
                }
                if Task.isCancelled { return }
                if quickSet.count == items.count { shown = quickSet; loading = false }
                try? await Task.sleep(nanoseconds: 250_000_000)
                if Task.isCancelled { return }
                loading = true
            }
        }
        var result: [ShownImage] = []
        var missing: [String] = []
        for item in items {
            guard let img = await rendered(item, stage: stage, live: live, view: view) else {
                missing.append(item)
                continue
            }
            result.append(ShownImage(label: item, frame: img, full: true))
        }
        if Task.isCancelled { return }   // a newer request replaces this one; don't flash an outdated set
        // after pinching out of Fit: the zoom that gives the same on-screen size, from the real image size
        if !fit, let f = fromFitScale, let first = result.first, first.full, first.size.width > 0, first.size.height > 0 {
            let panelW = areaSize.width / CGFloat(max(1, result.count))
            let fitM = min(panelW / first.size.width, areaSize.height / first.size.height)
            magnification = min(ZoomableImage.maxZoom, max(ZoomableImage.minZoom, fitM * f))
            fromFitScale = nil
        }
        if fit { fromFitScale = nil }
        let leavingFit = !fit && result.contains { $0.full } && !shown.contains { $0.full }
        // the zoom view takes over: a pinch begun on the enlarged preview ends here
        if leavingFit { pinchScale = 1; pinchBase = nil }
        shown = result
        // the Crop step frames on a plain picture: made here, off the main thread
        if stage == .crop {
            let ch = channel, clip = clipOn
            for s in result {
                let f = s.frame
                _ = await Task.detached { f.cgImage(channel: ch, clipping: clip) }.value
            }
        }
        // the clipped shares of what is shown, in the channel in view
        if clipOn {
            let ch = channel
            var shares: [String: String] = [:]
            for s in result {
                let k = "\(ObjectIdentifier(s.frame))|\(ch.rawValue)"
                if let c = clipShareCache[k] { shares[s.label] = c; continue }
                let f = s.frame
                let summary = await Task.detached { Preview.clipShare(f, channel: ch).summary }.value
                if Task.isCancelled { return }
                if clipShareCache.count > 40 { clipShareCache = [:] }
                clipShareCache[k] = summary
                shares[s.label] = summary
            }
            clipShares = shares
        } else {
            clipShares = [:]
        }
        if leavingFit {
            handoff = true
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 400_000_000)
                handoff = false
            }
        }
        shownLayout = layout
        // Prepare the other side of the before/after comparison in the background,
        // so the first press of the space bar is already instant.
        if !live, BackgroundView.options(for: stage).contains(.before), !Task.isCancelled {
            let other: BackgroundView = view == .before ? .after : .before
            loading = false
            for item in items where renderCache[cacheKey(item, stage, other)] == nil {
                if Task.isCancelled { break }
                _ = await rendered(item, stage: stage, live: false, view: other)
            }
        }
        if result.isEmpty {
            let what = missing.joined(separator: " and ")
            message = !pipe.inputsReady
                ? "Open or drop your stacks to begin."
                : (stage == .background && bgView == .survey
                    ? "No survey for \(what): only the Reference survey method shows it, after it has run for that line."
                : stage == .background && bgView == .model
                    ? "No background model for \(what) yet. Run Background extraction to see it here."
                    : "“\(stage.title)” has not produced \(what) yet. Run the workflow to see it here.")
        }
    }
}

// MARK: - Log

struct LogView: View {
    @EnvironmentObject var pipe: Pipeline

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(pipe.log.enumerated()), id: \.offset) { i, line in
                        Text(line)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(i)
                    }
                }
                .padding(8)
            }
            .onChange(of: pipe.log.count) { n in
                if n > 0 { proxy.scrollTo(n - 1, anchor: .bottom) }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }
}

// MARK: - Inspector

struct Inspector: View {
    @EnvironmentObject var pipe: Pipeline

    private func cropInset(_ key: WritableKeyPath<CropRect, Int>) -> Binding<Int> {
        Binding(get: { pipe.settings.crop[keyPath: key] }, set: { value in
            var crop = pipe.settings.crop
            crop[keyPath: key] = value
            pipe.setManualCrop(crop)
        })
    }

    /// A new shape for the crop frame: the largest frame of that shape inside the current one.
    private func setCropAspect(_ a: CropAspect) {
        if pipe.settings.cropAspect != a { pipe.settings.cropAspect = a }
        guard let full = pipe.inputSize, full.width > 0, full.height > 0,
              let ratio = a.ratio(original: Double(full.width / full.height)) else { return }
        let c = pipe.settings.crop
        let r = CGRect(x: CGFloat(c.left), y: CGFloat(c.top),
                       width: full.width - CGFloat(c.left + c.right), height: full.height - CGFloat(c.top + c.bottom))
        guard r.width > 1, r.height > 1 else { return }
        let f = CropAspect.fit(ratio, in: r)
        let n = CropRect(left: max(0, Int(f.minX.rounded(.up))), top: max(0, Int(f.minY.rounded(.up))),
                         right: max(0, Int((full.width - f.maxX).rounded(.up))), bottom: max(0, Int((full.height - f.maxY).rounded(.up))))
        pipe.setManualCrop(n)
    }
    @EnvironmentObject var proc: Processor
    @State private var confirmNext = false
    @State private var sampleEditor = false
    /// The line whose stretch is being edited (lines not linked).
    @State private var stretchLine = ""
    /// Pending Log D recalculation (Scientific, after the target background moved).
    @State private var logDTask: Task<Void, Never>?

    /// The selected step has finished (or was skipped) in this session.
    private var stepCompleted: Bool {
        if pipe.selectedStage == .processing { return !proc.steps.isEmpty }
        switch pipe.states[pipe.selectedStage] ?? .pending {
        case .done, .skipped: return true
        default: return false
        }
    }

    private func goToNextStep() {
        guard let next = pipe.nextStage(after: pipe.selectedStage) else { return }
        pipe.selectedStage = next
        pipe.selectedItem = pipe.items(next).first ?? ""
        if next == .processing && pipe.output(.combine, "SHO") != nil && proc.steps.isEmpty {
            Task { await proc.loadCombined(from: pipe) }
        }
    }

    var body: some View {
        Form {
            Section {
                Text(pipe.selectedStage.title).font(.headline)
                    .info(key: "step: " + pipe.selectedStage.title)
                Text(pipe.stageTool(pipe.selectedStage)).foregroundStyle(.secondary)
                if case .failed(let msg) = pipe.states[pipe.selectedStage] ?? .pending {
                    Text(msg).foregroundStyle(.red).textSelection(.enabled)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        let stage = pipe.selectedStage
                        pipe.confirmRerun(from: stage, through: stage) { pipe.runOnly(stage) }
                    } label: {
                        Label(LS("Run this step"), systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    // blue while the step still has to be run, grey once it has been
                    .buttonStyle(.borderedProminent)
                    .tint(stepCompleted ? Color.gray : Color.accentColor)
                    .disabled(!pipe.canRun || !pipe.prerequisitesDone(for: pipe.selectedStage))
                    Button {
                        if stepCompleted { goToNextStep() } else { confirmNext = true }
                    } label: {
                        Label(LS("Next step"), systemImage: "arrow.right")
                            .frame(maxWidth: .infinity)
                    }
                    // grey until this step is done, then blue
                    .buttonStyle(.borderedProminent)
                    .tint(stepCompleted ? Color.accentColor : Color.gray)
                    .disabled(pipe.running || pipe.nextStage(after: pipe.selectedStage) == nil)
                    Button {
                        let stage = pipe.selectedStage
                        pipe.confirmRerun(from: stage, through: .combine) { pipe.runAll(from: stage) }
                    } label: {
                        Label(LS("Run from here"), systemImage: "forward.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!pipe.canRun || !pipe.prerequisitesDone(for: pipe.selectedStage))
                }
                .alert(LS("“{0}” has not been completed yet", pipe.selectedStage.title), isPresented: $confirmNext) {
                    Button(LS("Go to next step anyway")) { goToNextStep() }
                    Button(LS("Stay"), role: .cancel) {}
                } message: {
                    Text(LS("The next step needs this step's result. Run it first with “Run this step”, or continue and run it later."))
                }
                if pipe.canRun && !pipe.prerequisitesDone(for: pipe.selectedStage) {
                    Text(LS("Run the earlier steps first (or use the Run button in the sidebar)."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            stageSettings
        }
        .formStyle(.grouped)
    }


    private func chooseSPCCDatabase() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = LS("Choose the Siril SPCC response database folder")
        if panel.runModal() == .OK, let url = panel.url {
            spccResponseDirectory = url.path
        }
    }

    private func spccResponsePicker(_ title: String, selection: Binding<String>, options: [String],
                                    empty: String = "Choose…") -> some View {
        IPicker(title, selection: selection) {
            Text(LS(empty)).tag("")
            if !selection.wrappedValue.isEmpty && !options.contains(selection.wrappedValue) {
                Text(selection.wrappedValue).tag(selection.wrappedValue)
            }
            ForEach(options, id: \.self) { Text($0).tag($0) }
        }
    }

    /// Broadband colour: photometric colour calibration after the background extraction.
    @AppStorage(SPCCProfiles.directoryKey) private var spccResponseDirectory = ""
    private var colourCalibrationSection: some View {
        let optics = $pipe.settings.colourOptics
        let folder = spccResponseDirectory.isEmpty ? SPCCProfiles.directory : spccResponseDirectory
        let profiles = SPCCProfiles.load(directory: folder)
        return Section {
            IToggle("Colour calibration", isOn: $pipe.settings.colourCalibration,
                    info: "Nebulist locates the image after background extraction, even without sky coordinates in the header. Gaia star colours or spectra are used to set the red, green and blue balance. If solving or calibration fails, the log reports the reason and the field-average white balance used instead.")
            CompactPicker("White reference", selection: $pipe.settings.colourWhite, options: WhiteReference.allCases,
                          short: { (w: WhiteReference) in w.short }, full: { (w: WhiteReference) in
                              if w == .averageGalaxy && optics.wrappedValue.mode != .generic {
                                  return LS("Average Spiral Galaxy")
                              }
                              return w.rawValue
                          }, info: LS("Sets the spectrum that the calibration makes white. Camera and filter profiles use measured white-reference spectra when available. Field average skips Gaia."))
            .disabled(!pipe.settings.colourCalibration)
            if pipe.settings.colourWhite != .fieldAverage {
                Group {
                    IPicker("Camera response", selection: optics.mode) {
                        ForEach(SPCCOptics.Mode.allCases) { mode in Text(LS(mode.rawValue)).tag(mode) }
                    }
                    if optics.wrappedValue.mode != .generic {
                        HStack {
                            Text(folder.isEmpty ? LS("No SPCC response database found") : (folder as NSString).abbreviatingWithTildeInPath)
                                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            Spacer()
                            Button(LS("Choose folder…")) { chooseSPCCDatabase() }
                        }
                    }
                    switch optics.wrappedValue.mode {
                    case .generic:
                        EmptyView()
                    case .mono:
                        spccResponsePicker("Mono sensor", selection: optics.monoSensor, options: profiles.monoSensors)
                        spccResponsePicker("Red filter", selection: optics.redFilter,
                                           options: profiles.monoFilters(channel: "RED"), empty: "No filter")
                        spccResponsePicker("Green filter", selection: optics.greenFilter,
                                           options: profiles.monoFilters(channel: "GREEN"), empty: "No filter")
                        spccResponsePicker("Blue filter", selection: optics.blueFilter,
                                           options: profiles.monoFilters(channel: "BLUE"), empty: "No filter")
                    case .osc:
                        spccResponsePicker("Colour sensor", selection: optics.oscSensor, options: profiles.oscSensors)
                        spccResponsePicker("Colour filter", selection: optics.colourFilter,
                                           options: profiles.oscFilters, empty: "No filter")
                        spccResponsePicker("Low-pass filter", selection: optics.lowPassFilter,
                                           options: profiles.lowPassFilters, empty: "No filter")
                    }
                }
                .disabled(!pipe.settings.colourCalibration)
            }
        } header: {
            Text(LS("Colour calibration"))
        } footer: {
            Text(LS("Calibrates colour and neutralises the sky background on the linear image. If disabled, the image passes through unchanged."))
        }
    }

    @ViewBuilder
    private var backgroundSettings: some View {
        Section {
            IToggle("Run background extraction", isOn: $pipe.settings.backgroundEnabled)
            IPicker("Method", selection: $pipe.settings.backgroundMethod) {
                ForEach(BackgroundMethod.allCases) { Text($0.menuTitle).tag($0) }
            }
            if pipe.settings.backgroundMethod == .reference {
                ToolStatusLine(method: LS("GraXpert (fallback)"), path: pipe.settings.tools.graxpert)
            } else if pipe.settings.backgroundMethod != .native {
                ToolStatusLine(method: pipe.settings.backgroundMethod.rawValue,
                               path: pipe.settings.backgroundMethod.usesGraXpert ? pipe.settings.tools.graxpert : pipe.settings.tools.syqonStudio)
            }
        } header: {
            Text(LS("Background extraction"))
        } footer: {
            Text(LS("Auto display uses the same autostretch as Siril: shadows at −2.8σ, background at 0.25, linked or unlinked."))
        }
        if pipe.settings.backgroundMethod == .graxpert {
            graxpertAISettings
        } else if pipe.settings.backgroundMethod == .graxpertSampleFree {
            sampleFreeSettings
        } else if pipe.settings.backgroundMethod == .native {
            nativeBackgroundSettings
        } else if pipe.settings.backgroundMethod == .reference {
            ReferenceBGSettingsSection(params: $pipe.settings.referenceBG)
                .disabled(!pipe.settings.backgroundEnabled)
            // the settings of the GraXpert method the reference method falls back on
            let r = pipe.settings.referenceBG
            if r.fallback == .graxpert || r.otherLines == .graxpert { graxpertAISettings }
            if r.fallback == .graxpertSampleFree || r.otherLines == .graxpertSampleFree { sampleFreeSettings }
        } else {
            Section {
                Text(LS("DeepGradient estimates the sky gradient with a neural network while keeping faint nebulosity, and saves the gradient it removed. It runs through SyQon Studio: sign in there once. DeepGradient is free (beta) for signed-in users."))
                    .font(.callout).foregroundStyle(.secondary)
            } header: {
                Text(LS("SyQon DeepGradient"))
            }
        }
    }

    private var graxpertAISettings: some View {
        Section {
            SliderRow(label: LS("Smoothing"), value: $pipe.settings.graxpertSmoothing, range: 0...1, format: "%.2f")
            graxpertCorrectionPicker
            ITextField("AI model version (empty = latest)", text: $pipe.settings.graxpertAIVersion)
            IToggle("Use the graphics chip (GPU)", isOn: $pipe.settings.graxpertGPU)
        } header: {
            Text(LS("GraXpert AI background extraction"))
        } footer: {
            Text(LS("The background model is saved too. GraXpert's command line cannot take sample points; to place samples yourself (or have them placed automatically and adjust them), use “Nebulist (built-in, samples)”."))
        }
        .disabled(!pipe.settings.backgroundEnabled)
    }

    /// RGB together with an Hα line: add the Hα to the colour image, or keep them apart.
    private var haRGBSection: some View {
        Section {
            IToggle("Add Hα to the RGB image (HaRGB)", isOn: Binding<Bool>(
                get: { pipe.settings.haIntoRGB },
                set: { (v: Bool) in
                    guard v != pipe.settings.haIntoRGB else { return }
                    pipe.settings.haIntoRGB = v
                    // the steps work on other images now: later results no longer fit
                    if !pipe.doneAfter(.crop).isEmpty { pipe.invalidate(after: .crop) }
                }),
                    info: LS("On: the result is a natural-colour image with the Hα emission strengthened (HaRGB). The Hα stack is cleaned of starlight (the continuum, measured on the stars) and the pure Hα is added to red in the Stretch step, so faint red nebulosity shows with the Hα stack's clean signal while stars and colours stay natural. Off: Hα is processed as its own line, with the RGB stack giving the star colours."))
            Text(pipe.haRGB
                 ? LS("R, G and B go through the workflow as one colour image, with the Hα next to it until the Stretch step, where it is added (Stretch has the strength).")
                 : LS("Hα is the image, the RGB stack gives the stars their natural colours."))
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } header: {
            Text(LS("Hα and RGB"))
        }
    }

    /// A step with nothing to do for this data.
    private func notNeededSection(_ title: String, _ text: String) -> some View {
        Section {
            Text(text).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } header: {
            Text(title)
        }
    }

    private var hasSOandHO: Bool {
        pipe.activeSources.contains { $0.kind == .so } && pipe.activeSources.contains { $0.kind == .ho }
    }

    private var hasColourStack: Bool { pipe.activeSources.contains { $0.kind.isColourDualBand } }

    /// "Generate S, H, O": how the lines are taken from the stacks (linear, right after Crop).
    @ViewBuilder private var extractSettings: some View {
        Section {
            ForEach(pipe.lines) { line in
                let from = pipe.activeSources.filter { $0.kind.lines.contains(line) }
                LabeledContent(line.name) {
                    Text(lineSourceText(line, from))
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            Text(LS("Lines"))
        } footer: {
            Text(LS("The lines are taken while the data is still linear, so every later step works on true measurements of each line. A line measured in more than one stack is combined after matching their scale and offset.") + (pipe.hasBroadband && !pipe.narrowLines.isEmpty ? " The RGB stack is processed alongside and gives the stars their natural colours in the Star composer." : ""))
        }
        extractWeights
    }

    private func lineSourceText(_ line: Line, _ from: [InputSource]) -> String {
        from.map { (src: InputSource) -> String in
                    switch src.kind {
                    case .ho, .so: return line == .O ? "\(src.name) green + blue" : "\(src.name) red"
                    case .hColour, .sColour: return LS("{0} red", src.name)
                    case .rgb: return "\(src.name) \(line.name.lowercased())"
                    default: return src.name
                    }
                }.joined(separator: " + ")
    }

    @ViewBuilder private var extractWeights: some View {
        if hasColourStack {
            Section {
                IToggle("Weight green and blue by noise", isOn: $pipe.settings.autoGreenBlue)
                if !pipe.settings.autoGreenBlue {
                    SliderRow(label: LS("Green weight"), value: $pipe.settings.greenWeight, range: 0...1, format: "%.2f")
                    SliderRow(label: LS("Blue weight"), value: $pipe.settings.blueWeight, range: 0...1, format: "%.2f")
                }
            } header: {
                Text(LS("OIII from a colour stack"))
            } footer: {
                Text(pipe.settings.autoGreenBlue
                     ? LS("Green and blue both record OIII. They are matched to each other, then averaged with weights 1/σ² from their measured noise — the most precise combination (green usually gets more, as the sensor has twice as many green pixels).")
                     : LS("Fixed weights (the green and blue are still matched in scale first)."))
            }
        }
        if hasSOandHO {
            Section {
                IPicker("Combine OIII", selection: $pipe.settings.oCombine) {
                    ForEach(OCombine.allCases) { Text(LS($0.rawValue)).tag($0) }
                }
                if pipe.settings.oCombine == .preferSO {
                    SliderRow(label: LS("O from SO weight"), value: $pipe.settings.o1Weight, range: 0...1, format: "%.2f")
                }
                Button(LS("Reset to defaults")) {
                    pipe.settings.oCombine = .preferSO
                    pipe.settings.o1Weight = 0.8
                    pipe.settings.autoGreenBlue = true
                    pipe.settings.blueWeight = 0.3
                    pipe.settings.greenWeight = 0.7
                }
            } header: {
                Text(LS("OIII from SO and HO"))
            } footer: {
                Text(LS("The HO stack's OIII carries some Hα (the sensor's green and blue pixels also see a little red light), so by default the SO stack's OIII gets more weight. “By noise” weights only by precision and ignores that contamination."))
            }
        }
    }

    private var nativeDegree: Binding<Double> {
        Binding(get: { Double(pipe.settings.nativeBG.degree) },
                set: { pipe.settings.nativeBG.degree = Int($0.rounded()) })
    }

    private var nativeDensity: Binding<Double> {
        Binding(get: { Double(pipe.settings.nativeBG.samplesPerRow) },
                set: { pipe.settings.nativeBG.samplesPerRow = Int($0.rounded()) })
    }

    private var manualSampleCount: String {
        let p = pipe.settings.nativeBG
        if p.shared { return "\(p.manual["*"]?.count ?? 0), shared by all lines" }
        return pipe.stacks.map { "\($0): \(p.manual[$0]?.count ?? 0)" }.joined(separator: ", ")
    }

    /// Built-in, sample-based background extraction (no other program needed).
    @ViewBuilder private var nativeBackgroundSettings: some View {
        Section {
            IPicker("Sample placement", selection: $pipe.settings.nativeBG.placement) {
                ForEach(BGPlacement.allCases) { Text(LS($0.rawValue)).tag($0) }
            }
            if pipe.settings.nativeBG.placement == .automatic {
                SliderRow(label: LS("Samples per row"), value: nativeDensity, range: 6...40, format: "%.0f")
                SliderRow(label: LS("Sample tolerance"), value: $pipe.settings.nativeBG.tolerance, range: 0.2...4, format: "%.1f")
            } else {
                Text(LS("Placed samples: {0}", manualSampleCount)).font(.caption).foregroundStyle(.secondary)
                Button(LS("Place automatically again")) { pipe.settings.nativeBG.placement = .automatic }
                    .controlSize(.small)
            }
            SliderRow(label: LS("Sample size"), value: $pipe.settings.nativeBG.sampleSize, range: 0.3...4, format: "%.1f %%")
            if !pipe.broadbandOnly {
                IToggle("Same samples for all lines", isOn: $pipe.settings.nativeBG.shared)
                    .disabled(pipe.stacks.count < 2)
            }
            Text(LS("The samples are shown and placed on Before in the preview. Run the step to see After and the removed Background."))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if pipe.stacks.allSatisfy({ pipe.output(.extract, $0) == nil }) {
                Text(LS("Run “Generate S, H, O” first to place samples.")).font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text(LS("Samples"))
        }
        .disabled(!pipe.settings.backgroundEnabled)
        Section {
            IPicker("Model", selection: $pipe.settings.nativeBG.model) {
                ForEach(BGModelKind.allCases) { Text($0.menuTitle).tag($0) }
            }
            if pipe.settings.nativeBG.model == .spline {
                SliderRow(label: LS("Model smoothing"), value: $pipe.settings.nativeBG.smoothing, range: 0...1, format: "%.2f")
            } else {
                SliderRow(label: LS("Polynomial degree"), value: nativeDegree, range: 1...4, format: "%.0f")
            }
            graxpertCorrectionPickerNative
            IToggle("Neutral background", isOn: $pipe.settings.nativeBG.neutralize)
            Button(LS("Reset to defaults")) {
                let manual = pipe.settings.nativeBG.manual
                pipe.settings.nativeBG = NativeBGParams()
                pipe.settings.nativeBG.manual = manual
            }
        } header: {
            Text(LS("Model"))
        } footer: {
            Text(LS("Built in: no other program needed. Samples on empty sky are measured with stars rejected, a smooth surface is fitted through them and removed."))
        }
        .disabled(!pipe.settings.backgroundEnabled)
    }

    private var graxpertCorrectionPickerNative: some View {
        IPicker("Correction", selection: $pipe.settings.nativeBG.correction) {
            Text(LS("Subtraction")).tag("Subtraction")
            Text(LS("Division")).tag("Division")
        }
    }

    private var graxpertCorrectionPicker: some View {
        IPicker("Correction", selection: $pipe.settings.graxpertCorrection) {
            Text(LS("Subtraction")).tag("Subtraction")
            Text(LS("Division")).tag("Division")
        }
    }

    private var sampleFreeDegree: Binding<Double> {
        Binding(get: { Double(pipe.settings.graxpertSampleFree.degree) },
                set: { pipe.settings.graxpertSampleFree.degree = Int($0.rounded()) })
    }

    /// GraXpert 4's sample-free extraction: the same settings as in GraXpert's own panel.
    private var sampleFreeSettings: some View {
        Section {
            SliderRow(label: LS("Scale"), value: $pipe.settings.graxpertSampleFree.scale, range: 1...10, format: "%.1f")
            SliderRow(label: LS("Smoothness"), value: $pipe.settings.graxpertSampleFree.smoothness, range: 0...5, format: "%.2f")
            IToggle("Structure protection", isOn: $pipe.settings.graxpertSampleFree.protect)
            Group {
                SliderRow(label: LS("Protection threshold"), value: $pipe.settings.graxpertSampleFree.protectThreshold, range: 0...0.5, format: "%.3f")
                SliderRow(label: LS("Protection amount"), value: $pipe.settings.graxpertSampleFree.protectAmount, range: 0...1, format: "%.2f")
            }
            .disabled(!pipe.settings.graxpertSampleFree.protect)
            IToggle("Simplified model", isOn: $pipe.settings.graxpertSampleFree.simplified)
            SliderRow(label: LS("Polynomial degree"), value: sampleFreeDegree, range: 1...6, format: "%.0f")
                .disabled(!pipe.settings.graxpertSampleFree.simplified)
            IPicker("Down-sampling", selection: $pipe.settings.graxpertSampleFree.downsample) {
                Text(LS("None (1×)")).tag(1)
                Text("2×").tag(2)
                Text("4×").tag(4)
                Text("8×").tag(8)
            }
            graxpertCorrectionPicker
            Button(LS("Reset to GraXpert defaults")) { pipe.settings.graxpertSampleFree = GraxpertSampleFree() }
        } header: {
            Text(LS("GraXpert sample-free background extraction"))
        } footer: {
            Text(LS("Siril-style automatic background model: no sample points and no AI. Needs GraXpert 4.0 or newer. The background model is saved too."))
        }
        .disabled(!pipe.settings.backgroundEnabled)
    }

    /// Link lines and, when not linked, the line whose settings are shown (as in Stretch).
    @ViewBuilder private func toolLinkRows(_ stage: Stage) -> some View {
        if pipe.stacks.count > 1 {
            IToggle("Link lines", isOn: Binding<Bool>(get: { pipe.toolLinked(stage) },
                                                      set: { (v: Bool) in pipe.setToolLinked(stage, v) }))
            if !pipe.toolLinked(stage) {
                Picker(LS("Line"), selection: Binding<String>(get: { pipe.toolLine(stage) }, set: { (v: String) in
                    pipe.switchToolLine(stage, to: v)
                    if pipe.items(stage).contains(v) { pipe.selectedItem = v }
                })) {
                    ForEach(pipe.stacks, id: \.self) { (l: String) in Text(l).tag(l) }
                }
                .pickerStyle(.segmented)
                // the line chosen in the preview is the one whose settings are shown
                .onChange(of: pipe.selectedItem) { (v: String) in
                    if pipe.stacks.contains(v) { pipe.switchToolLine(stage, to: v) }
                }
            }
        }
    }

    private func toolFooter(_ stage: Stage) -> String {
        var t = LS("After running, switch Before / After above the preview.")
        if pipe.stacks.count > 1 {
            t += " " + (pipe.toolLinked(stage)
                ? LS("Linked: every line gets these settings.")
                : LS("Not linked: each line has its own settings, such as a gentler setting for a weak OIII line; pick the line above or in the preview. Turned off for a line, that line is passed on unchanged."))
        }
        return t
    }

    @ViewBuilder
    private var deconvolutionSettings: some View {
        Section {
            toolLinkRows(.deconvolution)
            IToggle("Run deconvolution", isOn: $pipe.settings.bxtEnabled)
            IPicker("Method", selection: $pipe.settings.deconvMethod) {
                ForEach(DeconvolutionMethod.allCases) { Text(LS($0.rawValue)).tag($0) }
            }
            ToolStatusLine(method: pipe.settings.deconvMethod.rawValue, path: deconvToolPath)
        } header: {
            Text(LS("Deconvolution"))
        } footer: {
            Text(toolFooter(.deconvolution))
        }
        switch pipe.settings.deconvMethod {
        case .bxt:
            RCEditor(key: "bxt", settings: $pipe.settings.bxt, extra: $pipe.settings.bxtArgs)
                .disabled(!pipe.settings.bxtEnabled)
        case .graxpert:
            Section {
                IPicker("Deconvolve", selection: $pipe.settings.graxpertDeconvMode) {
                    Text(LS("Stars, then nebula")).tag("both")
                    Text(LS("Stars only")).tag("deconv-stellar")
                    Text(LS("Nebula only")).tag("deconv-obj")
                }
                SliderRow(label: LS("Deconvolution strength"), value: $pipe.settings.graxpertDeconvStrength, range: 0...1, format: "%.2f")
                SliderRow(label: LS("Image FWHM (seeing)"), value: $pipe.settings.graxpertDeconvPSF, range: 0...14, format: "%.1f")
                Stepper(LS("Tiles at once: {0}", pipe.settings.graxpertBatch), value: $pipe.settings.graxpertBatch, in: 1...32)
                    .info(key: LS("Tiles at once"))
                IToggle("Use the graphics chip (GPU)", isOn: $pipe.settings.graxpertGPU)
            } header: {
                Text(LS("GraXpert AI deconvolution"))
            }
            .disabled(!pipe.settings.bxtEnabled)
        case .parallax:
            Section {
                IPicker("Parallax model", selection: $pipe.settings.parallaxModel) {
                    Text(LS("Parallax Nano (free)")).tag("parallax-nano")
                    Text(LS("Parallax (licensed)")).tag("parallax")
                }
                if pipe.settings.parallaxModel == "parallax" {
                    IPicker("Style", selection: $pipe.settings.parallaxFamily) {
                        Text(LS("Aesthetics")).tag("aesthetics")
                        Text(LS("Classic")).tag("classic")
                    }
                }
                IToggle("Star correction", isOn: $pipe.settings.parallaxCorrection)
                IToggle("Star reduction", isOn: $pipe.settings.parallaxReduction)
                if pipe.settings.parallaxReduction {
                    SliderRow(label: LS("Reduction level"), value: $pipe.settings.parallaxReductionLevel, range: 0...10, format: "%.0f")
                }
                IToggle("Deblur", isOn: $pipe.settings.parallaxDeblur)
                if pipe.settings.parallaxDeblur {
                    SliderRow(label: LS("Deblur strength"), value: $pipe.settings.parallaxDeblurStrength, range: 0...1, format: "%.2f")
                }
            } header: {
                Text(LS("SyQon Parallax"))
            } footer: {
                Text(LS("Runs through SyQon Studio (sign in there once). The stages run in this order: correction, reduction, deblur; at least one must be on."))
            }
            .disabled(!pipe.settings.bxtEnabled)
        }
    }

    /// Narrowband lines that can have their own stretch.
    private var stretchLines: [String] {
        pipe.narrowLines.map(\.rawValue).filter { !(pipe.hasBroadband && ["R", "G", "B"].contains($0)) }
    }

    /// Settings per line: the lines are not linked and there is more than one.
    private var perLineStretch: Bool {
        !pipe.settings.stretch.linkLines && stretchLines.count > 1
    }

    /// The line being edited: the chosen one, else the one in the preview, else the first.
    private var editedLine: String {
        let lines = stretchLines
        if lines.contains(stretchLine) { return stretchLine }
        if lines.contains(pipe.selectedItem) { return pipe.selectedItem }
        return lines.first ?? ""
    }

    private var stretchBinding: Binding<Stretch.Params> {
        Binding<Stretch.Params>(
            get: { () -> Stretch.Params in
                perLineStretch ? pipe.stretchParams(for: editedLine) : pipe.settings.stretch
            },
            set: { (v: Stretch.Params) in
                if perLineStretch {
                    var p = v
                    p.linkLines = false
                    pipe.settings.lineStretch[editedLine] = p
                } else {
                    var p = v
                    // the line mode and the core compression are set apart from these settings
                    p.linkLines = pipe.settings.stretch.linkLines
                    p.matchLines = pipe.settings.stretch.matchLines
                    p.compressCores = pipe.settings.stretch.compressCores
                    p.coreStrength = pipe.settings.stretch.coreStrength
                    pipe.settings.stretch = p
                }
            })
    }

    private var stretchLinePicker: some View {
        Picker(LS("Line"), selection: Binding<String>(get: { editedLine }, set: { (v: String) in
            stretchLine = v
            if pipe.items(.stretch).contains(v) { pipe.selectedItem = v }
        })) {
            ForEach(stretchLines, id: \.self) { (l: String) in Text(l).tag(l) }
        }
        .pickerStyle(.segmented)
    }

    private var stretchFooter: String {
        var t = "Automatic: the black point, the background level (from the line's signal-to-noise) and protection of bright nebulosity are worked out from the data; the log says what was chosen. Turn on “Live stretch” above the preview to see it before running."
        if pipe.hasBroadband { t += " R, G and B always share one curve, so the colours stay natural." }
        if stretchLines.count > 1 {
            let st = pipe.settings.stretch
            t += !st.linkLines
                ? " Separate: each line has its own curve and its own settings; pick the line above."
                : st.matchLines
                    ? " Matched: each line is fitted to the strongest one first (LinearFit; the log gives the factors), then one curve for all, each line with its own black point."
                    : " Linked: one curve for all lines, so their ratios stay as recorded (a weak line such as OIII stays dark); each line keeps its own black point, so a line whose sky lies lower is not cut off."
        }
        return t
    }

    @ViewBuilder private var stretchSettings: some View {
        if pipe.colourWorkflow {
            hyperMetricSettings
        } else {
            adaptiveStretchSettings
        }
    }

    /// Broadband colour: VeraLux HyperMetric Stretch (as in Siril).
    @ViewBuilder private var hyperMetricSettings: some View {
        let st = $pipe.settings.stretch
        let sci = st.wrappedValue.scientific
        Section {
            Picker(LS("Mode"), selection: st.scientific) {
                Text(LS("Ready-to-use")).tag(false)
                Text(LS("Scientific")).tag(true)
            }
            .pickerStyle(.segmented)
            .info(LS("As in VeraLux HyperMetric Stretch.\n\nReady-to-use: after the stretch, the result is expanded for an export-ready look: the sky floor (median − 2.7 σ) goes near black, the brightest 1 % to 0.98, a midtones curve puts the sky at the target background and a soft clip rounds off the top. One Colour strategy slider sets the colour look.\n\nScientific: the pure stretch for measurements, mosaics or further processing elsewhere: no output expansion; Colour convergence, Colour grip, Shadow convergence and Linear expansion are set by hand."))
            CompactPicker("Sensor profile", selection: st.lumWeights, options: LumWeights.allCases,
                          short: { (w: LumWeights) in w.short }, full: { (w: LumWeights) in LS(w.rawValue) },
                          info: LS("How red, green and blue are weighed into the brightness that is stretched: VeraLux's profiles. Rec. 709 is the standard for colour-calibrated data; the camera profiles follow each sensor's response; Narrowband HOO (Hα in red, OIII in green and blue) and SHO are for narrowband colour images. It changes how bright each colour ends up, not the colours themselves."))
            if st.wrappedValue.lumWeights == .custom {
                customWeightRow(st)
            }
        } header: {
            Text(LS("HyperMetric stretch"))
        }
        Section {
            SliderRow(label: LS("Target background"), value: st.hmsTargetBackground, range: 0.05...0.5, format: "%.2f",
                      info: LS("Where the sky ends up (VeraLux's Target Bg, default 0.20). Log D is worked out from it; in Ready-to-use the final midtones curve also brings the sky exactly there."))
            if !sci {
                IToggle("Automatic Log D", isOn: st.autoLogD,
                        info: LS("Works out Log D from the target background on every run, as VeraLux's Calculate button does. Off: Log D is set by hand below."))
            }
            if !sci && st.wrappedValue.autoLogD {
                Text(LS("Log D is worked out on every run; the log shows the value used."))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                SliderRow(label: LS("Log D"), value: st.logD, range: 0...7, format: "%.2f",
                          info: LS("The stretch strength: the hyperbolic curve asinh(D·x + b) uses D = 10^LogD. Higher lifts the faint parts more."))
            }
            if sci {
                HStack {
                    Spacer()
                    Button(LS("Auto-calculate Log D")) { autoCalcLogD() }
                        .controlSize(.small)
                        .help(LS("Sets Log D from the image so the sky lands at the target background"))
                }
            }
            SliderRow(label: LS("Protect b"), value: st.protectB, range: 0.1...15, format: "%.1f",
                      info: LS("The hyperbolic curve's b (default 6): higher keeps more contrast in the bright parts (a galaxy or nebula core) and stretches them less; lower stretches them more."))
            if sci {
                SliderRow(label: LS("Colour convergence"), value: st.colorConvergence, range: 1...10, format: "%.1f",
                          info: LS("How bright pixels converge to white: each pixel keeps its colour ratios, mixed towards white by its stretched brightness to this power. Higher keeps colour further up into the highlights; lower whitens bright stars and cores sooner. Default 3.5."))
                SliderRow(label: LS("Colour grip"), value: st.colorGrip, range: 0...1, format: "%.2f",
                          info: LS("1: colour from the pixel's ratios alone (vector). Lower blends towards stretching each channel on its own: softer, paler stars."))
                SliderRow(label: LS("Shadow convergence"), value: st.shadowConvergence, range: 0...3, format: "%.2f",
                          info: LS("Blends the faintest parts towards a stretch per channel, which calms colour noise in the darkest background. 0 = off."))
                SliderRow(label: LS("Linear expansion"), value: st.hmsExpansion, range: 0...1, format: "%.2f",
                          info: LS("Spreads the stretched brightness so its darkest 0.001 % and brightest 0.001 % (or the true maximum of a real bright object) fill the range: 0 = none, 1 = fully."))
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    SliderRow(label: LS("Colour strategy"), value: st.colorStrategy, range: -1...1, format: "%+.2f",
                              info: LS("One slider for the colour look (VeraLux's, here −1…+1 for −100…+100). 0: balanced, pure vector colour. Towards −1: shadow convergence rises (up to 3), calming colour noise in the faintest parts. Towards +1: colour grip falls (to 0.4), blending towards a stretch per channel for softer, paler highlights and stars."))
                    let v = st.wrappedValue.colorStrategy
                    Text(v < -0.005 ? String(format: LS("Smoother shadows (shadow convergence %.2f)"), abs(v) * 3)
                         : v > 0.005 ? String(format: LS("Softer highlights (colour grip %.2f)"), 1 - v * 0.6)
                         : LS("Balanced (pure vector)"))
                        .font(.caption).italic().foregroundStyle(.secondary)
                }
            }
        } header: {
            Text(sci ? LS("Stretch engine (Scientific)") : LS("Stretch engine (Ready-to-use)"))
        }
        // Scientific: moving the target background recalculates Log D (a moment after it stops moving)
        .onChange(of: st.wrappedValue.hmsTargetBackground) { (_: Double) in
            guard pipe.settings.stretch.scientific else { return }
            logDTask?.cancel()
            logDTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 300_000_000)
                if Task.isCancelled { return }
                autoCalcLogD(quiet: true)
            }
        }
        Section {
            IToggle("Adaptive anchor", isOn: st.autoBlack,
                    info: LS("The black point (anchor), one for all channels so the colour balance stays as calibrated. On: from the brightness histogram, where it rises to 6 % of its peak on the dark side. Off: the 0.5 % point of the darkest channel (statistical)."))
            SliderRow(label: LS("Background contrast"), value: st.bgContrast, range: 0...1, format: "%.2f",
                      info: LS("Nebulist addition, not part of VeraLux. Extra contrast right at the sky level: the curve is made steepest exactly where the sky lies, so faint glow just above it and dark dust just below it are pulled apart. Brings out large dark nebulae and faint dust (IFN) that barely lift from the black background, while stars and bright nebula barely change; black stays black. 0 = off. Strong settings also raise the background noise, so use it on well noise-reduced data."))
            if !sci {
                IPicker("Green cast removal", selection: $pipe.settings.greenRemoval,
                        info: LS("Nebulist addition, not part of VeraLux. Removes a green tint (SCNR, average neutral: green is held to the average of red and blue) on the linear image, before the stretch. Automatic only removes a cast that is really there (the log says what was found). Always: whatever the image. Off: leave green alone, as VeraLux does.")) {
                    ForEach(GreenRemoval.allCases) { (g: GreenRemoval) in Text(LS(g.rawValue)).tag(g) }
                }
            }
            if pipe.haRGB {
                SliderRow(label: LS("Hα strength"), value: $pipe.settings.haStrength, range: 0...6, format: "%.1f",
                          info: LS("How much of the pure Hα (starlight removed) is added to red, as a multiple of the Hα the red channel recorded itself: 0 adds nothing, 1 doubles it, 2 (default) triples it with the Hα stack's cleaner signal. Higher brings out faint red nebulosity more strongly; too high makes it look unnaturally red."))
            }
            Button(LS("Reset to defaults")) { pipe.settings.stretch = Stretch.Params() }
        } header: {
            Text(LS("Anchor and extras"))
        } footer: {
            Text(LS("VeraLux HyperMetric Stretch by Riccardo Paterniti (GPL-3.0), reimplemented step by step after its engine v1.5, so the result matches Siril's script with the same settings. The log lists the anchor, Log D, background and scaling used. Turn on “Live stretch” above the preview to see it before running."))
        }
    }

    private func customWeightRow(_ st: Binding<Stretch.Params>) -> some View {
        HStack {
            Text("R, G, B")
            Spacer()
            ForEach(0..<3, id: \.self) { (k: Int) in
                TextField("", value: Binding<Double>(
                    get: { st.wrappedValue.customWeights.count == 3 ? st.wrappedValue.customWeights[k] : 0 },
                    set: { (v: Double) in
                        var w = st.wrappedValue.customWeights
                        if w.count != 3 { w = [0.2126, 0.7152, 0.0722] }
                        w[k] = max(0, v)
                        st.wrappedValue.customWeights = w
                    }), format: .number.precision(.fractionLength(3)))
                    .frame(width: 56)
                    .multilineTextAlignment(.trailing)
            }
        }
    }

    /// Scientific: Log D from the image (its noise-reduced preview) so the sky lands at the target background.
    private func autoCalcLogD(quiet: Bool = false) {
        let params = pipe.settings.stretch
        Task { @MainActor in
            guard let img = await pipe.previewImage(.denoise, "RGB") else {
                pipe.addLog("Auto-calculate Log D: run the steps up to Noise reduction first.")
                return
            }
            let st = pipe.settings
            let ha: AstroImage? = pipe.haRGB ? await pipe.previewImage(.denoise, "H") : nil
            let linear = await Task.detached { () -> AstroImage in Pipeline.colourLinear(img, ha: ha, settings: st).0 }.value
            let v = await Task.detached { () -> Double in HyperMetric.autoLogD(linear, params: params) }.value
            pipe.settings.stretch.logD = (v * 100).rounded() / 100
            if !quiet {
                pipe.addLog(String(format: "Auto-calculated Log D: %.2f (sky at the target background %.2f).", v, params.hmsTargetBackground))
            }
        }
    }

    @ViewBuilder private var adaptiveStretchSettings: some View {
        let st = stretchBinding
        Section {
            if stretchLines.count > 1 {
                IPicker("Lines", selection: Binding<String>(get: {
                    let s = pipe.settings.stretch
                    return !s.linkLines ? "separate" : (s.matchLines ? "matched" : "linked")
                }, set: { (v: String) in
                    pipe.settings.stretch.linkLines = v != "separate"
                    pipe.settings.stretch.matchLines = v == "matched"
                }), info: LS("Linked: one curve for all lines, so their ratios stay as recorded (a weak OIII stays dark). Matched: first each line is fitted to the strongest one (Hα), as PixInsight's LinearFit does, then one curve for all, so OIII and SII arrive at a comparable level as measured; a weak line is lifted at most until it is twice as noisy as Hα. Separate: each line its own curve and settings.")) {
                    Text(LS("Linked")).tag("linked")
                    Text(LS("Matched (LinearFit)")).tag("matched")
                    Text(LS("Separate")).tag("separate")
                }
            }
            if perLineStretch {
                stretchLinePicker
            }
            IToggle("Automatic background", isOn: st.autoBackground)
            SliderRow(label: LS("Target background"), value: st.targetBackground, range: 0.02...0.5, format: "%.3f")
                .disabled(st.wrappedValue.autoBackground)
            IToggle("Automatic black point", isOn: st.autoBlack)
            SliderRow(label: LS("Shadows clipping (σ)"), value: st.shadowsClipping, range: -6...0, format: "%.2f")
                .disabled(st.wrappedValue.autoBlack)
            IToggle("Protect bright areas", isOn: st.protectHighlights)
            SliderRow(label: LS("Highlight ceiling"), value: st.ceiling, range: 0.6...0.98, format: "%.2f")
                .disabled(!st.wrappedValue.protectHighlights)
            SliderRow(label: LS("Background contrast"), value: st.bgContrast, range: 0...1, format: "%.2f",
                      info: LS("Extra contrast right at the sky level: the curve is made steepest exactly where the sky lies, so faint glow just above it and dark dust just below it are pulled apart. Brings out large dark nebulae and faint dust (IFN) that barely lift from the black background, while stars and bright nebula barely change; black stays black. Works on the sky level the stretch has set. 0 = off. Strong settings also raise the background noise, so use it on well noise-reduced data."))
            Button(perLineStretch ? LS("Reset {0} to defaults", editedLine) : LS("Reset to defaults")) {
                st.wrappedValue = Stretch.Params()
            }
        } header: {
            Text(perLineStretch ? LS("Adaptive stretch: {0}", editedLine) : LS("Adaptive stretch"))
        } footer: {
            Text(stretchFooter)
        }
        Section {
            IToggle("Compress bright cores", isOn: $pipe.settings.stretch.compressCores,
                    info: LS("After the stretch, large bright areas are brought down (where the large-scale brightness is above 0.55), so a burnt-out core gets room while its fine detail stays. The same setting for every line keeps their ratios. Only for targets with a very bright core (M42, Lagoon, Eta Carinae…); on most nebulae it only flattens the image. Strong settings can leave a dark rim around a bright core."))
            SliderRow(label: LS("Strength"), value: $pipe.settings.stretch.coreStrength, range: 0...1, format: "%.2f")
                .disabled(!pipe.settings.stretch.compressCores)
        } header: {
            Text(LS("Bright cores"))
        }
        // the settings follow the line shown in the preview
        .onAppear { if stretchLines.contains(pipe.selectedItem) { stretchLine = pipe.selectedItem } }
        .onChange(of: pipe.selectedItem) { (v: String) in
            if stretchLines.contains(v) { stretchLine = v }
        }
    }

    @ViewBuilder
    private var denoiseSettings: some View {
        Section {
            toolLinkRows(.denoise)
            IToggle("Run noise reduction", isOn: $pipe.settings.nxtEnabled)
            IPicker("Method", selection: $pipe.settings.denoiseMethod) {
                ForEach(DenoiseMethod.allCases) { Text(LS($0.rawValue)).tag($0) }
            }
            ToolStatusLine(method: pipe.settings.denoiseMethod.rawValue, path: denoiseToolPath)
        } header: {
            Text(LS("Noise reduction"))
        } footer: {
            Text(toolFooter(.denoise))
        }
        switch pipe.settings.denoiseMethod {
        case .nxt:
            RCEditor(key: "nxt", settings: $pipe.settings.nxt, extra: $pipe.settings.nxtArgs)
                .disabled(!pipe.settings.nxtEnabled)
        case .graxpert:
            Section {
                SliderRow(label: LS("Denoise strength"), value: $pipe.settings.graxpertDenoiseStrength, range: 0...1, format: "%.2f")
                Stepper(LS("Tiles at once: {0}", pipe.settings.graxpertBatch), value: $pipe.settings.graxpertBatch, in: 1...32)
                    .info(key: LS("Tiles at once"))
                IToggle("Use the graphics chip (GPU)", isOn: $pipe.settings.graxpertGPU)
            } header: {
                Text(LS("GraXpert AI denoising"))
            }
            .disabled(!pipe.settings.nxtEnabled)
        case .prism:
            Section {
                IPicker("Prism model", selection: $pipe.settings.prismModel) {
                    Text(LS("Essential")).tag("prism-essential")
                    Text(LS("Deep Advanced")).tag("prism-advanced")
                    Text(LS("Deep Ultra")).tag("prism-ultra")
                    Text(LS("Deep Max")).tag("prism-max")
                }
                SliderRow(label: LS("Application"), value: $pipe.settings.prismApplication, range: 0...1, format: "%.2f")
            } header: {
                Text(LS("SyQon Prism"))
            } footer: {
                Text(LS("Runs through SyQon Studio (sign in there once). Advanced, Ultra and Max need a DeepPrism licence."))
            }
            .disabled(!pipe.settings.nxtEnabled)
        }
    }

    @ViewBuilder
    private var starRemovalSettings: some View {
        Section {
            IPicker("Method", selection: $pipe.settings.starMethod) {
                ForEach(StarMethod.allCases) { Text(LS($0.rawValue)).tag($0) }
            }
            if pipe.settings.starMethod != .keep {
                ToolStatusLine(method: pipe.settings.starMethod.rawValue, path: starToolPath)
            }
            switch pipe.settings.starMethod {
            case .starNet:
                Stepper(LS("Stride: {0}", pipe.settings.starnetStride), value: $pipe.settings.starnetStride, in: 64...512, step: 64)
                    .info(key: "Stride")
                IToggle("2× upsampling (tight stars)", isOn: $pipe.settings.starnetUpsample)
                    .disabled(!Tools.starnetUsesFlags(pipe.settings.tools.starnet))
            case .axiom:
                IPicker("Axiom model", selection: $pipe.settings.axiomModel) {
                    Text(LS("Axiom Mini (free)")).tag("axiom-mini")
                    Text(LS("Axiom V4 (licensed)")).tag("axiom")
                }
            case .syqon:
                IPicker("Device", selection: $pipe.settings.syqonDevice) {
                    Text(LS("GPU (Metal)")).tag("GPU")
                    Text(LS("Auto")).tag("Auto")
                    Text("CPU").tag("CPU")
                }
            default:
                EmptyView()
            }
        } header: {
            Text(LS("Star removal"))
        } footer: {
            Text(starRemovalNote)
        }
        if pipe.settings.starMethod == .starX {
            RCEditor(key: "sxt", settings: $pipe.settings.sxt, extra: $pipe.settings.sxtArgs)
        }
    }

    private var deconvToolPath: String {
        switch pipe.settings.deconvMethod {
        case .bxt: return pipe.settings.tools.rcAstro
        case .graxpert: return pipe.settings.tools.graxpert
        case .parallax: return pipe.settings.tools.syqonStudio
        }
    }

    private var denoiseToolPath: String {
        switch pipe.settings.denoiseMethod {
        case .nxt: return pipe.settings.tools.rcAstro
        case .graxpert: return pipe.settings.tools.graxpert
        case .prism: return pipe.settings.tools.syqonStudio
        }
    }

    private var starToolPath: String {
        switch pipe.settings.starMethod {
        case .starX, .keep: return pipe.settings.tools.rcAstro
        case .starNet: return pipe.settings.tools.starnet
        case .axiom: return pipe.settings.tools.syqonStudio
        case .syqon: return pipe.settings.tools.syqon
        }
    }

    private var starRemovalNote: String {
        switch pipe.settings.starMethod {
        case .keep: return LS("The stars stay in the image; step 12 (Star composer) then has no separate stars layer to work with.")
        case .starX: return LS("Runs on the stretched stacks. A stars-only image (stretched − starless) is saved for adding stars back later.")
        case .starNet: return Tools.starnetUsesFlags(pipe.settings.tools.starnet)
            ? LS("StarNet2 runs on the stretched stacks and also writes its own stars layer (unscreen), which keeps star cores on nebulosity.")
            : LS("The older StarNet++ v2 runs on the stretched stacks; the stars layer is stretched − starless. The current StarNet2 can also write its own stars layer.")
        case .axiom: return LS("Runs through SyQon Studio (sign in there once) on the stretched stacks and writes its own stars-only layer.")
        case .syqon: return LS("The older SyQon Starless app runs through its command line. Open it once and sign in, or the command line refuses to run. A stars-only image is saved too.")
        }
    }

    @ViewBuilder
    private var stageSettings: some View {
        switch pipe.selectedStage {
        case .processing, .starComposer, .signature, .social:
            EmptyView()
        case .input:
            Section {
                if let sz = pipe.inputSize {
                    LabeledContent(LS("Size"), value: "\(Int(sz.width)) × \(Int(sz.height))")
                }
                LabeledContent(LS("Lines")) {
                    Text(pipe.lines.isEmpty ? "–" : pipe.lines.map(\.name).joined(separator: ", "))
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
                LabeledContent(LS("Result"), value: pipe.paletteName)
            } header: {
                HStack(spacing: 4) {
                    Text(LS("Stacks"))
                    InfoButton(text: SourcesList.explanation)
                }
            }
            SensorTiltSection()
            Section {
                IToggle("Align the stacks on their stars", isOn: $pipe.settings.alignInputs)
                LabeledContent(LS("Linear data")) {
                    Text(pipe.linearityNote ?? LS("Checked when this step runs"))
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(pipe.inputStretched ? Color.orange : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .info(key: LS("Linear data"))
                // only an override for data wrongly taken as stretched
                if pipe.inputStretched || pipe.settings.forceLinear {
                    IToggle("Treat as linear", isOn: $pipe.settings.forceLinear)
                }
                if pipe.inputStretched {
                    Text(LS("The input looks stretched, so the linear steps (background, deconvolution, noise reduction, stretch) are skipped. Turn on “Treat as linear” if it is linear after all, and run this step again."))
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text(LS("Checks"))
            } footer: {
                Text(LS("Stacks from different files are aligned to the Hα stack (or the first) on their stars, as misaligned lines give coloured fringes on every star. Stacks that already line up (Draco's SO and HO) are left untouched."))
            }
        case .crop:
            let single = pipe.activeSources.count <= 1
            Section {
                IToggle("Crop the stacking edges", isOn: $pipe.settings.cropEnabled)
                LabeledContent(LS("Stacks"), value: single ? LS("One stack") : LS("{0} stacks", pipe.activeSources.count))
                Stepper(LS("Detection margin: {0} px", pipe.settings.cropMargin), value: $pipe.settings.cropMargin, in: 0...100, step: 2)
                    .info(key: LS("Detection margin"))
                    .disabled(!pipe.settings.cropEnabled)
                Button(single ? LS("Detect edges")
                       : pipe.settings.cropSource == .both ? LS("Detect edges from all stacks")
                       : LS("Detect edges from the {0}", LS(pipe.settings.cropSource.rawValue).lowercased())) { pipe.runDetectCrop() }
                    .disabled(!pipe.inputsReady || pipe.running || pipe.detectingCrop)
                LabeledContent(LS("Crop mode"), value: pipe.settings.cropAutomatic ? LS("Automatic") : LS("Manual"))
                PixelField(label: LS("Left"), value: cropInset(\.left)).disabled(!pipe.settings.cropEnabled)
                PixelField(label: LS("Top"), value: cropInset(\.top)).disabled(!pipe.settings.cropEnabled)
                PixelField(label: LS("Right"), value: cropInset(\.right)).disabled(!pipe.settings.cropEnabled)
                PixelField(label: LS("Bottom"), value: cropInset(\.bottom)).disabled(!pipe.settings.cropEnabled)
                IPicker("Shape", selection: Binding(get: { pipe.settings.cropAspect }, set: { setCropAspect($0) })) {
                    ForEach(CropAspect.allCases) { Text($0.title).tag($0) }
                }
                .disabled(!pipe.settings.cropEnabled)
            } header: {
                Text(LS("DynamicCrop"))
            } footer: {
                Text(LS("The same crop is applied to every stack. Drag a handle to resize the edges independently, or drag inside the frame to move it. Detect edges switches back to automatic cropping. Shape applies an aspect-ratio preset."))
            }
            Section {
                IPicker("Detect from", selection: $pipe.settings.cropSource) {
                    ForEach(CropSource.allCases) { Text(LS($0.rawValue)).tag($0) }
                }
            } header: {
                Text(LS("Several stacks"))
            } footer: {
                Text(single ? LS("Only used with several stacks.")
                     : LS("All stacks: the crop covers the ragged edges of every stack together, as their dithering differs."))
            }
            .disabled(!pipe.settings.cropEnabled || single)
            Section {
                IToggle("Find low-overlap band by noise", isOn: $pipe.settings.cropNoiseProfile)
                IToggle("Also check each colour channel", isOn: $pipe.settings.cropCheckChannels)
                    .disabled(!pipe.settings.cropNoiseProfile)
                SliderRow(label: LS("Min. frame coverage (%)"), value: $pipe.settings.cropMinCoverage, range: 30...95, format: "%.0f")
                    .disabled(!pipe.settings.cropNoiseProfile)
                Stepper(LS("Search depth: {0} px", pipe.settings.cropSearchDepth), value: $pipe.settings.cropSearchDepth, in: 100...1000, step: 50)
                    .info(key: LS("Search depth"))
                    .disabled(!pipe.settings.cropNoiseProfile)
            } header: {
                Text(LS("Single-stack detection"))
            } footer: {
                Text(single
                     ? LS("With one stack there is no second dithering pattern to compare with, so the borders are also searched for the band where fewer frames overlap: it is noisier for its brightness (noise grows as 1/√frames). Rows and columns stacked from fewer than the minimum share of frames are cropped; a higher minimum crops more. Checking each channel is stricter but less reliable, as single channels are noisier.")
                     : LS("Only used with one stack."))
            }
            .disabled(!pipe.settings.cropEnabled || !single)
        case .extract where pipe.monoLinesOnly:
            notNeededSection(LS("Generate S, H, O"), LS("Each line has its own mono stack, so every stack already is its line: there is nothing to take out of a colour stack and nothing to merge. This step passes them on unchanged. It is used again when a colour stack is added, or a second stack of the same line (for example Hα from two nights, which is then matched and merged by noise)."))
        case .extract where pipe.notApplicable(.extract):
            notNeededSection(LS("Generate S, H, O"), LS("A broadband colour stack is already one colour image with red, green and blue light: there are no lines to separate. This step passes it on unchanged, and every later step works on the colour image as a whole, as GraXpert, BlurXTerminator, NoiseXTerminator and StarXTerminator are made for colour images."))
        case .extract where pipe.hasBroadband && pipe.narrowLines == [.H]:
            haRGBSection
            if !pipe.haRGB { extractSettings }
        case .extract where pipe.broadbandOnly:
            notNeededSection(LS("Merge the colour stacks"), LS("Several broadband stacks: their red, green and blue channels are matched and merged (weighted by their noise) into one colour image. There are no settings."))
        case .extract:
            extractSettings
        case .background:
            backgroundSettings
        case .colour where !pipe.colourWorkflow && !pipe.activeSources.isEmpty:
            notNeededSection(LS("Colour calibration"), LS("Not needed for narrowband data: its colours come from the palette (SHO, HOO…), not from the light's true colour, so there is nothing to calibrate. The stars, which do have true colours, are calibrated against Gaia in the Star composer. This step passes the lines on unchanged. It is used when a broadband colour stack is the image (RGB, or RGB with Hα)."))
        case .colour:
            colourCalibrationSection
        case .deconvolution:
            deconvolutionSettings
        case .denoise:
            denoiseSettings
        case .stretch:
            stretchSettings
        case .starRemoval:
            starRemovalSettings
        case .combine where pipe.colourWorkflow:
            notNeededSection(LS("LRGB combination"), LS("Not needed: a broadband stack is a colour image from the start, so there are no lines to combine into a palette. This step saves the starless colour image as the final FIT (“<name>_final.fits”) unchanged."))
        case .combine:
            Section {
                IToggle("Use H as luminance (L = H)", isOn: $pipe.settings.lrgb.useLuminance)
                IToggle("Chrominance noise reduction", isOn: $pipe.settings.lrgb.chrominanceNoiseReduction)
                if pipe.settings.lrgb.chrominanceNoiseReduction {
                    SliderRow(label: LS("Strength (blur σ)"), value: $pipe.settings.lrgb.chromaSigma, range: 0.5...5, format: "%.1f")
                }
                IPicker("Bright colours", selection: $pipe.settings.lrgb.protection) {
                    ForEach(ColorProtection.allCases) { Text(LS($0.rawValue)).tag($0) }
                }
                .help(pipe.settings.lrgb.protection.help)
                SliderRow(label: LS("Shoulder knee"), value: $pipe.settings.lrgb.knee, range: 0.5...0.98, format: "%.2f")
                    .disabled(pipe.settings.lrgb.protection != .colour && pipe.settings.lrgb.protection != .soft)
                ITextField("Output name", text: $pipe.settings.outputName)
                if let f = pipe.finalFile {
                    LabeledContent(LS("Final FIT"), value: f.lastPathComponent)
                    Button(LS("Show in Finder")) { pipe.revealFinal() }
                }
                Button(LS("Show work folder")) { pipe.revealWork() }
                    .disabled(pipe.workDir == nil)
                Button {
                    pipe.selectedStage = .processing
                    Task { await proc.loadCombined(from: pipe) }
                } label: {
                    Label(LS("Open in Processing"), systemImage: "arrow.right.circle")
                }
                .disabled(pipe.output(.combine, "SHO") == nil)
            } header: {
                Text(LS("LRGB combination"))
            } footer: {
                Text(pipe.combineMappingText + LS(" The result is saved as a 32-bit FITS: “<name>_final.fits”."))
            }
        }
    }
}

struct SliderRow: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let format: String
    var info: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label)
                if let t = info ?? HelpTexts.lookup(label) { InfoButton(text: t) }
                Spacer()
                Text(String(format: format, value)).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: $value, in: range)
        }
    }
}

struct PixelField: View {
    let label: String
    @Binding var value: Int

    var body: some View {
        HStack {
            Text(label)
            if let t = HelpTexts.lookup(label) { InfoButton(text: t) }
            Spacer()
            TextField("", value: $value, format: .number.grouping(.never))
                .frame(width: 70)
                .multilineTextAlignment(.trailing)
            Stepper("", value: $value, in: 0...5000).labelsHidden()
            Text("px").foregroundStyle(.secondary)
        }
    }
}

struct ToolPathsSection: View {
    @EnvironmentObject var pipe: Pipeline

    var body: some View {
        Section(LS("Tools")) {
            PathRow(label: LS("GraXpert"), path: $pipe.settings.tools.graxpert)
            PathRow(label: LS("rc-astro (BlurX, NoiseX, StarX)"), path: $pipe.settings.tools.rcAstro)
            PathRow(label: LS("SyQon Starless"), path: $pipe.settings.tools.syqon)
            PathRow(label: LS("SyQon Studio"), path: $pipe.settings.tools.syqonStudio)
            PathRow(label: LS("StarNet2"), path: $pipe.settings.tools.starnet)
        }
    }
}

struct PathRow: View {
    let label: String
    @Binding var path: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label).font(.caption)
                if let t = HelpTexts.lookup(label) { InfoButton(text: t) }
                Spacer()
                let ok = FileManager.default.isExecutableFile(atPath: path)
                Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(ok ? .green : .orange)
                    .help(ok ? LS("Found") : LS("Not found at this path"))
            }
            TextField("", text: $path)
                .font(.system(.caption, design: .monospaced))
        }
    }
}


// MARK: - RC-Astro option editor (built from `rc-astro <product> --json`)

struct RCEditor: View {
    @EnvironmentObject var pipe: Pipeline
    let key: String
    @Binding var settings: RCSettings
    @Binding var extra: String

    var body: some View {
        if let product = pipe.rcProducts[key] {
            if product.licenseValid == false {
                Section {
                    Text(LS("{0} is not licensed on this Mac. {1}", product.displayName, product.licenseText))
                        .foregroundStyle(.orange)
                }
            }
            ForEach(product.layout) { group in
                if RCLogic.isVisible(group.visibleIf, product: product, settings: settings) {
                    Section {
                        ForEach(group.modes, id: \.self) { name in
                            if let mode = product.mode(name) {
                                Toggle(mode.label, isOn: Binding(
                                    get: { settings.mode == name },
                                    set: { settings.mode = $0 ? name : nil }))
                                    .info(mode.description.isEmpty ? nil : mode.description)
                            }
                        }
                        ForEach(group.params, id: \.self) { name in
                            if let p = product.param(name),
                               RCLogic.isVisible(p.visibleIf, product: product, settings: settings) {
                                RCParamRow(param: p, product: product, settings: $settings)
                            }
                        }
                    } header: {
                        Text(group.label)
                    } footer: {
                        if !group.description.isEmpty { Text(group.description) }
                    }
                }
            }
            Section {
                ITextField("Extra command-line options", text: $extra)
                Button(LS("Reset all to defaults")) {
                    settings = RCSettings()
                    extra = ""
                }
                let args = RCLogic.arguments(product: product, settings: settings) + Tools.splitArgs(extra)
                Text(args.isEmpty ? LS("Command line: defaults only") : LS("Command line: ") + args.joined(separator: " "))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            } footer: {
                Text("\(product.displayName)" + (product.mlVersion.isEmpty ? "" : ", AI version \(product.mlVersion)")
                     + LS(". Options are read from your installed rc-astro, so they always match its version."))
            }
        } else if let err = pipe.rcErrors[key] {
            Section {
                Text(err).foregroundStyle(.orange)
                Button(LS("Try again")) { Task { await pipe.loadRCProducts() } }
                ITextField("Extra command-line options", text: $extra)
            }
        } else {
            Section {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(LS("Reading options from rc-astro…")).foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct RCParamRow: View {
    let param: RCParameter
    let product: RCProduct
    @Binding var settings: RCSettings

    private var value: RCValue { RCLogic.value(param, product: product, settings: settings) }
    private var pinned: Bool { RCLogic.isPinned(param, product: product, settings: settings) }

    var body: some View {
        Group {
            switch param.type {
            case "bool":
                Toggle(param.label, isOn: Binding(
                    get: { value.bool },
                    set: { settings.values[param.name] = .bool($0) }))
            case "enum":
                Picker(param.label, selection: Binding(
                    get: { value.string },
                    set: { settings.values[param.name] = .string($0) })) {
                    ForEach(param.options, id: \.self) { Text($0.label).tag($0.value) }
                }
            default:
                numberRow
            }
        }
        .disabled(pinned)
        .info(param.description.isEmpty ? nil : param.description)
    }

    private var formatted: String {
        let v = value.number
        let text = param.type == "int" ? String(Int(v.rounded())) : String(format: "%.\(max(0, param.precision))f", v)
        return param.unit.isEmpty ? text : "\(text) \(param.unit)"
    }

    @ViewBuilder
    private var numberRow: some View {
        if let lo = param.min, let hi = param.max, hi > lo {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(param.label)
                    Spacer()
                    Text(formatted).monospacedDigit().foregroundStyle(.secondary)
                    if settings.values[param.name] != nil && !pinned {
                        Button {
                            settings.values[param.name] = nil
                        } label: {
                            Image(systemName: "arrow.counterclockwise")
                        }
                        .buttonStyle(.borderless)
                        .help(LS("Back to default"))
                    }
                }
                Slider(value: Binding(
                    get: { position(value.number, lo, hi) },
                    set: { settings.values[param.name] = .number(fromPosition($0, lo, hi)) }), in: 0...1)
            }
        } else {
            HStack {
                Text(param.label)
                Spacer()
                TextField("", value: Binding(
                    get: { value.number },
                    set: { settings.values[param.name] = .number(param.type == "int" ? $0.rounded() : $0) }),
                    format: .number)
                    .frame(width: 80)
                    .multilineTextAlignment(.trailing)
            }
        }
    }

    private var useLog: Bool { param.logarithmic && (param.min ?? 0) > 0 }

    private func position(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
        let c = min(max(v, lo), hi)
        if useLog { return log(c / lo) / log(hi / lo) }
        return (c - lo) / (hi - lo)
    }

    private func fromPosition(_ t: Double, _ lo: Double, _ hi: Double) -> Double {
        var v = useLog ? lo * pow(hi / lo, t) : lo + (hi - lo) * t
        if param.type == "int" {
            v = v.rounded()
        } else {
            let f = pow(10, Double(max(0, param.precision)))
            v = (v * f).rounded() / f
        }
        return min(max(v, lo), hi)
    }
}


/// Under a step's method: whether its program is installed, with a way to set it up (same setup as in
/// Settings → External tools).
struct ToolStatusLine: View {
    let method: String
    let path: String

    var body: some View {
        let found = FileManager.default.isExecutableFile(atPath: path)
        HStack(spacing: 6) {
            Image(systemName: found ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(found ? .green : .orange)
            Text(found ? LS("{0} is installed.", method) : LS("{0} is not set up yet.", method))
                .font(.caption)
                .foregroundStyle(found ? Color.secondary : Color.orange)
            Spacer()
            Button(found ? LS("Settings…") : LS("Set up…")) { openSettings(.tools) }
                .buttonStyle(.link)
                .font(.caption)
        }
    }
}


/// Paints the title bar strip above the sidebar with the window's title bar material (and its hairline),
/// where the sidebar still reaches up under the title bar.
struct TitlebarBackdrop: View {
    var body: some View {
        GeometryReader { g in
            VStack(spacing: 0) {
                if g.safeAreaInsets.top > 0 {
                    TitlebarMaterial().frame(height: g.safeAreaInsets.top)
                    Divider()
                }
                Spacer(minLength: 0)
            }
            .ignoresSafeArea(edges: .top)
        }
        .allowsHitTesting(false)
    }
}

private struct TitlebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .titlebar
        v.blendingMode = .withinWindow
        v.state = .followsWindowActiveState
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}


/// Keeps a visual effect view of the full-screen toolbar at the title bar material, blended within its window.
/// macOS sets its own values again when the toolbar slides down; watching the properties puts ours back at
/// once, in the same pass, so nothing is drawn with the other look (no flicker).
enum EvenEffect {
    private static var watched: [ObjectIdentifier: [NSKeyValueObservation]] = [:]

    static func fix(_ e: NSVisualEffectView) {
        if e.material != .titlebar { e.material = .titlebar }
        if e.blendingMode != .withinWindow { e.blendingMode = .withinWindow }
        if e.state != .followsWindowActiveState { e.state = .followsWindowActiveState }
    }

    static func watch(_ e: NSVisualEffectView) {
        let id = ObjectIdentifier(e)
        guard watched[id] == nil else { return }
        let again: (NSVisualEffectView) -> Void = { v in
            if Thread.isMainThread { fix(v) } else { DispatchQueue.main.async { fix(v) } }
        }
        watched[id] = [
            e.observe(\.material, options: [.new]) { v, _ in again(v) },
            e.observe(\.blendingMode, options: [.new]) { v, _ in again(v) },
            e.observe(\.state, options: [.new]) { v, _ in again(v) },
        ]
        // forget views that are gone (the toolbar window builds new ones now and then)
        if watched.count > 64 { watched = watched.filter { $0.key == id } }
    }
}
