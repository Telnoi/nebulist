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
    /// Where the pointer is over the image while no button is pressed (0…1), nil when it leaves.
    var hover: ((CGPoint?) -> Void)? = nil
    var redrawOverlayOnDrag = false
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

    /// Shows `image`, at `size` (the full image's pixels) when it is a smaller quick copy: the layer
    /// scales it up, so the view keeps its size and place.
    func setImage(_ image: CGImage?, size: CGSize? = nil) {
        // nil: the picture is drawn above by the graphics chip; this view only gives the size and the mouse
        layer?.contents = image
        let s = size ?? CGSize(width: image?.width ?? 0, height: image?.height ?? 0)
        if frame.size != s { setFrameSize(s) }
    }

    override func resetCursorRects() {
        addCursorRect(visibleRect, cursor: input?.cursor ?? .openHand)
    }

    private var hoverArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let a = hoverArea { removeTrackingArea(a) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(a)
        hoverArea = a
    }

    override func mouseMoved(with event: NSEvent) {
        guard let hover = input?.hover, bounds.width > 0, bounds.height > 0 else { return }
        let p = convert(event.locationInWindow, from: nil)
        hover(CGPoint(x: p.x / bounds.width, y: p.y / bounds.height))
    }

    override func mouseExited(with event: NSEvent) {
        input?.hover?(nil)
    }

    private func mouse(_ phase: ZoomMouse.Phase, _ event: NSEvent) -> Bool {
        guard let input, bounds.width > 0, bounds.height > 0 else { return false }
        let p = convert(event.locationInWindow, from: nil)
        let mag = enclosingScrollView?.magnification ?? 1
        let handled = input.handler(ZoomMouse(phase: phase, point: CGPoint(x: p.x / bounds.width, y: p.y / bounds.height),
                                              moved: moved, option: event.modifierFlags.contains(.option),
                                              pointsPerUnit: CGSize(width: bounds.width * mag, height: bounds.height * mag)))
        if handled && input.redrawOverlayOnDrag {
            (enclosingScrollView as? ZoomScrollView)?.overlayView.needsDisplay = true
        }
        return handled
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
/// an empty band beside it), and one that is larger flush with the view's edges, except where a zoom
/// needs it elsewhere: zooming keeps the point under the pointer where it is, so near an edge the image
/// may move past its usual place (up to half the view). That offset is then kept, and only shrinks as
/// the image is panned back; it never jumps back on its own.
final class CenteringClipView: NSClipView {
    /// While zooming (or placing the view where another one is): any place within the limit.
    var free = false
    /// How far the view is past its usual place now, per side (document points).
    private var slackX: (neg: CGFloat, pos: CGFloat) = (0, 0)
    private var slackY: (neg: CGFloat, pos: CGFloat) = (0, 0)

    /// The usual place: centred where the image is smaller than the view, within the image elsewhere.
    private func standard(_ proposed: NSRect) -> NSRect {
        var r = super.constrainBoundsRect(proposed)
        guard let doc = documentView else { return r }
        let f = doc.frame
        if r.width > f.width { r.origin.x = (f.width - r.width) / 2 }
        if r.height > f.height { r.origin.y = (f.height - r.height) / 2 }
        return r
    }

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var r = standard(proposedBounds)
        let limit = free ? max(proposedBounds.width, proposedBounds.height) * 0.5 : 0
        let dx = proposedBounds.origin.x - r.origin.x, dy = proposedBounds.origin.y - r.origin.y
        r.origin.x += dx < 0 ? -min(-dx, max(limit, slackX.neg)) : min(dx, max(limit, slackX.pos))
        r.origin.y += dy < 0 ? -min(-dy, max(limit, slackY.neg)) : min(dy, max(limit, slackY.pos))
        return r
    }

    /// Zooming out: the offset past the usual place fades (multiplied by `f` < 1), so the image glides
    /// back to the middle or the edges instead of staying in a corner.
    func shrinkSlack(_ f: CGFloat) {
        let k = max(0, min(1, f))
        slackX = (slackX.neg * k, slackX.pos * k)
        slackY = (slackY.neg * k, slackY.pos * k)
    }

    override func setBoundsOrigin(_ newOrigin: NSPoint) {
        super.setBoundsOrigin(newOrigin)
        // the offset in use now is all that may stay (so panning back can only shrink it)
        let s = standard(bounds)
        let dx = bounds.origin.x - s.origin.x, dy = bounds.origin.y - s.origin.y
        slackX = (dx < 0 ? -dx : 0, dx > 0 ? dx : 0)
        slackY = (dy < 0 ? -dy : 0, dy > 0 ? dy : 0)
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
    /// True inside one zoom step: AppKit changes the zoom and then the position, and reports a scroll in
    /// between; that half-way position must not reach the linked view (it jumped there and back).
    private(set) var inZoomStep = false
    /// Drawn above the image, outside the magnified content, so lines stay sharp at any zoom.
    let overlayView = ZoomOverlayView()
    /// The scroll bars (see `ScrollIndicatorView`).
    let indicatorView = ScrollIndicatorView()
    /// The picture, drawn by the graphics chip over the visible area (when a `DisplayFrame` is shown).
    let displayView = DisplayLayerView()
    /// Fit: the whole image in the view, kept so when the view changes size. Zooming in leaves it,
    /// zooming out stops at it (and returns to it).
    var fitMode = false
    var onFitChange: ((Bool) -> Void)?
    private var fitting = false

    /// The zoom at which the whole image fits the view.
    var fitMagnification: CGFloat? {
        guard let doc = documentView, doc.frame.width > 0, doc.frame.height > 0,
              contentView.frame.width > 1, contentView.frame.height > 1 else { return nil }
        let m = min(contentView.frame.width / doc.frame.width, contentView.frame.height / doc.frame.height)
        return min(maxMagnification, max(minMagnification, m))
    }

    /// The whole image, in the middle of the view.
    func applyFit() {
        guard let m = fitMagnification, let doc = documentView else { return }
        let clip = contentView as? CenteringClipView
        clip?.shrinkSlack(0)
        inZoomStep = true
        if abs(magnification - m) > 1e-6 { magnification = m }
        let b = contentView.bounds
        let r = contentView.constrainBoundsRect(NSRect(x: (doc.frame.width - b.width) / 2, y: (doc.frame.height - b.height) / 2,
                                                       width: b.width, height: b.height))
        contentView.scroll(to: r.origin)
        reflectScrolledClipView(contentView)
        inZoomStep = false
        onMagnificationChange?(magnification)
    }

    /// A zoom step from the pointer: leaves Fit when zooming in, ends in Fit when zooming out past it.
    private func zoomStep(to wanted: CGFloat, at point: NSPoint) {
        var newMag = min(maxMagnification, max(minMagnification, wanted))
        let fit = fitMagnification
        if let fit, newMag <= fit * 1.0005 {
            newMag = fit
            if !fitMode {
                fitMode = true
                onFitChange?(true)
            }
            applyFit()
            return
        }
        if fitMode {
            fitMode = false
            onFitChange?(false)
        }
        let clip = contentView as? CenteringClipView
        if newMag >= magnification { clip?.free = true } else { clip?.shrinkSlack(pow(newMag / magnification, 6)) }
        inZoomStep = true
        setMagnification(newMag, centeredAt: point)
        inZoomStep = false
        clip?.free = false
        onMagnificationChange?(newMag)
    }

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
        if displayView.frame != contentView.frame { displayView.frame = contentView.frame }
        if fitMode && !fitting {
            fitting = true
            applyFit()
            fitting = false
        }
        displayView.setNeedsDraw()
    }

    /// Pinch: zoomed step by step around the point under the pointer now. AppKit's own pinch keeps the
    /// point where the pinch began under the fingers; while the image is smaller than the view it is kept
    /// in the middle instead, so that point drifts away, and the moment the image outgrows the view (the
    /// scroll bars appear) AppKit pulled it back: a jump.
    override func magnify(with event: NSEvent) {
        guard let doc = documentView else { super.magnify(with: event); return }
        if event.phase.contains(.began) {
            NotificationCenter.default.post(name: NSScrollView.willStartLiveMagnifyNotification, object: self)
        }
        if event.magnification != 0 {
            // zooming in: the point under the pointer stays there, also near an edge (the image may move
            // past it); zooming out: any such offset fades, so the image goes back to its usual place
            zoomStep(to: magnification * (1 + event.magnification), at: doc.convert(event.locationInWindow, from: nil))
        }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            NotificationCenter.default.post(name: NSScrollView.didEndLiveMagnifyNotification, object: self)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let mods = event.modifierFlags
        guard mods.contains(.command) || mods.contains(.option), let doc = documentView else {
            super.scrollWheel(with: event)
            return
        }
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.01 : event.scrollingDeltaY * 0.1
        guard delta != 0 else { return }
        zoomStep(to: magnification * exp(delta), at: doc.convert(event.locationInWindow, from: nil))
    }
}

