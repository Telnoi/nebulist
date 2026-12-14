// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.
//
// Parts of this file are derived from the VeraLux scripts for Siril by Riccardo Paterniti:
// Curves, Vectra and Revela (the tool dialogs).
// VeraLux: Copyright (C) 2025 Riccardo Paterniti, GPL-3.0-or-later,
// <https://gitlab.com/free-astro/siril-scripts> (folder VeraLux). See THIRD_PARTY_NOTICES.md.

import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct ProcessingView: View {
    @EnvironmentObject var pipe: Pipeline
    @EnvironmentObject var proc: Processor

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ProcessingCanvas()
                Divider()
                LogView().frame(height: 120)
            }
            Divider()
            ProcessingTools().frame(width: 320)
        }
        .task(id: pipe.output(.combine, "SHO")?.path ?? "") {
            // Pick up a new combined result automatically unless the current one has been edited.
            guard let url = pipe.output(.combine, "SHO") ?? pipe.finalFile else { return }
            if proc.sourceURL != url && proc.steps.isEmpty && proc.busy == nil {
                await proc.loadCombined(from: pipe)
            }
        }
    }
}

struct ProcessingCanvas: View {
    @EnvironmentObject var proc: Processor
    @State private var showOriginal = false
    @State private var display: DisplayStretch = .none
    @State private var showScope = false
    @State private var zoomFit = true
    @State private var magnification: CGFloat = 1
    @State private var center = CGPoint(x: 0.5, y: 0.5)
    @State private var pinchScale: CGFloat = 1
    @State private var areaSize = CGSize(width: 800, height: 600)
    /// What is shown: the full image with its display stretch, drawn by the graphics chip in Fit and zoomed
    /// alike (one view, so leaving Fit never swaps or reloads the picture).
    @State private var frame: DisplayFrame?
    /// (no longer used: Fit and zoom share one view)
    @State private var imageIsFull = false
    /// Where the pointer is over the fitted image (0…1); pinching out of Fit grows around it.
    @State private var hoverPoint: UnitPoint?
    @State private var zoomAnchor: UnitPoint = .center
    /// After pinching out of Fit: on-screen size relative to the fitted size, kept until the full-resolution
    /// image is there, so the change from the preview to the zoomable view is one smooth movement.
    @State private var fromFitScale: CGFloat?
    @State private var scope: CGImage?
    @State private var loading = false
    /// Clipped pixels marked (the same switch as in the workflow's preview), and their share.
    /// Clipping is shown in Curves and Local Contrast & Texture (and Vector Color Grading's own), not here.
    private let showClipping = false
    @State private var clipShare: String?
    @State private var clipShareByKey: [String: String] = [:]

    private var renderKey: String {
        "\(proc.revision)|\(proc.baseRevision)|\(showOriginal)|\(display.rawValue)"
    }

    private var scopeKey: String { "\(proc.revision)|\(showOriginal)|\(showScope)" }

