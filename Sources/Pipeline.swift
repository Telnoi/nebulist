// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation
import SwiftUI
import AppKit

enum Stage: Int, CaseIterable, Identifiable, Codable, Comparable {
    case input, crop, background, deconvolution, denoise, stretch, starRemoval, extract, combine, processing, starComposer, signature, social
    var id: Int { rawValue }
    static func < (a: Stage, b: Stage) -> Bool { a.rawValue < b.rawValue }

    var title: String {
        switch self {
        case .input: return "Load stacks"
        case .crop: return "Crop"
        case .background: return "Background extraction"
        case .deconvolution: return "Deconvolution"
        case .denoise: return "Noise reduction"
        case .stretch: return "Stretch"
        case .starRemoval: return "Star removal"
        case .extract: return "Generate S, H, O"
        case .combine: return "LRGB combination"
        case .processing: return "Processing"
        case .starComposer: return "Star composer"
        case .signature: return "Signature builder"
        case .social: return "Social Media"
        }
    }

    var tool: String {
        switch self {
        case .input: return "Draco file or SO + HO"
        case .crop: return "DynamicCrop"
        case .background: return "GraXpert"
        case .deconvolution: return "BlurXTerminator"
        case .denoise: return "NoiseXTerminator"
        case .stretch: return "Adaptive stretch"
        case .starRemoval: return "StarXTerminator / SyQon"
        case .extract: return "PixelMath"
        case .combine: return "L = H, R = S, G = H, B = O"
        case .processing: return "NBN · Curves · Vector Color Grading"
        case .starComposer: return "PSCM star colors · StarComposer"
        case .signature: return "AI signature designs"
        case .social: return "Captions and posting"
        }
    }

    var icon: String {
        switch self {
        case .input: return "tray.and.arrow.down"
        case .crop: return "crop"
        case .background: return "circle.lefthalf.filled"
        case .deconvolution: return "scope"
        case .denoise: return "wand.and.stars"
        case .stretch: return "chart.line.uptrend.xyaxis"
        case .starRemoval: return "sparkles"
        case .extract: return "square.3.layers.3d"
        case .combine: return "paintpalette"
        case .processing: return "slider.horizontal.3"
        case .starComposer: return "sparkle"
        case .signature: return "signature"
        case .social: return "square.and.arrow.up"
        }
    }

    /// Images before the stretch are linear and need a display stretch to be visible.
    var isLinear: Bool { self < .stretch }

    var items: [String] { items(hoOnly: false) }

    /// Images of a step; the HO-only workflow has no SO stack and no S line.
    func items(hoOnly: Bool) -> [String] {
        switch self {
        case .starRemoval: return hoOnly ? ["HO", "HO stars"] : ["SO", "HO", "SO stars", "HO stars"]
        case .extract: return hoOnly ? ["H", "O"] : ["S", "H", "O", "O1 (from SO)", "O2 (from HO)"]
        case .combine: return ["SHO"]
        case .processing: return ["Result"]
        case .starComposer, .signature, .social: return ["Final"]
        default: return hoOnly ? ["HO"] : ["SO", "HO"]
        }
    }
}

enum StageState: Equatable {
    case pending, running(Double), done, skipped, failed(String)
}

/// Which stacks the SHO crop detection looks at.
enum CropSource: String, Codable, CaseIterable, Identifiable {
    case both = "Both stacks"
    case so = "SO only"
    case ho = "HO only"
    var id: String { rawValue }
}

enum StarMethod: String, Codable, CaseIterable, Identifiable {
    case keep = "Keep stars"
    case starX = "StarXTerminator"
    case syqon = "SyQon Starless"
    var id: String { rawValue }
}

struct PipelineSettings: Codable, Equatable {
    var cropEnabled = true
    var crop = CropRect()
    var cropMargin = 8
    /// SHO: which stacks the edge detection uses (both = union of the two).
    var cropSource: CropSource = .both
    /// HO only: also test every colour channel separately.
    var cropCheckChannels = false
    /// HO only: find the low-overlap band from its higher noise.
    var cropNoiseProfile = true
    /// HO only: rows/columns stacked from fewer than this share of the frames are cropped (%).
    /// Noise grows as 1/√frames, so 70 % coverage ≈ 20 % more noise than the inside.
    var cropMinCoverage = 70.0
    /// HO only: how far in from each border the noise profile searches (px).
    var cropSearchDepth = 400

    var backgroundEnabled = true
    var graxpertSmoothing = 0.0
    var graxpertCorrection = "Subtraction"
    var graxpertAIVersion = ""

    var bxtEnabled = true
    var bxtArgs = ""
    var bxt = RCSettings()
    var nxtEnabled = true
    var nxtArgs = ""
    var nxt = RCSettings()

    var stretch = Stretch.Params()

    var starMethod: StarMethod = .starX
    var sxtArgs = ""
    var syqonDevice = "GPU"

    /// O = blue·blueWeight + green·greenWeight (Cuiv: 0.3 / 0.7)
    var blueWeight = 0.3
    var greenWeight = 0.7
    /// Final O = O1·o1Weight + O2·(1 − o1Weight) (Cuiv: 0.8 / 0.2)
    var o1Weight = 0.8

    var lrgb = LRGB.Params()
    var outputName = "SHO"
    var tools = ToolPaths()
    /// Where the work files go; empty = a "DracoSHO work" folder next to the output.
    var workFolder = ""

    init() {}

    private enum CodingKeys: String, CodingKey {
        case cropEnabled, crop, cropMargin, cropSource, cropCheckChannels, cropNoiseProfile, cropMinCoverage, cropSearchDepth
        case backgroundEnabled, graxpertSmoothing, graxpertCorrection, graxpertAIVersion
        case bxtEnabled, bxtArgs, bxt, nxtEnabled, nxtArgs, nxt, stretch, starMethod, sxtArgs, syqonDevice
        case blueWeight, greenWeight, o1Weight, lrgb, outputName, tools, workFolder
    }