/// Scrollable, zoomable image (pinch, buttons, scroll wheel, left-drag to pan).
/// `magnification` 1.0 = 100 % (one image pixel per point).
struct ZoomableImage: NSViewRepresentable {
    /// A picture drawn as it is (Processing, Star composer); the main preview passes `frame` instead.
    let image: CGImage?
    @Binding var magnification: CGFloat
    /// Shared view centre as a fraction of the image (0…1). When set, all views using it scroll together.
    var center: Binding<CGPoint>? = nil
    /// Drawing on top of the image (selection outline, sample boxes), following zoom and scrolling.
    var overlay: ((CGRect) -> Void)? = nil
    /// A tool's use of the mouse (see `ZoomInput`).
    var input: ZoomInput? = nil
    /// When the image is swapped for one of another size (a smaller or larger preview copy), keep the
    /// place on screen: the same part stays in the middle, at the zoom the binding gives for the new
    /// image (the caller converts it so the picture keeps its size), instead of re-centring.
    var keepsPlace = false
    /// The size the image stands for, when it is a smaller quick copy of a larger one (nil: its own).
    var logicalSize: CGSize? = nil
    /// The image and its curves, drawn by the graphics chip (only the visible part, at screen resolution).
    var frame: DisplayFrame? = nil
    /// Fit: the whole image in the view; zooming in leaves it, zooming out ends in it.
    var fit: Binding<Bool>? = nil
    var channel: ChannelView = .rgb
    var clipping = false