    var body: some View {
        VStack(spacing: 0) {
            toolbar.padding(8)
            Divider()
            ZStack {
                Color(nsColor: .underPageBackgroundColor)
                if let frame {
                    ZoomableImage(image: nil, magnification: $magnification, center: $center,
                                  logicalSize: proc.imageSize.flatMap { s in
                                      s.width > 0 && Int(s.width) != frame.width ? s : nil
                                  },
                                  frame: frame, fit: $zoomFit)
                } else {
                    Text(proc.hasImage ? LS("Rendering…") : LS("Run the workflow through “LRGB combination”, or open a FITS file, to start processing."))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding()
                }
                if showClipping, proc.hasImage, let share = clipShare {
                    VStack {
                        Spacer()
                        HStack {
                            Text(share)
                                .font(.caption.monospacedDigit())
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Color.black.opacity(0.6), in: Capsule())
                                .foregroundStyle(.white)
                                .padding(10)
                            Spacer()
                        }
                    }
                    .allowsHitTesting(false)
                }
                if showScope, proc.hasImage {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            VectorScopeView(image: scope)
                                .frame(width: 240, height: 240)
                                .padding(12)
                                .allowsHitTesting(false)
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
            .processingOverlay(proc.busy != nil || loading || proc.pendingCount > 0,
                               detail: proc.busy, cancellableJob: proc.busy != nil)
        }
        .task(id: renderKey) { await reload() }
        .task(id: scopeKey) { await reloadScope() }
        .holdSpace { showOriginal = $0 }   // hold space: original, release: result
        .onChange(of: magnification) { m in
            if !zoomFit, let fit = fitMagnification(), m < fit * 0.97 { zoomFit = true }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            Picker("", selection: $showOriginal) {
                Text(LS("Result")).tag(false)
                Text(LS("Original")).tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 170)
            .info(LS("Compare the result with the image as it was loaded into Processing. Hold the space bar to see the original; release it to return to the result."))
            IPicker("Display", selection: $display) {
                ForEach(DisplayStretch.allCases) { Text(LS($0.rawValue)).tag($0) }
            }
            .frame(minWidth: 150, maxWidth: 210)
            historyControls
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                Button(LS("Fit")) { fromFitScale = nil; zoomFit = true }
                    .buttonStyle(.bordered)
                    .tint(zoomFit ? .accentColor : nil)
                Button { setZoom(currentZoom / 2) } label: { Image(systemName: "minus.magnifyingglass") }
                Text(zoomFit ? LS("Fit") : "\(Int((magnification * 100).rounded())) %")
                    .monospacedDigit()
                    .frame(minWidth: 52)
                Button { setZoom(currentZoom * 2) } label: { Image(systemName: "plus.magnifyingglass") }
                Button("1:1") { setZoom(1) }
            }
            .fixedSize()
            .layoutPriority(1)
            .disabled(!proc.hasImage)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Undo / Redo for all applied steps, whichever tool applied them (each tool window keeps its own
    /// undo for its own actions), and the history to jump back or forward several steps at once.
    private var historyControls: some View {
        HStack(spacing: 4) {
            Button { Task { await proc.undoStep() } } label: { Image(systemName: "arrow.uturn.backward") }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(!proc.canUndoStep)
                .help(proc.steps.last.map { LS("Undo: {0} (⌘Z)", $0.op.summary) } ?? LS("Nothing to undo"))
            Button { Task { await proc.redoStep() } } label: { Image(systemName: "arrow.uturn.forward") }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!proc.canRedoStep)
                .help(proc.historyRedo.last.map { LS("Redo: {0} (⇧⌘Z)", $0.op.summary) } ?? LS("Nothing to redo"))
            Menu {
                Section(LS("Applied")) {
                    Button { Task { await proc.undoSteps(toCount: 0) } } label: {
                        Label(LS("Image as loaded"), systemImage: proc.steps.isEmpty ? "checkmark" : "photo")
                    }
                    ForEach(Array(proc.steps.enumerated()), id: \.element.id) { i, s in
                        Button { Task { await proc.undoSteps(toCount: i + 1) } } label: {
                            if i == proc.steps.count - 1 {
                                Label("\(i + 1). " + s.op.summary, systemImage: "checkmark")
                            } else {
                                Text("\(i + 1). " + s.op.summary)
                            }
                        }
                    }
                }
                if !proc.historyRedo.isEmpty {
                    Section(LS("Undone (redo)")) {
                        ForEach(Array(proc.historyRedo.reversed().enumerated()), id: \.element.id) { i, s in
                            Button { Task { await proc.redoSteps(i + 1) } } label: {
                                Text("\(proc.steps.count + i + 1). " + s.op.summary).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section {
                    Text(LS("History memory: {0}", ByteCountFormatter.string(fromByteCount: Int64(proc.historyBytes), countStyle: .memory)))
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "clock.arrow.circlepath")
                    Text(proc.historyRedo.isEmpty ? "\(proc.steps.count)" : "\(proc.steps.count)/\(proc.steps.count + proc.historyRedo.count)")
                        .monospacedDigit()
                }
            }
            .quietMenu()
            .help(LS("History of all steps: choose one to go back (or forward) to it"))
            .disabled(proc.busy != nil || proc.recipeRunning || (proc.steps.isEmpty && proc.historyRedo.isEmpty))
        }
        .disabled(!proc.hasImage)
    }

    private var currentZoom: CGFloat { zoomFit ? (fitMagnification() ?? 0.25) : magnification }

    private func setZoom(_ z: CGFloat) {
        fromFitScale = nil
        if zoomFit {
            // leaving Fit with the buttons: zoom into the middle of the image
            zoomAnchor = .center
            center = CGPoint(x: 0.5, y: 0.5)
        }
        magnification = min(ZoomableImage.maxZoom, max(ZoomableImage.minZoom, z))
        zoomFit = false
    }

    /// Leaving Fit by pinching: the zoomable view opens at the same on-screen size, with the image point
    /// under the pointer staying under the pointer.
    private func zoomFromFit(by value: CGFloat, fitted: CGRect, panel: CGSize) {
        guard let fit = fitMagnification(), fitted.width > 0, fitted.height > 0 else {
            setZoom((fitMagnification() ?? 0.25) * value); return
        }
        let m = min(ZoomableImage.maxZoom, max(ZoomableImage.minZoom, fit * value))
        let scale = m / fit
        let a = zoomAnchor
        let px = fitted.minX + a.x * fitted.width, py = fitted.minY + a.y * fitted.height
        let cx = a.x - (px - panel.width / 2) / (fitted.width * scale)
        let cy = a.y - (py - panel.height / 2) / (fitted.height * scale)
        center = CGPoint(x: min(1, max(0, cx)), y: min(1, max(0, cy)))
        fromFitScale = scale
        magnification = m
        zoomFit = false
    }

    private func fitRect(_ size: CGSize, in box: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0, box.width > 0, box.height > 0 else { return .zero }
        let f = min(box.width / size.width, box.height / size.height)
        let w = size.width * f, h = size.height * f
        return CGRect(x: (box.width - w) / 2, y: (box.height - h) / 2, width: w, height: h)
    }

    private func fitMagnification() -> CGFloat? {
        guard let s = proc.imageSize, s.width > 0, s.height > 0 else { return nil }
        return min(areaSize.width / s.width, areaSize.height / s.height)
    }

    private func fitView(_ img: CGImage) -> some View {
        GeometryReader { geo in
            let fitted = fitRect(CGSize(width: img.width, height: img.height), in: geo.size)
            // while pinching, and while the full-resolution render loads after it, the preview is shown
            // at the new zoom around the pointer
            let scale: CGFloat = {
                if !zoomFit, let f = fromFitScale { return max(1, f) }
                if !zoomFit, let fit = fitMagnification(), fit > 0 { return max(1, magnification / fit) }
                return max(1, pinchScale)
            }()
            Image(decorative: img, scale: 1)
                .resizable()
                .interpolation(.medium)
                .frame(width: fitted.width, height: fitted.height)
                .scaleEffect(scale, anchor: zoomAnchor)
                .position(x: fitted.midX, y: fitted.midY)
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case .active(let p) = phase, fitted.width > 0, fitted.height > 0 {
                        hoverPoint = UnitPoint(x: min(1, max(0, (p.x - fitted.minX) / fitted.width)),
                                               y: min(1, max(0, (p.y - fitted.minY) / fitted.height)))
                    }
                }
                .gesture(
                    MagnificationGesture()
                        .onChanged { v in
                            if pinchScale == 1 { zoomAnchor = hoverPoint ?? .center }
                            pinchScale = v
                        }
                        .onEnded { value in
                            if value > 1.02 { zoomFromFit(by: value, fitted: fitted, panel: geo.size) }
                            pinchScale = 1
                        }
                )
        }
    }

    /// Rendered result/original kept in memory so switching (space bar) is instant;
    /// dropped whenever the image changes (apply, undo, redo, load).
    @State private var renderCache: [String: DisplayFrame] = [:]

    private func cacheKey(original: Bool) -> String {
        // The original never changes while an image is loaded, so its render survives apply / undo / redo.
        original ? "orig|\(proc.baseRevision)|\(display.rawValue)"
                 : "\(proc.revision)|false|\(display.rawValue)"
    }

    /// The full image (the reduced copy only until the full one is there), with its display stretch as
    /// curves for the graphics chip; the image goes to the chip here, off the main thread.
    private func render(original: Bool) async -> DisplayFrame? {
        let key = cacheKey(original: original)
        if let c = renderCache[key] { return c }
        let src: AstroImage?
        if original {
            let full = await proc.originalFullImage()
            src = full ?? proc.basePreview
        } else {
            src = proc.full ?? proc.preview
        }
        guard let src else { return nil }
        let disp = display
        let f = await Task.detached { () -> DisplayFrame in
            let f = Preview.prepare(src, display: disp)
            f.prepareGPU()
            return f
        }.value
        // keep the original and the current result only
        let rev = "\(proc.revision)|"
        renderCache = renderCache.filter { $0.key.hasPrefix(rev) || $0.key.hasPrefix("orig|\(proc.baseRevision)|") }
        if renderCache.count >= 4 { renderCache = [:] }
        renderCache[key] = f
        return f
    }

    private func reload() async {
        guard proc.hasImage else { frame = nil; renderCache = [:]; return }
        let original = showOriginal
        if renderCache[cacheKey(original: original)] == nil { loading = true }
        defer { loading = false }
        guard let f = await render(original: original) else { return }
        if Task.isCancelled { return }
        frame = f
        // prepare the other one for the space bar
        loading = false
        if !Task.isCancelled { _ = await render(original: !original) }
    }

    private func reloadScope() async {
        guard showScope, let src = showOriginal ? proc.basePreview : proc.preview else { return }
        let r = proc.scopeRadius
        scope = await Task.detached { VectorScope.render(src, radius: r) }.value
    }
}

struct ProcessingTools: View {
    @EnvironmentObject var pipe: Pipeline
    @EnvironmentObject var proc: Processor
    @Environment(\.openWindow) private var openWindow
    /// The order of the tools in the list (kept between launches).
    @AppStorage("processingToolOrder") private var toolOrderText = ""

    static let toolIDs = ["nbn", "curves", "vectra", "lct", "scnr", "residue", "finalTouch", "nxt", "lut", "match"]

    /// The saved order, with tools added in a newer version appended and unknown ones dropped.
    private var toolOrder: Binding<[String]> {
        Binding<[String]>(
            get: { () -> [String] in
                var list = toolOrderText.split(separator: ",").map(String.init).filter { Self.toolIDs.contains($0) }
                for id in Self.toolIDs where !list.contains(id) {
                    if id == "finalTouch", let index = list.firstIndex(of: "residue") {
                        list.insert(id, at: index + 1)
                    } else { list.append(id) }
                }
                return list
            },
            set: { (v: [String]) in toolOrderText = v.joined(separator: ",") })
    }

    @ViewBuilder private func toolRow(_ id: String) -> some View {
        switch id {
        case "nbn":
            ToolButton(title: "NarrowbandNormalization", detail: proc.colourImage ? "Not for broadband colour (no S, H, O lines)" : LS("Palette, channel balance and adjustments"),
                       icon: "slider.horizontal.3") { openWindow(id: ProcDialog.nbn.rawValue) }
                .disabled(proc.colourImage)
        case "curves":
            ToolButton(title: "Curves", detail: LS("Spline curves for RGB, channels, luminance, chroma and saturation"),
                       icon: "point.topleft.down.curvedto.point.bottomright.up") { openWindow(id: ProcDialog.curves.rawValue) }
        case "vectra":
            ToolButton(title: LS("Vector Color Grading"), detail: LS("Hue and saturation per color vector, with vector scope"),
                       icon: "dial.min") { openWindow(id: ProcDialog.vectra.rawValue) }
        case "lct":
            ToolButton(title: LS("Local Contrast & Texture"), detail: LS("Multiscale local contrast for fine texture and structure"),
                       icon: "circle.grid.cross") { openWindow(id: ProcDialog.lct.rawValue) }
        case "scnr":
            ToolButton(title: LS("Green Cast Removal"), detail: LS("SCNR: takes out a green tint, keeps the other colours"),
                       icon: "leaf") { openWindow(id: ProcDialog.scnr.rawValue) }
        case "finalTouch":
            ToolButton(title: "Finaltouch", detail: LS("Vibrance, brightness and contrast, and colour balance"),
                       icon: "slider.horizontal.3") { openWindow(id: ProcDialog.finalTouch.rawValue) }
        case "residue":
            ToolButton(title: LS("Retouch"), detail: LS("Heal spots, remove star halos, fill areas, clone and smooth with brushes, matched to the surrounding nebulosity"),
                       icon: "bandage") { openWindow(id: ProcDialog.residue.rawValue) }
        case "lut":
            ToolButton(title: LS("Color LUT"), detail: LS("Apply a 3D .cube color grade"),
                       icon: "cube") { openWindow(id: ProcDialog.lut.rawValue) }
        case "nxt":
            ToolButton(title: LS("Noise Reduction"), detail: LS("NoiseXTerminator on the current image; repeat as often as needed"),
                       icon: "wand.and.stars") { openWindow(id: ProcDialog.nxt.rawValue) }
        default:
            ToolButton(title: LS("Match Reference…"), detail: LS("Find settings for the tools above that give your image the look of a reference image"),
                       icon: "sparkle.magnifyingglass") { openWindow(id: "match") }
        }
    }

    var body: some View {
        Form {
            Section {
                Button {
                    Task { await proc.flush() }
                    pipe.selectedStage = .starComposer
                    pipe.selectedItem = "Final"
                } label: {
                    Label(LS("Next step: Star composer"), systemImage: "arrow.right").frame(maxWidth: .infinity)
                }
                // grey until something has been applied in Processing, then blue
                .buttonStyle(.borderedProminent)
                .tint(proc.steps.isEmpty ? Color.gray : Color.accentColor)
                .disabled(!proc.hasImage)
            }

            Section {
                if let u = proc.sourceURL {
                    LabeledContent(LS("Image"), value: u.lastPathComponent)
                }
                if let s = proc.imageSize {
                    LabeledContent(LS("Size"), value: "\(Int(s.width)) × \(Int(s.height))")
                }
                HStack {
                    Button(LS("Load combined result")) { Task { await proc.loadCombined(from: pipe) } }
                        .disabled(pipe.output(.combine, "SHO") == nil && pipe.finalFile == nil)
                    Button(LS("Open FITS…")) { openFile() }
                }
                .disabled(proc.busy != nil)
            } header: {
                Text(LS("Image"))
            } footer: {
                // for broadband colour the greyed-out tool says it under its name
                if proc.hasImage && !proc.colourImage { Text(LS("NarrowbandNormalization: ") + proc.lineSourceText) }
            }

            Section {
                ReorderableList(order: toolOrder, ids: Self.toolIDs) { (id: String) in toolRow(id) }
            } header: {
                Text(LS("Tools"))
            } footer: {
                Text(LS("Drag a tool by its handle (≡) to change the order; the order is kept."))
            }
            .disabled(!proc.hasImage || proc.busy != nil)

            Section(LS("Save")) {
                Button(LS("Save as FITS (32-bit)…")) { save(tiff: false) }
                Button(LS("Save as TIFF (16-bit)…")) { save(tiff: true) }
            }
            .disabled(!proc.hasImage || proc.busy != nil)

            if let s = proc.status {
                Section {
                    Text(s).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func openFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "fits"), UTType(filenameExtension: "fit")].compactMap { $0 }
        if panel.runModal() == .OK, let url = panel.url {
            Task { await proc.openFile(url, pipe: pipe) }
        }
    }

    private func save(tiff: Bool) {
        let panel = NSSavePanel()
        let ext = tiff ? "tif" : "fits"
        if let t = UTType(filenameExtension: ext) { panel.allowedContentTypes = [t] }
        let base = Pipeline.outputBase(pipe.settings.outputName, palette: pipe.palette)
        panel.nameFieldStringValue = "\(base)_processed.\(ext)"
        if let dir = proc.sourceURL?.deletingLastPathComponent() { panel.directoryURL = dir }
        if panel.runModal() == .OK, let url = panel.url {
            Task { await proc.save(to: url, tiff: tiff) }
        }
    }
}

struct ToolButton: View {
    let title: String
    let detail: String
    let icon: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.title3)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 2) {
                    // one line when it fits; long one-word names (NarrowbandNormalization) break between
                    // their parts instead of being hyphenated mid-word
                    ViewThatFits(in: .horizontal) {
                        Text(LS(title)).font(.body.weight(.semibold)).lineLimit(1).fixedSize()
                        Text(LS(title)).font(.body.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.85)
                        Text(Self.breakable(LS(title))).font(.body.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(LS(detail)).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                // opens in its own window
                Image(systemName: "macwindow.on.rectangle").foregroundStyle(.secondary)
                    .help(LS("Opens in its own window"))
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .info(HelpTexts.lookup(title))
    }

    /// Lets a CamelCase name wrap where its words meet (zero-width spaces), never inside a word.
    static func breakable(_ s: String) -> String {
        var out = ""
        var prev: Character?
        for ch in s {
            if let p = prev, p.isLowercase, ch.isUppercase { out.append("\u{200B}") }
            out.append(ch)
            prev = ch
        }
        return out
    }
}

// MARK: - Dialog building blocks

/// Common layout: preview on the left, controls on the right, buttons at the bottom.
/// A mark over a tool's preview, in image proportions; `radius` is a share of the image width.
struct PreviewMark: Equatable {
    /// `trail`: the area a brush stroke being painted covers (filled lightly, as one shape).
    enum Style { case source, brush, trail }
    var center: CGPoint
    var radius: CGFloat
    var style: Style
}

/// Brushes offered in the selection toolbar (Retouch), painted by dragging over the preview. While one is
/// chosen, the toolbar shows its `controls` in place of the selection settings, and the preview's mouse
/// goes to `onStroke` (points 0…1 of the image).
struct BrushBar {
    struct Tool: Identifiable {
        let id: String
        let icon: String
        let name: String
        let help: String
    }
    enum Phase { case begin, move, end }
    var tools: [Tool]
    var active: Binding<String?>
    var controls: AnyView
    var info: String?
    var onStroke: (Phase, CGPoint) -> Void
}

/// A piece of the result shown over a tool's preview (`rect` in image proportions).
struct PreviewPatch {
    var image: CGImage
    var rect: CGRect
    /// The pointer position it was worked out for: drawn moved along with the brush until the next one
    /// is ready, so it stays under the pointer.
    var anchor: CGPoint? = nil
}

/// Draws preview marks and a patch over the fitted preview (the zoomed view draws them itself).
struct MarksView: NSViewRepresentable {
    let marks: [PreviewMark]
    let patch: PreviewPatch?

    final class Canvas: NSView {
        var marks: [PreviewMark] = []
        var patch: PreviewPatch?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            ToolDialogFrame<EmptyView, EmptyView>.drawMarks(bounds, marks: marks, patch: patch)
        }
    }

    func makeNSView(context: Context) -> Canvas { Canvas() }

    func updateNSView(_ v: Canvas, context: Context) {
        v.marks = marks
        v.patch = patch
        v.needsDisplay = true
    }
}

struct ToolDialogFrame<Overlay: View, Controls: View>: View {
    /// The settings panel's width, dragged at its left edge; one width for all tools, remembered.
    @AppStorage("toolPanelWidth") private var panelWidth: Double = 420
    /// The narrowest panel at which no slider label needs a third line (from the labels shown).
    @State private var minPanelWidth: CGFloat = 360
    static var maxPanelWidth: CGFloat { 760 }
    private var shownPanelWidth: CGFloat { min(Self.maxPanelWidth, max(minPanelWidth, CGFloat(panelWidth))) }
    let title: String
    let subtitle: String
    let before: CGImage?
    let after: CGImage?
    let computing: Bool
    let afterLabel: String
    let tool: ProcDialog
    let applying: Bool
    let onUndo: () -> Void
    let onRedo: () -> Void
    let onReset: () -> Void
    let onApply: () -> Void
    let overlay: Overlay
    let controls: Controls
    /// Optional strip above the preview (e.g. NarrowbandNormalization's palette thumbnails).
    var header: AnyView? = nil
    var cancellablePreview = false
    /// The "Show clipping" switch (Curves, Local Contrast & Texture).
    var clipping: Binding<Bool>? = nil
    /// While true, a click on the preview reports the spot (0…1 of the image, from the top left).
    var pickActive = false
    var onPick: ((CGPoint) -> Void)? = nil
    /// Called when a selection tool is chosen while the picker is armed (the picker gives way).
    var onPickCancel: (() -> Void)? = nil
    /// Marks drawn over the preview (e.g. the clone stamp's source and brush), and a piece of the result
    /// shown where it would go before a click; `onHover` gets the pointer's place (0…1) or nil.
    var marks: [PreviewMark] = []
    var hoverPatch: PreviewPatch? = nil
    var onHover: ((CGPoint?) -> Void)? = nil
    var selectionAccessory: AnyView? = nil
    var brushBar: BrushBar? = nil
    @EnvironmentObject var proc: Processor
    @State private var showBefore = false
    @State private var zoomFit = true
    @State private var magnification: CGFloat = 1
    @State private var center = CGPoint(x: 0.5, y: 0.5)
    @State private var pinchScale: CGFloat = 1
    @State private var areaSize = CGSize(width: 800, height: 600)
    /// Where the pointer is over the fitted image (0…1); pinching out of Fit grows around it.
    @State private var hoverPoint: UnitPoint?
    @State private var zoomAnchor: UnitPoint = .center
    /// Selection toolbar (Curves, Vector Color Grading, Local Contrast & Texture): the tool's selection and
    /// the image it is worked out on.
    var selection: Binding<SelectionMask>? = nil
    var selectionImage: AstroImage? = nil
    var rectangleOnly = false
    @State private var selTool: SelectionTool = .none
    /// The outline being drawn (image proportions).
    @State private var draft: [CGPoint] = []
    @State private var selPreview: SelectionPreview?
    @State private var selStart = CGPoint.zero
    /// How the drawing that starts with this mouse-down combines with the selection: Shift adds, Control
    /// (or Option) subtracts, neither starts a new selection.
    private enum SelMode { case replace, add, subtract }
    @State private var selMode: SelMode = .replace
    /// Magic Fill: the next spot starts a new part (one per click or drag).
    @State private var magicPending = true
    /// The selection is kept but not drawn while the colour picker is armed (so the colours to pick are
    /// seen as they are); choosing a selection tool shows it again.
    @State private var selHidden = false
    /// Shift / Control / Option held now (the cursor shows + or − for adding or subtracting).
    @State private var heldFlags: NSEvent.ModifierFlags = []
    @State private var overPreview = false
    /// How visible the image stays outside the selection (the toolbar's "Outside", shared and remembered).
    @AppStorage(SelectionToolbar.visibilityKey) private var outsideVisibility = 0.45
    /// Magic Fill dragging: where the last spot was added (screen points).
    @State private var lastSeed: CGPoint?
    @State private var fitDragging = false
    @State private var fitCaptured = false

    /// Preview pixels per full-resolution image pixel.
    private var pixelScale: CGFloat {
        guard let img = before ?? after, let full = proc.imageSize, full.width > 0 else { return 1 }
        return CGFloat(img.width) / full.width
    }

    /// How much larger `img` must be drawn than its pixels to match the original's size (the zoom refers
    /// to the original, `before`).
    private func displayScale(_ img: CGImage) -> CGFloat {
        guard let ref = before ?? after, img.width > 0 else { return 1 }
        return CGFloat(ref.width) / CGFloat(img.width)
    }

    private var fitMagnification: CGFloat {
        guard let img = before ?? after, img.width > 0, img.height > 0 else { return 1 }
        return min((areaSize.width - 16) / CGFloat(img.width), (areaSize.height - 16) / CGFloat(img.height))
    }

    private var currentZoom: CGFloat { zoomFit ? fitMagnification : magnification }

    private func setZoom(_ z: CGFloat) {
        if zoomFit { center = CGPoint(x: 0.5, y: 0.5) }   // buttons: zoom into the middle
        magnification = min(ZoomableImage.maxZoom, max(ZoomableImage.minZoom, z))
        zoomFit = false
    }

    /// Leaving Fit by pinching: the zoomed view continues from the pinched picture, with the image point
    /// under the pointer staying under the pointer (the fitted image sits inside an 8-point margin).
    private func zoomFromFit(by value: CGFloat, fitted: CGRect) {
        let m = min(ZoomableImage.maxZoom, max(ZoomableImage.minZoom, fitMagnification * value))
        let scale = m / max(fitMagnification, 0.0001)
        let a = zoomAnchor
        let px = 8 + fitted.minX + a.x * fitted.width, py = 8 + fitted.minY + a.y * fitted.height
        let cx = a.x - (px - areaSize.width / 2) / (fitted.width * scale)
        let cy = a.y - (py - areaSize.height / 2) / (fitted.height * scale)
        center = CGPoint(x: min(1, max(0, cx)), y: min(1, max(0, cy)))
        magnification = m
        zoomFit = false
    }

    private static func fitRect(_ size: CGSize, in box: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0, box.width > 0, box.height > 0 else { return .zero }
        let f = min(box.width / size.width, box.height / size.height)
        let w = size.width * f, h = size.height * f
        return CGRect(x: (box.width - w) / 2, y: (box.height - h) / 2, width: w, height: h)
    }

    /// Click-to-pick on the preview (`active` switches it on; the spot goes to `handler`).
    func picking(_ active: Bool, cancel: (() -> Void)? = nil, _ handler: @escaping (CGPoint) -> Void) -> Self {
        var c = self
        c.pickActive = active
        c.onPick = handler
        c.onPickCancel = cancel
        return c
    }

    /// Marks and a live piece of the result over the preview, and the pointer's place while it moves.
    func marking(_ marks: [PreviewMark], patch: PreviewPatch?, hover: ((CGPoint?) -> Void)?) -> Self {
        var c = self
        c.marks = marks
        c.hoverPatch = patch
        c.onHover = hover
        return c
    }

    /// Draws the marks and the live patch (AppKit; also used by the zoomed view). `r` is the image's rect.
    static func drawMarks(_ r: CGRect, marks: [PreviewMark], patch: PreviewPatch?) {
        if var p = patch {
            if let a = p.anchor, let b = marks.first(where: { $0.style == .brush }) {
                p.rect = p.rect.offsetBy(dx: b.center.x - a.x, dy: b.center.y - a.y)
            }
            let pr = CGRect(x: r.minX + p.rect.minX * r.width, y: r.minY + p.rect.minY * r.height,
                            width: p.rect.width * r.width, height: p.rect.height * r.height)
            NSImage(cgImage: p.image, size: pr.size).draw(in: pr, from: .zero, operation: .sourceOver,
                                                          fraction: 1, respectFlipped: true, hints: nil)
        }
        let trail = marks.filter { $0.style == .trail }
        if !trail.isEmpty {
            // one shape, so overlapping dabs are not filled twice
            let path = NSBezierPath()
            path.windingRule = .nonZero
            for m in trail {
                let c = CGPoint(x: r.minX + m.center.x * r.width, y: r.minY + m.center.y * r.height)
                let rad = max(2, m.radius * r.width)
                path.appendOval(in: CGRect(x: c.x - rad, y: c.y - rad, width: 2 * rad, height: 2 * rad))
            }
            NSColor.white.withAlphaComponent(0.22).setFill()
            path.fill()
        }
        for m in marks where m.style != .trail {
            let c = CGPoint(x: r.minX + m.center.x * r.width, y: r.minY + m.center.y * r.height)
            let rad = max(3, m.radius * r.width)
            let ring = NSBezierPath(ovalIn: CGRect(x: c.x - rad, y: c.y - rad, width: 2 * rad, height: 2 * rad))
            NSColor.black.withAlphaComponent(0.7).setStroke(); ring.lineWidth = 2.5; ring.stroke()
            (m.style == .source ? NSColor.systemYellow : NSColor.white).setStroke(); ring.lineWidth = 1; ring.stroke()
            if m.style == .source {
                // a dot and a small cross at the source
                let dot = NSBezierPath(ovalIn: CGRect(x: c.x - 3.5, y: c.y - 3.5, width: 7, height: 7))
                NSColor.systemYellow.setFill(); dot.fill()
                NSColor.black.withAlphaComponent(0.8).setStroke(); dot.lineWidth = 1; dot.stroke()
                let cross = NSBezierPath()
                cross.move(to: CGPoint(x: c.x - 9, y: c.y)); cross.line(to: CGPoint(x: c.x - 5, y: c.y))
                cross.move(to: CGPoint(x: c.x + 5, y: c.y)); cross.line(to: CGPoint(x: c.x + 9, y: c.y))
                cross.move(to: CGPoint(x: c.x, y: c.y - 9)); cross.line(to: CGPoint(x: c.x, y: c.y - 5))
                cross.move(to: CGPoint(x: c.x, y: c.y + 5)); cross.line(to: CGPoint(x: c.x, y: c.y + 9))
                NSColor.systemYellow.setStroke(); cross.lineWidth = 1.5; cross.stroke()
            }
        }
    }

    /// Adds the selection toolbar; the selection is worked out on `image` (the tool's preview image).
    /// Offers brushes in the selection toolbar, painted by dragging over the preview.
    func brushing(_ bar: BrushBar) -> Self {
        var c = self
        c.brushBar = bar
        return c
    }

    /// Puts a tool's own controls at the right end of the selection toolbar.
    func selectionAccessory<V: View>(_ v: V) -> Self {
        var c = self
        c.selectionAccessory = AnyView(v)
        return c
    }

    func selecting(_ binding: Binding<SelectionMask>, image: AstroImage?, rectangleOnly: Bool = false) -> Self {
        var c = self
        c.selection = binding
        c.selectionImage = image
        c.rectangleOnly = rectangleOnly
        return c
    }

    private var hasSelection: Bool { !(selection?.wrappedValue.isEmpty ?? true) }

    /// A point held to the image (proportions).
    private static func clampUnit(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(1, max(0, p.x)), y: min(1, max(0, p.y)))
    }

    /// The outline of the selection and of the part being drawn, for an image occupying `r`.
    private func outlinePath(_ r: CGRect) -> Path {
        var path = Path()
        func map(_ p: CGPoint) -> CGPoint { CGPoint(x: r.minX + p.x * r.width, y: r.minY + p.y * r.height) }
        if let sel = selection?.wrappedValue, !sel.isEmpty {
            if sel.isSimpleShape, let part = sel.parts.first(where: { !$0.isEmpty }) {
                Self.addShape(&path, part.shape, part.points.map(map), closed: true)
            } else if let loops = selPreview?.outline {
                // Magic Fill and combined selections: the edge of the selected area
                for loop in loops where loop.count >= 3 {
                    path.addLines(loop.map(map))
                    path.closeSubpath()
                }
            }
        }
        if !draft.isEmpty, let shape = selTool.shape {
            Self.addShape(&path, shape, draft.map(map), closed: false)
        }
        return path
    }

    private static func addShape(_ path: inout Path, _ shape: SelectionShape, _ v: [CGPoint], closed: Bool) {
        guard v.count >= 2 else { return }
        switch shape {
        case .rectangle, .ellipse:
            let a = v[0], b = v[v.count - 1]
            let box = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
            if shape == .rectangle { path.addRect(box) } else { path.addEllipse(in: box) }
        case .lasso:
            path.addLines(v)
            if closed { path.closeSubpath() }
        case .magicFill:
            break
        }
    }

    /// Fit view: dims what is not selected and outlines the selection (inside the image's own frame, so
    /// it scales with the pinch).
    private func fitSelection(_ size: CGSize) -> some View {
        let r = CGRect(origin: .zero, size: size)
        return ZStack {
            if draft.isEmpty, let cg = selPreview?.image {
                Image(decorative: cg, scale: 1).resizable().interpolation(.medium)
                    .opacity(1 - outsideVisibility)
            }
            outlinePath(r).stroke(Color.black.opacity(0.75), lineWidth: 1.5)
            outlinePath(r).stroke(Color.white, style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        }
        .frame(width: size.width, height: size.height)
        .allowsHitTesting(false)
    }

    /// Zoomed view: the same, drawn by the zoom view above the image (it follows zoom and scrolling).
    /// `outline` is in image proportions (0…1).
    static func drawSelection(_ r: CGRect, outline: CGPath, dim: CGImage?, fraction: CGFloat) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        if let cg = dim {
            NSImage(cgImage: cg, size: r.size).draw(in: r, from: .zero, operation: .sourceOver,
                                                    fraction: fraction, respectFlipped: true, hints: nil)
        }
        var t = CGAffineTransform(translationX: r.minX, y: r.minY).scaledBy(x: r.width, y: r.height)
        guard let path = outline.copy(using: &t) else { return }
        ctx.setLineDash(phase: 0, lengths: [])
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.75).cgColor)
        ctx.setLineWidth(1.5)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(1)
        ctx.setLineDash(phase: 0, lengths: [5, 4])
        ctx.addPath(path)
        ctx.strokePath()
    }

    /// Whether the preview needs the mouse (selection, or the colour picker).
    private var wantsMouse: Bool { selection != nil || pickActive || brushActive }

    /// A brush is chosen: drags paint.
    private var brushActive: Bool { brushBar?.active.wrappedValue != nil }

    private var drawsByDragging: Bool { selTool == .rectangle || selTool == .ellipse || selTool == .lasso }

    private var mouseCursor: NSCursor { cursor(for: heldFlags) }

    /// The crosshair for drawing, with + while Shift is held (add) or − while Control or Option is held
    /// (subtract, when there is a selection to subtract from).
    private func cursor(for flags: NSEvent.ModifierFlags) -> NSCursor {
        if brushActive { return .crosshair }
        if drawsByDragging || selTool == .magicFill {
            if rectangleOnly { return .crosshair }
            if flags.contains(.shift) { return SelectionCursor.add }
            if hasSelection && (flags.contains(.control) || flags.contains(.option)) { return SelectionCursor.subtract }
            return .crosshair
        }
        return pickActive && selTool == .none ? .crosshair : .openHand
    }

    /// The mouse on the preview, zoomed (from the zoom view) or fitted (from the drag gesture).
    /// Returns true when the tool takes the drag; otherwise the zoomed view pans.
    private func mouse(_ e: ZoomMouse) -> Bool {
        if let bar = brushBar, bar.active.wrappedValue != nil {
            switch e.phase {
            case .down: bar.onStroke(.begin, e.point); return true
            case .drag: if e.moved { bar.onStroke(.move, e.point) }; return true
            case .up: bar.onStroke(.end, e.point); return true
            case .click: bar.onStroke(.begin, e.point); bar.onStroke(.end, e.point); return true
            case .secondary: return false
            }
        }
        switch e.phase {
        case .down:
            selStart = Self.clampUnit(e.point)
            draft = []
            lastSeed = nil
            let f = NSEvent.modifierFlags
            selMode = rectangleOnly ? .replace : f.contains(.shift) ? .add : (f.contains(.control) || f.contains(.option) ? .subtract : .replace)
            magicPending = true
            return drawsByDragging || selTool == .magicFill
        case .drag:
            if selTool == .magicFill {
                // dragging across areas adds each of them (a spot every few screen points)
                guard e.moved else { return true }
                let screen = CGPoint(x: e.point.x * e.pointsPerUnit.width, y: e.point.y * e.pointsPerUnit.height)
                if lastSeed == nil {
                    addSeed(selStart)
                    lastSeed = CGPoint(x: selStart.x * e.pointsPerUnit.width, y: selStart.y * e.pointsPerUnit.height)
                }
                if let l = lastSeed, hypot(screen.x - l.x, screen.y - l.y) >= 12 {
                    addSeed(e.point)
                    lastSeed = screen
                }
                return true
            }
            if e.moved { extendDraft(to: Self.clampUnit(e.point)) }
            return true
        case .up:
            if selTool == .magicFill {
                if !e.moved { click(at: e.point) }
                lastSeed = nil
                return true
            }
            if e.moved { finishDraft() } else { draft = []; click(at: e.point) }
            return true
        case .click:
            click(at: e.point)
            return true
        case .secondary:
            return false
        }
    }

    private func extendDraft(to p: CGPoint) {
        switch selTool {
        case .ellipse:
            // drawn from its centre (where the drag began) outward
            draft = [CGPoint(x: 2 * selStart.x - p.x, y: 2 * selStart.y - p.y), p]
        case .rectangle:
            draft = [selStart, p]
        case .lasso:
            if draft.isEmpty { draft = [selStart] }
            draft.append(p)
        case .none, .magicFill:
            break
        }
    }

    private func finishDraft() {
        let drawn = draft
        draft = []
        let sub = selMode == .subtract
        switch selTool {
        case .rectangle, .ellipse:
            guard drawn.count >= 2, let shape = selTool.shape else { return }
            let a = drawn[0], b = drawn[drawn.count - 1]
            guard abs(a.x - b.x) > 0.002, abs(a.y - b.y) > 0.002 else { return }
            commit(SelectionPart(shape: shape, points: [a, b], subtract: sub))
        case .lasso:
            guard drawn.count >= 3 else { return }
            let iw = CGFloat(selectionImage?.width ?? before?.width ?? 1)
            let ih = CGFloat(max(1, selectionImage?.height ?? before?.height ?? 1))
            commit(SelectionPart(shape: .lasso, points: SelectionMask.closedSpline(drawn, aspect: iw / ih), subtract: sub))
        case .none, .magicFill:
            return
        }
    }

    /// Puts a finished part into the selection: a new selection, added to it, or cut out of it.
    private func commit(_ part: SelectionPart) {
        guard let selection else { return }
        var s = selection.wrappedValue
        switch selMode {
        case .replace:
            s.parts = [part]
            s.invert = false
        case .add:
            if s.isEmpty { s.parts = []; s.invert = false }
            s.parts.append(part)
        case .subtract:
            guard !s.isEmpty else { return }   // nothing to cut from
            s.parts.append(part)
        }
        selHidden = false
        selection.wrappedValue = s
    }

    /// A click: Magic Fill selects from that spot, the colour picker picks it; otherwise a plain click
    /// outside the selection removes it (with Shift or Control a click changes nothing).
    private func click(at p: CGPoint) {
        let inside = p.x >= 0 && p.x <= 1 && p.y >= 0 && p.y <= 1
        if selTool == .magicFill {
            if inside { addSeed(p) }
            return
        }
        if selTool == .none, pickActive, inside {
            onPick?(p)
            return
        }
        guard selMode == .replace, let selection, hasSelection else { return }
        if inside && selection.wrappedValue.contains(p, preview: selPreview) { return }
        selection.wrappedValue.clear()
        selHidden = false
    }

    /// Magic Fill: the area connected to this spot. The first spot of a click or drag starts a part (a new
    /// selection, or one added or cut out with Shift / Control); further spots of the same drag join it.
    private func addSeed(_ p: CGPoint) {
        guard let selection, p.x >= 0, p.x <= 1, p.y >= 0, p.y <= 1 else { return }
        if magicPending {
            magicPending = false
            commit(SelectionPart(shape: .magicFill, points: [p], subtract: selMode == .subtract))
            return
        }
        var s = selection.wrappedValue
        guard let i = s.parts.indices.last, s.parts[i].shape == .magicFill else { return }
        s.parts[i].points.append(p)
        selection.wrappedValue = s
    }

    /// Fit view: a drag gesture feeding the same mouse handling (`fitted` = the image's rect in the view).
    private func fitDrag(_ fitted: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { g in
                let ppu = CGSize(width: fitted.width, height: fitted.height)
                let p = CGPoint(x: (g.location.x - fitted.minX) / max(1, fitted.width),
                                y: (g.location.y - fitted.minY) / max(1, fitted.height))
                let moved = hypot(g.translation.width, g.translation.height) >= 3
                if !fitDragging {
                    fitDragging = true
                    let s = CGPoint(x: (g.startLocation.x - fitted.minX) / max(1, fitted.width),
                                    y: (g.startLocation.y - fitted.minY) / max(1, fitted.height))
                    fitCaptured = mouse(ZoomMouse(phase: .down, point: s, moved: false, option: false, pointsPerUnit: ppu))
                }
                if fitCaptured && moved {
                    _ = mouse(ZoomMouse(phase: .drag, point: p, moved: true, option: false, pointsPerUnit: ppu))
                }
            }
            .onEnded { g in
                let ppu = CGSize(width: fitted.width, height: fitted.height)
                let p = CGPoint(x: (g.location.x - fitted.minX) / max(1, fitted.width),
                                y: (g.location.y - fitted.minY) / max(1, fitted.height))
                let moved = hypot(g.translation.width, g.translation.height) >= 3
                if fitCaptured {
                    _ = mouse(ZoomMouse(phase: .up, point: p, moved: moved, option: false, pointsPerUnit: ppu))
                } else if !moved {
                    _ = mouse(ZoomMouse(phase: .click, point: p, moved: false, option: false, pointsPerUnit: ppu))
                }
                fitDragging = false
                fitCaptured = false
            }
    }

    /// The fitted preview (with the selection drawn in the image's own frame).
    private func fitView(_ img: CGImage) -> some View {
        GeometryReader { geo in
            let fitted = Self.fitRect(CGSize(width: img.width, height: img.height), in: geo.size)
            ZStack {
                Image(decorative: img, scale: 1)
                    .resizable()
                    .interpolation(.medium)
                if selection != nil, !showBefore, !selHidden || !draft.isEmpty { fitSelection(fitted.size) }
                if !showBefore && (!marks.isEmpty || hoverPatch != nil) {
                    MarksView(marks: marks, patch: hoverPatch)
                        .frame(width: fitted.width, height: fitted.height)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: fitted.width, height: fitted.height)
            .scaleEffect(max(1, pinchScale), anchor: zoomAnchor)
            .position(x: fitted.midX, y: fitted.midY)
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()   // while pinching, the enlarged preview stays inside its panel
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active(let p) = phase, fitted.width > 0, fitted.height > 0 {
                    hoverPoint = UnitPoint(x: min(1, max(0, (p.x - fitted.minX) / fitted.width)),
                                           y: min(1, max(0, (p.y - fitted.minY) / fitted.height)))
                    if wantsMouse { mouseCursor.set() }
                    onHover?(CGPoint(x: (p.x - fitted.minX) / fitted.width, y: (p.y - fitted.minY) / fitted.height))
                } else {
                    onHover?(nil)
                }
            }
            .gesture(
                MagnificationGesture()
                    .onChanged { v in
                        if pinchScale == 1 { zoomAnchor = hoverPoint ?? .center }
                        pinchScale = v
                    }
                    .onEnded { value in
                        if value > 1.02 { zoomFromFit(by: value, fitted: fitted) }
                        pinchScale = 1
                    }
            )
            .simultaneousGesture(fitDrag(fitted), including: wantsMouse ? .all : .subviews)
        }
        .padding(8)
    }

    /// The zoomed preview; selection and clicks go through the zoom view, so zooming keeps working.
    private func zoomView(_ img: CGImage) -> some View {
        var draw: ((CGRect) -> Void)? = nil
        if selection != nil && !showBefore && (!selHidden || !draft.isEmpty) {
            // plain copies: the drawing runs in AppKit and must not read SwiftUI state
            let unit = outlinePath(CGRect(x: 0, y: 0, width: 1, height: 1)).cgPath
            let dim = draft.isEmpty ? selPreview?.image : nil
            let fraction = CGFloat(1 - outsideVisibility)
            draw = { r in Self.drawSelection(r, outline: unit, dim: dim, fraction: fraction) }
        }
        if !showBefore && (!marks.isEmpty || hoverPatch != nil) {
            let previous = draw, mk = marks, patch = hoverPatch
            draw = { r in
                previous?(r)
                Self.drawMarks(r, marks: mk, patch: patch)
            }
        }
        var input: ZoomInput? = nil
        if wantsMouse { input = ZoomInput(cursor: mouseCursor, handler: { e in self.mouse(e) }, hover: onHover) }
        // the zoom is kept for the original's size, so a preview copy of another size shows at the same
        // size on screen (switching Original/Preview or the preview size does not make it jump)
        let k = displayScale(img)
        let m = $magnification
        let shown = Binding<CGFloat>(get: { m.wrappedValue * k }, set: { m.wrappedValue = $0 / k })
        return ZoomableImage(image: img, magnification: shown, center: $center, overlay: draw, input: input,
                             keepsPlace: true, fit: $zoomFit)
    }

    private struct SelectionKey: Equatable {
        var selection: SelectionMask?
        var width: Int
        var height: Int
        var signature: Float
    }

    /// Changes when the selection or the image it is worked out on changes (a few sampled pixels stand
    /// for the image, so an applied edit is noticed).
    private var selectionKey: SelectionKey {
        var sig: Float = 0
        if let px = selectionImage?.pixels, !px.isEmpty {
            for k in 0..<64 { sig += px[(k &* 7919) % px.count] }
        }
        return SelectionKey(selection: selection?.wrappedValue, width: selectionImage?.width ?? 0,
                            height: selectionImage?.height ?? 0, signature: sig)
    }

    private func refreshSelection() async {
        guard let s = selection?.wrappedValue, !s.isEmpty, let img = selectionImage else {
            selPreview = nil
            return
        }
        try? await Task.sleep(nanoseconds: 30_000_000)
        if Task.isCancelled { return }
        let pv = await Task.detached { SelectionPreview.make(s, for: img) }.value
        if Task.isCancelled { return }
        selPreview = pv
    }

    @ViewBuilder private var selectionBar: some View {
        if let selection {
            SelectionToolbar(selection: selection, tool: $selTool, hidden: selHidden && hasSelection,
                             rectangleOnly: rectangleOnly,
                             accessory: selectionAccessory, brushTools: brushBar?.tools ?? [],
                             activeBrush: brushBar?.active, brushControls: brushBar?.controls, brushInfo: brushBar?.info)
            Divider()
        }
    }

    /// A spot on the preview as a fraction of the image (nil outside it), for Fit and for the zoomed view.
    private func imagePoint(_ loc: CGPoint, in size: CGSize, image img: CGImage) -> CGPoint? {
        let iw = CGFloat(img.width), ih = CGFloat(img.height)
        guard iw > 0, ih > 0 else { return nil }
        var u: CGFloat, v: CGFloat
        if zoomFit {
            // the fitted image sits inside an 8-point margin
            let w = size.width - 16, h = size.height - 16
            let k = min(w / iw, h / ih)
            let dw = iw * k, dh = ih * k
            let ox = 8 + (w - dw) / 2, oy = 8 + (h - dh) / 2
            u = (loc.x - ox) / dw; v = (loc.y - oy) / dh
        } else {
            let k = magnification * displayScale(img)
            u = center.x + (loc.x - size.width / 2) / (k * iw)
            v = center.y + (loc.y - size.height / 2) / (k * ih)
        }
        guard u >= 0, u <= 1, v >= 0, v <= 1 else { return nil }
        return CGPoint(x: u, y: v)
    }

    /// The actions applied with this tool, and those that can be redone.
    @ViewBuilder private var toolHistory: some View {
        let done = proc.applied(tool)
        let undone = proc.redoable(tool)
        if !done.isEmpty || !undone.isEmpty {
            Divider()
            SectionTitle("Applied with this tool")
            ForEach(Array(done.enumerated()), id: \.offset) { i, op in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(i + 1).").monospacedDigit().foregroundStyle(.secondary)
                    Text(op.summary).font(.callout)
                }
            }
            ForEach(Array(undone.reversed().enumerated()), id: \.offset) { _, op in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "arrow.uturn.forward").foregroundStyle(.secondary)
                    Text(op.summary).font(.callout).foregroundStyle(.secondary).strikethrough()
                }
                .help(LS("Undone; Redo applies it again"))
            }
        }
    }

    init(title: String, subtitle: String, before: CGImage?, after: CGImage?, computing: Bool,
         afterLabel: String = "Preview", tool: ProcDialog, applying: Bool,
         onUndo: @escaping () -> Void, onRedo: @escaping () -> Void,
         onReset: @escaping () -> Void, onApply: @escaping () -> Void, header: AnyView? = nil,
         clipping: Binding<Bool>? = nil, cancellablePreview: Bool = false,
         @ViewBuilder overlay: () -> Overlay, @ViewBuilder controls: () -> Controls) {
        self.header = header
        self.clipping = clipping
        self.cancellablePreview = cancellablePreview
        self.title = title
        self.subtitle = subtitle
        self.before = before
        self.after = after
        self.computing = computing
        self.afterLabel = afterLabel
        self.tool = tool
        self.applying = applying
        self.onUndo = onUndo
        self.onRedo = onRedo
        self.onReset = onReset
        self.onApply = onApply
        self.overlay = overlay()
        self.controls = controls()
    }

    var body: some View {
        VStack(spacing: 0) {
            ToolWindowBehavior().frame(width: 0, height: 0)
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.title3.bold())
                Text(subtitle).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            Divider()
            selectionBar
            HStack(spacing: 0) {
              VStack(spacing: 0) {
                if let header {
                    header
                    Divider()
                }
                ZStack {
                    Color(nsColor: .underPageBackgroundColor)
                    if let img = (showBefore ? before : after) ?? before {
                        // one view for Fit and zoom (drawn by the graphics chip): leaving Fit never swaps it
                        zoomView(img)
                    }
                    GeometryReader { geo in
                        Color.clear
                            .onAppear { areaSize = geo.size }
                            .onChange(of: geo.size) { areaSize = $0 }
                    }
                    .allowsHitTesting(false)
                    if !showBefore { overlay }
                    VStack {
                        HStack {
                            Text(showBefore ? LS("Original") : afterLabel)
                                .font(.caption.bold())
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Color.black.opacity(0.6), in: Capsule())
                                .foregroundStyle(.white)
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(10)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .processingOverlay(computing || applying || before == nil, detail: applying ? proc.busy : nil,
                                   cancellableJob: applying || (computing && cancellablePreview))
                .clipped()
                .onHover { overPreview = $0 }
              }
                PanelResizeHandle(width: $panelWidth, minWidth: minPanelWidth, maxWidth: Self.maxPanelWidth)
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        controls
                        toolHistory
                    }
                    .modifier(AlignedValueRows(panelWidth: shownPanelWidth, minPanelWidth: $minPanelWidth))
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: shownPanelWidth)
            }
            Divider()
            HStack {
                IToggle("Show original", isOn: $showBefore)
                    .help(LS("Compare the preview with the image before this tool. Hold the space bar to see the original; release it to return to the preview."))
                if let clipping {
                    Divider().frame(height: 18)
                    IToggle("Show clipping (C)", isOn: clipping)
                        .help(LS("Marks clipped pixels in the preview: red at full white, blue at pure black. The share of each is shown in the preview's label."))
                        .onKey("c") { clipping.wrappedValue.toggle() }
                }
                Divider().frame(height: 18)
                HStack(spacing: 4) {
                    Button(LS("Fit")) { zoomFit = true }
                        .buttonStyle(.bordered)
                        .tint(zoomFit ? .accentColor : nil)
                    Button { setZoom(currentZoom / 2) } label: { Image(systemName: "minus.magnifyingglass") }
                    Text(zoomFit ? LS("Fit") : "\(Int((magnification * pixelScale * 100).rounded())) %")
                        .monospacedDigit()
                        .frame(minWidth: 52)
                        .help(LS("Zoom: pinch on the trackpad, or hold ⌘ and scroll. Drag to move around. 100 % = full image resolution."))
                    Button { setZoom(currentZoom * 2) } label: { Image(systemName: "plus.magnifyingglass") }
                    Button("1:1") { setZoom(1 / pixelScale) }
                        .help(LS("Full image resolution (the preview is a reduced copy, so this is as close as it gets)"))
                }
                .fixedSize()
                .layoutPriority(1)
                .disabled(before == nil)
                Spacer()
                Button(action: onUndo) {
                    Label(LS("Undo"), systemImage: "arrow.uturn.backward")
                }
                .help(LS("Undo the last action applied with this tool"))
                .keyboardShortcut("z", modifiers: .command)
                .disabled(applying || !proc.canUndo(tool))
                Button(action: onRedo) {
                    Label(LS("Redo"), systemImage: "arrow.uturn.forward")
                }
                .help(LS("Re-apply the last undone action of this tool"))
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(applying || !proc.canRedo(tool))
                Button(LS("Reset"), action: onReset)
                    .help(LS("Reset the sliders (applied actions stay)"))
                Button(LS("Close")) { closeWindow() }
                    .keyboardShortcut(.cancelAction)
                Button(LS("Apply"), action: onApply)
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(applying || proc.busy != nil)
            }
            .padding(12)
            ShortcutFooter(items: Shortcuts.tool(tool, selection: selection != nil))
        }
        .frame(minWidth: 980, maxWidth: .infinity, minHeight: 620, maxHeight: .infinity)
        // the cursor's + / − follows Shift, Control and Option as they are pressed and released
        .onModifierFlags { f in
            let held = f.intersection([.shift, .control, .option])
            heldFlags = held
            if overPreview && wantsMouse { cursor(for: held).set() }
        }
        .holdSpace { showBefore = $0 }   // hold space: original, release: preview
        // Esc removes the selection first (the Close button's Esc is taken only while there is one)
        .onKey("\u{1b}", enabled: hasSelection || !draft.isEmpty) {
            draft = []
            if let selection { selection.wrappedValue.clear() }
            selHidden = false
        }
        // then Esc puts the brush away
        .onKey("\u{1b}", enabled: brushActive && !hasSelection && draft.isEmpty) {
            if let b = brushBar { b.active.wrappedValue = nil }
        }
        // arming the colour picker puts the selection tools aside (clicks then pick) and hides the
        // selection, which stays in force; choosing a selection tool shows it again and disarms the picker
        .onChange(of: pickActive) { on in
            if on {
                if selTool != .none { selTool = .none }
                if hasSelection { selHidden = true }
            }
        }
        .onChange(of: selTool) { t in
            guard t != .none else { return }
            selHidden = false
            if pickActive { onPickCancel?() }
        }
        .task(id: selectionKey) { await refreshSelection() }
        .onAppear {
            if rectangleOnly { selTool = .rectangle }
            proc.beginSession(tool)
        }
        .onDisappear {
            // The window closing ends this round of edits: its actions can no longer be undone here;
            // write the results to disk and free memory.
            proc.endSession(tool)
            Task { await proc.flush() }
        }
        .onChange(of: magnification) { m in
            if !zoomFit, m < fitMagnification * 0.97 { zoomFit = true }
        }
    }
}

