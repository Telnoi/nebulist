// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation
import Combine
import CryptoKit

// MARK: - Vespera control (unofficial)
//
// Vaonis does not support third-party control, so this driver talks to the user's own telescope over its
// local Wi-Fi, the way the open-source pyvaonis project does: a small REST service on the telescope, with
// each request signed over a rotating challenge. Nebulist ships no Vaonis keys; the signing key is one the
// user supplies in Settings. It is unofficial and may break after a Vespera software update; Vaonis gives no
// support. Every command is logged, nothing runs without the user, and Stop is always available.

/// What the telescope reports about itself.
struct ScopeStatus: Equatable {
    var reachable = false
    var state = ""           // idle, observing, slewing, parking …
    var battery: Int?        // %
    var pointingRA: Double?  // degrees
    var pointingDec: Double?
    var message = ""
}

@MainActor final class VesperaClient: ObservableObject {
    @Published private(set) var status = ScopeStatus()
    @Published private(set) var connected = false
    @Published var log: [String] = []

    private let settings = ScopeSettings.shared
    private var challenge = ""
    private var polling: Task<Void, Never>?

    private var base: URL { URL(string: "http://\(settings.host):8082/v1/")! }

    private func note(_ s: String) {
        let t = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        log.append("\(t)  \(s)")
        if log.count > 200 { log.removeFirst(log.count - 200) }
    }

