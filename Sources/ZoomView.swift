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

/// A mouse event on a zoomable image, in image proportions (0…1 from the top left; outside the image
/// the values run past that range).
struct ZoomMouse {
    enum Phase { case down, drag, up, click, secondary }
    let phase: Phase
    let point: CGPoint
    /// The pointer moved more than a few points since the button went down.
    let moved: Bool
    let option: Bool
    /// Screen points per unit of image (image size × zoom), for hit tests in screen terms.
    let pointsPerUnit: CGSize
}

/// Lets a tool use the mouse on a zoomable image. `handler` answers `.down` with true to take the
/// drag (drawing, moving a marker); false leaves it to panning, and a click without moving then
/// arrives as `.click`. Pinch and scroll-wheel zoom keep working either way.
struct ZoomInput {
    var cursor: NSCursor = .crosshair
    var handler: (ZoomMouse) -> Bool
}

/// Draws on top of the zoomable image, in step with zoom and scrolling. The closure gets the rect the
/// whole image occupies (view points, top-left origin) and draws with the current graphics context.
final class ZoomOverlayView: NSView {
    var drawer: ((CGRect) -> Void)?
    weak var doc: NSView?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let drawer, let doc else { return }
        let r = convert(doc.bounds, from: doc)
        NSGraphicsContext.current?.saveGraphicsState()
        NSBezierPath(rect: bounds).setClip()
        drawer(r)
        NSGraphicsContext.current?.restoreGraphicsState()
    }
}

/// Image layer inside the scroll view. Dragging with the left mouse button pans the view, unless a
/// tool takes the mouse (`input`).
final class PanImageView: NSView {
    private var dragStart: NSPoint = .zero
    private var originStart: NSPoint = .zero
    var input: ZoomInput? {
        didSet { window?.invalidateCursorRects(for: self) }
    }
    /// The tool took this drag (no panning).
    private var captured = false
    private var panning = false
    private var moved = false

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
        addCursorRect(visibleRect, cursor: input?.cursor ?? .openHand)
    }

    private func mouse(_ phase: ZoomMouse.Phase, _ event: NSEvent) -> Bool {
        guard let input, bounds.width > 0, bounds.height > 0 else { return false }
        let p = convert(event.locationInWindow, from: nil)
        let mag = enclosingScrollView?.magnification ?? 1
        return input.handler(ZoomMouse(phase: phase, point: CGPoint(x: p.x / bounds.width, y: p.y / bounds.height),
                                       moved: moved, option: event.modifierFlags.contains(.option),
                                       pointsPerUnit: CGSize(width: bounds.width * mag, height: bounds.height * mag)))
    }

    override func mouseDown(with event: NSEvent) {
        guard let clip = enclosingScrollView?.contentView else { return }
        dragStart = event.locationInWindow
        originStart = clip.bounds.origin
        moved = false
        captured = mouse(.down, event)
        panning = !captured
        if panning { NSCursor.closedHand.push() }
    }

    override func rightMouseDown(with event: NSEvent) {
        moved = false
        if !mouse(.secondary, event) { super.rightMouseDown(with: event) }
    }

    override func mouseDragged(with event: NSEvent) {
        let d = hypot(event.locationInWindow.x - dragStart.x, event.locationInWindow.y - dragStart.y)
        if d >= 3 { moved = true }
        if captured {
            _ = mouse(.drag, event)
            return
        }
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
        if captured {
            _ = mouse(.up, event)
            captured = false
            return
        }
        if panning { NSCursor.pop() }
        panning = false
        if !moved { _ = mouse(.click, event) }
    }
}

/// Keeps an image that is smaller than the view in the middle of it (instead of in a corner, with
/// an empty band beside it).
final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var r = super.constrainBoundsRect(proposedBounds)
        guard let doc = documentView else { return r }
        let f = doc.frame
        if r.width > f.width { r.origin.x = (f.width - r.width) / 2 }
        if r.height > f.height { r.origin.y = (f.height - r.height) / 2 }
        return r
    }
}