/// Makes a tool window open over the main window wherever that is, in full screen too: it joins the
/// current Space as a helper window (never a full-screen Space of its own, which made macOS switch away
/// from the main window when a tool window had once been put in full screen or on another Space).
struct ToolWindowBehavior: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let w = window else { return }
            if w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) }
            w.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace, .fullScreenDisallowsTiling]
        }
    }
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Closes the tool window the user is working in.
@MainActor func closeWindow() {
    NSApp.keyWindow?.close()
}

struct RevKey<P: Equatable>: Equatable {
    let params: P
    let rev: Int
}

struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        HStack(spacing: 6) {
            Text(LS(text).uppercased())
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            if let t = HelpTexts.lookup(text) { InfoButton(text: t).controlSize(.small) }
        }
        .padding(.top, 4)
    }
}

/// Label, numeric field and slider on one line (PixInsight style).
/// What the value-row labels of one tool need: on one line, and in at most two lines (wrapped between words).
struct LabelNeed: Equatable {
    var oneLine: CGFloat = 0
    var twoLines: CGFloat = 0
}

struct ValueLabelWidthKey: PreferenceKey {
    static var defaultValue = LabelNeed()
    static func reduce(value: inout LabelNeed, nextValue: () -> LabelNeed) {
        let n = nextValue()
        value = LabelNeed(oneLine: max(value.oneLine, n.oneLine), twoLines: max(value.twoLines, n.twoLines))
    }
}

private struct ValueLabelWidthEnv: EnvironmentKey { static let defaultValue: CGFloat = 0 }
extension EnvironmentValues {
    var valueLabelWidth: CGFloat {
        get { self[ValueLabelWidthEnv.self] }
        set { self[ValueLabelWidthEnv.self] = newValue }
    }
}

/// Lines up the value rows of a settings panel: every label gets the same width, as much as the panel
/// allows up to what the widest label needs on one line, and never less than the two-line width of the
/// widest label. Reports the narrowest panel at which no label needs a third line.
struct AlignedValueRows: ViewModifier {
    /// The panel's width (including its padding).
    let panelWidth: CGFloat
    @Binding var minPanelWidth: CGFloat
    @State private var need = LabelNeed()

