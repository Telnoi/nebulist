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

/// Longest side of the images the tool dialogs preview on.
let kDialogSide = 2048

// MARK: - Processor (state of the Processing step)

@MainActor
final class Processor: ObservableObject {
    /// One applied tool action; `url` holds the image after it.
    struct Step: Identifiable {
        let id = UUID()
        let op: ToolOp
        /// Where the result is (or will be) written when the tool window closes.
        var url: URL
        /// The result, kept in memory while a tool window is open.
        var image: AstroImage?
        var saved = false
        /// Small copies of the result (main view / tool windows), so undo and redo only swap images.
        var views: Views? = nil
        /// The tool-window session that applied it; only actions of the open session can be undone there.
        var session: UUID? = nil
        /// Shown from the tool's preview while the full-resolution result is still being computed.
        var computing = false
    }

    /// The downsampled copies that belong to one full-size image.
    struct Views {
        let preview: AstroImage
        let dialog: AstroImage
    }

    /// An undone action; its result is reused on redo when nothing changed in between.
    struct RedoEntry {
        let op: ToolOp
        /// The step the action was applied on (nil = the loaded image).
        let parent: UUID?
        var image: AstroImage?
        var views: Views? = nil
    }

    /// Applied actions, oldest first. The current image is the result of the last one (or the loaded image).
    @Published private(set) var steps: [Step] = []
    /// Undone actions per tool, most recent last.
    @Published private(set) var redoStacks: [ProcDialog: [RedoEntry]] = [:]
    /// Small copy of the current image (for the Fit view).
    @Published private(set) var preview: AstroImage?
    /// Small copy of the image as it was loaded.
    @Published private(set) var basePreview: AstroImage?
    @Published private(set) var busy: String?
    @Published private(set) var status: String?
    @Published private(set) var sourceURL: URL?
    @Published private(set) var revision = 0
    /// Changes only when a different image is loaded (the "original").
    private(set) var baseRevision = 0
    @Published private(set) var usesLineFiles = false
    @Published private(set) var scopeRadius: Float = 20

    /// Last settings used in each dialog.
    var nbn = NBNParams()
    var curves = CurvesParams()
    var vectra = VectraParams()
    var lct = LCTParams()

    private(set) var full: AstroImage?
    private var baseURL: URL?
    /// The loaded image, kept in memory.
    private var baseImage: AstroImage?
    private var baseViews: Views?
    private var fileCounter = 0
    private var folder: URL?
    private var lineURLs: [URL]?
    private var lineCache: NBNLines?
    /// S, H and O at full resolution, read once and then kept for every NBN apply / undo / redo.
    private var fullLines: NBNLines?
    private var dialogCache: (rev: Int, image: AstroImage)?
    private var originalFull: AstroImage?

    var hasImage: Bool { full != nil }

    /// Open tool windows: each opening starts a new session. Undo in a window only reaches the actions
    /// applied since it was opened, never those of an earlier (closed) round with the same tool.
    private var sessions: [ProcDialog: UUID] = [:]

    func beginSession(_ tool: ProcDialog) {
        sessions[tool] = UUID()
        redoStacks[tool] = []
    }

    func endSession(_ tool: ProcDialog) {
        sessions[tool] = nil
        redoStacks[tool] = []
    }

    private func inSession(_ s: Step, _ tool: ProcDialog) -> Bool {
        s.op.tool == tool && s.session != nil && s.session == sessions[tool]
    }

    /// Actions applied with the tool since its window was opened.
    func applied(_ tool: ProcDialog) -> [ToolOp] { steps.filter { inSession($0, tool) }.map(\.op) }
    /// Whether the tool has ever been applied to this image.
    func everApplied(_ tool: ProcDialog) -> Bool { steps.contains { $0.op.tool == tool } }
    func redoable(_ tool: ProcDialog) -> [ToolOp] { (redoStacks[tool] ?? []).map(\.op) }
    func canUndo(_ tool: ProcDialog) -> Bool { busy == nil && steps.contains { inSession($0, tool) } }
    func canRedo(_ tool: ProcDialog) -> Bool { busy == nil && !redoable(tool).isEmpty }
    var imageSize: CGSize? { full.map { CGSize(width: $0.width, height: $0.height) } }

    var lineSourceText: String {
        usesLineFiles
            ? "Uses the S, H and O images from “Generate S, H, O”."
            : "Uses the channels of the loaded image (R = S, G = H, B = O)."
    }

    // MARK: Loading

    /// File ▸ New: forgets the image and all applied actions.
    func reset() {
        pending?.cancel()
        pending = nil
        pendingCount = 0
        steps = []
        redoStacks = [:]
        preview = nil
        basePreview = nil
        status = nil
        sourceURL = nil
        full = nil
        baseURL = nil
        baseImage = nil
        baseViews = nil
        lineURLs = nil
        lineCache = nil
        fullLines = nil
        dialogCache = nil
        originalFull = nil
        usesLineFiles = false
        revision += 1
    }

    /// Loads the result of the LRGB combination step.
    func loadCombined(from pipe: Pipeline) async {
        guard let url = pipe.output(.combine, "SHO") ?? pipe.finalFile else { return }
        // HO only: there is no S line, so H stands in for it (palettes such as HOO do not use S).
        let lines = (pipe.hoOnly ? ["H", "H", "O"] : ["S", "H", "O"]).compactMap { pipe.output(.extract, $0) }
        await open(url, workDir: pipe.workDir, lines: lines.count == 3 ? lines : Self.findLines(in: pipe.workDir))
    }

    /// Opens any FITS file; looks for S, H, O files in a "DracoSHO work" folder next to it.
    func openFile(_ url: URL, pipe: Pipeline) async {
        let local = url.deletingLastPathComponent().appendingPathComponent("DracoSHO work", isDirectory: true)
        let work = FileManager.default.fileExists(atPath: local.path) ? local : pipe.workDir
        await open(url, workDir: work, lines: Self.findLines(in: work))
    }

