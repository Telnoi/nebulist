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
//
// The Processing step's model, shared by the Mac app and the Windows / Linux app: the applied steps,
// each tool's own undo / redo, the history of all steps, and the tool actions themselves. No interface
// code here (that is in Processing.swift on the Mac, and in the web interface elsewhere).

import Foundation
import CoreGraphics
#if canImport(Combine)
import Combine          // ObservableObject, @Published (Mac)
#else
import SwiftUI          // the stand-in with ObservableObject, @Published (Windows, Linux)
#endif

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

    // MARK: History of all steps (Undo / Redo in the main view, across tools)

    /// Steps taken back with the main view's Undo, most recent last (their images are not kept: the
    /// difference to the image below rebuilds them exactly).
    @Published private(set) var historyRedo: [Step] = []
    /// Per step: the compact difference between the image before it and after it.
    private var deltas: [UUID: PackedDelta] = [:]
    /// Memory the differences use (bytes).
    @Published private(set) var historyBytes = 0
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
    var residue = ResidueParams()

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

    var inputLineOrder: String? {
        guard let baseImage, let baseURL else { return nil }
        return NBNInputLayout.detect(header:baseImage.header,url:baseURL)?.code
    }

    var lineSourceText: String {
        if colourImage { return LS("NarrowbandNormalization requires emission-line data.") }
        if usesLineFiles { return LS("Uses the available images from “Generate S, H, O”.") }
        return LS("Uses the emission lines mapped to the loaded image’s channels.")
    }

    // MARK: Loading

    /// File ▸ New: forgets the image and all applied actions.
    func reset() {
        pending?.cancel()
        pending = nil
        pendingCount = 0
        steps = []
        redoStacks = [:]
        clearHistory()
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
        let lines = pipe.narrowLines.compactMap { pipe.output(.starRemoval,$0.rawValue) }
        await open(url, workDir:pipe.workDir, lines:lines.isEmpty ? Self.findLines(in:pipe.workDir) : lines)
    }

    /// A separately opened image uses its own metadata or explicit input mapping.
    func openFile(_ url: URL, pipe: Pipeline) async {
        if let combined = pipe.output(.combine,"SHO") ?? pipe.finalFile,
           combined.standardizedFileURL.path == url.standardizedFileURL.path {
            await loadCombined(from:pipe)
            return
        }
        let local = url.deletingLastPathComponent().appendingPathComponent("DracoSHO work",isDirectory:true)
        let work = FileManager.default.fileExists(atPath:local.path) ? local : pipe.workDir
        colourImage = false
        await open(url,workDir:work,lines:nil)
    }

    static func findLines(in work: URL?) -> [URL]? {
        guard let work else { return nil }
        var best: [URL] = []
        for prefix in ["07_starless_", "06_stretch_", "07_"] {
            let found = ["S","H","O"].map { work.appendingPathComponent(prefix+$0+".fits") }
                .filter { FileManager.default.fileExists(atPath:$0.path) }
            if found.count > best.count { best = found }
        }
        return best.isEmpty ? nil : best
    }

    private func open(_ url: URL, workDir: URL?, lines: [URL]?) async {
        busy = LS("Loading {0}…", url.lastPathComponent)
        defer { busy = nil }
        do {
            let img = try await Task.detached { try FITS.read(url) }.value
            var matching: [URL]? = nil
            if let lines, !lines.isEmpty, lines.allSatisfy({ url in
                guard let d = FITS.dimensions(url) else { return false }
                return d.0 == img.width && d.1 == img.height
            }) {
                matching = lines
            }
            let dir = (workDir ?? FileManager.default.temporaryDirectory.appendingPathComponent("DracoSHO", isDirectory: true))
                .appendingPathComponent("Processing", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            folder = dir
            sourceURL = url
            nbn.inputLayout = nil
            lineURLs = matching
            usesLineFiles = matching != nil
            lineCache = nil
            fullLines = nil
            originalFull = nil
            baseURL = url
            baseImage = img
            steps = []
            redoStacks = [:]
            clearHistory()
            baseViews = await setCurrent(img)
            basePreview = preview
            baseRevision += 1
            let small = preview
            scopeRadius = await Task.detached { small.map { VectorScope.radius($0) } ?? 20 }.value
            status = nil
        } catch {
            status = LS("Could not open {0}: {1}", url.lastPathComponent, error.localizedDescription)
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
    func linesFull(inputLayout: String? = nil) async -> NBNLines? {
        if colourImage { return nil }
        if inputLayout == nil, let f = fullLines { return f }
        guard let baseURL else { return nil }
        let urls = lineURLs, base = baseImage
        let lines = try? await Task.detached {
            try NBNOp.loadLines(urls,baseURL:baseURL,image:base,inputLayout:inputLayout).withStats()
        }.value
        if inputLayout == nil, self.baseURL == baseURL { fullLines = lines }
        return lines
    }

    /// S, H and O at dialog-preview size, using the same normalization statistics as Apply.
    func previewLines(inputLayout: String? = nil) async -> NBNLines? {
        if inputLayout == nil, let c = lineCache { return c }
        let base = baseURL
        guard let full = await linesFull(inputLayout:inputLayout) else { return nil }
        let side = kDialogSide
        let lines = await Task.detached { full.downsampled(maxSide:side) }.value
        if inputLayout == nil, baseURL == base { lineCache = lines }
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
            let cached = p.inputLayout == nil ? memLines : nil
            let lines = try cached ?? NBNOp.loadLines(lineURLs,baseURL:baseURL,inputLayout:p.inputLayout)
            r = NBNOp.apply(lines, original:cur, p)
            r.header = cur.header.filter { !$0.hasPrefix("NEBNBMAP") }
            let order = NBNOp.outputLineOrder(p,available:lines.available)
            r.header.append(FITS.card("NEBNBMAP","'\(order)'","emission line order"))
            return r
        case .curves(let p):
            r = CurvesOp.apply(cur, p)
        case .vectra(let p):
            r = VectraOp.apply(cur, p)
        case .lct(let p):
            r = LocalContrastOp.apply(cur, p)
        case .lut(let lut, let amount):
            r = lut.apply(cur, amount: amount)
        case .scnr(let p):
            r = SCNROp.apply(cur, p)
        case .finalTouch(let p): r = FinalTouch.apply(cur, p)
        case .residue(let p):
            r = ResidueOp.apply(cur, p)
        case .nxt(let args, let toolPath, let region):
            r = try await NoiseReduction.run(cur, args: args, toolPath: toolPath, region: region)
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
        residue = ResidueParams()
    }

    private func remember(_ op: ToolOp) {
        switch op {
        case .nbn(let p): nbn = p
        case .curves(let p): curves = p
        case .vectra(let p): vectra = p
        case .lct(let p): lct = p
        case .scnr(let p): scnr = p
        case .residue(let p): residue = p
        case .nxt, .lut, .finalTouch: break
        }
    }

    /// Applies an action on top of the current image. Returns false when it failed.
    /// With `preview` (the tool window's result at preview size for exactly these settings) the change
    /// shows at once and the full-resolution image is computed in the background.
    @discardableResult
    func apply(_ op: ToolOp, preview quickImage: AstroImage? = nil) async -> Bool {
        guard busy == nil else { return false }
        redoStacks[op.tool] = []
        dropHistoryRedo()          // a new action: what was undone in the main view cannot come back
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
        status = LS("{0} applied (finishing at full resolution…)", op.tool.title)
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
                status = LS("{0} failed: {1}", op.tool.title, error.localizedDescription)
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
        recordDelta(id, from: input, to: result)
        if j == steps.count - 1 {
            await setCurrent(result, views: exact)
            if pendingCount <= 1 { status = LS("{0} applied.", op.tool.title) }
        }
    }

    private func append(_ op: ToolOp, cached: AstroImage? = nil, cachedViews: Views? = nil) async -> Bool {
        guard let cur = full, let baseURL, let url = nextURL(op) else { return false }
        remember(op)
        let result: AstroImage
        if let cached {
            result = cached
        } else {
            busy = LS("Applying {0}…", op.tool.title)
            defer { busy = nil }
            let urls = lineURLs
            let mem: NBNLines? = op.tool == .nbn ? await linesFull() : nil
            do {
                result = try await Jobs.run(op.tool.title) {
                    try await Processor.perform(op, on: cur, lineURLs: urls, baseURL: baseURL, lines: mem)
                }
            } catch is AbortError {
                status = LS("{0} stopped with Esc (not applied).", op.tool.title)
                return false
            } catch {
                status = LS("{0} failed: {1}", op.tool.title, error.localizedDescription)
                return false
            }
        }
        let views = await setCurrent(result, views: cachedViews)
        let step = Step(op: op, url: url, image: result, views: views, session: sessions[op.tool])
        steps.append(step)
        recordDelta(step.id, from: cur, to: result)
        status = LS("{0} applied.", op.tool.title)
        // applied from a finished preview (no new run): the shooting star comes from here
        if cached != nil { NotificationCenter.default.post(name: .nebulistLongRunDone, object: nil) }
        return true
    }

    /// The image after step k − 1 (the loaded image for k = 0), from memory when possible.
    private func image(before k: Int) async throws -> AstroImage {
        if k == 0 {
            if let b = baseImage { return b }
            guard let url = baseURL else { throw ImageFileError.unsupported(LS("No image loaded.")) }
            return try await Task.detached { try FITS.read(url) }.value
        }
        if let img = steps[k - 1].image { return img }
        let url = steps[k - 1].url
        if FileManager.default.fileExists(atPath: url.path) {
            return try await Task.detached { try FITS.read(url) }.value
        }
        // Not kept (a saved project keeps only every few results): made again from the nearest result
        // that is there, with each step's own settings.
        guard let baseURL else { throw ImageFileError.unsupported(LS("No image loaded.")) }
        var j = k - 1
        while j > 0 && steps[j - 1].image == nil && !FileManager.default.fileExists(atPath: steps[j - 1].url.path) { j -= 1 }
        var img = try await image(before: j)
        let urls = lineURLs
        for i in j..<k {
            let op = steps[i].op
            let mem: NBNLines? = op.tool == .nbn ? await linesFull() : nil
            let input = img
            img = try await Task.detached {
                try await Processor.perform(op, on: input, lineURLs: urls, baseURL: baseURL, lines: mem)
            }.value
        }
        return img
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
        dropHistoryRedo()
        let below = steps.last
        if !wasComputing { await settle() }
        if let img = below == nil ? baseImage : below?.image {
            await setCurrent(img, views: below == nil ? baseViews : below?.views)
        } else {
            preview = (below?.views ?? baseViews)?.preview ?? preview
            revision += 1
            if let d = (below?.views ?? baseViews)?.dialog { dialogCache = (revision, d) }
        }
        status = LS("Reference match undone.")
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
            status = LS("Undid {0}.", removed.op.summary)
            return
        }
        await settle()
        guard let k = steps.lastIndex(where: { inSession($0, tool) }), let baseURL else { return }
        dropHistoryRedo()
        busy = LS("Undoing {0}…", tool.title)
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
                let again = Step(op: s.op, url: u, image: cur, session: s.session)
                rebuilt.append(again)
                recordDelta(again.id, from: input, to: cur)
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
            pruneHistory()
            status = LS("Undid {0}.", removed.op.summary)
        } catch {
            status = LS("Undo failed: {0}", error.localizedDescription)
        }
    }

    /// Re-applies the tool's most recently undone action on top of the current image.
    func redo(_ tool: ProcDialog) async {
        guard busy == nil else { return }
        var stack = redoStacks[tool] ?? []
        guard let entry = stack.popLast() else { return }
        redoStacks[tool] = stack
        dropHistoryRedo()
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

    // MARK: Undo / Redo of all steps (main view)

    /// Set while a recipe applies its processing steps: Undo / Redo wait until it is done.
    @Published var recipeRunning = false
    var canUndoStep: Bool { busy == nil && !recipeRunning && !steps.isEmpty }
    var canRedoStep: Bool { busy == nil && !recipeRunning && !historyRedo.isEmpty }

    /// Takes back the last applied step, whichever tool applied it: the image below it is shown again
    /// (from memory, rebuilt exactly from the kept difference, or read from its file).
    func undoStep() async {
        guard canUndoStep else { return }
        await settle()
        guard let top = steps.last, let cur = full else { return }
        let k = steps.count - 1
        busy = LS("Undoing {0}…", top.op.tool.title)
        defer { busy = nil }
        let below: AstroImage
        if k == 0, let b = baseImage {
            below = b
        } else if k > 0, let img = steps[k - 1].image {
            below = img
        } else if let d = deltas[top.id], let img = await Task.detached(operation: { () -> AstroImage? in
            PackedDelta.key(cur) == d.toKey ? d.apply(to: cur) : nil
        }).value {
            below = img
        } else {
            do { below = try await image(before: k) }
            catch { status = LS("Undo failed: {0}", error.localizedDescription); return }
        }
        // redo needs the difference (the result itself is not kept)
        if deltas[top.id] == nil, let d = await Task.detached(operation: { PackedDelta.make(from: below, to: cur) }).value {
            deltas[top.id] = d
            historyBytes += d.bytes
        }
        var undone = steps.removeLast()
        undone.image = nil
        undone.computing = false
        historyRedo.append(undone)
        if k > 0 { steps[k - 1].image = below }
        if let m = matchRecord, !m.ids.allSatisfy({ id in steps.contains { $0.id == id } }) { matchRecord = nil }
        for t in redoStacks.keys { redoStacks[t] = [] }
        await setCurrent(below, views: k == 0 ? baseViews : steps[k - 1].views)
        pruneHistory()
        status = LS("Undid {0}.", undone.op.summary)
    }

    /// Puts the last step taken back with Undo on again, exactly as it was.
    func redoStep() async {
        guard canRedoStep else { return }
        await settle()
        guard var step = historyRedo.last, let cur = full, let baseURL else { return }
        busy = LS("Redoing {0}…", step.op.tool.title)
        defer { busy = nil }
        let result: AstroImage
        if let d = deltas[step.id], let img = await Task.detached(operation: { () -> AstroImage? in
            PackedDelta.key(cur) == d.fromKey ? d.apply(to: cur) : nil
        }).value {
            result = img
        } else if step.saved, FileManager.default.fileExists(atPath: step.url.path),
                  let img = try? await Task.detached(operation: { [url = step.url] in try FITS.read(url) }).value {
            result = img
        } else {
            // nothing kept: computed again with the same settings
            let urls = lineURLs
            let mem: NBNLines? = step.op.tool == .nbn ? await linesFull() : nil
            do {
                result = try await Task.detached { [op = step.op] in
                    try await Processor.perform(op, on: cur, lineURLs: urls, baseURL: baseURL, lines: mem)
                }.value
            } catch {
                status = LS("Redo failed: {0}", error.localizedDescription)
                return
            }
            if let d = await Task.detached(operation: { PackedDelta.make(from: cur, to: result) }).value {
                deltas[step.id] = d
                historyBytes += d.bytes
            }
        }
        historyRedo.removeLast()
        // the image below stays reachable through the difference or its file: only the current one is kept
        if let i = steps.indices.last, steps[i].saved, deltas[step.id] != nil { steps[i].image = nil }
        step.image = result
        step.views = await setCurrent(result, views: step.views)
        steps.append(step)
        for t in redoStacks.keys { redoStacks[t] = [] }
        pruneHistory()
        status = LS("Redid {0}.", step.op.summary)
    }

    /// Undoes steps until `count` remain (the history menu).
    func undoSteps(toCount count: Int) async {
        while steps.count > count, busy == nil {
            let before = steps.count
            await undoStep()
            if steps.count == before { break }
        }
    }

    /// Redoes the next `n` steps.
    func redoSteps(_ n: Int) async {
        for _ in 0..<n where !historyRedo.isEmpty {
            let before = historyRedo.count
            await redoStep()
            if historyRedo.count == before { break }
        }
    }

    /// Keeps the difference between a step's input and result (computed in the background).
    private func recordDelta(_ id: UUID, from input: AstroImage, to output: AstroImage) {
        Task { [weak self] in
            guard let d = await Task.detached(priority: .utility, operation: { PackedDelta.make(from: input, to: output) }).value
            else { return }
            guard let self, self.steps.contains(where: { $0.id == id }) || self.historyRedo.contains(where: { $0.id == id }) else { return }
            if let old = self.deltas[id] { self.historyBytes -= old.bytes }
            self.deltas[id] = d
            self.historyBytes += d.bytes
            self.pruneHistory()
        }
    }

    private func dropHistoryRedo() {
        guard !historyRedo.isEmpty else { return }
        historyRedo = []
        pruneHistory()
    }

    private func clearHistory() {
        historyRedo = []
        deltas = [:]
        historyBytes = 0
    }

    /// Forgets differences of steps that are gone, and keeps the rest within the memory budget by
    /// dropping the oldest first (those steps are then undone from their files, still exactly).
    private func pruneHistory() {
        let live = Set(steps.map(\.id)).union(historyRedo.map(\.id))
        for id in deltas.keys where !live.contains(id) {
            historyBytes -= deltas[id]?.bytes ?? 0
            deltas[id] = nil
        }
        let budget = PackedDelta.budget
        guard historyBytes > budget else { return }
        // oldest applied steps first, then the most distant redo steps
        let order = steps.map(\.id) + historyRedo.map(\.id)
        for id in order where historyBytes > budget {
            guard let d = deltas[id] else { continue }
            // a step that exists only in memory (not on disk) keeps its difference: redo would need it
            if let s = steps.first(where: { $0.id == id }) ?? historyRedo.first(where: { $0.id == id }), !s.saved { continue }
            historyBytes -= d.bytes
            deltas[id] = nil
        }
    }

    /// The actions whose result is kept on disk: the latest, the slow ones (NoiseXTerminator, residue
    /// removal) and every few in a row; the others are made again from the nearest kept one when needed
    /// (undo, a saved project), which takes a moment for these tools.
    func checkpoints() -> Set<Int> {
        var keep = Set<Int>()
        var run = 0
        for (i, st) in steps.enumerated() {
            if i == steps.count - 1 || st.op.tool == .nxt || st.op.tool == .residue || run >= Self.projectReplayRun {
                keep.insert(i)
                run = 0
            } else {
                run += 1
            }
        }
        return keep
    }

    /// Called when a tool window closes: writes the kept results to disk (see `checkpoints`), removes the
    /// files of results that are no longer kept, and frees the memory they used.
    func flush() async {
        await settle()
        let keep = checkpoints()
        // results made again when needed: not written, their memory freed
        let lastIndex = steps.count - 1
        for i in steps.indices where !keep.contains(i) && !steps[i].saved && steps[i].image != nil {
            steps[i].saved = true
            steps[i].image = nil
            steps[i].views = nil
        }
        // files of this session's results that are no longer kept (an earlier latest result)
        if let dir = folder?.standardizedFileURL.path {
            for i in steps.indices where !keep.contains(i) {
                let u = steps[i].url
                guard u.standardizedFileURL.path.hasPrefix(dir + "/"), FileManager.default.fileExists(atPath: u.path) else { continue }
                // the one before a result that is made again must stay readable: the nearest kept one is
                try? FileManager.default.removeItem(at: u)
            }
        }
        let pending = steps.enumerated().filter { !$0.element.saved && $0.element.image != nil }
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
    /// Files the applied actions' results are kept in.
    var stepFiles: [URL] { steps.map(\.url) + historyRedo.map(\.url) }

    /// Steps in a row whose result a saved project leaves out (they are made again from their settings).
    static let projectReplayRun = 4

    /// Writes the results a project keeps into `dir`, compressed, and returns every action with its file
    /// name (nil where only the settings are kept). Kept: the last result, Noise Reduction and Retouch
    /// (an external tool, and the slowest), and at least every fifth step, so going back never has to redo
    /// more than four steps. Undo, redo and the history work the same; a result that was left out is
    /// computed again when it is needed.
    func exportSteps(to dir: URL, progress: (String) -> Void = { _ in }) async throws -> [(ToolOp, String?)] {
        await settle()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var out: [(ToolOp, String?)] = []
        var run = 0
        for (i, st) in steps.enumerated() {
            let keep = i == steps.count - 1 || st.op.tool == .nxt || st.op.tool == .residue || run >= Self.projectReplayRun
            guard keep else {
                run += 1
                out.append((st.op, nil))
                continue
            }
            run = 0
            let name = String(format: "%03d_", i + 1) + st.op.tool.fileName + ".fits"
            let dest = dir.appendingPathComponent(name)
            let summary = st.op.summary
            if st.image == nil || st.saved, ProjectCache.unchanged(st.url, as: dest) {
                out.append((st.op, name))
                continue
            }
            progress(LS("Saving processing step {0} of {1}…", i + 1, steps.count))
            let img: AstroImage
            if let m = st.image {
                img = m
            } else {
                img = try await image(before: i + 1)
            }
            try await Task.detached { try ProjectCache.writePacked(img, to: dest, history: ["Nebulist processing: \(summary)"]) }.value
            out.append((st.op, name))
        }
        return out
    }

    /// Opens the saved base image and puts the saved actions back (their results are read from disk);
    /// new actions are written next to them.
    /// Steps without a file (only their settings were saved) are computed again when needed.
    func restoreProject(base: URL, lines: [URL]?, steps saved: [(ToolOp, URL?)], folder dir: URL) async {
        colourImage = false
        await open(base, workDir: dir, lines: lines)
        guard !saved.isEmpty, full != nil else { return }
        let procDir = dir.appendingPathComponent("Processing", isDirectory: true)
        folder = procDir
        steps = saved.enumerated().map { i, s in
            if let u = s.1 { return Step(op: s.0, url: u, image: nil, saved: true) }
            // where its result would be written if it is ever made again and kept
            let u = procDir.appendingPathComponent(String(format: "%03d_r_", i + 1) + s.0.tool.fileName + ".fits")
            return Step(op: s.0, url: u, image: nil, saved: false)
        }
        fileCounter = saved.count + 1
        for (op, _) in saved { remember(op) }
        busy = LS("Loading the processed image…")
        defer { busy = nil }
        if let img = try? await image(before: steps.count) {
            steps[steps.count - 1].image = img
            steps[steps.count - 1].views = await setCurrent(img)
        }
        status = LS("Restored {0} processing step{1}.", saved.count, saved.count == 1 ? "" : "s")
    }

    // MARK: Saving

    func save(to url: URL, tiff: Bool) async {
        await settle()
        guard let img = full else { return }
        busy = LS("Saving…")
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
            status = LS("Saved {0}.", url.lastPathComponent)
        } catch {
            status = LS("Saving failed: {0}", error.localizedDescription)
        }
    }
}

/// Renders an already non-linear image for display.
func renderPlain(_ img: AstroImage?) async -> CGImage? {
    guard let img else { return nil }
    return await Task.detached { Preview.render(img, display: .none) }.value
}

/// As `renderPlain`, with clipped pixels marked when `on` (red: full white, blue: pure black), and their
/// share ("0.02 % black · 0.01 % white").
func renderClipped(_ img: AstroImage?, on: Bool) async -> (image: CGImage?, share: String?) {
    guard let img else { return (nil, nil) }
    return await Task.detached { () -> (image: CGImage?, share: String?) in
        let st = ClipStats()
        let cg = Preview.render(img, display: .none, clipping: on, stats: on ? st : nil)
        return (cg, on ? st.summary : nil)
    }.value
}

/// `task(id:)` key: the settings plus whether the inputs are loaded.
struct ReadyKey<P: Equatable>: Equatable {
    let params: P
    let ready: Bool
}

// MARK: - Processing step

enum ProcDialog: String, Identifiable {
    case nbn, curves, vectra, lct, scnr, residue, finalTouch, nxt, lut
    var id: String { rawValue }

    /// The English name: kept for file names, recipes and the help texts.
    var englishTitle: String {
        switch self {
        case .nbn: return "NarrowbandNormalization"
        case .curves: return "Curves"
        case .vectra: return "Vector Color Grading"
        case .lct: return "Local Contrast & Texture"
        case .scnr: return "Green Cast Removal"
        case .finalTouch: return "Finaltouch"
        case .residue: return "Retouch"
        case .nxt: return "Noise Reduction"
        case .lut: return "Color LUT"
        }
    }

    var title: String { LS(englishTitle) }

    var fileName: String { englishTitle.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "&", with: "And") }
}