    /// Everything in a row except the label: spacing, number field, a usable slider, ⓘ, and the panel padding.
    static let rowRest: CGFloat = 8 + 64 + 8 + 110 + 8 + 22 + 32

    func body(content: Content) -> some View {
        let available = panelWidth - Self.rowRest
        let width = need.oneLine > 0 ? min(need.oneLine, max(need.twoLines, available)) : 0
        content
            .environment(\.valueLabelWidth, width)
            .onPreferenceChange(ValueLabelWidthKey.self) { n in
                if n != need { need = n }
                let m = max(360, ceil(n.twoLines + Self.rowRest))
                if abs(m - minPanelWidth) > 0.5 { minPanelWidth = m }
            }
    }
}

struct ValueRow: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var digits = 3
    var labelWidth: CGFloat = 130
    var help: String? = nil

    @Environment(\.valueLabelWidth) private var sharedWidth

    /// The label's width on one line (at most 180 pt), and the narrowest width at which it fits in two
    /// lines without breaking a word. Words are split at spaces and after hyphens, as the text wraps.
    static func need(_ text: String) -> LabelNeed {
        guard !text.isEmpty else { return LabelNeed() }
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        func w(_ t: String) -> CGFloat { ceil((t as NSString).size(withAttributes: [.font: font]).width) + 8 }
        // pieces the text may wrap between
        var pieces: [String] = []
        for word in text.split(separator: " ") {
            let parts = word.split(separator: "-", omittingEmptySubsequences: false)
            for (i, p) in parts.enumerated() { pieces.append(i < parts.count - 1 ? p + "-" : String(p)) }
        }
        func join(_ ps: ArraySlice<String>) -> String {
            var t = ""
            for p in ps { t += (t.isEmpty || t.hasSuffix("-")) ? p : " " + p }
            return t
        }
        let longest = pieces.map(w).max() ?? 0
        var two = w(text)
        if pieces.count > 1 {
            for k in 1..<pieces.count {
                two = min(two, max(w(join(pieces[..<k])), w(join(pieces[k...]))))
            }
        }
        let one = max(min(w(text), 180), longest)
        return LabelNeed(oneLine: one, twoLines: min(max(two, longest), one))
    }

    private var width: CGFloat {
        guard labelWidth > 0 else { return 0 }
        let n = Self.need(LS(label))
        // in a tool's panel: the panel's shared width; elsewhere: the label's own one-line width
        return sharedWidth > 0 ? max(sharedWidth, min(labelWidth, n.oneLine)) : max(labelWidth, n.oneLine)
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(LS(label))
                .frame(width: width, alignment: .trailing)
                .lineLimit(2)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .preference(key: ValueLabelWidthKey.self, value: labelWidth > 0 ? Self.need(LS(label)) : LabelNeed())
            TextField("", value: Binding(get: { value }, set: { value = min(range.upperBound, max(range.lowerBound, $0)) }),
                      format: .number.precision(.fractionLength(digits)))
                .multilineTextAlignment(.trailing)
                .frame(width: 64)
            Slider(value: $value, in: range)
            if let t = help.map({ LS($0) }) ?? HelpTexts.lookup(label) { InfoButton(text: t) }
        }
        .help(help.map({ LS($0) }) ?? HelpTexts.lookup(label) ?? "")
    }
}

// MARK: - NarrowbandNormalization dialog

struct NBNDialog: View {
    @EnvironmentObject var pipe: Pipeline
    @EnvironmentObject var proc: Processor
    @State private var p = NBNParams()
    @State private var lines: NBNLines?
    @State private var original: AstroImage?
    @State private var before: CGImage?
    @State private var after: CGImage?
    @State private var computing = false
    @State private var applying = false
    @State private var baseRev = 0
    /// The preview result and the settings it was made with: Apply shows it at once.
    @State private var quick: (key: RevKey<NBNParams>, image: AstroImage)?
    /// Small previews of every palette with the current settings, made in memory (not saved).
    @State private var thumbs: [NBNPalette: CGImage] = [:]
    @State private var thumbsBusy = false

    /// The settings that decide the thumbnails: everything except the palette itself.
    private var thumbKey: NBNParams { var q = p; q.palette = .sho; return q }

    var body: some View {
        ToolDialogFrame(title: LS("NarrowbandNormalization"), subtitle: proc.lineSourceText,
                        before: before, after: after, computing: computing,
                        tool: .nbn, applying: applying,
                        onUndo: { history { await proc.undo(.nbn); return true } },
                        onRedo: { history { await proc.redo(.nbn); return true } },
                        onReset: {
                            let input = p.inputLayout
                            p = NBNParams()
                            p.inputLayout = input
                            if let lines { p.palette = .standard(for:lines.available) }
                        },
                        onApply: {
                            guard lines != nil else { return }
                            let params = p
                            let q = quick?.key == RevKey(params: p, rev: baseRev) ? quick?.image : nil
                            history { await proc.apply(.nbn(params), preview: q) }
                        }, header: AnyView(paletteStrip)) {
            EmptyView()
        } controls: {
            if !proc.usesLineFiles && !proc.colourImage {
                Picker("Input line order",selection:$p.inputLayout) {
                    Text(proc.inputLineOrder.map { "Detected \($0)" } ?? "Choose input order…").tag(nil as String?)
                    ForEach(NBNInputLayout.choices,id:\.self) { code in Text(code).tag(Optional(code)) }
                }
                .info("Physical line order in the loaded image. HOO means red is Hα and green/blue are O III. The palette below controls the output.")
                if lines == nil, p.inputLayout == nil, proc.inputLineOrder == nil {
                    Text("Choose the input line order to load the narrowband channels.")
                        .font(.caption).foregroundStyle(.orange)
                } else if lines == nil, p.inputLayout != nil {
                    Text("Choose an input layout that matches the loaded image.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 8) {
                Text(LS("Palette:")).frame(width: 130, alignment: .trailing)
                Text(LS(p.palette.rawValue)).font(.headline)
                    .info(key: "Palette")
            }
            Text(p.palette.help + LS(" · choose a palette from the previews above the image."))
                .font(.caption).foregroundStyle(.secondary).padding(.leading, 138)
                .fixedSize(horizontal: false, vertical: true)
            if p.palette == .ratio {
                Text(p.ratioLUT.isEmpty ? LS("No colour table learned yet: shown as SHO. Run Match Reference to learn one from a reference image.")
                                        : LS("Colour table learned from a reference ({0}×{1} ratios × {2} brightness levels). Boosts and the shadow point change the ratios it looks up.", RatioLUT.nu, RatioLUT.nv, RatioLUT.ng))
                    .font(.caption).foregroundStyle(p.ratioLUT.isEmpty ? Color.orange : Color.secondary).padding(.leading, 138)
            }
            if p.palette == .custom {
                GroupBox(LS("Custom mix")) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(0..<3, id: \.self) { row in
                            let ch = ["Red", "Green", "Blue"][row]
                            ForEach(0..<3, id: \.self) { col in
                                ValueRow(label: "\(ch) ← \(["SII", "Hα", "OIII"][col]):", value: $p.mix[row * 3 + col],
                                         range: -1.5...4, help: "How much of this gas goes into the \(ch.lowercased()) channel. Higher: that gas shows more in \(ch.lowercased()); 0: not at all; negative: it is subtracted, which removes \(ch.lowercased()) where that gas is strong.")
                            }
                            if row < 2 { Divider() }
                        }
                        Divider()
                        ForEach(0..<3, id: \.self) { c in
                            ValueRow(label: "\(["Red", "Green", "Blue"][c]) offset:", value: $p.mixOffset[c],
                                     range: -0.5...0.5, help: "A constant added to this whole channel. Positive brightens it everywhere (also the background, which may then get a colour cast); negative darkens it.")
                        }
                        if p.mixQuad.count == 18 {
                            HStack {
                                Text(LS("Includes curved terms fitted by Match Reference (colour changes with brightness)."))
                                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                Button(LS("Remove")) { p.mixQuad = [] }
                            }
                        }
                        Button(LS("Reset to SHO")) {
                            p.mix = NBNParams().mix
                            p.mixOffset = [0, 0, 0]
                            p.mixQuad = []
                        }
                    }
                    .padding(4)
                }
            }
            GroupBox(LS("Line black points")) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(0..<3, id: \.self) { k in
                        ValueRow(label: ["SII:", "Hα:", "OIII:"][k], value: Binding(
                            get: { p.lineBlack.count == 3 ? p.lineBlack[k] : 0 },
                            set: { v in
                                if p.lineBlack.count != 3 { p.lineBlack = [0, 0, 0] }
                                p.lineBlack[k] = v
                            }), range: 0...0.8,
                            help: LS("Raises this line's black point: it then only adds colour where its signal is strong (e.g. SII only on the bright edges, not in the faint gas)."))
                    }
                }
                .padding(4)
            }
            HStack(spacing: 8) {
                Text(LS("Lightness:")).frame(width: 130, alignment: .trailing)
                Picker("", selection: $p.lightness) {
                    ForEach(NBNLightness.allCases) { Text(LS($0.rawValue)).tag($0) }
                }
                .labelsHidden()
                .frame(width: 160)
                .info(key: "Lightness")
            }
            .help(LS("Replace the lightness with that of the original image, of one line, or of a mix of the lines"))
            if p.lightness == .mix {
                GroupBox(LS("Lightness line mix")) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(0..<3, id: \.self) { k in
                            ValueRow(label: ["SII:", "Hα:", "OIII:"][k] , value: Binding(
                                get: { p.lightMix.count == 3 ? p.lightMix[k] : NBNParams().lightMix[k] },
                                set: { v in
                                    if p.lightMix.count != 3 { p.lightMix = NBNParams().lightMix }
                                    p.lightMix[k] = v
                                }), range: 0...1.5,
                                help: "How much this gas contributes to the brightness of the result. Higher: areas where this gas is strong become brighter; the colours are not changed.")
                        }
                    }
                    .padding(4)
                }
            }

            GroupBox(LS("Synthetic green blend")) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text(LS("Blend mode:")).frame(width: 130, alignment: .trailing)
                        Picker("", selection: $p.blendMode) {
                            ForEach(NBNBlendMode.allCases) { Text(LS($0.rawValue)).tag($0) }
                        }
                        .labelsHidden()
                        .frame(width: 160)
                        .info((HelpTexts.lookup("Blend mode") ?? "") + "\n\n" + p.blendMode.rawValue + ": " + p.blendMode.help)
                    }
                    ValueRow(label: "Blend amount:", value: $p.blendAmount, range: 0...1)
                }
                .padding(4)
            }
            .disabled(!p.palette.usesSyntheticGreen)

            GroupBox(LS("Channel controls")) {
                VStack(alignment: .leading, spacing: 8) {
                    ValueRow(label: "SCNR:", value: $p.scnr, range: 0...1)
                    ValueRow(label: "Hα midtone boost:", value: $p.haMidtoneBoost, range: 0...1,
                             help: LS("Brightens hydrogen nebulosity above the Hα background before mixing the palette. The Hα sky and white point stay fixed. In HOO, this lifts the red signal while leaving the O III input alone."))
                        .disabled(lines?.available.contains(.H) != true)
                    ValueRow(label: "OIII boost:", value: $p.oiiiBoost, range: 0.25...4)
                    ValueRow(label: "SII boost:", value: $p.siiBoost, range: 0.25...4)
                }
                .padding(4)
            }

            GroupBox(LS("Adjustments")) {
                VStack(alignment: .leading, spacing: 8) {
                    ValueRow(label: "Shadow point:", value: $p.shadowPoint, range: 0...1)
                    ValueRow(label: "Highlight reduction:", value: $p.highlightReduction, range: 0.5...4)
                    ValueRow(label: "Brightness:", value: $p.brightness, range: 0.5...4)
                }
                .padding(4)
            }

            GroupBox(LS("Clipping protection")) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text(LS("Bright colours:")).frame(width: 130, alignment: .trailing)
                        Picker("", selection: $p.protection) {
                            ForEach(ColorProtection.allCases) { Text(LS($0.rawValue)).tag($0) }
                        }
                        .labelsHidden()
                        .frame(width: 180)
                        .info((HelpTexts.lookup("Bright colours") ?? "") + "\n\n" + p.protection.rawValue + ": " + p.protection.help)
                    }
                    ValueRow(label: "Shoulder knee:", value: $p.knee, range: 0.5...0.98)
                        .disabled(p.protection != .colour && p.protection != .soft)
                    Text(p.protection.help)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(4)
            }

            Text(LS("Normalization follows VeraLux Alchemy: SII and OIII are shifted so their background matches Hα's, then scaled about that background so their signal strength (99.5th percentile − median) matches Hα's. The boosts multiply that gain. Shadow point 0 keeps the background; 1 moves the black point to Hα's noise floor."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear {
            p = proc.nbn
            if pipe.hoOnly && !p.palette.usesSyntheticGreen && !proc.everApplied(.nbn) { p.palette = .hoo }
        }
        .onDisappear { before = nil; after = nil; quick = nil }   // release the kept images when the tool closes
        .task { await loadBase() }
        .task(id:p.inputLayout) {
            let input = p.inputLayout
            lines = nil
            after = nil
            quick = nil
            thumbs = [:]
            let loaded = await proc.previewLines(inputLayout:input)
            guard !Task.isCancelled else { return }
            if let loaded, !p.palette.supports(loaded.available) { p.palette = .standard(for:loaded.available) }
            lines = loaded
            baseRev += 1
        }
        .task(id: RevKey(params: thumbKey, rev: baseRev)) {
            guard let lines, baseRev > 0 else { return }
            try? await Task.sleep(nanoseconds: 150_000_000)
            if Task.isCancelled { return }
            thumbsBusy = true
            let base = p
            let small = lines.downsampled(maxSide: 220)
            let smallOrig: AstroImage? = original.map { Preview.downsample($0, maxSide: 220) }
            let made = await Task.detached { () -> [(NBNPalette, AstroImage)] in
                NBNPalette.allCases.filter { $0.supports(lines.available) }.map { pal -> (NBNPalette, AstroImage) in
                    var q = base; q.palette = pal
                    let o: AstroImage? = (smallOrig?.width == small.width && smallOrig?.height == small.height) ? smallOrig : nil
                    return (pal, NBNOp.apply(small, original: o, q))
                }
            }.value
            if Task.isCancelled { return }
            var out: [NBNPalette: CGImage] = [:]
            for (pal, img) in made { if let cg = await renderPlain(img) { out[pal] = cg } }
            thumbs = out
            thumbsBusy = false
        }
        .task(id: RevKey(params: p, rev: baseRev)) {
            guard let lines, baseRev > 0 else { return }
            try? await Task.sleep(nanoseconds: 60_000_000)
            if Task.isCancelled { return }
            computing = true
            let params = p, orig = original, rev = baseRev
            let img = await Task.detached { NBNOp.apply(lines, original: orig, params) }.value
            if Task.isCancelled { return }
            quick = (RevKey(params: params, rev: rev), img)
            after = await renderPlain(img)
            computing = false
        }
    }

    /// The 14 palettes as small previews, 7 × 2, above the main preview; a click chooses one.
    private var paletteStrip: some View {
        let cols: [GridItem] = Array(repeating: GridItem(.flexible(), spacing: 6), count: 7)
        return LazyVGrid(columns: cols, spacing: 6) {
            ForEach(NBNPalette.allCases.filter { pal in lines.map { pal.supports($0.available) } ?? ![.soo,.shh,.monoH,.monoS,.monoO].contains(pal) }) { pal in
                paletteCell(pal)
            }
        }
        .padding(8)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func paletteCell(_ pal: NBNPalette) -> some View {
        let selected: Bool = p.palette == pal
        return Button { p.palette = pal } label: {
            VStack(spacing: 2) {
                ZStack {
                    Rectangle().fill(Color.black.opacity(0.85))
                    if let cg = thumbs[pal] {
                        Image(decorative: cg, scale: 1).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        Image(systemName: "photo").foregroundStyle(.secondary)
                    }
                }
                .frame(height: 58)
                .frame(maxWidth: .infinity)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4)
                    .stroke(selected ? Color.accentColor : Color.white.opacity(0.15), lineWidth: selected ? 2.5 : 1))
                Text(LS(pal.rawValue))
                    .font(.caption2.weight(selected ? .bold : .regular))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(selected ? Color.accentColor : Color.primary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(pal.help)
    }

    private func loadBase() async {
        original = await proc.dialogImage()
        // "Original" for NarrowbandNormalization is always the LRGB combination from step 10,
        // also after Apply; it is kept while this window is open.
        if before == nil { before = await renderPlain(await proc.originalDialogImage()) }
        baseRev += 1
    }

    /// Runs an apply / undo / redo, then refreshes the preview from the new current image.
    private func history(_ action: @escaping () async -> Bool) {
        applying = true
        Task {
            _ = await action()
            await loadBase()
            applying = false
        }
    }
}

// MARK: - Curves dialog

struct CurvesDialog: View {
    @EnvironmentObject var proc: Processor
    @State private var p = CurvesParams()
    /// "Show clipping" (shared with Local Contrast & Texture, remembered).
    @AppStorage("toolClipping") private var toolClipping = false
    @State private var clipShare: String?
    @State private var domain: CurveDomain = .rgbk
    @State private var selected: Int?
    @State private var base: AstroImage?
    @State private var before: CGImage?
    @State private var after: CGImage?
    @State private var histogram: [Float] = []
    @State private var computing = false
    @State private var showMask = false
    @State private var maskImage: CGImage?
    @State private var applying = false
    @State private var baseRev = 0
    @State private var quick: (key: RevKey<CurvesParams>, image: AstroImage)?

    private var points: Binding<[CurvePoint]> {
        Binding(get: { p.points(domain) }, set: { p.curves[domain] = $0 })
    }

    private var curveColor: NSColor {
        switch domain {
        case .red: return .systemRed
        case .green: return .systemGreen
        case .blue: return .systemBlue
        case .chrominance: return .systemPurple
        case .saturation: return .systemOrange
        default: return .white
        }
    }

    var body: some View {
        ToolDialogFrame(title: LS("Curves"), subtitle: LS("Spline-based photometric sculpting"),
                        before: before, after: showMask ? maskImage : after, computing: computing,
                        afterLabel: showMask ? "Mask (white = curves applied)" : (toolClipping ? LS("Preview") + (clipShare.map { " · " + $0 } ?? "") : "Preview"),
                        tool: .curves, applying: applying,
                        onUndo: { history { await proc.undo(.curves); return true } },
                        onRedo: { history { await proc.redo(.curves); return true } },
                        onReset: { p.curves = [:]; selected = nil },
                        onApply: { apply() }, clipping: $toolClipping) {
            EmptyView()
        } controls: {
            SectionTitle("Curve Domain")
            IPicker("Domain", selection: $domain) {
                ForEach(CurveDomain.allCases) { d in
                    Text(p.isIdentity(d) ? LS(d.rawValue) : LS(d.rawValue) + "  •").tag(d)
                }
            }
            .help(LS("• marks domains whose curve has been changed"))

            SectionTitle("Curve")
            // a square as wide as the settings panel (which can be resized)
            CurveEditor(points: points, histogram: histogram, color: curveColor, selected: $selected)
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(LS("Drag the curve to add or move points. Right-click an interior point to remove it."))
                .font(.caption)
                .foregroundStyle(.secondary)
            if let i = selected, i < points.wrappedValue.count {
                HStack(spacing: 8) {
                    Text(LS("Input"))
                    TextField("", value: pointBinding(i, \.x), format: .number.precision(.fractionLength(4)))
                        .frame(width: 70)
                    Text(LS("Output"))
                    TextField("", value: pointBinding(i, \.y), format: .number.precision(.fractionLength(4)))
                        .frame(width: 70)
                }
            }
            HStack {
                Button(LS("Reset curve")) {
                    p.curves[domain] = nil
                    selected = nil
                }
                Button(LS("Reset all curves")) {
                    p.curves = [:]
                    selected = nil
                }
            }

            SectionTitle("Luminance Range")
            IToggle("Enable Range Limiting", isOn: $p.rangeEnabled)
                .help(LS("Apply the curves only to pixels in a brightness range"))
            Group {
                ValueRow(label: "Range Min", value: $p.rangeMin, range: 0...1, labelWidth: 80)
                ValueRow(label: "Range Max", value: $p.rangeMax, range: 0...1, labelWidth: 80)
                ValueRow(label: "Feather", value: $p.feather, range: 0...1, labelWidth: 80)
                IToggle("Show mask (M)", isOn: $showMask)
                    .help(LS("Show the range mask in the preview: white = curves fully applied, black = untouched. Shortcut: M"))
                    .onKey("m", enabled: p.rangeEnabled || p.colourRange.enabled || !p.selection.isEmpty) { showMask.toggle() }
            }
            .disabled(!p.rangeEnabled)

            SectionTitle("Colour Range")
            ColourRangeEditor(range: $p.colourRange, showMask: $showMask, what: "curves")
        }
        .selecting($p.selection, image: base)
        .onAppear {
            var start = proc.curves
            start.curves = [:]
            start.selection.clear()
            p = start
        }
        .onChange(of: domain) { _ in selected = nil }
        .onDisappear { before = nil; after = nil; quick = nil }   // release the kept images when the tool closes
        .task { await loadBase() }
        .onChange(of: p.rangeEnabled) { on in if !on && !p.colourRange.enabled { showMask = false } }
        .onChange(of: p.colourRange.enabled) { on in if !on && !p.rangeEnabled { showMask = false } }
        .task(id: RevKey(params: MaskKey(on: showMask, rangeOn: p.rangeEnabled, min: p.rangeMin, max: p.rangeMax, feather: p.feather, colour: p.colourRange, selection: p.selection), rev: baseRev)) {
            guard showMask, let b = base else { return }
            let params = p
            let m = await Task.detached { CurvesOp.mask(b, params) }.value
            if Task.isCancelled { return }
            maskImage = await renderPlain(m)
        }
        .task(id: RevKey(params: domain, rev: baseRev)) {
            guard let b = base else { return }
            let d = domain
            histogram = await Task.detached { CurvesOp.histogram(b, domain: d) }.value
        }
        .task(id: RevKey(params: p, rev: baseRev + (toolClipping ? 1_000_000_000 : 0))) {
            guard let b = base else { return }
            try? await Task.sleep(nanoseconds: 40_000_000)
            if Task.isCancelled { return }
            computing = true
            let params = p, rev = baseRev
            let img = await Task.detached { CurvesOp.apply(b, params) }.value
            if Task.isCancelled { return }
            quick = (RevKey(params: params, rev: rev), img)
            let r = await renderClipped(img, on: toolClipping)
            after = r.image
            clipShare = r.share
            computing = false
        }
    }

    private func loadBase() async {
        base = await proc.dialogImage()
        // "Original" is the image as it was when this tool was opened, whatever has been applied since;
        // it is kept while this window is open.
        if before == nil { before = await renderPlain(base) }
        baseRev += 1
    }

    /// Bakes the current curves into the image and starts a fresh adjustment on top of it.
    private func apply() {
        let params = p
        let q = quick?.key == RevKey(params: p, rev: baseRev) ? quick?.image : nil
        history { await proc.apply(.curves(params), preview: q) }
    }

    /// Runs an apply / undo / redo, then refreshes the preview from the new current image.
    private func history(_ action: @escaping () async -> Bool) {
        applying = true
        selected = nil
        Task {
            if await action() { p.curves = [:] }
            await loadBase()
            applying = false
        }
    }

    private func pointBinding(_ i: Int, _ kp: WritableKeyPath<CurvePoint, Double>) -> Binding<Double> {
        Binding(
            get: {
                let pts = p.points(domain)
                return i < pts.count ? pts[i][keyPath: kp] : 0
            },
            set: { v in
                var pts = p.points(domain)
                guard i < pts.count else { return }
                var pt = pts[i]
                pt[keyPath: kp] = min(1, max(0, v))
                if kp == \CurvePoint.x {
                    let lo = i > 0 ? pts[i - 1].x + 0.001 : 0
                    let hi = i < pts.count - 1 ? pts[i + 1].x - 0.001 : 1
                    pt.x = min(hi, max(lo, pt.x))
                }
                pts[i] = pt
                p.curves[domain] = pts
            }
        )
    }
}

struct MaskKey: Equatable {
    var on: Bool
    /// Range Limiting on or off (switching it changes the mask even when Min and Max stay the same).
    var rangeOn: Bool = true
    var min: Double
    var max: Double
    var feather: Double
    var colour = ColourRange()
    var selection = SelectionMask()
    /// Vector Color Grading: the picked vector whose reach (spread) is part of the mask.
    var focus: Int? = nil
    var reach: [Double] = []
}

/// Controls for a colour range mask (Curves, Vector Color Grading).
struct ColourRangeEditor: View {
    @Binding var range: ColourRange
    @Binding var showMask: Bool
    let what: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            IToggle("Enable Colour Range", isOn: $range.enabled)
                .help(LS("Apply the {0} only to one range of hues (e.g. only the blue gas or only the golden edges), whatever their brightness. Combines with the luminance range.", what))
            Group {
                HStack(spacing: 8) {
                    ValueRow(label: "Hue", value: $range.center, range: 0...360, digits: 0, labelWidth: 80)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(ColourRangeEditor.swatch(range.center))
                        .frame(width: 22, height: 16)
                }
                ValueRow(label: "Width", value: $range.width, range: 10...180, digits: 0, labelWidth: 80,
                         help: LS("How wide the selected colour range is, in degrees. Hues within half of this on either side of the centre are fully selected.\n\nWider: neighbouring colours change too. Narrower: only colours very close to the chosen hue."))
                ValueRow(label: "Feather", value: $range.feather, range: 0...90, digits: 0, labelWidth: 80,
                         help: LS("A soft edge beyond the width, in degrees: colours just outside the range are changed partly, so there are no abrupt colour borders."))
                IToggle("Show mask", isOn: $showMask)
                    .help(LS("Show the mask in the preview: white = fully applied, black = untouched"))
            }
            .disabled(!range.enabled)
        }
    }

    /// A sample colour of this Lab hue, for the swatch.
    static func swatch(_ hue: Double) -> Color {
        let h = Float(hue * .pi / 180)
        let rgb = ColorMath.rgb(60, 45 * cosf(h), 45 * sinf(h), gamma: true)
        return Color(red: Double(rgb.0), green: Double(rgb.1), blue: Double(rgb.2))
    }
}

