// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import SwiftUI

/// The selection toolbar at the top of the tool windows that take a selection.
struct SelectionToolbar: View {
    @Binding var selection: SelectionMask
    @Binding var tool: SelectionTool
    /// The selection is in force but not drawn (the colour picker is armed).
    var hidden = false
    var rectangleOnly = false
    /// A tool's own controls at the right end of the bar (Retouch: its fill settings).
    var accessory: AnyView? = nil
    /// Brushes next to the selection tools (Retouch). While one is chosen, its own settings replace the
    /// selection's (Feather then means the brush's soft edge); choosing a selection tool brings them back.
    var brushTools: [BrushBar.Tool] = []
    var activeBrush: Binding<String?>? = nil
    var brushControls: AnyView? = nil
    var brushInfo: String? = nil

    private var brushing: Bool { activeBrush?.wrappedValue != nil }
    /// How visible the image stays outside the selection (shared by every tool window, remembered).
    @AppStorage(SelectionToolbar.visibilityKey) private var outsideVisibility = 0.45
    static let visibilityKey = "selectionOutsideVisibility"

    var body: some View {
        HStack(spacing: 10) {
            if rectangleOnly {
                Toggle(isOn: Binding(get: { tool == .rectangle },
                                     set: { tool = $0 ? .rectangle : .none })) {
                    Label(LS("Rectangle"), systemImage: SelectionTool.rectangle.icon)
                        .labelStyle(.iconOnly)
                }
                .toggleStyle(.button)
                .help(LS("Drag to select a rectangle. Turn off to pan by dragging."))
            } else {
                Picker("", selection: selectionToolBinding) {
                    ForEach(SelectionTool.allCases) { t in
                        Image(systemName: t.icon).help(LS(t.rawValue) + ": " + t.help).tag(Optional(t))
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            if !brushTools.isEmpty {
                Picker("", selection: brushBinding) {
                    ForEach(brushTools) { b in
                        Image(systemName: b.icon).help(b.name + ": " + b.help).tag(Optional(b.id))
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            InfoButton(text: brushing ? (brushInfo ?? "") : (rectangleOnly ? LS("Drag a rectangle to preview noise reduction at native resolution. Deselect to preview the whole image.") : (HelpTexts.lookup("Selection") ?? "")))
            Divider().frame(height: 18)
            if brushing, let brushControls {
                brushControls
            } else {
                selectionControls
            }
            Spacer(minLength: 4)
            if hidden && !brushing {
                Text(LS("Selection hidden while picking — choose a selection tool to show it"))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            }
            if let accessory { accessory.fixedSize() }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.bar)
    }

    /// The selection tool shown as chosen: none while a brush is chosen; choosing one puts the brush away.
    private var selectionToolBinding: Binding<SelectionTool?> {
        Binding(get: { brushing ? nil : tool },
                set: { t in
                    guard let t else { return }
                    if let b = activeBrush { b.wrappedValue = nil }
                    tool = t
                })
    }

    /// Choosing a brush puts the selection tool aside (the selection itself stays).
    private var brushBinding: Binding<String?> {
        Binding(get: { activeBrush?.wrappedValue },
                set: { v in
                    guard let v, let b = activeBrush else { return }
                    tool = .none
                    b.wrappedValue = v
                })
    }

    @ViewBuilder private var selectionControls: some View {
        if !rectangleOnly {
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
        }
            Text(LS("Outside")).font(.caption)
                .help(LS("How visible the image stays outside the selection: 0 % = hidden, 100 % = not dimmed. Remembered for all tools."))
            Slider(value: $outsideVisibility, in: 0...1).frame(width: 80).controlSize(.small)
            Text("\(Int((outsideVisibility * 100).rounded())) %").font(.caption.monospacedDigit()).frame(width: 34, alignment: .leading)
            Divider().frame(height: 18)
            Button {
                selection.clear()
            } label: {
                Label(LS("Deselect"), systemImage: "xmark.circle")
            }
            .controlSize(.small)
            .disabled(selection.isEmpty)
            .help(LS("Removes the drawn selection (the dashed outline); the image itself is not changed. Esc or a click outside the selection does the same."))
    }
}

/// A small labelled slider with its value, for the toolbar above the preview.
struct BarSlider: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var width: CGFloat = 80
    let text: String
    var help: String = ""

    var body: some View {
        HStack(spacing: 4) {
            Text(LS(label)).font(.caption)
            Slider(value: $value, in: range).frame(width: width).controlSize(.small)
            Text(text).font(.caption.monospacedDigit()).frame(width: 46, alignment: .leading)
        }
        .help(help)
    }
}