/// An applied tool action with its settings.
enum ToolOp: Codable {
    case nbn(NBNParams)
    case curves(CurvesParams)
    case vectra(VectraParams)
    case lct(LCTParams)
    /// Green cast removal (SCNR).
    case scnr(SCNRParams)
    /// Star residue removal (and other small blemishes).
    case finalTouch(FinalTouchParams)
    case residue(ResidueParams)
    /// NoiseXTerminator with its command-line options and the rc-astro path.
    case nxt([String], String, NoiseReduction.Region? = nil)
    case lut(ColorLUT, Double)

    var tool: ProcDialog {
        switch self {
        case .nbn: return .nbn
        case .curves: return .curves
        case .vectra: return .vectra
        case .lct: return .lct
        case .scnr: return .scnr
        case .finalTouch: return .finalTouch
        case .residue: return .residue
        case .nxt: return .nxt
        case .lut: return .lut
        }
    }

    /// Short description for the history lists.
    var summary: String {
        switch self {
        case .nbn(let p):
            return String(format: "%@, OIII %.2f, SII %.2f, shadow %.2f", p.palette.rawValue, p.oiiiBoost, p.siiBoost, p.shadowPoint)
                + (p.haMidtoneBoost > 0 ? String(format: ", Hα midtones %.2f", p.haMidtoneBoost) : "")
        case .curves(let p):
            let changed = CurveDomain.allCases.filter { !p.isIdentity($0) }.map(\.rawValue)
            var text = changed.isEmpty ? "no curve change" : changed.joined(separator: ", ")
            if p.rangeEnabled { text += String(format: " (range %.2f–%.2f)", p.rangeMin, p.rangeMax) }
            if p.colourRange.enabled { text += " (" + p.colourRange.label + ")" }
            if !p.selection.isEmpty { text += " (" + p.selection.label + ")" }
            return text
        case .vectra(let p):
            var parts: [String] = []
            for k in 0..<6 where p.changes(k) {
                var s = String(format: "%@ %+.0f° %+.0f%%", VectraParams.shown[k], p.hue[k], p.saturation[k])
                if p.spread[k] != 0 { s += String(format: " spread %.0f", p.spread[k]) }
                if p.brightness[k] != 0 { s += String(format: " bright %+.0f", p.brightness[k]) }
                if p.contrast[k] != 0 { s += String(format: " contrast %+.0f", p.contrast[k]) }
                parts.append(s)
            }
            var text = parts.isEmpty ? "no change" : parts.joined(separator: ", ")
            if p.hasGroup {
                text += " (linked " + p.linkedVectors.map { VectraParams.shown[$0] }.joined(separator: "+")
                if p.groupSpread != 0 { text += String(format: ", spread %.0f", p.groupSpread) }
                if p.groupFeather != 0 { text += String(format: ", feather %.1f %%", p.groupFeather) }
                if p.limitEnabled { text += String(format: ", hues %.0f–%.0f°", p.limitStart, mod360(p.limitStart + p.limitLength)) }
                if p.matchChroma { text += LS(", saturation matched") }
                text += ")"
            }
            if p.recovery != 0 { text += String(format: " (recovery %+.0f)", p.recovery) }
            if (p.brightness + p.contrast).contains(where: { $0 != 0 }) && (p.protectShadows > 0 || p.protectHighlights > 0) {
                text += String(format: " (tone protection %.0f/%.0f)", p.protectShadows, p.protectHighlights)
            }
            if p.rangeEnabled { text += String(format: " (range %.2f–%.2f)", p.rangeMin, p.rangeMax) }
            if p.colourRange.enabled { text += " (" + p.colourRange.label + ")" }
            if !p.selection.isEmpty { text += " (" + p.selection.label + ")" }
            return text
        case .lct(let p):
            return String(format: LS("texture %.2f, structure %.2f, shadow authority %.0f%@"),
                          p.texture, p.structure, p.shadowAuthority, p.isolateStars ? "" : LS(", stars not isolated"))
                + (p.largeScale > 0 ? String(format: LS(", large scale %.2f"), p.largeScale) : "")
                + (p.rangeEnabled ? String(format: " (range %.2f–%.2f)", p.rangeMin, p.rangeMax) : "")
                + (p.selection.isEmpty ? "" : " (" + p.selection.label + ")")
        case .scnr(let p):
            return p.summary
        case .finalTouch(let p): return p.summary
        case .residue(let p):
            return LS("Retouch: {0}", p.summary)
        case .lut(let lut, let amount):
            return "\(lut.name) · \(Int((amount * 100).rounded()))%"
        case .nxt(let args, _, let region):
            let settings = args.isEmpty ? "NoiseXTerminator, default settings" : "NoiseXTerminator " + args.joined(separator: " ")
            return region == nil ? settings : settings + " (" + LS("rectangle selection") + ")"
        }
    }
}


