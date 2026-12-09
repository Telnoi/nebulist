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

// MARK: - Bearing from the map
//
// The most accurate way to calibrate a daytime panorama: instead of trusting the phone's compass or lens, the
// user clicks a landmark they can also see in the panorama on a satellite map of their spot, and the true
// compass bearing from the telescope to that point is computed from the coordinates. Two such bearings fix the
// panorama's width and offset exactly.

/// The initial compass bearing (degrees, from north through east) from one coordinate to another.
func geoBearing(from c: CLLocationCoordinate2D, to p: CLLocationCoordinate2D) -> Double {
    let lat1 = c.latitude * .pi / 180, lat2 = p.latitude * .pi / 180
    let dlon = (p.longitude - c.longitude) * .pi / 180
    let y = sin(dlon) * cos(lat2)
    let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dlon)
    let b = atan2(y, x) * 180 / .pi
    return b < 0 ? b + 360 : b
}

private final class ScopePin: MKPointAnnotation {}
private final class PickPin: MKPointAnnotation {}

private struct BearingMapView: NSViewRepresentable {
    let center: CLLocationCoordinate2D
    @Binding var picked: CLLocationCoordinate2D?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.mapType = .hybrid
        map.showsCompass = false
        map.isRotateEnabled = false
        map.isPitchEnabled = false
        let s = ScopePin(); s.coordinate = center; s.title = LS("Telescope")
        map.addAnnotation(s)
        map.setRegion(MKCoordinateRegion(center: center, latitudinalMeters: 700, longitudinalMeters: 700), animated: false)
        let click = NSClickGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.onClick(_:)))
        map.addGestureRecognizer(click)
        context.coordinator.map = map
        return map
    }

    func updateNSView(_ map: MKMapView, context: Context) {
        context.coordinator.parent = self
        map.removeOverlays(map.overlays)
        for a in map.annotations where a is PickPin { map.removeAnnotation(a) }
        if let p = picked {
            let pin = PickPin(); pin.coordinate = p; pin.title = LS("Landmark")
            map.addAnnotation(pin)
            map.addOverlay(MKPolyline(coordinates: [center, p], count: 2))
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: BearingMapView
        weak var map: MKMapView?
        init(_ p: BearingMapView) { parent = p }

        @objc func onClick(_ g: NSClickGestureRecognizer) {
            guard let map = map else { return }
            parent.picked = map.convert(g.location(in: map), toCoordinateFrom: map)
        }
        func mapView(_ m: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            let r = MKPolylineRenderer(overlay: overlay); r.strokeColor = .systemYellow; r.lineWidth = 3; return r
        }
        func mapView(_ m: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if annotation is ScopePin {
                let v = MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: "scope")
                v.markerTintColor = .systemRed
                v.glyphImage = NSImage(systemSymbolName: "scope", accessibilityDescription: nil)
                return v
            }
            if annotation is PickPin {
                let v = MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: "pick")
                v.markerTintColor = .systemYellow
                return v
            }
            return nil
        }
    }
}

/// A sheet with a satellite map of the spot: click the landmark, read off the exact bearing, use it.
struct BearingSheet: View {
    let observer: Observer
    let onPick: (Double) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var picked: CLLocationCoordinate2D?

    private var center: CLLocationCoordinate2D { .init(latitude: observer.latitude, longitude: observer.longitude) }

    var body: some View {
        VStack(spacing: 10) {
            Text(LS("Click the same landmark on the map that you marked on the panorama. The true bearing from your telescope is filled in."))
                .font(.callout).multilineTextAlignment(.center).padding(.top)
            BearingMapView(center: center, picked: $picked)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            HStack {
                if let p = picked {
                    Label(String(format: LS("Bearing %.0f°"), geoBearing(from: center, to: p)), systemImage: "location.north.line")
                        .font(.headline)
                } else {
                    Text(LS("Click a landmark on the map.")).foregroundStyle(.secondary)
                }
                Spacer()
                Button(LS("Cancel")) { dismiss() }
                Button(LS("Use this bearing")) {
                    if let p = picked { onPick(geoBearing(from: center, to: p)) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(picked == nil)
            }
        }
        .padding()
        .frame(width: 580, height: 540)
    }
}
