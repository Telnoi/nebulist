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

/// The tool window of Star Residue Removal: finds the remnants of star cores left by star removal and
/// heals them, and heals spots clicked in the preview.
struct ResidueDialog: View {
    @EnvironmentObject var proc: Processor
    @State private var p = ResidueParams()
    @State private var base: AstroImage?
    @State private var before: CGImage?
    @State private var after: CGImage?
    @State private var computing = false
    @State private var applying = false
    @State private var baseRev = 0
    @State private var showMask = false
    @State private var maskImage: CGImage?
    @State private var healing = false
    @State private var found = 0
    @State private var quick: (key: RevKey<ResidueParams>, image: AstroImage)?

    var body: some View {
        ToolDialogFrame(title: LS("Star Residue Removal"), subtitle: LS("Heals the remnants of star cores left by star removal"),
                        before: before, after: showMask ? maskImage : after, computing: computing,
                        afterLabel: showMask ? LS("Mask (white = healed)") : LS("Preview"),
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
            SectionTitle("Automatic")
            IToggle("Find residues automatically", isOn: $p.automatic,
                    info: LS("Looks for small, bright, round spots that stand out from their surroundings: the cores that star removal left behind, and hot pixels. Larger or long bright features (knots, filaments, small galaxies) are kept. Show mask (M) shows what will be healed."))
            Group {
                ValueRow(label: "Threshold", value: $p.threshold, range: 2...20, digits: 1, labelWidth: 80,
                         help: LS("How far above the local noise a spot has to stand out. Lower finds fainter residues (and, too low, grains of noise); higher only the clear ones."))
                ValueRow(label: "Max size", value: $p.maxSize, range: 1...40, digits: 0, labelWidth: 80,
                         help: LS("The largest residue radius, in pixels of the full image. Bright features larger than this are kept as real structure."))
                ValueRow(label: "Roundness", value: $p.roundness, range: 0...1, digits: 2, labelWidth: 80,
                         help: LS("How round a spot has to be. Star residues are round; bits of filament are long. Higher keeps more fine structure, lower also heals irregular spots."))
                ValueRow(label: "Grow", value: $p.grow, range: 0...3, digits: 2, labelWidth: 80,
                         help: LS("The faint halo around each core that is healed too, as a share of the core's size. Raise it when a faint ring stays behind."))
            }
            .disabled(!p.automatic)
            SectionTitle("Healing")
            ValueRow(label: "Noise", value: $p.noise, range: 0...1.5, digits: 2, labelWidth: 80,
                     help: LS("Noise like the surroundings' is added to the healed spots, so they do not look smoother than the rest of the image. 1 matches the surroundings; 0 leaves them smooth."))
            ValueRow(label: "Feather", value: $p.feather, range: 0...10, digits: 1, labelWidth: 80,
                     help: LS("Soft edge around each healed spot, in pixels of the full image."))
            SectionTitle("Heal by hand")
            HStack(spacing: 8) {
                Button {
                    healing.toggle()
                } label: {
                    Label(healing ? LS("Click spots in the image…") : LS("Heal spots by clicking"), systemImage: "bandage")
                }
                .tint(healing ? Color.accentColor : Color.gray)
                .help(LS("While on, every click in the preview heals a spot of the brush size. Click again to stop, or press Esc."))
                Spacer(minLength: 0)
            }
            ValueRow(label: "Brush", value: $p.brush, range: 2...60, digits: 0, labelWidth: 80,
                     help: LS("Radius of the next spot healed by hand, in pixels of the full image."))
            HStack(spacing: 8) {
                Text(LS("Spots by hand: {0}", p.spots.count)).font(.callout)
                Spacer(minLength: 0)
                Button(LS("Remove last")) { _ = p.spots.popLast() }.disabled(p.spots.isEmpty)
                Button(LS("Clear")) { p.spots.removeAll() }.disabled(p.spots.isEmpty)
            }
            SectionTitle("Limits")
            IToggle("Enable Range Limiting", isOn: $p.rangeEnabled,
                    info: LS("Heals found residues only where the surroundings' brightness lies in a range, with a soft edge (for example only on the faint background). A selection limits it further. Spots healed by hand are always healed."))
            Group {
                ValueRow(label: "Range Min", value: $p.rangeMin, range: 0...1, labelWidth: 80)
                ValueRow(label: "Range Max", value: $p.rangeMax, range: 0...1, labelWidth: 80)
                ValueRow(label: "Feather", value: $p.rangeFeather, range: 0...1, labelWidth: 80)
            }
            .disabled(!p.rangeEnabled || !p.automatic)
            IToggle("Show mask (M)", isOn: $showMask)
                .help(LS("Shows what is healed (white) instead of the result. Shortcut: M"))
                .onKey("m") { showMask.toggle() }
            if p.automatic {
                Text(found == 1 ? LS("1 residue found in the preview.") : LS("{0} residues found in the preview.", found))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(LS("Use it on the starless image, after star removal. Each spot is filled smoothly from its surroundings, following their brightness, and given matching noise, so it blends in."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .picking(healing, cancel: { healing = false }) { pt in
            p.spots.append(ResidueSpot(x: Double(pt.x), y: Double(pt.y), r: p.brush))
        }
        .selecting($p.selection, image: base)
        .onAppear {
            let keep = proc.residue
            p = keep
            p.spots = []
            p.selection.clear()
            p.refWidth = Double(proc.imageSize?.width ?? 0)
        }
        .onDisappear { before = nil; after = nil; maskImage = nil; quick = nil }
        .task { await loadBase() }
        .task(id: RevKey(params: p, rev: baseRev)) {
            guard let b = base else { return }
            try? await Task.sleep(nanoseconds: 120_000_000)
            if Task.isCancelled { return }
            computing = true
            let params = p, rev = baseRev
            let (img, count) = await Task.detached { () -> (AstroImage, Int) in
                (ResidueOp.apply(b, params), ResidueOp.detect(b, params).count)
            }.value
            if Task.isCancelled { return }
            quick = (RevKey(params: params, rev: rev), img)
            found = count
            after = await renderPlain(img)
            if showMask {
                let m = await Task.detached { ResidueOp.mask(b, params) }.value
                if Task.isCancelled { return }
                maskImage = await renderPlain(m)
            }
            computing = false
        }
        .task(id: showMask) {
            guard showMask, let b = base else { return }
            let params = p
            let m = await Task.detached { ResidueOp.mask(b, params) }.value
            if Task.isCancelled { return }
            maskImage = await renderPlain(m)
        }
    }

    private func reset() {
        p = ResidueParams()
        p.refWidth = Double(proc.imageSize?.width ?? 0)
        healing = false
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
        healing = false
        Task {
            if await action() {
                // the healed spots are in the image now; the next round starts without them
                p.spots = []
            }
            await loadBase()
            applying = false
        }
    }
}