// MARK: - Noise reduction (NoiseXTerminator)

enum NoiseReduction {
    /// The selection is relative to the image, so zoom and preview size do not affect the crop.
    struct Region: Codable, Equatable {
        let start: CGPoint
        let end: CGPoint

        init?(_ part: SelectionPart) {
            guard part.shape == .rectangle, part.points.count == 2, !part.subtract else { return nil }
            start = part.points[0]
            end = part.points[1]
        }

        func bounds(width: Int, height: Int) -> (x: Range<Int>, y: Range<Int>) {
            func pixels(_ a: CGFloat, _ b: CGFloat, _ count: Int) -> Range<Int> {
                let first = min(count - 1, max(0, Int(ceil(min(a, b) * CGFloat(count) - 0.5))))
                let end = min(count, max(first + 1, Int(ceil(max(a, b) * CGFloat(count) - 0.5))))
                return first..<end
            }
            return (pixels(start.x, end.x, width), pixels(start.y, end.y, height))
        }
    }

    static func run(_ img: AstroImage, args: [String], toolPath: String, region: Region?) async throws -> AstroImage {
        guard let region else { return try await run(img, args: args, toolPath: toolPath) }
        let bounds = region.bounds(width: img.width, height: img.height)
        // Give the denoiser surrounding pixels for context, then copy only the selected pixels back.
        let context = 64
        let crop = CropRect(left: max(0, bounds.x.lowerBound - context),
                            top: max(0, bounds.y.lowerBound - context),
                            right: max(0, img.width - bounds.x.upperBound - context),
                            bottom: max(0, img.height - bounds.y.upperBound - context))
        let patch = await Task.detached { Crop.apply(img, crop) }.value
        try Task.checkCancellation()
        let denoised = try await run(patch, args: args, toolPath: toolPath)
        try Task.checkCancellation()
        return await Task.detached {
            var result = img
            for channel in 0..<img.channels {
                for y in bounds.y {
                    let source = channel * denoised.planeSize + (y - crop.top) * denoised.width
                        + bounds.x.lowerBound - crop.left
                    let destination = channel * img.planeSize + y * img.width + bounds.x.lowerBound
                    result.pixels.replaceSubrange(destination..<(destination + bounds.x.count),
                                                  with: denoised.pixels[source..<(source + bounds.x.count)])
                }
            }
            return result
        }.value
    }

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
            throw ImageFileError.unsupported(LS("NoiseXTerminator returned an image of a different size."))
        }
        out.header = img.header
        return out
    }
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
        String(format: LS("Green cast removal: %@, amount %.2f"), method.rawValue.lowercased(), amount)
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