    /// Tolerant decoding: settings saved by an older version keep working when new options are added.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ k: CodingKeys, _ d: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? d }
        let d = PipelineSettings()
        cropEnabled = v(.cropEnabled, d.cropEnabled)
        crop = v(.crop, d.crop)
        cropMargin = v(.cropMargin, d.cropMargin)
        cropSource = v(.cropSource, d.cropSource)
        cropCheckChannels = v(.cropCheckChannels, d.cropCheckChannels)
        cropNoiseProfile = v(.cropNoiseProfile, d.cropNoiseProfile)
        cropMinCoverage = v(.cropMinCoverage, d.cropMinCoverage)
        cropSearchDepth = v(.cropSearchDepth, d.cropSearchDepth)
        backgroundEnabled = v(.backgroundEnabled, d.backgroundEnabled)
        graxpertSmoothing = v(.graxpertSmoothing, d.graxpertSmoothing)
        graxpertCorrection = v(.graxpertCorrection, d.graxpertCorrection)
        graxpertAIVersion = v(.graxpertAIVersion, d.graxpertAIVersion)
        bxtEnabled = v(.bxtEnabled, d.bxtEnabled)
        bxtArgs = v(.bxtArgs, d.bxtArgs)
        bxt = v(.bxt, d.bxt)
        nxtEnabled = v(.nxtEnabled, d.nxtEnabled)
        nxtArgs = v(.nxtArgs, d.nxtArgs)
        nxt = v(.nxt, d.nxt)
        stretch = v(.stretch, d.stretch)
        starMethod = v(.starMethod, d.starMethod)
        sxtArgs = v(.sxtArgs, d.sxtArgs)
        syqonDevice = v(.syqonDevice, d.syqonDevice)
        blueWeight = v(.blueWeight, d.blueWeight)
        greenWeight = v(.greenWeight, d.greenWeight)
        o1Weight = v(.o1Weight, d.o1Weight)
        lrgb = v(.lrgb, d.lrgb)
        outputName = v(.outputName, d.outputName)
        tools = v(.tools, d.tools)
        workFolder = v(.workFolder, d.workFolder)
    }
}

enum InputMode: String, CaseIterable, Identifiable {
    case combined = "One Draco file"
    case separate = "Two files"
    var id: String { rawValue }
}

/// An image found inside the combined Draco file.
struct DracoLayer: Identifiable, Equatable {
    let index: Int
    let filter: String
    let extname: String
    let frames: Int?
    let exposure: Double?
    let width: Int
    let height: Int
    var id: Int { index }

    var label: String {
        var parts = ["#\(index + 1)"]
        if !filter.isEmpty { parts.append("FILTER \(filter)") }
        if !extname.isEmpty { parts.append("EXTNAME \(extname)") }
        if let f = frames { parts.append("\(f) frames") }
        if let e = exposure { parts.append(String(format: "%.0f min", e / 60)) }
        return parts.joined(separator: " · ")
    }

    /// "SO", "HO" or nil, from the FILTER keyword first, then EXTNAME.
    var role: String? {
        for raw in [filter, extname] {
            let t = raw.uppercased().replacingOccurrences(of: " ", with: "")
            if t.isEmpty { continue }
            if t.hasPrefix("SO") || t.contains("SII") || t.contains("S2") { return "SO" }
            if t.hasPrefix("HO") || t.contains("HA") || t.contains("H-ALPHA") { return "HO" }
        }
        return nil
    }
}

@MainActor
final class Pipeline: ObservableObject {
    @Published var inputMode: InputMode = .combined { didSet { if oldValue != inputMode { resetAll(); updateInputSize() } } }
    @Published var combinedURL: URL? {
        didSet {
            settings.crop = CropRect()
            resetAll()
            scanCombined()
            if let u = combinedURL, !restoringProject { addRecent(u) }
        }
    }

    /// Recently opened Draco files (newest first), for File ▸ Open Recent.
    @Published private(set) var recentFiles: [URL] =
        (UserDefaults.standard.stringArray(forKey: "recentFiles") ?? []).map { URL(fileURLWithPath: $0) }

    /// Set while a project is being opened: its input copy is not listed as a recent file itself.
    private var restoringProject = false

    /// A project folder (holds project.json).
    static func isProject(_ url: URL) -> Bool { projectFolder(url) != nil }

    /// The project folder for a folder or its project.json, if it is one.
    static func projectFolder(_ url: URL) -> URL? {
        let folder = url.lastPathComponent == "project.json" ? url.deletingLastPathComponent() : url
        return FileManager.default.fileExists(atPath: folder.appendingPathComponent("project.json").path) ? folder : nil
    }

    /// Lists a saved or opened project under File ▸ Open Recent.
    func noteRecentProject(_ folder: URL) { addRecent(folder) }

    private func addRecent(_ u: URL) {
        let url = Self.projectFolder(u) ?? u   // a project is listed by its folder
        var list = recentFiles.filter { $0.standardizedFileURL != url.standardizedFileURL }
        list.insert(url, at: 0)
        recentFiles = Array(list.prefix(10))
        UserDefaults.standard.set(recentFiles.map(\.path), forKey: "recentFiles")
        NSDocumentController.shared.noteNewRecentDocumentURL(url)   // also lists it on the Dock icon
    }

    func clearRecent() {
        recentFiles = []
        UserDefaults.standard.removeObject(forKey: "recentFiles")
        NSDocumentController.shared.clearRecentDocuments(nil)
    }

