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
import AppKit

// MARK: - Vespera control (unofficial)
//
enum ScopeWiFiBand: String, CaseIterable {
    case standard = "BAND_2_4_GHZ"
    case fast = "BAND_5_GHZ"

    var title: String { self == .fast ? LS("5 GHz") : LS("2.4 GHz") }
}

/// What the telescope reports about itself.
struct ScopeStatus: Equatable {
    var reachable = false
    var state = ""           // idle, observing, slewing, parking …
    var battery: Int?        // %
    var pointingRA: Double?  // degrees
    var pointingDec: Double?
    var initialized: Bool?
    var observing = false
    var temperature: Double?
    var humidity: Double?
    var dewpointDepression: Double?
    var defogStatus: String?
    var filter: String?
    var model: String?
    var storage: Set<ScopeStorageCategory>?
    var stackingCount: Int?
    var wifiBand: ScopeWiFiBand?

}

@MainActor final class VesperaClient: ObservableObject {
    @Published private(set) var status = ScopeStatus()
    @Published private(set) var connected = false
    @Published private(set) var connecting = false
    @Published private(set) var hasControl = false
    @Published private(set) var busy = false
    @Published private(set) var signerStatus = ""
    @Published var log: [String] = []

    @Published private(set) var previewImage: NSImage?
    @Published private(set) var previewStatus = ""
    private var previewTask: Task<Void, Never>?
    private var ftpCapture: ScopeFTPCapture?
    private var captureFolder: String?
    private var captureObserved = false
    private var captureFTPPreparation = false

