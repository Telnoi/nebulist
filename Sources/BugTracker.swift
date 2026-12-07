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
import Security

// MARK: - Bug tracker (GitHub issues)
//
// The issues of Nebulist's GitHub repository, read and written through the GitHub REST API. Anyone can
// read them; reporting a bug or commenting needs a GitHub sign-in, done with GitHub's device flow: the
// user enters a short code on github.com in their own browser, so Nebulist never sees a password. The
// sign-in is kept in the Keychain. Whoever owns the repository (or has admin rights on it) also gets the
// maintenance actions: close / reopen, labels, assign, lock.

struct GHUser: Codable, Hashable { let login: String }
struct GHLabel: Codable, Hashable { let name: String; let color: String }
struct GHIssue: Codable, Identifiable, Hashable {
    struct PR: Codable, Hashable { let url: String? }
    let id: Int
    let number: Int
    let title: String
    let body: String?
    let state: String
    let state_reason: String?
    let user: GHUser
    let labels: [GHLabel]
    let assignees: [GHUser]?
    let comments: Int
    let created_at: String
    let updated_at: String
    let html_url: String
    let locked: Bool
    let pull_request: PR?
}
struct GHComment: Codable, Identifiable, Hashable {
    let id: Int
    let user: GHUser
    let body: String?
    let created_at: String
}

/// The sign-in token, kept in the Keychain (never in the preferences).
enum GitHubKeychain {
    private static let service = "Nebulist GitHub"
    private static let account = "token"

    static func read() -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func save(_ token: String) {
        delete()
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecValueData as String: Data(token.utf8)]
        SecItemAdd(q as CFDictionary, nil)
    }

    static func delete() {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account]
        SecItemDelete(q as CFDictionary)
    }
}

@MainActor final class BugTracker: ObservableObject {
    static let shared = BugTracker()
    static let defaultRepo = "Telnoi/nebulist"

    /// owner/name of the repository.
    @Published var repo: String { didSet { UserDefaults.standard.set(repo, forKey: "bugTrackerRepo") } }
    /// Client ID of the GitHub OAuth app used for the device-flow sign-in (no secret is needed).
    @Published var clientID: String { didSet { UserDefaults.standard.set(clientID, forKey: "bugTrackerClientID") } }

    @Published var issues: [GHIssue] = []
    @Published var showClosed = false
    @Published var search = ""
    @Published var selected: GHIssue?
    @Published var comments: [GHComment] = []
    @Published var repoLabels: [GHLabel] = []
    @Published var login: String?
    @Published var isAdmin = false
    @Published var busy: String?
    @Published var status: String?
    /// Device flow in progress: the code to enter on github.com.
    @Published var userCode: String?
    @Published var verificationURL: URL?

    /// Read from the Keychain only when the bug tracker first needs it (not at launch), so macOS asks
    /// for Keychain access only when the bug tracker is used.
    private lazy var token: String? = GitHubKeychain.read()
    private var signInTask: Task<Void, Never>?

    private init() {
        repo = UserDefaults.standard.string(forKey: "bugTrackerRepo") ?? Self.defaultRepo
        clientID = UserDefaults.standard.string(forKey: "bugTrackerClientID") ?? ""
    }

    var owner: String { String(repo.split(separator: "/").first ?? "") }
    var signedIn: Bool { token != nil && login != nil }