    /// Opens a file from Open Recent; drops it from the list when it no longer exists.
    func openRecent(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            recentFiles.removeAll { $0 == url }
            UserDefaults.standard.set(recentFiles.map(\.path), forKey: "recentFiles")
            addLog("“\(url.lastPathComponent)” no longer exists at \(url.deletingLastPathComponent().path).")
            return
        }
        guard ["fits", "fit", "fts"].contains(url.pathExtension.lowercased()) else {
            addLog("“\(url.lastPathComponent)” is not a FITS file or a project.")
            return
        }
        inputMode = .combined
        combinedURL = url
    }
    @Published private(set) var layers: [DracoLayer] = []
    @Published var soLayer: Int? { didSet { resetAll() } }
    @Published var hoLayer: Int? { didSet { resetAll() } }
    @Published private(set) var layerMessage: String?

    @Published var soURL: URL? { didSet { resetAll(); updateInputSize() } }
    @Published var hoURL: URL? { didSet { resetAll() } }
    @Published var outputFolder: URL?
    /// HO-only workflow (no SII + OIII stack): HOO palette, R = H, G = B = O.
    @Published var hoOnly = false {
        didSet {
            guard oldValue != hoOnly else { return }
            settings.crop = CropRect()   // the crop depends on which stacks are used: detect again
            resetAll()
            if hoOnly && selectedItem.hasPrefix("SO") { selectedItem = "HO" }
        }
    }

    func items(_ stage: Stage) -> [String] { stage.items(hoOnly: hoOnly) }

    /// The stacks the workflow processes.
    var stacks: [String] { hoOnly ? ["HO"] : ["SO", "HO"] }
    @Published var settings: PipelineSettings { didSet { save() } }

    @Published private(set) var states: [Stage: StageState] = [:]
    @Published private(set) var outputs: [String: URL] = [:]
    @Published private(set) var log: [String] = []
    @Published private(set) var running = false
    @Published private(set) var currentStage: Stage?
    @Published private(set) var finalFile: URL?
    @Published private(set) var inputSize: CGSize?

    /// Parameter documents from `rc-astro <product> --json`, keyed "bxt" / "nxt".
    @Published private(set) var rcProducts: [String: RCProduct] = [:]
    @Published private(set) var rcErrors: [String: String] = [:]

    @Published var selectedStage: Stage = .input
    @Published var selectedItem = "SO"

    private var task: Task<Void, Never>?
    private var previewCache: [String: AstroImage] = [:]
    /// The last two full-resolution images shown while zoomed (kept small to save memory).
    private var fullCache: [(key: String, image: AstroImage)] = []

    init() {
        if let data = UserDefaults.standard.data(forKey: "pipelineSettings"),
           let s = try? JSONDecoder().decode(PipelineSettings.self, from: data) {
            settings = s
        } else {
            settings = PipelineSettings()
        }
        for s in Stage.allCases { states[s] = .pending }
        Task { await loadRCProducts() }
    }

    /// Asks rc-astro for the full list of BlurXTerminator / NoiseXTerminator options.
    func loadRCProducts() async {
        let path = settings.tools.rcAstro
        for key in ["bxt", "nxt"] {
            rcErrors[key] = nil
            let box = LineBox()
            do {
                let r = try await ToolProcess.run(path, [key, "--json"]) { box.append($0) }
                let text = box.text
                if let doc = RCProduct.parse(Data(text.utf8)) {
                    rcProducts[key] = doc
                } else {
                    rcErrors[key] = r.code == 77
                        ? "Not licensed on this Mac."
                        : "Could not read the option list (exit \(r.code)). \(r.tail)"
                }
            } catch {
                rcErrors[key] = error.localizedDescription
            }
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: "pipelineSettings")
        }
    }

    static func key(_ stage: Stage, _ item: String) -> String { "\(stage.rawValue)|\(item)" }

    func output(_ stage: Stage, _ item: String) -> URL? { outputs[Self.key(stage, item)] }

    /// Folder of the input file(s): default place for results.
    var inputFolder: URL? {
        inputMode == .combined ? combinedURL?.deletingLastPathComponent() : soURL?.deletingLastPathComponent()
    }

    var workDir: URL? {
        let custom = settings.workFolder.trimmingCharacters(in: .whitespaces)
        if !custom.isEmpty {
            // One subfolder per image, named after the input file.
            let input = inputMode == .combined ? combinedURL : soURL
            let name = input?.deletingPathExtension().lastPathComponent ?? "Untitled"
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
                .appendingPathComponent(name, isDirectory: true)
        }
        guard let base = outputFolder ?? inputFolder else { return nil }
        return base.appendingPathComponent("DracoSHO work", isDirectory: true)
    }

    var inputsReady: Bool {
        switch inputMode {
        case .combined:
            if hoOnly { return combinedURL != nil && hoLayer != nil }
            return combinedURL != nil && soLayer != nil && hoLayer != nil && soLayer != hoLayer
        case .separate: return soURL != nil && hoURL != nil
        }
    }

    var canRun: Bool { inputsReady && !running }

    /// Reads the headers of the combined file and assigns SO/HO from FILTER / EXTNAME.
    private func scanCombined() {
        layers = []
        soLayer = nil
        hoLayer = nil
        layerMessage = nil
        guard let url = combinedURL else { updateInputSize(); return }
        do {
            let found = try FITS.hdus(url).filter { $0.isImage }.map {
                DracoLayer(index: $0.index, filter: $0.filter, extname: $0.extname, frames: $0.frames,
                           exposure: $0.exposure, width: $0.width, height: $0.height)
            }
            layers = found
            soLayer = found.first(where: { $0.role == "SO" })?.index
            hoLayer = found.first(where: { $0.role == "HO" })?.index
            if found.count == 1 {
                // A single image (e.g. a Draco standard edition): treat it as HO.
                soLayer = nil
                hoLayer = found[0].index
                hoOnly = true
                addLog("Found one image in \(url.lastPathComponent): using the HO-only workflow.")
            } else if hoLayer != nil && soLayer == nil && found.filter({ $0.role != nil }).count == found.count {
                hoOnly = true
                addLog("No SO image in \(url.lastPathComponent): using the HO-only workflow.")
            } else if soLayer == nil || hoLayer == nil || soLayer == hoLayer {
                // Fall back to file order and let the user correct it.
                if soLayer == nil || soLayer == hoLayer { soLayer = found.first(where: { $0.index != hoLayer })?.index }
                if hoLayer == nil { hoLayer = found.first(where: { $0.index != soLayer })?.index }
                layerMessage = "Could not tell SO and HO apart from the header. Check the assignment below."
            } else {
                hoOnly = false
                addLog("Found SO in image #\(soLayer! + 1) and HO in image #\(hoLayer! + 1) of \(url.lastPathComponent)")
            }
        } catch {
            layerMessage = error.localizedDescription
        }
        updateInputSize()
    }

    /// Reads the SO or HO input, from the combined file or from its own file.
    nonisolated static func loadInput(mode: InputMode, combined: URL?, layer: Int?, file: URL?) throws -> AstroImage {
        if mode == .combined {
            guard let url = combined, let idx = layer else { throw ImageFileError.io("Choose the Draco file first.") }
            return try FITS.read(url, hdu: idx)
        }
        guard let url = file else { throw ImageFileError.io("Choose both stacks first.") }
        return try FITS.read(url)
    }

    func addLog(_ s: String) {
        let f = DateFormatter()
        f.timeStyle = .medium
        log.append("\(f.string(from: Date()))  \(s)")
        if log.count > 500 { log.removeFirst(log.count - 500) }
    }

    private func updateInputSize() {
        if inputMode == .combined {
            if let l = layers.first { inputSize = CGSize(width: l.width, height: l.height) } else { inputSize = nil }
            return
        }
        guard let u = soURL, let d = FITS.dimensions(u) else { inputSize = nil; return }
        inputSize = CGSize(width: d.0, height: d.1)
    }

    /// File ▸ New: forgets the inputs, results and log (files on disk stay).
    func newSession() {
        task?.cancel()
        combinedURL = nil
        soURL = nil
        hoURL = nil
        outputFolder = nil
        hoOnly = false
        layerMessage = nil
        layers = []
        soLayer = nil
        hoLayer = nil
        log = []
        selectedStage = .input
        selectedItem = "SO"
        resetAll()
    }

    func resetAll() {
        for s in Stage.allCases { states[s] = .pending }
        // the signed image belonged to the previous file
        SignatureModel.shared.reset()
        SocialModel.shared.reset()
        outputs = [:]
        previewCache = [:]
        fullCache = []
        finalFile = nil
    }

    /// Uses a dropped or chosen Draco file; SO and HO are found from its headers.
    func assign(urls: [URL]) {
        guard let u = urls.first else { return }
        inputMode = .combined
        combinedURL = u
    }

    // MARK: Running

    /// True when every step before `stage` has produced its files in this session.
    func prerequisitesDone(for stage: Stage) -> Bool {
        guard stage > .input, let prev = Stage(rawValue: stage.rawValue - 1) else { return true }
        return items(prev).filter { !$0.contains("stars") }.allSatisfy { output(prev, $0) != nil }
    }

    // MARK: Project save / restore

    struct ProjectState {
        var input: URL?
        var hoOnly: Bool
        var soLayer: Int?
        var hoLayer: Int?
        var settings: PipelineSettings
        var outputs: [String: URL]
        var done: [Stage]
        var skipped: [Stage]
        var finalFile: URL?
        var selectedStage: Stage
    }

    func projectState() -> ProjectState {
        var done: [Stage] = [], skipped: [Stage] = []
        for (st, v) in states {
            if case .done = v { done.append(st) }
            if case .skipped = v { skipped.append(st) }
        }
        return ProjectState(input: combinedURL, hoOnly: hoOnly, soLayer: soLayer, hoLayer: hoLayer, settings: settings,
                            outputs: outputs, done: done, skipped: skipped, finalFile: finalFile, selectedStage: selectedStage)
    }

    /// Puts a saved project back: the input, settings, every step's result and which steps are done.
    func restoreProject(_ p: ProjectState) {
        restoringProject = true
        defer { restoringProject = false }
        inputMode = .combined
        if let u = p.input, FileManager.default.fileExists(atPath: u.path) {
            combinedURL = u
        } else {
            combinedURL = nil
            if let u = p.input { addLog("The input file \(u.path) is not there any more; the saved results are still available.") }
        }
        hoOnly = p.hoOnly
        if let l = p.soLayer { soLayer = l }
        if let l = p.hoLayer { hoLayer = l }
        settings = p.settings
        outputs = p.outputs
        var st: [Stage: StageState] = [:]
        for s in p.done { st[s] = .done }
        for s in p.skipped { st[s] = .skipped }
        states = st
        finalFile = p.finalFile
        outputRevision += 1
        selectedStage = p.selectedStage
        selectedItem = items(p.selectedStage).first ?? ""
    }

    /// A pending "process again?" question.
    struct RerunRequest {
        /// Done steps in the range that will be processed again.
        let steps: [String]
        /// Done steps after it whose results are removed.
        var later: [String] = []
        let action: () -> Void
    }
    @Published var rerunRequest: RerunRequest?

    /// Processing, Star composer and Signature builder keep their own results; the window tells the
    /// pipeline which of them are done and how to clear them (set by the main window).
    var laterResults: () -> Set<Stage> = { [] }
    var clearLaterResults: (Stage) -> Void = { _ in }

    /// Steps after `stage` that have a result.
    func doneAfter(_ stage: Stage) -> [Stage] {
        let own = laterResults()
        return Stage.allCases.filter { s in
            guard s > stage else { return false }
            if own.contains(s) { return true }
            if case .done = states[s] ?? .pending { return true }
            return false
        }
    }

    /// Processing a step again: every later step's result is removed (its state back to not done, its
    /// files in the work folder moved to the Trash, and Processing, Star composer and Signature builder
    /// cleared), so nothing left over from the old result is used further down.
    func invalidate(after stage: Stage) {
        let work = workDir?.standardizedFileURL.path
        for (k, url) in outputs {
            guard let n = Int(k.split(separator: "|").first ?? ""), n > stage.rawValue else { continue }
            outputs[k] = nil
            // only files this app wrote into the work folder; never the stacks you loaded
            if let work, url.standardizedFileURL.path.hasPrefix(work + "/"), FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
            }
        }
        for s in Stage.allCases where s > stage { states[s] = .pending }
        previewCache = previewCache.filter { (Int($0.key.split(separator: "|").first ?? "") ?? 0) <= stage.rawValue }
        fullCache.removeAll { (Int($0.key.split(separator: "|").first ?? "") ?? 0) > stage.rawValue }
        outputRevision += 1
        clearLaterResults(stage)
        addLog("Results after “\(stage.title)” removed.")
    }

    /// Runs `action` straight away, or first asks whether to process again when any step in the
    /// range has already been processed in this session. `alsoDone` adds steps whose state the
    /// pipeline does not track (Processing, Star composer).
    func confirmRerun(from start: Stage, through end: Stage, alsoDone: Set<Stage> = [], _ action: @escaping () -> Void) {
        let done = Stage.allCases.filter { s in
            guard s >= start && s <= end else { return false }
            if alsoDone.contains(s) || laterResults().contains(s) { return true }
            if case .done = states[s] ?? .pending { return true }
            return false
        }
        let later = doneAfter(end)
        let run: () -> Void = { [weak self] in
            // everything after the first step that runs again is out of date
            self?.invalidate(after: start)
            action()
        }
        if done.isEmpty && later.isEmpty {
            if !doneAfter(start).isEmpty { invalidate(after: start) }
            action()
        } else {
            rerunRequest = RerunRequest(steps: done.map(\.title), later: later.map(\.title), action: run)
        }
    }

    /// Runs one step only (its earlier steps must already have run).
    func runOnly(_ stage: Stage) {
        runAll(from: stage, through: stage)
    }

    /// Runs the steps and waits; true when the last one finished.
    func runAllAndWait(from start: Stage = .input, through end: Stage) async -> Bool {
        runAll(from: start, through: end)
        await task?.value
        for s in Stage.allCases where s >= start && s <= end {
            switch states[s] ?? .pending {
            case .done, .skipped: continue
            default: return false
            }
        }
        return true
    }

    func runAll(from start: Stage = .input, through end: Stage = .combine) {
        guard canRun else { return }
        let first = start
        for s in Stage.allCases where s >= first && s <= end { states[s] = .pending }
        for k in outputs.keys where (Int(k.split(separator: "|").first ?? "") ?? 0) >= first.rawValue && first != .input {
            outputs[k] = nil
        }
        previewCache = previewCache.filter { (Int($0.key.split(separator: "|").first ?? "") ?? 0) < first.rawValue }
        running = true
        let job = Jobs.shared.begin(first == end ? first.title : "Workflow (steps \(first.rawValue + 1)–\(end.rawValue + 1))") { [weak self] in
            self?.cancel()
        }
        task = Task { [weak self] in
            guard let self else { Jobs.shared.end(job); return }
            defer { Jobs.shared.end(job) }
            for stage in Stage.allCases where stage >= first && stage <= end {
                if Task.isCancelled { break }
                self.currentStage = stage
                self.states[stage] = .running(0)
                self.addLog("▶ \(stage.title)")
                do {
                    try await self.run(stage)
                    if case .running = self.states[stage] ?? .pending { self.states[stage] = .done }
                    self.selectedStage = stage
                    self.selectedItem = self.items(stage).first ?? ""
                } catch {
                    let msg = error.localizedDescription
                    self.states[stage] = .failed(msg)
                    self.addLog("✖ \(stage.title): \(msg)")
                    break
                }
            }
            self.running = false
            self.currentStage = nil
        }
    }

    func cancel() {
        task?.cancel()
        addLog("Cancelling…")
    }

    private func setProgress(_ stage: Stage, _ p: Double) {
        states[stage] = .running(max(0, min(1, p)))
    }

    /// Goes up every time a step writes a result, so rendered previews of the old result are dropped.
    @Published private(set) var outputRevision = 0

    private func store(_ stage: Stage, _ item: String, _ url: URL) {
        outputRevision += 1
        outputs[Self.key(stage, item)] = url
        previewCache[Self.key(stage, item)] = nil
        fullCache.removeAll { $0.key.hasPrefix(Self.key(stage, item) + "|") }
    }

    private func require(_ stage: Stage, _ item: String) throws -> URL {
        if let u = output(stage, item) { return u }
        throw ImageFileError.io("Missing output of “\(stage.title)” (\(item)). Run the earlier steps first.")
    }

    private func run(_ stage: Stage) async throws {
        guard inputsReady, let work = workDir, let inFolder = inputFolder else { return }
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        WorkCache.register(work)
        let s = settings
        let logger: @Sendable (String) -> Void = { [weak self] line in
            Task { @MainActor in self?.addLog(line) }
        }

        switch stage {
        case .processing, .starComposer, .signature, .social:
            break
        case .input:
            let mode = inputMode, combined = combinedURL, soL = soLayer, hoL = hoLayer, soF = soURL, hoF = hoURL
            let soOut = work.appendingPathComponent("00_input_SO.fits")
            let hoOut = work.appendingPathComponent("00_input_HO.fits")
            let only = hoOnly
            let (a, b) = try await Task.detached { () -> (AstroImage, AstroImage) in
                let b = try Pipeline.loadInput(mode: mode, combined: combined, layer: hoL, file: hoF)
                // Single-image 32-bit copies: the external tools read these reliably.
                try FITS.write(b, to: hoOut, history: ["Nebulist input HO"])
                if only { return (b, b) }
                let a = try Pipeline.loadInput(mode: mode, combined: combined, layer: soL, file: soF)
                try FITS.write(a, to: soOut, history: ["Nebulist input SO"])
                return (a, b)
            }.value
            if !only { store(.input, "SO", soOut) }
            store(.input, "HO", hoOut)
            addLog(only ? "HO only: \(b.width)×\(b.height), \(b.channels) channel(s)"
                        : "SO: \(a.width)×\(a.height), \(a.channels) channel(s) · HO: \(b.width)×\(b.height), \(b.channels) channel(s)")
            guard a.channels == 3, b.channels == 3 else {
                throw ImageFileError.unsupported("Both stacks must be color (RGB) images.")
            }
            guard a.width == b.width, a.height == b.height else {
                throw ImageFileError.unsupported("The SO and HO stacks have different sizes (\(a.width)×\(a.height) vs \(b.width)×\(b.height)). They must be aligned to each other first.")
            }

        case .crop:
            var rect = s.cropEnabled ? s.crop : CropRect()
            let inHO = try require(.input, "HO")
            var inputs: [(String, URL)] = [("HO", inHO)]
            if !hoOnly { inputs.insert(("SO", try require(.input, "SO")), at: 0) }
            if s.cropEnabled && rect.isEmpty {
                addLog("No crop set: detecting stacking edges…")
                rect = try await detectCrop()
            }
            let r = rect
            for (i, (item, url)) in inputs.enumerated() {
                let out = work.appendingPathComponent("01_crop_\(item).fits")
                try await Task.detached {
                    let img = try FITS.read(url)
                    try FITS.write(Crop.apply(img, r), to: out,
                                   history: ["Nebulist crop L\(r.left) T\(r.top) R\(r.right) B\(r.bottom)"])
                }.value
                store(.crop, item, out)
                setProgress(.crop, Double(i + 1) / Double(inputs.count))
            }
            if !s.cropEnabled { states[.crop] = .skipped }
            addLog("Cropped: left \(r.left), top \(r.top), right \(r.right), bottom \(r.bottom) px")

        case .background:
            let stacks = self.stacks
            for (i, item) in stacks.enumerated() {
                let input = try require(.crop, item)
                if !s.backgroundEnabled { store(.background, item, input); continue }
                let base = work.appendingPathComponent("02_graxpert_\(item)")
                let result = try await Tools.graxpert(path: s.tools.graxpert, input: input, outputBase: base,
                                                      smoothing: s.graxpertSmoothing, correction: s.graxpertCorrection,
                                                      aiVersion: s.graxpertAIVersion, log: logger)
                store(.background, item, result.image)
                if let bg = result.background {
                    store(.background, "\(item) background", bg)
                } else {
                    // Background model = before − after, shifted so it stays visible.
                    let bgOut = work.appendingPathComponent("02_graxpert_\(item)_model.fits")
                    let after = result.image
                    try await Task.detached {
                        let before = try FITS.read(input), corrected = try FITS.read(after)
                        var model = before
                        model.pixels.withUnsafeMutableBufferPointer { m in
                            corrected.pixels.withUnsafeBufferPointer { c in
                                for i in 0..<min(m.count, c.count) { m[i] = m[i] - c[i] }
                            }
                        }
                        let lo = model.pixels.min() ?? 0
                        if lo < 0 { for i in 0..<model.pixels.count { model.pixels[i] -= lo } }
                        try FITS.write(model, to: bgOut, history: ["Nebulist background model = before - after"])
                    }.value
                    store(.background, "\(item) background", bgOut)
                }
                setProgress(.background, Double(i + 1) / Double(stacks.count))
            }
            if !s.backgroundEnabled { states[.background] = .skipped }

        case .deconvolution, .denoise:
            let enabled = stage == .deconvolution ? s.bxtEnabled : s.nxtEnabled
            let product = stage == .deconvolution ? "bxt" : "nxt"
            let doc = rcProducts[product]
            let rc = stage == .deconvolution ? s.bxt : s.nxt
            let extra = (doc.map { RCLogic.arguments(product: $0, settings: rc) } ?? [])
                + Tools.splitArgs(stage == .deconvolution ? s.bxtArgs : s.nxtArgs)
            if !extra.isEmpty { addLog("\(product) options: \(extra.joined(separator: " "))") }
            let prev: Stage = stage == .deconvolution ? .background : .deconvolution
            let prefix = stage == .deconvolution ? "03_bxt" : "04_nxt"
            let stacks = self.stacks
            for (i, item) in stacks.enumerated() {
                let input = try require(prev, item)
                if !enabled { store(stage, item, input); continue }
                let out = work.appendingPathComponent("\(prefix)_\(item).fits")
                try await Tools.rcAstro(path: s.tools.rcAstro, product: product, input: input, output: out,
                                        extraArgs: extra,
                                        progress: { [weak self] p in
                                            Task { @MainActor in self?.setProgress(stage, (Double(i) + p) / Double(stacks.count)) }
                                        },
                                        log: logger)
                store(stage, item, out)
            }
            if !enabled { states[stage] = .skipped }

        case .stretch:
            let params = s.stretch
            let stacks = self.stacks
            for (i, item) in stacks.enumerated() {
                let input = try require(.denoise, item)
                let out = work.appendingPathComponent("05_stretch_\(item).fits")
                let info = try await Task.detached { () -> String in
                    let img = try FITS.read(input)
                    let st = Stats.channels(img)
                    let stretched = Stretch.apply(img, params: params, stats: st)
                    try FITS.write(stretched, to: out, history: [
                        String(format: "Nebulist stretch target background %.3f, clipping %.2f, %@",
                               params.targetBackground, params.shadowsClipping, params.linked ? "linked" : "unlinked"),
                    ])
                    let meds = st.map { String(format: "%.5f", $0.median) }.joined(separator: " / ")
                    return "medians before stretch R/G/B: \(meds)"
                }.value
                addLog("Stretched \(item): \(info)")
                store(.stretch, item, out)
                setProgress(.stretch, Double(i + 1) / Double(stacks.count))
            }

        case .starRemoval:
            let stacks = self.stacks
            for (i, item) in stacks.enumerated() {
                let input = try require(.stretch, item)
                switch s.starMethod {
                case .keep:
                    store(.starRemoval, item, input)
                case .starX:
                    let out = work.appendingPathComponent("06_starless_\(item).fits")
                    try await Tools.rcAstro(path: s.tools.rcAstro, product: "sxt", input: input, output: out,
                                            extraArgs: Tools.splitArgs(s.sxtArgs),
                                            progress: { [weak self] p in
                                                Task { @MainActor in self?.setProgress(.starRemoval, (Double(i) + p) / Double(stacks.count)) }
                                            },
                                            log: logger)
                    store(.starRemoval, item, out)
                case .syqon:
                    let tifIn = work.appendingPathComponent("06_syqon_in_\(item).tif")
                    let tifOut = work.appendingPathComponent("06_syqon_out_\(item).tif")
                    let out = work.appendingPathComponent("06_starless_\(item).fits")
                    try await Task.detached { try TIFF.write16(try FITS.read(input), to: tifIn) }.value
                    // Each stack is its own share of the ring: with SO and HO, 100 % of the first is 50 % overall.
                    try await Tools.syqon(path: s.tools.syqon, input: tifIn, output: tifOut,
                                          device: s.syqonDevice,
                                          progress: { [weak self] p in
                                              Task { @MainActor in
                                                  self?.setProgress(.starRemoval, (Double(i) + p * 0.97) / Double(stacks.count))
                                              }
                                          },
                                          log: logger)
                    try await Task.detached {
                        var starless = try TIFF.read(tifOut)
                        starless.header = (try? FITS.read(input).header) ?? []
                        try FITS.write(starless, to: out, history: ["Nebulist star removal: SyQon Starless"])
                    }.value
                    store(.starRemoval, item, out)
                }
                if s.starMethod != .keep {
                    let starless = try require(.starRemoval, item)
                    let starsOut = work.appendingPathComponent("06_stars_\(item).fits")
                    try await Task.detached {
                        let a = try FITS.read(input), b = try FITS.read(starless)
                        try FITS.write(ChannelMath.difference(a, b), to: starsOut, history: ["Nebulist stars = stretched - starless"])
                    }.value
                    store(.starRemoval, "\(item) stars", starsOut)
                }
                setProgress(.starRemoval, Double(i + 1) / Double(stacks.count))
            }
            if s.starMethod == .keep { states[.starRemoval] = .skipped }

        case .extract where hoOnly:
            let hoIn = try require(.starRemoval, "HO")
            let bw = Float(s.blueWeight), gw = Float(s.greenWeight)
            let files = try await Task.detached { () -> [String: URL] in
                let ho = try FITS.read(hoIn)
                let H = ho.plane(0)
                let O = ChannelMath.blend(ho.plane(2), bw, ho.plane(1), gw)
                var result: [String: URL] = [:]
                for (item, file, plane, hist) in [("H", "07_H.fits", H, "H = HO red"),
                                                  ("O", "07_O.fits", O, String(format: "O = HO_B*%.2f + HO_G*%.2f", bw, gw))] {
                    let url = work.appendingPathComponent(file)
                    try FITS.write(AstroImage(width: ho.width, height: ho.height, channels: 1, pixels: plane, header: ho.header),
                                   to: url, history: ["Nebulist " + hist])
                    result[item] = url
                }
                return result
            }.value
            for (item, url) in files { store(.extract, item, url) }
            addLog(String(format: "Generated H, O from HO (O = B×%.2f + G×%.2f)", s.blueWeight, s.greenWeight))

        case .extract:
            let soIn = try require(.starRemoval, "SO"), hoIn = try require(.starRemoval, "HO")
            let bw = Float(s.blueWeight), gw = Float(s.greenWeight), w1 = Float(s.o1Weight)
            let files = try await Task.detached { () -> [String: URL] in
                let so = try FITS.read(soIn), ho = try FITS.read(hoIn)
                guard so.width == ho.width, so.height == ho.height else {
                    throw ImageFileError.unsupported("SO and HO sizes differ after processing.")
                }
                let w = so.width, h = so.height
                let S = so.plane(0)
                let H = ho.plane(0)
                let O1 = ChannelMath.blend(so.plane(2), bw, so.plane(1), gw)
                let O2 = ChannelMath.blend(ho.plane(2), bw, ho.plane(1), gw)
                let O = ChannelMath.blend(O1, w1, O2, 1 - w1)
                var result: [String: URL] = [:]
                let list: [(String, String, [Float], String)] = [
                    ("S", "07_S.fits", S, "S = SO red"),
                    ("H", "07_H.fits", H, "H = HO red"),
                    ("O1 (from SO)", "07_O1.fits", O1, String(format: "O1 = SO_B*%.2f + SO_G*%.2f", bw, gw)),
                    ("O2 (from HO)", "07_O2.fits", O2, String(format: "O2 = HO_B*%.2f + HO_G*%.2f", bw, gw)),
                    ("O", "07_O.fits", O, String(format: "O = O1*%.2f + O2*%.2f", w1, 1 - w1)),
                ]
                for (item, file, plane, hist) in list {
                    let url = work.appendingPathComponent(file)
                    try FITS.write(AstroImage(width: w, height: h, channels: 1, pixels: plane, header: so.header),
                                   to: url, history: ["Nebulist " + hist])
                    result[item] = url
                }
                return result
            }.value
            for (item, url) in files { store(.extract, item, url) }
            addLog(String(format: "Generated S, H, O (O1 weight %.2f, O2 weight %.2f)", s.o1Weight, 1 - s.o1Weight))

        case .combine:
            let hURL = try require(.extract, "H"), oURL = try require(.extract, "O")
            // HO only: HOO palette (R = H, G = B = O).
            var sURL = hURL
            if !hoOnly { sURL = try require(.extract, "S") }
            let sFile = sURL
            let only = hoOnly
            let params = s.lrgb
            let folder = outputFolder ?? inFolder
            let base = s.outputName.trimmingCharacters(in: .whitespaces).isEmpty ? "SHO" : s.outputName
            let out = folder.appendingPathComponent("\(base)_final.fits")
            try await Task.detached {
                let S = try FITS.read(sFile), H = try FITS.read(hURL), O = try FITS.read(oURL)
                var img = only
                    ? LRGB.combine(r: H.pixels, g: O.pixels, b: O.pixels,
                                   luminance: params.useLuminance ? H.pixels : nil,
                                   width: H.width, height: H.height, params: params)
                    : LRGB.combine(r: S.pixels, g: H.pixels, b: O.pixels,
                                       luminance: params.useLuminance ? H.pixels : nil,
                                       width: S.width, height: S.height, params: params)
                img.header = S.header
                try FITS.write(img, to: out, history: [
                    (only ? "Nebulist LRGB combination R=H G=O B=O" : "Nebulist LRGB combination R=S G=H B=O")
                        + (params.useLuminance ? " L=H" : ""),
                    params.chrominanceNoiseReduction
                        ? String(format: "Nebulist chrominance noise reduction sigma %.1f", params.chromaSigma)
                        : "Nebulist no chrominance noise reduction",
                ])
            }.value
            store(.combine, "SHO", out)
            finalFile = out
            addLog("✔ Final FIT written: \(out.path)")
        }
    }

    // MARK: Crop detection

    func detectCrop() async throws -> CropRect {
        guard inputsReady else { throw ImageFileError.io("Choose the input first.") }
        let margin = settings.cropMargin
        let mode = inputMode, combined = combinedURL, soL = soLayer, hoL = hoLayer, soF = soURL, hoF = hoURL
        let only = hoOnly, source = settings.cropSource
        let single = Crop.SingleOptions(perChannel: settings.cropCheckChannels, noiseProfile: settings.cropNoiseProfile,
                                        tolerance: Float(1 / (min(99, max(10, settings.cropMinCoverage)) / 100).squareRoot() - 1),
                                        depth: settings.cropSearchDepth)
        let rect = try await Task.detached { () -> CropRect in
            // One stack only: no second dithering pattern to compare with, so search the borders for
            // stacking artefacts more thoroughly (per channel and by noise level).
            if only {
                let ho = try Pipeline.loadInput(mode: mode, combined: combined, layer: hoL, file: hoF)
                return Crop.detectSingle(ho, margin: margin, options: single)
            }
            var r: CropRect?
            if source != .so {
                r = Crop.detect(try Pipeline.loadInput(mode: mode, combined: combined, layer: hoL, file: hoF), margin: margin)
            }
            if source != .ho {
                let a = Crop.detect(try Pipeline.loadInput(mode: mode, combined: combined, layer: soL, file: soF), margin: margin)
                r = r.map { Crop.union($0, a) } ?? a
            }
            return r ?? CropRect()
        }.value
        settings.crop = rect
        addLog("Detected crop: left \(rect.left), top \(rect.top), right \(rect.right), bottom \(rect.bottom) px")
        return rect
    }

    func runDetectCrop() {
        Task {
            do { _ = try await detectCrop() } catch { addLog("Crop detection failed: \(error.localizedDescription)") }
        }
    }

    // MARK: Previews

    /// Small copy of a stage output, cached.
    /// Image for display: a small cached copy (`full == false`) or the full-resolution image for zooming.
    func previewImage(_ stage: Stage, _ item: String, full: Bool = false) async -> AstroImage? {
        let k = Self.key(stage, item) + (full ? "|full" : "")
        if full, let c = fullCache.first(where: { $0.key == k }) { return c.image }
        if !full, let c = previewCache[k] { return c }
        let small = !full
        let img: AstroImage?
        if let url = output(stage, item) {
            img = try? await Task.detached { () -> AstroImage in
                let i = try FITS.read(url)
                return small ? Preview.downsample(i) : i
            }.value
        } else if stage == .input, inputsReady {
            let mode = inputMode, combined = combinedURL
            let layer = item == "SO" ? soLayer : hoLayer
            let file = item == "SO" ? soURL : hoURL
            img = try? await Task.detached { () -> AstroImage in
                let i = try Pipeline.loadInput(mode: mode, combined: combined, layer: layer, file: file)
                return small ? Preview.downsample(i) : i
            }.value
        } else {
            img = nil
        }
        if let img {
            if full {
                fullCache.append((key: k, image: img))
                if fullCache.count > 2 { fullCache.removeFirst(fullCache.count - 2) }
            } else {
                previewCache[k] = img
            }
        }
        return img
    }

    func revealFinal() {
        if let f = finalFile { NSWorkspace.shared.activateFileViewerSelecting([f]) }
    }

    func revealWork() {
        if let w = workDir { NSWorkspace.shared.activateFileViewerSelecting([w]) }
    }
}
