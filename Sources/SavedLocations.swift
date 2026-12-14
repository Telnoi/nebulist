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

// MARK: - Saved observing locations
//
// A named spot the user observes from: its coordinates and lowest altitude, its azimuth cone, and the whole
// traced horizon — including the calibration photos, which are copied into the location's own folder so they
// travel with it. Pick one from the menu to restore everything at once; useful when imaging from a few places
// (home, a dark site, a friend's garden).

struct SavedLocation: Codable, Identifiable {
    var id = UUID()
    var name: String
    var observer: Observer
    var coneStart: Double
    var coneEnd: Double
    var horizon: HorizonProject
    var createdAt = Date()

    /// The first calibration photo, for the menu thumbnail.
    var firstPhoto: String? { horizon.traces.first?.photoPath }
}

@MainActor final class LocationStore: ObservableObject {
    static let shared = LocationStore()
    @Published private(set) var locations: [SavedLocation] = []

    private var baseDir: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Nebulist/locations", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private var indexURL: URL { baseDir.appendingPathComponent("locations.json") }

    private init() {
        if let d = try? Data(contentsOf: indexURL), let list = try? JSONDecoder().decode([SavedLocation].self, from: d) {
            locations = list
        }
    }

    private func persist() {
        if let d = try? JSONEncoder().encode(locations) { try? d.write(to: indexURL) }
    }

    /// Saves the current spot under a name, copying each calibration photo into the location's folder so it is
    /// kept even if the original is moved or deleted.
    func save(name: String, observer: Observer, coneStart: Double, coneEnd: Double, horizon: HorizonProject) {
        var loc = SavedLocation(name: name, observer: observer, coneStart: coneStart, coneEnd: coneEnd, horizon: horizon)
        let dir = baseDir.appendingPathComponent(loc.id.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var traces = loc.horizon.traces
        for i in traces.indices {
            let src = URL(fileURLWithPath: traces[i].photoPath)
            guard FileManager.default.fileExists(atPath: src.path) else { continue }
            let dst = dir.appendingPathComponent("\(i)-\(src.lastPathComponent)")
            try? FileManager.default.removeItem(at: dst)
            do { try FileManager.default.copyItem(at: src, to: dst); traces[i].photoPath = dst.path } catch {}
        }
        loc.horizon.traces = traces
        locations.append(loc)
        persist()
    }

    func delete(_ loc: SavedLocation) throws {
        let directory = baseDir.appendingPathComponent(loc.id.uuidString, isDirectory: true)
        let remaining = locations.filter { $0.id != loc.id }
        let index = try JSONEncoder().encode(remaining)
        try index.write(to: indexURL, options: .atomic)
        do {
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.trashItem(at: directory, resultingItemURL: nil)
            }
        } catch {
            if let original = try? JSONEncoder().encode(locations) { try? original.write(to: indexURL, options: .atomic) }
            throw error
        }
        locations = remaining
    }

    func rename(_ loc: SavedLocation, to name: String) {
        guard let i = locations.firstIndex(where: { $0.id == loc.id }) else { return }
        locations[i].name = name
        persist()
    }
}

// MARK: Control

/// The saved-locations picker and "save this location" button, dropped into the Horizon panel. The menu is a
/// scrollable list (up to five rows tall) with a thumbnail of each spot's first calibration photo.
struct SavedLocationsControl: View {
    @ObservedObject var model: ControlModel
    @ObservedObject private var store = LocationStore.shared
    @ObservedObject private var settings = ScopeSettings.shared
    @State private var picking = false
    @State private var saving = false
    @State private var newName = ""
    @State private var pendingDelete: SavedLocation?
    @State private var deleteError = ""