    var shown: [GHIssue] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return issues }
        return issues.filter {
            $0.title.lowercased().contains(q) || ($0.body ?? "").lowercased().contains(q) || "#\($0.number)" == q
                || $0.labels.contains { $0.name.lowercased().contains(q) }
        }
    }

    // MARK: Requests

    struct APIError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private func request(_ path: String, method: String = "GET", body: Any? = nil) async throws -> Data {
        guard let url = URL(string: "https://api.github.com" + path) else { throw APIError(message: "Bad address") }
        // always ask GitHub itself: its lists are marked cacheable for a minute, so a cached answer would
        // hide a report that was just sent, a change of state, or a refresh
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 30)
        r.httpMethod = method
        r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        r.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        r.setValue("Nebulist", forHTTPHeaderField: "User-Agent")
        if let token { r.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let body {
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await URLSession.shared.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String ?? "HTTP \(code)"
            if code == 401 { signOut() }
            throw APIError(message: LS("GitHub refused the request ({0}): {1}", code, msg))
        }
        return data
    }

    private func run(_ what: String, _ work: @escaping () async throws -> Void) {
        busy = what
        status = nil
        Task {
            do { try await work() } catch { status = error.localizedDescription }
            busy = nil
        }
    }

    // MARK: Reading

    func refresh() {
        run(LS("Loading issues…")) { [self] in try await loadIssues() }
    }

    /// Loads the open or closed issues (and the labels once).
    private func loadIssues() async throws {
        if token != nil, login == nil { try await loadUser() }
        let state = showClosed ? "closed" : "open"
        let data = try await request("/repos/\(repo)/issues?state=\(state)&per_page=100&sort=updated")
        let all = try JSONDecoder().decode([GHIssue].self, from: data)
        var list = all.filter { $0.pull_request == nil }
        // GitHub's list can lag a moment behind a change: keep the selected issue in it when it belongs there
        if let s = selected, (s.state == "closed") == showClosed, !list.contains(where: { $0.id == s.id }) {
            list.insert(s, at: 0)
        }
        issues = list
        if let s = selected { selected = issues.first { $0.id == s.id } ?? s }
        if repoLabels.isEmpty, let ld = try? await request("/repos/\(repo)/labels?per_page=100") {
            repoLabels = (try? JSONDecoder().decode([GHLabel].self, from: ld)) ?? []
        }
    }

    private func loadComments(_ issue: GHIssue) async throws {
        let data = try await request("/repos/\(repo)/issues/\(issue.number)/comments?per_page=100")
        comments = try JSONDecoder().decode([GHComment].self, from: data)
    }

    func open(_ issue: GHIssue) {
        selected = issue
        comments = []
        run(LS("Loading comments…")) { [self] in
            let data = try await request("/repos/\(repo)/issues/\(issue.number)/comments?per_page=100")
            comments = try JSONDecoder().decode([GHComment].self, from: data)
        }
    }

    private func loadUser() async throws {
        let u = try JSONDecoder().decode(GHUser.self, from: try await request("/user"))
        login = u.login
        isAdmin = u.login.lowercased() == owner.lowercased()
        if !isAdmin, let d = try? await request("/repos/\(repo)"),
           let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let perm = j["permissions"] as? [String: Any] {
            isAdmin = (perm["admin"] as? Bool) == true || (perm["maintain"] as? Bool) == true
        }
    }

    // MARK: Signing in (GitHub device flow)

    /// The client ID of the Nebulist GitHub OAuth app, built into the app so users can sign in without any
    /// setup. A client ID entered in the sign-in settings takes its place.
    static let builtInClientID = ""

    /// The client ID used to sign in: the one entered in the settings, else the built-in one.
    var effectiveClientID: String {
        let own = clientID.trimmingCharacters(in: .whitespaces)
        return own.isEmpty ? Self.builtInClientID : own
    }
    var canSignIn: Bool { !effectiveClientID.isEmpty }

    func signIn() {
        let id = effectiveClientID
        guard !id.isEmpty else {
            status = LS("Enter the client ID of the Nebulist GitHub app first (Sign-in settings below).")
            return
        }
        signInTask?.cancel()
        signInTask = Task {
            busy = LS("Signing in with GitHub…")
            defer { busy = nil; userCode = nil; verificationURL = nil }
            do {
                let start = try await form("https://github.com/login/device/code", ["client_id": id, "scope": "public_repo"])
                guard let device = start["device_code"] as? String, let code = start["user_code"] as? String,
                      let uri = start["verification_uri"] as? String else {
                    throw APIError(message: (start["error_description"] as? String) ?? LS("GitHub did not start the sign-in."))
                }
                userCode = code
                verificationURL = URL(string: uri)
                if let u = verificationURL { NSWorkspace.shared.open(u) }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(code, forType: .string)
                var interval = UInt64((start["interval"] as? Int) ?? 5)
                let deadline = Date().addingTimeInterval(Double((start["expires_in"] as? Int) ?? 900))
                while Date() < deadline {
                    try await Task.sleep(nanoseconds: interval * 1_000_000_000)
                    let r = try await form("https://github.com/login/oauth/access_token",
                                           ["client_id": id, "device_code": device,
                                            "grant_type": "urn:ietf:params:oauth:grant-type:device_code"])
                    if let t = r["access_token"] as? String {
                        token = t
                        GitHubKeychain.save(t)
                        try await loadUser()
                        status = LS("Signed in as {0}.", login ?? "")
                        return
                    }
                    switch r["error"] as? String {
                    case "authorization_pending": continue
                    case "slow_down": interval += 5
                    case "access_denied": throw APIError(message: LS("The sign-in was declined on GitHub."))
                    case "expired_token": throw APIError(message: LS("The code expired. Sign in again."))
                    default: throw APIError(message: (r["error_description"] as? String) ?? LS("GitHub did not complete the sign-in."))
                    }
                }
                throw APIError(message: LS("The code expired. Sign in again."))
            } catch is CancellationError {
            } catch {
                status = error.localizedDescription
            }
        }
    }

    func cancelSignIn() { signInTask?.cancel() }

    func signOut() {
        token = nil
        login = nil
        isAdmin = false
        GitHubKeychain.delete()
    }

    private func form(_ url: String, _ fields: [String: String]) async throws -> [String: Any] {
        var r = URLRequest(url: URL(string: url)!)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var c = URLComponents()
        c.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        r.httpBody = (c.percentEncodedQuery ?? "").data(using: .utf8)
        let (data, _) = try await URLSession.shared.data(for: r)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    // MARK: Writing

    /// Details added under a report, so the maintainer knows the setup.
    static func systemInfo(step: String?) -> String {
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        var machine = [CChar](repeating: 0, count: max(1, size))
        sysctlbyname("hw.machine", &machine, &size, nil, 0)
        let mem = ProcessInfo.processInfo.physicalMemory / 1_073_741_824
        var lines = ["Nebulist \(Credits.shortVersion)", "macOS \(os)", "\(String(cString: machine)), \(mem) GB RAM",
                     "Language: \(Lang.isGerman ? "German" : "English")"]
        if let step { lines.append("Step: \(step)") }
        return lines.joined(separator: "\n")
    }

    func report(title: String, body: String, info: String, log: [String]?, then done: @escaping (Bool) -> Void) {
        run(LS("Sending the report…")) { [self] in
            var text = body + "\n\n---\n**System**\n```\n" + info + "\n```"
            if let log, !log.isEmpty { text += "\n<details><summary>Log (last \(log.count) lines)</summary>\n\n```\n" + log.joined(separator: "\n") + "\n```\n</details>" }
            let d = try await request("/repos/\(repo)/issues", method: "POST", body: ["title": title, "body": text, "labels": ["bug"]])
            let issue = try JSONDecoder().decode(GHIssue.self, from: d)
            done(true)
            // show it at once, then load the list and its (empty) comments in this same job
            showClosed = false
            selected = issue
            comments = []
            if !issues.contains(where: { $0.id == issue.id }) { issues.insert(issue, at: 0) }
            try await loadIssues()
            try await loadComments(issue)
            status = LS("Reported as #{0}. Thank you!", issue.number)
        }
    }

    func comment(_ text: String) {
        guard let s = selected else { return }
        run(LS("Sending the comment…")) { [self] in
            _ = try await request("/repos/\(repo)/issues/\(s.number)/comments", method: "POST", body: ["body": text])
            try await loadComments(s)
        }
    }

    // MARK: Maintenance (repository owner / admins)

    private func patch(_ fields: [String: Any]) {
        guard let s = selected else { return }
        run(LS("Updating #{0}…", s.number)) { [self] in
            let d = try await request("/repos/\(repo)/issues/\(s.number)", method: "PATCH", body: fields)
            selected = try JSONDecoder().decode(GHIssue.self, from: d)
            try await loadIssues()
        }
    }

    func close(completed: Bool) { patch(["state": "closed", "state_reason": completed ? "completed" : "not_planned"]) }
    func reopen() { patch(["state": "open", "state_reason": "reopened"]) }
    func toggleLabel(_ name: String) {
        guard let s = selected else { return }
        var names = s.labels.map(\.name)
        if let i = names.firstIndex(of: name) { names.remove(at: i) } else { names.append(name) }
        patch(["labels": names])
    }
    func assignToMe() {
        guard let me = login else { return }
        patch(["assignees": [me]])
    }
    func unassign() { patch(["assignees": [String]()]) }

    func setLocked(_ lock: Bool) {
        guard let s = selected else { return }
        run(lock ? LS("Locking #{0}…", s.number) : LS("Unlocking #{0}…", s.number)) { [self] in
            _ = try await request("/repos/\(repo)/issues/\(s.number)/lock", method: lock ? "PUT" : "DELETE")
            refresh()
        }
    }
}