/// Curve editor with histogram, grid and identity guide (AppKit, so right-click works).
struct CurveEditor: NSViewRepresentable {
    @Binding var points: [CurvePoint]
    var histogram: [Float]
    var color: NSColor
    @Binding var selected: Int?

    func makeNSView(context: Context) -> CurveEditorView {
        let v = CurveEditorView()
        v.onChange = { points = $0 }
        v.onSelect = { selected = $0 }
        return v
    }

    func updateNSView(_ v: CurveEditorView, context: Context) {
        v.onChange = { points = $0 }
        v.onSelect = { selected = $0 }
        if !v.isDragging && v.points != points { v.points = points }
        if v.histogram != histogram { v.histogram = histogram }
        if v.curveColor != color { v.curveColor = color }
        if v.selected != selected { v.selected = selected }
    }
}

final class CurveEditorView: NSView {
    var points: [CurvePoint] = CurvesParams.identity { didSet { needsDisplay = true } }
    var histogram: [Float] = [] { didSet { needsDisplay = true } }
    var curveColor: NSColor = .white { didSet { needsDisplay = true } }
    var selected: Int? { didSet { needsDisplay = true } }
    var onChange: (([CurvePoint]) -> Void)?
    var onSelect: ((Int?) -> Void)?
    private(set) var isDragging = false
    private var dragIndex: Int?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private var plot: CGRect { bounds.insetBy(dx: 6, dy: 6) }

    private func toView(_ p: CurvePoint) -> CGPoint {
        CGPoint(x: plot.minX + CGFloat(p.x) * plot.width, y: plot.minY + CGFloat(1 - p.y) * plot.height)
    }

    private func toCurve(_ v: CGPoint) -> CurvePoint {
        CurvePoint(x: Double(min(1, max(0, (v.x - plot.minX) / plot.width))),
                   y: Double(min(1, max(0, 1 - (v.y - plot.minY) / plot.height))))
    }

    private func nearest(_ v: CGPoint, within d: CGFloat = 8) -> Int? {
        var best: Int?
        var bestD = d
        for (i, p) in points.enumerated() {
            let q = toView(p)
            let dist = hypot(q.x - v.x, q.y - v.y)
            if dist <= bestD { bestD = dist; best = i }
        }
        return best
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let r = plot
        ctx.setFillColor(NSColor(white: 0.10, alpha: 1).cgColor)
        ctx.fill(bounds)
        // Histogram
        if histogram.count > 1 {
            let path = CGMutablePath()
            path.move(to: CGPoint(x: r.minX, y: r.maxY))
            for (i, h) in histogram.enumerated() {
                let x = r.minX + CGFloat(i) / CGFloat(histogram.count - 1) * r.width
                path.addLine(to: CGPoint(x: x, y: r.maxY - CGFloat(h) * r.height * 0.95))
            }
            path.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
            path.closeSubpath()
            ctx.addPath(path)
            ctx.setFillColor(curveColor.withAlphaComponent(0.22).cgColor)
            ctx.fillPath()
        }
        // Grid
        ctx.setStrokeColor(NSColor(white: 1, alpha: 0.12).cgColor)
        ctx.setLineWidth(1)
        for k in 1..<4 {
            let x = r.minX + r.width * CGFloat(k) / 4
            let y = r.minY + r.height * CGFloat(k) / 4
            ctx.move(to: CGPoint(x: x, y: r.minY)); ctx.addLine(to: CGPoint(x: x, y: r.maxY))
            ctx.move(to: CGPoint(x: r.minX, y: y)); ctx.addLine(to: CGPoint(x: r.maxX, y: y))
        }
        ctx.strokePath()
        ctx.setStrokeColor(NSColor(white: 1, alpha: 0.3).cgColor)
        ctx.stroke(r)
        // Identity guide
        ctx.setLineDash(phase: 0, lengths: [4, 4])
        ctx.move(to: CGPoint(x: r.minX, y: r.maxY))
        ctx.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        ctx.strokePath()
        ctx.setLineDash(phase: 0, lengths: [])
        // Curve
        let spline = AkimaSpline(points)
        let steps = max(64, Int(r.width))
        ctx.setStrokeColor(curveColor.cgColor)
        ctx.setLineWidth(2)
        for s in 0...steps {
            let x = Double(s) / Double(steps)
            let p = toView(CurvePoint(x: x, y: spline(x)))
            if s == 0 { ctx.move(to: p) } else { ctx.addLine(to: p) }
        }
        ctx.strokePath()
        // Points
        for (i, p) in points.enumerated() {
            let c = toView(p)
            let rect = CGRect(x: c.x - 5, y: c.y - 5, width: 10, height: 10)
            ctx.setFillColor((i == selected ? curveColor : NSColor(white: 0.1, alpha: 1)).cgColor)
            ctx.fillEllipse(in: rect)
            ctx.setStrokeColor(curveColor.cgColor)
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: rect)
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let v = convert(event.locationInWindow, from: nil)
        if let i = nearest(v) {
            dragIndex = i
        } else {
            // Add a point where the curve was clicked.
            let c = toCurve(v)
            var pts = points
            let insertAt = pts.firstIndex { $0.x > c.x } ?? pts.count
            if insertAt == 0 || insertAt == pts.count { return }
            if abs(pts[insertAt - 1].x - c.x) < 0.002 || abs(pts[insertAt].x - c.x) < 0.002 { return }
            pts.insert(c, at: insertAt)
            points = pts
            dragIndex = insertAt
            onChange?(pts)
        }
        isDragging = true
        selected = dragIndex
        onSelect?(dragIndex)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let i = dragIndex, i < points.count else { return }
        var c = toCurve(convert(event.locationInWindow, from: nil))
        let lo = i > 0 ? points[i - 1].x + 0.002 : 0
        let hi = i < points.count - 1 ? points[i + 1].x - 0.002 : 1
        c.x = min(hi, max(lo, c.x))
        var pts = points
        pts[i] = c
        points = pts
        onChange?(pts)
    }

    override func mouseUp(with event: NSEvent) {
        isDragging = false
        dragIndex = nil
        onChange?(points)
    }

    override func rightMouseDown(with event: NSEvent) {
        let v = convert(event.locationInWindow, from: nil)
        guard let i = nearest(v, within: 10), i > 0, i < points.count - 1 else { return }
        removePoint(i)
    }

    override func keyDown(with event: NSEvent) {
        if let i = selected, i > 0, i < points.count - 1, event.keyCode == 51 || event.keyCode == 117 {
            removePoint(i)
        } else {
            super.keyDown(with: event)
        }
    }

    private func removePoint(_ i: Int) {
        var pts = points
        pts.remove(at: i)
        points = pts
        selected = nil
        onSelect?(nil)
        onChange?(pts)
    }
}

// MARK: - Vector Color Grading dialog

struct VectraDialog: View {
    @EnvironmentObject var proc: Processor
    @State private var p = VectraParams()
    @State private var primary = true
    /// The vector of the colour picked with the eyedropper (highlighted), its sample and hue.
    @State private var picked: (vector: Int, color: Color, hue: Double, chroma: Double, second: Int?)?
    /// Where the picked spot is (0…1 of the image), for Automatic masking.
    @State private var pickedPoint: CGPoint?
    /// Hue of the picked spot as Colour Range measures it, so the range can be centred on it.
    @State private var pickedRangeHue: Double?
    /// Waiting for a click on the preview.
    @State private var picking = false
    @State private var pickNote: String?
    /// With the eyedropper: also set the luminance range to the brightness of the picked colour's areas.
    @AppStorage("vectraAutoMask") private var autoMask = false
    /// With the eyedropper: link the vectors that carry the colours around the spot, and limit to its colour family.
    @AppStorage("vectraAutoLink") private var autoLink = true
    /// The last links (with the hue limit they came with), kept while "Link neighbouring colours" is off so
    /// switching it on again restores them; forgotten by Reset and Apply.
    @State private var keptLinks: (linked: [Bool], limitEnabled: Bool, limitStart: Double, limitLength: Double)?
    @State private var base: AstroImage?
    @State private var before: CGImage?
    @State private var after: CGImage?
    @State private var scopeAfter: CGImage?
    /// The vector scope floating over the preview (movable and resizable; remembered).
    @AppStorage("vectraScopeShown") private var scopeShown = true
    /// The picked colour's vector: its reach (with Spread) is shown in the mask.
    private var maskFocus: Int? { picked?.vector ?? p.groupLead }
    /// A mask exists without Range Limiting: a picked colour (its vector or the linked vectors), a colour
    /// range or a selection.
    private var hasOtherMask: Bool { picked != nil || p.hasGroup || p.colourRange.enabled || !p.selection.isEmpty }
    /// What decides the picked vector's reach (spread, links, limit, saturation match), for the mask.
    private var maskReach: [Double] {
        let links: [Double] = p.linked.map { (on: Bool) -> Double in on ? 1.0 : 0.0 }
        let group: [Double] = [p.groupSpread, p.groupFeather, p.limitEnabled ? 1.0 : 0.0, p.limitStart, p.limitLength,
                               p.matchChroma ? 1.0 : 0.0, p.chromaCentre, p.chromaTolerance]
        return p.spread + links + group
    }
    @State private var computing = false
    @State private var showMask = false
    @State private var maskImage: CGImage?
    /// Show clipping: pixels this grading turns pure black (blue) or pure white (red).
    /// "Show clipping" (shared with Curves and Local Contrast & Texture, remembered).
    @AppStorage("toolClipping") private var toolClipping = false
    @State private var clipShare: String?
    @State private var resultRev = 0
    @State private var applying = false
    @State private var baseRev = 0
    @State private var quick: (key: RevKey<VectraParams>, image: AstroImage)?

    static let colors: [Color] = [.red, .yellow, .green, .cyan, .blue, Color(red: 1, green: 0.2, blue: 1)]

