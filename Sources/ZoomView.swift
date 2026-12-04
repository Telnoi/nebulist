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

/// Image layer inside the scroll view. Dragging with the left mouse button pans the view.
final class PanImageView: NSView {
    private var dragStart: NSPoint = .zero
    private var originStart: NSPoint = .zero

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.contentsGravity = .resize
        layer?.magnificationFilter = .nearest     // sharp pixels when enlarged
        layer?.minificationFilter = .trilinear    // smooth when reduced
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func setImage(_ image: CGImage) {
        layer?.contents = image
        setFrameSize(NSSize(width: image.width, height: image.height))
    }

    override func resetCursorRects() {
        addCursorRect(visibleRect, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        guard let clip = enclosingScrollView?.contentView else { return }
        dragStart = event.locationInWindow
        originStart = clip.bounds.origin
        NSCursor.closedHand.push()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let sv = enclosingScrollView else { return }
        let clip = sv.contentView
        let p = event.locationInWindow
        let mag = max(0.0001, sv.magnification)
        let proposed = NSPoint(x: originStart.x - (p.x - dragStart.x) / mag,
                               y: originStart.y + (p.y - dragStart.y) / mag)
        let r = clip.constrainBoundsRect(NSRect(origin: proposed, size: clip.bounds.size))
        clip.scroll(to: r.origin)
        sv.reflectScrolledClipView(clip)
    }

    override func mouseUp(with event: NSEvent) {
        NSCursor.pop()
    }
}

/// Scroll view that also zooms with ⌘/⌥ + scroll wheel, around the mouse pointer.
final class ZoomScrollView: NSScrollView {
    var onMagnificationChange: ((CGFloat) -> Void)?

    override func scrollWheel(with event: NSEvent) {
        let mods = event.modifierFlags
        guard mods.contains(.command) || mods.contains(.option), let doc = documentView else {
            super.scrollWheel(with: event)
            return
        }
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.01 : event.scrollingDeltaY * 0.1
        guard delta != 0 else { return }
        let newMag = min(maxMagnification, max(minMagnification, magnification * exp(delta)))
        let point = doc.convert(event.locationInWindow, from: nil)
        setMagnification(newMag, centeredAt: point)
        onMagnificationChange?(newMag)
    }
}

/// Scrollable, zoomable image (pinch, buttons, scroll wheel, left-drag to pan).
/// `magnification` 1.0 = 100 % (one image pixel per point).
struct ZoomableImage: NSViewRepresentable {
    let image: CGImage
    @Binding var magnification: CGFloat
    /// Shared view centre as a fraction of the image (0…1). When set, all views using it scroll together.
    var center: Binding<CGPoint>? = nil

    static let minZoom: CGFloat = 1.0 / 16
    static let maxZoom: CGFloat = 16

    final class Coordinator: NSObject {
        var parent: ZoomableImage
        weak var scrollView: NSScrollView?
        var lastImage: CGImage?
        /// True while this view scrolls itself to the shared centre (so it doesn't echo the change back).
        var applying = false
        /// True during a trackpad pinch.
        var magnifying = false
        /// False until the view has been scrolled to its starting place (its first layout would otherwise
        /// report the top-left corner as the shared position).
        var ready = false
        /// Zoom levels and positions this view reported itself. The reports reach SwiftUI a moment later,
        /// so after a pinch the older ones arrive when the view has moved on; following them would make
        /// the image jump back. Only changes from elsewhere (buttons, the other view) are followed.
        var sentMags: [CGFloat] = []
        var sentCenters: [CGPoint] = []

        func isEcho(_ m: CGFloat) -> Bool { sentMags.contains { abs($0 - m) < 1e-6 } }
        func isEcho(_ c: CGPoint) -> Bool { sentCenters.contains { abs($0.x - c.x) < 1e-6 && abs($0.y - c.y) < 1e-6 } }

        init(_ parent: ZoomableImage) { self.parent = parent }

        @objc func magnifyStarted(_ note: Notification) { magnifying = true }

        @objc func magnified(_ note: Notification) {
            magnifying = false
            guard let sv = scrollView else { return }
            report(sv.magnification)
        }

        func report(_ m: CGFloat) {
            if abs(parent.magnification - m) > 0.0005 {
                sentMags.append(m)
                if sentMags.count > 60 { sentMags.removeFirst(sentMags.count - 60) }
                DispatchQueue.main.async { self.parent.magnification = m }
            }
        }