/// The image views' own scroll bars: slim bars drawn over the image (they take no room, so the image
/// never jumps when they appear), with no track behind them, shown whenever the image is larger than
/// the view in that direction and never fading out. Drag a bar to scroll; elsewhere the mouse goes
/// to the image as before.
final class ScrollIndicatorView: NSView {
    weak var scrollView: NSScrollView?
    private let thickness: CGFloat = 7
    private let inset: CGFloat = 3
    private var dragAxis: Int?          // 0 horizontal, 1 vertical
    private var dragStart: NSPoint = .zero
    private var originStart: NSPoint = .zero

    override var isFlipped: Bool { true }

    /// The two bars (nil where the whole image fits) and the length of their tracks.
    private func knobs() -> (h: NSRect?, v: NSRect?, hTrack: CGFloat, vTrack: CGFloat) {
        guard let sv = scrollView, let doc = sv.documentView else { return (nil, nil, 0, 0) }
        let b = sv.contentView.bounds, f = doc.frame
        let showH = f.width > b.width + 0.5, showV = f.height > b.height + 0.5
        let W = bounds.width, H = bounds.height
        let hTrack = W - 2 * inset - (showV ? thickness + inset : 0)
        let vTrack = H - 2 * inset - (showH ? thickness + inset : 0)
        var h: NSRect? = nil, v: NSRect? = nil
        if showH, hTrack > 20 {
            let len = max(28, hTrack * b.width / f.width)
            let frac = max(0, min(1, b.minX / max(1, f.width - b.width)))
            h = NSRect(x: inset + (hTrack - len) * frac, y: H - inset - thickness, width: len, height: thickness)
        }
        if showV, vTrack > 20 {
            let len = max(28, vTrack * b.height / f.height)
            let frac = max(0, min(1, b.minY / max(1, f.height - b.height)))
            v = NSRect(x: W - inset - thickness, y: inset + (vTrack - len) * frac, width: thickness, height: len)
        }
        return (h, v, hTrack, vTrack)
    }

    override func draw(_ dirtyRect: NSRect) {
        let k = knobs()
        for (i, r) in [k.h, k.v].enumerated() {
            guard let r else { continue }
            let path = NSBezierPath(roundedRect: r, xRadius: thickness / 2, yRadius: thickness / 2)
            NSColor(white: 1, alpha: dragAxis == i ? 0.75 : 0.5).setFill()
            path.fill()
            NSColor(white: 0, alpha: 0.35).setStroke()
            path.lineWidth = 1
            path.stroke()
        }
    }

    /// Only the bars take the mouse (a little wider than drawn, so they are easy to hit).
    override func hitTest(_ point: NSPoint) -> NSView? {
        let p = convert(point, from: superview)
        let k = knobs()
        for r in [k.h, k.v] {
            if let r, r.insetBy(dx: -4, dy: -4).contains(p) { return self }
        }
        return nil
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let k = knobs()
        if let h = k.h, h.insetBy(dx: -4, dy: -4).contains(p) { dragAxis = 0 }
        else if let v = k.v, v.insetBy(dx: -4, dy: -4).contains(p) { dragAxis = 1 }
        else { dragAxis = nil }
        dragStart = event.locationInWindow
        originStart = scrollView?.contentView.bounds.origin ?? .zero
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let axis = dragAxis, let sv = scrollView, let doc = sv.documentView else { return }
        let clip = sv.contentView
        let b = clip.bounds, f = doc.frame
        let k = knobs()
        var origin = originStart
        if axis == 0, let h = k.h {
            let free = max(1, k.hTrack - h.width)
            origin.x = originStart.x + (event.locationInWindow.x - dragStart.x) / free * (f.width - b.width)
        } else if axis == 1, let v = k.v {
            let free = max(1, k.vTrack - v.height)
            // window y grows upwards, the image downwards
            origin.y = originStart.y - (event.locationInWindow.y - dragStart.y) / free * (f.height - b.height)
        }
        let r = clip.constrainBoundsRect(NSRect(origin: origin, size: b.size))
        clip.scroll(to: r.origin)
        sv.reflectScrolledClipView(clip)
    }