    private struct Challenge: Equatable {
        let telescopeId: String
        let bootCount: Int
        let challenge: String
    }
    private struct Signature: Decodable { let authorizationHeader: String }
    private let settings = ScopeSettings.shared
    private let deviceID = "nebulist"
    private var challenge: Challenge?
    private var signing: Task<String, Error>?
    private var signingID = UUID()
    private var signed: (Challenge, String)?
    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var base: URL?
    private var configuredHost = ""
    var ftpHost: String { connected ? configuredHost : settings.host.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canCommand: Bool { connected && hasControl && settings.useOpenStellinaSigner }

    func note(_ message: String) {
        let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        log.append("\(time)  \(message)")
        if log.count > 200 { log.removeFirst(log.count - 200) }
    }

    func connect() {
        guard socket == nil else { return }
        let host = settings.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, let base = URL(string: "http://\(host):8082/v1/"), base.host == host,
              let url = URL(string: "ws://\(host):8083/socket.io/?EIO=3&transport=websocket&id=\(deviceID)&name=Nebulist") else {
            note(LS("Enter a valid telescope IP address or hostname."))
            return
        }
        self.base = base
        configuredHost = host
        connecting = true
        note(LS("Connecting to the telescope at {0}…", host))
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        let ws = URLSession.shared.webSocketTask(with: request)
        socket = ws
        ws.resume()
        receiveTask = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let message = try await ws.receive()
                    guard let self, self.socket === ws else { return }
                    if case let .string(frame) = message { try await self.receive(frame, from: ws) }
                }
            } catch {
                guard let self, self.socket === ws else { return }
                self.note(LS("Telescope connection ended: {0}", error.localizedDescription))
                self.disconnect()
            }
        }
        heartbeat = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard !Task.isCancelled, let self, self.socket === ws, self.connecting else { return }
            self.note(LS("The telescope did not answer the connection request."))
            self.disconnect()
        }
    }

    func disconnect() {
        receiveTask?.cancel()
        heartbeat?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        base = nil
        connecting = false
        connected = false
        hasControl = false
        challenge = nil
        resetAuthorization()
        previewTask?.cancel()
        previewTask = nil
        if ftpCapture != nil { note(LS("Connection lost before capture completion. Automatic download was not started.")) }
        ftpCapture = nil
        captureFolder = nil
        captureObserved = false
        previewImage = nil
        previewStatus = ""
        status = ScopeStatus()
    }

    private func receive(_ frame: String, from ws: URLSessionWebSocketTask) async throws {
        if frame.hasPrefix("0") {
            let handshake = (try? JSONSerialization.jsonObject(with: Data(frame.dropFirst().utf8))) as? [String: Any]
            let interval = min(60_000, max(1_000, handshake?["pingInterval"] as? Int ?? 25_000))
            heartbeat?.cancel()
            heartbeat = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000)
                    guard !Task.isCancelled, let self, self.socket === ws else { return }
                    do { try await ws.send(.string("2probe")) }
                    catch { self.note(error.localizedDescription); self.disconnect(); return }
                }
            }
            connecting = false
            connected = true
            note(LS("Connected. Take control to send telescope commands."))
            return
        }
        if frame == "2" { try await ws.send(.string("3")); return }
        guard frame.hasPrefix("42"),
              let event = (try? JSONSerialization.jsonObject(with: Data(frame.dropFirst(2).utf8))) as? [Any],
              let kind = event.first as? String else { return }
        if kind == "CONTROL_GRANTED" { hasControl = true; note(LS("Control granted.")); return }
        if kind == "CONTROL_DENIED" { hasControl = false; note(LS("Control denied by the telescope.")); return }
        guard kind == "STATUS_UPDATED", event.count >= 2, let obj = event[1] as? [String: Any] else { return }
        let battery = obj["internalBattery"] as? [String: Any]
        let pointing = obj["pointing"] as? [String: Any]
        let operation = (obj["currentOperation"] ?? obj["operation"]) as? [String: Any]
        let capture = operation?["capture"] as? [String: Any]
        let sensors = obj["sensors"] as? [String: Any]
        let instrumentSettings = obj["settings"] as? [String: Any]
        let network = obj["network"] as? [String: Any]
        let filters = obj["filter"] as? [String: Any]
        let categories = (instrumentSettings?["storageFileCategories"] as? [String]).map {
            Set($0.compactMap(ScopeStorageCategory.init(rawValue:)))
        }
        let state = obj["state"] as? String ?? ""
        let previous = status
        status = ScopeStatus(reachable: true, state: state,
                             battery: battery?["chargeLevel"] as? Int ?? obj["battery"] as? Int,
                             pointingRA: pointing?["ra"] as? Double, pointingDec: pointing?["dec"] as? Double,
                             initialized: obj["initialized"] as? Bool,
                             observing: operation?["type"] as? String == "OBSERVATION" ||
                                        state.lowercased() == "observing",
                             temperature: sensors?["temperature"] as? Double,
                             humidity: sensors?["humidity"] as? Double,
                             dewpointDepression: sensors?["dewpointDepression"] as? Double,
                             defogStatus: sensors?["defogStatus"] as? String,
                             filter: (obj["filter"] as? String ?? filters?["type"] as? String ??
                                      filters?["name"] as? String)?.uppercased(),
                             model: obj["model"] as? String,
                             storage: categories,
                             stackingCount: capture?["stackingCount"] as? Int,
                             wifiBand: (network?["band"] as? String).flatMap(ScopeWiFiBand.init(rawValue:)))
        if ftpCapture != nil {
            if status.observing { captureObserved = true }
            else if captureObserved { finishFTP() }
        }
        if !previous.reachable { note(LS("Receiving telescope status.")) }
        if previous.state != state, !state.isEmpty { note(LS("Telescope state: {0}.", state)) }
        if previous.initialized != status.initialized, status.initialized == true { note(LS("Telescope initialized.")) }
        let ownsControl = obj["masterDeviceId"] as? String == deviceID
        if ownsControl != hasControl {
            note(ownsControl ? LS("Control granted.") : LS("Nebulist released control."))
        }
        hasControl = ownsControl
        if let id = obj["telescopeId"] as? String, let boot = obj["bootCount"] as? Int,
           let value = obj["challenge"] as? String, !value.isEmpty {
            let next = Challenge(telescopeId: id, bootCount: boot, challenge: value)
            if challenge != next {
                resetAuthorization()
                challenge = next
                refreshAuthorization()
            }
        }
    }

    func requestControl(_ take: Bool) async {
        guard let socket, connected else { return }
        let event = take ? "takeControl" : "releaseControl"
        do {
            try await socket.send(.string("42[\"message\",\"\(event)\"]"))
            note(take ? LS("Control requested.") : LS("Control release requested."))
        } catch { note(error.localizedDescription) }
    }

    private func resetAuthorization() {
        signing?.cancel()
        signing = nil
        signingID = UUID()
        signed = nil
        signerStatus = ""
    }

    func refreshAuthorization() {
        guard settings.useOpenStellinaSigner else { resetAuthorization(); return }
        guard let challenge, signing == nil, signed?.0 != challenge else { return }
        let id = UUID()
        signingID = id
        signerStatus = LS("Requesting authorization…")
        note(signerStatus)
        signing = Task {
            defer { if signingID == id { signing = nil } }
            do {
                let header = try await requestAuthorization(challenge)
                guard signingID == id, !Task.isCancelled else { throw CancellationError() }
                signed = (challenge, header)
                signerStatus = LS("Authorization ready")
                note(signerStatus)
                return header
            } catch {
                if signingID == id, !Task.isCancelled {
                    signerStatus = LS("Authorization unavailable")
                    note(error.localizedDescription)
                }
                throw error
            }
        }
    }

    private func authorization() async throws -> String {
        guard settings.useOpenStellinaSigner else { throw Fail(LS("Enable the OpenStellina signer first.")) }
        guard let challenge else { throw Fail(LS("Waiting for the telescope challenge.")) }
        if let signed, signed.0 == challenge { return signed.1 }
        refreshAuthorization()
        guard let signing else { throw Fail(LS("Authorization unavailable.")) }
        return try await signing.value
    }

    private func requestAuthorization(_ challenge: Challenge) async throws -> String {
        var endpoint = URLComponents()
        endpoint.scheme = "https"
        endpoint.host = "api.openstellina.uk"
        endpoint.path = "/generateStellinaAuth"
        endpoint.queryItems = [
            URLQueryItem(name: "challenge", value: challenge.challenge),
            URLQueryItem(name: "bootCount", value: String(challenge.bootCount)),
            URLQueryItem(name: "telescopeId", value: challenge.telescopeId)
        ]
        // Preserve literal plus signs if the signer uses form-style query decoding.
        endpoint.percentEncodedQuery = endpoint.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = endpoint.url else { throw Fail(LS("Invalid OpenStellina signer URL.")) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.timeoutInterval = 8
        let (data, response): (Data, URLResponse)
        do { (data, response) = try await URLSession.shared.data(for: request) }
        catch { throw Fail(LS("OpenStellina signer connection failed: {0}", error.localizedDescription)) }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw Fail(LS("OpenStellina signer returned HTTP {0}.", code)) }
        guard let header = try? JSONDecoder().decode(Signature.self, from: data), !header.authorizationHeader.isEmpty else {
            throw Fail(LS("OpenStellina signer returned no authorization."))
        }
        return header.authorizationHeader
    }

    @discardableResult
    func command(_ path: String, body: [String: Any] = [:], beforeSend: () -> Bool = { true }) async -> Bool {
        guard canCommand, !busy, let base, let socket,
              settings.host.trimmingCharacters(in: .whitespacesAndNewlines) == configuredHost else {
            note(LS("Command unavailable. Check the connection, telescope control and signer setting."))
            return false
        }
        busy = true
        defer { busy = false }
        do {
            let auth = try await authorization()
            guard self.socket === socket, canCommand, !Task.isCancelled, beforeSend() else { return false }
            var req = URLRequest(url: base.appendingPathComponent(path))
            req.timeoutInterval = 45
            req.httpMethod = "POST"
            req.setValue(auth, forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            note(LS("Sending telescope command {0}…", path))
            let (data, resp): (Data, URLResponse)
            do {
                (data, resp) = try await URLSession.shared.data(for: req)
            } catch let error as URLError where error.code == .timedOut {
                note(LS("No reply to {0} within 45 seconds. The command may have run; check the telescope before repeating it.", path))
                return false
            } catch {
                note(LS("Telescope command {0}: {1}", path, error.localizedDescription))
                return false
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code) else {
                if code == 401 || code == 403 { resetAuthorization(); refreshAuthorization() }
                throw Fail(LS("Telescope command {0} returned HTTP {1}.", path, code))
            }
            if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               obj["success"] as? Bool == false {
                throw Fail(LS("The telescope rejected {0}. Check its state.", path))
            }
            note(LS("Telescope accepted {0}.", path))
            if path == "general/stopObservation" || path == "general/park" { finishFTP() }
            return true
        } catch {
            note(error.localizedDescription)
            return false
        }
    }

    func switchWiFiBand(_ band: ScopeWiFiBand, whileIdle: () -> Bool) async -> Bool {
        guard !status.observing, whileIdle() else { return false }
        return await command("network/switchFrequency", body: ["band": band.rawValue]) {
            !self.status.observing && whileIdle()
        }
    }

    func applyStorage(_ categories: Set<ScopeStorageCategory>) async -> Bool {
        await command("app/setSettings", body: ["storageFileCategories": categories.map(\.rawValue).sorted()])
    }

    @discardableResult
    func observe(ra: Double, dec: Double, name: String, framing: Framing,
                 beforeSend: () -> Bool = { true }) async -> Bool {
        guard framing.validCapture, beforeSend() else {
            note(LS("Capture settings or conditions are invalid."))
            return false
        }
        guard !captureFTPPreparation else { return false }
        captureFTPPreparation = true
        defer { captureFTPPreparation = false }
        let model = settings.model
        var instrument: [String: Any] = [:]
        if model.supportsDithering { instrument["enableDithering"] = framing.dithering && !framing.usesCovalENS }
        var session: ScopeFTPCapture?
        if model.supportsFTPPreview {
            let host = configuredHost
            let project = ProjectManager.shared.current
            var mode = settings.captureDownload
            if mode != .off, project == nil {
                note(LS("Save or open a project to enable automatic capture downloads."))
                mode = .off
            }
            if mode.includesStack && !(framing.stacking || framing.usesCovalENS) {
                note(LS("Final TIFF download requires live stacking."))
                mode = mode == .both ? .subs : .off
            }
            if let storage = status.storage {
                var wanted = storage
                wanted.insert(.output)
                wanted.formUnion(mode.storage)
                if wanted != storage { instrument["storageFileCategories"] = wanted.map(\.rawValue).sorted() }
            } else {
                note(LS("Storage settings not reported. Enable JPEG and the selected download format on the telescope."))
            }
            do {
                let names = try await Task.detached(priority: .utility) {
                    try ScopeFTP.names(host: host, in: "/user/")
                }.value
                session = ScopeFTPCapture(host: host, name: name, existing: Set(names),
                                         project: project, download: mode)
            } catch {
                note(LS("Could not read the observation folders: {0}", error.localizedDescription))
            }
        }
        guard !Task.isCancelled, beforeSend() else { return false }
        if !instrument.isEmpty {
            guard await command("app/setSettings", body: instrument, beforeSend: beforeSend) else { return false }
        }
        let mosaic = framing.usesCovalENS
        var body: [String: Any] = [
            "ra": ra, "de": dec, "isJ2000": true, "rot": mosaic ? framing.angle : 0,
            "objectId": name, "objectName": name,
            "gain": Int(framing.gain.rounded()), "exposureMicroSec": Int((framing.exposure * 1_000_000).rounded()),
            "doStacking": mosaic || framing.stacking, "observationType": "STANDARD", "algorithm": "AUTO",
            "store": ["state": "NON_RESUMABLE"], "targetType": "MANUAL"
        ]
        if mosaic {
            let field = framing.field(for: model)
            body["mosaic"] = ["widthDegree": field.w, "heightDegree": field.h]
        }
        if let session { beginFTP(session) }
        let accepted = await command("general/startObservation", body: body, beforeSend: beforeSend)
        if !accepted && !captureObserved {
            previewTask?.cancel()
            previewTask = nil
            ftpCapture = nil
            previewStatus = LS("Capture start was not confirmed.")
        }
        return accepted
    }

    private func beginFTP(_ session: ScopeFTPCapture) {
        previewTask?.cancel()
        ftpCapture = session
        captureFolder = nil
        captureObserved = false
        previewImage = nil
        previewStatus = LS("Waiting for the observation folder…")
        previewTask = Task { [weak self] in
            var folder: String?
            var previous: Data?
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    if folder == nil {
                        folder = try await Task.detached(priority: .utility) { try session.observation() }.value
                    }
                    guard !Task.isCancelled else { return }
                    self.captureFolder = folder
                    if let observation = folder {
                        let jpeg = try await Task.detached(priority: .utility) {
                            guard let pictures = try ScopeFTP.imageFolder(host: session.host, observation: observation) else {
                                return nil as (data: Data, name: String)?
                            }
                            return try ScopeFTP.latestJPEG(host: session.host, folder: pictures)
                        }.value
                        guard !Task.isCancelled else { return }
                        if let jpeg, jpeg.data != previous, let image = NSImage(data: jpeg.data) {
                            previous = jpeg.data
                            self.previewImage = image
                            self.previewStatus = jpeg.name
                        } else if previous == nil {
                            self.previewStatus = LS("Waiting for a stacked JPEG…")
                        }
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    self.previewStatus = error.localizedDescription
                }
                try? await Task.sleep(nanoseconds: 10_000_000_000)
            }
        }
    }

    private func finishFTP() {
        guard let session = ftpCapture else { return }
        let knownFolder = captureFolder
        ftpCapture = nil
        captureFolder = nil
        captureObserved = false
        previewTask?.cancel()
        previewTask = nil
        previewStatus = LS("Capture finished.")
        guard session.download != .off, session.project != nil else { return }
        note(LS("Waiting for {0} capture files…", session.name))
        Task {
            var lastFailure: String?
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            for _ in 0..<12 {
                do {
                    let count = try await Task.detached(priority: .utility) { () -> Int? in
                        guard let folder = try knownFolder ?? session.observation() else { return nil }
                        return try ScopeFTP.download(session, observation: folder)
                    }.value
                    if let count {
                        note(LS("Saved {0} capture files for {1} in the project.", count, session.name))
                        return
                    }
                } catch {
                    lastFailure = error.localizedDescription
                }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
            note(LS("Automatic download could not finish for {0}: {1}", session.name,
                    lastFailure ?? LS("expected files were not found")))
        }
    }

    @discardableResult
    func initialize(observer: Observer, beforeSend: () -> Bool = { true }) async -> Bool {
        await command("general/startAutoInit", body: [
            "longitude": observer.longitude, "latitude": observer.latitude,
            "time": Int64(Date().timeIntervalSince1970 * 1000),
            "observatoryId": UUID().uuidString, "observatoryName": "Nebulist", "skipAutoFocus": false
        ], beforeSend: beforeSend)
    }

    struct Fail: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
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
