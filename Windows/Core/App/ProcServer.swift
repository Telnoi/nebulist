// Nebulist for Windows — the Processing step behind the local API: the processed image with Undo / Redo
// and history (the same Processor as the Mac app), and the tool windows' live previews.
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// The tool windows' state on the engine side: the image they preview on, and the last preview made
/// (reused by Apply, so the change shows at once).
final class ToolPreviews {
    var dialogRev = -1
    var dialog: AstroImage?
    var lines: NBNLines?
    var last: (tool: String, params: Data, image: AstroImage)?
}

extension AppServer {
    var proc: Processor { processor }

    func handleProcessing(_ r: HTTPRequest) -> HTTPResponse? {
        switch (r.method, r.path) {
        case ("GET", "/api/proc/state"): return .json(procState())
        case ("GET", "/api/proc/preview"): return procPreview(r)
        case ("POST", "/api/proc/load-combined"):
            onMainAsync { await self.proc.loadCombined(from: self.pipe) }
            return .ok
        case ("POST", "/api/proc/open"):
            guard let path = FileDialog.openFITS() else { return .json(["cancelled": true]) }
            onMainAsync { await self.proc.openFile(URL(fileURLWithPath: path), pipe: self.pipe) }
            return .ok
        case ("POST", "/api/proc/auto-load"):
            // as on the Mac: the combined result is picked up unless the current image has been edited
            onMainAsync {
                guard let url = self.pipe.output(.combine, "SHO") ?? self.pipe.finalFile else { return }
                if self.proc.sourceURL != url && self.proc.steps.isEmpty && self.proc.busy == nil {
                    await self.proc.loadCombined(from: self.pipe)
                }
            }
            return .ok
        case ("POST", "/api/proc/undo"): onMainAsync { await self.proc.undoStep() }; return .ok
        case ("POST", "/api/proc/redo"): onMainAsync { await self.proc.redoStep() }; return .ok
        case ("POST", "/api/proc/history"):
            let b = r.json()
            if let n = b["toCount"] as? Int { onMainAsync { await self.proc.undoSteps(toCount: n) } }
            if let n = b["redo"] as? Int { onMainAsync { await self.proc.redoSteps(n) } }
            return .ok
        case ("POST", "/api/proc/save"):
            let tiff = r.json()["tiff"] as? Bool ?? false
            guard let path = FileDialog.save(name: (onMain { self.proc.sourceURL?.deletingPathExtension().lastPathComponent } ?? "Nebulist") + "_processed",
                                             ext: tiff ? "tif" : "fits") else { return .json(["cancelled": true]) }
            onMainAsync { await self.proc.save(to: URL(fileURLWithPath: path), tiff: tiff) }
            return .ok
        case ("POST", "/api/tool/open"):
            guard let t = tool(r.json()["tool"]) else { return .error("no tool") }
            onMain { self.proc.beginSession(t) }
            return .json(toolState(t))
        case ("POST", "/api/tool/close"):
            guard let t = tool(r.json()["tool"]) else { return .error("no tool") }
            onMainAsync { self.proc.endSession(t); await self.proc.flush() }
            previews.last = nil
            return .ok
        case ("POST", "/api/tool/state"):
            guard let t = tool(r.json()["tool"]) else { return .error("no tool") }
            return .json(toolState(t))
        case ("POST", "/api/tool/preview"): return toolPreview(r, mask: false)
        case ("POST", "/api/tool/mask"): return toolPreview(r, mask: true)
        case ("POST", "/api/tool/before"): return toolBefore(r)
        case ("POST", "/api/tool/apply"):
            let b = r.json()
            guard let t = tool(b["tool"]), let op = toolOp(t, b["params"]) else { return .error("bad settings") }
            let key = (try? JSONSerialization.data(withJSONObject: b["params"] ?? [:], options: [.sortedKeys])) ?? Data()
            let quick = previews.last.flatMap { $0.tool == t.rawValue && $0.params == key ? $0.image : nil }
            let ok = onMainAsync { await self.proc.apply(op, preview: quick) }
            previews.last = nil
            return .json(["ok": ok, "state": toolState(t)])
        case ("POST", "/api/tool/undo"):
            guard let t = tool(r.json()["tool"]) else { return .error("no tool") }
            onMainAsync { await self.proc.undo(t) }
            return .json(toolState(t))
        case ("POST", "/api/tool/redo"):
            guard let t = tool(r.json()["tool"]) else { return .error("no tool") }
            onMainAsync { await self.proc.redo(t) }
            return .json(toolState(t))
        case ("POST", "/api/tool/pick"): return vectraPick(r)
        default: return nil
        }
    }