// MARK: - Vector Color Grading: picking a colour (shared by the Mac and Windows tool windows)

enum VectraPick {
    /// What a click on the preview found.
    struct Spot {
        var r: Float, g: Float, b: Float
        /// Hue (degrees) and chroma in linear Lab: which vector controls the spot.
        var hue: Double, chroma: Double
        /// Hue in gamma Lab, as Colour Range measures it.
        var rangeHue: Double
        var vector: Int
        var second: Int?
        var note: String
    }

    /// Reads the spot at `pt` (0…1 in the image) and finds the vector that controls it.
    static func spot(_ img: AstroImage, at pt: CGPoint) -> Spot? {
        guard img.channels >= 3 else { return nil }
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
        let labR = ColorMath.lab(r, g, b, gamma: true)
        var rangeHue = Double(atan2f(labR.2, labR.1)) * 180 / .pi
        if rangeHue < 0 { rangeHue += 360 }
        var hue = Double(atan2f(lab.2, lab.1)) * 180 / .pi
        if hue < 0 { hue += 360 }
        func dist(_ k: Int) -> Double { let d = abs(hue - VectraParams.angles[k]); return min(d, 360 - d) }
        let order = (0..<6).sorted { dist($0) < dist($1) }
        let k = order[0]
        let second: Int? = dist(order[1]) < 45 ? order[1] : nil
        let note: String
        if chroma < 3 {
            note = LS("This spot is almost grey, so the vectors hardly change it. Pick a more colourful area.")
        } else if let s = second {
            note = LS("Mostly controlled by {0} ({1}° away); {2} ({3}° away, on the {4} tab) also affects it.", VectraParams.shown[k], Int(dist(k).rounded()), VectraParams.shown[s], Int(dist(s).rounded()), s % 2 == 0 ? LS("Primary") : LS("Secondary"))
        } else {
            note = LS("Controlled by {0} ({1}° away).", VectraParams.shown[k], Int(dist(k).rounded()))
        }
        return Spot(r: r, g: g, b: b, hue: hue, chroma: chroma, rangeHue: rangeHue, vector: k, second: second, note: note)
    }

