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

/// The Retouch tool window: spot healing, star halo removal, content-aware fill and clone stamp, all
/// matched to the surrounding nebulosity (meant for the starless image).
struct ResidueDialog: View {
    @EnvironmentObject var proc: Processor
    @State private var p = ResidueParams()
    // The selection becomes a retouch edit only when it is added to the fills.
    @State private var selection = SelectionMask()
    @State private var base: AstroImage?
    @State private var before: CGImage?
    @State private var after: CGImage?
    @State private var computing = false
    @State private var applying = false
    @State private var baseRev = 0
    @State private var showMask = false
    @State private var maskImage: CGImage?
    /// What a click in the preview does.
    private enum Mode { case none, spot, halo, clone }
    @State private var mode = Mode.none
    /// Clone stamp: the source (Option-click) and, from the first stamp on, the offset to it.
    @State private var cloneSource: CGPoint?
    @State private var cloneOffset: CGSize?
    /// What was found for each halo in the preview (radius, core), for the list.
    @State private var haloInfo: [String] = []
    @State private var quick: (key: RevKey<ResidueParams>, image: AstroImage)?
    /// Where the pointer is over the preview (0…1), and the clone stamp's result there before a click.
    @State private var hover: CGPoint?
    @State private var hoverPatch: PreviewPatch?
    @State private var patcher = LivePatcher()
    /// The brush chosen in the selection toolbar (nil: none), each brush's settings, and the stroke
    /// being painted.
    @State private var activeBrush: String?
    @State private var brushSettings: [RetouchBrush: BrushSettings] = [:]
    @State private var stroke: BrushStroke?
    /// The preview without the brush strokes: painting reruns only the strokes on it.
    @State private var core: (key: RevKey<ResidueParams>, image: AstroImage)?

