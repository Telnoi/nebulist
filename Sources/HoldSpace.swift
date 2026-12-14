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

/// Hold the space bar to see "before"; let go to return to "after".
/// Works only in the window that holds the view, and not while typing text (number fields are fine).
struct HoldSpaceModifier: ViewModifier {
    let enabled: Bool
    let onChange: (Bool) -> Void

    func body(content: Content) -> some View {
        content.background(HoldSpaceMonitor(enabled: enabled, onChange: onChange).frame(width: 0, height: 0))
    }
}

extension View {
    /// Calls `onChange(true)` when the space bar goes down and `onChange(false)` when it is released.
    func holdSpace(enabled: Bool = true, _ onChange: @escaping (Bool) -> Void) -> some View {
        modifier(HoldSpaceModifier(enabled: enabled, onChange: onChange))
    }
}

private struct HoldSpaceMonitor: NSViewRepresentable {
    let enabled: Bool
    let onChange: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.view = view
        context.coordinator.install()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.enabled = enabled
        context.coordinator.onChange = onChange
        if !enabled && context.coordinator.down {
            context.coordinator.down = false
            onChange(false)
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.remove()
    }

    final class Coordinator {
        weak var view: NSView?
        var enabled = true
        var onChange: (Bool) -> Void = { _ in }
        var down = false
        private var monitor: Any?

        func install() {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }

        func remove() {
            if let m = monitor { NSEvent.removeMonitor(m) }
            monitor = nil
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard event.keyCode == 49,                                    // space bar
                  event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
                  let window = view?.window, event.window === window else { return event }
            // Typing a space in a text field stays a space, except in number fields (a space means
            // nothing there; tool windows put the cursor in their first number field on opening).
            if let text = window.firstResponder as? NSTextView,
               text.string.contains(where: { $0.isLetter }) { return event }
            if event.type == .keyUp {
                if down {
                    down = false
                    onChange(false)
                    return nil
                }
                return event
            }
            guard enabled else { return event }
            if !down {
                down = true
                onChange(true)
            }
            return nil   // also swallow key repeats, so a focused button is not pressed
        }
    }
}

// MARK: - A single key (no modifier) in the view's window, e.g. M for Show mask

extension View {
    /// Calls `action` when `key` is pressed in this view's window (not while typing text; number fields
    /// are fine, as for the space bar).
    func onKey(_ key: Character, enabled: Bool = true, _ action: @escaping () -> Void) -> some View {
        background(KeyMonitor(key: key, enabled: enabled, action: action).frame(width: 0, height: 0))
    }
}

private struct KeyMonitor: NSViewRepresentable {
    let key: Character
    let enabled: Bool
    let action: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        let c = context.coordinator
        c.view = v
        c.key = key; c.enabled = enabled; c.action = action
        c.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak c] e in
            guard let c, c.enabled, let w = c.view?.window, e.window === w,
                  e.modifierFlags.intersection([.command, .option, .control]).isEmpty,
                  let ch = e.charactersIgnoringModifiers?.lowercased().first, ch == Character(c.key.lowercased()) else { return e }
            // typing in a text field stays typing
            if let text = w.firstResponder as? NSTextView, text.string.contains(where: { $0.isLetter }) { return e }
            if !e.isARepeat { c.action() }
            return nil
        }
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.key = key
        context.coordinator.enabled = enabled
        context.coordinator.action = action
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let m = coordinator.monitor { NSEvent.removeMonitor(m) }
    }

    final class Coordinator {
        weak var view: NSView?
        var key: Character = "m"
        var enabled = true
        var action: () -> Void = {}
        var monitor: Any?
    }
}

// MARK: - ⌘ / ⌥ + scroll over a view (for fitted images that are not yet in a zoomable view)

extension View {
    /// Calls `action` for scroll over this view, with ⌘ or ⌥ by default.
    func onZoomScroll(requireModifier: Bool = true, allowPinch: Bool = false, where acceptsPoint: @escaping (CGPoint) -> Bool = { _ in true },
                      _ action: @escaping (CGFloat) -> Void) -> some View {
        background(ZoomScrollMonitor(requireModifier: requireModifier, allowPinch: allowPinch, acceptsPoint: acceptsPoint, action: action)
            .frame(maxWidth: .infinity, maxHeight: .infinity))
    }
}

private struct ZoomScrollMonitor: NSViewRepresentable {
    let requireModifier: Bool
    let allowPinch: Bool
    let acceptsPoint: (CGPoint) -> Bool
    let action: (CGFloat) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        context.coordinator.view = v
        context.coordinator.acceptsPoint = acceptsPoint
        context.coordinator.action = action
        context.coordinator.requireModifier = requireModifier
        context.coordinator.allowPinch = allowPinch
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak coord = context.coordinator] e in
            guard let coord, let v = coord.view, let w = v.window, e.window === w,
                  !coord.requireModifier || e.modifierFlags.contains(.command) || e.modifierFlags.contains(.option) else { return e }
            guard e.type != .magnify || coord.allowPinch else { return e }
            let p = v.convert(e.locationInWindow, from: nil)
            let point = CGPoint(x: p.x - v.bounds.minX, y: v.isFlipped ? p.y - v.bounds.minY : v.bounds.maxY - p.y)
            guard v.bounds.contains(p), coord.acceptsPoint(point) else { return e }
            if e.type == .magnify {
                coord.action(max(0.1, 1 + e.magnification))
                return nil
            }
            let delta = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY * 0.01 : e.scrollingDeltaY * 0.1
            guard delta != 0 else { return nil }
            coord.action(exp(delta))
            return nil
        }
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.acceptsPoint = acceptsPoint
        context.coordinator.action = action
        context.coordinator.requireModifier = requireModifier
        context.coordinator.allowPinch = allowPinch
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let m = coordinator.monitor { NSEvent.removeMonitor(m) }
    }

    final class Coordinator {
        weak var view: NSView?
        var action: (CGFloat) -> Void = { _ in }
        var acceptsPoint: (CGPoint) -> Bool = { _ in true }
        var monitor: Any?
        var requireModifier = true
        var allowPinch = false
    }
}
