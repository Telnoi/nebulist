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

/// Looks on GitHub for a newer release and points to its page. Nothing is downloaded or installed: the
/// user downloads the new version from the release page, as the first time.
@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    /// The repository whose releases are checked.
    static let repo = "Telnoi/nebulist"
    static let autoKey = "updateCheckAutomatic"
    static let lastKey = "updateCheckLast"
    static let skipKey = "updateCheckSkipVersion"

    @Published private(set) var checking = false
    /// Result of the last check, shown in Settings.
    @Published private(set) var lastResult: String?

    private init() {}

    struct Release {
        let version: String
        let page: URL
        let title: String
    }

    /// At launch: once a day at most, when switched on (it is by default). Quiet unless there is a new version.
    func checkAtLaunch() async {
        let d = UserDefaults.standard
        if d.object(forKey: Self.autoKey) != nil && !d.bool(forKey: Self.autoKey) { return }
        if let last = d.object(forKey: Self.lastKey) as? Date, Date().timeIntervalSince(last) < 20 * 3600 { return }
        try? await Task.sleep(nanoseconds: 4_000_000_000)   // let the window settle first
        await check(manual: false)
    }

    /// Asks GitHub for the latest release. `manual`: also says when there is nothing new, or what went wrong.
    func check(manual: Bool) async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        do {
            let latest = try await Self.latestRelease()
            UserDefaults.standard.set(Date(), forKey: Self.lastKey)
            let current = Credits.shortVersion
            if Self.compare(latest.version, current) > 0 {
                lastResult = LS("Nebulist {0} is available (you have {1}).", latest.version, current)
                if !manual, UserDefaults.standard.string(forKey: Self.skipKey) == latest.version { return }
                offer(latest, current: current, manual: manual)
            } else {
                lastResult = LS("Nebulist {0} is the latest version.", current)
                if manual { info(lastResult ?? "") }
            }
        } catch {
            lastResult = LS("Could not check for updates: {0}", error.localizedDescription)
            if manual { info(lastResult ?? "") }
        }
    }

    // MARK: GitHub

    private struct ReleaseJSON: Decodable {
        let tag_name: String
        let html_url: String
        let name: String?
        let draft: Bool?
        let prerelease: Bool?
    }

    private struct CheckError: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    static func latestRelease() async throws -> Release {
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else {
            throw CheckError(text: "bad address")
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Nebulist/\(Credits.shortVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            throw CheckError(text: code == 404 ? LS("No release found on GitHub.") : LS("GitHub answered with status {0}.", code))
        }
        let r = try JSONDecoder().decode(ReleaseJSON.self, from: data)
        guard let page = URL(string: r.html_url) else { throw CheckError(text: "bad release page") }
        let version = r.tag_name.hasPrefix("v") || r.tag_name.hasPrefix("V") ? String(r.tag_name.dropFirst()) : r.tag_name
        return Release(version: version, page: page, title: r.name ?? "Nebulist \(version)")
    }

    /// Compares version numbers part by part (1.10.0 is newer than 1.9.2): > 0 when `a` is newer.
    static func compare(_ a: String, _ b: String) -> Int {
        func parts(_ s: String) -> [Int] {
            s.split(whereSeparator: { $0 == "." || $0 == "-" || $0 == " " }).map { Int($0.filter(\.isNumber)) ?? 0 }
        }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q ? 1 : -1 }
        }
        return 0
    }

    // MARK: Messages

    private func offer(_ r: Release, current: String, manual: Bool) {
        let alert = NSAlert()
        alert.messageText = LS("Nebulist {0} is available", r.version)
        alert.informativeText = LS("You have version {0}. The release page on GitHub lists what is new and has the download; install it as before (move it to Applications, replacing the old one). Your settings and projects are kept.", current)
        alert.addButton(withTitle: LS("Open Release Page"))
        alert.addButton(withTitle: LS("Later"))
        if !manual { alert.addButton(withTitle: LS("Skip This Version")) }
        switch alert.runModal() {
        case .alertFirstButtonReturn: NSWorkspace.shared.open(r.page)
        case .alertThirdButtonReturn: UserDefaults.standard.set(r.version, forKey: Self.skipKey)
        default: break
        }
    }

    private func info(_ text: String) {
        let alert = NSAlert()
        alert.messageText = LS("Check for Updates")
        alert.informativeText = text
        alert.addButton(withTitle: LS("OK"))
        alert.runModal()
    }
}

/// Settings → General: the update check.
struct UpdateSettingsSection: View {
    @ObservedObject private var updates = UpdateChecker.shared
    @AppStorage(UpdateChecker.autoKey) private var automatic = true

    var body: some View {
        Section {
            Toggle(LS("Check for updates automatically"), isOn: $automatic)
            HStack {
                Button(LS("Check Now")) { Task { await updates.check(manual: true) } }
                    .disabled(updates.checking)
                if updates.checking { ProgressView().controlSize(.small) }
                Spacer(minLength: 0)
            }
            if let r = updates.lastResult {
                Text(r).font(.callout).foregroundStyle(.secondary)
            }
        } header: {
            Text(LS("Updates"))
        } footer: {
            Text(LS("Once a day at most, Nebulist asks GitHub whether a newer version has been released and, if so, offers to open its release page. Nothing is downloaded or installed automatically, and nothing about you or your images is sent."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
