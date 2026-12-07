// Nebulist for Windows — the app: the engine's Pipeline behind a local JSON API, and the web interface.
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Runs `work` on the main actor (where the Pipeline lives) from a server thread and waits for it.
func onMain<T>(_ work: @escaping @MainActor () -> T) -> T {
    let done = DispatchSemaphore(value: 0)
    var result: T?
    Task { @MainActor in result = work(); done.signal() }
    done.wait()
    return result!
}

func onMainAsync<T>(_ work: @escaping @MainActor () async -> T) -> T {
    let done = DispatchSemaphore(value: 0)
    var result: T?
    Task { @MainActor in result = await work(); done.signal() }
    done.wait()
    return result!
}

final class AppServer {
    let pipe: Pipeline
    let processor: Processor
    let previews = ToolPreviews()
    let session = ProjectSession()
    let version: String
    private(set) var lastContact = Date()
    private(set) var everConnected = false

    init(pipe: Pipeline, processor: Processor, version: String) {
        self.pipe = pipe
        self.processor = processor
        self.version = version
    }

    func handle(_ r: HTTPRequest) -> HTTPResponse {
        if r.path.hasPrefix("/api/") { lastContact = Date(); everConnected = true }
        if r.path.hasPrefix("/api/proc/") || r.path.hasPrefix("/api/tool/"), let res = handleProcessing(r) { return res }
        if r.path.hasPrefix("/api/project/") || r.path.hasPrefix("/api/recipe/"), let res = handleProject(r) { return res }
        switch (r.method, r.path) {
        case ("GET", "/"), ("GET", "/index.html"): return asset("index.html")
        case ("GET", let p) where !p.hasPrefix("/api/"): return asset(String(p.dropFirst()))
        case ("GET", "/api/state"): return .json(state(full: r.query["full"] == "1"))
        case ("GET", "/api/items"):
            guard let s = stage(r.query["stage"]) else { return .error("no step") }
            return .json(onMain { self.pipe.items(s) })
        case ("GET", "/api/preview"): return preview(r)
        case ("POST", "/api/settings"):
            do {
                let s = try JSONDecoder().decode(PipelineSettings.self, from: r.body)
                onMain { self.pipe.settings = s }
                return .ok
            } catch { return .error("settings: \(error)") }
        case ("POST", "/api/open"):
            let add = r.json()["add"] as? Bool ?? false
            var paths = r.json()["paths"] as? [String] ?? []
            if paths.isEmpty { paths = FileDialog.openStacks() }
            guard !paths.isEmpty else { return .json(["cancelled": true]) }
            let urls = paths.map { URL(fileURLWithPath: $0) }
            onMain { add ? self.pipe.add(urls: urls) : self.pipe.assign(urls: urls) }
            return .ok
        case ("POST", "/api/remove-source"):
            guard let id = (r.json()["id"] as? String).flatMap(UUID.init(uuidString:)) else { return .error("no id") }
            onMain { self.pipe.removeSource(id) }
            return .ok
        case ("POST", "/api/source-kind"):
            guard let id = (r.json()["id"] as? String).flatMap(UUID.init(uuidString:)),
                  let k = (r.json()["kind"] as? String).flatMap(SourceKind.init(rawValue:)) else { return .error("bad kind") }
            onMain { self.pipe.setKind(k, for: id) }
            return .ok
        case ("POST", "/api/output-folder"):
            let body = r.json()
            if body["reset"] as? Bool == true { onMain { self.pipe.outputFolder = nil }; return .ok }
            var path = body["path"] as? String
            if path == nil { path = FileDialog.chooseFolder() }
            guard let path else { return .json(["cancelled": true]) }
            onMain { self.pipe.outputFolder = URL(fileURLWithPath: path, isDirectory: true) }
            return .ok
        case ("POST", "/api/run"):
            let body = r.json()
            guard let from = stage(body["from"]), let through = stage(body["through"]) else { return .error("bad steps") }
            if through >= .processing {
                // through Processing: the automatic run with the recipe, as on the Mac
                onMain {
                    if from > .combine { Task { @MainActor in await self.autoRun(from: from) } }
                    else { self.pipe.confirmRerun(from: from, through: .combine) { Task { @MainActor in await self.autoRun(from: from) } } }
                }
                return .ok
            }
            onMain {
                self.pipe.confirmRerun(from: from, through: through) { self.pipe.runAll(from: from, through: through) }
            }
            return .ok
        case ("POST", "/api/rerun"):
            let go = r.json()["confirm"] as? Bool ?? false
            onMain {
                if go, let req = self.pipe.rerunRequest { req.action() }
                self.pipe.rerunRequest = nil
            }
            return .ok
        case ("POST", "/api/stop"):
            onMain { Jobs.shared.cancelAll(); self.pipe.cancel() }
            return .ok
        case ("POST", "/api/new"):
            onMain { self.pipe.newSession() }
            return .ok
        case ("POST", "/api/reveal"):
            let what = r.json()["what"] as? String ?? "work"
            onMain { what == "final" ? self.pipe.revealFinal() : self.pipe.revealWork() }
            return .ok
        case ("POST", "/api/select"):
            if let s = stage(r.json()["stage"]) { onMain { self.pipe.selectedStage = s } }
            return .ok
        default:
            return .error("not found: \(r.method) \(r.path)", status: 404)
        }
    }