    static func findLines(in work: URL?) -> [URL]? {
        guard let work else { return nil }
        let urls = ["07_S.fits", "07_H.fits", "07_O.fits"].map { work.appendingPathComponent($0) }
        return urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) } ? urls : nil
    }

    private func open(_ url: URL, workDir: URL?, lines: [URL]?) async {
        busy = "Loading \(url.lastPathComponent)…"
        defer { busy = nil }
        do {
            let img = try await Task.detached { try FITS.read(url) }.value
            var matching: [URL]? = nil
            if let lines, let d = FITS.dimensions(lines[0]), d.0 == img.width, d.1 == img.height {
                matching = lines
            }
            let dir = (workDir ?? FileManager.default.temporaryDirectory.appendingPathComponent("DracoSHO", isDirectory: true))
                .appendingPathComponent("Processing", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            folder = dir
            sourceURL = url
            lineURLs = matching
            usesLineFiles = matching != nil
            lineCache = nil
            fullLines = nil
            originalFull = nil
            baseURL = url
            baseImage = img
            steps = []
            redoStacks = [:]
            baseViews = await setCurrent(img)
            basePreview = preview
            baseRevision += 1
            let small = preview
            scopeRadius = await Task.detached { small.map { VectorScope.radius($0) } ?? 20 }.value
            status = nil
        } catch {
            status = "Could not open \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    /// Makes `img` the current image. Its small copies are reused when known (undo / redo),
    /// otherwise both are made at once in parallel. Returns them so the step can keep them.
    @discardableResult
    private func setCurrent(_ img: AstroImage, views known: Views? = nil) async -> Views {
        let v: Views
        if let known {
            v = known
        } else {
            v = await Task.detached { () -> Views in
                async let p = Preview.downsample(img)
                async let d = Preview.downsample(img, maxSide: kDialogSide)
                return Views(preview: await p, dialog: await d)
            }.value
        }
        full = img
        preview = v.preview
        revision += 1
        dialogCache = (revision, v.dialog)
        return v
    }

    // MARK: Images for the dialogs

    /// The current image at dialog-preview size.
    func dialogImage() async -> AstroImage? {
        if let c = dialogCache, c.rev == revision { return c.image }
        guard let img = full else { return nil }
        let rev = revision
        let side = kDialogSide
        let small = await Task.detached { Preview.downsample(img, maxSide: side) }.value
        dialogCache = (rev, small)
        return small
    }

    /// S, H and O at full resolution (read from disk only the first time).
    func linesFull() async -> NBNLines? {
        if let f = fullLines { return f }
        guard let baseURL else { return nil }
        let urls = lineURLs
        let base = baseImage
        let lines = try? await Task.detached { () -> NBNLines in
            // Without separate line files the lines are the step-9 image's channels, already in memory.
            if urls == nil, let b = base, b.channels >= 3 {
                return NBNLines(h: b.plane(1), s: b.plane(0), o: b.plane(2), width: b.width, height: b.height).withStats()
            }
            return try NBNOp.loadLines(urls, baseURL: baseURL).withStats()
        }.value
        fullLines = lines
        return lines
    }

    /// S, H and O at dialog-preview size.
    func previewLines() async -> NBNLines? {
        if let c = lineCache { return c }
        guard let full = await linesFull() else { return nil }
        let side = kDialogSide
        let lines = await Task.detached { full.downsampled(maxSide: side).withStats() }.value
        lineCache = lines
        return lines
    }

    /// The image as loaded, full size (for the Original view while zoomed).
    /// The image as it came from step 9 (before any Processing tool), at dialog-preview size.
    /// Not cached here: the dialog that asks keeps it for as long as it is open.
    func originalDialogImage() async -> AstroImage? {
        guard let img = await originalFullImage() else { return nil }
        let side = kDialogSide
        return await Task.detached { Preview.downsample(img, maxSide: side) }.value
    }

    func originalFullImage() async -> AstroImage? {
        // The step-9 image is kept in memory from the moment it is loaded, so no disk read is needed.
        if let b = baseImage { return b }
        if let o = originalFull { return o }
        if steps.isEmpty, let f = full { return f }
        guard let url = baseURL else { return nil }
        let img = try? await Task.detached { try FITS.read(url) }.value
        originalFull = img
        return img
    }

    // MARK: Applying tools (each tool keeps its own undo / redo)

    /// Runs one tool action on an image (off the main thread).
    nonisolated static func perform(_ op: ToolOp, on cur: AstroImage, lineURLs: [URL]?, baseURL: URL,
                                    lines memLines: NBNLines? = nil) async throws -> AstroImage {
        var r: AstroImage
        switch op {
        case .nbn(let p):
            let lines = try memLines ?? NBNOp.loadLines(lineURLs, baseURL: baseURL)
            r = NBNOp.apply(lines, original: cur, p)
        case .curves(let p):
            r = CurvesOp.apply(cur, p)
        case .vectra(let p):
            r = VectraOp.apply(cur, p)
        case .lct(let p):
            r = LocalContrastOp.apply(cur, p)
        case .nxt(let args, let toolPath):
            r = try await NoiseReduction.run(cur, args: args, toolPath: toolPath)
        }
        r.header = cur.header
        return r
    }

    private func nextURL(_ op: ToolOp) -> URL? {
        fileCounter += 1
        return folder?.appendingPathComponent(String(format: "%03d_", fileCounter) + op.tool.fileName + ".fits")
    }

    // MARK: Instant apply: show the tool's preview now, finish full resolution in the background

    /// Full-resolution computations still running, one after the other (each waits for the one before).
    private var pending: Task<Void, Never>?
    @Published private(set) var pendingCount = 0

    /// Waits until every full-resolution result is ready.
    func settle() async {
        while let p = pending {
            await p.value
            if pending == nil || pendingCount == 0 { break }
        }
    }

    /// Back to the default settings in every tool window (after Match Reference: its settings, ranges and
    /// masks are in the applied steps, and must not be left behind in the tools).
    func resetToolSettings() {
        nbn = NBNParams()
        curves = CurvesParams()
        vectra = VectraParams()
        lct = LCTParams()
    }

    private func remember(_ op: ToolOp) {
        switch op {
        case .nbn(let p): nbn = p
        case .curves(let p): curves = p
        case .vectra(let p): vectra = p
        case .lct(let p): lct = p
        case .nxt: break
        }
    }

    /// Applies an action on top of the current image. Returns false when it failed.
    /// With `preview` (the tool window's result at preview size for exactly these settings) the change
    /// shows at once and the full-resolution image is computed in the background.
    @discardableResult
    func apply(_ op: ToolOp, preview quickImage: AstroImage? = nil) async -> Bool {
        guard busy == nil else { return false }
        redoStacks[op.tool] = []
        if let quickImage, op.tool != .nxt { return await appendQuick(op, quickImage) }
        await settle()
        return await append(op)
    }

    private func appendQuick(_ op: ToolOp, _ quickImage: AstroImage, session forced: UUID? = nil) async -> Bool {
        guard full != nil, let url = nextURL(op) else { return false }
        remember(op)
        let small = await Task.detached { Preview.downsample(quickImage) }.value
        let views = Views(preview: small, dialog: quickImage)
        let parent = steps.last?.id
        let step = Step(op: op, url: url, image: nil, views: views,
                        session: forced ?? sessions[op.tool], computing: true)
        steps.append(step)
        preview = views.preview
        revision += 1
        dialogCache = (revision, views.dialog)
        status = "\(op.tool.title) applied (finishing at full resolution…)"
        let before = pending
        pendingCount += 1
        pending = Task { [weak self] in
            await before?.value
            await self?.finish(step.id, parent: parent)
        }
        return true
    }

    /// Computes a step's full-resolution result in the background and swaps it in.
    private func finish(_ id: UUID, parent: UUID?) async {
        defer {
            pendingCount = max(0, pendingCount - 1)
            if pendingCount == 0 { pending = nil }
        }
        guard let k = steps.firstIndex(where: { $0.id == id }), let baseURL else { return }   // undone meanwhile
        let op = steps[k].op
        let input: AstroImage
        do { input = try await image(before: k) } catch { return }
        let urls = lineURLs
        let mem: NBNLines? = op.tool == .nbn ? await linesFull() : nil
        let result: AstroImage
        do {
            result = try await Task.detached {
                try await Processor.perform(op, on: input, lineURLs: urls, baseURL: baseURL, lines: mem)
            }.value
        } catch {
            if let j = steps.firstIndex(where: { $0.id == id }) {
                steps.remove(at: j)
                status = "\(op.tool.title) failed: \(error.localizedDescription)"
                if j == steps.count {
                    let below = j == 0 ? baseImage : steps[j - 1].image
                    if let below { await setCurrent(below, views: j == 0 ? baseViews : steps[j - 1].views) }
                }
            }
            return
        }
        guard let j = steps.firstIndex(where: { $0.id == id }) else { return }
        let exact = await Task.detached { () -> Views in
            async let p = Preview.downsample(result)
            async let d = Preview.downsample(result, maxSide: kDialogSide)
            return Views(preview: await p, dialog: await d)
        }.value
        guard let j2 = steps.firstIndex(where: { $0.id == id }), j2 == j else { return }
        steps[j].image = result
        steps[j].views = exact
        steps[j].computing = false
        if j == steps.count - 1 {
            await setCurrent(result, views: exact)
            if pendingCount <= 1 { status = "\(op.tool.title) applied." }
        }
    }

    private func append(_ op: ToolOp, cached: AstroImage? = nil, cachedViews: Views? = nil) async -> Bool {
        guard let cur = full, let baseURL, let url = nextURL(op) else { return false }
        remember(op)
        let result: AstroImage
        if let cached {
            result = cached
        } else {
            busy = "Applying \(op.tool.title)…"
            defer { busy = nil }
            let urls = lineURLs
            let mem: NBNLines? = op.tool == .nbn ? await linesFull() : nil
            do {
                result = try await Jobs.run(op.tool.title) {
                    try await Processor.perform(op, on: cur, lineURLs: urls, baseURL: baseURL, lines: mem)
                }
            } catch is AbortError {
                status = "\(op.tool.title) stopped with Esc (not applied)."
                return false
            } catch {
                status = "\(op.tool.title) failed: \(error.localizedDescription)"
                return false
            }
        }
        let views = await setCurrent(result, views: cachedViews)
        steps.append(Step(op: op, url: url, image: result, views: views, session: sessions[op.tool]))
        status = "\(op.tool.title) applied."
        return true
    }

    /// The image after step k − 1 (the loaded image for k = 0), from memory when possible.
    private func image(before k: Int) async throws -> AstroImage {
        if k == 0 {
            if let b = baseImage { return b }
            guard let url = baseURL else { throw ImageFileError.unsupported("No image loaded.") }
            return try await Task.detached { try FITS.read(url) }.value
        }
        if let img = steps[k - 1].image { return img }
        let url = steps[k - 1].url
        return try await Task.detached { try FITS.read(url) }.value
    }

    /// The last applied reference match: its steps, and the steps it replaced (re-applied on undo).
    /// Kept here, not in the Match window, so "Undo match" still works after the window was closed.
    @Published var matchRecord: (ids: [UUID], replaced: [ToolOp])?

    /// The ids of the last `count` actions (newest last).
    func topStepIDs(_ count: Int) -> [UUID] { steps.suffix(count).map(\.id) }

    /// Takes back actions that are still the topmost ones (e.g. a whole reference match), without
    /// recomputing anything: the image below them is shown again. False if something was applied on top.
    @discardableResult
    func removeTop(_ ids: [UUID]) async -> Bool {
        guard busy == nil, !ids.isEmpty, steps.suffix(ids.count).map(\.id) == ids else { return false }
        let wasComputing = steps.suffix(ids.count).contains { $0.computing }
        steps.removeLast(ids.count)
        let below = steps.last
        if !wasComputing { await settle() }
        if let img = below == nil ? baseImage : below?.image {
            await setCurrent(img, views: below == nil ? baseViews : below?.views)
        } else {
            preview = (below?.views ?? baseViews)?.preview ?? preview
            revision += 1
            if let d = (below?.views ?? baseViews)?.dialog { dialogCache = (revision, d) }
        }
        status = "Reference match undone."
        return true
    }

    /// Removes the tool's last applied action; later actions of other tools are recomputed on top.
    func undo(_ tool: ProcDialog) async {
        guard busy == nil, let k0 = steps.lastIndex(where: { inSession($0, tool) }) else { return }
        // The top action is still finishing in the background: drop it without waiting.
        if k0 == steps.count - 1 && steps[k0].computing {
            let removed = steps.removeLast()
            let parent = steps.last?.id
            redoStacks[tool, default: []].append(RedoEntry(op: removed.op, parent: parent, image: nil, views: removed.views))
            let below = steps.last
            preview = (below?.views ?? baseViews)?.preview ?? preview
            revision += 1
            if let d = (below?.views ?? baseViews)?.dialog { dialogCache = (revision, d) }
            if let img = below == nil ? baseImage : below?.image { full = img }
            status = "Undid \(removed.op.summary)."
            return
        }
        await settle()
        guard let k = steps.lastIndex(where: { inSession($0, tool) }), let baseURL else { return }
        busy = "Undoing \(tool.title)…"
        defer { busy = nil }
        let removed = steps[k]
        let later = Array(steps[(k + 1)...])
        let urls = lineURLs
        let mem: NBNLines? = later.contains { $0.op.tool == .nbn } ? await linesFull() : nil
        do {
            let start = try await image(before: k)
            var rebuilt = Array(steps[..<k])
            var cur = start
            // Small copies of the image below the undone action, when nothing has to be recomputed.
            var curViews: Views? = later.isEmpty ? (k == 0 ? baseViews : steps[k - 1].views) : nil
            for s in later {
                guard let u = nextURL(s.op) else { return }
                let input = cur
                cur = try await Task.detached {
                    try await Processor.perform(s.op, on: input, lineURLs: urls, baseURL: baseURL, lines: mem)
                }.value
                rebuilt.append(Step(op: s.op, url: u, image: cur, session: s.session))
                curViews = nil
            }
            // The undone result can be reused on redo only if it sat on top (nothing recomputed after it).
            let parent: UUID? = k == 0 ? nil : rebuilt[k - 1].id
            redoStacks[tool, default: []].append(RedoEntry(op: removed.op, parent: parent,
                                                           image: later.isEmpty ? removed.image : nil,
                                                           views: later.isEmpty ? removed.views : nil))
            let v = await setCurrent(cur, views: curViews)
            if !rebuilt.isEmpty && rebuilt[rebuilt.count - 1].views == nil { rebuilt[rebuilt.count - 1].views = v }
            steps = rebuilt
            status = "Undid \(removed.op.summary)."
        } catch {
            status = "Undo failed: \(error.localizedDescription)"
        }
    }

    /// Re-applies the tool's most recently undone action on top of the current image.
    func redo(_ tool: ProcDialog) async {
        guard busy == nil else { return }
        var stack = redoStacks[tool] ?? []
        guard let entry = stack.popLast() else { return }
        redoStacks[tool] = stack
        // Reuse the kept result when the image is still the one it was applied on.
        let same = entry.parent == steps.last?.id
        let reusable = same ? entry.image : nil
        let views = same && reusable != nil ? entry.views : nil
        let ok: Bool
        if reusable == nil, same, let v = entry.views, entry.op.tool != .nxt {
            // shown at once from the kept preview, full resolution recomputed in the background
            ok = await appendQuick(entry.op, v.dialog)
        } else {
            await settle()
            ok = await append(entry.op, cached: reusable, cachedViews: views)
        }
        if !ok { redoStacks[tool, default: []].append(entry) }
    }

    /// Called when a tool window closes: writes the results to disk and frees the memory they used.
    func flush() async {
        await settle()
        let pending = steps.enumerated().filter { !$0.element.saved && $0.element.image != nil }
        let lastIndex = steps.count - 1
        if !pending.isEmpty {
            let jobs = pending.map { ($0.offset, $0.element.url, $0.element.image!, $0.element.op.summary) }
            let written = await Task.detached { () -> [Int] in
                var ok: [Int] = []
                for (i, url, img, summary) in jobs {
                    if (try? FITS.write(img, to: url, history: ["Nebulist processing: \(summary)"])) != nil { ok.append(i) }
                }
                return ok
            }.value
            for i in written where i < steps.count {
                steps[i].saved = true
                // Keep the current image in memory; the rest is read back from disk if ever needed.
                if i != lastIndex { steps[i].image = nil; steps[i].views = nil }
            }
        }
        for key in redoStacks.keys {
            redoStacks[key] = redoStacks[key]?.map { RedoEntry(op: $0.op, parent: $0.parent, image: nil, views: nil) }
        }
    }

    // MARK: Project save / restore

    /// The loaded image, the S/H/O lines, and every applied action with its result file.
    var projectBase: URL? { baseURL }
    var projectLines: [URL]? { lineURLs }

    /// Writes every action's result into `dir` (from memory where possible) and returns the actions
    /// with their file names, in order.
    func exportSteps(to dir: URL) async throws -> [(ToolOp, String)] {
        await settle()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var out: [(ToolOp, String)] = []
        for (i, st) in steps.enumerated() {
            let name = String(format: "%03d_", i + 1) + st.op.tool.fileName + ".fits"
            let dest = dir.appendingPathComponent(name)
            if let img = st.image {
                let summary = st.op.summary
                try await Task.detached { try FITS.write(img, to: dest, history: ["Nebulist processing: \(summary)"]) }.value
            } else if st.url.standardizedFileURL != dest.standardizedFileURL {
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.copyItem(at: st.url, to: dest)
            }
            out.append((st.op, name))
        }
        return out
    }

    /// Opens the saved base image and puts the saved actions back (their results are read from disk);
    /// new actions are written next to them.
    func restoreProject(base: URL, lines: [URL]?, steps saved: [(ToolOp, URL)], folder dir: URL) async {
        await open(base, workDir: dir, lines: lines)
        guard !saved.isEmpty, full != nil else { return }
        folder = dir.appendingPathComponent("Processing", isDirectory: true)
        steps = saved.map { Step(op: $0.0, url: $0.1, image: nil, saved: true) }
        fileCounter = saved.count + 1
        for (op, _) in saved { remember(op) }
        busy = "Loading the processed image…"
        defer { busy = nil }
        if let last = saved.last?.1, let img = try? await Task.detached(operation: { try FITS.read(last) }).value {
            steps[steps.count - 1].image = img
            steps[steps.count - 1].views = await setCurrent(img)
        }
        status = "Restored \(saved.count) processing step\(saved.count == 1 ? "" : "s")."
    }

    // MARK: Saving

    func save(to url: URL, tiff: Bool) async {
        await settle()
        guard let img = full else { return }
        busy = "Saving…"
        defer { busy = nil }
        let names = steps.map(\.op.summary)
        do {
            try await Task.detached {
                if tiff {
                    try TIFF.write16(img, to: url)
                } else {
                    try FITS.write(img, to: url, history: names.map { "Nebulist processing: \($0)" })
                }
            }.value
            status = "Saved \(url.lastPathComponent)."
        } catch {
            status = "Saving failed: \(error.localizedDescription)"
        }
    }
}

/// Renders an already non-linear image for display.
func renderPlain(_ img: AstroImage?) async -> CGImage? {
    guard let img else { return nil }
    return await Task.detached { Preview.render(img, display: .none) }.value
}

/// `task(id:)` key: the settings plus whether the inputs are loaded.
struct ReadyKey<P: Equatable>: Equatable {
    let params: P
    let ready: Bool
}

// MARK: - Processing step

enum ProcDialog: String, Identifiable {
    case nbn, curves, vectra, lct, nxt
    var id: String { rawValue }

    var title: String {
        switch self {
        case .nbn: return "NarrowbandNormalization"
        case .curves: return "Curves"
        case .vectra: return "Vector Color Grading"
        case .lct: return "Local Contrast & Texture"
        case .nxt: return "Noise Reduction"
        }
    }

    var fileName: String { title.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "&", with: "And") }
}

/// An applied tool action with its settings.
enum ToolOp: Codable {
    case nbn(NBNParams)
    case curves(CurvesParams)
    case vectra(VectraParams)
    case lct(LCTParams)
    /// NoiseXTerminator with its command-line options and the rc-astro path.
    case nxt([String], String)

    var tool: ProcDialog {
        switch self {
        case .nbn: return .nbn
        case .curves: return .curves
        case .vectra: return .vectra
        case .lct: return .lct
        case .nxt: return .nxt
        }
    }

    /// Short description for the history lists.
    var summary: String {
        switch self {
        case .nbn(let p):
            return String(format: "%@, OIII %.2f, SII %.2f, shadow %.2f", p.palette.rawValue, p.oiiiBoost, p.siiBoost, p.shadowPoint)
        case .curves(let p):
            let changed = CurveDomain.allCases.filter { !p.isIdentity($0) }.map(\.rawValue)
            var text = changed.isEmpty ? "no curve change" : changed.joined(separator: ", ")
            if p.rangeEnabled { text += String(format: " (range %.2f–%.2f)", p.rangeMin, p.rangeMax) }
            if p.colourRange.enabled { text += " (" + p.colourRange.label + ")" }
            return text
        case .vectra(let p):
            var parts: [String] = []
            for k in 0..<6 where p.hue[k] != 0 || p.saturation[k] != 0 {
                parts.append(String(format: "%@ %+.0f° %+.0f%%", VectraParams.names[k], p.hue[k], p.saturation[k]))
            }
            var text = parts.isEmpty ? "no change" : parts.joined(separator: ", ")
            if p.rangeEnabled { text += String(format: " (range %.2f–%.2f)", p.rangeMin, p.rangeMax) }
            if p.colourRange.enabled { text += " (" + p.colourRange.label + ")" }
            return text
        case .lct(let p):
            return String(format: "texture %.2f, structure %.2f, shadow authority %.0f%@",
                          p.texture, p.structure, p.shadowAuthority, p.isolateStars ? "" : ", stars not isolated")
        case .nxt(let args, _):
            return args.isEmpty ? "NoiseXTerminator, default settings" : "NoiseXTerminator " + args.joined(separator: " ")
        }
    }
}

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
    @State private var image: CGImage?
    @State private var scope: CGImage?
    @State private var loading = false

    private var renderKey: String {
        "\(proc.revision)|\(showOriginal)|\(display.rawValue)|\(zoomFit)"
    }

    private var scopeKey: String { "\(proc.revision)|\(showOriginal)|\(showScope)" }

    var body: some View {
        VStack(spacing: 0) {
            toolbar.padding(8)
            Divider()
            ZStack {
                Color(nsColor: .underPageBackgroundColor)
                if let image {
                    if zoomFit {
                        fitView(image)
                    } else {
                        ZoomableImage(image: image, magnification: $magnification, center: $center)
                    }
                } else {
                    Text(proc.hasImage ? "Rendering…" : "Run the workflow through “LRGB combination”, or open a FITS file, to start processing.")
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding()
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
                if let b = proc.busy {
                    VStack {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(b).font(.callout)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                        .padding(10)
                        Spacer()
                    }
                }
                GeometryReader { geo in
                    Color.clear
                        .onAppear { areaSize = geo.size }
                        .onChange(of: geo.size) { areaSize = $0 }
                }
                .allowsHitTesting(false)
            }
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
                Text("Result").tag(false)
                Text("Original").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 170)
            .info("Compare the result with the image as it was loaded into Processing. Hold the space bar to see the original; release it to return to the result.")
            IPicker("Display", selection: $display) {
                ForEach(DisplayStretch.allCases) { Text($0.rawValue).tag($0) }
            }
            .frame(width: 210)
            Toggle(isOn: $showScope) {
                Label("Vector scope", systemImage: "scope")
            }
            .toggleStyle(.button)
            .info("Shows the colours of the image as a cloud on a colour wheel: the angle is the hue, the distance from the centre the saturation. Useful to see which colours dominate and how a tool moves them.")
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                Button("Fit") { zoomFit = true }
                    .buttonStyle(.bordered)
                    .tint(zoomFit ? .accentColor : nil)
                Button { setZoom(currentZoom / 2) } label: { Image(systemName: "minus.magnifyingglass") }
                Text(zoomFit ? "Fit" : "\(Int((magnification * 100).rounded())) %")
                    .monospacedDigit()
                    .frame(minWidth: 52)
                Button { setZoom(currentZoom * 2) } label: { Image(systemName: "plus.magnifyingglass") }
                Button("1:1") { setZoom(1) }
            }
            .disabled(!proc.hasImage)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var currentZoom: CGFloat { zoomFit ? (fitMagnification() ?? 0.25) : magnification }

    private func setZoom(_ z: CGFloat) {
        magnification = min(ZoomableImage.maxZoom, max(ZoomableImage.minZoom, z))
        zoomFit = false
    }

    private func fitMagnification() -> CGFloat? {
        guard let s = proc.imageSize, s.width > 0, s.height > 0 else { return nil }
        return min(areaSize.width / s.width, areaSize.height / s.height)
    }

    private func fitView(_ img: CGImage) -> some View {
        GeometryReader { geo in
            Image(decorative: img, scale: 1)
                .resizable()
                .interpolation(.medium)
                .aspectRatio(contentMode: .fit)
                .frame(width: geo.size.width, height: geo.size.height)
                .scaleEffect(max(1, pinchScale))
                .contentShape(Rectangle())
                .gesture(
                    MagnificationGesture()
                        .onChanged { pinchScale = $0 }
                        .onEnded { value in
                            pinchScale = 1
                            if value > 1.02 { setZoom((fitMagnification() ?? 0.25) * value) }
                        }
                )
        }
    }

    /// Rendered result/original kept in memory so switching (space bar) is instant;
    /// dropped whenever the image changes (apply, undo, redo, load).
    @State private var renderCache: [String: CGImage] = [:]

    private func cacheKey(original: Bool) -> String {
        // The original never changes while an image is loaded, so its render survives apply / undo / redo.
        original ? "orig|\(proc.baseRevision)|\(display.rawValue)|\(zoomFit)"
                 : "\(proc.revision)|false|\(display.rawValue)|\(zoomFit)"
    }

    private func render(original: Bool) async -> CGImage? {
        let key = cacheKey(original: original)
        if let c = renderCache[key] { return c }
        let src: AstroImage?
        if original {
            src = zoomFit ? proc.basePreview : await proc.originalFullImage()
        } else {
            src = zoomFit ? proc.preview : proc.full
        }
        guard let src else { return nil }
        let disp = display
        let img = await Task.detached { Preview.render(src, display: disp) }.value
        if let img {
            // keep the original and the current result only
            let rev = "\(proc.revision)|"
            renderCache = renderCache.filter { $0.key.hasPrefix(rev) || $0.key.hasPrefix("orig|\(proc.baseRevision)|") }
            if renderCache.count >= 8 { renderCache = [:] }
            renderCache[key] = img
        }
        return img
    }

    private func reload() async {
        guard proc.hasImage else { image = nil; renderCache = [:]; return }
        let original = showOriginal
        if renderCache[cacheKey(original: original)] == nil { loading = true }
        defer { loading = false }
        guard let img = await render(original: original) else { return }
        image = img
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

    var body: some View {
        Form {
            Section {
                Button {
                    Task { await proc.flush() }
                    pipe.selectedStage = .starComposer
                    pipe.selectedItem = "Final"
                } label: {
                    Label("Next step: Star composer", systemImage: "arrow.right").frame(maxWidth: .infinity)
                }
                // grey until something has been applied in Processing, then blue
                .buttonStyle(.borderedProminent)
                .tint(proc.steps.isEmpty ? Color.gray : Color.accentColor)
                .disabled(!proc.hasImage)
            }

            Section {
                if let u = proc.sourceURL {
                    LabeledContent("Image", value: u.lastPathComponent)
                }
                if let s = proc.imageSize {
                    LabeledContent("Size", value: "\(Int(s.width)) × \(Int(s.height))")
                }
                HStack {
                    Button("Load combined result") { Task { await proc.loadCombined(from: pipe) } }
                        .disabled(pipe.output(.combine, "SHO") == nil && pipe.finalFile == nil)
                    Button("Open FITS…") { openFile() }
                }
                .disabled(proc.busy != nil)
            } header: {
                Text("Image")
            } footer: {
                if proc.hasImage { Text("NarrowbandNormalization: " + proc.lineSourceText) }
            }

            Section("Tools") {
                ToolButton(title: "NarrowbandNormalization", detail: "Palette, channel balance and adjustments",
                           icon: "slider.horizontal.3") { openWindow(id: ProcDialog.nbn.rawValue) }
                ToolButton(title: "Curves", detail: "Spline curves for RGB, channels, luminance, chroma and saturation",
                           icon: "point.topleft.down.curvedto.point.bottomright.up") { openWindow(id: ProcDialog.curves.rawValue) }
                ToolButton(title: "Vector Color Grading", detail: "Hue and saturation per color vector, with vector scope",
                           icon: "dial.min") { openWindow(id: ProcDialog.vectra.rawValue) }
                ToolButton(title: "Local Contrast & Texture", detail: "Multiscale local contrast for fine texture and structure",
                           icon: "circle.grid.cross") { openWindow(id: ProcDialog.lct.rawValue) }
                ToolButton(title: "Noise Reduction", detail: "NoiseXTerminator on the current image; repeat as often as needed",
                           icon: "wand.and.stars") { openWindow(id: ProcDialog.nxt.rawValue) }
                ToolButton(title: "Match Reference…", detail: "Find settings for the tools above that give your image the look of a reference image",
                           icon: "sparkle.magnifyingglass") { openWindow(id: "match") }
            }
            .disabled(!proc.hasImage || proc.busy != nil)

            Section("Save") {
                Button("Save as FITS (32-bit)…") { save(tiff: false) }
                Button("Save as TIFF (16-bit)…") { save(tiff: true) }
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
        let base = pipe.settings.outputName.trimmingCharacters(in: .whitespaces)
        panel.nameFieldStringValue = "\(base.isEmpty ? "SHO" : base)_processed.\(ext)"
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
                    Text(title).font(.body.weight(.semibold))
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "ellipsis.rectangle").foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .info(HelpTexts.lookup(title))
    }
}

// MARK: - Dialog building blocks

/// Common layout: preview on the left, controls on the right, buttons at the bottom.
struct ToolDialogFrame<Overlay: View, Controls: View>: View {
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
    /// While true, a click on the preview reports the spot (0…1 of the image, from the top left).
    var pickActive = false
    var onPick: ((CGPoint) -> Void)? = nil
    @EnvironmentObject var proc: Processor
    @State private var showBefore = false
    @State private var zoomFit = true
    @State private var magnification: CGFloat = 1
    @State private var center = CGPoint(x: 0.5, y: 0.5)
    @State private var pinchScale: CGFloat = 1
    @State private var areaSize = CGSize(width: 800, height: 600)

    /// Preview pixels per full-resolution image pixel.
    private var pixelScale: CGFloat {
        guard let img = before ?? after, let full = proc.imageSize, full.width > 0 else { return 1 }
        return CGFloat(img.width) / full.width
    }

    private var fitMagnification: CGFloat {
        guard let img = before ?? after, img.width > 0, img.height > 0 else { return 1 }
        return min((areaSize.width - 16) / CGFloat(img.width), (areaSize.height - 16) / CGFloat(img.height))
    }

    private var currentZoom: CGFloat { zoomFit ? fitMagnification : magnification }

    private func setZoom(_ z: CGFloat) {
        magnification = min(ZoomableImage.maxZoom, max(ZoomableImage.minZoom, z))
        zoomFit = false
    }

    /// Click-to-pick on the preview (`active` switches it on; the spot goes to `handler`).
    func picking(_ active: Bool, _ handler: @escaping (CGPoint) -> Void) -> Self {
        var c = self
        c.pickActive = active
        c.onPick = handler
        return c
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
            u = center.x + (loc.x - size.width / 2) / (magnification * iw)
            v = center.y + (loc.y - size.height / 2) / (magnification * ih)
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
                .help("Undone; Redo applies it again")
            }
        }
    }

    init(title: String, subtitle: String, before: CGImage?, after: CGImage?, computing: Bool,
         afterLabel: String = "Preview", tool: ProcDialog, applying: Bool,
         onUndo: @escaping () -> Void, onRedo: @escaping () -> Void,
         onReset: @escaping () -> Void, onApply: @escaping () -> Void,
         @ViewBuilder overlay: () -> Overlay, @ViewBuilder controls: () -> Controls) {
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
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.title3.bold())
                Text(subtitle).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            Divider()
            HStack(spacing: 0) {
                ZStack {
                    Color(nsColor: .underPageBackgroundColor)
                    if let img = (showBefore ? before : after) ?? before {
                        if zoomFit {
                            GeometryReader { geo in
                                Image(decorative: img, scale: 1)
                                    .resizable()
                                    .interpolation(.medium)
                                    .aspectRatio(contentMode: .fit)
                                    .frame(width: geo.size.width, height: geo.size.height)
                                    .scaleEffect(max(1, pinchScale))
                                    .contentShape(Rectangle())
                                    .gesture(
                                        MagnificationGesture()
                                            .onChanged { pinchScale = $0 }
                                            .onEnded { value in
                                                pinchScale = 1
                                                if value > 1.02 { setZoom(fitMagnification * value) }
                                            }
                                    )
                            }
                            .padding(8)
                        } else {
                            ZoomableImage(image: img, magnification: $magnification, center: $center)
                        }
                    } else {
                        ProgressView()
                    }
                    GeometryReader { geo in
                        Color.clear
                            .onAppear { areaSize = geo.size }
                            .onChange(of: geo.size) { areaSize = $0 }
                    }
                    .allowsHitTesting(false)
                    if !showBefore { overlay }
                    if pickActive, let img = (showBefore ? before : after) ?? before {
                        GeometryReader { geo in
                            Color.white.opacity(0.001)
                                .contentShape(Rectangle())
                                .onHover { inside in if inside { NSCursor.crosshair.push() } else { NSCursor.pop() } }
                                .onDisappear { NSCursor.arrow.set() }
                                .onTapGesture(coordinateSpace: .local) { loc in
                                    if let pt = imagePoint(loc, in: geo.size, image: img) { onPick?(pt) }
                                }
                        }
                    }
                    VStack {
                        HStack {
                            Text(showBefore ? "Original" : afterLabel)
                                .font(.caption.bold())
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Color.black.opacity(0.6), in: Capsule())
                                .foregroundStyle(.white)
                            Spacer()
                            if computing { ProgressView().controlSize(.small) }
                        }
                        Spacer()
                    }
                    .padding(10)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        controls
                        toolHistory
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 420)
            }
            Divider()
            HStack {
                IToggle("Show original", isOn: $showBefore)
                    .help("Compare the preview with the image before this tool. Hold the space bar to see the original; release it to return to the preview.")
                Divider().frame(height: 18)
                HStack(spacing: 4) {
                    Button("Fit") { zoomFit = true }
                        .buttonStyle(.bordered)
                        .tint(zoomFit ? .accentColor : nil)
                    Button { setZoom(currentZoom / 2) } label: { Image(systemName: "minus.magnifyingglass") }
                    Text(zoomFit ? "Fit" : "\(Int((magnification * pixelScale * 100).rounded())) %")
                        .monospacedDigit()
                        .frame(minWidth: 52)
                        .help("Zoom: pinch on the trackpad, or hold ⌘ and scroll. Drag to move around. 100 % = full image resolution.")
                    Button { setZoom(currentZoom * 2) } label: { Image(systemName: "plus.magnifyingglass") }
                    Button("1:1") { setZoom(1 / pixelScale) }
                        .help("Full image resolution (the preview is a reduced copy, so this is as close as it gets)")
                }
                .disabled(before == nil)
                Spacer()
                if applying {
                    ProgressView().controlSize(.small)
                    Text("Applying…").foregroundStyle(.secondary)
                }
                Button(action: onUndo) {
                    Label("Undo", systemImage: "arrow.uturn.backward")
                }
                .help("Undo the last action applied with this tool")
                .keyboardShortcut("z", modifiers: .command)
                .disabled(applying || !proc.canUndo(tool))
                Button(action: onRedo) {
                    Label("Redo", systemImage: "arrow.uturn.forward")
                }
                .help("Re-apply the last undone action of this tool")
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(applying || !proc.canRedo(tool))
                Button("Reset", action: onReset)
                    .help("Reset the sliders (applied actions stay)")
                Button("Close") { closeWindow() }
                    .keyboardShortcut(.cancelAction)
                Button("Apply", action: onApply)
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(applying || proc.busy != nil)
            }
            .padding(12)
        }
        .frame(minWidth: 980, maxWidth: .infinity, minHeight: 620, maxHeight: .infinity)
        .holdSpace { showBefore = $0 }   // hold space: original, release: preview
        .onAppear { proc.beginSession(tool) }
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
            Text(text.uppercased())
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            if let t = HelpTexts.lookup(text) { InfoButton(text: t).controlSize(.small) }
        }
        .padding(.top, 4)
    }
}