// MARK: - Window

struct BugTrackerView: View {
    @ObservedObject private var bt = BugTracker.shared
    @EnvironmentObject var pipe: Pipeline
    @State private var reporting = false
    @State private var newComment = ""
    @State private var settingsShown = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                list.frame(width: 340)
                Divider()
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 900, minHeight: 560)
        .sheet(isPresented: $reporting) { ReportSheet(shown: $reporting).environmentObject(pipe) }
        .onAppear { if bt.issues.isEmpty { bt.refresh() } }
        .onChange(of: bt.showClosed) { _ in bt.refresh() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "ladybug").foregroundStyle(.secondary)
            Text(bt.repo).font(.headline)
            if let b = bt.busy {
                ProgressView().controlSize(.small)
                Text(b).font(.caption).foregroundStyle(.secondary)
            } else if let s = bt.status {
                Text(s).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            Button { reporting = true } label: { Label(LS("Report a bug…"), systemImage: "plus") }
                .keyboardShortcut("n")
                .disabled(!bt.signedIn)
                .help(bt.signedIn ? LS("Describe a problem; it becomes an issue on GitHub") : LS("Sign in with GitHub to report a bug"))
            Button { bt.refresh() } label: { Image(systemName: "arrow.clockwise") }
                .keyboardShortcut("r")
                .help(LS("Load the issues again"))
            signInArea
            Button { settingsShown.toggle() } label: { Image(systemName: "gearshape") }
                .help(LS("Sign-in settings"))
                .popover(isPresented: $settingsShown, arrowEdge: .bottom) { settings }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    @ViewBuilder private var signInArea: some View {
        if let code = bt.userCode {
            HStack(spacing: 6) {
                Text(LS("Enter this code on GitHub:")).font(.caption)
                Text(code).font(.system(.body, design: .monospaced).weight(.semibold)).textSelection(.enabled)
                Button(LS("Cancel")) { bt.cancelSignIn() }
            }
            .help(LS("The code is copied. The GitHub page opened in your browser; paste the code there and allow access. Nebulist never sees your password."))
        } else if let me = bt.login {
            Menu {
                if bt.isAdmin { Text(LS("Repository maintainer")) }
                Button(LS("Sign out")) { bt.signOut() }
            } label: {
                Label(me, systemImage: bt.isAdmin ? "person.badge.key" : "person.crop.circle")
            }
            .fixedSize()
        } else {
            Button(LS("Sign in with GitHub")) {
                // without an app to sign in through, show the one-time setup instead of doing nothing
                if bt.canSignIn { bt.signIn() } else { settingsShown = true }
            }
                .help(LS("Opens GitHub in your browser to confirm a short code. Nebulist never sees your password; the sign-in is kept in the Keychain."))
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(LS("Sign-in settings")).font(.headline)
            TextField(LS("Repository (owner/name)"), text: $bt.repo).frame(width: 320)
            TextField(LS("GitHub OAuth app client ID"), text: $bt.clientID).frame(width: 320)
            Text(LS("Sign-in uses a GitHub OAuth app with Device Flow enabled. The repository owner creates it once at github.com/settings/developers (New OAuth App, any homepage and callback URL, tick “Enable Device Flow”) and enters its client ID here; no secret is needed."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).frame(width: 320)
            if !bt.canSignIn {
                Text(LS("Sign-in is not set up yet: no client ID."))
                    .font(.caption.weight(.semibold)).foregroundStyle(.orange)
            }
            HStack {
                Button(LS("Create the GitHub app…")) {
                    if let u = URL(string: "https://github.com/settings/applications/new") { NSWorkspace.shared.open(u) }
                }
                .help(LS("Opens GitHub's page for a new OAuth app in your browser"))
                Spacer()
                Button(LS("Sign in with GitHub")) {
                    settingsShown = false
                    bt.signIn()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!bt.canSignIn)
            }
            .frame(width: 320)
        }
        .padding(14)
    }

    private var list: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("", selection: $bt.showClosed) {
                    Text(LS("Open")).tag(false)
                    Text(LS("Closed")).tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                TextField(LS("Search"), text: $bt.search).textFieldStyle(.roundedBorder)
            }
            .padding(8)
            List(bt.shown, selection: Binding(get: { bt.selected?.id }, set: { id in
                if let i = bt.issues.first(where: { $0.id == id }) { bt.open(i) }
            })) { i in
                VStack(alignment: .leading, spacing: 3) {
                    Text(i.title).lineLimit(2)
                    HStack(spacing: 6) {
                        Text("#\(i.number)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Text(i.user.login).font(.caption).foregroundStyle(.secondary)
                        if i.comments > 0 { Label("\(i.comments)", systemImage: "bubble.left").font(.caption).foregroundStyle(.secondary) }
                        ForEach(i.labels, id: \.self) { l in LabelChip(label: l) }
                    }
                }
                .padding(.vertical, 2)
                .tag(i.id)
            }
            if bt.shown.isEmpty && bt.busy == nil {
                Text(bt.showClosed ? LS("No closed issues.") : LS("No open issues."))
                    .foregroundStyle(.secondary).padding()
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let i = bt.selected {
            VStack(alignment: .leading, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(i.title).font(.title3.weight(.semibold)).textSelection(.enabled)
                            Text("#\(i.number)").foregroundStyle(.secondary)
                        }
                        HStack(spacing: 8) {
                            Text(i.state == "open" ? LS("Open") : LS("Closed"))
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(i.state == "open" ? Color.green.opacity(0.25) : Color.purple.opacity(0.25)))
                            Text(LS("by {0}, {1}", i.user.login, Self.date(i.created_at))).font(.caption).foregroundStyle(.secondary)
                            if i.locked { Label(LS("Locked"), systemImage: "lock").font(.caption) }
                            if let a = i.assignees, !a.isEmpty {
                                Text(LS("Assigned to {0}", a.map(\.login).joined(separator: ", "))).font(.caption).foregroundStyle(.secondary)
                            }
                            Link(LS("Open on GitHub"), destination: URL(string: i.html_url)!).font(.caption)
                        }
                        if !i.labels.isEmpty { HStack { ForEach(i.labels, id: \.self) { LabelChip(label: $0) } } }
                        Markdown(text: i.body ?? "")
                        ForEach(bt.comments) { c in
                            Divider()
                            Text(LS("{0} commented, {1}", c.user.login, Self.date(c.created_at))).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            Markdown(text: c.body ?? "")
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider()
                if bt.isAdmin { adminBar(i) }
                commentBox(i)
            }
        } else {
            Text(LS("Choose an issue on the left, or report a new bug.")).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func adminBar(_ i: GHIssue) -> some View {
        HStack(spacing: 8) {
            Label(LS("Maintainer"), systemImage: "person.badge.key").font(.caption).foregroundStyle(.secondary)
            if i.state == "open" {
                Menu(LS("Close")) {
                    Button(LS("Close as completed")) { bt.close(completed: true) }
                    Button(LS("Close as not planned")) { bt.close(completed: false) }
                }
                .fixedSize()
            } else {
                Button(LS("Reopen")) { bt.reopen() }
            }
            Menu(LS("Labels")) {
                ForEach(bt.repoLabels, id: \.self) { l in
                    Button {
                        bt.toggleLabel(l.name)
                    } label: {
                        if i.labels.contains(where: { $0.name == l.name }) { Label(l.name, systemImage: "checkmark") } else { Text(l.name) }
                    }
                }
            }
            .fixedSize()
            if i.assignees?.contains(where: { $0.login == bt.login }) == true {
                Button(LS("Unassign")) { bt.unassign() }
            } else {
                Button(LS("Assign to me")) { bt.assignToMe() }
            }
            Button(i.locked ? LS("Unlock") : LS("Lock")) { bt.setLocked(!i.locked) }
                .help(LS("A locked issue takes comments only from people with write access"))
            Spacer()
        }
        .controlSize(.small)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.06))
    }

    private func commentBox(_ i: GHIssue) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            if bt.signedIn {
                TextField(LS("Add a comment"), text: $newComment, axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.roundedBorder)
                    .disabled(i.locked && !bt.isAdmin)
                Button(LS("Comment")) {
                    bt.comment(newComment)
                    newComment = ""
                }
                .disabled(newComment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || bt.busy != nil)
            } else {
                Text(LS("Sign in with GitHub to comment.")).font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(10)
    }

    static func date(_ iso: String) -> String {
        let f = ISO8601DateFormatter()
        guard let d = f.date(from: iso) else { return iso }
        let o = DateFormatter()
        o.dateStyle = .medium
        o.timeStyle = .short
        o.locale = Lang.shared.locale
        return o.string(from: d)
    }
}

/// A coloured label chip as on GitHub.
private struct LabelChip: View {
    let label: GHLabel
    var body: some View {
        let c = Color(hex: label.color)
        Text(label.name)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Capsule().fill(c.opacity(0.35)))
            .overlay(Capsule().stroke(c.opacity(0.8), lineWidth: 0.5))
    }
}

