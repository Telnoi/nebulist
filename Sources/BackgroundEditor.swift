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

/// The samples of the built-in background extraction, shared by the preview (where they are drawn and
/// edited, on Before) and the strip above it: the automatic positions, and which samples sit on
/// nebulosity in which line.
@MainActor
final class BackgroundSamples: ObservableObject {
    static let shared = BackgroundSamples()

    /// Automatic positions, under "*" when shared by all lines, else per line.
    @Published private(set) var auto: [String: [BGSample]] = [:]
    /// Per line: is each sample of the shown list empty sky there?
    @Published private(set) var flags: [String: [Bool]] = [:]
    @Published private(set) var busy = false

    private var works: [String: AstroImage] = [:]
    private var worksRevision = -1

    func samples(_ pipe: Pipeline, _ line: String) -> [BGSample] {
        let p = pipe.settings.nativeBG
        return p.placement == .manual ? (p.manual[p.key(line)] ?? []) : (auto[p.key(line)] ?? [])
    }

    /// Editing switches automatic placement to manual, starting from the automatic positions.
    func set(_ pipe: Pipeline, _ line: String, _ list: [BGSample]) {
        let key = pipe.settings.nativeBG.key(line)
        if pipe.settings.nativeBG.placement != .manual {
            for (k, v) in auto where (pipe.settings.nativeBG.manual[k] ?? []).isEmpty {
                pipe.settings.nativeBG.manual[k] = v
            }
            pipe.settings.nativeBG.placement = .manual
        }
        pipe.settings.nativeBG.manual[key] = list
    }

    /// Indices of samples on nebulosity in at least one line.
    func bad(_ count: Int) -> Set<Int> {
        var out = Set<Int>()
        for f in flags.values { for k in 0..<min(count, f.count) where !f[k] { out.insert(k) } }
        return out
    }

    /// Lines in which some sample sits on nebulosity.
    func badLines(_ count: Int) -> [String] {
        flags.keys.sorted().filter { l in (flags[l] ?? []).prefix(count).contains(false) }
    }

    /// Loads the lines (once per result), places the automatic samples and checks the samples shown.
    func refresh(_ pipe: Pipeline, line: String) async {
        let lines = pipe.stacks
        guard !lines.isEmpty else { return }
        busy = true
        defer { busy = false }
        if worksRevision != pipe.outputRevision || Set(works.keys) != Set(lines) {
            var w: [String: AstroImage] = [:]
            for l in lines {
                guard let img = await pipe.previewImage(.extract, l) else { continue }
                w[l] = await Task.detached { GradientEngine.workingCopy(img) }.value
                if Task.isCancelled { return }
            }
            works = w
            worksRevision = pipe.outputRevision
        }
        guard !works.isEmpty else { return }
        let p = pipe.settings.nativeBG
        let all = works
        if p.placement == .automatic {
            let found = await Task.detached { () -> [String: [BGSample]] in
                if p.shared { return ["*": GradientEngine.sharedAutoSamples(Array(all.values), p)] }
                var out: [String: [BGSample]] = [:]
                for (l, img) in all { out[l] = GradientEngine.autoSamples(img, p) }
                return out
            }.value
            if Task.isCancelled { return }
            auto = found
        }
        let list = samples(pipe, line)
        let check = p.shared ? all : (all[line].map { [line: $0] } ?? [:])
        let f = await Task.detached { GradientEngine.flags(check, list, p) }.value
        if Task.isCancelled { return }
        flags = f
    }
}

/// The strip above the preview in Background extraction with the built-in method: the sample controls
/// and what needs attention.
struct SampleStrip: View {
    @EnvironmentObject var pipe: Pipeline
    @ObservedObject private var model = BackgroundSamples.shared

    private var line: String { pipe.selectedItem }

    var body: some View {
        let p = pipe.settings.nativeBG
        let count = model.samples(pipe, line).count
        let badLines = model.badLines(count)
        let badCount = model.bad(count).count
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Text(LS("{0} samples · ", count) + (p.placement == .automatic ? "placed automatically" : LS("placed by hand"))
                     + (p.shared && pipe.stacks.count > 1 ? " · shared by all lines" : ""))
                    .font(.caption.weight(.semibold))
                if model.busy { ProgressView().controlSize(.small) }
                Spacer(minLength: 0)
                if p.placement == .manual && badCount > 0 {
                    Button(LS("Remove marked")) {
                        let bad = model.bad(count)
                        let keep = model.samples(pipe, line).enumerated().filter { !bad.contains($0.offset) }.map(\.element)
                        model.set(pipe, line, keep)
                    }
                    .help(LS("Removes the samples marked orange (on nebulosity in at least one line)"))
                }
                Button(LS("Place automatically")) { pipe.settings.nativeBG.placement = .automatic }
                    .disabled(p.placement == .automatic)
                Button(LS("Clear")) {
                    pipe.settings.nativeBG.manual[p.key(line)] = []
                    pipe.settings.nativeBG.placement = .manual
                }
                .disabled(count == 0)
            }
            .controlSize(.small)
            Text(count == 0 && p.placement == .manual
                 ? LS("No samples: nothing is removed. On Before, click empty sky to add samples, or use Place automatically.")
                 : badCount > 0
                 ? LS("{0} sample{1} (orange) lie on nebulosity in {2}: move or remove {3}.", badCount, badCount == 1 ? "" : "s", badLines.joined(separator: ", "), badCount == 1 ? "it" : "them")
                 : LS("On Before: click empty sky to add a sample, drag one to move it, double-click (or right-click) one to remove it."))
                .font(.caption)
                .foregroundStyle(badCount > 0 || (count == 0 && p.placement == .manual) ? Color.orange : Color.secondary)
                .lineLimit(2)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }
}