        @objc func scrolled(_ note: Notification) {
            guard ready, !applying, let sv = scrollView else { return }
            // Keep the zoom level in step while pinching, so a redraw never resets it.
            report(sv.magnification)
            guard let binding = parent.center,
                  let c = ZoomableImage.currentCenter(sv) else { return }
            let old = binding.wrappedValue
            if abs(old.x - c.x) > 0.0005 || abs(old.y - c.y) > 0.0005 {
                sentCenters.append(c)
                if sentCenters.count > 60 { sentCenters.removeFirst(sentCenters.count - 60) }
                DispatchQueue.main.async { binding.wrappedValue = c }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> ZoomScrollView {
        let sv = ZoomScrollView()
        sv.hasHorizontalScroller = true
        sv.hasVerticalScroller = true
        sv.autohidesScrollers = true
        sv.allowsMagnification = true
        sv.minMagnification = Self.minZoom
        sv.maxMagnification = Self.maxZoom
        sv.drawsBackground = true
        sv.backgroundColor = .underPageBackgroundColor
        let doc = PanImageView(frame: .zero)
        doc.setImage(image)
        sv.documentView = doc
        sv.magnification = magnification
        context.coordinator.scrollView = sv
        context.coordinator.lastImage = image
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.magnified(_:)),
                                               name: NSScrollView.didEndLiveMagnifyNotification, object: sv)
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.magnifyStarted(_:)),
                                               name: NSScrollView.willStartLiveMagnifyNotification, object: sv)
        let coord = context.coordinator
        sv.onMagnificationChange = { m in coord.report(m) }
        sv.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.scrolled(_:)),
                                               name: NSView.boundsDidChangeNotification, object: sv.contentView)
        // Start at the shared position, or centered.
        let coordinator = context.coordinator
        let start = center?.wrappedValue
        // hidden until it is scrolled to its place, so it never shows the top-left corner first
        sv.alphaValue = 0
        DispatchQueue.main.async {
            if let start { Self.scroll(sv, to: start, coordinator: coordinator) } else { Self.center(sv) }
            coordinator.ready = true
            sv.alphaValue = 1
        }
        return sv
    }

    func updateNSView(_ sv: ZoomScrollView, context: Context) {
        context.coordinator.parent = self
        if let doc = sv.documentView as? PanImageView, context.coordinator.lastImage !== image {
            let sizeChanged = context.coordinator.lastImage.map { $0.width != image.width || $0.height != image.height } ?? true
            doc.setImage(image)
            context.coordinator.lastImage = image
            if sizeChanged { DispatchQueue.main.async { Self.center(sv) } }
        }
        let co = context.coordinator
        if co.ready, !co.magnifying, abs(sv.magnification - magnification) > 0.0005, !co.isEcho(magnification) {
            let clip = sv.contentView
            let mid = NSPoint(x: clip.bounds.midX, y: clip.bounds.midY)
            context.coordinator.applying = center != nil
            sv.setMagnification(magnification, centeredAt: mid)
            context.coordinator.applying = false
        }
        // Follow the shared position when another view moved.
        if co.ready, !co.magnifying, let target = center?.wrappedValue, !co.isEcho(target), let now = Self.currentCenter(sv),
           abs(now.x - target.x) > 0.001 || abs(now.y - target.y) > 0.001 {
            Self.scroll(sv, to: target, coordinator: context.coordinator)
        }
    }

    /// Centre of the visible area as a fraction of the image.
    static func currentCenter(_ sv: NSScrollView) -> CGPoint? {
        guard let doc = sv.documentView, doc.frame.width > 0, doc.frame.height > 0 else { return nil }
        let b = sv.contentView.bounds
        return CGPoint(x: b.midX / doc.frame.width, y: b.midY / doc.frame.height)
    }

    static func scroll(_ sv: NSScrollView, to c: CGPoint, coordinator: Coordinator) {
        guard let doc = sv.documentView else { return }
        let clip = sv.contentView
        let origin = NSPoint(x: c.x * doc.frame.width - clip.bounds.width / 2,
                             y: c.y * doc.frame.height - clip.bounds.height / 2)
        let r = clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size))
        coordinator.applying = true
        clip.scroll(to: r.origin)
        sv.reflectScrolledClipView(clip)
        coordinator.applying = false
    }

    static func dismantleNSView(_ sv: ZoomScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }

    private static func center(_ sv: NSScrollView) {
        guard let doc = sv.documentView else { return }
        let clip = sv.contentView
        let x = max(0, (doc.frame.width - clip.bounds.width) / 2)
        let y = max(0, (doc.frame.height - clip.bounds.height) / 2)
        clip.scroll(to: NSPoint(x: x, y: y))
        sv.reflectScrolledClipView(clip)
    }
}