    private func stage(_ v: Any?) -> Stage? {
        if let i = v as? Int { return Stage(rawValue: i) }
        if let s = v as? String, let i = Int(s) { return Stage(rawValue: i) }
        return nil
    }

    // MARK: State

    private func state(full: Bool) -> [String: Any] {
        onMain { () -> [String: Any] in
            let p = self.pipe
            var stages: [[String: Any]] = []
            for s in Stage.allCases {
                var e: [String: Any] = ["id": s.rawValue, "title": s.title, "tool": p.stageTool(s),
                                        "available": s <= .processing, "notApplicable": p.notApplicable(s)]
                switch p.states[s] ?? .pending {
                case .pending: e["state"] = "pending"
                case .running(let f): e["state"] = "running"; e["progress"] = f
                case .done: e["state"] = "done"
                case .skipped: e["state"] = "skipped"
                case .failed(let m): e["state"] = "failed"; e["message"] = m
                }
                e["items"] = p.items(s).filter { p.output(s, $0) != nil || s == .input }
                e["allItems"] = p.items(s)
                stages.append(e)
            }
            let sources: [[String: Any]] = p.sources.map {
                ["id": $0.id.uuidString, "name": $0.name, "kind": $0.kind.rawValue, "menuTitle": $0.kind.menuTitle,
                 "path": $0.url.path, "width": $0.width, "height": $0.height, "planes": $0.planes, "filter": $0.filter]
            }
            var out: [String: Any] = [
                "version": self.version,
                "stages": stages,
                "sources": sources,
                "sourceKinds": SourceKind.allCases.map { ["raw": $0.rawValue, "title": $0.menuTitle] },
                "analysing": p.analysingSources,
                "running": p.running,
                "canRun": p.canRun,
                "inputsReady": p.inputsReady,
                "colourWorkflow": p.colourWorkflow,
                "palette": p.paletteName,
                "logCount": p.log.count,
                "log": Array(p.log.suffix(300)),
                "revision": p.outputRevision,
            ]
            if let m = p.sourceMessage { out["sourceMessage"] = m }
            if let c = p.currentStage { out["currentStage"] = c.rawValue }
            if let f = p.finalFile { out["finalFile"] = f.path }
            if let w = p.workDir { out["workDir"] = w.path }
            out["outputFolder"] = p.outputFolder?.path ?? ""
            out["inputFolder"] = p.inputFolder?.path ?? ""
            if let r = p.rerunRequest { out["rerun"] = ["steps": r.steps, "later": r.later] }
            out["session"] = self.projectInfo()
            if self.session.autoRunning { out["running"] = true }
            if full {
                if let d = try? JSONEncoder().encode(p.settings),
                   let o = try? JSONSerialization.jsonObject(with: d) { out["settings"] = o }
                out["options"] = Self.options
            }
            return out
        }
    }