    var body: some View {
        ToolDialogFrame(title: LS("Vector Color Grading"), subtitle: LS("Vector color grading & chromatic surgery in LCH space"),
                        before: before, after: showMask ? maskImage : after, computing: computing,
                        afterLabel: showMask ? "Mask (white = grading applied)" : (toolClipping ? LS("Preview") + (clipShare.map { " · " + $0 } ?? "") : "Preview"),
                        tool: .vectra, applying: applying,
                        onUndo: { history { await proc.undo(.vectra); return true } },
                        onRedo: { history { await proc.redo(.vectra); return true } },
                        onReset: { resetAll() },
                        onApply: { apply() }, clipping: $toolClipping) {
            if scopeShown {
                FloatingScope(image: scopeAfter, params: p, focus: picked?.vector, onClose: { scopeShown = false })
            }
        } controls: {
            HStack(spacing: 8) {
                Button {
                    picking.toggle()
                    if picking { pickNote = LS("Click a spot in the preview (Fit or zoomed).") }
                } label: {
                    Label(picking ? LS("Click the image…") : LS("Pick a colour"), systemImage: "eyedropper")
                }
                .buttonStyle(.borderedProminent)
                .tint(picking ? Color.accentColor : Color.gray)
                .fixedSize()
                .info(LS("Click this, then click a spot in the preview, for example the orange gas. The colour there (averaged over a few pixels of your image) decides which vector controls it: that vector is highlighted and its tab (Primary or Secondary) opens. With Automatic masking, the brightness of the area around the spot also sets Range Limiting."))
                if let pk = picked {
                    RoundedRectangle(cornerRadius: 3).fill(pk.color).frame(width: 18, height: 18)
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.secondary.opacity(0.5)))
                    Text(LS("{0} (hue {1}°)", VectraParams.shown[pk.vector], Int(pk.hue.rounded()))).font(.caption)
                        .lineLimit(1).fixedSize()
                }
                Spacer(minLength: 0)
            }
            IToggle("Link neighbouring colours", isOn: $autoLink,
                    info: LS("With this on, picking a spot also looks at the colours in the area around it (about 3 % of the image) and links every vector that carries a real share of them, for example Blue and Magenta in a dark nebula. Linked vectors act as one colour band with one set of sliders and one Spread, and the effect is limited to the picked colour's family, so other colours such as the orange gas stay untouched. You can link and unlink vectors by hand with the chain button next to each vector."))
            IToggle("Automatic masking", isOn: $autoMask,
                    info: "With this on, picking a spot also measures how bright the area around it is (about 3 % of the image around the spot) and switches on Range Limiting (Luminance Range, further down) for exactly that brightness. Click a dark nebula and only the dark nebula is graded; click the bright gas and only the bright gas is. Turn on Show mask to check: white is graded.")
            IToggle("Enable Colour Range", isOn: $p.colourRange.enabled,
                    info: LS("The same switch as under Colour Range further down. Turned on, the grading is limited to one range of hues, centred on the colour you pick: picking a spot sets the Hue there (width and feather stay as set below). Without a picked colour it starts at the hue set below."))
            if let note = pickNote {
                Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle("Dark & bright areas")
                ValueRow(label: "Recovery", value: $p.recovery, range: -100...100, digits: 0, labelWidth: 80,
                         help: "Positive softens dark blotches: pixels darker than their surroundings are moved part of the way toward the lightness and colour of the gas around them, the darker they are the more. Hard, nearly black holes fill in softly and their edges blend into the gas; the texture stays. Negative does the same for spots brighter than their surroundings. 0 = off.\n\nIt works whatever the colour (nearly grey cores respond too), is limited by Colour Range and the selection, but not by Range Limiting, whose brightness threshold would cut new edges into the blotches. You do not need to pick a colour for it.\n\nBefore → after (+60): black blotches with sharp edges in brown gas → dark-brown cores that fade softly into the gas.")
            }
            Picker("", selection: $primary) {
                Text(LS("Primary Vectors")).tag(true)
                Text(LS("Secondary Vectors")).tag(false)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if p.hasGroup { groupBox }
            ForEach(primary ? [0, 2, 4] : [1, 3, 5], id: \.self) { k in
                vectorRow(k)
            }

            VStack(alignment: .leading, spacing: 10) {
                SectionTitle("Protection (Neutrality Lock)")
                Text(LS("Shadow Authority (Background Lock)"))
                ValueRow(label: "", value: $p.shadowAuthority, range: 0...100, digits: 0, labelWidth: 0,
                         help: HelpTexts.lookup("Shadow Authority"))
                Text(LS("Tone protection"))
                ValueRow(label: "Shadows", value: $p.protectShadows, range: 0...100, digits: 0, labelWidth: 80,
                         help: "Keeps Brightness and Contrast from crushing dark parts to pure black, for every vector and the linked colours. Changes fade out smoothly as a pixel nears black, so the darkest cores of a dark nebula stay dark but keep their detail.\n\n0 = changes are only cut off at black (detail there can be lost); 100 = black is approached gently and never reached. Show clipping (C) marks pixels that turn pure black in blue.")
                ValueRow(label: "Highlights", value: $p.protectHighlights, range: 0...100, digits: 0, labelWidth: 80,
                         help: "Keeps Brightness and Contrast from burning bright parts to pure white. Changes fade out smoothly as a pixel nears white, so bright gas keeps its structure.\n\n0 = changes are only cut off at white; 100 = white is approached gently and never reached. Show clipping (C) marks pixels that turn pure white in red.")
            }
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle("Luminance Range")
                IToggle("Enable Range Limiting", isOn: $p.rangeEnabled)
                    .help(LS("Apply the grading only to pixels in a brightness range"))
                Group {
                    ValueRow(label: "Range Min", value: $p.rangeMin, range: 0...1, labelWidth: 80)
                    ValueRow(label: "Range Max", value: $p.rangeMax, range: 0...1, labelWidth: 80)
                    ValueRow(label: "Feather", value: $p.feather, range: 0...1, labelWidth: 80)
                    IToggle("Show mask (M)", isOn: $showMask)
                        .help(LS("Show the range mask in the preview: white = grading fully applied, black = untouched. Shortcut: M"))
                        .onKey("m", enabled: p.rangeEnabled || hasOtherMask) { showMask.toggle() }
                }
                .disabled(!p.rangeEnabled)
            }
            VStack(alignment: .leading, spacing: 10) {
            SectionTitle("Colour Range")
            ColourRangeEditor(range: $p.colourRange, showMask: $showMask, what: "grading")
            }
            SectionTitle("Vector Scope")
            IToggle("Show vector scope on the preview", isOn: $scopeShown,
                    info: "A colour wheel of the image laid over the preview: hue around the circle, saturation outward. Squares mark the six vectors; a line shows where each is rotated and how far its saturation is pushed.\n\nDrag it by its bar to move it, drag a corner handle to make it larger or smaller; its place and size are remembered. × or this switch hides it.")
        }
        .picking(picking, cancel: { picking = false; pickNote = nil }) { pt in pick(at: pt) }
        .selecting($p.selection, image: base)
        .onAppear {
            p = proc.vectra
            p.selection.clear()
            clearVectors()
        }
        .onDisappear { before = nil; after = nil; quick = nil }   // release the kept images when the tool closes
        .task { await loadBase() }
        .onChange(of: p.rangeEnabled) { on in if !on && !hasOtherMask { showMask = false } }
        // ticking Automatic masking after a colour was picked applies it to that colour straight away
        // Automatic masking on: Range Limiting for the picked spot (or ask for one); off: Range Limiting off
        .onChange(of: autoMask) { on in
            if on {
                if let pt = pickedPoint {
                    autoRange(at: pt)
                } else {
                    picking = true
                    pickNote = LS("Automatic masking: click a spot in the preview; Range Limiting is set to the brightness of the area around it.")
                }
            } else {
                p.rangeEnabled = false
                // the mask view stays on while something else still makes a mask (picked colour / linked
                // vectors, colour range, selection)
                if !hasOtherMask { showMask = false }
                if pickedPoint != nil { pickNote = LS("Automatic masking off: Range Limiting switched off.") }
            }
        }
        // Link neighbouring colours off: unlink (the links are kept); on again: the kept links come back,
        // or the vectors around the picked spot are linked
        .onChange(of: autoLink) { on in
            if on {
                if !p.hasGroup, let k = keptLinks, k.linked.contains(true) {
                    p.linked = k.linked
                    p.limitEnabled = k.limitEnabled; p.limitStart = k.limitStart; p.limitLength = k.limitLength
                    if let lead = p.groupLead { for j in 0..<6 where p.linked[j] { copyValues(from: lead, to: j) } }
                    pickNote = LS("Linked {0} again.", p.linkedVectors.map { VectraParams.shown[$0] }.joined(separator: " + "))
                } else if !p.hasGroup, let pt = pickedPoint, let k = picked?.vector {
                    autoLinkVectors(at: pt, picked: k)
                }
            } else if p.hasGroup {
                keptLinks = (p.linked, p.limitEnabled, p.limitStart, p.limitLength)
                p.linked = [Bool](repeating: false, count: 6)
                p.limitEnabled = false
                pickNote = LS("Vectors unlinked; switch Link neighbouring colours on to link them again.")
            }
        }
        // remember every link set made while linking is on
        .onChange(of: p.linked) { l in
            if autoLink && l.contains(true) { keptLinks = (l, p.limitEnabled, p.limitStart, p.limitLength) }
        }
        .onChange(of: p.colourRange.enabled) { on in
            if !on && !p.rangeEnabled && !hasOtherMask { showMask = false }
            // switched on after a colour was picked: centre the range on it
            if on, let h = pickedRangeHue { p.colourRange.center = h.rounded() }
        }
        .task(id: RevKey(params: MaskKey(on: showMask, rangeOn: p.rangeEnabled, min: p.rangeMin, max: p.rangeMax, feather: p.feather,
                                         colour: p.colourRange, selection: p.selection,
                                         focus: maskFocus, reach: maskReach), rev: baseRev)) {
            guard showMask, let b = base else { return }
            let params = p
            let focus = maskFocus
            let m = await Task.detached { VectraOp.mask(b, params, focus: focus) }.value
            if Task.isCancelled { return }
            maskImage = await renderPlain(m)
        }
        .task(id: RevKey(params: p, rev: baseRev + (toolClipping ? 1_000_000_000 : 0))) {
            guard let b = base else { return }
            try? await Task.sleep(nanoseconds: 60_000_000)
            if Task.isCancelled { return }
            computing = true
            let params = p, radius = proc.scopeRadius, rev = baseRev
            let result = await Task.detached { () -> (AstroImage, CGImage?) in
                let img = VectraOp.apply(b, params)
                return (img, VectorScope.render(img, radius: radius))
            }.value
            if Task.isCancelled { return }
            quick = (RevKey(params: params, rev: rev), result.0)
            let r = await renderClipped(result.0, on: toolClipping)
            after = r.image
            clipShare = r.share
            scopeAfter = result.1
            resultRev += 1
            computing = false
        }
    }

    /// The graded image with the pixels it newly clips marked: pure black (all channels at 0) in blue,
    /// pure white (a channel at 1) in red. Pixels that were already black or white are not marked.
    nonisolated static func clipping(_ img: AstroImage, before: AstroImage) -> (AstroImage, Int, Int) {
        var out = img
        let n = img.planeSize
        guard img.channels >= 3, before.channels >= 3 else { return (out, 0, 0) }
        var black = 0, white = 0
        let s = img.pixels, b = before.pixels
        for i in 0..<n {
            let r = s[i], g = s[n + i], bl = s[2 * n + i]
            let r0 = b[i], g0 = b[n + i], b0 = b[2 * n + i]
            let lo: Float = 0.002, hi: Float = 0.998
            if max(r, g, bl) <= lo && max(r0, g0, b0) > lo {
                out.pixels[i] = 0.1; out.pixels[n + i] = 0.35; out.pixels[2 * n + i] = 1
                black += 1
            } else if max(r, g, bl) >= hi && max(r0, g0, b0) < hi {
                out.pixels[i] = 1; out.pixels[n + i] = 0.15; out.pixels[2 * n + i] = 0.1
                white += 1
            }
        }
        return (out, black, white)
    }

    /// A spot picked in the preview: its colour (5 × 5 pixels of the image, before this tool's grading)
    /// in the tool's own LCH space decides the vector.
    private func pick(at pt: CGPoint) {
        picking = false
        guard let img = base, let spot = VectraPick.spot(img, at: pt) else {
            pickNote = LS("The image is still loading; try again in a moment.")
            return
        }
        pickedRangeHue = spot.rangeHue
        if p.colourRange.enabled { p.colourRange.center = spot.rangeHue.rounded() }
        picked = (spot.vector, Color(.sRGB, red: Double(min(1, spot.r)), green: Double(min(1, spot.g)), blue: Double(min(1, spot.b))),
                  spot.hue, spot.chroma, spot.second)
        pickedPoint = pt
        primary = spot.vector % 2 == 0
        pickNote = spot.note
        if autoLink { autoLinkVectors(at: pt, picked: spot.vector) }
        if autoMask { autoRange(at: pt) }
    }

    /// Links the vectors that carry the colours around the spot (a share of at least 35 % of the
    /// strongest), copies the picked vector's values to them, and limits the band to the colour family
    /// the spot belongs to (where the image's hue histogram falls to a valley on either side).
    private func autoLinkVectors(at pt: CGPoint, picked k: Int) {
        guard let img = base else { return }
        let note = VectraPick.autoLink(&p, img, at: pt, picked: k)
        if !note.isEmpty { pickNote = (pickNote ?? "") + note }
    }

    private func copyValues(from a: Int, to b: Int) {
        guard a != b else { return }
        p.hue[b] = p.hue[a]; p.saturation[b] = p.saturation[a]
        p.brightness[b] = p.brightness[a]; p.contrast[b] = p.contrast[a]
    }

    /// A slider value of vector k; when k is linked, setting it sets every linked vector.
    private func vb(_ kp: WritableKeyPath<VectraParams, [Double]>, _ k: Int) -> Binding<Double> {
        Binding(get: { p[keyPath: kp][k] },
                set: { v in
                    if p.linked[k] { for j in 0..<6 where p.linked[j] { p[keyPath: kp][j] = v } }
                    else { p[keyPath: kp][k] = v }
                })
    }

    private func toggleLink(_ k: Int) {
        if p.linked[k] {
            p.linked[k] = false
        } else {
            let lead = p.groupLead
            p.linked[k] = true
            if let l = lead { copyValues(from: l, to: k) }
        }
    }

    @ViewBuilder private func vectorRow(_ k: Int) -> some View {
        let name: String = VectraParams.shown[k]
        let lower: String = name.lowercased()
        let prev: String = VectraParams.shown[(k + 5) % 6].lowercased()
        let next: String = VectraParams.shown[(k + 1) % 6].lowercased()
        let isLinked: Bool = p.linked[k]
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle().fill(Self.colors[k]).frame(width: 10, height: 10)
                Text(LS("{0} Vector ({1} deg)", name, Int(VectraParams.angles[k]))).font(.headline)
                Spacer(minLength: 0)
                Button { toggleLink(k) } label: {
                    Image(systemName: isLinked ? "link.circle.fill" : "link.circle")
                        .font(.title3)
                        .foregroundStyle(isLinked ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(isLinked ? LS("Linked: moves together with the other linked vectors. Click to unlink.")
                               : LS("Link this vector to the others, so they act as one colour band"))
            }
            ValueRow(label: "Hue Shift", value: vb(\.hue, k), range: -60...60, digits: 0, labelWidth: 80,
                     help: "Turns \(lower) toward its neighbours on the colour wheel: negative toward \(prev), positive toward \(next). Up to ±60°.\n\nExample: −20 → \(lower) areas look more like \(prev). Only pixels of this colour change.")
            if isLinked {
                Text(LS("Spread: set for the linked vectors above.")).font(.caption).foregroundStyle(.secondary)
            } else {
                ValueRow(label: "Spread", value: $p.spread[k], range: 0...100, digits: 0, labelWidth: 80,
                         help: "How far this vector reaches into its neighbouring colours. At 0 it changes \(lower) itself (about ±30° of hue); higher values widen it, up to three times as wide at 100, so \(prev)- and \(next)-tinted areas are adjusted too, fading out with distance.\n\nFor an area that holds several colours (a dark nebula with blue and magenta), link those vectors instead: they then act as one band with one Spread and a limit.")
            }
            ValueRow(label: "Saturation", value: vb(\.saturation, k), range: -100...500, digits: 0, labelWidth: 80,
                     help: "Makes \(lower) colours stronger (positive) or paler (negative). +100 doubles their saturation, +500 makes it six times as strong, −100 makes them grey.\n\nBefore → after (+100): pale \(lower) gas → vivid \(lower). Very high values can bring out colour noise; check with Show original.")
            ValueRow(label: "Brightness", value: vb(\.brightness, k), range: -100...100, digits: 0, labelWidth: 80,
                     help: "Makes \(lower) areas lighter (positive) or darker (negative); grey and other colours stay as they are.\n\nBefore → after (−40): bright \(lower) gas → deeper, darker \(lower), so other colours stand out more.")
            ValueRow(label: "Contrast", value: vb(\.contrast, k), range: -100...100, digits: 0, labelWidth: 80,
                     help: "Spreads the light and dark parts of \(lower) further apart (positive) or brings them closer (negative), around the average lightness of that colour.\n\nBefore → after (+40): flat \(lower) gas → more depth and structure within it, other colours untouched.")
        }
        .padding(.vertical, 2)
        .padding(.horizontal, picked?.vector == k ? 6 : 0)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.accentColor.opacity(picked?.vector == k ? 0.15 : 0))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.accentColor, lineWidth: picked?.vector == k ? 1.5 : 0)
        )
        .animation(.easeInOut(duration: 0.2), value: picked?.vector)
    }

    /// The linked vectors: one band with one Spread, an optional limit to the colour family and an
    /// optional saturation match.
    @ViewBuilder private var groupBox: some View {
        let names: String = p.linkedVectors.map { VectraParams.shown[$0] }.joined(separator: " + ")
        let limitEnd: Double = mod360(p.limitStart + p.limitLength)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "link").foregroundStyle(Color.accentColor)
                Text(LS("Linked: {0}", names)).font(.headline)
                Spacer(minLength: 0)
                Button(LS("Unlink all")) { p.linked = [Bool](repeating: false, count: 6) }
                    .controlSize(.small)
            }
            if let lead = p.groupLead {
                ValueRow(label: "Hue Shift", value: vb(\.hue, lead), range: -60...60, digits: 0, labelWidth: 80,
                         help: LS("Turns all linked colours around the colour wheel together: negative clockwise (toward red from magenta, toward cyan from blue), positive the other way. Up to ±60°."))
            }
            ValueRow(label: "Spread", value: $p.groupSpread, range: 0...100, digits: 0, labelWidth: 80,
                     help: "How far the linked band reaches beyond its first and last vector. Every hue between the linked vectors is changed fully; Spread lets the change continue into the neighbouring colours, fading out. With Limit to similar colours on, Spread widens the limits too (up to 60° on each side at 100), so the change reaches further while colours far away stay untouched.\n\nThe vector scope shows the band as a filled arc and the spread as its fading ends; Show mask (M) shows the area in the image.")
            ValueRow(label: "Feather", value: $p.groupFeather, range: 0...5, digits: 1, labelWidth: 80,
                     help: "Softens the linked colours' mask in the image (in % of the image's shorter side): the change fades out gradually at the edges of the area instead of following the colour of every single pixel. Useful for dark nebulae, whose faint colour is noisy, so the mask can look patchy.\n\nShow mask (M) shows the result; 0 = no feather.")
            if let lead = p.groupLead {
                ValueRow(label: "Saturation", value: vb(\.saturation, lead), range: -100...500, digits: 0, labelWidth: 80,
                         help: LS("Makes the linked colours stronger (positive) or paler (negative). +100 doubles their saturation, −100 makes them grey."))
                ValueRow(label: "Brightness", value: vb(\.brightness, lead), range: -100...100, digits: 0, labelWidth: 80,
                         help: "Makes the linked colours' areas lighter (positive) or darker (negative); other colours stay as they are.\n\nBefore → after (−40): a greyish-blue dark nebula → deeper and darker, so it stands out against the gas.")
                ValueRow(label: "Contrast", value: vb(\.contrast, lead), range: -100...100, digits: 0, labelWidth: 80,
                         help: LS("Spreads the light and dark parts of the linked colours further apart (positive) or closer together (negative), around their own average lightness."))
                Text(LS("These sliders are the same as on each linked vector below (Primary and Secondary tabs)."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            IToggle("Limit to similar colours", isOn: $p.limitEnabled,
                    info: "Stops the linked vectors at the edges of the picked colour's family: the hues between the two limits are changed, nothing beyond them. Spread widens the limits as well (up to 60° on each side at 100; the vector scope then shows the set limits dashed), so it always has an effect while colours far away stay untouched. Picking a colour sets the limits where the image's own colours have a gap (for example between the blue/magenta dark nebula and the orange gas). Move them with From and To.")
            if p.limitEnabled {
                ValueRow(label: "From", value: Binding(get: { p.limitStart }, set: { v in
                    let end = p.limitStart + p.limitLength
                    p.limitStart = mod360(v); p.limitLength = min(360, mod360(end - p.limitStart))
                }), range: 0...359, digits: 0, labelWidth: 80,
                         help: LS("The first hue (degrees on the colour wheel, counter-clockwise) that is still changed."))
                ValueRow(label: "To", value: Binding(get: { limitEnd }, set: { v in
                    p.limitLength = max(1, mod360(v - p.limitStart))
                }), range: 0...359, digits: 0, labelWidth: 80,
                         help: LS("The last hue that is still changed."))
            }
            IToggle("Show mask (M)", isOn: $showMask,
                    info: LS("Shows in the preview where the linked colours are changed: white = fully, black = not at all, with Spread, Feather, the limits and Match saturation (and any range limiting, colour range or selection) taken into account. Shortcut: M"))
            IToggle("Match saturation", isOn: $p.matchChroma,
                    info: LS("Changes only pixels about as colourful as the picked spot. This separates greyish dark nebulae from vivid gas of the same hue. Tolerance sets how far from the spot's saturation is still changed."))
            if p.matchChroma {
                ValueRow(label: "Tolerance", value: $p.chromaTolerance, range: 1...40, digits: 1, labelWidth: 80,
                         help: "How much more or less colourful than the picked spot a pixel may be and still change (chroma units; the spot's area measured \(String(format: "%.1f", p.chromaCentre))).")
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor.opacity(0.4)))
    }

    /// Automatic masking: Range Limiting set to the brightness of the AREA that was clicked (brightness as
    /// Range Limiting measures it, the mean of R, G and B): the 5th to 95th percentile of the pixels within
    /// 3 % of the image around the spot, with a little room so the area's own pixels are fully inside
    /// (the mask is half strength exactly at Min and Max). Clicking a dark nebula masks the dark nebula,
    /// clicking bright gas masks the bright gas.
    private func autoRange(at pt: CGPoint) {
        guard let img = base else {
            pickNote = (pickNote ?? "") + " Automatic masking needs the image to be loaded; try again in a moment."
            return
        }
        pickNote = (pickNote ?? "") + VectraPick.autoRange(&p, img, at: pt)
    }

    /// Reset: every setting of the tool back to its start — the vectors and their links, the limits, Range
    /// Limiting, Colour Range, the protections, the switches and the mask views. Only the selection stays
    /// (Esc removes it).
    private func resetAll() {
        let selection = p.selection
        keptLinks = nil
        autoLink = false
        autoMask = false
        p = VectraParams()
        p.selection = selection
        picked = nil
        pickedPoint = nil
        pickNote = nil
        pickedRangeHue = nil
        picking = false
        showMask = false
    }

    private func clearVectors() {
        let zero = [Double](repeating: 0, count: 6)
        p.hue = zero
        p.spread = zero
        p.saturation = zero
        p.brightness = zero
        p.contrast = zero
        p.linked = [Bool](repeating: false, count: 6)
        p.groupSpread = 0
        p.groupFeather = 0
        p.limitEnabled = false
        p.matchChroma = false
        p.recovery = 0
        // no vector is highlighted any more (linked or picked), in the list and in the vector scope
        picked = nil
        pickNote = nil
        pickedRangeHue = nil
    }

    private func loadBase() async {
        base = await proc.dialogImage()
        // "Original" is the image as it was when this tool was opened, whatever has been applied since;
        // it is kept while this window is open.
        if before == nil { before = await renderPlain(base) }
        baseRev += 1
    }

    /// Bakes the current vectors into the image and starts a fresh adjustment on top of it.
    private func apply() {
        let params = p
        let q = quick?.key == RevKey(params: p, rev: baseRev) ? quick?.image : nil
        history(fullReset: true) { await proc.apply(.vectra(params), preview: q) }
    }

    /// Runs an apply / undo / redo, then refreshes the preview from the new current image. After Apply,
    /// every setting of the tool starts fresh (the applied step is already in the image): all sliders,
    /// links and limits, range limiting, colour range, selection and the picked colour.
    private func history(fullReset: Bool = false, _ action: @escaping () async -> Bool) {
        applying = true
        Task {
            if await action() {
                if fullReset {
                    p = VectraParams()
                    keptLinks = nil
                    picked = nil
                    pickedPoint = nil
                    pickNote = nil
                    showMask = false
                } else {
                    clearVectors()
                }
            }
            await loadBase()
            applying = false
        }
    }
}


