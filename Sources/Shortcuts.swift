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

// MARK: - Keyboard shortcuts shown in each window's footer

/// One shortcut: the keys (as printed on the key caps) and what they do.
struct ShortcutItem: Hashable {
    let keys: String
    let action: String
}

/// The footer: every shortcut of the window, key caps first. When the window is too narrow, whole
/// shortcuts move to a further row (a shortcut is never split), so all of them stay visible.
struct ShortcutFooter: View {
    let items: [ShortcutItem]

    /// One entry per key: a key that does different things by context is listed once, its actions joined
    /// with " / " (e.g. Esc: "Remove selection, then close / Stop a running step").
    private var merged: [ShortcutItem] {
        var order: [String] = []
        var actions: [String: [String]] = [:]
        for it in items {
            if actions[it.keys] == nil { order.append(it.keys); actions[it.keys] = [] }
            let a = LS(it.action)
            if !(actions[it.keys] ?? []).contains(a) { actions[it.keys, default: []].append(a) }
        }
        return order.map { ShortcutItem(keys: $0, action: (actions[$0] ?? []).joined(separator: " / ")) }
    }

    var body: some View {
            FlowLayout(spacing: 14, rowSpacing: 4) {
                ForEach(merged, id: \.self) { item in
                    HStack(spacing: 4) {
                        Text(LS(item.keys))
                            .font(.system(size: 10, weight: .medium, design: .rounded))
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.08)))
                            .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.primary.opacity(0.25), lineWidth: 0.5))
                        Text(item.action)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    .fixedSize()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.bar)
            .overlay(alignment: .top) { Divider() }
    }
}

/// Lays its views out left to right and starts a new row when the next one does not fit.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var rowSpacing: CGFloat = 4

    private func rows(_ subviews: Subviews, width: CGFloat) -> [[(Int, CGSize)]] {
        var rows: [[(Int, CGSize)]] = [[]]
        var x: CGFloat = 0
        for (i, v) in subviews.enumerated() {
            let s = v.sizeThatFits(.unspecified)
            if !rows[rows.count - 1].isEmpty && x + s.width > width {
                rows.append([])
                x = 0
            }
            rows[rows.count - 1].append((i, s))
            x += s.width + spacing
        }
        return rows
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        // Asked for its own size (no width given), the footer claims no more than its widest shortcut:
        // claiming a whole row made the window's content wider than the smallest window, which then
        // cut off the sidebar on the left and the panel on the right.
        let widest = subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        let width: CGFloat
        if let w = proposal.width, w.isFinite { width = max(w, widest) } else { width = widest }
        let rs = rows(subviews, width: width)
        var h: CGFloat = 0, w: CGFloat = 0
        for (k, r) in rs.enumerated() {
            let rh = r.map { $0.1.height }.max() ?? 0
            let rw = r.map { $0.1.width }.reduce(0, +) + spacing * CGFloat(max(0, r.count - 1))
            h += rh + (k > 0 ? rowSpacing : 0)
            w = max(w, rw)
        }
        return CGSize(width: proposal.width.map { $0.isFinite ? width : w } ?? widest, height: h)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for r in rows(subviews, width: bounds.width) {
            let rh = r.map { $0.1.height }.max() ?? 0
            var x = bounds.minX
            for (i, s) in r {
                subviews[i].place(at: CGPoint(x: x, y: y + (rh - s.height) / 2), proposal: ProposedViewSize(s))
                x += s.width + spacing
            }
            y += rh + rowSpacing
        }
    }
}

enum Shortcuts {
    static let zoom = ShortcutItem(keys: "⌘ / ⌥ + scroll · pinch", action: "Zoom")
    static let pan = ShortcutItem(keys: "Drag", action: "Move around (zoomed)")
    static let stop = ShortcutItem(keys: "Esc", action: "Stop a running step")
    static let close = ShortcutItem(keys: "⌘W", action: "Close window")