/// Label, numeric field and slider on one line (PixInsight style).
struct ValueRow: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var digits = 3
    var labelWidth: CGFloat = 130
    var help: String? = nil

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .frame(width: labelWidth, alignment: .trailing)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            TextField("", value: Binding(get: { value }, set: { value = min(range.upperBound, max(range.lowerBound, $0)) }),
                      format: .number.precision(.fractionLength(digits)))
                .multilineTextAlignment(.trailing)
                .frame(width: 64)
            Slider(value: $value, in: range)
            if let t = help ?? HelpTexts.lookup(label) { InfoButton(text: t) }
        }
        .help(help ?? HelpTexts.lookup(label) ?? "")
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

    var body: some View {
        ToolDialogFrame(title: "NarrowbandNormalization", subtitle: proc.lineSourceText,
                        before: before, after: after, computing: computing,
                        tool: .nbn, applying: applying,
                        onUndo: { history { await proc.undo(.nbn); return true } },
                        onRedo: { history { await proc.redo(.nbn); return true } },
                        onReset: { p = NBNParams() },
                        onApply: {
                            let params = p
                            let q = quick?.key == RevKey(params: p, rev: baseRev) ? quick?.image : nil
                            history { await proc.apply(.nbn(params), preview: q) }
                        }) {
            EmptyView()
        } controls: {
            HStack(spacing: 8) {
                Text("Palette:").frame(width: 130, alignment: .trailing)
                Picker("", selection: $p.palette) {
                    ForEach(NBNPalette.allCases) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .frame(width: 160)
                .info(key: "Palette")
            }
            Text(p.palette.help).font(.caption).foregroundStyle(.secondary).padding(.leading, 138)
            if p.palette == .ratio {
                Text(p.ratioLUT.isEmpty ? "No colour table learned yet: shown as SHO. Run Match Reference to learn one from a reference image."
                                        : "Colour table learned from a reference (\(RatioLUT.nu)×\(RatioLUT.nv) ratios × \(RatioLUT.ng) brightness levels). Boosts and the shadow point change the ratios it looks up.")
                    .font(.caption).foregroundStyle(p.ratioLUT.isEmpty ? Color.orange : Color.secondary).padding(.leading, 138)
            }
            if p.palette == .custom {
                GroupBox("Custom mix") {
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
                                Text("Includes curved terms fitted by Match Reference (colour changes with brightness).")
                                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                Button("Remove") { p.mixQuad = [] }
                            }
                        }
                        Button("Reset to SHO") {
                            p.mix = NBNParams().mix
                            p.mixOffset = [0, 0, 0]
                            p.mixQuad = []
                        }
                    }
                    .padding(4)
                }
            }
            GroupBox("Line black points") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(0..<3, id: \.self) { k in
                        ValueRow(label: ["SII:", "Hα:", "OIII:"][k], value: Binding(
                            get: { p.lineBlack.count == 3 ? p.lineBlack[k] : 0 },
                            set: { v in
                                if p.lineBlack.count != 3 { p.lineBlack = [0, 0, 0] }
                                p.lineBlack[k] = v
                            }), range: 0...0.8,
                            help: "Raises this line's black point: it then only adds colour where its signal is strong (e.g. SII only on the bright edges, not in the faint gas).")
                    }
                }
                .padding(4)
            }
            HStack(spacing: 8) {
                Text("Lightness:").frame(width: 130, alignment: .trailing)
                Picker("", selection: $p.lightness) {
                    ForEach(NBNLightness.allCases) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .frame(width: 160)
                .info(key: "Lightness")
            }
            .help("Replace the lightness with that of the original image, of one line, or of a mix of the lines")
            if p.lightness == .mix {
                GroupBox("Lightness line mix") {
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

            GroupBox("Synthetic green blend") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text("Blend mode:").frame(width: 130, alignment: .trailing)
                        Picker("", selection: $p.blendMode) {
                            ForEach(NBNBlendMode.allCases) { Text($0.rawValue).tag($0) }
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

            GroupBox("Channel controls") {
                VStack(alignment: .leading, spacing: 8) {
                    ValueRow(label: "SCNR:", value: $p.scnr, range: 0...1)
                    ValueRow(label: "OIII boost:", value: $p.oiiiBoost, range: 0.25...4)
                    ValueRow(label: "SII boost:", value: $p.siiBoost, range: 0.25...4)
                }
                .padding(4)
            }

            GroupBox("Adjustments") {
                VStack(alignment: .leading, spacing: 8) {
                    ValueRow(label: "Shadow point:", value: $p.shadowPoint, range: 0...1)
                    ValueRow(label: "Highlight reduction:", value: $p.highlightReduction, range: 0.5...4)
                    ValueRow(label: "Brightness:", value: $p.brightness, range: 0.5...4)
                }
                .padding(4)
            }

            GroupBox("Clipping protection") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text("Bright colours:").frame(width: 130, alignment: .trailing)
                        Picker("", selection: $p.protection) {
                            ForEach(ColorProtection.allCases) { Text($0.rawValue).tag($0) }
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

            Text("Normalization follows VeraLux Alchemy: SII and OIII are shifted so their background matches Hα's, then scaled about that background so their signal strength (99.5th percentile − median) matches Hα's. The boosts multiply that gain. Shadow point 0 keeps the background; 1 moves the black point to Hα's noise floor.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear {
            p = proc.nbn
            if pipe.hoOnly && !p.palette.usesSyntheticGreen && !proc.everApplied(.nbn) { p.palette = .hoo }
        }
        .onDisappear { before = nil; after = nil; quick = nil }   // release the kept images when the tool closes
        .task {
            lines = await proc.previewLines()
            await loadBase()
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

    private func loadBase() async {
        original = await proc.dialogImage()
        // "Original" for NarrowbandNormalization is always the LRGB combination from step 9,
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
        ToolDialogFrame(title: "Curves", subtitle: "Spline-based photometric sculpting",
                        before: before, after: showMask ? maskImage : after, computing: computing,
                        afterLabel: showMask ? "Mask (white = curves applied)" : "Preview",
                        tool: .curves, applying: applying,
                        onUndo: { history { await proc.undo(.curves); return true } },
                        onRedo: { history { await proc.redo(.curves); return true } },
                        onReset: { p.curves = [:]; selected = nil },
                        onApply: { apply() }) {
            EmptyView()
        } controls: {
            SectionTitle("Curve Domain")
            IPicker("Domain", selection: $domain) {
                ForEach(CurveDomain.allCases) { d in
                    Text(p.isIdentity(d) ? d.rawValue : "\(d.rawValue)  •").tag(d)
                }
            }
            .help("• marks domains whose curve has been changed")

            SectionTitle("Curve")
            CurveEditor(points: points, histogram: histogram, color: curveColor, selected: $selected)
                .frame(width: 380, height: 380)
            Text("Drag the curve to add or move points. Right-click an interior point to remove it.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let i = selected, i < points.wrappedValue.count {
                HStack(spacing: 8) {
                    Text("Input")
                    TextField("", value: pointBinding(i, \.x), format: .number.precision(.fractionLength(4)))
                        .frame(width: 70)
                    Text("Output")
                    TextField("", value: pointBinding(i, \.y), format: .number.precision(.fractionLength(4)))
                        .frame(width: 70)
                }
            }
            HStack {
                Button("Reset curve") {
                    p.curves[domain] = nil
                    selected = nil
                }
                Button("Reset all curves") {
                    p.curves = [:]
                    selected = nil
                }
            }

            SectionTitle("Luminance Range")
            IToggle("Enable Range Limiting", isOn: $p.rangeEnabled)
                .help("Apply the curves only to pixels in a brightness range")
            Group {
                ValueRow(label: "Range Min", value: $p.rangeMin, range: 0...1, labelWidth: 80)
                ValueRow(label: "Range Max", value: $p.rangeMax, range: 0...1, labelWidth: 80)
                ValueRow(label: "Feather", value: $p.feather, range: 0...1, labelWidth: 80)
                IToggle("Show mask (M)", isOn: $showMask)
                    .help("Show the range mask in the preview: white = curves fully applied, black = untouched. Shortcut: M")
                    .onKey("m", enabled: p.rangeEnabled || p.colourRange.enabled) { showMask.toggle() }
            }
            .disabled(!p.rangeEnabled)

            SectionTitle("Colour Range")
            ColourRangeEditor(range: $p.colourRange, showMask: $showMask, what: "curves")
        }
        .onAppear {
            var start = proc.curves
            start.curves = [:]
            p = start
        }
        .onChange(of: domain) { _ in selected = nil }
        .onDisappear { before = nil; after = nil; quick = nil }   // release the kept images when the tool closes
        .task { await loadBase() }
        .onChange(of: p.rangeEnabled) { on in if !on && !p.colourRange.enabled { showMask = false } }
        .onChange(of: p.colourRange.enabled) { on in if !on && !p.rangeEnabled { showMask = false } }
        .task(id: RevKey(params: MaskKey(on: showMask, min: p.rangeMin, max: p.rangeMax, feather: p.feather, colour: p.colourRange), rev: baseRev)) {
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
        .task(id: RevKey(params: p, rev: baseRev)) {
            guard let b = base else { return }
            try? await Task.sleep(nanoseconds: 40_000_000)
            if Task.isCancelled { return }
            computing = true
            let params = p, rev = baseRev
            let img = await Task.detached { CurvesOp.apply(b, params) }.value
            if Task.isCancelled { return }
            quick = (RevKey(params: params, rev: rev), img)
            after = await renderPlain(img)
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
    var min: Double
    var max: Double
    var feather: Double
    var colour = ColourRange()
}

/// Controls for a colour range mask (Curves, Vector Color Grading).
struct ColourRangeEditor: View {
    @Binding var range: ColourRange
    @Binding var showMask: Bool
    let what: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            IToggle("Enable Colour Range", isOn: $range.enabled)
                .help("Apply the \(what) only to one range of hues (e.g. only the blue gas or only the golden edges), whatever their brightness. Combines with the luminance range.")
            Group {
                HStack(spacing: 8) {
                    ValueRow(label: "Hue", value: $range.center, range: 0...360, digits: 0, labelWidth: 80)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(ColourRangeEditor.swatch(range.center))
                        .frame(width: 22, height: 16)
                }
                ValueRow(label: "Width", value: $range.width, range: 10...180, digits: 0, labelWidth: 80,
                         help: "How wide the selected colour range is, in degrees. Hues within half of this on either side of the centre are fully selected.\n\nWider: neighbouring colours change too. Narrower: only colours very close to the chosen hue.")
                ValueRow(label: "Feather", value: $range.feather, range: 0...90, digits: 0, labelWidth: 80,
                         help: "A soft edge beyond the width, in degrees: colours just outside the range are changed partly, so there are no abrupt colour borders.")
                IToggle("Show mask", isOn: $showMask)
                    .help("Show the mask in the preview: white = fully applied, black = untouched")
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
    /// Waiting for a click on the preview.
    @State private var picking = false
    @State private var pickNote: String?
    /// With the eyedropper: also set the luminance range to the brightness of the picked colour's areas.
    @AppStorage("vectraAutoMask") private var autoMask = false
    @State private var base: AstroImage?
    @State private var before: CGImage?
    @State private var after: CGImage?
    @State private var scopeAfter: CGImage?
    @State private var computing = false
    @State private var showMask = false
    @State private var maskImage: CGImage?
    @State private var applying = false
    @State private var baseRev = 0
    @State private var quick: (key: RevKey<VectraParams>, image: AstroImage)?

    static let colors: [Color] = [.red, .yellow, .green, .cyan, .blue, Color(red: 1, green: 0.2, blue: 1)]

    var body: some View {
        ToolDialogFrame(title: "Vector Color Grading", subtitle: "Vector color grading & chromatic surgery in LCH space",
                        before: before, after: showMask ? maskImage : after, computing: computing,
                        afterLabel: showMask ? "Mask (white = grading applied)" : "Preview",
                        tool: .vectra, applying: applying,
                        onUndo: { history { await proc.undo(.vectra); return true } },
                        onRedo: { history { await proc.redo(.vectra); return true } },
                        onReset: { clearVectors() },
                        onApply: { apply() }) {
            EmptyView()
        } controls: {
            HStack(spacing: 8) {
                Button {
                    picking.toggle()
                    if picking { pickNote = "Click a spot in the preview (Fit or zoomed)." }
                } label: {
                    Label(picking ? "Click the image…" : "Pick a colour", systemImage: "eyedropper")
                }
                .buttonStyle(.borderedProminent)
                .tint(picking ? Color.accentColor : Color.gray)
                .info("Click this, then click a spot in the preview, for example the orange gas. The colour there (averaged over a few pixels of your image) decides which vector controls it: that vector is highlighted and its tab (Primary or Secondary) opens. With Automatic masking, the brightness of the area around the spot also sets Range Limiting.")
                IToggle("Automatic masking", isOn: $autoMask,
                        info: "With this on, picking a spot also measures how bright the area around it is (about 3 % of the image around the spot) and switches on Range Limiting (Luminance Range, further down) for exactly that brightness. Click a dark nebula and only the dark nebula is graded; click the bright gas and only the bright gas is. Turn on Show mask to check: white is graded.")
                if let pk = picked {
                    RoundedRectangle(cornerRadius: 3).fill(pk.color).frame(width: 18, height: 18)
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.secondary.opacity(0.5)))
                    Text("\(VectraParams.names[pk.vector]) (hue \(Int(pk.hue.rounded()))°)").font(.caption)
                }
            }
            if let note = pickNote {
                Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Picker("", selection: $primary) {
                Text("Primary Vectors").tag(true)
                Text("Secondary Vectors").tag(false)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            ForEach(primary ? [0, 2, 4] : [1, 3, 5], id: \.self) { k in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Circle().fill(Self.colors[k]).frame(width: 10, height: 10)
                        Text("\(VectraParams.names[k]) Vector (\(Int(VectraParams.angles[k])) deg)").font(.headline)
                    }
                    ValueRow(label: "Hue Shift", value: $p.hue[k], range: -60...60, digits: 0, labelWidth: 80,
                             help: "Turns \(VectraParams.names[k].lowercased()) toward its neighbours on the colour wheel: negative toward \(VectraParams.names[(k + 5) % 6].lowercased()), positive toward \(VectraParams.names[(k + 1) % 6].lowercased()). Up to ±60°.\n\nExample: −20 → \(VectraParams.names[k].lowercased()) areas look more like \(VectraParams.names[(k + 5) % 6].lowercased()). Only pixels of this colour change.")
                    ValueRow(label: "Saturation", value: $p.saturation[k], range: -100...500, digits: 0, labelWidth: 80,
                             help: "Makes \(VectraParams.names[k].lowercased()) colours stronger (positive) or paler (negative). +100 doubles their saturation, +500 makes it six times as strong, −100 makes them grey.\n\nBefore → after (+100): pale \(VectraParams.names[k].lowercased()) gas → vivid \(VectraParams.names[k].lowercased()). Very high values can bring out colour noise; check with Show original.")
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

            VStack(alignment: .leading, spacing: 10) {
                SectionTitle("Protection (Neutrality Lock)")
                Text("Shadow Authority (Background Lock)")
                ValueRow(label: "", value: $p.shadowAuthority, range: 0...100, digits: 0, labelWidth: 0,
                         help: HelpTexts.lookup("Shadow Authority"))
            }
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle("Luminance Range")
                IToggle("Enable Range Limiting", isOn: $p.rangeEnabled)
                    .help("Apply the grading only to pixels in a brightness range")
                Group {
                    ValueRow(label: "Range Min", value: $p.rangeMin, range: 0...1, labelWidth: 80)
                    ValueRow(label: "Range Max", value: $p.rangeMax, range: 0...1, labelWidth: 80)
                    ValueRow(label: "Feather", value: $p.feather, range: 0...1, labelWidth: 80)
                    IToggle("Show mask (M)", isOn: $showMask)
                        .help("Show the range mask in the preview: white = grading fully applied, black = untouched. Shortcut: M")
                        .onKey("m", enabled: p.rangeEnabled || p.colourRange.enabled) { showMask.toggle() }
                }
                .disabled(!p.rangeEnabled)
            }
            VStack(alignment: .leading, spacing: 10) {
            SectionTitle("Colour Range")
            ColourRangeEditor(range: $p.colourRange, showMask: $showMask, what: "grading")
            }
            SectionTitle("Vector Scope")
            VectorScopeView(image: scopeAfter, params: p)
                .frame(width: 280, height: 280)
                .frame(maxWidth: .infinity)
            Text("Colors in the a*/b* plane: hue around the circle, chroma outward. Squares mark the six vectors; a line shows where each is rotated and how far its chroma is pushed.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .picking(picking) { pt in pick(at: pt) }
        .onAppear {
            p = proc.vectra
            clearVectors()
        }
        .onDisappear { before = nil; after = nil; quick = nil }   // release the kept images when the tool closes
        .task { await loadBase() }
        .onChange(of: p.rangeEnabled) { on in if !on && !p.colourRange.enabled { showMask = false } }
        // ticking Automatic masking after a colour was picked applies it to that colour straight away
        // Automatic masking on: Range Limiting for the picked spot (or ask for one); off: Range Limiting off
        .onChange(of: autoMask) { on in
            if on {
                if let pt = pickedPoint {
                    autoRange(at: pt)
                } else {
                    picking = true
                    pickNote = "Automatic masking: click a spot in the preview; Range Limiting is set to the brightness of the area around it."
                }
            } else {
                p.rangeEnabled = false
                showMask = false
                if pickedPoint != nil { pickNote = "Automatic masking off: Range Limiting switched off." }
            }
        }
        .onChange(of: p.colourRange.enabled) { on in if !on && !p.rangeEnabled { showMask = false } }
        .task(id: RevKey(params: MaskKey(on: showMask, min: p.rangeMin, max: p.rangeMax, feather: p.feather, colour: p.colourRange), rev: baseRev)) {
            guard showMask, let b = base else { return }
            let params = p
            let m = await Task.detached { VectraOp.mask(b, params) }.value
            if Task.isCancelled { return }
            maskImage = await renderPlain(m)
        }
        .task(id: RevKey(params: p, rev: baseRev)) {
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
            after = await renderPlain(result.0)
            scopeAfter = result.1
            computing = false
        }
    }

    /// A spot picked in the preview: its colour (5 × 5 pixels of the image, before this tool's grading)
    /// in the tool's own LCH space decides the vector.
    private func pick(at pt: CGPoint) {
        picking = false
        guard let img = base, img.channels >= 3 else { pickNote = "The image is still loading; try again in a moment."; return }
        let w = img.width, h = img.height, n = img.planeSize, px = img.pixels
        let cx = min(w - 1, max(0, Int(pt.x * CGFloat(w)))), cy = min(h - 1, max(0, Int(pt.y * CGFloat(h))))
        var r: Float = 0, g: Float = 0, b: Float = 0, cnt: Float = 0
        for y in max(0, cy - 2)...min(h - 1, cy + 2) {
            for x in max(0, cx - 2)...min(w - 1, cx + 2) {
                let i = y * w + x
                r += px[i]; g += px[n + i]; b += px[2 * n + i]; cnt += 1
            }
        }
        r /= cnt; g /= cnt; b /= cnt
        let lab = ColorMath.lab(r, g, b, gamma: false)
        let chroma = Double((lab.1 * lab.1 + lab.2 * lab.2).squareRoot())
        var hue = Double(atan2f(lab.2, lab.1)) * 180 / .pi
        if hue < 0 { hue += 360 }
        func dist(_ k: Int) -> Double { let d = abs(hue - VectraParams.angles[k]); return min(d, 360 - d) }
        let order = (0..<6).sorted { dist($0) < dist($1) }
        let k = order[0]
        let second: Int? = dist(order[1]) < 45 ? order[1] : nil
        picked = (k, Color(.sRGB, red: Double(min(1, r)), green: Double(min(1, g)), blue: Double(min(1, b))), hue, chroma, second)
        pickedPoint = pt
        primary = k % 2 == 0
        if chroma < 3 {
            pickNote = "This spot is almost grey, so the vectors hardly change it. Pick a more colourful area."
        } else if let s = second {
            pickNote = "Mostly controlled by \(VectraParams.names[k]) (\(Int(dist(k).rounded()))° away); \(VectraParams.names[s]) (\(Int(dist(s).rounded()))° away, on the \(s % 2 == 0 ? "Primary" : "Secondary") tab) also affects it."
        } else {
            pickNote = "Controlled by \(VectraParams.names[k]) (\(Int(dist(k).rounded()))° away)."
        }
        if autoMask { autoRange(at: pt) }
    }

    /// Automatic masking: Range Limiting set to the brightness of the AREA that was clicked (brightness as
    /// Range Limiting measures it, the mean of R, G and B): the 5th to 95th percentile of the pixels within
    /// 3 % of the image around the spot, with a little room so the area's own pixels are fully inside
    /// (the mask is half strength exactly at Min and Max). Clicking a dark nebula masks the dark nebula,
    /// clicking bright gas masks the bright gas.
    private func autoRange(at pt: CGPoint) {
        guard let img = base, img.channels >= 3 else {
            pickNote = (pickNote ?? "") + " Automatic masking needs the image to be loaded; try again in a moment."
            return
        }
        let w = img.width, h = img.height, n = img.planeSize, px = img.pixels
        let cx = min(w - 1, max(0, Int(pt.x * CGFloat(w)))), cy = min(h - 1, max(0, Int(pt.y * CGFloat(h))))
        let rad = max(4, Int(0.03 * CGFloat(min(w, h))))
        var lums: [Float] = []
        lums.reserveCapacity((2 * rad + 1) * (2 * rad + 1))
        for y in max(0, cy - rad)...min(h - 1, cy + rad) {
            for x in max(0, cx - rad)...min(w - 1, cx + rad) {
                let i = y * w + x
                lums.append((px[i] + px[n + i] + px[2 * n + i]) / 3)
            }
        }
        guard lums.count >= 25 else { return }
        let centre = (px[cy * w + cx] + px[n + cy * w + cx] + px[2 * n + cy * w + cx]) / 3
        let hi0 = Quantile.select(&lums, 0.95)
        let lo0 = Quantile.select(&lums, 0.05)
        let lo1 = min(lo0, centre), hi1 = max(hi0, centre)
        // soft edge in proportion to the range, and the range opened by half of it so the area is at full strength
        let fe = min(0.15, max(0.02, Double(hi1 - lo1) * 0.5))
        let lo = max(0, Double(lo1) - fe / 2), hi = min(1, Double(hi1) + fe / 2)
        p.rangeMin = (lo * 1000).rounded(.down) / 1000
        p.rangeMax = (hi * 1000).rounded(.up) / 1000
        p.feather = (fe * 1000).rounded() / 1000
        p.rangeEnabled = true
        pickNote = (pickNote ?? "") + String(format: " Range Limiting set to %.3f–%.3f, feather %.3f (brightness of the area around the spot).", p.rangeMin, p.rangeMax, p.feather)
    }

    private func clearVectors() {
        p.hue = [Double](repeating: 0, count: 6)
        p.saturation = [Double](repeating: 0, count: 6)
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
        history { await proc.apply(.vectra(params), preview: q) }
    }

    /// Runs an apply / undo / redo, then refreshes the preview from the new current image.
    private func history(_ action: @escaping () async -> Bool) {
        applying = true
        Task {
            if await action() { clearVectors() }
            await loadBase()
            applying = false
        }
    }
}


/// Vector scope: density of the a*/b* plane with graticule and the six grading vectors.
struct VectorScopeView: View {
    let image: CGImage?
    var params: VectraParams? = nil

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
}


// MARK: - Noise reduction (NoiseXTerminator)

enum NoiseReduction {
    /// Runs NoiseXTerminator on an image through the rc-astro command line.
    static func run(_ img: AstroImage, args: [String], toolPath: String) async throws -> AstroImage {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DracoSHO-nxt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("in.fits"), output = dir.appendingPathComponent("out.fits")
        try FITS.write(img, to: input, history: ["Nebulist processing: noise reduction input"])
        try await Tools.rcAstro(path: toolPath, product: "nxt", input: input, output: output, extraArgs: args,
                                progress: { _ in }, log: { _ in })
        var out = try FITS.read(output)
        if out.channels != img.channels || out.width != img.width || out.height != img.height {
            throw ImageFileError.unsupported("NoiseXTerminator returned an image of a different size.")
        }
        out.header = img.header
        return out
    }
}

struct NXTDialog: View {
    @EnvironmentObject var pipe: Pipeline
    @EnvironmentObject var proc: Processor
    @State private var settings = RCSettings()
    @State private var extra = ""
    @State private var base: AstroImage?
    @State private var before: CGImage?
    @State private var after: CGImage?
    @State private var computing = false
    @State private var applying = false
    @State private var baseRev = 0
    @State private var previewError: String?

    private var args: [String] {
        guard let product = pipe.rcProducts["nxt"] else { return Tools.splitArgs(extra) }
        return RCLogic.arguments(product: product, settings: settings) + Tools.splitArgs(extra)
    }

    var body: some View {
        ToolDialogFrame(title: "Noise Reduction", subtitle: "NoiseXTerminator",
                        before: before, after: after, computing: computing,
                        tool: .nxt, applying: applying,
                        onUndo: { history { await proc.undo(.nxt); return true } },
                        onRedo: { history { await proc.redo(.nxt); return true } },
                        onReset: { settings = RCSettings(); extra = "" },
                        onApply: {
                            let op = ToolOp.nxt(args, pipe.settings.tools.rcAstro)
                            history { await proc.apply(op) }
                        }) {
            EmptyView()
        } controls: {
            Form {
                RCEditor(key: "nxt", settings: $settings, extra: $extra)
            }
            .formStyle(.grouped)
            .frame(minHeight: 420)
            if let e = previewError {
                Text(e).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Text("The preview runs NoiseXTerminator on the reduced preview copy a moment after you change a setting. Apply runs it on the full image; you can apply it again on the result as often as needed.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear {
            settings = pipe.settings.nxt
            extra = pipe.settings.nxtArgs
        }
        .onDisappear { before = nil; after = nil }   // release the kept images when the tool closes
        .task {
            if pipe.rcProducts["nxt"] == nil { await pipe.loadRCProducts() }
            await loadBase()
        }
        .task(id: RevKey(params: args, rev: baseRev)) {
            guard let b = base else { return }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if Task.isCancelled { return }
            computing = true
            previewError = nil
            let a = args, path = pipe.settings.tools.rcAstro
            do {
                let img = try await Task.detached { try await NoiseReduction.run(b, args: a, toolPath: path) }.value
                if Task.isCancelled { return }
                after = await renderPlain(img)
            } catch {
                previewError = "Preview failed: \(error.localizedDescription)"
            }
            computing = false
        }
    }

    private func loadBase() async {
        base = await proc.dialogImage()
        // "Original" is the image as it was when this tool was opened, whatever has been applied since;
        // it is kept while this window is open.
        if before == nil { before = await renderPlain(base) }
        after = before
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
        ToolDialogFrame(title: "Local Contrast & Texture", subtitle: "Multiscale local contrast on the luminance",
                        before: before, after: showMask ? maskImage : after, computing: computing,
                        afterLabel: showMask ? "Protection mask (white = enhanced)" : "Preview",
                        tool: .lct, applying: applying,
                        onUndo: { history { await proc.undo(.lct); return true } },
                        onRedo: { history { await proc.redo(.lct); return true } },
                        onReset: { p.texture = 0; p.structure = 0 },
                        onApply: {
                            let params = p
                            let q = quick?.key == RevKey(params: p, rev: baseRev) ? quick?.image : nil
                            history { await proc.apply(.lct(params), preview: q) }
                        }) {
            EmptyView()
        } controls: {
            SectionTitle("Enhancement")
            ValueRow(label: "Texture", value: $p.texture, range: 0...1, digits: 2, labelWidth: 80)
            ValueRow(label: "Structure", value: $p.structure, range: 0...1, digits: 2, labelWidth: 80)
            SectionTitle("Protection")
            ValueRow(label: "Shadow Authority", value: $p.shadowAuthority, range: 0...100, digits: 0, labelWidth: 80)
            IToggle("Isolate Stars", isOn: $p.isolateStars)
                .help("Detects high-energy stellar profiles and excludes them from sharpening.")
            IToggle("Show protection mask (M)", isOn: $showMask)
                .help("Shows the active enhancement mask instead of the enhanced image. Shortcut: M")
                .onKey("m") { showMask.toggle() }
            Text("The luminance is split into wavelet scales: Texture boosts the two finest, Structure the next three. Colour is kept; only lightness detail changes.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear {
            p = proc.lct
            p.texture = 0
            p.structure = 0
        }
        .onDisappear { before = nil; after = nil; quick = nil }   // release the kept images when the tool closes
        .task { await loadBase() }
        .task(id: RevKey(params: LCTMaskKey(on: showMask, authority: p.shadowAuthority, stars: p.isolateStars,
                                             textureFirst: p.texture * 1.5 >= p.structure), rev: baseRev)) {
            guard showMask, let b = base else { return }
            let params = p
            let m = await Task.detached { LocalContrastOp.mask(b, params) }.value
            if Task.isCancelled { return }
            maskImage = await renderPlain(m)
        }
        .task(id: RevKey(params: p, rev: baseRev)) {
            guard let b = base else { return }
            try? await Task.sleep(nanoseconds: 120_000_000)
            if Task.isCancelled { return }
            computing = true
            let params = p, rev = baseRev
            let img = await Task.detached { LocalContrastOp.apply(b, params) }.value
            if Task.isCancelled { return }
            quick = (RevKey(params: params, rev: rev), img)
            after = await renderPlain(img)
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
    var authority: Double
    var stars: Bool
    var textureFirst: Bool
}
