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
import MapKit

// MARK: - The sky cone
//
// A top-down satellite map of the telescope's spot (from its GPS), north up, with the allowed azimuth cone
// drawn on it. The cone is the hard start/stop fence: the telescope only shoots while a target's azimuth is
// inside it, so it never slews toward a hill, a building or a bright light the user wants to avoid. The two
// yellow handles set the edges of the cone; drag them on the map or type the bearings. The traced treeline
// stays the second cutoff (the altitude below which trees block the frame), and the planner and the optional
// auto start/stop use both together.

// MARK: Map

private final class ConeHandle: MKPointAnnotation { var isStart = true }
private final class TelescopeAnno: MKPointAnnotation {}

/// Apple MapKit satellite map, locked north-up and centred on the observer, with the cone as an overlay and
/// two draggable edge handles. MapKit needs no API key.
private struct ConeMap: NSViewRepresentable {
    let center: CLLocationCoordinate2D
    @Binding var coneStart: Double
    @Binding var coneEnd: Double
    var regionMeters: Double
    var targetAz: Double?
    var targetAllowed: Bool
    var horizon: Horizon
    var showHorizon: Bool

    /// A fixed real-world radius (metres) for the cone, handles and treeline, so they are pinned to the ground
    /// and scale with the map as you zoom in and out, instead of staying a constant fraction of the view.
    private var radius: Double { 180 }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.mapType = .hybrid
        map.isRotateEnabled = false
        map.isPitchEnabled = false
        map.isScrollEnabled = false
        map.isZoomEnabled = false
        map.showsCompass = false
        let scope = TelescopeAnno(); scope.coordinate = center; scope.title = LS("Telescope")
        let a = ConeHandle(); a.isStart = true
        let b = ConeHandle(); b.isStart = false
        context.coordinator.scope = scope
        context.coordinator.startHandle = a
        context.coordinator.endHandle = b
        map.addAnnotations([scope, a, b])
        map.setRegion(MKCoordinateRegion(center: center, latitudinalMeters: regionMeters, longitudinalMeters: regionMeters), animated: false)
        return map
    }

    func updateNSView(_ map: MKMapView, context: Context) {
        context.coordinator.parent = self
        map.setRegion(MKCoordinateRegion(center: center, latitudinalMeters: regionMeters, longitudinalMeters: regionMeters), animated: false)
        context.coordinator.scope?.coordinate = center
        if !context.coordinator.isDragging {
            context.coordinator.startHandle?.coordinate = destination(center, bearing: coneStart, meters: radius)
            context.coordinator.endHandle?.coordinate = destination(center, bearing: coneEnd, meters: radius)
            context.coordinator.startHandle?.title = String(format: "%.0f°", normalize(coneStart))
            context.coordinator.endHandle?.title = String(format: "%.0f°", normalize(coneEnd))
        }
        // rebuild overlays
        map.removeOverlays(map.overlays)
        map.addOverlay(conePolygon())
        if showHorizon {
            // only the azimuths actually traced are drawn — the rest of the sky is left blank rather than
            // guessed, so the overlay never shows a treeline where none was traced. Each traced run gets a
            // green radial curve (further from the centre = higher horizon) and an orange arc at the rim.
            for run in tracedRuns() {
                var green: [CLLocationCoordinate2D] = []
                var rim: [CLLocationCoordinate2D] = []
                var d = run.lo
                while true {
                    let a = max(0, min(60, horizon.altitude(at: Double(d))))
                    green.append(destination(center, bearing: Double(d), meters: radius * (0.5 + 0.45 * min(1, a / 45))))
                    rim.append(destination(center, bearing: Double(d), meters: radius * 1.02))
                    if d == run.hi { break }
                    d = (d + 1) % 360
                }
                if green.count >= 2 {
                    let g = MKPolyline(coordinates: green, count: green.count); g.title = "horizon"; map.addOverlay(g)
                    let o = MKPolyline(coordinates: rim, count: rim.count); o.title = "traced"; map.addOverlay(o)
                }
            }
        }
        if let az = targetAz {
            let line = MKPolyline(coordinates: [center, destination(center, bearing: az, meters: radius)], count: 2)
            line.title = "target"
            map.addOverlay(line)
        }
    }

    /// Contiguous runs of whole-degree azimuths that have a traced horizon sample, merging a run that wraps
    /// across north.
    private func tracedRuns() -> [(lo: Int, hi: Int)] {
        var traced = (0..<360).map { horizon.altitudes[$0] >= 0 }
        guard traced.contains(true) else { return [] }
        // bridge the gaps between clicked points (the treeline is continuous where you traced, even when the
        // clicks are far apart), but leave a genuinely large untraced arc alone, so the overlay still never
        // invents a horizon across a direction you never traced
        let maxGap = 45
        var k = 0
        while k < 360 {
            if !traced[k] {
                var j = k; while j < 360 && !traced[j] { j += 1 }
                if k > 0 && j < 360 && (j - k) <= maxGap { for m in k..<j { traced[m] = true } }
                k = j
            } else { k += 1 }
        }
        var runs: [(Int, Int)] = []
        var i = 0
        while i < 360 {
            if traced[i] {
                var j = i
                while j + 1 < 360 && traced[j + 1] { j += 1 }
                runs.append((i, j)); i = j + 1
            } else { i += 1 }
        }
        // merge a run ending at 359 with one starting at 0
        if runs.count > 1, runs.first!.0 == 0, runs.last!.1 == 359 {
            let first = runs.removeFirst(); let last = runs.removeLast()
            runs.append((last.0, first.1))
        }
        return runs
    }

    /// The allowed sector as a filled polygon (a wedge from the centre, or a ring when it is a full turn).
    private func conePolygon() -> MKPolygon {
        let cone = AzCone(start: coneStart, end: coneEnd)
        var pts: [CLLocationCoordinate2D] = []
        if cone.isFull {
            for i in 0...72 { pts.append(destination(center, bearing: Double(i) * 5, meters: radius)) }
        } else {
            pts.append(center)
            let n = max(2, Int(cone.span / 2))
            for i in 0...n { pts.append(destination(center, bearing: coneStart + cone.span * Double(i) / Double(n), meters: radius)) }
            pts.append(center)
        }
        return MKPolygon(coordinates: pts, count: pts.count)
    }

    // geodesy
    private func destination(_ c: CLLocationCoordinate2D, bearing b: Double, meters d: Double) -> CLLocationCoordinate2D {
        let R = 6_371_000.0, br = b * .pi / 180, dr = d / R
        let lat1 = c.latitude * .pi / 180, lon1 = c.longitude * .pi / 180
        let lat2 = asin(sin(lat1) * cos(dr) + cos(lat1) * sin(dr) * cos(br))
        let lon2 = lon1 + atan2(sin(br) * sin(dr) * cos(lat1), cos(dr) - sin(lat1) * sin(lat2))
        return CLLocationCoordinate2D(latitude: lat2 * 180 / .pi, longitude: lon2 * 180 / .pi)
    }
    func bearing(_ c: CLLocationCoordinate2D, _ p: CLLocationCoordinate2D) -> Double {
        let lat1 = c.latitude * .pi / 180, lat2 = p.latitude * .pi / 180
        let dlon = (p.longitude - c.longitude) * .pi / 180
        let y = sin(dlon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dlon)
        return normalize(atan2(y, x) * 180 / .pi)
    }
    private func normalize(_ a: Double) -> Double { let m = a.truncatingRemainder(dividingBy: 360); return m < 0 ? m + 360 : m }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: ConeMap
        var isDragging = false
        weak var scope: TelescopeAnno?
        weak var startHandle: ConeHandle?
        weak var endHandle: ConeHandle?
        init(_ p: ConeMap) { parent = p }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let poly = overlay as? MKPolygon {
                let r = MKPolygonRenderer(polygon: poly)
                r.fillColor = NSColor.systemTeal.withAlphaComponent(0.22)
                r.strokeColor = NSColor.systemTeal.withAlphaComponent(0.9)
                r.lineWidth = 2
                return r
            }
            if let line = overlay as? MKPolyline {
                let r = MKPolylineRenderer(polyline: line)
                switch line.title {
                case "horizon":
                    r.strokeColor = NSColor.systemGreen.withAlphaComponent(0.9); r.lineWidth = 2
                case "traced":
                    r.strokeColor = NSColor.systemOrange; r.lineWidth = 5
                default:   // the target ray
                    r.strokeColor = parent.targetAllowed ? NSColor.systemGreen : NSColor.systemRed; r.lineWidth = 3
                }
                return r
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if annotation is TelescopeAnno {
                let v = MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: "scope")
                v.markerTintColor = .systemRed
                v.glyphImage = NSImage(systemSymbolName: "scope", accessibilityDescription: nil)
                v.isDraggable = false
                v.canShowCallout = false
                return v
            }
            if let h = annotation as? ConeHandle {
                let v = MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: "handle")
                v.markerTintColor = .systemYellow
                v.glyphText = h.isStart ? "A" : "B"
                v.isDraggable = true
                v.canShowCallout = false
                return v
            }
            return nil
        }

        func mapView(_ mapView: MKMapView, annotationView view: MKAnnotationView,
                     didChange newState: MKAnnotationView.DragState, fromOldState oldState: MKAnnotationView.DragState) {
            guard let h = view.annotation as? ConeHandle else { return }
            switch newState {
            case .starting:
                isDragging = true
            case .ending, .canceling:
                isDragging = false
                let az = parent.bearing(parent.center, h.coordinate)
                if h.isStart { parent.coneStart = az } else { parent.coneEnd = az }
                view.setDragState(.none, animated: false)
            default:
                break
            }
        }
    }
}