    /// The main window; the space bar depends on the step in view.
    static func main(_ stage: Stage) -> [ShortcutItem] {
        var s: [ShortcutItem] = [
            ShortcutItem(keys: "⌘N", action: "New"),
            ShortcutItem(keys: "⌘O", action: "Open stacks"),
            ShortcutItem(keys: "⇧⌘O", action: "Open project"),
            ShortcutItem(keys: "⌘S", action: "Save project"),
            ShortcutItem(keys: "⌘R", action: "Run steps"),
            ShortcutItem(keys: "⌘,", action: "Settings")
        ]
        switch stage {
        case .stretch: s.append(ShortcutItem(keys: "Space", action: "Live stretch on / off"))
        case .combine: s.append(ShortcutItem(keys: "Space", action: "Live combination on / off"))
        case .signature:
            s.append(ShortcutItem(keys: "⇧ + left drag", action: "Move image inside frame"))
        case .processing:
            s.append(ShortcutItem(keys: "Hold Space", action: "Show the image before processing"))
            s.append(ShortcutItem(keys: "⌘Z", action: "Undo the last step (any tool)"))
            s.append(ShortcutItem(keys: "⇧⌘Z", action: "Redo"))
        default:
            if !BackgroundView.options(for: stage).isEmpty {
                s.append(ShortcutItem(keys: "Hold Space", action: "Show the other side (Before / After)"))
            }
        }
        s += [zoom, pan, stop]
        return s
    }

    /// A tool window (Curves, Vector Color Grading, …).
    static func tool(_ d: ProcDialog, selection: Bool) -> [ShortcutItem] {
        var s: [ShortcutItem] = [
            ShortcutItem(keys: "Return", action: "Apply"),
            ShortcutItem(keys: "⌘Z", action: "Undo"),
            ShortcutItem(keys: "⇧⌘Z", action: "Redo"),
            ShortcutItem(keys: "Hold Space", action: "Show original")
        ]
        switch d {
        case .curves, .lct, .residue: s.append(ShortcutItem(keys: "M", action: "Show mask"))
        case .vectra:
            s.append(ShortcutItem(keys: "M", action: "Show mask"))
            s.append(ShortcutItem(keys: "C", action: "Show clipping"))
        default: break
        }
        if selection {
            s += [ShortcutItem(keys: "⇧ + drag / click", action: "Add to selection"),
                  ShortcutItem(keys: "⌃ or ⌥ + drag / click", action: "Subtract from selection"),
                  ShortcutItem(keys: "Esc", action: "Remove selection, then close")]
        } else {
            s.append(ShortcutItem(keys: "Esc", action: "Close"))
        }
        s += [zoom, pan, stop]
        return s
    }

    static let match: [ShortcutItem] = [
        ShortcutItem(keys: "Return", action: "Apply"),
        ShortcutItem(keys: "Hold Space", action: "Show the step-9 image"),
        ShortcutItem(keys: "Esc", action: "Stop the analysis"),
        zoom, pan, close
    ]

    static let browser: [ShortcutItem] = [close]

    static let bugs: [ShortcutItem] = [
        ShortcutItem(keys: "⌘N", action: "Report a bug"),
        ShortcutItem(keys: "⌘R", action: "Load the issues again"),
        close
    ]

    static let settings: [ShortcutItem] = [ShortcutItem(keys: "⌘,", action: "Open Settings"), close]
}

extension View {
    /// The window's shortcuts in a footer line at the bottom.
    func shortcutFooter(_ items: [ShortcutItem]) -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) { ShortcutFooter(items: items) }
    }

    /// Calls `action` whenever the modifier keys (Shift, Control, Option, Command) change while this
    /// view's window is key.
    func onModifierFlags(_ action: @escaping (NSEvent.ModifierFlags) -> Void) -> some View {
        background(FlagsMonitor(action: action).frame(width: 0, height: 0))
    }
}

/// The main window's footer: follows the step in view.
struct MainShortcutFooter: View {
    @EnvironmentObject var pipe: Pipeline
    var body: some View { ShortcutFooter(items: Shortcuts.main(pipe.selectedStage)) }
}

/// Height of the main window's shortcut footer, for views that run underneath it (the sidebar).
private struct FooterInsetKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }
extension EnvironmentValues {
    var footerInset: CGFloat {
        get { self[FooterInsetKey.self] }
        set { self[FooterInsetKey.self] = newValue }
    }
}