private extension Color {
    init(hex: String) {
        var v: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&v)
        self.init(.sRGB, red: Double((v >> 16) & 255) / 255, green: Double((v >> 8) & 255) / 255,
                  blue: Double(v & 255) / 255)
    }
}

/// Issue and comment text (GitHub Markdown, shown with SwiftUI's own Markdown support).
private struct Markdown: View {
    let text: String
    var body: some View {
        let a = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
        Text(a).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Reporting a bug

private struct ReportSheet: View {
    @Binding var shown: Bool
    @EnvironmentObject var pipe: Pipeline
    @ObservedObject private var bt = BugTracker.shared
    @State private var title = ""
    @State private var what = ""
    @State private var steps = ""
    @State private var expected = ""
    @State private var includeLog = true

    private var info: String { BugTracker.systemInfo(step: pipe.selectedStage.title) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(LS("Report a bug")).font(.title3.weight(.semibold))
            TextField(LS("Short title, e.g. “Crop leaves a dark edge on mono stacks”"), text: $title)
                .textFieldStyle(.roundedBorder)
            field(LS("What happened?"), $what)
            field(LS("Steps to reproduce"), $steps)
            field(LS("What did you expect instead?"), $expected)
            Toggle(LS("Attach the last 100 log lines"), isOn: $includeLog)
            GroupBox(LS("Added automatically")) {
                Text(info).font(.caption.monospaced()).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            Text(LS("The report is public on GitHub. Do not include passwords or personal data."))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button(LS("Cancel")) { shown = false }.keyboardShortcut(.cancelAction)
                Button(LS("Send report")) {
                    var body = "**What happened**\n" + what
                    if !steps.isEmpty { body += "\n\n**Steps to reproduce**\n" + steps }
                    if !expected.isEmpty { body += "\n\n**Expected**\n" + expected }
                    bt.report(title: title, body: body, info: info,
                              log: includeLog ? Array(pipe.log.suffix(100)) : nil) { ok in if ok { shown = false } }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || what.trimmingCharacters(in: .whitespaces).isEmpty
                          || bt.busy != nil)
            }
        }
        .padding(18)
        .frame(width: 560)
    }

    private func field(_ label: String, _ text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption.weight(.semibold))
            TextEditor(text: text)
                .font(.body)
                .frame(height: 64)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.secondary.opacity(0.3)))
        }
    }
}

// MARK: - Entry points (Help menu, toolbar)

/// The bug tracker's items in the Help menu.
struct BugTrackerMenuItems: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Divider()
        Button(LS("Bug tracker…")) { openWindow(id: "bugs") }
        Button(LS("Report a bug…")) { openWindow(id: "bugs") }
    }
}

/// The toolbar button next to the language switch.
struct BugTrackerButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button { openWindow(id: "bugs") } label: { Image(systemName: "ladybug") }
            .help(LS("Bug tracker: see known problems, report a bug (GitHub)"))
    }
}