    /// Connects: reads the status once, then keeps it fresh. The telescope must be on its own Wi-Fi.
    func connect() {
        guard polling == nil else { return }
        note(LS("Connecting to the telescope at {0}…", settings.host))
        polling = Task { [weak self] in
            while let self, !Task.isCancelled {
                await self.refresh()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    func disconnect() {
        polling?.cancel()
        polling = nil
        connected = false
        status.reachable = false
        note(LS("Disconnected."))
    }

    /// Reads the current status (unsigned; the status is public on the telescope's own network).
    private func refresh() async {
        do {
            let (data, resp) = try await URLSession.shared.data(from: base.appendingPathComponent("app/status"))
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { status.reachable = false; connected = false; return }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let c = obj["challenge"] as? String { challenge = c }
                var s = ScopeStatus(reachable: true)
                s.state = (obj["state"] as? String) ?? (obj["status"] as? String) ?? ""
                s.battery = obj["battery"] as? Int
                if let pointing = obj["pointing"] as? [String: Any] {
                    s.pointingRA = pointing["ra"] as? Double
                    s.pointingDec = pointing["dec"] as? Double
                }
                status = s
                if !connected { connected = true; note(LS("Connected. State: {0}.", s.state.isEmpty ? "—" : s.state)) }
            }
        } catch {
            if connected { note(LS("Lost contact: {0}", error.localizedDescription)) }
            status.reachable = false
            connected = false
        }
    }

    /// The Authorization header for a command: the user's Ed25519 key signs the latest challenge. Returns
    /// nil (and the caller refuses) when no key is set — Nebulist ships none.
    private func authorization() -> String? {
        let keyText = settings.authKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyText.isEmpty, let keyData = Data(base64Encoded: keyText),
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: keyData),
              let sig = try? key.signature(for: Data(challenge.utf8)) else { return nil }
        return sig.base64EncodedString()
    }

    /// Sends one command (a POST with an optional JSON body) to a path under /v1/, signed. Returns the
    /// telescope's reply, or throws a readable error.
    @discardableResult
    func command(_ path: String, body: [String: Any]? = nil) async throws -> Data {
        guard let auth = authorization() else {
            throw Fail(LS("No control key is set. Add the telescope's control key in Settings → Smart telescope control; Nebulist ships none."))
        }
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.setValue(auth, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let body { req.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let code = (resp as? HTTPURLResponse)?.statusCode else { throw Fail(LS("No reply from the telescope.")) }
        guard (200..<300).contains(code) else {
            throw Fail(LS("The telescope refused the command (HTTP {0}). The control key or the firmware may not match.", code))
        }
        return data
    }

    // The commands the planner needs. Paths may differ between Vespera firmware versions; they are kept here
    // in one place so they can be adjusted without touching the rest of the app.

    /// Points the telescope at an equatorial position and starts imaging it, with the framing. Exposure and
    /// gain are set first (confirmed settable); the mosaic size and rotation are sent on the start command
    /// best-effort — the exact fields are filled in once a traffic capture from the Singularity app confirms
    /// them (see the sniffing notes), and are harmless to the go-to if the firmware ignores them.
    func observe(ra: Double, dec: Double, name: String, framing: Framing, model: ScopeModel) async {
        if framing.isGrid { await observeGrid(ra: ra, dec: dec, name: name, framing: framing, model: model); return }
        do {
            note(LS("Go to {0} (RA {1}, Dec {2})…", name, String(format: "%.4f", ra), String(format: "%.4f", dec)))
            // The field names follow Vaonis's own REST interface (as mapped by the open-source openstellina
            // project for Stellina firmware up to 1.30): the mosaic is the field width and height in degrees,
            // the rotation is `rot`, and exposure is in microseconds. Vespera uses the same family of commands;
            // a traffic capture would confirm any per-model differences.
            let w = model.fov.w * framing.scaleX, h = model.fov.h * framing.scaleY
            let body: [String: Any] = [
                "ra": ra, "de": dec, "isJ2000": true,
                "rot": Int(framing.rotation.rounded()),
                "objectId": name, "objectName": name,
                "gain": Int(framing.gain),
                "exposureMicroSec": Int(framing.exposure * 1_000_000),
                "doStacking": true,
                "observationType": "STANDARD", "algorithm": "AUTO",
                "store": ["state": "NON_RESUMABLE"],
                "mosaic": ["widthDegree": w, "heightDegree": h],
                "targetType": "MANUAL",
            ]
            if framing.isMosaic || framing.rotation != 0 {
                note(String(format: LS("Mosaic %.2f° × %.2f°, rotation %.0f°."), w, h, framing.rotation))
            }
            try await command("general/startObservation", body: body)
            note(LS("Imaging started (exposure {0}s, gain {1}).", Int(framing.exposure), Int(framing.gain)))
        } catch { note((error as? Fail)?.message ?? error.localizedDescription) }
    }

    /// Stops the current observation.
    func stop() async {
        do { note(LS("Stop.")); try await command("general/stopObservation"); note(LS("Stopped.")) }
        catch { note((error as? Fail)?.message ?? error.localizedDescription) }
    }

    /// A mega-mosaic: a grid of panels written as an observation program, then run. Each panel is the chosen
    /// single frame or mosaic (within the model's field-of-view limits); the grid tiles them with a 25 %
    /// overlap. This mirrors Vaonis's writeMosaicProgram / runObservationProgram (as mapped by openstellina).
    func observeGrid(ra: Double, dec: Double, name: String, framing: Framing, model: ScopeModel) async {
        do {
            let obs = settings.observer
            let prog = "neb" + String(Int(Date().timeIntervalSince1970) % 1_000_000)
            note(LS("Mega-mosaic {0}×{1} on {2}…", framing.gridW, framing.gridH, name))
            let params: [String: Any] = [
                "doStacking": true, "gain": Int(framing.gain),
                "histogramEnabled": true, "histogramLow": -1, "histogramMedium": 5, "histogramHigh": 0,
                "backgroundEnabled": true,
                "exposureMicroSec": Int(framing.exposure * 1_000_000), "objectId": name,
            ]
            try await command("automator/writeMosaicProgram", body: [
                "programName": prog, "ra": ra, "de": dec, "settingsFrom": name,
                "gridWidth": framing.gridW, "gridHeight": framing.gridH,
                "numImages": 1, "numPasses": 1,
                "widthMinOverlap": 0.25, "heightMinOverlap": 0.25,
                "widthPassOffset": 0.0, "heightPassOffset": 0.0,
                "observationParams": params,
            ])
            try await command("automator/runObservationProgram", body: [
                "programName": prog, "skipAutoInit": false,
                "latitude": obs.latitude, "longitude": obs.longitude,
                "startTime": Int(Date().timeIntervalSince1970 * 1000),
            ])
            note(LS("Mega-mosaic started (exposure {0}s, gain {1}).", Int(framing.exposure), Int(framing.gain)))
        } catch { note((error as? Fail)?.message ?? error.localizedDescription) }
    }

    /// Parks the telescope (folds the arm down).
    func park() async {
        do { note(LS("Park.")); try await command("general/park"); note(LS("Parking.")) }
        catch { note((error as? Fail)?.message ?? error.localizedDescription) }
    }

    /// Ends the night: stops any observation, then parks the arm. Vaonis exposes no power-off command, so the
    /// telescope folds down and goes to sleep on its own once parked.
    func endSession() async {
        note(LS("Ending the session: stop, then park."))
        _ = try? await command("general/stopObservation")
        await park()
    }

    /// Aborts everything in progress (a hard stop).
    func abort() async {
        do { note(LS("Abort all operations.")); try await command("app/abortAllOperations") }
        catch { note((error as? Fail)?.message ?? error.localizedDescription) }
    }

    struct Fail: LocalizedError { var message: String; init(_ m: String) { message = m }; var errorDescription: String? { message } }
}

// MARK: - Fetching the night's images into the workflow
//
// The finished stacks are read off the telescope over its anonymous FTP and dropped into step 1. Downloading
// is an explicit action the user confirms; nothing is deleted on the telescope.

enum VesperaLibrary {
    /// Downloads one file from the telescope's FTP into a folder, returning the local URL.
    static func download(path: String, host: String, to folder: URL) async throws -> URL {
        let url = URL(string: "ftp://\(host)\(path)")!
        let (tmp, _) = try await URLSession.shared.download(from: url)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let dest = folder.appendingPathComponent((path as NSString).lastPathComponent)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
        return dest
    }
}
