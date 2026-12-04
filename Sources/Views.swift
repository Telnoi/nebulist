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

    var body: some View {
        workflow
            .alert(rerunTitle, isPresented: Binding(get: { pipe.rerunRequest != nil },
                                                    set: { if !$0 { pipe.rerunRequest = nil } })) {
                Button((pipe.rerunRequest?.later.isEmpty ?? true) ? "Process again" : "Process again and delete later results",
                       role: (pipe.rerunRequest?.later.isEmpty ?? true) ? nil : .destructive) {
                    let action = pipe.rerunRequest?.action
                    pipe.rerunRequest = nil
                    action?()
                }
                Button("Cancel", role: .cancel) { pipe.rerunRequest = nil }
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
        if r.steps.isEmpty { return "Later steps have results" }
        if r.steps.count == 1 { return "“\(r.steps[0])” has already been processed" }
        return "\(r.steps.count) steps have already been processed: " + r.steps.joined(separator: ", ")
    }

    private var rerunMessage: String {
        guard let r = pipe.rerunRequest else { return "" }
        var t = r.steps.isEmpty ? "" : "Its result will be replaced. "
        if !r.later.isEmpty {
            t += "This also deletes the results of the later workflow step\(r.later.count == 1 ? "" : "s"): "
                + r.later.joined(separator: ", ")
                + ". They are made from this step's result, so they must be processed again; their files in the work folder go to the Trash. Images you saved yourself are kept."
        }
        return t + "\n\nPress Process again to continue, or Cancel to keep everything."
    }

    private var workflow: some View {
        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 250, ideal: 280)
        } detail: {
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
                        PreviewPane()
                        Divider()
                        LogView().frame(height: 120)
                    }
                    Divider()
                    Inspector().frame(width: 320)
                }
            }
        }
    }
}

// MARK: - Sidebar

struct Sidebar: View {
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
                AutomationSection()
                Section("Stacks") {
                    FileRow(label: "Draco SHO file", url: pipe.combinedURL) {
                        pipe.inputMode = .combined
                        pipe.combinedURL = $0
                    }
                    IPicker("Workflow", selection: $pipe.hoOnly) {
                        Text("SHO").tag(false)
                        Text("HO only").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .help("SHO uses the SII + OIII and Hα + OIII stacks; HO only uses just the Hα + OIII stack (HOO palette)")
                    if !pipe.hoOnly {
                        DetectedLayerRow(label: "SO (SII + OIII)", layer: pipe.layers.first { $0.index == pipe.soLayer })
                    }
                    DetectedLayerRow(label: "HO (Hα + OIII)", layer: pipe.layers.first { $0.index == pipe.hoLayer })
                    if let m = pipe.layerMessage {
                        Text(m).font(.caption).foregroundStyle(.orange)
                    }
                    FolderRow(url: pipe.outputFolder) { pipe.outputFolder = $0 }
                }
                Section("Workflow") {
                    ForEach(Stage.allCases) { stage in
                        StageRow(stage: stage, state: rowState(stage))
                            .tag(stage)
                            .id(stage)
                    }
                }
            }
            .listStyle(.sidebar)
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                for p in providers {
                    _ = p.loadObject(ofClass: URL.self) { url, _ in
                        if let url { Task { @MainActor in pipe.assign(urls: [url]) } }
                    }
                }
                return true
            }
            // Keep the selected step, and the one after it, in view (Next step, automatic runs): scrolls only
            // as far as needed, and not at all when they are already visible.
            .onChange(of: pipe.selectedStage) { stage in
                let next = Stage(rawValue: stage.rawValue + 1)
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
                        Label("Cancel", systemImage: "stop.fill").frame(maxWidth: .infinity)
                    }
                } else {
                    Button {
                        pipe.confirmRerun(from: .input, through: auto.lastStage, alsoDone: laterDone) {
                            Task { await auto.run(pipe: pipe, proc: proc, comp: comp) }
                        }
                    } label: {
                        Label("Run steps 1–\(auto.lastStage.rawValue + 1)", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    .keyboardShortcut("r")
                    .buttonStyle(.borderedProminent)
                    .disabled(!pipe.canRun || auto.running)
                    .help("Runs every step up to the one chosen under Automatic processing, with the loaded recipe")
                    Button {
                        let stage = pipe.selectedStage
                        pipe.confirmRerun(from: stage, through: auto.lastStage, alsoDone: laterDone) {
                            Task { await auto.run(from: stage, pipe: pipe, proc: proc, comp: comp) }
                        }
                    } label: {
                        Label("Run from “\(pipe.selectedStage.title)”", systemImage: "forward.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!pipe.canRun || auto.running || !canRunFrom(pipe.selectedStage))
                }
                if pipe.finalFile != nil {
                    Button { pipe.revealFinal() } label: {
                        Label("Show final FIT in Finder", systemImage: "folder").frame(maxWidth: .infinity)
                    }
                }
            }
            .padding(10)
        }
    }
}

