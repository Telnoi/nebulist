// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation
import AppKit
import SwiftUI

// MARK: - Local AI model (llama.cpp + an open GGUF model)
//
// The Signature builder's designs come from a small open language model that runs on this computer
// with llama.cpp: Qwen2.5 1.5B Instruct (Apache-2.0), 4-bit, about 1.1 GB. Nothing depends on the OS
// version or on Apple Intelligence: llama.cpp and GGUF models run on macOS (Intel and Apple Silicon),
// Windows and Linux alike. After a one-time download nothing leaves the computer.
//
// llama.cpp's `llama-server` is used: from Homebrew (`brew install llama.cpp`) if installed, from a path
// set by the user, or downloaded once from the official ggml-org/llama.cpp releases on GitHub. It is
// started for a request on a local port (127.0.0.1 only), its answer is forced to valid JSON by a JSON
// schema, and it is stopped again afterwards.

enum LocalAI {
    static let modelName = "Qwen2.5 1.5B Instruct (Q4_K_M)"
    static let modelFileName = "qwen2.5-1.5b-instruct-q4_k_m.gguf"
    static let modelURL = URL(string: "https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct-GGUF/resolve/main/qwen2.5-1.5b-instruct-q4_k_m.gguf")!
    static let modelBytes: Int64 = 1_120_000_000

    static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("DracoSHO/LocalAI", isDirectory: true)
    }
    static var modelFile: URL { folder.appendingPathComponent(modelFileName) }
    static var modelInstalled: Bool {
        let size = (try? FileManager.default.attributesOfItem(atPath: modelFile.path)[.size] as? Int64) ?? 0
        return size > 500_000_000
    }

    /// Path set by the user (empty = automatic).
    static var customServerPath: String {
        get { UserDefaults.standard.string(forKey: "llamaServerPath") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "llamaServerPath") }
    }

    /// llama-server: the user's path, then the downloaded copy, then Homebrew.
    static var serverPath: String? {
        let fm = FileManager.default
        let custom = customServerPath.trimmingCharacters(in: .whitespaces)
        if !custom.isEmpty, fm.isExecutableFile(atPath: custom) { return custom }
        if let local = findServer(in: folder.appendingPathComponent("llama.cpp")) { return local }
        for p in ["/opt/homebrew/bin/llama-server", "/usr/local/bin/llama-server"] where fm.isExecutableFile(atPath: p) {
            return p
        }
        return nil
    }

    static var ready: Bool { modelInstalled && serverPath != nil }

    static func findServer(in dir: URL) -> String? {
        guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { return nil }
        for case let u as URL in e where u.lastPathComponent == "llama-server" {
            if FileManager.default.isExecutableFile(atPath: u.path) { return u.path }
        }
        return nil
    }

    // MARK: Running

    struct ServerError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Starts llama-server, sends one chat request whose answer must follow `schema`, stops the server.
    static func chat(system: String, user: String, schema: [String: Any], temperature: Double = 0.9,
                     maxTokens: Int = 1800) async throws -> String {
        guard let server = serverPath else { throw ServerError(message: LS("llama.cpp (llama-server) is not installed.")) }
        guard modelInstalled else { throw ServerError(message: LS("The local AI model is not installed.")) }
        let port = Int.random(in: 20_000...45_000)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: server)
        process.currentDirectoryURL = URL(fileURLWithPath: server).deletingLastPathComponent()
        process.arguments = ["-m", modelFile.path, "--host", "127.0.0.1", "--port", String(port),
                             "-c", "4096", "-ngl", "99"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        return try await withTaskCancellationHandler {
            let base = URL(string: "http://127.0.0.1:\(port)")!
            // wait until the model is loaded (/health answers 200)
            let deadline = Date().addingTimeInterval(180)
            var up = false
            while Date() < deadline {
                try Task.checkCancellation()
                guard process.isRunning else {
                    throw ServerError(message: LS("llama-server stopped while loading the model (exit code {0}).", process.terminationStatus))
                }
                var req = URLRequest(url: base.appendingPathComponent("health"))
                req.timeoutInterval = 2
                if let (_, resp) = try? await URLSession.shared.data(for: req),
                   (resp as? HTTPURLResponse)?.statusCode == 200 { up = true; break }
                try await Task.sleep(nanoseconds: 300_000_000)
            }
            guard up else { throw ServerError(message: LS("The local AI model did not start within 3 minutes.")) }
            let body: [String: Any] = [
                "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
                "temperature": temperature,
                "top_p": 0.95,
                "seed": Int.random(in: 1...1_000_000),
                "max_tokens": maxTokens,
                "response_format": ["type": "json_object", "schema": schema],
            ]
            var req = URLRequest(url: base.appendingPathComponent("v1/chat/completions"))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.timeoutInterval = 300
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                throw ServerError(message: LS("The local AI model returned an error: ") + String(decoding: data.prefix(300), as: UTF8.self))
            }
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = obj["choices"] as? [[String: Any]],
                  let msg = choices.first?["message"] as? [String: Any],
                  let content = msg["content"] as? String else {
                throw ServerError(message: LS("Unexpected answer from the local AI model."))
            }
            return content
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}