    /// What is shown, for noticing a new image, and its pixel size.
    private var content: AnyObject? {
        if let f = frame { return f }
        return image
    }
    private var pixelSize: CGSize {
        if let f = frame { return CGSize(width: f.width, height: f.height) }
        if let i = image { return CGSize(width: i.width, height: i.height) }
        return .zero
    }

    /// Puts the picture into the view: by the graphics chip, or as a plain image where it can't draw.
    private func show(in sv: ZoomScrollView, doc: PanImageView, co: Coordinator) {
        let size = logicalSize ?? pixelSize
        // a finished picture goes to the graphics chip too (once per picture)
        if frame == nil, let img = image, DisplayGPU.available {
            if co.pictureFrame?.picture !== img { co.pictureFrame = DisplayFrame(picture: img) }
            doc.setImage(nil, size: size)
            sv.displayView.isHidden = false
            sv.displayView.frameShown = co.pictureFrame
            return
        }
        if let f = frame {
            if DisplayGPU.available {
                doc.setImage(nil, size: size)
                sv.displayView.isHidden = false
                sv.displayView.frameShown = f
            } else {
                doc.setImage(f.cgImage(channel: channel, clipping: clipping), size: size)
                sv.displayView.isHidden = true
            }
        } else {
            doc.setImage(image, size: size)
            sv.displayView.frameShown = nil
            sv.displayView.isHidden = true
        }
    }