    /// The choices of the settings that are lists (their stored values).
    static let options: [String: [String]] = [
        "backgroundMethod": BackgroundMethod.allCases.map(\.rawValue),
        "deconvMethod": DeconvolutionMethod.allCases.map(\.rawValue),
        "denoiseMethod": DenoiseMethod.allCases.map(\.rawValue),
        "starMethod": StarMethod.allCases.map(\.rawValue),
        "colourWhite": WhiteReference.allCases.map(\.rawValue),
        "greenRemoval": GreenRemoval.allCases.map(\.rawValue),
        "cropSource": CropSource.allCases.map(\.rawValue),
        "oCombine": OCombine.allCases.map(\.rawValue),
        "nativeBG.placement": BGPlacement.allCases.map(\.rawValue),
        "nativeBG.model": BGModelKind.allCases.map(\.rawValue),
        "lrgb.protection": ColorProtection.allCases.map(\.rawValue),
        "display": DisplayStretch.allCases.map(\.rawValue),
    ]

    // MARK: Preview images

    private func preview(_ r: HTTPRequest) -> HTTPResponse {
        guard let s = stage(r.query["stage"]), let item = r.query["item"] else { return .error("no image") }
        let display = DisplayStretch(rawValue: r.query["display"] ?? "Auto") ?? .auto
        let channel = ChannelView(rawValue: r.query["channel"] ?? "RGB") ?? .rgb
        let full = r.query["full"] == "1"
        guard let img = onMainAsync({ await self.pipe.previewImage(s, item, full: full) }) else {
            return .error("not available", status: 404)
        }
        guard let cg = Preview.render(img, display: display, channel: channel),
              let rgba = (cg.dataProvider?.data).map({ $0 as Data }) else { return .error("cannot render", status: 500) }
        var res = HTTPResponse(status: 200, type: "image/bmp", body: BMP.encode(rgba: rgba, width: cg.width, height: cg.height))
        res.headers["X-Image-Size"] = "\(img.width)x\(img.height)"
        return res
    }

    // MARK: Web files

    private func asset(_ name: String) -> HTTPResponse {
        guard let (data, type) = WebAssets.file(name.isEmpty ? "index.html" : name) else {
            return .text("Not found", status: 404)
        }
        return HTTPResponse(status: 200, type: type, body: data)
    }
}

/// 24-bit BMP (bottom-up), which every browser shows; fast to make and to send on the local machine.
enum BMP {
    static func encode(rgba: Data, width w: Int, height h: Int) -> Data {
        let row = (w * 3 + 3) & ~3
        let size = 54 + row * h
        var d = Data(count: size)
        d.withUnsafeMutableBytes { (o: UnsafeMutableRawBufferPointer) in
            func u16(_ at: Int, _ v: Int) { o[at] = UInt8(v & 0xFF); o[at + 1] = UInt8((v >> 8) & 0xFF) }
            func u32(_ at: Int, _ v: Int) { for k in 0..<4 { o[at + k] = UInt8((v >> (8 * k)) & 0xFF) } }
            o[0] = 0x42; o[1] = 0x4D
            u32(2, size); u32(10, 54); u32(14, 40); u32(18, w); u32(22, h)
            u16(26, 1); u16(28, 24); u32(34, row * h); u32(38, 2835); u32(42, 2835)
            rgba.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                for y in 0..<h {
                    let dst = 54 + (h - 1 - y) * row
                    let s0 = y * w * 4
                    for x in 0..<w {
                        o[dst + x * 3] = src[s0 + x * 4 + 2]
                        o[dst + x * 3 + 1] = src[s0 + x * 4 + 1]
                        o[dst + x * 3 + 2] = src[s0 + x * 4]
                    }
                }
            }
        }
        return d
    }
}