// MARK: - Installation (one-time download)

@MainActor
final class LocalAIInstaller: ObservableObject {
    static let shared = LocalAIInstaller()
    @Published private(set) var progress: Double?
    @Published private(set) var status: String?
    @Published private(set) var revision = 0

    var installing: Bool { progress != nil }

    /// Downloads what is missing: llama.cpp (unless found) and the model.
    func install() async {
        guard !installing else { return }
        progress = 0
        defer { progress = nil; revision += 1 }
        let job = Jobs.shared.begin(LS("Installing the local AI model"))
        defer { Jobs.shared.end(job) }
        do {
            try FileManager.default.createDirectory(at: LocalAI.folder, withIntermediateDirectories: true)
            if LocalAI.serverPath == nil {
                status = LS("Downloading llama.cpp…")
                try await installServer(job)
            }
            if !LocalAI.modelInstalled {
                status = LS("Downloading {0} (about 1.1 GB)…", LocalAI.modelName)
                let tmp = try await download(LocalAI.modelURL, job: job, from: 0.1, to: 1)
                try? FileManager.default.removeItem(at: LocalAI.modelFile)
                try FileManager.default.moveItem(at: tmp, to: LocalAI.modelFile)
            }
            status = LocalAI.ready ? "Local AI model installed." : "Installation incomplete."
        } catch {
            status = job.cancelled ? "Installation stopped with Esc." : "Installation failed: \(error.localizedDescription)"
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: LocalAI.folder)
        status = LS("Local AI model removed.")
        revision += 1
    }

    /// The newest llama.cpp release for this Mac (official ggml-org builds).
    private func installServer(_ job: Jobs.Token) async throws {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/ggml-org/llama.cpp/releases?per_page=10")!)
        req.setValue("Nebulist", forHTTPHeaderField: "User-Agent")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, _) = try await URLSession.shared.data(for: req)
        #if arch(arm64)
        let arch = "macos-arm64"
        #else
        let arch = "macos-x64"
        #endif
        guard let releases = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw LocalAI.ServerError(message: LS("Could not read the llama.cpp releases from GitHub."))
        }
        var asset: (name: String, url: URL)?
        for r in releases {
            for a in (r["assets"] as? [[String: Any]]) ?? [] {
                if let n = a["name"] as? String, n.contains("bin-\(arch)"), n.hasSuffix(".tar.gz") || n.hasSuffix(".zip"),
                   let s = a["browser_download_url"] as? String, let u = URL(string: s) {
                    asset = (n, u); break
                }
            }
            if asset != nil { break }
        }
        guard let asset else { throw LocalAI.ServerError(message: LS("No llama.cpp build for this Mac ({0}) found on GitHub.", arch)) }
        let file = try await download(asset.url, job: job, from: 0, to: 0.1)
        let dest = LocalAI.folder.appendingPathComponent("llama.cpp", isDirectory: true)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let p = Process()
        if asset.name.hasSuffix(".zip") {
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            p.arguments = ["-x", "-k", file.path, dest.path]
        } else {
            p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            p.arguments = ["-xzf", file.path, "-C", dest.path]
        }
        try p.run()
        p.waitUntilExit()
        try? FileManager.default.removeItem(at: file)
        guard p.terminationStatus == 0, LocalAI.findServer(in: dest) != nil else {
            throw LocalAI.ServerError(message: LS("The llama.cpp download could not be unpacked."))
        }
    }

    /// Downloads to a temporary file, reporting progress between `from` and `to`; Esc cancels.
    private func download(_ url: URL, job: Jobs.Token, from: Double, to: Double) async throws -> URL {
        var cancel: (() -> Void)?
        let result: URL = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            let once = ResumeOnce(cont)
            var req = URLRequest(url: url)
            req.setValue("Nebulist", forHTTPHeaderField: "User-Agent")
            let task = URLSession.shared.downloadTask(with: req) { tmp, resp, err in
                if let err { once.resume(.failure(err)); return }
                guard let tmp, (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false else {
                    once.resume(.failure(LocalAI.ServerError(message: LS("Download failed: {0}", url.lastPathComponent)))); return
                }
                // the temporary file is removed when this handler returns: keep it
                let keep = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
                do { try FileManager.default.moveItem(at: tmp, to: keep); once.resume(.success(keep)) }
                catch { once.resume(.failure(error)) }
            }
            cancel = { task.cancel(); once.resume(.failure(AbortError())) }
            job.addCancel { cancel?() }
            let poll = Timer(timeInterval: 0.3, repeats: true) { [weak self] t in
                if task.state == .completed || task.state == .canceling { t.invalidate(); return }
                let f = task.progress.fractionCompleted
                Task { @MainActor in self?.progress = from + (to - from) * f }
            }
            RunLoop.main.add(poll, forMode: .common)
            task.resume()
        }
        return result
    }
}