    static func copyValues(_ p: inout VectraParams, from a: Int, to b: Int) {
        guard a != b else { return }
        p.hue[b] = p.hue[a]; p.saturation[b] = p.saturation[a]
        p.brightness[b] = p.brightness[a]; p.contrast[b] = p.contrast[a]
    }

    /// Links the vectors that carry the colours around the spot (a share of at least 35 % of the
    /// strongest), copies the picked vector's values to them, and limits the band to the colour family
    /// the spot belongs to. Returns the note to show (empty when nothing was linked).
    static func autoLink(_ p: inout VectraParams, _ img: AstroImage, at pt: CGPoint, picked k: Int) -> String {
        guard let f = VectraOp.family(img, at: pt) else { return "" }
        var link = [Bool](repeating: false, count: 6)
        for j in 0..<6 where f.shares[j] >= 0.35 { link[j] = true }
        link[k] = true
        let src = p.changes(k) ? k : (p.linkedVectors.first { p.changes($0) } ?? k)
        p.linked = link
        for j in 0..<6 where link[j] { copyValues(&p, from: src, to: j) }
        var start = f.limitStart, length = f.limitLength
        if let b = p.band {
            let bs = b.start - 5, be = b.start + b.length + 5
            let relS = mod360(bs - start), relE = mod360(be - start)
            if relS > length { start = bs; length += 360 - relS }
            if relE > length { length = relE }
        }
        p.limitStart = mod360(start)
        p.limitLength = min(360, length)
        p.limitEnabled = length < 350
        p.chromaCentre = (f.chroma * 10).rounded() / 10
        p.chromaTolerance = (f.chromaSpread * 10).rounded() / 10
        let names = p.linkedVectors.map { VectraParams.shown[$0] }.joined(separator: " + ")
        return " Linked \(names) (the colours around the spot)"
            + (p.limitEnabled ? String(format: LS(", limited to hues %.0f°–%.0f° (this colour family)."), p.limitStart, mod360(p.limitStart + p.limitLength)) : ".")
    }