struct FileRow: View {
    let label: String
    let url: URL?
    let onPick: (URL) -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                Text(url?.lastPathComponent ?? "Not chosen")
                    .lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(url == nil ? .secondary : .primary)
            }
            Spacer()
            Button("Choose…") {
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

/// Read-only line showing which image of the Draco file is used for SO or HO.
struct DetectedLayerRow: View {
    let label: String
    let layer: DracoLayer?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label).font(.caption).foregroundStyle(.secondary)
                if let l = layer, l.role != nil {
                    Text("detected from header").font(.caption2).foregroundStyle(.green)
                }
            }
            if let l = layer {
                Text(l.label).font(.callout).lineLimit(1).truncationMode(.tail)
            } else {
                Text("Not found").font(.callout).foregroundStyle(.secondary)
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
                    Text("detected from header").font(.caption2).foregroundStyle(.green)
                }
            }
            Picker("", selection: $selection) {
                ForEach(layers) { l in Text(l.label).tag(Optional(l.index)) }
            }
            .labelsHidden()
        }
    }
}

struct FolderRow: View {
    let url: URL?
    let onPick: (URL) -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Output folder").font(.caption).foregroundStyle(.secondary)
                Text(url?.lastPathComponent ?? "Next to the input file")
                    .lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(url == nil ? .secondary : .primary)
            }
            Spacer()
            Button("Choose…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.canCreateDirectories = true
                if panel.runModal() == .OK, let u = panel.url { onPick(u) }
            }
            .controlSize(.small)
        }
    }
}

struct StageRow: View {
    let stage: Stage
    let state: StageState

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: stage.icon).frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(stage.rawValue + 1). \(stage.title)")
                Text(stage.tool).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            switch state {
            case .pending:
                EmptyView()
            case .running(let p):
                ProgressView(value: p).progressViewStyle(.circular).controlSize(.small)
            case .done:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .skipped:
                Image(systemName: "arrow.uturn.down.circle").foregroundStyle(.secondary)
            case .failed:
                Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
            }
        }
        .padding(.vertical, 2)
        .help(helpText)
    }

    private var helpText: String {
        if case .failed(let m) = state { return m }
        return stage.tool
    }
}

// MARK: - Preview

enum BackgroundView: String, CaseIterable, Identifiable {
    case after = "After"
    case before = "Before"
    case model = "Background"
    var id: String { rawValue }

    /// Steps with a before/after comparison, and the step whose output is "before".
    static func previous(of stage: Stage) -> Stage? {
        switch stage {
        case .background: return .crop
        case .deconvolution: return .background
        case .denoise: return .deconvolution
        default: return nil
        }
    }

    static func options(for stage: Stage) -> [BackgroundView] {
        switch stage {
        case .background: return [.after, .before, .model]
        case .deconvolution, .denoise: return [.after, .before]
        default: return []
        }
    }
}


struct ShownImage: Identifiable {
    let label: String
    let image: CGImage
    /// Rendered at full resolution (for the zoomable view) rather than as a downsampled preview.
    var full = false
    var id: String { label }
    var size: CGSize { CGSize(width: image.width, height: image.height) }
}

struct PreviewPane: View {
    @EnvironmentObject var pipe: Pipeline
    @State private var display: DisplayStretch = .autoLinked
    @State private var channel: ChannelView = .rgb
    @State private var zoomFit = true
    @State private var magnification: CGFloat = 1.0
    @State private var linkViews = true
    @State private var pinchScale: CGFloat = 1
    /// Where the pointer is over the fitted image (0…1 of the image); zooming in from Fit grows around it.
    @State private var hoverPoint: UnitPoint?
    @State private var zoomAnchor: UnitPoint = .center
    @State private var areaSize = CGSize(width: 800, height: 600)
    @State private var sharedCenter = CGPoint(x: 0.5, y: 0.5)
    @State private var liveStretch = true
    @State private var bgView: BackgroundView = .after
    @State private var sideBySide = false
    @State private var shown: [ShownImage] = []
    /// Rendered previews of the selected step (after, before, background model…), kept in memory so
    /// switching between them (e.g. holding the space bar) is instant. Cleared when another step is
    /// selected or a step produces a new result.
    @State private var renderCache: [String: CGImage] = [:]
    /// Layout (images + fit/zoom) of what is on screen, to tell when a new layout is still being prepared.
    @State private var shownLayout = ""
    private var layoutKey: String { itemsToShow.joined(separator: "+") + (zoomFit ? "|fit" : "|full") }
    /// The same images are on screen (only the zoom changes): no "loading" dimming, the zoom stays smooth.
    private var sameImages: Bool { shownLayout.split(separator: "|").first == layoutKey.split(separator: "|").first }
    @State private var loading = false
    @State private var message = "Open the Draco file (or the SO and HO stacks) to begin."