    var body: some View {
        VStack(spacing: 6) {
            Button { picking = true } label: {
                Label(store.locations.isEmpty ? LS("No saved locations") : LS("Choose a saved location"),
                      systemImage: "mappin.and.ellipse").frame(maxWidth: .infinity, alignment: .leading)
            }
            .popover(isPresented: $picking, arrowEdge: .bottom) { pickerList }
            Button { newName = ""; saving = true } label: {
                Label(LS("Save this location…"), systemImage: "square.and.arrow.down").frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .confirmationDialog(LS("Delete saved location?"), isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { location in
            Button(LS("Delete {0}", location.name), role: .destructive) {
                do {
                    try store.delete(location)
                    if model.loadedLocationID == location.id {
                        model.loadedLocationID = nil
                        model.project = HorizonProject()
                        model.lastPhotoURL = nil
                        model.saveHorizon()
                    }
                } catch { deleteError = error.localizedDescription }
            }
        } message: { _ in
            Text(LS("Removes the saved landmarks and treeline and moves the location’s copied photos to Trash."))
        }
        .alert(LS("Could not delete location"), isPresented: Binding(
            get: { !deleteError.isEmpty }, set: { if !$0 { deleteError = "" } }
        )) {
            Button(LS("OK"), role: .cancel) { deleteError = "" }
        } message: { Text(deleteError) }
        .alert(LS("Save location"), isPresented: $saving) {
            TextField(LS("Name"), text: $newName)
            Button(LS("Save")) {
                let n = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !n.isEmpty {
                    store.save(name: n, observer: settings.observer, coneStart: settings.coneStart,
                               coneEnd: settings.coneEnd, horizon: model.project)
                }
            }
            Button(LS("Cancel"), role: .cancel) {}
        } message: {
            Text(LS("Saves this spot's coordinates, azimuth cone and traced horizon (with its calibration photos) under a name."))
        }
    }

    private var pickerList: some View {
        VStack(spacing: 0) {
            if store.locations.isEmpty {
                Text(LS("No saved locations yet.")).foregroundStyle(.secondary).padding()
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(store.locations) { loc in
                            HStack {
                                Button { load(loc); picking = false } label: { row(loc) }
                                    .buttonStyle(.plain)
                                Button {
                                    picking = false
                                    Task { @MainActor in
                                        try? await Task.sleep(nanoseconds: 250_000_000)
                                        pendingDelete = loc
                                    }
                                } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                                .help(LS("Delete saved location"))
                                .padding(.trailing, 10)
                            }
                            Divider()
                        }
                    }
                }
                .frame(height: min(CGFloat(store.locations.count), 5) * 56)   // up to five rows, then scroll
            }
        }
        .frame(width: 340)
    }

    private func row(_ loc: SavedLocation) -> some View {
        HStack(spacing: 10) {
            thumbnail(loc)
            VStack(alignment: .leading, spacing: 2) {
                Text(loc.name).fontWeight(.medium)
                Text(String(format: "%.4f°%@ %.4f°%@", abs(loc.observer.latitude), loc.observer.latitude < 0 ? "S" : "N",
                            abs(loc.observer.longitude), loc.observer.longitude < 0 ? "W" : "E"))
                    .font(.caption).foregroundStyle(.secondary)
                Text(String(format: LS("%d calibration photo(s)"), loc.horizon.traces.count))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    @ViewBuilder private func thumbnail(_ loc: SavedLocation) -> some View {
        if let path = loc.firstPhoto, let img = NSImage(contentsOfFile: path) {
            Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
                .frame(width: 46, height: 40).clipShape(RoundedRectangle(cornerRadius: 4))
        } else {
            RoundedRectangle(cornerRadius: 4).fill(.quaternary)
                .frame(width: 46, height: 40)
                .overlay { Image(systemName: "photo").foregroundStyle(.secondary) }
        }
    }

    private func load(_ loc: SavedLocation) {
        settings.observer = loc.observer
        settings.coneStart = loc.coneStart
        settings.coneEnd = loc.coneEnd
        var project = loc.horizon
        // The horizon follows the traces' own samples, so any stale or fused coverage saved earlier (a bad
        // calibration trace that once blanketed almost the whole sky) is dropped on load. Only rebuild when at
        // least one trace carries samples, so a location saved before samples existed keeps what it was saved with.
        if project.traces.contains(where: { !$0.samples.isEmpty }) { project.rebuildHorizon() }
        model.loadedLocationID = loc.id
        model.project = project
        model.lastPhotoURL = project.traces.last.map { URL(fileURLWithPath: $0.photoPath) }
        model.saveHorizon()
    }
}
