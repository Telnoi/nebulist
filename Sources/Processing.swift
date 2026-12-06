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
    /// A broadband colour image (RGB, HaRGB): its channels are red, green and blue light, not lines, so
    /// NarrowbandNormalization (which treats them as S, H, O) does not apply.
    @Published private(set) var colourImage = false
    @Published private(set) var scopeRadius: Float = 20

    /// Last settings used in each dialog.
    var nbn = NBNParams()
    var curves = CurvesParams()
    var vectra = VectraParams()
    var lct = LCTParams()
    var scnr = SCNRParams()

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
        if colourImage { return "Not for broadband colour: its channels are red, green and blue light, not S, H and O lines." }
        return usesLineFiles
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
        colourImage = pipe.colourWorkflow
        if colourImage {
            await open(url, workDir: pipe.workDir, lines: nil)
            return
        }
        // The starless, stretched lines. A missing line is stood in for by another (no S: H, as palettes
        // such as HOO do not use S; mono: the one line for all three).
        func line(_ l: String) -> URL? { pipe.output(.starRemoval, l) }
        let lines = [line("S") ?? line("H") ?? line("O"),
                     line("H") ?? line("S") ?? line("O"),
                     line("O") ?? line("H") ?? line("S")].compactMap { $0 }
        await open(url, workDir: pipe.workDir, lines: lines.count == 3 ? lines : Self.findLines(in: pipe.workDir))
    }

    /// Opens any FITS file; looks for S, H, O files in a "DracoSHO work" folder next to it.
    func openFile(_ url: URL, pipe: Pipeline) async {
        let local = url.deletingLastPathComponent().appendingPathComponent("DracoSHO work", isDirectory: true)
        let work = FileManager.default.fileExists(atPath: local.path) ? local : pipe.workDir
        colourImage = false
        await open(url, workDir: work, lines: Self.findLines(in: work))
    }

    static func findLines(in work: URL?) -> [URL]? {
        guard let work else { return nil }
        // starless lines, else the stretched lines (stars kept), else the names of older versions
        for names in [["07_starless_S.fits", "07_starless_H.fits", "07_starless_O.fits"],
                      ["06_stretch_S.fits", "06_stretch_H.fits", "06_stretch_O.fits"],
                      ["07_S.fits", "07_H.fits", "07_O.fits"]] {
            let urls = names.map { work.appendingPathComponent($0) }
            if urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) { return urls }
        }
        return nil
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
        if colourImage { return nil }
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
    /// The image as it came from step 10 (before any Processing tool), at dialog-preview size.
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
        case .scnr(let p):
            r = SCNROp.apply(cur, p)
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
        scnr = SCNRParams()
    }

    private func remember(_ op: ToolOp) {
        switch op {
        case .nbn(let p): nbn = p
        case .curves(let p): curves = p
        case .vectra(let p): vectra = p
        case .lct(let p): lct = p
        case .scnr(let p): scnr = p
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
    case nbn, curves, vectra, lct, scnr, nxt
    var id: String { rawValue }

    var title: String {
        switch self {
        case .nbn: return "NarrowbandNormalization"
        case .curves: return "Curves"
        case .vectra: return "Vector Color Grading"
        case .lct: return "Local Contrast & Texture"
        case .scnr: return "Green Cast Removal"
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
    /// Green cast removal (SCNR).
    case scnr(SCNRParams)
    /// NoiseXTerminator with its command-line options and the rc-astro path.
    case nxt([String], String)

    var tool: ProcDialog {
        switch self {
        case .nbn: return .nbn
        case .curves: return .curves
        case .vectra: return .vectra
        case .lct: return .lct
        case .scnr: return .scnr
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
            if !p.selection.isEmpty { text += " (" + p.selection.label + ")" }
            return text
        case .vectra(let p):
            var parts: [String] = []
            for k in 0..<6 where p.hue[k] != 0 || p.saturation[k] != 0 {
                parts.append(String(format: "%@ %+.0f° %+.0f%%", VectraParams.names[k], p.hue[k], p.saturation[k]))
            }
            var text = parts.isEmpty ? "no change" : parts.joined(separator: ", ")
            if p.rangeEnabled { text += String(format: " (range %.2f–%.2f)", p.rangeMin, p.rangeMax) }
            if p.colourRange.enabled { text += " (" + p.colourRange.label + ")" }
            if !p.selection.isEmpty { text += " (" + p.selection.label + ")" }
            return text
        case .lct(let p):
            return String(format: "texture %.2f, structure %.2f, shadow authority %.0f%@",
                          p.texture, p.structure, p.shadowAuthority, p.isolateStars ? "" : ", stars not isolated")
                + (p.largeScale > 0 ? String(format: ", large scale %.2f", p.largeScale) : "")
                + (p.selection.isEmpty ? "" : " (" + p.selection.label + ")")
        case .scnr(let p):
            return p.summary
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
    /// `image` is the full-resolution render (for the zoomable view), not the fitted preview.
    @State private var imageIsFull = false
    /// Where the pointer is over the fitted image (0…1); pinching out of Fit grows around it.
    @State private var hoverPoint: UnitPoint?
    @State private var zoomAnchor: UnitPoint = .center
    /// After pinching out of Fit: on-screen size relative to the fitted size, kept until the full-resolution
    /// image is there, so the change from the preview to the zoomable view is one smooth movement.
    @State private var fromFitScale: CGFloat?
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
                    // until the full-resolution render is ready, the fitted preview stays, shown at the new zoom
                    if zoomFit || !imageIsFull {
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
            .frame(minWidth: 150, maxWidth: 210)
            Toggle(isOn: $showScope) {
                Label("Vector scope", systemImage: "scope")
            }
            .toggleStyle(.button)
            .fixedSize()
            .layoutPriority(1)
            .info("Shows the colours of the image as a cloud on a colour wheel: the angle is the hue, the distance from the centre the saturation. Useful to see which colours dominate and how a tool moves them.")
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                Button("Fit") { fromFitScale = nil; zoomFit = true }
                    .buttonStyle(.bordered)
                    .tint(zoomFit ? .accentColor : nil)
                Button { setZoom(currentZoom / 2) } label: { Image(systemName: "minus.magnifyingglass") }
                Text(zoomFit ? "Fit" : "\(Int((magnification * 100).rounded())) %")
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
        let full = !zoomFit
        guard let img = await render(original: original) else { return }
        if Task.isCancelled { return }
        image = img
        imageIsFull = full
        if full { fromFitScale = nil }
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

    static let toolIDs = ["nbn", "curves", "vectra", "lct", "scnr", "nxt", "match"]

    /// The saved order, with tools added in a newer version appended and unknown ones dropped.
    private var toolOrder: Binding<[String]> {
        Binding<[String]>(
            get: { () -> [String] in
                var list = toolOrderText.split(separator: ",").map(String.init).filter { Self.toolIDs.contains($0) }
                for id in Self.toolIDs where !list.contains(id) { list.append(id) }
                return list
            },
            set: { (v: [String]) in toolOrderText = v.joined(separator: ",") })
    }

    @ViewBuilder private func toolRow(_ id: String) -> some View {
        switch id {
        case "nbn":
            ToolButton(title: "NarrowbandNormalization", detail: proc.colourImage ? "Not for broadband colour (no S, H, O lines)" : "Palette, channel balance and adjustments",
                       icon: "slider.horizontal.3") { openWindow(id: ProcDialog.nbn.rawValue) }
                .disabled(proc.colourImage)
        case "curves":
            ToolButton(title: "Curves", detail: "Spline curves for RGB, channels, luminance, chroma and saturation",
                       icon: "point.topleft.down.curvedto.point.bottomright.up") { openWindow(id: ProcDialog.curves.rawValue) }
        case "vectra":
            ToolButton(title: "Vector Color Grading", detail: "Hue and saturation per color vector, with vector scope",
                       icon: "dial.min") { openWindow(id: ProcDialog.vectra.rawValue) }
        case "lct":
            ToolButton(title: "Local Contrast & Texture", detail: "Multiscale local contrast for fine texture and structure",
                       icon: "circle.grid.cross") { openWindow(id: ProcDialog.lct.rawValue) }
        case "scnr":
            ToolButton(title: "Green Cast Removal", detail: "SCNR: takes out a green tint, keeps the other colours",
                       icon: "leaf") { openWindow(id: ProcDialog.scnr.rawValue) }
        case "nxt":
            ToolButton(title: "Noise Reduction", detail: "NoiseXTerminator on the current image; repeat as often as needed",
                       icon: "wand.and.stars") { openWindow(id: ProcDialog.nxt.rawValue) }
        default:
            ToolButton(title: "Match Reference…", detail: "Find settings for the tools above that give your image the look of a reference image",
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
                // for broadband colour the greyed-out tool says it under its name
                if proc.hasImage && !proc.colourImage { Text("NarrowbandNormalization: " + proc.lineSourceText) }
            }

            Section {
                ReorderableList(order: toolOrder, ids: Self.toolIDs) { (id: String) in toolRow(id) }
            } header: {
                Text("Tools")
            } footer: {
                Text("Drag a tool by its handle (≡) to change the order; the order is kept.")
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
                    Text(title).font(.body.weight(.semibold))
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                // opens in its own window
                Image(systemName: "macwindow.on.rectangle").foregroundStyle(.secondary)
                    .help("Opens in its own window")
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
    /// Where the pointer is over the fitted image (0…1); pinching out of Fit grows around it.
    @State private var hoverPoint: UnitPoint?
    @State private var zoomAnchor: UnitPoint = .center
    /// Selection toolbar (Curves, Vector Color Grading, Local Contrast & Texture): the tool's selection and
    /// the image it is worked out on.
    var selection: Binding<SelectionMask>? = nil
    var selectionImage: AstroImage? = nil
    @State private var selTool: SelectionTool = .none
    /// The outline being drawn (image proportions).
    @State private var draft: [CGPoint] = []
    @State private var selPreview: SelectionPreview?
    @State private var selStart = CGPoint.zero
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
    func picking(_ active: Bool, _ handler: @escaping (CGPoint) -> Void) -> Self {
        var c = self
        c.pickActive = active
        c.onPick = handler
        return c
    }

    /// Adds the selection toolbar; the selection is worked out on `image` (the tool's preview image).
    func selecting(_ binding: Binding<SelectionMask>, image: AstroImage?) -> Self {
        var c = self
        c.selection = binding
        c.selectionImage = image
        return c
    }

    private var hasSelection: Bool { !(selection?.wrappedValue.isEmpty ?? true) }

    /// A point held to the image (proportions).
    private static func clampUnit(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(1, max(0, p.x)), y: min(1, max(0, p.y)))
    }

    /// The outline of the selection (or of the one being drawn), for an image occupying `r`.
    private func outlinePath(_ r: CGRect) -> Path {
        var path = Path()
        let drawing = !draft.isEmpty
        let shape = drawing ? selTool.shape : selection?.wrappedValue.shape
        let pts = drawing ? draft : (selection?.wrappedValue.points ?? [])
        guard let shape, pts.count >= 2 else { return path }
        let v = pts.map { CGPoint(x: r.minX + $0.x * r.width, y: r.minY + $0.y * r.height) }
        switch shape {
        case .rectangle, .ellipse:
            let a = v[0], b = v[v.count - 1]
            let box = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
            if shape == .rectangle { path.addRect(box) } else { path.addEllipse(in: box) }
        case .lasso:
            path.addLines(v)
            if !drawing { path.closeSubpath() }
        case .magicFill:
            break
        }
        if !drawing, shape == .magicFill, let loops = selPreview?.outline {
            for loop in loops where loop.count >= 3 {
                path.addLines(loop.map { CGPoint(x: r.minX + $0.x * r.width, y: r.minY + $0.y * r.height) })
                path.closeSubpath()
            }
        }
        return path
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
    private var wantsMouse: Bool { selection != nil || pickActive }

    private var drawsByDragging: Bool { selTool == .rectangle || selTool == .ellipse || selTool == .lasso }

    private var mouseCursor: NSCursor {
        drawsByDragging || selTool == .magicFill || (pickActive && selTool == .none) ? .crosshair : .openHand
    }

    /// The mouse on the preview, zoomed (from the zoom view) or fitted (from the drag gesture).
    /// Returns true when the tool takes the drag; otherwise the zoomed view pans.
    private func mouse(_ e: ZoomMouse) -> Bool {
        switch e.phase {
        case .down:
            selStart = Self.clampUnit(e.point)
            draft = []
            lastSeed = nil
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
        case .rectangle, .ellipse:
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
        guard let selection else { return }
        var s = selection.wrappedValue
        s.invert = false
        switch selTool {
        case .rectangle, .ellipse:
            guard drawn.count >= 2 else { return }
            let a = drawn[0], b = drawn[drawn.count - 1]
            guard abs(a.x - b.x) > 0.002, abs(a.y - b.y) > 0.002 else { return }
            s.shape = selTool.shape
            s.points = [a, b]
        case .lasso:
            guard drawn.count >= 3 else { return }
            let iw = CGFloat(selectionImage?.width ?? before?.width ?? 1)
            let ih = CGFloat(max(1, selectionImage?.height ?? before?.height ?? 1))
            s.shape = .lasso
            s.points = SelectionMask.closedSpline(drawn, aspect: iw / ih)
        case .none, .magicFill:
            return
        }
        selection.wrappedValue = s
    }

    /// A click: Magic Fill selects from that spot, the colour picker picks it; otherwise a click outside
    /// the selection removes the selection.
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
        guard let selection, hasSelection else { return }
        if inside && selection.wrappedValue.contains(p, preview: selPreview) { return }
        selection.wrappedValue.clear()
    }

    /// Magic Fill: adds the area connected to this spot (a new Magic Fill replaces another kind of selection).
    private func addSeed(_ p: CGPoint) {
        guard let selection, p.x >= 0, p.x <= 1, p.y >= 0, p.y <= 1 else { return }
        var s = selection.wrappedValue
        if s.shape != .magicFill {
            s.shape = .magicFill
            s.points = []
            s.invert = false
        }
        s.points.append(p)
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
                if selection != nil, !showBefore { fitSelection(fitted.size) }
            }
            .frame(width: fitted.width, height: fitted.height)
            .scaleEffect(max(1, pinchScale), anchor: zoomAnchor)
            .position(x: fitted.midX, y: fitted.midY)
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active(let p) = phase, fitted.width > 0, fitted.height > 0 {
                    hoverPoint = UnitPoint(x: min(1, max(0, (p.x - fitted.minX) / fitted.width)),
                                           y: min(1, max(0, (p.y - fitted.minY) / fitted.height)))
                    if wantsMouse { mouseCursor.set() }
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
        if selection != nil && !showBefore {
            // plain copies: the drawing runs in AppKit and must not read SwiftUI state
            let unit = outlinePath(CGRect(x: 0, y: 0, width: 1, height: 1)).cgPath
            let dim = draft.isEmpty ? selPreview?.image : nil
            let fraction = CGFloat(1 - outsideVisibility)
            draw = { r in Self.drawSelection(r, outline: unit, dim: dim, fraction: fraction) }
        }
        var input: ZoomInput? = nil
        if wantsMouse { input = ZoomInput(cursor: mouseCursor, handler: { e in self.mouse(e) }) }
        return ZoomableImage(image: img, magnification: $magnification, center: $center, overlay: draw, input: input)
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
            SelectionToolbar(selection: selection, tool: $selTool)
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
            selectionBar
            HStack(spacing: 0) {
                ZStack {
                    Color(nsColor: .underPageBackgroundColor)
                    if let img = (showBefore ? before : after) ?? before {
                        if zoomFit {
                            fitView(img)
                        } else {
                            zoomView(img)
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
        // Esc removes the selection first (the Close button's Esc is taken only while there is one)
        .onKey("\u{1b}", enabled: hasSelection || !draft.isEmpty) {
            draft = []
            if let selection { selection.wrappedValue.clear() }
        }
        .task(id: selectionKey) { await refreshSelection() }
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
        .task(id: RevKey(params: MaskKey(on: showMask, min: p.rangeMin, max: p.rangeMax, feather: p.feather, colour: p.colourRange, selection: p.selection), rev: baseRev)) {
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
    var selection = SelectionMask()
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
                .fixedSize()
                .info("Click this, then click a spot in the preview, for example the orange gas. The colour there (averaged over a few pixels of your image) decides which vector controls it: that vector is highlighted and its tab (Primary or Secondary) opens. With Automatic masking, the brightness of the area around the spot also sets Range Limiting.")
                if let pk = picked {
                    RoundedRectangle(cornerRadius: 3).fill(pk.color).frame(width: 18, height: 18)
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.secondary.opacity(0.5)))
                    Text("\(VectraParams.names[pk.vector]) (hue \(Int(pk.hue.rounded()))°)").font(.caption)
                        .lineLimit(1).fixedSize()
                }
                Spacer(minLength: 0)
            }
            IToggle("Automatic masking", isOn: $autoMask,
                    info: "With this on, picking a spot also measures how bright the area around it is (about 3 % of the image around the spot) and switches on Range Limiting (Luminance Range, further down) for exactly that brightness. Click a dark nebula and only the dark nebula is graded; click the bright gas and only the bright gas is. Turn on Show mask to check: white is graded.")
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
                        .onKey("m", enabled: p.rangeEnabled || p.colourRange.enabled || !p.selection.isEmpty) { showMask.toggle() }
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
        .selecting($p.selection, image: base)
        .onAppear {
            p = proc.vectra
            p.selection.clear()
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
        .task(id: RevKey(params: MaskKey(on: showMask, min: p.rangeMin, max: p.rangeMax, feather: p.feather, colour: p.colourRange, selection: p.selection), rev: baseRev)) {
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
                        onReset: { p.texture = 0; p.structure = 0; p.largeScale = 0 },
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
            ValueRow(label: "Large scale", value: $p.largeScale, range: 0...1, digits: 2, labelWidth: 80,
                     help: "Contrast of very large structures: large dark nebulae and faint dust that barely stand out from the sky. It works over about a twentieth of the image, so fine detail and noise are not boosted, and is softly limited so big bright areas do not get halos.\n\nBefore → after: dark clouds that barely lift from the background → clearly shaped dark nebulae. Use it after good noise reduction; too much makes the background blotchy.\n\nShadow Authority does not limit it: it works on heavily smoothed lightness, so there is no noise to protect, and darkening the dark nebulae in the faint areas is its purpose. A selection does limit it.")
            SectionTitle("Protection")
            ValueRow(label: "Shadow Authority", value: $p.shadowAuthority, range: 0...100, digits: 0, labelWidth: 80,
                     help: "Keeps Texture and Structure away from the faint, noisy background, so its noise is not sharpened. Higher: only clear signal is enhanced. Lower: the faintest gas is enhanced too, noise included.\n\nIt does not apply to Large scale, which works on smoothed lightness and is meant to shape the dark nebulae in the faint areas.")
            IToggle("Isolate Stars", isOn: $p.isolateStars)
                .help("Detects high-energy stellar profiles and excludes them from sharpening.")
            IToggle("Show protection mask (M)", isOn: $showMask)
                .help("Shows the active enhancement mask instead of the enhanced image. Shortcut: M")
                .onKey("m") { showMask.toggle() }
            Text("The luminance is split into wavelet scales: Texture boosts the two finest, Structure the next three, Large scale the very large structures (dark nebulae, faint dust). Colour is kept; only lightness detail changes.")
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
    var selection = SelectionMask()
    var authority: Double
    var stars: Bool
    var textureFirst: Bool
}


// MARK: - Green Cast Removal (SCNR)

/// How green is limited.
enum SCNRMethod: String, CaseIterable, Identifiable, Codable {
    case averageNeutral = "Average neutral"
    case maximumNeutral = "Maximum neutral"
    var id: String { rawValue }
}

struct SCNRParams: Codable, Equatable, Hashable {
    /// 0 … 1: how much of the excess green is removed.
    var amount: Double = 1.0
    var method: SCNRMethod = .averageNeutral
    /// Keeps each pixel's brightness: what green loses is given back evenly to all three channels.
    var preserveLightness = true

    var summary: String {
        String(format: "Green cast removal: %@, amount %.2f", method.rawValue.lowercased(), amount)
            + (preserveLightness ? ", lightness kept" : "")
    }
}

enum SCNROp {
    /// SCNR (subtractive chromatic noise reduction): green is held to the average (or the larger) of red
    /// and blue, so a green cast goes while real colours keep their hue. Optionally the brightness green
    /// loses is given back, so the image does not get darker where the cast was.
    static func apply(_ img: AstroImage, _ p: SCNRParams) -> AstroImage {
        guard img.channels >= 3, p.amount > 0 else { return img }
        var out = img
        let n = img.planeSize
        let k = Float(max(0, min(1, p.amount)))
        let maxMode = p.method == .maximumNeutral, keep = p.preserveLightness
        out.pixels.withUnsafeMutableBufferPointer { b in
            guard let px = b.baseAddress else { return }
            Par.ranges(n) { r in
                for i in r {
                    let R = px[i], G = px[n + i], B = px[2 * n + i]
                    let m = maxMode ? max(R, B) : (R + B) / 2
                    guard G > m else { continue }
                    let g = G - k * (G - m)
                    px[n + i] = g
                    if keep {
                        // Rec. 709 lightness lost by green, given back to all three
                        let lost = 0.7152 * (G - g)
                        px[i] = min(1, R + lost); px[n + i] = min(1, g + lost); px[2 * n + i] = min(1, B + lost)
                    }
                }
            }
        }
        return out
    }

    /// How much greener the image is than red and blue (0 = no cast), as a share of the brightness.
    static func cast(_ img: AstroImage) -> Float { ColourTools.greenExcess(img) }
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
        ToolDialogFrame(title: "Green Cast Removal", subtitle: "SCNR: green held to the average of red and blue",
                        before: before, after: after, computing: computing,
                        afterLabel: "Preview",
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
                     help: "How much of the excess green is removed: 1 holds green fully to the limit of the method, 0.5 removes half of the excess. Use less when some green is real (for example an SHO palette that should stay greenish).")
            Picker("Method", selection: $p.method) {
                ForEach(SCNRMethod.allCases) { (m: SCNRMethod) in Text(m.rawValue).tag(m) }
            }
            .info("Average neutral: green may be at most the average of red and blue (the usual choice, gentle on real colours). Maximum neutral: green may be at most the larger of red and blue (stronger; also takes the green out of cyan and teal).")
            IToggle("Preserve lightness", isOn: $p.preserveLightness,
                    info: "What green loses is given back evenly to red, green and blue, so areas that had a cast do not turn darker.")
            if !castText.isEmpty {
                Text(castText).font(.caption).foregroundStyle(.secondary)
            }
            Text("Almost nothing in deep sky is truly green, so a green tint is a cast: from the colour camera (twice as many green pixels), light pollution or a palette. Average neutral holds green to the average of red and blue (the usual choice); Maximum neutral to the larger of the two (stronger, it also takes green out of cyan).")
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
            castText = c > 0.02 ? String(format: "Measured green cast: %.0f %% of the brightness.", c * 100) : "No noticeable green cast measured."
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
                        .help("Drag up or down to move this tool")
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