/// The vector scope floating over a tool's preview: dragged by its title bar, resized by its corner
/// handles (it stays square), kept inside the preview; place and size are remembered.
struct FloatingScope: View {
    let image: CGImage?
    var params: VectraParams? = nil
    var focus: Int? = nil
    var onClose: () -> Void = {}
    /// Centre as a fraction of the preview area, and side length in points.
    @AppStorage("scopeOverlayX") private var fx = 0.86
    @AppStorage("scopeOverlayY") private var fy = 0.80
    @AppStorage("scopeOverlaySide") private var side = 140.0
    @State private var dragStart: CGPoint?
    @State private var resizeStart: (side: Double, center: CGPoint)?

    private let bar: CGFloat = 18
    private let minSide: CGFloat = 90

    /// Where the scope sits and how large it is, for a preview area of the given size.
    private struct Layout {
        var area: CGSize
        var side: CGFloat
        var maxSide: CGFloat
        var center: CGPoint
        var width: CGFloat { side }
        var height: CGFloat
    }

    private func layout(_ area: CGSize) -> Layout {
        let maxSide: CGFloat = max(minSide, min(area.width, area.height - bar) - 16)
        let s: CGFloat = min(maxSide, max(minSide, CGFloat(side)))
        let h: CGFloat = s + bar
        let cx: CGFloat = clampX(CGFloat(fx) * area.width, w: s, area: area)
        let cy: CGFloat = clampY(CGFloat(fy) * area.height, h: h, area: area)
        return Layout(area: area, side: s, maxSide: maxSide, center: CGPoint(x: cx, y: cy), height: h)
    }

    private func clampX(_ x: CGFloat, w: CGFloat, area: CGSize) -> CGFloat {
        let lo: CGFloat = w / 2 + 4
        let hi: CGFloat = max(lo, area.width - w / 2 - 4)
        return min(hi, max(lo, x))
    }

    private func clampY(_ y: CGFloat, h: CGFloat, area: CGSize) -> CGFloat {
        let lo: CGFloat = h / 2 + 4
        let hi: CGFloat = max(lo, area.height - h / 2 - 4)
        return min(hi, max(lo, y))
    }

    var body: some View {
        GeometryReader { (geo: GeometryProxy) in
            box(layout(geo.size))
        }
        .coordinateSpace(name: "scopeArea")
    }

    private func box(_ l: Layout) -> some View {
        let content: AnyView = AnyView(
            VStack(spacing: 0) {
                titleBar(l)
                VectorScopeView(image: image, params: params, focus: focus)
                    .frame(width: l.side, height: l.side)
                    .allowsHitTesting(false)
            }
            .frame(width: l.width, height: l.height)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.35)))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.25)))
        )
        let withHandles: AnyView = AnyView(
            content
                .overlay(alignment: .topLeading) { handle(-1, -1, l) }
                .overlay(alignment: .topTrailing) { handle(1, -1, l) }
                .overlay(alignment: .bottomLeading) { handle(-1, 1, l) }
                .overlay(alignment: .bottomTrailing) { handle(1, 1, l) }
                .overlay(alignment: .topTrailing) { closeButton }
        )
        return withHandles.position(x: l.center.x, y: l.center.y)
    }

    /// × in the title bar, clear of the top-right corner handle (which used to take its clicks), with its own
    /// tap that wins over the bar's drag.
    private var closeButton: some View {
        Image(systemName: "xmark")
            .font(.system(size: 8, weight: .bold))
            .foregroundStyle(Color.white.opacity(0.9))
            .frame(width: 16, height: bar)
            .contentShape(Rectangle())
            .highPriorityGesture(TapGesture().onEnded { onClose() })
            .onHover { (inside: Bool) in if inside { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() } }
            .help(LS("Hide the vector scope (switch it on again under Vector Scope on the right)"))
            .accessibilityLabel(LS("Close"))
            .accessibilityAddTraits(.isButton)
            .padding(.trailing, 10)
    }

    private func titleBar(_ l: Layout) -> some View {
        let label: AnyView = AnyView(
            HStack(spacing: 4) {
                Image(systemName: "line.3.horizontal").font(.system(size: 8, weight: .bold))
                Text(LS("Vector scope")).font(.system(size: 10, weight: .semibold))
                Spacer(minLength: 0)
                // room for the close button, laid over the bar (above the corner handle and the drag)
                Color.clear.frame(width: 26, height: 1)
            }
            .foregroundStyle(Color.white.opacity(0.85))
            .padding(.horizontal, 6)
            .frame(height: bar)
            .background(Color.black.opacity(0.55))
            .contentShape(Rectangle())
        )
        let drag = DragGesture(minimumDistance: 1, coordinateSpace: .named("scopeArea"))
            .onChanged { (v: DragGesture.Value) in moveDrag(v, l) }
            .onEnded { (_: DragGesture.Value) in endDrag(l) }
        return label
            .gesture(drag)
            .onHover { (inside: Bool) in if inside { NSCursor.openHand.set() } else { NSCursor.arrow.set() } }
    }

    private func moveDrag(_ v: DragGesture.Value, _ l: Layout) {
        if dragStart == nil { dragStart = l.center }
        guard let st = dragStart else { return }
        let x: CGFloat = st.x + v.translation.width
        let y: CGFloat = st.y + v.translation.height
        fx = Double(x / max(1, l.area.width))
        fy = Double(y / max(1, l.area.height))
    }

    /// Stores the clamped place, so the scope does not jump on the next drag.
    private func endDrag(_ l: Layout) {
        dragStart = nil
        let x: CGFloat = clampX(CGFloat(fx) * l.area.width, w: l.width, area: l.area)
        let y: CGFloat = clampY(CGFloat(fy) * l.area.height, h: l.height, area: l.area)
        fx = Double(x / max(1, l.area.width))
        fy = Double(y / max(1, l.area.height))
    }

    /// A corner handle; the opposite corner stays where it is while the scope grows or shrinks.
    private func handle(_ dx: CGFloat, _ dy: CGFloat, _ l: Layout) -> some View {
        let dot: AnyView = AnyView(
            Circle()
                .fill(Color.white)
                .overlay(Circle().stroke(Color.black.opacity(0.6), lineWidth: 1))
                .frame(width: 9, height: 9)
                .offset(x: dx * 3, y: dy * 3)
                .contentShape(Rectangle().inset(by: -5))
        )
        let drag = DragGesture(minimumDistance: 1, coordinateSpace: .named("scopeArea"))
            .onChanged { (v: DragGesture.Value) in resize(v, dx, dy, l) }
            .onEnded { (_: DragGesture.Value) in resizeStart = nil }
        return dot
            .gesture(drag)
            .onHover { (inside: Bool) in if inside { NSCursor.crosshair.set() } else { NSCursor.arrow.set() } }
    }

    private func resize(_ v: DragGesture.Value, _ dx: CGFloat, _ dy: CGFloat, _ l: Layout) {
        if resizeStart == nil { resizeStart = (Double(l.side), l.center) }
        guard let st = resizeStart else { return }
        // growth along the diagonal away from the opposite corner
        let grow: CGFloat = (dx * v.translation.width + dy * v.translation.height) / 2
        let ns: CGFloat = min(l.maxSide, max(minSide, CGFloat(st.side) + grow))
        side = Double(ns)
        // the centre moves by half the change toward the dragged corner
        let d: CGFloat = (ns - CGFloat(st.side)) / 2
        let cx: CGFloat = st.center.x + dx * d
        let cy: CGFloat = st.center.y + dy * d
        fx = Double(cx / max(1, l.area.width))
        fy = Double(cy / max(1, l.area.height))
    }
}

/// Vector scope: density of the a*/b* plane with graticule and the six grading vectors.
struct VectorScopeView: View {
    let image: CGImage?
    var params: VectraParams? = nil
    /// The vector of the picked colour, drawn more prominently.
    var focus: Int? = nil

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            ZStack {
                Circle().fill(Color.black.opacity(0.82))
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .interpolation(.medium)
                        .frame(width: side, height: side)
                        .clipShape(Circle())
                }
                Canvas { ctx, size in
                    drawGraticule(ctx, size)
                }
                .frame(width: side, height: side)
            }
            .frame(width: side, height: side)
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
        .aspectRatio(1, contentMode: .fit)
    }

    private func drawGraticule(_ ctx: GraphicsContext, _ size: CGSize) {
        let c = CGPoint(x: size.width / 2, y: size.height / 2)
        let R = min(size.width, size.height) / 2
        for f in [0.25, 0.5, 0.75, 1.0] {
            let r = R * CGFloat(f) - (f == 1 ? 1 : 0)
            let path = Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
            ctx.stroke(path, with: .color(.white.opacity(f == 1 ? 0.45 : 0.15)), lineWidth: 1)
        }
        var cross = Path()
        cross.move(to: CGPoint(x: c.x - R, y: c.y)); cross.addLine(to: CGPoint(x: c.x + R, y: c.y))
        cross.move(to: CGPoint(x: c.x, y: c.y - R)); cross.addLine(to: CGPoint(x: c.x, y: c.y + R))
        ctx.stroke(cross, with: .color(.white.opacity(0.15)), lineWidth: 1)
        let letters = ["R", "Y", "G", "C", "B", "M"]
        drawReach(ctx, c: c, R: R)
        for k in 0..<6 {
            let color = VectraDialog.colors[k]
            let th = VectraParams.angles[k] * .pi / 180
            let rt = R * 0.8
            let t = CGPoint(x: c.x + CGFloat(cos(th)) * rt, y: c.y - CGFloat(sin(th)) * rt)
            var spoke = Path()
            spoke.move(to: c)
            spoke.addLine(to: CGPoint(x: c.x + CGFloat(cos(th)) * R, y: c.y - CGFloat(sin(th)) * R))
            ctx.stroke(spoke, with: .color(color.opacity(0.18)), lineWidth: 1)
            ctx.stroke(Path(CGRect(x: t.x - 4, y: t.y - 4, width: 8, height: 8)), with: .color(color), lineWidth: 1.5)
            let lt = CGPoint(x: c.x + CGFloat(cos(th)) * (R - 9), y: c.y - CGFloat(sin(th)) * (R - 9))
            ctx.draw(Text(letters[k]).font(.system(size: 9, weight: .bold)).foregroundColor(color), at: lt)
            if let p = params, p.hue[k] != 0 || p.saturation[k] != 0 {
                let th2 = (VectraParams.angles[k] + p.hue[k]) * .pi / 180
                let r2 = rt * CGFloat(min(1.2, max(0.3, 1 + p.saturation[k] / 200)))
                let e = CGPoint(x: c.x + CGFloat(cos(th2)) * r2, y: c.y - CGFloat(sin(th2)) * r2)
                var arrow = Path()
                arrow.move(to: t)
                arrow.addLine(to: e)
                ctx.stroke(arrow, with: .color(color), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                ctx.fill(Path(ellipseIn: CGRect(x: e.x - 4, y: e.y - 4, width: 8, height: 8)), with: .color(color))
            }
        }
    }

    /// The reach of each active unlinked vector: a fan (wedge) around its hue covering ±1.5 σ, where the
    /// vector still acts at about a third of its strength; it widens with Spread. Linked vectors are drawn
    /// as one band (see drawBand).
    private func drawReach(_ ctx: GraphicsContext, c: CGPoint, R: CGFloat) {
        guard let p = params else { return }
        drawBand(ctx, p, c: c, R: R)
        for k in 0..<6 where !p.linked[k] {
            let active: Bool = p.changes(k) || p.spread[k] > 0 || k == focus
            if !active { continue }
            let color: Color = VectraDialog.colors[k]
            let half: Double = min(179, 1.5 * p.sigma(k))
            let strong: Bool = k == focus
            fillArc(ctx, c: c, R: R, from: VectraParams.angles[k] - half, to: VectraParams.angles[k] + half,
                    color: color.opacity(strong ? 0.16 : 0.08))
            strokeRim(ctx, c: c, R: R, from: VectraParams.angles[k] - half, to: VectraParams.angles[k] + half,
                      color: color.opacity(strong ? 0.95 : 0.6), width: strong ? 3 : 2)
            for a in [VectraParams.angles[k] - half, VectraParams.angles[k] + half] {
                edgeLine(ctx, c: c, R: R, at: a, color: color.opacity(strong ? 0.5 : 0.3), dashed: true)
            }
        }
    }

    /// The linked band: a filled arc from the first to the last linked vector (full effect), its spread
    /// as fading ends, the limits as solid lines with the area beyond them dimmed, and the linked
    /// vectors' squares connected.
    private func drawBand(_ ctx: GraphicsContext, _ p: VectraParams, c: CGPoint, R: CGFloat) {
        guard let b = p.band else { return }
        let color: Color = .white
        let start: Double = b.start, end: Double = b.start + b.length
        // dim everything outside the limit
        let el = p.effectiveLimit
        if p.limitEnabled && el.length < 359.5 {
            // the limit as it acts (widened by Spread); the set limits dashed when Spread moved them
            let ls: Double = el.start, le: Double = el.start + el.length
            fillArc(ctx, c: c, R: R, from: le, to: ls + 360, color: Color.black.opacity(0.45), inner: 0)
            for a in [ls, le] { edgeLine(ctx, c: c, R: R, at: a, color: Color.white.opacity(0.9), dashed: false) }
            if el.length - p.limitLength > 0.5 {
                for a in [p.limitStart, p.limitStart + p.limitLength] {
                    edgeLine(ctx, c: c, R: R, at: a, color: Color.white.opacity(0.45), dashed: true)
                }
            }
            // small stops on the rim
            for a in [ls, le] {
                let th: Double = a * .pi / 180
                let pnt = CGPoint(x: c.x + CGFloat(cos(th)) * R * 0.97, y: c.y - CGFloat(sin(th)) * R * 0.97)
                ctx.fill(Path(ellipseIn: CGRect(x: pnt.x - 3, y: pnt.y - 3, width: 6, height: 6)), with: .color(.white))
            }
        }
        // spread: fading ends, clipped to the limit
        let sigma: Double = p.groupSigma
        for i in 0..<6 {
            let t0: Double = Double(i) / 6, t1: Double = Double(i + 1) / 6
            let alpha: Double = 0.16 * exp(-pow((t0 + t1) / 2 * 2.2, 2) / 2)
            for (a0, a1) in [(start - t1 * 1.6 * sigma, start - t0 * 1.6 * sigma), (end + t0 * 1.6 * sigma, end + t1 * 1.6 * sigma)] {
                fillArc(ctx, c: c, R: R, from: a0, to: a1, color: color.opacity(alpha), limit: p)
            }
        }
        // the band itself
        if b.length > 0 {
            fillArc(ctx, c: c, R: R, from: start, to: end, color: color.opacity(0.18))
            strokeRim(ctx, c: c, R: R, from: start, to: end, color: color.opacity(0.95), width: 3)
        } else {
            strokeRim(ctx, c: c, R: R, from: start - 4, to: start + 4, color: color.opacity(0.95), width: 3)
        }
        // connect the linked vectors' squares along the band
        let rt: CGFloat = R * 0.8
        var chain = Path()
        let steps: Int = max(2, Int(b.length / 5))
        for i in 0...steps {
            let a: Double = (start + b.length * Double(i) / Double(steps)) * .pi / 180
            let pt = CGPoint(x: c.x + CGFloat(cos(a)) * rt, y: c.y - CGFloat(sin(a)) * rt)
            if i == 0 { chain.move(to: pt) } else { chain.addLine(to: pt) }
        }
        ctx.stroke(chain, with: .color(Color.white.opacity(0.8)), style: StrokeStyle(lineWidth: 1.5, dash: [4, 2]))
    }

    /// Fills an annular sector between two hue angles (degrees, counter-clockwise); optionally only the
    /// part inside a linked band's limit.
    private func fillArc(_ ctx: GraphicsContext, c: CGPoint, R: CGFloat, from a: Double, to b: Double,
                         color: Color, inner: CGFloat = 0.12, limit: VectraParams? = nil) {
        var lo: Double = a, hi: Double = b
        if let p = limit, p.limitEnabled, p.effectiveLimit.length < 359.5 {
            // intersect with the limit arc as it acts (unrolled near lo)
            let el = p.effectiveLimit
            let ls: Double = el.start + 360 * ((lo - el.start) / 360).rounded(.down)
            let candidates: [(Double, Double)] = [(ls, ls + el.length), (ls - 360, ls - 360 + el.length), (ls + 360, ls + 360 + el.length)]
            var best: (Double, Double)? = nil
            for (s0, e0) in candidates {
                let s1 = max(lo, s0), e1 = min(hi, e0)
                if e1 > s1, best == nil || (e1 - s1) > (best!.1 - best!.0) { best = (s1, e1) }
            }
            guard let bb = best else { return }
            lo = bb.0; hi = bb.1
        }
        let rIn: CGFloat = R * inner, rOut: CGFloat = R * 0.94
        let a0: Angle = .degrees(-lo), a1: Angle = .degrees(-hi)
        var wedge = Path()
        wedge.addArc(center: c, radius: rOut, startAngle: a0, endAngle: a1, clockwise: true)
        if rIn > 0 {
            wedge.addArc(center: c, radius: rIn, startAngle: a1, endAngle: a0, clockwise: false)
        } else {
            wedge.addLine(to: c)
        }
        wedge.closeSubpath()
        ctx.fill(wedge, with: .color(color))
    }

    private func strokeRim(_ ctx: GraphicsContext, c: CGPoint, R: CGFloat, from a: Double, to b: Double,
                           color: Color, width: CGFloat) {
        var rim = Path()
        rim.addArc(center: c, radius: R * 0.94, startAngle: .degrees(-a), endAngle: .degrees(-b), clockwise: true)
        ctx.stroke(rim, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round))
    }

    private func edgeLine(_ ctx: GraphicsContext, c: CGPoint, R: CGFloat, at a: Double, color: Color, dashed: Bool) {
        let th: Double = a * .pi / 180
        let ca: CGFloat = CGFloat(cos(th)), sa: CGFloat = CGFloat(sin(th))
        var edge = Path()
        edge.move(to: CGPoint(x: c.x + ca * R * 0.12, y: c.y - sa * R * 0.12))
        edge.addLine(to: CGPoint(x: c.x + ca * R * 0.97, y: c.y - sa * R * 0.97))
        ctx.stroke(edge, with: .color(color), style: StrokeStyle(lineWidth: dashed ? 1 : 1.5, dash: dashed ? [3, 3] : []))
    }
}


struct NXTDialog: View {
    @EnvironmentObject var pipe: Pipeline
    @EnvironmentObject var proc: Processor
    @State private var settings = RCSettings()
    @State private var selection = SelectionMask()
    @State private var extra = ""
    @State private var base: AstroImage?
    @State private var before: CGImage?
    @State private var after: CGImage?
    @State private var applying = false
    @State private var previewError: String?
    /// The preview run in progress (stopped with Esc or Stop).
    @State private var previewTask: Task<Void, Never>?
    @State private var running = false
    /// Which run is current (an older one that was replaced must not reset `running` when it ends).
    @State private var runID = 0
    /// Play: the preview runs again whenever a setting or the preview size changes. Starts paused.
    @State private var live = false
    @State private var baseRev = 0
    /// The settings and size the shown preview was made with (nil: none yet).
    @State private var previewKey: String?
    /// Longest side of the preview copy NoiseXTerminator works on (remembered).
    @AppStorage("nxtPreviewSide") private var previewSide = 1024