    /// Steps that have both an SO and an HO image can be shown side by side.
    private var canSideBySide: Bool {
        let items = pipe.items(pipe.selectedStage)
        return items.contains("SO") && items.contains("HO")
    }

    private var showingBoth: Bool { sideBySide && canSideBySide }

    /// The images to display: the selected one, or SO and HO together.
    private var itemsToShow: [String] {
        guard showingBoth else { return [pipe.selectedItem] }
        if pipe.selectedItem.hasSuffix(" stars") { return ["SO stars", "HO stars"] }
        return ["SO", "HO"]
    }

    private var isLiveStretch: Bool {
        pipe.selectedStage == .stretch && liveStretch
            && itemsToShow.contains { pipe.output(.denoise, $0) != nil }
    }

    private var reloadKey: String {
        let stage = pipe.selectedStage
        var parts: [String] = []
        parts.append(String(stage.rawValue))
        parts.append(itemsToShow.joined(separator: "+"))
        parts.append(display.rawValue)
        parts.append(channel.rawValue)
        parts.append(bgView.rawValue)
        parts.append(zoomFit ? "fit" : "full")
        for item in itemsToShow {
            parts.append(pipe.output(stage, item)?.path ?? "-")
            parts.append(pipe.output(stage, item + " background")?.path ?? "-")
        }
        parts.append(String(pipe.outputRevision))
        parts.append(pipe.inputMode.rawValue)
        parts.append(pipe.combinedURL?.path ?? "-")
        parts.append(String(pipe.soLayer ?? -1))
        parts.append(String(pipe.hoLayer ?? -1))
        parts.append(pipe.soURL?.path ?? "-")
        parts.append(pipe.hoURL?.path ?? "-")
        if isLiveStretch {
            let st = pipe.settings.stretch
            parts.append(String(st.targetBackground))
            parts.append(String(st.shadowsClipping))
            parts.append(st.linked ? "linked" : "unlinked")
            parts.append(String(st.highlights))
        }
        return parts.joined(separator: "#")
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
                    .opacity(sameImages ? 1 : 0.55)
                    .overlay {
                        if !sameImages {
                            ProgressView().controlSize(.regular)
                        }
                    }
                    .animation(.easeInOut(duration: 0.12), value: sameImages)
                }
                GeometryReader { geo in
                    Color.clear
                        .onAppear { areaSize = geo.size }
                        .onChange(of: geo.size) { areaSize = $0 }
                }
                .allowsHitTesting(false)
            }
        }
        .onChange(of: pipe.outputRevision) { _ in renderCache = [:] }
        .onChange(of: pipe.selectedStage) { stage in
            renderCache = [:]
            display = stage.isLinear ? .autoLinked : .none
            bgView = .after
            if !pipe.items(stage).contains(pipe.selectedItem) { pipe.selectedItem = pipe.items(stage).first ?? "" }
        }
        .task(id: reloadKey) { await reload() }
        // Hold the space bar to see the image before this step; release to return to after.
        .holdSpace(enabled: BackgroundView.options(for: pipe.selectedStage).contains(.before)) { down in
            bgView = down ? .before : .after
        }
        .onChange(of: magnification) { m in
            // Zooming out past the fit size returns to Fit.
            if !zoomFit, let fit = fitMagnification(), m < fit * 0.97 { zoomFit = true }
        }
    }

    /// Size of the full-resolution image being shown (crop taken into account after the Crop step).
    private var fullPixelSize: CGSize? {
        guard var size = pipe.inputSize else { return nil }
        let c = pipe.settings.crop
        if pipe.selectedStage > .crop || (pipe.selectedStage == .crop && pipe.output(.crop, "HO") != nil),
           pipe.settings.cropEnabled {
            size.width -= CGFloat(c.left + c.right)
            size.height -= CGFloat(c.top + c.bottom)
        }
        return size.width > 0 && size.height > 0 ? size : nil
    }

    /// The zoom level (1 = 100 %) at which the full image just fits one preview panel.
    private func fitMagnification() -> CGFloat? {
        guard let full = fullPixelSize else { return nil }
        let panelWidth = areaSize.width / CGFloat(max(1, shown.count))
        return min(panelWidth / full.width, areaSize.height / full.height)
    }

    /// Two rows so nothing gets squeezed when the window is narrow.
    private var toolbar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                IPicker("Image", selection: $pipe.selectedItem) {
                    ForEach(pipe.items(pipe.selectedStage), id: \.self) { Text($0).tag($0) }
                }
                .frame(minWidth: 150, maxWidth: 220)
                .fixedSize(horizontal: false, vertical: true)
                .disabled(showingBoth && pipe.selectedStage != .starRemoval)
                IToggle("Side by side", isOn: $sideBySide)
                    .fixedSize()
                    .disabled(!canSideBySide)
                    .help("Show the SO and HO images next to each other")
                if showingBoth {
                    IToggle("Link views", isOn: $linkViews)
                        .fixedSize()
                        .help("Keep both images at the same zoom and position while you pan or zoom")
                }
                if pipe.selectedStage == .stretch {
                    IToggle("Live stretch", isOn: $liveStretch)
                        .fixedSize()
                }
                if !BackgroundView.options(for: pipe.selectedStage).isEmpty {
                    Picker("", selection: $bgView) {
                        ForEach(BackgroundView.options(for: pipe.selectedStage)) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .info("Compare the result of this step (After) with its input (Before). For background extraction, Background shows the gradient model that was removed. Hold the space bar to see Before; release it to return to After.")
                }
                Spacer(minLength: 0)
                if loading { ProgressView().controlSize(.small) }
            }
            HStack(spacing: 12) {
                IPicker("Display", selection: $display) {
                    ForEach(DisplayStretch.allCases) { Text($0.rawValue).tag($0) }
                }
                .frame(minWidth: 180, maxWidth: 220)
                .disabled(isLiveStretch)
                Picker("", selection: $channel) {
                    ForEach(ChannelView.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .info(key: "Channel")
                zoomControls
                Spacer(minLength: 0)
            }
        }
    }

    private var zoomControls: some View {
        HStack(spacing: 4) {
            Button("Fit") { zoomFit = true }
                .buttonStyle(.bordered)
                .tint(zoomFit ? .accentColor : nil)
            Button {
                setZoom((zoomFit ? 1 : magnification) / 2)
            } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .help("Zoom out")
            Text(zoomFit ? "Fit" : "\(Int((magnification * 100).rounded())) %")
                .monospacedDigit()
                .frame(minWidth: 52)
                .help("Zoom: pinch on the trackpad, or hold ⌘ and scroll. Drag to move around.")
            Button {
                setZoom((zoomFit ? 1 : magnification) * 2)
            } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .help("Zoom in")
            Button("1:1") { setZoom(1) }
                .help("100 %: one image pixel per screen point")
        }
        .fixedSize()
    }

    private func setZoom(_ z: CGFloat) {
        if zoomFit {
            // leaving Fit with the buttons: zoom into the middle of the image
            zoomAnchor = .center
            sharedCenter = CGPoint(x: 0.5, y: 0.5)
        }
        magnification = min(ZoomableImage.maxZoom, max(ZoomableImage.minZoom, z))
        zoomFit = false
    }

    /// Leaving Fit by pinching: the full-resolution view opens at the same zoom, with the image point under
    /// the pointer staying under the pointer (no jump).
    private func zoomFromFit(by value: CGFloat, fitted: CGRect, panel: CGSize) {
        guard let full = fullPixelSize, full.width > 0, full.height > 0 else { setZoom((fitMagnification() ?? 0.25) * value); return }
        let fit = fitted.width / full.width
        let m = min(ZoomableImage.maxZoom, max(ZoomableImage.minZoom, fit * value))
        let a = zoomAnchor
        // pointer position in the panel (the anchor is fixed on screen while scaling)
        let px = fitted.minX + a.x * fitted.width, py = fitted.minY + a.y * fitted.height
        // image fraction at the centre of the panel once zoomed
        let cx = a.x - (px - panel.width / 2) / (m * full.width)
        let cy = a.y - (py - panel.height / 2) / (m * full.height)
        sharedCenter = CGPoint(x: min(1, max(0, cx)), y: min(1, max(0, cy)))
        magnification = m
        zoomFit = false
    }

    @ViewBuilder
    private func panel(_ s: ShownImage, labeled: Bool) -> some View {
        ZStack(alignment: .top) {
            // Until the full-resolution image is ready, keep showing the fitted preview
            // (a downsampled image in the zoom view would briefly appear at the wrong scale).
            if zoomFit || !s.full {
                GeometryReader { geo in
                    let fitted = fitRect(s.size, in: geo.size)
                    // while pinching, and while the full-resolution image loads after it, the fitted image
                    // is shown at the new zoom around the pointer, so the change is one smooth movement
                    let fitScale: CGFloat = {
                        if !zoomFit, let full = fullPixelSize, full.width > 0, fitted.width > 0 {
                            return max(1, magnification / (fitted.width / full.width))
                        }
                        return max(1, pinchScale)
                    }()
                    ZStack(alignment: .topLeading) {
                        Image(decorative: s.image, scale: 1)
                            .resizable()
                            .interpolation(.medium)
                            .frame(width: fitted.width, height: fitted.height)
                            .scaleEffect(fitScale, anchor: zoomAnchor)
                            .position(x: fitted.midX, y: fitted.midY)
                        // Only the Crop step previews the crop, and only on the uncropped image.
                        if pipe.selectedStage == .crop && pipe.output(.crop, baseItem(s.label)) == nil {
                            cropOverlay(in: fitted)
                        }
                    }
                    .clipped()
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        if case .active(let p) = phase, fitted.width > 0, fitted.height > 0 {
                            hoverPoint = UnitPoint(x: min(1, max(0, (p.x - fitted.minX) / fitted.width)),
                                                   y: min(1, max(0, (p.y - fitted.minY) / fitted.height)))
                        }
                    }
                    // Pinching out leaves Fit and continues in the zoomable full-resolution view, around the pointer.
                    .gesture(
                        MagnificationGesture()
                            .onChanged { v in
                                if pinchScale == 1 { zoomAnchor = hoverPoint ?? .center }
                                pinchScale = v
                            }
                            .onEnded { value in
                                if value > 1.02 {
                                    zoomFromFit(by: value, fitted: fitted, panel: geo.size)
                                }
                                pinchScale = 1
                            }
                    )
                }
            } else {
                // Full resolution: pinch or use the buttons to zoom, drag with the mouse to move around.
                ZoomableImage(image: s.image, magnification: $magnification,
                              center: (showingBoth && !linkViews) ? nil : $sharedCenter)
            }
            if labeled {
                Text(s.label)
                    .font(.caption.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.6), in: Capsule())
                    .foregroundStyle(.white)
                    .padding(6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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

    @ViewBuilder
    private func cropOverlay(in r: CGRect) -> some View {
        let c = pipe.settings.crop
        if pipe.settings.cropEnabled, !c.isEmpty, let full = fullSize {
            let sx = r.width / full.width, sy = r.height / full.height
            let rect = CGRect(x: r.minX + CGFloat(c.left) * sx,
                              y: r.minY + CGFloat(c.top) * sy,
                              width: r.width - CGFloat(c.left + c.right) * sx,
                              height: r.height - CGFloat(c.top + c.bottom) * sy)
            // Dim what will be cut away, then outline the kept area.
            Path { p in
                p.addRect(r)
                p.addRect(rect)
            }
            .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
            Rectangle()
                .stroke(Color.yellow, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                .frame(width: max(1, rect.width), height: max(1, rect.height))
                .position(x: rect.midX, y: rect.midY)
        }
    }

    /// Full-resolution size of the input stacks (for the crop overlay).
    private var fullSize: CGSize? { pipe.inputSize }

    /// Loads the small preview copy for one item, following the before/after/background and live-stretch choices.
    private func source(for item: String, stage: Stage, live: Bool, view: BackgroundView) async -> AstroImage? {
        let full = !zoomFit
        if live { return await pipe.previewImage(.denoise, item, full: full) }
        if stage == .crop && pipe.output(.crop, item) == nil { return await pipe.previewImage(.input, item, full: full) }
        if view == .before, let prev = BackgroundView.previous(of: stage) { return await pipe.previewImage(prev, item, full: full) }
        if stage == .background && view == .model { return await pipe.previewImage(.background, "\(item) background", full: full) }
        return await pipe.previewImage(stage, item, full: full)
    }

    private func cacheKey(_ item: String, _ stage: Stage, _ view: BackgroundView) -> String {
        "\(stage.rawValue)|\(item)|\(view.rawValue)|\(display.rawValue)|\(channel.rawValue)|\(zoomFit)|\(pipe.outputRevision)"
    }

    /// Renders one image, from memory when it was rendered before.
    private func rendered(_ item: String, stage: Stage, live: Bool, view: BackgroundView) async -> CGImage? {
        let key = cacheKey(item, stage, view)
        if !live, let c = renderCache[key] { return c }
        guard let src = await source(for: item, stage: stage, live: live, view: view) else { return nil }
        let disp = display, ch = channel
        let sp: Stretch.Params? = live ? pipe.settings.stretch : nil
        let img = await Task.detached { Preview.render(src, display: disp, channel: ch, stretch: sp) }.value
        if !live, let img {
            if renderCache.count >= 12 { renderCache = [:] }   // zoom/display changes leave old entries behind
            renderCache[key] = img
        }
        return img
    }

    private func reload() async {
        let stage = pipe.selectedStage
        let items = itemsToShow
        let fit = zoomFit
        let layout = layoutKey
        let live = isLiveStretch
        let view = bgView
        let cached = !live && items.allSatisfy { renderCache[cacheKey($0, stage, view)] != nil }
        if !cached { loading = true }
        defer { loading = false }
        var result: [ShownImage] = []
        var missing: [String] = []
        for item in items {
            guard let img = await rendered(item, stage: stage, live: live, view: view) else {
                missing.append(item)
                continue
            }
            result.append(ShownImage(label: item, image: img, full: !fit))
        }
        if Task.isCancelled { return }   // a newer request replaces this one; don't flash an outdated set
        shown = result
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
                ? "Open the Draco file (or the SO and HO stacks) to begin."
                : (stage == .background && bgView == .model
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
    @EnvironmentObject var proc: Processor
    @State private var confirmNext = false

    /// The selected step has finished (or was skipped) in this session.
    private var stepCompleted: Bool {
        if pipe.selectedStage == .processing { return !proc.steps.isEmpty }
        switch pipe.states[pipe.selectedStage] ?? .pending {
        case .done, .skipped: return true
        default: return false
        }
    }

    private func goToNextStep() {
        guard let next = Stage(rawValue: pipe.selectedStage.rawValue + 1) else { return }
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
                Text(pipe.selectedStage.tool).foregroundStyle(.secondary)
                if case .failed(let msg) = pipe.states[pipe.selectedStage] ?? .pending {
                    Text(msg).foregroundStyle(.red).textSelection(.enabled)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        let stage = pipe.selectedStage
                        pipe.confirmRerun(from: stage, through: stage) { pipe.runOnly(stage) }
                    } label: {
                        Label("Run this step", systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    // blue while the step still has to be run, grey once it has been
                    .buttonStyle(.borderedProminent)
                    .tint(stepCompleted ? Color.gray : Color.accentColor)
                    .disabled(!pipe.canRun || !pipe.prerequisitesDone(for: pipe.selectedStage))
                    Button {
                        if stepCompleted { goToNextStep() } else { confirmNext = true }
                    } label: {
                        Label("Next step", systemImage: "arrow.right")
                            .frame(maxWidth: .infinity)
                    }
                    // grey until this step is done, then blue
                    .buttonStyle(.borderedProminent)
                    .tint(stepCompleted ? Color.accentColor : Color.gray)
                    .disabled(pipe.running || Stage(rawValue: pipe.selectedStage.rawValue + 1) == nil)
                    Button {
                        let stage = pipe.selectedStage
                        pipe.confirmRerun(from: stage, through: .combine) { pipe.runAll(from: stage) }
                    } label: {
                        Label("Run from here", systemImage: "forward.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!pipe.canRun || !pipe.prerequisitesDone(for: pipe.selectedStage))
                }
                .alert("“\(pipe.selectedStage.title)” has not been completed yet", isPresented: $confirmNext) {
                    Button("Go to next step anyway") { goToNextStep() }
                    Button("Stay", role: .cancel) {}
                } message: {
                    Text("The next step needs this step's result. Run it first with “Run this step”, or continue and run it later.")
                }
                if pipe.canRun && !pipe.prerequisitesDone(for: pipe.selectedStage) {
                    Text("Run the earlier steps first (or use the Run button in the sidebar).")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            stageSettings
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var stageSettings: some View {
        switch pipe.selectedStage {
        case .processing, .starComposer, .signature, .social:
            EmptyView()
        case .input:
            Section("Input") {
                Text("Open the stack file Draco saves. SO and HO are recognised from the FILTER keyword (EXTNAME as a fallback). If only an HO image is found, the HO-only workflow is chosen; you can switch the workflow under Stacks in the sidebar.\n\nYou can also drop the file on the sidebar.")
                if let sz = pipe.inputSize {
                    LabeledContent("Size", value: "\(Int(sz.width)) × \(Int(sz.height))")
                }
            }
        case .crop:
            Section {
                IToggle("Crop the stacking edges", isOn: $pipe.settings.cropEnabled)
                LabeledContent("Workflow", value: pipe.hoOnly ? "HO only (one stack)" : "SHO (two stacks)")
                Stepper("Detection margin: \(pipe.settings.cropMargin) px", value: $pipe.settings.cropMargin, in: 0...100, step: 2)
                    .info(key: "Detection margin")
                    .disabled(!pipe.settings.cropEnabled)
                Button(pipe.hoOnly ? "Detect edges from the HO stack"
                       : pipe.settings.cropSource == .both ? "Detect edges from both stacks"
                       : "Detect edges from the \(pipe.settings.cropSource == .so ? "SO" : "HO") stack") { pipe.runDetectCrop() }
                    .disabled(!pipe.settings.cropEnabled || !pipe.inputsReady || pipe.running)
                PixelField(label: "Left", value: $pipe.settings.crop.left).disabled(!pipe.settings.cropEnabled)
                PixelField(label: "Top", value: $pipe.settings.crop.top).disabled(!pipe.settings.cropEnabled)
                PixelField(label: "Right", value: $pipe.settings.crop.right).disabled(!pipe.settings.cropEnabled)
                PixelField(label: "Bottom", value: $pipe.settings.crop.bottom).disabled(!pipe.settings.cropEnabled)
            } header: {
                Text("DynamicCrop")
            } footer: {
                Text(pipe.hoOnly
                     ? "The crop is applied to the HO stack. If all values are 0 the edges are detected automatically when the step runs. The yellow frame in the preview shows the crop."
                     : "The same crop is applied to both stacks. If all values are 0 the edges are detected automatically when the step runs. The yellow frame in the preview shows the crop.")
            }
            Section {
                IPicker("Detect from", selection: $pipe.settings.cropSource) {
                    ForEach(CropSource.allCases) { Text($0.rawValue).tag($0) }
                }
            } header: {
                Text("SHO detection")
            } footer: {
                Text(pipe.hoOnly ? "Only used in the SHO workflow."
                     : "Both stacks: the crop covers the ragged edges of SO and HO together, as their dithering differs.")
            }
            .disabled(!pipe.settings.cropEnabled || pipe.hoOnly)
            Section {
                IToggle("Find low-overlap band by noise", isOn: $pipe.settings.cropNoiseProfile)
                IToggle("Also check each colour channel", isOn: $pipe.settings.cropCheckChannels)
                    .disabled(!pipe.settings.cropNoiseProfile)
                SliderRow(label: "Min. frame coverage (%)", value: $pipe.settings.cropMinCoverage, range: 30...95, format: "%.0f")
                    .disabled(!pipe.settings.cropNoiseProfile)
                Stepper("Search depth: \(pipe.settings.cropSearchDepth) px", value: $pipe.settings.cropSearchDepth, in: 100...1000, step: 50)
                    .info(key: "Search depth")
                    .disabled(!pipe.settings.cropNoiseProfile)
            } header: {
                Text("Single-stack detection")
            } footer: {
                Text(pipe.hoOnly
                     ? "With one stack there is no second dithering pattern to compare with, so the borders are also searched for the band where fewer frames overlap: it is noisier for its brightness (noise grows as 1/√frames). Rows and columns stacked from fewer than the minimum share of frames are cropped; a higher minimum crops more. Checking each channel is stricter but less reliable, as single channels are noisier."
                     : "Only used in the HO-only workflow.")
            }
            .disabled(!pipe.settings.cropEnabled || !pipe.hoOnly)
        case .background:
            Section {
                IToggle("Run GraXpert", isOn: $pipe.settings.backgroundEnabled)
                SliderRow(label: "Smoothing", value: $pipe.settings.graxpertSmoothing, range: 0...1, format: "%.2f")
                IPicker("Correction", selection: $pipe.settings.graxpertCorrection) {
                    Text("Subtraction").tag("Subtraction")
                    Text("Division").tag("Division")
                }
                ITextField("AI model version (empty = latest)", text: $pipe.settings.graxpertAIVersion)
            } header: {
                Text("GraXpert background extraction")
            } footer: {
                Text("After running, use After / Before / Background above the preview to compare. Auto display uses the same autostretch as Siril: shadows at −2.8σ, background at 0.25, linked or unlinked.")
            }
        case .deconvolution:
            Section {
                IToggle("Run BlurXTerminator", isOn: $pipe.settings.bxtEnabled)
            } header: {
                Text("BlurXTerminator (rc-astro bxt)")
            } footer: {
                Text("After running, switch Before / After above the preview.")
            }
            RCEditor(key: "bxt", settings: $pipe.settings.bxt, extra: $pipe.settings.bxtArgs)
                .disabled(!pipe.settings.bxtEnabled)
        case .denoise:
            Section {
                IToggle("Run NoiseXTerminator", isOn: $pipe.settings.nxtEnabled)
            } header: {
                Text("NoiseXTerminator (rc-astro nxt)")
            } footer: {
                Text("After running, switch Before / After above the preview.")
            }
            RCEditor(key: "nxt", settings: $pipe.settings.nxt, extra: $pipe.settings.nxtArgs)
                .disabled(!pipe.settings.nxtEnabled)
        case .stretch:
            Section {
                SliderRow(label: "Target background", value: $pipe.settings.stretch.targetBackground, range: 0.02...0.5, format: "%.3f")
                SliderRow(label: "Shadows clipping (σ)", value: $pipe.settings.stretch.shadowsClipping, range: -6...0, format: "%.2f")
                SliderRow(label: "Highlights", value: $pipe.settings.stretch.highlights, range: 0.5...1, format: "%.2f")
                IToggle("Link channels", isOn: $pipe.settings.stretch.linked)
                Button("Reset to defaults") {
                    pipe.settings.stretch = Stretch.Params()
                }
            } header: {
                Text("Adaptive stretch")
            } footer: {
                Text("Stretches each stack separately so its background lands on the target. Turn on “Live stretch” above the preview to tune it before running.")
            }
        case .starRemoval:
            Section {
                IPicker("Method", selection: $pipe.settings.starMethod) {
                    ForEach(StarMethod.allCases) { Text($0.rawValue).tag($0) }
                }
                if pipe.settings.starMethod == .starX {
                    ITextField("Extra options", text: $pipe.settings.sxtArgs)
                }
                if pipe.settings.starMethod == .syqon {
                    IPicker("Device", selection: $pipe.settings.syqonDevice) {
                        Text("GPU (Metal)").tag("GPU")
                        Text("Auto").tag("Auto")
                        Text("CPU").tag("CPU")
                    }
                }
            } header: {
                Text("Star removal")
            } footer: {
                Text(pipe.settings.starMethod == .syqon
                     ? "SyQon Starless runs through its command line. Open the SyQon app once and sign in, or the command line refuses to run. A stars-only image is saved too."
                     : "Runs on the stretched stacks. A stars-only image (stretched − starless) is saved for adding stars back later.")
            }
        case .extract:
            Section {
                SliderRow(label: "Green weight", value: $pipe.settings.greenWeight, range: 0...1, format: "%.2f")
                SliderRow(label: "Blue weight", value: $pipe.settings.blueWeight, range: 0...1, format: "%.2f")
                SliderRow(label: "O1 weight (from SO)", value: $pipe.settings.o1Weight, range: 0...1, format: "%.2f")
                Text(String(format: "S = SO red\nH = HO red\nO1 = SO blue × %.2f + SO green × %.2f\nO2 = HO blue × %.2f + HO green × %.2f\nO = O1 × %.2f + O2 × %.2f",
                            pipe.settings.blueWeight, pipe.settings.greenWeight,
                            pipe.settings.blueWeight, pipe.settings.greenWeight,
                            pipe.settings.o1Weight, 1 - pipe.settings.o1Weight))
                    .font(.system(.caption, design: .monospaced))
                Button("Reset to defaults") {
                    pipe.settings.blueWeight = 0.3
                    pipe.settings.greenWeight = 0.7
                    pipe.settings.o1Weight = 0.8
                }
            } header: {
                Text("PixelMath")
            } footer: {
                Text("Green gets more weight because a color sensor has twice as many green pixels. O1 is preferred because the HO stack's OIII carries about 20% Hα contamination.")
            }
        case .combine:
            Section {
                IToggle("Use H as luminance (L = H)", isOn: $pipe.settings.lrgb.useLuminance)
                IToggle("Chrominance noise reduction", isOn: $pipe.settings.lrgb.chrominanceNoiseReduction)
                if pipe.settings.lrgb.chrominanceNoiseReduction {
                    SliderRow(label: "Strength (blur σ)", value: $pipe.settings.lrgb.chromaSigma, range: 0.5...5, format: "%.1f")
                }
                IPicker("Bright colours", selection: $pipe.settings.lrgb.protection) {
                    ForEach(ColorProtection.allCases) { Text($0.rawValue).tag($0) }
                }
                .help(pipe.settings.lrgb.protection.help)
                SliderRow(label: "Shoulder knee", value: $pipe.settings.lrgb.knee, range: 0.5...0.98, format: "%.2f")
                    .disabled(pipe.settings.lrgb.protection != .colour && pipe.settings.lrgb.protection != .soft)
                ITextField("Output name", text: $pipe.settings.outputName)
                if let f = pipe.finalFile {
                    LabeledContent("Final FIT", value: f.lastPathComponent)
                    Button("Show in Finder") { pipe.revealFinal() }
                }
                Button("Show work folder") { pipe.revealWork() }
                    .disabled(pipe.workDir == nil)
                Button {
                    pipe.selectedStage = .processing
                    Task { await proc.loadCombined(from: pipe) }
                } label: {
                    Label("Open in Processing", systemImage: "arrow.right.circle")
                }
                .disabled(pipe.output(.combine, "SHO") == nil)
            } header: {
                Text("LRGB combination")
            } footer: {
                Text("R = S, G = H, B = O, lightness from H. The result is saved as a 32-bit FITS: “<name>_final.fits”.")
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
        Section("Tools") {
            PathRow(label: "GraXpert", path: $pipe.settings.tools.graxpert)
            PathRow(label: "rc-astro (BlurX, NoiseX, StarX)", path: $pipe.settings.tools.rcAstro)
            PathRow(label: "SyQon Starless", path: $pipe.settings.tools.syqon)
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
                    .help(ok ? "Found" : "Not found at this path")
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
                    Text("\(product.displayName) is not licensed on this Mac. \(product.licenseText)")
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
                Button("Reset all to defaults") {
                    settings = RCSettings()
                    extra = ""
                }
                let args = RCLogic.arguments(product: product, settings: settings) + Tools.splitArgs(extra)
                Text(args.isEmpty ? "Command line: defaults only" : "Command line: " + args.joined(separator: " "))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            } footer: {
                Text("\(product.displayName)" + (product.mlVersion.isEmpty ? "" : ", AI version \(product.mlVersion)")
                     + ". Options are read from your installed rc-astro, so they always match its version.")
            }
        } else if let err = pipe.rcErrors[key] {
            Section {
                Text(err).foregroundStyle(.orange)
                Button("Try again") { Task { await pipe.loadRCProducts() } }
                ITextField("Extra command-line options", text: $extra)
            }
        } else {
            Section {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Reading options from rc-astro…").foregroundStyle(.secondary)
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
                        .help("Back to default")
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