// MARK: Panel

struct ConePanel: View {
    @ObservedObject var model: ControlModel
    @ObservedObject var client: VesperaClient
    @ObservedObject private var settings = ScopeSettings.shared
    @State private var regionMeters = 600.0
    @State private var replanTask: Task<Void, Never>?
    @State private var showHorizon = true

    private var cone: AzCone { settings.cone }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { ctx in
            let live = model.selected.map { model.shootable($0, at: ctx.date) }
            HStack(spacing: 0) {
                ConeMap(center: CLLocationCoordinate2D(latitude: settings.observer.latitude, longitude: settings.observer.longitude),
                        coneStart: $settings.coneStart, coneEnd: $settings.coneEnd,
                        regionMeters: regionMeters, targetAz: live?.az, targetAllowed: live?.ok ?? false,
                        horizon: model.project.horizon, showHorizon: showHorizon)
                    .overlay(alignment: .bottomTrailing) { zoomBar }
                    .overlay(alignment: .topLeading) { caption }
                Divider()
                form(live: live)
                    .formStyle(.grouped)
                    .frame(width: 340)
            }
            .onChange(of: settings.coneStart) { _ in scheduleReplan() }
            .onChange(of: settings.coneEnd) { _ in scheduleReplan() }
        }
    }

    /// Re-plans tonight's windows a moment after the cone stops changing, so dragging or typing the edges does
    /// not re-run the planner on every step.
    private func scheduleReplan() {
        replanTask?.cancel()
        replanTask = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if Task.isCancelled { return }
            await model.planTonight()
            await replanSelected()
        }
    }

    private var caption: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(LS("North is up. Drag the A and B handles to set the cone."))
            if showHorizon {
                Label(LS("Green line: traced treeline (further out = higher)"), systemImage: "minus").foregroundStyle(.green)
                Label(LS("Orange rim: directions you have traced"), systemImage: "minus").foregroundStyle(.orange)
            }
        }
        .font(.caption).padding(6).background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
        .foregroundStyle(.white).padding(8)
    }

    private var zoomBar: some View {
        HStack(spacing: 6) {
            Button { regionMeters = min(8000, regionMeters * 1.6) } label: { Image(systemName: "minus.magnifyingglass") }
            Button { regionMeters = max(400, regionMeters / 1.6) } label: { Image(systemName: "plus.magnifyingglass") }
        }
        .buttonStyle(.borderless).padding(6).background(.black.opacity(0.5), in: Capsule()).padding(8)
    }

    @ViewBuilder private func form(live: (ok: Bool, reason: String, alt: Double, az: Double)?) -> some View {
        Form {
            Section {
                HStack {
                    Text(LS("From")).frame(width: 48, alignment: .leading)
                    TextField("", value: $settings.coneStart, format: .number.precision(.fractionLength(0))).frame(width: 60).multilineTextAlignment(.trailing)
                    Text("°").foregroundStyle(.secondary)
                    Spacer()
                }
                HStack {
                    Text(LS("To")).frame(width: 48, alignment: .leading)
                    TextField("", value: $settings.coneEnd, format: .number.precision(.fractionLength(0))).frame(width: 60).multilineTextAlignment(.trailing)
                    Text("°").foregroundStyle(.secondary)
                    Spacer()
                }
                LabeledContent(LS("Opening"), value: cone.isFull ? LS("full sky") : String(format: LS("%.0f° wide"), cone.span))
                Button(LS("Full sky (no azimuth limit)")) { settings.coneStart = 0; settings.coneEnd = 360 }
                Toggle(isOn: $showHorizon) { Text(LS("Show the traced horizon")) }
                Button(LS("Update tonight's windows")) { Task { await model.planTonight(); await replanSelected() } }
            } header: {
                HStack(spacing: 4) {
                    Text(LS("Allowed azimuth cone"))
                    InfoButton(text: LS("The cone is the hard fence: the telescope only shoots while a target's azimuth is inside it (clockwise from A to B), so it never points at a hill, a building or a light outside it. North is 0°, east 90°, south 180°, west 270°. The traced treeline is the second cutoff, for altitude."))
                }
            } footer: {
                Text(LS("Clockwise from A to B. North is 0°, east 90°, south 180°, west 270°."))
            }
            if let p = model.selected, let s = live {
                Section {
                    LabeledContent(LS("Target"), value: p.common.isEmpty ? p.name : "\(p.name) · \(p.common)")
                    LabeledContent(LS("Now"), value: String(format: LS("alt %.0f° · az %.0f°"), s.alt, s.az))
                    HStack {
                        Circle().fill(s.ok ? .green : .orange).frame(width: 9, height: 9)
                        Text(s.reason)
                        Spacer()
                    }
                } header: { Text(LS("Right now")) }
            } else {
                Section { Text(LS("Pick a target in Tonight to see whether it is in the cone now.")).font(.callout).foregroundStyle(.secondary) } header: { Text(LS("Right now")) }
            }
            Section {
                Toggle(isOn: $model.autoRun) { Text(LS("Start and stop automatically")) }
                    .disabled(!client.connected)
                Toggle(isOn: $settings.parkWhenDone) { Text(LS("Park the arm when the night's targets are done")) }
                if model.autoRun {
                    HStack {
                        Circle().fill(model.shooting ? .green : .secondary).frame(width: 9, height: 9)
                        Text(model.shooting ? LS("Capturing") : (model.shootStatus.isEmpty ? LS("Watching") : model.shootStatus))
                        Spacer()
                    }.font(.callout)
                }
            } header: { Text(LS("Automatic capture")) } footer: {
                Text(LS("While on, the telescope starts when the target enters the cone and is clear of the trees, and stops when it leaves either — restarting if it comes back. Needs the telescope connected (Telescope tab). The start, stop, mosaic and rotation commands are unofficial and best-effort."))
            }
        }
    }

    private func replanSelected() async {
        guard let s = model.selected else { return }
        await model.plan(ra: s.ra, dec: s.dec, name: s.name, common: s.common)
    }
}