// MARK: - Settings section

struct LocalAISettingsSection: View {
    @ObservedObject private var installer = LocalAIInstaller.shared
    @State private var serverPath = LocalAI.customServerPath
    @State private var confirmRemove = false

    var body: some View {
        let _ = installer.revision
        Section {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: LocalAI.ready ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(LocalAI.ready ? .green : .orange)
                Text(LocalAI.ready ? LS("Installed: {0} with llama.cpp.", LocalAI.modelName)
                                   : LS("Not installed. The Signature builder uses its simple built-in generator."))
                Spacer()
            }
            if let p = installer.progress {
                ProgressView(value: p) { Text(installer.status ?? LS("Installing…")).font(.caption) }
                Text(LS("Press Esc to stop.")).font(.caption).foregroundStyle(.secondary)
            } else {
                HStack {
                    if !LocalAI.ready {
                        Button(LS("Download and install (about 1.2 GB)")) { Task { await installer.install() } }
                            .buttonStyle(.borderedProminent)
                    }
                    if LocalAI.modelInstalled || LocalAI.findServer(in: LocalAI.folder) != nil {
                        Button(LS("Remove…")) { confirmRemove = true }
                    }
                    Button(LS("Show in Finder")) {
                        try? FileManager.default.createDirectory(at: LocalAI.folder, withIntermediateDirectories: true)
                        NSWorkspace.shared.activateFileViewerSelecting([LocalAI.folder])
                    }
                    Spacer()
                }
                if let s = installer.status { Text(s).font(.caption).foregroundStyle(.secondary) }
            }
            HStack {
                TextField(LS("llama-server path (empty = automatic)"), text: $serverPath)
                    .font(.system(.callout, design: .monospaced))
                    .onChange(of: serverPath) { LocalAI.customServerPath = $0 }
                InfoButton(text: LS("Leave empty to use the downloaded llama.cpp, or Homebrew's (brew install llama.cpp) if you have it. Or enter the full path of another llama-server, for example your own build."))
            }
            Text(LS("Engine: ") + (LocalAI.serverPath ?? "not found") + LS("\nModel: ") + (LocalAI.modelInstalled ? LocalAI.modelFile.path : "not installed"))
                .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
        } header: {
            Text(LS("Local AI model (Signature builder)"))
        } footer: {
            Text(LS("A small open neural network ({0}, Apache-2.0, from Hugging Face) that runs on this computer with llama.cpp (official ggml-org builds from GitHub; skipped if Homebrew's llama.cpp is installed). It turns a style description into signature designs, works offline after the download and does not need Apple Intelligence.", LocalAI.modelName))
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .alert(LS("Remove the local AI model?"), isPresented: $confirmRemove) {
            Button(LS("Remove"), role: .destructive) { installer.remove() }
            Button(LS("Cancel"), role: .cancel) {}
        } message: {
            Text(LS("The downloaded model and llama.cpp (about 1.2 GB) are deleted. The Signature builder then uses its built-in generator until you install it again."))
        }
    }
}