    private var args: [String] {
        guard let product = pipe.rcProducts["nxt"] else { return Tools.splitArgs(extra) }
        return RCLogic.arguments(product: product, settings: settings) + Tools.splitArgs(extra)
    }

    private var region: NoiseReduction.Region? {
        selection.parts.first.flatMap { NoiseReduction.Region($0) }
    }

    private var currentKey: String {
        args.joined(separator: " ") + "|" + (region.map { "\($0)" } ?? "\(previewSide)")
    }

    var body: some View {
        ToolDialogFrame(title: LS("Noise Reduction"), subtitle: LS("NoiseXTerminator"),
                        before: before, after: after, computing: running,
                        afterLabel: previewKey == nil ? LS("Original (no preview yet)") : LS("Preview"),
                        tool: .nxt, applying: applying,
                        onUndo: { history { await proc.undo(.nxt); return true } },
                        onRedo: { history { await proc.redo(.nxt); return true } },
                        onReset: { settings = RCSettings(); extra = "" },
                        onApply: {
                            stopPreview()
                            let op = ToolOp.nxt(args, pipe.settings.tools.rcAstro, region)
                            history { await proc.apply(op) }
                        }, cancellablePreview: true) {
            EmptyView()
        } controls: {
            previewBar
            Form {
                RCEditor(key: "nxt", settings: $settings, extra: $extra)
            }
            .formStyle(.grouped)
            .frame(minHeight: 420)
            Text(LS("Draw a rectangle and press Run selection to preview that area at native resolution. Apply commits the selection. With no selection, Run previews a reduced copy and Apply denoises the full image."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .selecting($selection, image: base, rectangleOnly: true)
        .onChange(of: selection) { _ in
            live = false
            stopPreview()
        }
        .onAppear {
            settings = pipe.settings.nxt
            extra = pipe.settings.nxtArgs
        }
        .onDisappear {
            stopPreview()
            before = nil; after = nil   // release the kept images when the tool closes
        }
        .task {
            if pipe.rcProducts["nxt"] == nil { await pipe.loadRCProducts() }
            await loadBase()
        }
        // while playing: run again shortly after a change (a run in progress is replaced)
        .task(id: "\(live)|\(currentKey)|\(baseRev)|\(applying)|\(base != nil)") {
            guard live else { return }
            guard base != nil, !applying, previewKey != currentKey else { return }
            try? await Task.sleep(nanoseconds: 300_000_000)
            if Task.isCancelled { return }
            runPreview()
        }
    }

    /// Play/Pause, the preview size and what the preview shows, at the top of the panel.
    @ViewBuilder private var previewBar: some View {
        HStack(spacing: 8) {
            Button {
                live.toggle()
                if !live { stopPreview() }
            } label: {
                Label(live ? LS("Pause") : (region == nil ? LS("Run") : LS("Run selection")),
                      systemImage: live ? "pause.fill" : "play.fill")
                    .frame(minWidth: 70)
            }
            .buttonStyle(.borderedProminent)
            .tint(live ? .orange : .accentColor)
            .disabled(base == nil || (!live && (applying || proc.busy != nil)))
            .help(region != nil ? LS("Run previews the selected area at native resolution and refreshes it when settings change. Pause stops the preview.")
                                : LS("Run starts the live preview. Pause or press Esc to stop."))
            Text(live ? LS("Live") : LS("Paused")).font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        if region == nil {
            Picker(LS("Preview size"), selection: $previewSide) {
                Text(LS("Low (1024 px, fastest)")).tag(1024)
                Text(LS("Medium (1536 px)")).tag(1536)
                Text(LS("High (2048 px)")).tag(2048)
            }
            .help(LS("How large the copy is that the preview runs on. Smaller runs much faster. A smaller copy has less visible noise than the full image, so judge the final strength on a larger preview or after Apply."))
        }
        if let e = previewError {
            Text(e).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func runPreview() {
        guard let b = base else { return }
        previewTask?.cancel()   // a newer run replaces one in progress
        let a = args, path = pipe.settings.tools.rcAstro, side = previewSide, key = currentKey
        let region = region
        previewError = nil
        running = true
        runID += 1
        let id = runID
        let job = Jobs.shared.begin(LS("Noise reduction preview"))
        let task = Task { @MainActor in
            defer {
                if runID == id { running = false; previewTask = nil }
                Jobs.shared.end(job)
            }
            do {
                let small = await Task.detached { () -> AstroImage in
                    region == nil && max(b.width, b.height) > side ? Preview.downsample(b, maxSide: side) : b
                }.value
                if job.cancelled { live = false; previewError = LS("Preview stopped."); return }
                if Task.isCancelled { return }
                // awaited in this task, so stopping it (Esc) stops NoiseXTerminator too
                let img = try await NoiseReduction.run(small, args: a, toolPath: path, region: region)
                if job.cancelled { live = false; previewError = LS("Preview stopped."); return }
                if Task.isCancelled || runID != id { return }
                let rendered = await renderPlain(img)
                guard !Task.isCancelled, runID == id, currentKey == key else { return }
                after = rendered
                previewKey = key
            } catch {
                if job.cancelled { live = false; previewError = LS("Preview stopped."); return }
                if Task.isCancelled || runID != id { return }
                previewError = LS("Preview failed: {0}", error.localizedDescription)
            }
        }
        previewTask = task
        job.addCancel { task.cancel() }
    }

    private func stopPreview() {
        previewTask?.cancel()
        previewTask = nil
    }

    private func loadBase() async {
        base = await proc.dialogImage()
        // "Original" is the image as it was when this tool was opened, whatever has been applied since;
        // it is kept while this window is open.
        if before == nil { before = await renderPlain(base) }
        after = await renderPlain(base)
        previewKey = nil
        baseRev += 1
    }

    private func history(_ action: @escaping () async -> Bool) {
        applying = true
        Task {
            _ = await action()
            await loadBase()
            applying = false
        }
    }
}


// MARK: - Local Contrast & Texture dialog (VeraLux Revela)

struct LCTDialog: View {
    @EnvironmentObject var proc: Processor
    @State private var p = LCTParams()
    /// "Show clipping" (shared with Curves, remembered).
    @AppStorage("toolClipping") private var toolClipping = false
    @State private var clipShare: String?
    @State private var base: AstroImage?
    @State private var before: CGImage?
    @State private var after: CGImage?
    @State private var computing = false
    @State private var showMask = false
    @State private var maskImage: CGImage?
    @State private var applying = false
    @State private var baseRev = 0
    @State private var quick: (key: RevKey<LCTParams>, image: AstroImage)?

    var body: some View {
        ToolDialogFrame(title: LS("Local Contrast & Texture"), subtitle: LS("Multiscale local contrast on the luminance"),
                        before: before, after: showMask ? maskImage : after, computing: computing,
                        afterLabel: showMask ? "Protection mask (white = enhanced)" : (toolClipping ? LS("Preview") + (clipShare.map { " · " + $0 } ?? "") : "Preview"),
                        tool: .lct, applying: applying,
                        onUndo: { history { await proc.undo(.lct); return true } },
                        onRedo: { history { await proc.redo(.lct); return true } },
                        onReset: { p.texture = 0; p.structure = 0; p.largeScale = 0 },
                        onApply: {
                            let params = p
                            let q = quick?.key == RevKey(params: p, rev: baseRev) ? quick?.image : nil
                            history { await proc.apply(.lct(params), preview: q) }
                        }, clipping: $toolClipping) {
            EmptyView()
        } controls: {
            SectionTitle("Enhancement")
            ValueRow(label: "Texture", value: $p.texture, range: 0...1, digits: 2, labelWidth: 80)
            ValueRow(label: "Structure", value: $p.structure, range: 0...1, digits: 2, labelWidth: 80)
            ValueRow(label: "Large scale", value: $p.largeScale, range: 0...1, digits: 2, labelWidth: 80,
                     help: "Contrast of very large structures: large dark nebulae and faint dust that barely stand out from the sky. It works over about a twentieth of the image, so fine detail and noise are not boosted, and is softly limited so big bright areas do not get halos.\n\nBefore → after: dark clouds that barely lift from the background → clearly shaped dark nebulae. Use it after good noise reduction; too much makes the background blotchy.\n\nShadow Authority does not limit it: it works on heavily smoothed lightness, so there is no noise to protect, and darkening the dark nebulae in the faint areas is its purpose. A selection does limit it.")
            SectionTitle("Protection")
            ValueRow(label: "Shadow Authority", value: $p.shadowAuthority, range: 0...100, digits: 0, labelWidth: 80,
                     help: LS("Keeps Texture and Structure away from the faint, noisy background, so its noise is not sharpened. Higher: only clear signal is enhanced. Lower: the faintest gas is enhanced too, noise included.\n\nIt does not apply to Large scale, which works on smoothed lightness and is meant to shape the dark nebulae in the faint areas. Range Limiting below narrows it further."))
            IToggle("Isolate Stars", isOn: $p.isolateStars)
                .help(LS("Detects high-energy stellar profiles and excludes them from sharpening."))
            IToggle("Enable Range Limiting", isOn: $p.rangeEnabled,
                    info: LS("Enhances only pixels whose brightness lies in a range, with a soft edge. It works together with Shadow Authority: a pixel is enhanced only where both allow it (and inside a selection, if there is one), and it limits Large scale too. Show protection mask (M) shows the combined result.\n\nExample: Min 0.3, Max 1 → only the brighter gas gets more texture; the faint outer nebula stays smooth."))
            Group {
                ValueRow(label: "Range Min", value: $p.rangeMin, range: 0...1, labelWidth: 80)
                ValueRow(label: "Range Max", value: $p.rangeMax, range: 0...1, labelWidth: 80)
                ValueRow(label: "Feather", value: $p.feather, range: 0...1, labelWidth: 80)
            }
            .disabled(!p.rangeEnabled)
            IToggle("Show protection mask (M)", isOn: $showMask)
                .help(LS("Shows the active enhancement mask instead of the enhanced image. Shortcut: M"))
                .onKey("m") { showMask.toggle() }
            Text(LS("The luminance is split into wavelet scales: Texture boosts the two finest, Structure the next three, Large scale the very large structures (dark nebulae, faint dust). Colour is kept; only lightness detail changes."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .selecting($p.selection, image: base)
        .onAppear {
            p = proc.lct
            p.selection.clear()
            p.texture = 0
            p.structure = 0
            p.largeScale = 0
        }
        .onDisappear { before = nil; after = nil; quick = nil }   // release the kept images when the tool closes
        .task { await loadBase() }
        .task(id: RevKey(params: LCTMaskKey(on: showMask, selection: p.selection, authority: p.shadowAuthority, stars: p.isolateStars,
                                             textureFirst: p.texture * 1.5 >= p.structure, rangeOn: p.rangeEnabled,
                                             range: [p.rangeMin, p.rangeMax, p.feather]), rev: baseRev)) {
            guard showMask, let b = base else { return }
            let params = p
            let m = await Task.detached { LocalContrastOp.mask(b, params) }.value
            if Task.isCancelled { return }
            maskImage = await renderPlain(m)
        }
        .task(id: RevKey(params: p, rev: baseRev + (toolClipping ? 1_000_000_000 : 0))) {
            guard let b = base else { return }
            try? await Task.sleep(nanoseconds: 120_000_000)
            if Task.isCancelled { return }
            computing = true
            let params = p, rev = baseRev
            let img = await Task.detached { LocalContrastOp.apply(b, params) }.value
            if Task.isCancelled { return }
            quick = (RevKey(params: params, rev: rev), img)
            let r = await renderClipped(img, on: toolClipping)
            after = r.image
            clipShare = r.share
            computing = false
        }
    }

    private func loadBase() async {
        base = await proc.dialogImage()
        // "Original" is the image as it was when this tool was opened, whatever has been applied since;
        // it is kept while this window is open.
        if before == nil { before = await renderPlain(base) }
        baseRev += 1
    }

    private func history(_ action: @escaping () async -> Bool) {
        applying = true
        Task {
            if await action() {
                p.texture = 0
                p.structure = 0
            }
            await loadBase()
            applying = false
        }
    }
}

struct LCTMaskKey: Equatable {
    var on: Bool
    var selection = SelectionMask()
    var authority: Double
    var stars: Bool
    var textureFirst: Bool
    var rangeOn = false
    var range: [Double] = []
}


struct SCNRDialog: View {
    @EnvironmentObject var proc: Processor
    @State private var p = SCNRParams()
    @State private var base: AstroImage?
    @State private var before: CGImage?
    @State private var after: CGImage?
    @State private var computing = false
    @State private var applying = false
    @State private var baseRev = 0
    @State private var castText = ""
    @State private var quick: (key: RevKey<SCNRParams>, image: AstroImage)?

    var body: some View {
        ToolDialogFrame(title: LS("Green Cast Removal"), subtitle: LS("SCNR: green held to the average of red and blue"),
                        before: before, after: after, computing: computing,
                        afterLabel: LS("Preview"),
                        tool: .scnr, applying: applying,
                        onUndo: { history { await proc.undo(.scnr); return true } },
                        onRedo: { history { await proc.redo(.scnr); return true } },
                        onReset: { p = SCNRParams() },
                        onApply: {
                            let params = p
                            let q = quick?.key == RevKey(params: p, rev: baseRev) ? quick?.image : nil
                            history { await proc.apply(.scnr(params), preview: q) }
                        }) {
            EmptyView()
        } controls: {
            SectionTitle("Green cast")
            ValueRow(label: "Amount", value: $p.amount, range: 0...1, digits: 2, labelWidth: 80,
                     help: LS("How much of the excess green is removed: 1 holds green fully to the limit of the method, 0.5 removes half of the excess. Use less when some green is real (for example an SHO palette that should stay greenish)."))
            Picker(LS("Method"), selection: $p.method) {
                ForEach(SCNRMethod.allCases) { (m: SCNRMethod) in Text(LS(m.rawValue)).tag(m) }
            }
            .info(LS("Average neutral: green may be at most the average of red and blue (the usual choice, gentle on real colours). Maximum neutral: green may be at most the larger of red and blue (stronger; also takes the green out of cyan and teal)."))
            IToggle("Preserve lightness", isOn: $p.preserveLightness,
                    info: LS("What green loses is given back evenly to red, green and blue, so areas that had a cast do not turn darker."))
            if !castText.isEmpty {
                Text(castText).font(.caption).foregroundStyle(.secondary)
            }
            Text(LS("Almost nothing in deep sky is truly green, so a green tint is a cast: from the colour camera (twice as many green pixels), light pollution or a palette. Average neutral holds green to the average of red and blue (the usual choice); Maximum neutral to the larger of the two (stronger, it also takes green out of cyan)."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { p = proc.scnr }
        .onDisappear { before = nil; after = nil; quick = nil }
        .task { await loadBase() }
        .task(id: RevKey(params: p, rev: baseRev)) {
            guard let b = base else { return }
            try? await Task.sleep(nanoseconds: 80_000_000)
            if Task.isCancelled { return }
            computing = true
            let params = p, rev = baseRev
            let img = await Task.detached { SCNROp.apply(b, params) }.value
            if Task.isCancelled { return }
            quick = (RevKey(params: params, rev: rev), img)
            after = await renderPlain(img)
            computing = false
        }
    }

    private func loadBase() async {
        base = await proc.dialogImage()
        if before == nil { before = await renderPlain(base) }
        if let b = base {
            let c = await Task.detached { SCNROp.cast(b) }.value
            castText = c > 0.02 ? String(format: LS("Measured green cast: %.0f %% of the brightness."), c * 100) : LS("No noticeable green cast measured.")
        }
        baseRev += 1
    }

    private func history(_ action: @escaping () async -> Bool) {
        applying = true
        Task {
            _ = await action()
            await loadBase()
            applying = false
        }
    }
}


// MARK: - Reorderable list

/// Heights of the rows of a `ReorderableList`.
private struct ReorderRowHeights: PreferenceKey {
    static var defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue()) { $1 }
    }
}

/// A vertical list whose rows can be dragged up and down by their handle (≡). The dragged row follows
/// the pointer vertically only; the others slide aside to make room, and the new order is stored when
/// the row is dropped.
struct ReorderableList<Row: View>: View {
    @Binding var order: [String]
    let ids: [String]
    let row: (String) -> Row

    @State private var dragging: String?
    @State private var dragOffset: CGFloat = 0
    @State private var heights: [String: CGFloat] = [:]
    private let spacing: CGFloat = 6

    init(order: Binding<[String]>, ids: [String], @ViewBuilder row: @escaping (String) -> Row) {
        self._order = order; self.ids = ids; self.row = row
    }

    private func height(_ id: String) -> CGFloat { (heights[id] ?? 44) + spacing }

    /// Where the dragged row would land.
    private var target: Int {
        guard let d = dragging, let from = order.firstIndex(of: d) else { return 0 }
        var t = from, acc: CGFloat = 0
        if dragOffset > 0 {
            var k = from + 1
            while k < order.count {
                let h = height(order[k])
                if dragOffset > acc + h / 2 { acc += h; t = k; k += 1 } else { break }
            }
        } else {
            var k = from - 1
            while k >= 0 {
                let h = height(order[k])
                if -dragOffset > acc + h / 2 { acc += h; t = k; k -= 1 } else { break }
            }
        }
        return t
    }

    private func offset(_ id: String) -> CGFloat {
        guard let d = dragging, let from = order.firstIndex(of: d), let i = order.firstIndex(of: id) else { return 0 }
        if id == d { return dragOffset }
        let to = target, h = height(d)
        if from < to && i > from && i <= to { return -h }
        if from > to && i >= to && i < from { return h }
        return 0
    }

    var body: some View {
        VStack(spacing: spacing) {
            ForEach(order, id: \.self) { (id: String) in
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal")
                        .foregroundStyle(.secondary)
                        .frame(width: 16, height: 30)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 2, coordinateSpace: .global)
                                .onChanged { (v: DragGesture.Value) in
                                    if dragging == nil { dragging = id }
                                    dragOffset = v.translation.height   // vertical only
                                }
                                .onEnded { (_: DragGesture.Value) in
                                    if let d = dragging, let from = order.firstIndex(of: d) {
                                        let to = target
                                        var list = order
                                        list.remove(at: from)
                                        list.insert(d, at: to)
                                        order = list
                                    }
                                    dragging = nil
                                    dragOffset = 0
                                })
                        .onHover { (inside: Bool) in
                            if inside { NSCursor.openHand.push() } else { NSCursor.pop() }
                        }
                        .help(LS("Drag up or down to move this tool"))
                    row(id)
                }
                .background(GeometryReader { (g: GeometryProxy) in
                    Color.clear.preference(key: ReorderRowHeights.self, value: [id: g.size.height])
                })
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.accentColor.opacity(dragging == id ? 0.12 : 0))
                )
                .shadow(color: .black.opacity(dragging == id ? 0.25 : 0), radius: 6, y: 2)
                .offset(y: offset(id))
                .zIndex(dragging == id ? 1 : 0)
                .animation(dragging == id ? nil : .easeInOut(duration: 0.15), value: offset(id))
            }
        }
        .onPreferenceChange(ReorderRowHeights.self) { (h: [String: CGFloat]) in heights = h }
    }
}


/// The divider between the preview and a tool's settings: drag it left or right to make the panel wider
/// or narrower (within its limits); double-click returns to the standard width.
struct PanelResizeHandle: View {
    @Binding var width: Double
    let minWidth: CGFloat
    let maxWidth: CGFloat
    @State private var start: Double?
    @State private var hovering = false

    var body: some View {
        Rectangle()
            .fill(hovering || start != nil ? Color.accentColor.opacity(0.6) : Color(nsColor: .separatorColor))
            .frame(width: hovering || start != nil ? 2 : 1)
            .frame(maxHeight: .infinity)
            .overlay(
                Color.clear
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .onHover { h in
                        hovering = h
                        if h { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { g in
                                let s = start ?? min(Double(maxWidth), max(Double(minWidth), width))
                                if start == nil { start = s }
                                // dragging left widens the panel on the right
                                width = min(Double(maxWidth), max(Double(minWidth), s - Double(g.translation.width)))
                            }
                            .onEnded { _ in start = nil }
                    )
                    .onTapGesture(count: 2) { width = 420 }
            )
            .help(LS("Drag to make the settings wider or narrower; double-click for the standard width"))
    }
}