    static let minZoom: CGFloat = 1.0 / 16
    static let maxZoom: CGFloat = 16

    final class Coordinator: NSObject {
        var parent: ZoomableImage
        weak var scrollView: NSScrollView?
        var lastImage: AnyObject?
        var lastChannel: ChannelView = .rgb
        /// A finished picture shown by the graphics chip (made once per picture).
        var pictureFrame: DisplayFrame?
        /// Fit as this view last changed it itself, until SwiftUI has it.
        var requestedFit: Bool?
        var lastClipping = false
        var lastSize: CGSize = .zero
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

        func report(_ m: CGFloat) { send(includeCenter: ready && !applying) }

        /// Sends the zoom level and (when it moved) the centre to SwiftUI in one update, so a linked view
        /// gets both at once and redraws once, instead of first zooming around its old centre and then
        /// moving (a flicker on every pinch step).
        func send(includeCenter: Bool) {
            guard let sv = scrollView else { return }
            let m = sv.magnification
            var newMag: CGFloat?
            if abs(parent.magnification - m) > 0.0005 {
                sentMags.append(m)
                if sentMags.count > 60 { sentMags.removeFirst(sentMags.count - 60) }
                newMag = m
            }
            var newCenter: CGPoint?
            if includeCenter, let binding = parent.center, let c = ZoomableImage.currentCenter(sv) {
                let old = binding.wrappedValue
                // with a new zoom level always the exact centre (small steps below the threshold made the
                // linked view drift and then snap)
                if newMag != nil || abs(old.x - c.x) > 0.0005 || abs(old.y - c.y) > 0.0005 {
                    sentCenters.append(c)
                    if sentCenters.count > 60 { sentCenters.removeFirst(sentCenters.count - 60) }
                    newCenter = c
                }
            }
            guard newMag != nil || newCenter != nil else { return }
            let binding = parent.center
            DispatchQueue.main.async {
                if let m = newMag { self.parent.magnification = m }
                if let c = newCenter { binding?.wrappedValue = c }
            }
        }