    var body: some View {
        ToolDialogFrame(title: LS("Retouch"), subtitle: LS("Spot healing, star halo removal, content-aware fill, clone stamp and smoothing brushes for starless images"),
                        before: before, after: showMask ? maskImage : after, computing: computing,
                        afterLabel: showMask ? LS("Mask (white = changed)") : LS("Preview"),
                        tool: .residue, applying: applying,
                        onUndo: { history { await proc.undo(.residue); return true } },
                        onRedo: { history { await proc.redo(.residue); return true } },
                        onReset: { reset() },
                        onApply: {
                            let params = p
                            let q = quick?.key == RevKey(params: p, rev: baseRev) ? quick?.image : nil
                            history { await proc.apply(.residue(params), preview: q) }
                        }) {
            EmptyView()
        } controls: {
            // Spot healing
            SectionTitle("Spot healing")
            modeButton(.spot, LS("Heal spots by clicking"), LS("Click spots in the image…"), "bandage",
                       LS("While on, every click in the preview heals a round spot of the brush size: filled from the nebulosity around it. Click again to stop, or press Esc."))
            ValueRow(label: "Brush", value: $p.brush, range: 2...60, digits: 0, labelWidth: 80,
                     help: LS("Radius of the next healed spot, in pixels of the full image."))
            countRow(LS("Spots: {0}", p.spots.count), empty: p.spots.isEmpty,
                     removeLast: { _ = p.spots.popLast() }, clear: { p.spots.removeAll() })

            // Star halos
            SectionTitle("Star halos")
            modeButton(.halo, LS("Remove halo by clicking"), LS("Click bright stars in the image…"), "sun.max",
                       LS("While on, each click on a bright star removes its glow: the glow's smooth brightness is replaced from the surroundings, the nebula's structure and grain underneath are kept, and only its centre is filled. Click again to stop, or press Esc."))
            ValueRow(label: "Halo strength", value: $p.haloStrength, range: 0...1.5, digits: 2, labelWidth: 80,
                     help: LS("How much of each measured glow is subtracted. 1 removes all of it; lower leaves a little of the star's light; above 1 also darkens a faint remaining ring."))
            ValueRow(label: "Largest halo", value: $p.haloMax, range: 40...800, digits: 0, labelWidth: 80,
                     help: LS("How far from a clicked star the glow is looked for, in pixels of the full image. The tool finds where the glow ends by itself within this distance; raise it for very large glows."))
            ValueRow(label: "Halo edge", value: $p.haloEdge, range: 0.1...1.5, digits: 2, labelWidth: 80,
                     help: LS("How softly the filled centre of each halo fades into its surroundings, as a share of its size. Raise it when a circular seam shows around the centre; lower it when the softened zone looks hazy."))
            countRow(LS("Halos: {0}", p.halos.count), empty: p.halos.isEmpty,
                     removeLast: { _ = p.halos.popLast() }, clear: { p.halos.removeAll() })
            ForEach(Array(haloInfo.enumerated()), id: \.offset) { _, line in
                Text(line).font(.caption).foregroundStyle(.secondary)
            }

            // Content-aware fill
            SectionTitle("Content-aware fill")
            HStack(spacing: 8) {
                Button {
                    p.fills.append(selection)
                    selection.clear()
                } label: {
                    Label(LS("Fill selection"), systemImage: "wand.and.rays")
                }
                .disabled(selection.isEmpty)
                .help(LS("Fills the area selected with the selection tools above the preview (rectangle, ellipse, lasso or magic wand): brightness and colour from all around it, structure and grain from the nebulosity nearby. Stars around it are never copied in."))
                Spacer(minLength: 0)
            }
            Text(LS("Draw a selection with the tools above the preview, then press Fill selection. The selection's Feather softens the edge of the fill."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            countRow(LS("Filled areas: {0}", p.fills.count), empty: p.fills.isEmpty,
                     removeLast: { _ = p.fills.popLast() }, clear: { p.fills.removeAll() })

            // Clone stamp
            SectionTitle("Clone stamp")
            modeButton(.clone, LS("Clone by clicking"), LS("Option-click a source, then click to stamp…"), "seal",
                       LS("While on: Option-click where to copy from, then click where to paint; each click stamps a soft, round copy. The source moves along with your clicks (as in other image editors). Click again to stop, or press Esc."))
            ValueRow(label: "Brush", value: $p.cloneBrush, range: 2...200, digits: 0, labelWidth: 80,
                     help: LS("Radius of the next clone stamp, in pixels of the full image."))
            IToggle("Seamless", isOn: $p.cloneSeamless,
                    info: LS("On: Poisson cloning. The copy's detail is kept, but its brightness and colour are bent to meet the surroundings all around the stamp, so a piece of nebulosity from a brighter or differently coloured area fits in. Off: an exact copy with a soft edge."))
            if mode == .clone {
                Text(cloneSource == nil ? LS("Option-click the spot to copy from.")
                     : (cloneOffset == nil ? LS("Source set. Click where to paint.") : LS("Click to stamp more; Option-click for a new source.")))
                    .font(.caption).foregroundStyle(.secondary)
            }
            countRow(LS("Stamps: {0}", p.clones.count), empty: p.clones.isEmpty,
                     removeLast: { _ = p.clones.popLast() }, clear: { p.clones.removeAll() })

            // Brushes
            SectionTitle("Brushes")
            Text(LS("Pick a brush in the bar above the preview (the icons next to Magic Fill) and paint by dragging over the image. The bar then shows that brush's settings, Feather included; choosing a selection tool brings the selection's settings back. Painting over a place again builds the effect up. Esc puts the brush away."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            countRow(LS("Brush strokes: {0}", p.strokes.count), empty: p.strokes.isEmpty,
                     removeLast: { _ = p.strokes.popLast() }, clear: { p.strokes.removeAll() })

            Text(LS("Use it on the starless image, after star removal. Every change takes its brightness and colour from the surroundings and its structure and grain from the nebulosity nearby, so it blends in."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .picking(mode != .none, cancel: { mode = .none }) { pt in click(pt) }
        .marking(marks, patch: mode == .clone ? hoverPatch : nil, hover: { pt in
            let inside = pt.map { $0.x >= 0 && $0.x <= 1 && $0.y >= 0 && $0.y <= 1 } ?? false
            hover = inside ? pt : nil
        })
        .selecting($selection, image: base)
        .selectionAccessory(RetouchFillButton(p: $p, showMask: $showMask))
        .brushing(BrushBar(tools: RetouchBrush.allCases.map { BrushBar.Tool(id: $0.rawValue, icon: $0.icon, name: LS($0.rawValue), help: $0.help) },
                           active: $activeBrush, controls: AnyView(brushControls),
                           info: HelpTexts.lookup("Brushes"),
                           onStroke: { phase, pt in paint(phase, pt) }))
        .onChange(of: activeBrush) { b in
            if b != nil { mode = .none }
            stroke = nil
        }
        .onAppear {
            p = proc.residue
            p.automatic = false
            p.spots = []
            p.halos = []
            p.fills = []
            p.clones = []
            p.strokes = []
            p.selection.clear()
            selection.clear()
            p.refWidth = Double(proc.imageSize?.width ?? 0)
        }
        .onDisappear { before = nil; after = nil; maskImage = nil; quick = nil; core = nil }
        .task { await loadBase() }
        .task(id: RevKey(params: p, rev: baseRev)) {
            guard let b = base else { return }
            try? await Task.sleep(nanoseconds: 120_000_000)
            if Task.isCancelled { return }
            computing = true
            let params = p, rev = baseRev
            // when only brush strokes changed, the healed image is reused and only the strokes run
            var coreParams = params
            coreParams.strokes = []
            let coreKey = RevKey(params: coreParams, rev: rev)
            let cached = core?.key == coreKey ? core?.image : nil
            let prior = quick
            let bitmap = after
            let (img, healed, halos, rendered) = await Task.detached {
                let scale = ResidueOp.scale(b, params)
                var dirty: [CGRect] = []
                let changed: (CGRect) -> Void = { dirty.append($0) }
                if let prior, prior.key.rev == rev, let bitmap {
                    let old = prior.key.params
                    var prefix = params
                    prefix.strokes = old.strokes
                    if let cached, prefix == old, params.strokes.starts(with: old.strokes) {
                        let out = BrushOp.apply(prior.image, Array(params.strokes.dropFirst(old.strokes.count)),
                                                scale: scale, changed: changed)
                        return (out, cached, nil as [HaloOp.Found]?, Self.renderTiles(out, over: bitmap, dirty: dirty))
                    }
                    prefix = params
                    prefix.clones = old.clones
                    if prefix == old, params.clones.starts(with: old.clones),
                       params.strokes.isEmpty, params.fills.isEmpty, params.spots.isEmpty,
                       params.halos.isEmpty, !params.automatic {
                        let out = CloneOp.apply(prior.image, Array(params.clones.dropFirst(old.clones.count)),
                                               scale: scale, seamless: params.cloneSeamless,
                                               feather: params.feather * scale, changed: changed)
                        return (out, out, nil as [HaloOp.Found]?, Self.renderTiles(out, over: bitmap, dirty: dirty))
                    }
                    prefix = params
                    prefix.fills = old.fills
                    if prefix == old, params.fills.starts(with: old.fills), params.strokes.isEmpty {
                        let out = ResidueOp.applyCore(b, coreParams, changed: changed)
                        return (out, out, nil as [HaloOp.Found]?, Self.renderTiles(out, over: bitmap, dirty: dirty))
                    }
                }
                let c = cached ?? ResidueOp.applyCore(b, coreParams)
                let out = BrushOp.apply(c, params.strokes, scale: scale)
                return (out, c, cached == nil ? HaloOp.measure(b, params) : nil, Preview.render(out, display: .none))
            }.value
            if Task.isCancelled { return }
            core = (coreKey, healed)
            quick = (RevKey(params: params, rev: rev), img)
            after = rendered
            if let halos {
                // radii in pixels of the full image
                let k = params.refWidth > 0 ? params.refWidth / Double(b.width) : 1
                haloInfo = halos.enumerated().map { i, f in
                    LS("Halo {0}: glow to {1} px, centre filled {2} px", i + 1, Int((f.radius * k).rounded()), Int((f.core * k).rounded()))
                }
            }
            if showMask {
                let m = await Task.detached { ResidueOp.mask(b, params) }.value
                if Task.isCancelled { return }
                maskImage = await renderPlain(m)
            }
            computing = false
        }
        .onChange(of: hoverKey) { _ in requestHoverPatch() }
        .onChange(of: mode) { m in
            patcher.clear(); hoverPatch = nil
            if m != .none { activeBrush = nil }
        }
        .task(id: showMask) {
            guard showMask, let b = base else { return }
            let params = p
            let m = await Task.detached { ResidueOp.mask(b, params) }.value
            if Task.isCancelled { return }
            maskImage = await renderPlain(m)
        }
    }

    /// Where the clone stamp would copy from for a click at the pointer now.
    private var currentSource: CGPoint? {
        guard mode == .clone, let src = cloneSource else { return nil }
        guard let off = cloneOffset else { return src }
        guard let h = hover else { return nil }
        return CGPoint(x: h.x + off.width, y: h.y + off.height)
    }

    /// The marks over the preview: the brush under the pointer and, for the clone stamp, its source.
    private var marks: [PreviewMark] {
        let refW = max(1, p.refWidth)
        var m: [PreviewMark] = []
        switch mode {
        case .spot:
            if let h = hover { m.append(PreviewMark(center: h, radius: CGFloat(p.brush / refW), style: .brush)) }
        case .clone:
            let r = CGFloat(p.cloneBrush / refW)
            if let s = currentSource { m.append(PreviewMark(center: s, radius: r, style: .source)) }
            if let h = hover { m.append(PreviewMark(center: h, radius: r, style: .brush)) }
        case .halo:
            break
        case .none:
            if let k = brushKind {
                let r = CGFloat(settings(k).size / refW)
                if let st = stroke {
                    for i in 0..<st.count {
                        let (x, y) = st.point(i)
                        m.append(PreviewMark(center: CGPoint(x: x, y: y), radius: r, style: .trail))
                    }
                }
                if let h = hover { m.append(PreviewMark(center: h, radius: r, style: .brush)) }
            }
        }
        return m
    }

    private struct CloneHoverKey: Equatable {
        var point: CGPoint?
        var source: CGPoint?
        var brush: Double
        var seamless: Bool
        var feather: Double
        var rev: Int
        var clones: Int
        var shown: RevKey<ResidueParams>?
    }

    private var hoverKey: CloneHoverKey {
        CloneHoverKey(point: mode == .clone ? hover : nil, source: currentSource, brush: p.cloneBrush,
                      seamless: p.cloneSeamless, feather: p.feather, rev: baseRev, clones: p.clones.count,
                      shown: quick?.key)
    }

    /// Reuse the displayed bitmap and convert only the float pixels in touched tiles.
    nonisolated static func renderTiles(_ image: AstroImage, over base: CGImage, dirty: [CGRect]) -> CGImage? {
        let w = image.width, h = image.height, side = 128
        let columns = (w - 1) / side + 1
        var tiles = Set<Int>()
        for rect in dirty where !rect.isEmpty {
            let x0 = Int(rect.minX) / side, x1 = (Int(rect.maxX) - 1) / side
            let y0 = Int(rect.minY) / side, y1 = (Int(rect.maxY) - 1) / side
            for y in y0...y1 { for x in x0...x1 { tiles.insert(y * columns + x) } }
        }
        guard !tiles.isEmpty else { return base }
        guard base.width == w, base.height == h, tiles.count * side * side < w * h / 2,
              let original = base.dataProvider?.data, let space = base.colorSpace else {
            return Preview.render(image, display: .none)
        }
        var bytes = original as Data
        for tile in tiles {
            let x = tile % columns * side, y = tile / columns * side
            let tw = min(side, w - x), th = min(side, h - y)
            var pixels = [Float]()
            pixels.reserveCapacity(tw * th * image.channels)
            for c in 0..<image.channels {
                for row in y..<(y + th) {
                    let start = c * image.planeSize + row * w + x
                    pixels.append(contentsOf: image.pixels[start..<(start + tw)])
                }
            }
            let piece = AstroImage(width: tw, height: th, channels: image.channels, pixels: pixels)
            guard let rendered = Preview.render(piece, display: .none),
                  let data = rendered.dataProvider?.data else { return Preview.render(image, display: .none) }
            let tileBytes = data as Data
            for row in 0..<th {
                let source = row * tw * 4
                let dest = ((y + row) * w + x) * 4
                bytes.replaceSubrange(dest..<(dest + tw * 4), with: tileBytes[source..<(source + tw * 4)])
            }
        }
        guard let provider = CGDataProvider(data: bytes as CFData) else { return Preview.render(image, display: .none) }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: space, bitmapInfo: base.bitmapInfo, provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// The clone stamp's exact result under the pointer, on the current preview, before the click. One
    /// calculation at a time: while it runs, the newest pointer position waits and is done next (older
    /// ones are skipped), and the last result moves along with the brush meanwhile.
    @MainActor
    private func requestHoverPatch() {
        guard mode == .clone, let h = hover, let s = currentSource,
              let img = quick?.image ?? base else { patcher.clear(); hoverPatch = nil; return }
        let st = CloneStamp(x: Double(h.x), y: Double(h.y), sx: Double(s.x), sy: Double(s.y), r: p.cloneBrush)
        let scale = p.refWidth > 0 ? Double(img.width) / p.refWidth : 1
        let seamless = p.cloneSeamless, feather = p.feather * scale
        let gen = patcher.generation
        let flag = patcher.stopFlag
        let worker = patcher
        let publish: @MainActor (PreviewPatch?) -> Void = { hoverPatch = $0 }
        patcher.submit {
            let result = await Task.detached(priority: .userInitiated) { () -> (AstroImage, CGRect)? in
                guard let b = CloneOp.stamp(img, st, scale: scale, seamless: seamless, feather: feather,
                                            quick: true, cancelled: { flag.isSet }) else { return nil }
                let piece = AstroImage(width: b.w, height: b.h, channels: img.channels, pixels: b.values)
                let rect = CGRect(x: Double(b.x) / Double(img.width), y: Double(b.y) / Double(img.height),
                                  width: Double(b.w) / Double(img.width), height: Double(b.h) / Double(img.height))
                return (piece, rect)
            }.value
            guard worker.generation == gen else { return }
            guard let made = result else {
                if !flag.isSet { publish(nil) }
                return
            }
            let cg = await renderPlain(made.0)
            guard worker.generation == gen, let cg else { return }
            publish(PreviewPatch(image: cg, rect: made.1, anchor: h))
        }
    }

    // MARK: Brushes

    private var brushKind: RetouchBrush? { activeBrush.flatMap(RetouchBrush.init(rawValue:)) }

    private func settings(_ k: RetouchBrush) -> BrushSettings { brushSettings[k] ?? BrushSettings(k) }

    private func settingsBinding(_ k: RetouchBrush) -> Binding<BrushSettings> {
        Binding(get: { brushSettings[k] ?? BrushSettings(k) }, set: { brushSettings[k] = $0 })
    }

    /// The chosen brush's settings, shown in the selection toolbar in place of the selection's.
    @ViewBuilder private var brushControls: some View {
        if let k = brushKind {
            let b = settingsBinding(k)
            let v = settings(k)
            HStack(spacing: 10) {
                BarSlider(label: "Size", value: b.size, range: 2...400, width: 80,
                          text: "\(Int(v.size.rounded())) px",
                          help: LS("Brush radius, in pixels of the full image."))
                BarSlider(label: "Feather", value: b.feather, range: 0...1, width: 70,
                          text: "\(Int((v.feather * 100).rounded())) %",
                          help: LS("The brush's soft edge, as a share of its radius: 0 = hard edge, 100 % = fades out over as much again."))
                BarSlider(label: "Strength", value: b.strength, range: 0.05...1, width: 70,
                          text: "\(Int((v.strength * 100).rounded())) %",
                          help: LS("How much of the effect one stroke lays over the image. Painting over a place again builds it up."))
                BarSlider(label: "Radius", value: b.radius, range: k.radiusRange, width: 70,
                          text: v.radius < 10 ? String(format: "%.1f px", v.radius) : "\(Int(v.radius.rounded())) px",
                          help: radiusHelp(k))
                if k == .denoise {
                    BarSlider(label: "Edges", value: b.edges, range: 0...1, width: 60,
                              text: "\(Int((v.edges * 100).rounded())) %",
                              help: LS("How strictly edges and filaments are kept. Higher: only noise is smoothed. Lower: fainter structure is smoothed too."))
                }
            }
        }
    }

    private func radiusHelp(_ k: RetouchBrush) -> String {
        switch k {
        case .denoise: return LS("How coarse the noise the brush smooths may be, in pixels of the full image. Small: fine grain. Larger: blotchy noise.")
        case .chroma: return LS("How large the colour blotches may be, in pixels of the full image. Raise it until the mottling evens out.")
        case .soften: return LS("How strongly the brush blurs, in pixels of the full image.")
        }
    }

    /// Painting: a stroke starts where the button goes down, collects points while dragging (about a
    /// quarter of the brush apart) and is added when the button comes up.
    private func paint(_ phase: BrushBar.Phase, _ pt: CGPoint) {
        guard let k = brushKind else { return }
        switch phase {
        case .begin:
            guard pt.x >= -0.05, pt.x <= 1.05, pt.y >= -0.05, pt.y <= 1.05 else { stroke = nil; return }
            stroke = BrushStroke(kind: k, at: pt, settings: settings(k))
        case .move, .end:
            guard var st = stroke else { return }
            let (lx, ly) = st.point(st.count - 1)
            let iw = Double(base?.width ?? 1000), ih = Double(base?.height ?? 1000)
            let s = p.refWidth > 0 ? iw / p.refWidth : 1
            let dist = hypot((Double(pt.x) - lx) * iw, (Double(pt.y) - ly) * ih)
            let step = phase == .end ? 0.5 : max(1, st.size * s * 0.25)
            if dist >= step {
                st.points += [Double(pt.x), Double(pt.y)]
            }
            if phase == .end {
                stroke = nil
                p.strokes.append(st)
            } else {
                stroke = st
            }
        }
    }

    /// A click in the preview, by mode.
    private func click(_ pt: CGPoint) {
        switch mode {
        case .spot:
            p.spots.append(ResidueSpot(x: Double(pt.x), y: Double(pt.y), r: p.brush))
        case .halo:
            p.halos.append(HaloSpot(x: Double(pt.x), y: Double(pt.y)))
        case .clone:
            if NSEvent.modifierFlags.contains(.option) {
                cloneSource = pt
                cloneOffset = nil
                return
            }
            guard let src = cloneSource else { return }
            // the first stamp after choosing a source fixes the offset; later stamps keep it (aligned)
            let off = cloneOffset ?? CGSize(width: src.x - pt.x, height: src.y - pt.y)
            cloneOffset = off
            p.clones.append(CloneStamp(x: Double(pt.x), y: Double(pt.y),
                                       sx: Double(pt.x + off.width), sy: Double(pt.y + off.height), r: p.cloneBrush))
        case .none:
            break
        }
    }

    /// A button that switches a click mode on and off (only one at a time).
    private func modeButton(_ m: Mode, _ off: String, _ on: String, _ icon: String, _ help: String) -> some View {
        HStack(spacing: 8) {
            Button {
                mode = mode == m ? .none : m
            } label: {
                Label(mode == m ? on : off, systemImage: icon)
            }
            .tint(mode == m ? Color.accentColor : Color.gray)
            .help(help)
            Spacer(minLength: 0)
        }
    }

    private func countRow(_ text: String, empty: Bool, removeLast: @escaping () -> Void, clear: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Text(text).font(.callout)
            Spacer(minLength: 0)
            Button(LS("Remove last"), action: removeLast).disabled(empty)
            Button(LS("Clear"), action: clear).disabled(empty)
        }
    }

    private func reset() {
        activeBrush = nil
        stroke = nil
        p = ResidueParams()
        selection.clear()
        p.refWidth = Double(proc.imageSize?.width ?? 0)
        mode = .none
        cloneSource = nil
        cloneOffset = nil
        showMask = false
    }

    private func loadBase() async {
        base = await proc.dialogImage()
        if before == nil { before = await renderPlain(base) }
        p.refWidth = Double(proc.imageSize?.width ?? 0)
        baseRev += 1
    }

    private func history(_ action: @escaping () async -> Bool) {
        applying = true
        mode = .none
        Task {
            if await action() {
                // what was applied is in the image now; the next round starts without it
                p.spots = []
                p.halos = []
                p.fills = []
                p.clones = []
                p.strokes = []
                cloneOffset = nil
            }
            await loadBase()
            applying = false
        }
    }
}

/// Runs the clone stamp's live preview one calculation at a time, always going on with the newest request.
@MainActor
final class LivePatcher {
    private(set) var generation = 0
    private(set) var stopFlag = PatchStopFlag()
    private var next: (@MainActor () async -> Void)?
    private var running = false

    nonisolated init() {}

    func submit(_ job: @escaping @MainActor () async -> Void) {
        next = job
        guard !running else { return }
        running = true
        Task { @MainActor in
            while let j = self.next {
                self.next = nil
                await j()
            }
            self.running = false
        }
    }

    /// Drops what is waiting, stops what is running, and keeps its result from being shown.
    func clear() {
        next = nil
        generation += 1
        stopFlag.set()
        stopFlag = PatchStopFlag()
    }
}

/// Tells a running preview calculation to stop (checked from its worker threads).
final class PatchStopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

/// Retouch's fill settings, behind one button at the right end of the selection toolbar: they apply to
/// every tool of the window (the fill to spots, halo centres and filled areas; Feather to clone stamps too).
struct RetouchFillButton: View {
    @Binding var p: ResidueParams
    @Binding var showMask: Bool
    @State private var open = false

    var body: some View {
        HStack(spacing: 6) {
            if showMask {
                Text(LS("Mask")).font(.caption.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(Color.accentColor))
                    .help(LS("The mask is shown instead of the result. Shortcut: M"))
            }
            Button {
                open.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "slider.horizontal.3")
                    Text(LS("Fill settings"))
                    Text("· " + (p.fill == .texture ? LS("Texture") : LS("Smooth"))).foregroundStyle(.secondary)
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                }
            }
            .controlSize(.small)
            .help(LS("Fill method, noise, feather and the mask view; they apply to every Retouch tool."))
            .popover(isPresented: $open, arrowEdge: .bottom) { panel }
        }
        .onKey("m") { showMask.toggle() }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(LS("Fill settings")).font(.headline)
            Text(LS("Apply to every Retouch tool: the fill to healed spots, halo centres and filled areas, Feather to clone stamps as well."))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            Picker(LS("Fill"), selection: $p.fill) {
                ForEach(ResidueFill.allCases) { (f: ResidueFill) in Text(LS(f.rawValue)).tag(f) }
            }
            .info(LS("Nebulosity (texture): spots, halo centres and filled areas get structure and grain taken from the nebulosity around them, so filaments and dust lanes continue through; brightness and colour still follow the surroundings. Smooth: a smooth surface from the edge with matching noise; faster, and fine on plain sky."))
            IToggle("Thorough", isOn: $p.thorough,
                    info: LS("Texture fill only. Compares every example patch for small spots, where that is affordable, and runs more search rounds for larger ones. Slightly closer matches; noticeably slower, above all when applied at full size."))
                .disabled(p.fill != .texture)
            ValueRow(label: "Noise", value: $p.noise, range: 0...1.5, digits: 2, labelWidth: 80,
                     help: LS("Smooth fill only: noise like the surroundings' is added to the healed spots, so they do not look smoother than the rest of the image. 1 matches the surroundings; 0 leaves them smooth. The texture fill brings the image's own grain."))
                .disabled(p.fill != .smooth)
            ValueRow(label: "Feather", value: $p.feather, range: 0...10, digits: 1, labelWidth: 80,
                     help: LS("Soft edge around each healed spot and clone stamp, in pixels of the full image."))
            IToggle("Show mask (M)", isOn: $showMask)
                .help(LS("Shows what is changed (white) instead of the result. Shortcut: M"))
        }
        .padding(14)
        .frame(width: 320)
    }
}