    private func tool(_ v: Any?) -> ProcDialog? { (v as? String).flatMap(ProcDialog.init(rawValue:)) }

    /// The tool action for these settings (JSON as the Mac stores them).
    func toolOp(_ t: ProcDialog, _ params: Any?) -> ToolOp? {
        guard let params, let d = try? JSONSerialization.data(withJSONObject: params) else { return nil }
        let dec = JSONDecoder()
        switch t {
        case .nbn: return (try? dec.decode(NBNParams.self, from: d)).map { .nbn($0) }
        case .curves: return (try? dec.decode(CurvesParams.self, from: d)).map { .curves($0) }
        case .vectra: return (try? dec.decode(VectraParams.self, from: d)).map { .vectra($0) }
        case .lct: return (try? dec.decode(LCTParams.self, from: d)).map { .lct($0) }
        case .scnr: return (try? dec.decode(SCNRParams.self, from: d)).map { .scnr($0) }
        case .residue: return (try? dec.decode(ResidueParams.self, from: d)).map { .residue($0) }
        case .nxt: return nil
        }
    }

    private func encode<T: Encodable>(_ v: T) -> Any {
        (try? JSONEncoder().encode(v)).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? [:]
    }

    private func procState() -> [String: Any] {
        onMain { () -> [String: Any] in
            let p = self.proc
            var s: [String: Any] = [
                "hasImage": p.hasImage, "colourImage": p.colourImage, "revision": p.revision,
                "steps": p.steps.map { ["summary": $0.op.summary, "tool": $0.op.tool.rawValue, "computing": $0.computing] },
                "redo": p.historyRedo.map { ["summary": $0.op.summary, "tool": $0.op.tool.rawValue] },
                "canUndo": p.canUndoStep, "canRedo": p.canRedoStep, "historyBytes": p.historyBytes,
                "pending": p.pendingCount, "lineSource": p.lineSourceText,
                "canLoadCombined": self.pipe.output(.combine, "SHO") != nil || self.pipe.finalFile != nil,
            ]
            if let b = p.busy { s["busy"] = b }
            if let st = p.status { s["status"] = st }
            if let u = p.sourceURL { s["source"] = u.lastPathComponent }
            if let z = p.imageSize { s["width"] = Int(z.width); s["height"] = Int(z.height) }
            return s
        }
    }

    private func toolState(_ t: ProcDialog) -> [String: Any] {
        onMain { () -> [String: Any] in
            let p = self.proc
            let params: Any
            switch t {
            case .nbn: params = self.encode(p.nbn)
            case .curves: params = self.encode(p.curves)
            case .vectra: params = self.encode(p.vectra)
            case .lct: params = self.encode(p.lct)
            case .scnr: params = self.encode(p.scnr)
            case .residue:
                var r = p.residue
                r.spots = []; r.selection.clear()
                r.refWidth = Double(p.imageSize?.width ?? 0)
                params = self.encode(r)
            case .nxt: params = [:]
            }
            return ["tool": t.rawValue, "title": t.title, "params": params,
                    "applied": p.applied(t).map(\.summary), "redoable": p.redoable(t).map(\.summary),
                    "canUndo": p.canUndo(t), "canRedo": p.canRedo(t), "busy": p.busy as Any,
                    "defaults": self.defaults(t, refWidth: Double(p.imageSize?.width ?? 0)), "options": [
                        "palette": NBNPalette.allCases.map(\.rawValue), "lightness": NBNLightness.allCases.map(\.rawValue),
                        "blendMode": NBNBlendMode.allCases.map(\.rawValue), "protection": ColorProtection.allCases.map(\.rawValue),
                        "method": SCNRMethod.allCases.map(\.rawValue), "domain": CurveDomain.allCases.map(\.rawValue),
                        "fill": ResidueFill.allCases.map(\.rawValue)]]
        }
    }

    private func defaults(_ t: ProcDialog, refWidth: Double = 0) -> Any {
        switch t {
        case .nbn: return encode(NBNParams())
        case .curves: return encode(CurvesParams())
        case .vectra: return encode(VectraParams())
        case .lct: return encode(LCTParams())
        case .scnr: return encode(SCNRParams())
        case .residue:
            var r = ResidueParams()
            r.refWidth = refWidth
            return encode(r)
        case .nxt: return [:]
        }
    }

    // MARK: Images

    private func procPreview(_ r: HTTPRequest) -> HTTPResponse {
        let original = r.query["which"] == "original"
        let full = r.query["full"] == "1"
        let display = DisplayStretch(rawValue: r.query["display"] ?? "None") ?? .none
        let img: AstroImage? = onMainAsync { () -> AstroImage? in
            if original { return full ? await self.proc.originalFullImage() : self.proc.basePreview }
            return full ? self.proc.full : self.proc.preview
        }
        guard let img else { return .error("no image", status: 404) }
        return bmp(img, display: display, size: onMain { self.proc.imageSize })
    }