        @objc func scrolled(_ note: Notification) {
            // the picture follows at once (drawn with the scroll position, in the same moment)
            (scrollView as? ZoomScrollView)?.displayView.setNeedsDraw()
            (scrollView as? ZoomScrollView)?.overlayView.needsDisplay = true
            (scrollView as? ZoomScrollView)?.indicatorView.needsDisplay = true
            guard ready, !applying, let sv = scrollView else { return }
            // within a zoom step the position is half-way: the step sends the finished one itself
            if (sv as? ZoomScrollView)?.inZoomStep == true { return }
            // zoom level (kept in step while pinching, so a redraw never resets it) and position together
            send(includeCenter: true)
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
        doc.input = input
        sv.documentView = doc
        sv.displayView.scrollView = sv
        show(in: sv, doc: doc, co: context.coordinator)
        sv.overlayView.doc = doc
        sv.overlayView.drawer = overlay
        sv.overlayView.isHidden = overlay == nil
        sv.addSubview(sv.overlayView, positioned: .above, relativeTo: sv.contentView)
        sv.indicatorView.scrollView = sv
        sv.addSubview(sv.indicatorView, positioned: .above, relativeTo: sv.overlayView)
        // the picture right above the clip view: below the drawn overlay and the scroll bars
        sv.addSubview(sv.displayView, positioned: .above, relativeTo: sv.contentView)
        sv.magnification = magnification
        context.coordinator.scrollView = sv
        context.coordinator.lastImage = content
        context.coordinator.lastSize = logicalSize ?? pixelSize
        context.coordinator.lastChannel = channel
        context.coordinator.lastClipping = clipping
        sv.fitMode = fit?.wrappedValue ?? false
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.magnified(_:)),
                                               name: NSScrollView.didEndLiveMagnifyNotification, object: sv)
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.magnifyStarted(_:)),
                                               name: NSScrollView.willStartLiveMagnifyNotification, object: sv)
        let coord = context.coordinator
        sv.onMagnificationChange = { m in coord.report(m) }
        sv.onFitChange = { on in
            coord.requestedFit = on
            DispatchQueue.main.async { if coord.parent.fit?.wrappedValue != on { coord.parent.fit?.wrappedValue = on } }
        }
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
            if sv.fitMode {
                sv.applyFit()
            } else if let start {
                Self.scroll(sv, to: start, coordinator: coordinator)
            } else {
                Self.center(sv)
            }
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
        if let doc = sv.documentView as? PanImageView, context.coordinator.lastImage !== content {
            let size = logicalSize ?? pixelSize
            let sizeChanged = context.coordinator.lastImage == nil || context.coordinator.lastSize != size
            let co = context.coordinator
            co.lastSize = size
            if sizeChanged, keepsPlace, co.ready, co.lastImage != nil {
                let c = center?.wrappedValue ?? Self.currentCenter(sv) ?? CGPoint(x: 0.5, y: 0.5)
                co.applying = true
                show(in: sv, doc: doc, co: context.coordinator)
                co.lastImage = content
                sv.magnification = min(Self.maxZoom, max(Self.minZoom, magnification))
                co.applying = false
                Self.scroll(sv, to: c, coordinator: co)
                return
            }
            // a new image of another size (a re-render, the full-resolution copy after a quick one):
            // the same part stays in the middle. During a pinch the view's own place counts, as the shared
            // one lags behind it. Re-centring here sent the image from the corner being zoomed into to
            // the middle: a jump the opposite way.
            let keep: CGPoint? = (sizeChanged && co.ready && co.lastImage != nil)
                ? (co.magnifying ? Self.currentCenter(sv) : (center?.wrappedValue ?? Self.currentCenter(sv)))
                : nil
            show(in: sv, doc: doc, co: context.coordinator)
            co.lastImage = content
            if sv.fitMode {
                sv.applyFit()
            } else if let keep {
                Self.scroll(sv, to: keep, coordinator: co)
            } else if sizeChanged {
                DispatchQueue.main.async { Self.center(sv) }
            }
        }
        let co = context.coordinator
        // the channel in view and the clipping marks: drawn by the graphics chip (no new render)
        if co.lastChannel != channel || co.lastClipping != clipping {
            co.lastChannel = channel
            co.lastClipping = clipping
            if frame != nil, !DisplayGPU.available, let doc = sv.documentView as? PanImageView { show(in: sv, doc: doc, co: context.coordinator) }
        }
        sv.displayView.channel = channel
        sv.displayView.clipping = clipping
        // Fit chosen from outside (the Fit button), or left (the zoom buttons); not while this view's own
        // change of it is still on its way to SwiftUI
        if let want = fit?.wrappedValue {
            if let asked = co.requestedFit {
                if asked == want { co.requestedFit = nil }
            } else if want != sv.fitMode {
                sv.fitMode = want
                if want {
                    if co.ready { sv.applyFit() }
                    return
                }
            }
        }
        if sv.fitMode { return }
        // a new zoom level and position from the other view: both in one go, drawn once
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        var zoomed = false
        if co.ready, !co.magnifying, abs(sv.magnification - magnification) > 0.0005, !co.isEcho(magnification) {
            zoomed = true
            let clip = sv.contentView
            let mid = NSPoint(x: clip.bounds.midX, y: clip.bounds.midY)
            context.coordinator.applying = center != nil
            sv.setMagnification(magnification, centeredAt: mid)
            context.coordinator.applying = false
        }
        // Follow the shared position when another view moved.
        if co.ready, !co.magnifying, let target = center?.wrappedValue, !co.isEcho(target), let now = Self.currentCenter(sv),
           zoomed || abs(now.x - target.x) > 0.001 || abs(now.y - target.y) > 0.001 {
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
        // a place given from outside (the fitted preview's zoom, the other panel) is taken as it is
        let centering = clip as? CenteringClipView
        centering?.free = true
        let r = clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size))
        centering?.free = false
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