    /// Automatic masking: Range Limiting set to the brightness of the area around the spot.
    static func autoRange(_ p: inout VectraParams, _ img: AstroImage, at pt: CGPoint) -> String {
        guard img.channels >= 3 else { return " Automatic masking needs the image to be loaded; try again in a moment." }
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
        guard lums.count >= 25 else { return "" }
        let centre = (px[cy * w + cx] + px[n + cy * w + cx] + px[2 * n + cy * w + cx]) / 3
        let hi0 = Quantile.select(&lums, 0.95)
        let lo0 = Quantile.select(&lums, 0.05)
        let lo1 = min(lo0, centre), hi1 = max(hi0, centre)
        let fe = min(0.15, max(0.02, Double(hi1 - lo1) * 0.5))
        let lo = max(0, Double(lo1) - fe / 2), hi = min(1, Double(hi1) + fe / 2)
        p.rangeMin = (lo * 1000).rounded(.down) / 1000
        p.rangeMax = (hi * 1000).rounded(.up) / 1000
        p.feather = (fe * 1000).rounded() / 1000
        p.rangeEnabled = true
        return String(format: " Range Limiting set to %.3f–%.3f, feather %.3f (brightness of the area around the spot).", p.rangeMin, p.rangeMax, p.feather)
    }
}
