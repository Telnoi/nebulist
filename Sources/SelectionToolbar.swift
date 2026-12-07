// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import SwiftUI

/// The selection toolbar at the top of Curves, Vector Color Grading and Local Contrast & Texture.
struct SelectionToolbar: View {
    @Binding var selection: SelectionMask
    @Binding var tool: SelectionTool
    /// The selection is in force but not drawn (the colour picker is armed).
    var hidden = false
    /// How visible the image stays outside the selection (shared by every tool window, remembered).
    @AppStorage(SelectionToolbar.visibilityKey) private var outsideVisibility = 0.45
    static let visibilityKey = "selectionOutsideVisibility"

    var body: some View {
        HStack(spacing: 10) {
            Picker("", selection: $tool) {
                ForEach(SelectionTool.allCases) { t in
                    Image(systemName: t.icon).help(t.rawValue + ": " + t.help).tag(t)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            InfoButton(text: HelpTexts.lookup("Selection") ?? "")
            Divider().frame(height: 18)
            Text(LS("Feather")).font(.caption)
            Slider(value: $selection.feather, in: 0...10).frame(width: 110).controlSize(.small)
            Text(String(format: "%.1f %%", selection.feather)).font(.caption.monospacedDigit()).frame(width: 40, alignment: .leading)
            if tool == .magicFill || selection.usesMagicFill {
                Text(LS("Tolerance")).font(.caption)
                Slider(value: $selection.tolerance, in: 0.01...0.5).frame(width: 90).controlSize(.small)
                Text(String(format: "%.2f", selection.tolerance)).font(.caption.monospacedDigit()).frame(width: 32, alignment: .leading)
            }
            Toggle(LS("Invert"), isOn: $selection.invert).controlSize(.small).disabled(selection.isEmpty)
            Divider().frame(height: 18)
            Text(LS("Outside")).font(.caption)
                .help(LS("How visible the image stays outside the selection: 0 % = hidden, 100 % = not dimmed. Remembered for all tools."))
            Slider(value: $outsideVisibility, in: 0...1).frame(width: 80).controlSize(.small)
            Text("\(Int((outsideVisibility * 100).rounded())) %").font(.caption.monospacedDigit()).frame(width: 34, alignment: .leading)
            Spacer(minLength: 4)
            if hidden {
                Text(LS("Selection hidden while picking — choose a selection tool to show it"))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            }
            Button {
                selection.clear()
            } label: {
                Label(LS("Remove"), systemImage: "xmark.circle")
            }
            .controlSize(.small)
            .disabled(selection.isEmpty)
            .help(LS("Remove the selection (Esc, or click outside it)"))
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.bar)
    }
}