private struct FooterHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// The main window: the workflow with the shortcut footer as a bottom inset. (Placed in a VStack instead,
/// the split view lost its side margins at the smallest window size and cut the sidebar off.) The
/// sidebar column ignores the inset, so it is told the footer's height and keeps its buttons above it.
struct MainWindowContent: View {
    @State private var footerHeight: CGFloat = 0
    var body: some View {
        ContentView()
            .environment(\.footerInset, footerHeight)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                MainShortcutFooter()
                    .background(GeometryReader { g in Color.clear.preference(key: FooterHeightKey.self, value: g.size.height) })
            }
            .onPreferenceChange(FooterHeightKey.self) { footerHeight = $0 }
    }
}

private struct FlagsMonitor: NSViewRepresentable {
    let action: (NSEvent.ModifierFlags) -> Void

    final class Coordinator {
        var monitor: Any?
        weak var view: NSView?
        var action: ((NSEvent.ModifierFlags) -> Void)?
        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        let c = context.coordinator
        c.view = v
        c.action = action
        c.monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak c] e in
            if let c, let w = c.view?.window, e.window === w || w.isKeyWindow { c.action?(e.modifierFlags) }
            return e
        }
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.action = action
    }
}

// MARK: - Selection cursors: the crosshair with a + or − at its upper left

enum SelectionCursor {
    static let add = make(plus: true)
    static let subtract = make(plus: false)

    private static func make(plus: Bool) -> NSCursor {
        let size = NSSize(width: 26, height: 26)
        let img = NSImage(size: size, flipped: true) { _ in
            let c = NSPoint(x: 13, y: 13)
            // crosshair: white lines with a dark edge, open in the middle
            func line(_ a: NSPoint, _ b: NSPoint) {
                let p = NSBezierPath(); p.move(to: a); p.line(to: b)
                p.lineWidth = 3; NSColor.black.withAlphaComponent(0.7).setStroke(); p.stroke()
                p.lineWidth = 1; NSColor.white.setStroke(); p.stroke()
            }
            line(NSPoint(x: c.x, y: 3), NSPoint(x: c.x, y: 10))
            line(NSPoint(x: c.x, y: 16), NSPoint(x: c.x, y: 23))
            line(NSPoint(x: 3, y: c.y), NSPoint(x: 10, y: c.y))
            line(NSPoint(x: 16, y: c.y), NSPoint(x: 23, y: c.y))
            // the badge at the upper left
            let badge = NSRect(x: 0.5, y: 0.5, width: 9, height: 9)
            let disc = NSBezierPath(ovalIn: badge)
            NSColor.white.setFill(); disc.fill()
            NSColor.black.withAlphaComponent(0.8).setStroke(); disc.lineWidth = 1; disc.stroke()
            let m = NSPoint(x: badge.midX, y: badge.midY)
            let sign = NSBezierPath()
            sign.move(to: NSPoint(x: m.x - 2.5, y: m.y)); sign.line(to: NSPoint(x: m.x + 2.5, y: m.y))
            if plus { sign.move(to: NSPoint(x: m.x, y: m.y - 2.5)); sign.line(to: NSPoint(x: m.x, y: m.y + 2.5)) }
            sign.lineWidth = 1.4
            NSColor.black.setStroke(); sign.stroke()
            return true
        }
        return NSCursor(image: img, hotSpot: NSPoint(x: 13, y: 13))
    }
}


/// A small menu button drawn in the secondary text colour, like the text and symbols around it. The
/// borderless pop-up style of macOS draws its icon black until the window is clicked once (and dark in
/// dark mode), so the button is drawn here instead.
struct QuietMenu: ViewModifier {
    @Environment(\.isEnabled) private var enabled
    @State private var hover = false
    func body(content: Content) -> some View {
        content
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .foregroundStyle(hover && enabled ? Color.primary : Color.secondary)
            .opacity(enabled ? 1 : 0.45)
            .padding(.horizontal, 3).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(hover && enabled ? 0.08 : 0)))
            .contentShape(Rectangle())
            .onHover { hover = $0 }
            .fixedSize()
    }
}

extension View {
    func quietMenu() -> some View { modifier(QuietMenu()) }
}