    func bmp(_ img: AstroImage, display: DisplayStretch = .none, size: CGSize? = nil) -> HTTPResponse {
        guard let cg = Preview.render(img, display: display),
              let rgba = (cg.dataProvider?.data).map({ $0 as Data }) else { return .error("cannot render", status: 500) }
        var res = HTTPResponse(status: 200, type: "image/bmp", body: BMP.encode(rgba: rgba, width: cg.width, height: cg.height))
        let s = size ?? CGSize(width: img.width, height: img.height)
        res.headers["X-Image-Size"] = "\(Int(s.width))x\(Int(s.height))"
        return res
    }

    /// The image the tool windows work on (the current image at tool size), and S, H, O for NBN.
    private func dialogInputs(_ t: ProcDialog) -> (AstroImage, NBNLines?)? {
        onMainAsync { () -> (AstroImage, NBNLines?)? in
            let rev = self.proc.revision
            if self.previews.dialogRev != rev || self.previews.dialog == nil {
                self.previews.dialog = await self.proc.dialogImage()
                self.previews.dialogRev = rev
            }
            guard let d = self.previews.dialog else { return nil }
            var lines: NBNLines?
            if t == .nbn {
                if self.previews.lines == nil { self.previews.lines = await self.proc.previewLines() }
                lines = self.previews.lines
            }
            return (d, lines)
        }
    }

    private func toolPreview(_ r: HTTPRequest, mask: Bool) -> HTTPResponse {
        let b = r.json()
        guard let t = tool(b["tool"]), let op = toolOp(t, b["params"]), let (img, lines) = dialogInputs(t) else {
            return .error("no image", status: 404)
        }
        let out: AstroImage
        if mask {
            switch op {
            case .curves(let p): out = CurvesOp.mask(img, p)
            case .vectra(let p): out = VectraOp.mask(img, p)
            case .lct(let p): out = LocalContrastOp.mask(img, p)
            case .residue(let p): out = ResidueOp.mask(img, p)
            default: return .error("no mask")
            }
            return bmp(out)
        }
        switch op {
        case .nbn(let p):
            guard let lines else { return .error("no S, H, O lines", status: 404) }
            out = NBNOp.apply(lines, original: img, p)
        case .curves(let p): out = CurvesOp.apply(img, p)
        case .vectra(let p): out = VectraOp.apply(img, p)
        case .lct(let p): out = LocalContrastOp.apply(img, p)
        case .scnr(let p): out = SCNROp.apply(img, p)
        case .residue(let p):
            out = ResidueOp.apply(img, p)
            var res = bmp(out)
            res.headers["X-Found"] = String(ResidueOp.detect(img, p).count)
            let key = (try? JSONSerialization.data(withJSONObject: b["params"] ?? [:], options: [.sortedKeys])) ?? Data()
            previews.last = (t.rawValue, key, out)
            return res
        case .nxt: return .error("not here")
        }
        let key = (try? JSONSerialization.data(withJSONObject: b["params"] ?? [:], options: [.sortedKeys])) ?? Data()
        previews.last = (t.rawValue, key, out)
        return bmp(out)
    }

    private func toolBefore(_ r: HTTPRequest) -> HTTPResponse {
        guard let t = tool(r.json()["tool"]), let (img, _) = dialogInputs(t) else { return .error("no image", status: 404) }
        return bmp(img)
    }

    /// Vector Color Grading: a click on the preview (x, y in 0…1).
    private func vectraPick(_ r: HTTPRequest) -> HTTPResponse {
        let b = r.json()
        guard let x = b["x"] as? Double, let y = b["y"] as? Double,
              case .vectra(var p)? = toolOp(.vectra, b["params"]), let (img, _) = dialogInputs(.vectra),
              let spot = VectraPick.spot(img, at: CGPoint(x: x, y: y)) else { return .error("cannot pick") }
        var note = spot.note
        if p.colourRange.enabled { p.colourRange.center = spot.rangeHue.rounded() }
        if b["autoLink"] as? Bool == true { note += VectraPick.autoLink(&p, img, at: CGPoint(x: x, y: y), picked: spot.vector) }
        if b["autoMask"] as? Bool == true { note += VectraPick.autoRange(&p, img, at: CGPoint(x: x, y: y)) }
        return .json(["params": encode(p), "note": note, "vector": spot.vector, "rangeHue": spot.rangeHue,
                      "color": [Double(min(1, spot.r)), Double(min(1, spot.g)), Double(min(1, spot.b))]])
    }
}