    override func mouseUp(with event: NSEvent) {
        dragAxis = nil
        needsDisplay = true
    }
}

/// Scroll view that also zooms with ⌘/⌥ + scroll wheel, around the mouse pointer.
final class ZoomScrollView: NSScrollView {
    var onMagnificationChange: ((CGFloat) -> Void)?
    /// Drawn above the image, outside the magnified content, so lines stay sharp at any zoom.
    let overlayView = ZoomOverlayView()
    /// The scroll bars (see `ScrollIndicatorView`).
    let indicatorView = ScrollIndicatorView()

    /// The scroll bars float over the image instead of taking room from it: with room-taking scroll
    /// bars the visible area shrinks the moment they appear (zooming in from Fit), and the image jumps.
    /// AppKit resets the style when the system setting changes (this app asks for "always show"),
    /// so it is kept at overlay here.
    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }

    override func tile() {
        super.tile()
        overlayView.frame = contentView.frame
        indicatorView.frame = contentView.frame
        indicatorView.needsDisplay = true
    }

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
    /// Drawing on top of the image (selection outline, sample boxes), following zoom and scrolling.
    var overlay: ((CGRect) -> Void)? = nil
    /// A tool's use of the mouse (see `ZoomInput`).
    var input: ZoomInput? = nil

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
            (scrollView as? ZoomScrollView)?.overlayView.needsDisplay = true
            (scrollView as? ZoomScrollView)?.indicatorView.needsDisplay = true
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
        sv.contentView = CenteringClipView()
        // the system scroll bars are replaced by our own (always visible, no track, take no room)
        sv.hasHorizontalScroller = false
        sv.hasVerticalScroller = false
        sv.scrollerStyle = .overlay
        sv.allowsMagnification = true
        sv.minMagnification = Self.minZoom
        sv.maxMagnification = Self.maxZoom
        // transparent: the preview's own background shows through, the same colour as in Fit
        // (the scroll view's own fill of the same named colour came out darker)
        sv.drawsBackground = false
        sv.contentView.drawsBackground = false
        let doc = PanImageView(frame: .zero)
        doc.setImage(image)
        doc.input = input
        sv.documentView = doc
        sv.overlayView.doc = doc
        sv.overlayView.drawer = overlay
        sv.overlayView.isHidden = overlay == nil
        sv.addSubview(sv.overlayView, positioned: .above, relativeTo: sv.contentView)
        sv.indicatorView.scrollView = sv
        sv.addSubview(sv.indicatorView, positioned: .above, relativeTo: sv.overlayView)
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
        // Wait until the view has its real size (placing it while it is still zero-sized put the image
        // off-centre, and the first layout then moved it: a visible jump).
        func place(_ tries: Int) {
            let clip = sv.contentView.bounds.size
            if (clip.width < 2 || clip.height < 2) && tries < 20 {
                DispatchQueue.main.async { place(tries + 1) }
                return
            }
            if let start { Self.scroll(sv, to: start, coordinator: coordinator) } else { Self.center(sv) }
            coordinator.ready = true
            sv.alphaValue = 1
        }
        DispatchQueue.main.async { place(0) }
        return sv
    }

    func updateNSView(_ sv: ZoomScrollView, context: Context) {
        context.coordinator.parent = self
        (sv.documentView as? PanImageView)?.input = input
        sv.overlayView.drawer = overlay
        sv.overlayView.isHidden = overlay == nil
        sv.overlayView.needsDisplay = true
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
        let x = (doc.frame.width - clip.bounds.width) / 2
        let y = (doc.frame.height - clip.bounds.height) / 2
        let r = clip.constrainBoundsRect(NSRect(origin: NSPoint(x: x, y: y), size: clip.bounds.size))
        clip.scroll(to: r.origin)
        sv.reflectScrolledClipView(clip)
    }
}
