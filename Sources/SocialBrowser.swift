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
import WebKit

// MARK: - Sign-in browser for Social Media (step 14)
//
// A browser window inside Nebulist in which you sign in to your channels once (the sign-ins are kept,
// like in Safari). "Open & post" opens the page to post on here, the file picker of a post opens on the
// prepared images, and on a Facebook group or a subreddit "Add this group / subreddit" adds it to your
// channels (name and address of the page you are on; one click per group, by you).
//
// Facebook no longer lets any app read the list of groups you belong to (Meta removed that permission in
// 2024), so groups are added this way. Reddit does allow it: "Import my subreddits" signs in with Reddit's
// official sign-in and reads the subreddits you joined (once; nothing is stored).

final class SocialWeb: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    static let shared = SocialWeb()
    let view: WKWebView
    @Published var url: URL?
    @Published var title = ""
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var loading = false
    /// Folder the file picker of a post opens on (the prepared images).
    var uploadFolder: URL?
    /// While a post is being filled in: the images it adds, whether they are already in the post, and until
    /// when a file picker the site opens is answered with them instead of showing a window.
    private var fillImages: [URL] = []
    private var fillImagesAdded = false
    private var fillUntil = Date.distantPast
    /// A sign-in that returns to this address hands the address to `onIntercept` instead of loading it.
    private var interceptPrefix: String?
    private var onIntercept: ((URL) -> Void)?
    /// Sign-in state per site, from its session cookie (read locally, only to show "signed in").
    @Published private(set) var signedIn: Set<String> = []

    // MARK: Filling in a post

    /// What to put into the post once the page has loaded: the caption (nil when the address already
    /// carries it) and the images. Nothing is sent: you check the post and press its Post button.
    struct Fill {
        var text: String?
        var images: [URL]
        /// Facebook: open the post box first ("Write something…" / "Create post").
        var openComposer: Bool
        /// The page it is meant for (filled only there).
        var host: String
    }
    var pendingFill: Fill?
    @Published var fillStatus: String?

    // MARK: Posting to several groups, one after the other

    struct QueueItem {
        let target: SocialTarget
        let url: URL
        let fill: Fill
        /// "posted", "skipped" or "" (not yet)
        var state = ""
    }
    @Published private(set) var queue: [QueueItem] = []
    /// The group being posted to now (nil: no queue running).
    @Published private(set) var queueIndex: Int?

    /// Opens the first group and fills in its post; "Next group" moves on after you posted.
    @MainActor
    func startQueue(_ items: [QueueItem]) {
        queue = items
        openQueueItem(0)
    }

    @MainActor
    private func openQueueItem(_ i: Int) {
        guard i < queue.count else { return }
        queueIndex = i
        fillStatus = nil
        pendingFill = queue[i].fill
        load(queue[i].url)
        SocialModel.shared.markOpened(.facebookGroups, queue[i].target)
    }

    /// After posting (or to skip this group): the next group, or the summary after the last.
    @MainActor
    func nextInQueue(skip: Bool) {
        guard let i = queueIndex else { return }
        queue[i].state = skip ? "skipped" : "posted"
        if i + 1 < queue.count {
            openQueueItem(i + 1)
        } else {
            queueIndex = nil
            pendingFill = nil
            let posted = queue.filter { $0.state == "posted" }.map(\.target.name)
            let skipped = queue.filter { $0.state == "skipped" }.count
            fillStatus = "Done: posted to \(posted.count) group\(posted.count == 1 ? "" : "s")"
                + (skipped > 0 ? ", \(skipped) skipped" : "") + (posted.isEmpty ? "." : " (" + posted.joined(separator: ", ") + ").")
        }
    }

    @MainActor
    func stopQueue() {
        guard let i = queueIndex else { return }
        queueIndex = nil
        pendingFill = nil
        fillStatus = "Group queue stopped at \(i + 1) of \(queue.count)."
    }

    /// Words that open Facebook's post box, in a few languages.
    private static let composerWords = ["write something", "create post", "what's on your mind", "create a public post",
                                        "schreib etwas", "beitrag erstellen", "was machst du gerade", "woran denkst du",
                                        "schrijf iets", "maak een bericht", "écrivez quelque chose", "créer une publication",
                                        "exprimez-vous", "escribe algo", "crear publicación", "scrivi qualcosa", "crea un post"]

    /// Finds the post box (in Facebook's post dialog when asked) and focuses it, or clicks the button that
    /// opens the post box. Answers "ok", "opened" or "none".
    private func focusScript(openComposer: Bool) -> String {
        let words = (try? String(data: JSONSerialization.data(withJSONObject: Self.composerWords), encoding: .utf8)) ?? "[]"
        return "(function(open, words){"
            + "function vis(e){ var r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0; }"
            + "function first(sel){ var l = Array.prototype.slice.call(document.querySelectorAll(sel)).filter(vis); return l.length ? l[0] : null; }"
            + "var ed = first('[role=\"dialog\"] [contenteditable=\"true\"][role=\"textbox\"]') || first('[role=\"dialog\"] [contenteditable=\"true\"]');"
            + "if (!ed && open) {"
            + "  var cands = Array.prototype.slice.call(document.querySelectorAll('[role=\"button\"], button')).filter(vis);"
            + "  for (var i = 0; i < cands.length; i++) {"
            + "    var t = ((cands[i].innerText || '') + ' ' + (cands[i].getAttribute('aria-label') || '')).trim().toLowerCase();"
            + "    for (var j = 0; j < words.length; j++) { if (t.indexOf(words[j]) === 0) { cands[i].click(); return 'opened'; } }"
            + "  }"
            + "  return 'none';"
            + "}"
            + "if (!ed) ed = first('[contenteditable=\"true\"][role=\"textbox\"]') || first('div[contenteditable=\"true\"]') || first('textarea');"
            + "if (!ed) return 'none';"
            + "ed.focus(); return 'ok';"
            + "})(\(openComposer ? "true" : "false"), \(words));"
    }

    /// Words in the labels of the buttons that take a photo out of Facebook's post box, in a few languages.
    private static let removeWords = ["remove", "entfernen", "verwijder", "supprimer", "retirer", "eliminar", "quitar", "rimuovi"]

    /// Empties the open post box: removes photos and text a saved draft brought back. Answers the number
    /// of photos removed, or -1 without a post box.
    private var clearDraftScript: String {
        let words = (try? String(data: JSONSerialization.data(withJSONObject: Self.removeWords), encoding: .utf8)) ?? "[]"
        return "(function(words){"
            + "var dl = Array.prototype.slice.call(document.querySelectorAll('[role=\"dialog\"]')).filter(function(d){ return d.querySelector('[contenteditable=\"true\"]'); });"
            + "if (!dl.length) return -1; var dlg = dl[dl.length - 1]; var n = 0;"
            + "Array.prototype.slice.call(dlg.querySelectorAll('[role=\"button\"], button')).forEach(function(b){"
            + "  var t = (b.getAttribute('aria-label') || '').toLowerCase(); if (!t || t.indexOf('post') >= 0 && t.indexOf('attachment') < 0) return;"
            + "  for (var j = 0; j < words.length; j++) { if (t.indexOf(words[j]) >= 0) { b.click(); n++; break; } }"
            + "});"
            + "var ed = dlg.querySelector('[contenteditable=\"true\"]');"
            + "if (ed && (ed.innerText || '').trim().length) { ed.focus(); document.execCommand('selectAll'); document.execCommand('delete'); }"
            + "return n; })(\(words));"
    }

    /// The number of photos in the open post box (large images other than profile pictures).
    private let countImagesScript = "(function(){"
        + "var dl = Array.prototype.slice.call(document.querySelectorAll('[role=\"dialog\"]')).filter(function(d){ return d.querySelector('[contenteditable=\"true\"]'); });"
        + "if (!dl.length) return -1; var n = 0;"
        + "dl[dl.length - 1].querySelectorAll('img').forEach(function(i){ var r = i.getBoundingClientRect(); if (r.width >= 120 && r.height >= 80) n++; });"
        + "return n; })();"

    /// Fills the post: focuses the post box (opening it on Facebook), then pastes the caption and each
    /// image, exactly as ⌘V would (the site handles them as a paste of yours).
    @MainActor
    func fill(_ f: Fill) async {
        fillStatus = LS("Filling in the post…")
        fillImages = f.images
        fillImagesAdded = false
        fillUntil = .distantFuture
        defer { fillUntil = Date().addingTimeInterval(15) }
        var state = "none"
        for attempt in 0..<10 {
            state = ((try? await view.evaluateJavaScript(focusScript(openComposer: f.openComposer))) as? String) ?? "none"
            if state == "ok" { break }
            try? await Task.sleep(nanoseconds: attempt < 2 ? 1_200_000_000 : 800_000_000)
        }
        guard state == "ok" else {
            fillStatus = LS("Could not find the post box on this page. Open it yourself, then press “Fill in the post”.")
            return
        }
        // a draft Facebook kept from an earlier, unsent post (with its older photos) is emptied first
        var removed = 0
        if f.openComposer {
            removed = ((try? await view.evaluateJavaScript(clearDraftScript)) as? Int) ?? 0
            if removed > 0 { try? await Task.sleep(nanoseconds: 800_000_000) }
            _ = try? await view.evaluateJavaScript(focusScript(openComposer: false))
        }
        view.window?.makeKeyAndOrderFront(nil)
        view.window?.makeFirstResponder(view)
        let pb = NSPasteboard.general
        func paste() async {
            NSApp.sendAction(#selector(NSText.paste(_:)), to: view, from: nil)
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        if let t = f.text, !t.isEmpty {
            pb.clearContents()
            pb.setString(t, forType: .string)
            await paste()
        }
        for u in f.images where !fillImagesAdded {
            pb.clearContents()
            let item = NSPasteboardItem()
            item.setString(u.absoluteString, forType: .fileURL)
            if let d = try? Data(contentsOf: u) { item.setData(d, forType: NSPasteboard.PasteboardType("public.jpeg")) }
            pb.writeObjects([item])
            await paste()
            try? await Task.sleep(nanoseconds: 800_000_000)   // let the site take in the image
        }
        fillImagesAdded = true
        // the caption stays on the clipboard, for a comment or another post
        if let t = f.text { pb.clearContents(); pb.setString(t, forType: .string) }
        var check = ""
        if f.openComposer, !f.images.isEmpty {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let n = ((try? await view.evaluateJavaScript(countImagesScript)) as? Int) ?? -1
            if n >= 0 && n != f.images.count {
                check = " ⚠️ The post box shows \(n) photo\(n == 1 ? "" : "s") instead of \(f.images.count): remove any extra ones before posting."
            }
        }
        fillStatus = LS("Post filled in") + (f.images.isEmpty ? "" : " with \(f.images.count) image\(f.images.count == 1 ? "" : "s")")
            + (removed > 0 ? " (an older draft's \(removed) photo\(removed == 1 ? " was" : "s were") removed first)" : "")
            + LS(". Check it, then press the site's Post button yourself.") + check
            + (f.openComposer && f.images.count > 1
               ? " Facebook's preview of several photos shows only their middles; “Edit all” shows them whole, signature included."
               : "")
    }

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()   // stays signed in between sessions
        view = WKWebView(frame: .zero, configuration: config)
        // the sites treat it as Safari (some refuse or simplify unknown browsers)
        view.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
        super.init()
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        observers = [
            view.observe(\.url) { [weak self] v, _ in DispatchQueue.main.async { self?.url = v.url } },
            view.observe(\.title) { [weak self] v, _ in DispatchQueue.main.async { self?.title = v.title ?? "" } },
            view.observe(\.canGoBack) { [weak self] v, _ in DispatchQueue.main.async { self?.canGoBack = v.canGoBack } },
            view.observe(\.canGoForward) { [weak self] v, _ in DispatchQueue.main.async { self?.canGoForward = v.canGoForward } },
            view.observe(\.isLoading) { [weak self] v, _ in DispatchQueue.main.async { self?.loading = v.isLoading } },
        ]
        refreshSignIns()
    }
    private var observers: [NSKeyValueObservation] = []

    /// Set by the first page asked for, so opening the window does not replace it with the start page.
    private(set) var hasPage = false
    func load(_ u: URL) { hasPage = true; view.load(URLRequest(url: u)) }

    func intercept(prefix: String, _ handler: @escaping (URL) -> Void) {
        interceptPrefix = prefix
        onIntercept = handler
    }

    // MARK: Sign-in state

    /// Session cookies that show a sign-in, per channel.
    static let sessionCookies: [(kind: SocialKind, domain: String, name: String)] = [
        (.facebook, "facebook.com", "c_user"), (.facebookGroups, "facebook.com", "c_user"),
        (.instagram, "instagram.com", "sessionid"), (.threads, "threads", "sessionid"),
        (.x, "x.com", "auth_token"), (.reddit, "reddit.com", "reddit_session"),
        (.astrobin, "astrobin.com", "sessionid"), (.flickr, "flickr.com", "cookie_session"),
    ]

    func refreshSignIns() {
        view.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            var s: Set<String> = []
            for c in Self.sessionCookies where cookies.contains(where: { $0.domain.contains(c.domain) && $0.name == c.name && !$0.value.isEmpty }) {
                s.insert(c.kind.rawValue)
            }
            DispatchQueue.main.async { self?.signedIn = s }
        }
    }

    // MARK: Where you are

    /// On a Facebook group's page: its address and name.
    var facebookGroup: SocialTarget? {
        guard let u = url, u.host?.contains("facebook.com") == true else { return nil }
        let parts = u.path.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts[0] == "groups",
              !["feed", "discover", "joins", "notifications", "create", "search", "categories"].contains(parts[1]) else { return nil }
        var name = title
        if let r = name.range(of: #"^\(\d+\+?\)\s*"#, options: .regularExpression) { name.removeSubrange(r) }   // "(3) Name"
        name = name.replacingOccurrences(of: " | Facebook", with: "").trimmingCharacters(in: .whitespaces)
        return SocialTarget(name: name.isEmpty ? parts[1] : name, address: "https://www.facebook.com/groups/\(parts[1])/", selected: true)
    }

    /// On a subreddit: its name.
    var subreddit: SocialTarget? {
        guard let u = url, u.host?.contains("reddit.com") == true else { return nil }
        let parts = u.path.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts[0] == "r", !parts[1].isEmpty else { return nil }
        return SocialTarget(name: "r/\(parts[1])", address: parts[1], selected: true)
    }

    // MARK: WebKit

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let p = interceptPrefix, let u = navigationAction.request.url, u.absoluteString.hasPrefix(p) {
            let h = onIntercept
            interceptPrefix = nil
            onIntercept = nil
            decisionHandler(.cancel)
            h?(u)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        url = webView.url
        refreshSignIns()
        // the page an "Open & post" was for: fill in the post once it has settled
        if let f = pendingFill, webView.url?.host?.contains(f.host) == true {
            pendingFill = nil
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                await self.fill(f)
            }
        }
    }

    /// Links that open a new window open here instead.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, let u = navigationAction.request.url { webView.load(URLRequest(url: u)) }
        return nil
    }

    /// The file picker of a post (adding photos). While Nebulist fills in a post, the site's picker is
    /// answered with the prepared images (or closed when they are already in the post), so no window opens
    /// over the post. Opened by you, it slides down from the browser window, on the prepared images.
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        if Date() < fillUntil, !fillImages.isEmpty {
            if fillImagesAdded {
                completionHandler(nil)
            } else {
                fillImagesAdded = true
                completionHandler(parameters.allowsMultipleSelection ? fillImages : Array(fillImages.prefix(1)))
            }
            return
        }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        if let d = uploadFolder { panel.directoryURL = d }
        panel.message = LS("Choose the image(s) to post (prepared by Nebulist)")
        if let w = webView.window {
            panel.beginSheetModal(for: w) { r in completionHandler(r == .OK ? panel.urls : nil) }
        } else {
            panel.begin { r in completionHandler(r == .OK ? panel.urls : nil) }
        }
    }
}

struct SocialWebHost: NSViewRepresentable {
    let web: SocialWeb
    func makeNSView(context: Context) -> WKWebView { web.view }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

// MARK: - Browser window

struct SocialBrowser: View {
    @ObservedObject private var web = SocialWeb.shared
    @ObservedObject private var store = SocialStore.shared
    @ObservedObject private var model = SocialModel.shared
    @State private var address = ""
    @State private var note: String?
    @State private var groupQuery = ""
    @State private var searchReddit = false

    /// Facebook's group search, or Reddit's subreddit search, for the words typed.
    private func searchGroups() {
        let q = groupQuery.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, let enc = q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return }
        let u = searchReddit
            ? URL(string: "https://www.reddit.com/search/?q=\(enc)&type=communities")
            : URL(string: "https://www.facebook.com/search/groups/?q=\(enc)")
        if let u { web.load(u) }
        note = searchReddit ? "Open a subreddit from the results, then “Add this subreddit”."
                            : LS("Open a group from the results (join it if needed), then “Add this group”.")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { web.view.goBack() } label: { Image(systemName: "chevron.left") }.disabled(!web.canGoBack)
                Button { web.view.goForward() } label: { Image(systemName: "chevron.right") }.disabled(!web.canGoForward)
                Button { web.view.reload() } label: { Image(systemName: "arrow.clockwise") }
                TextField(LS("Address"), text: $address)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        var a = address.trimmingCharacters(in: .whitespaces)
                        if !a.contains("://") { a = "https://" + a }
                        if let u = URL(string: a) { web.load(u) }
                    }
                if web.loading { ProgressView().controlSize(.small) }
                // quick group search: Facebook groups or subreddits
                HStack(spacing: 4) {
                    Picker("", selection: $searchReddit) {
                        Text(LS("Facebook")).tag(false)
                        Text(LS("Reddit")).tag(true)
                    }
                    .labelsHidden()
                    .frame(width: 92)
                    TextField(searchReddit ? LS("Find a subreddit…") : LS("Find a group…"), text: $groupQuery)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 170)
                        .onSubmit { searchGroups() }
                    Button { searchGroups() } label: { Image(systemName: "magnifyingglass") }
                        .disabled(groupQuery.trimmingCharacters(in: .whitespaces).isEmpty)
                        .help(searchReddit ? LS("Search Reddit for subreddits") : LS("Search Facebook for groups (signed in)"))
                }
                Menu(LS("Sign in")) {
                    ForEach(SocialSignIn.pages, id: \.kind) { p in
                        Button((web.signedIn.contains(p.kind.rawValue) ? "✓ " : "") + p.name) { web.load(p.url) }
                    }
                }
                .frame(width: 100)
                .help(LS("Opens the sign-in page of a channel. You sign in yourself; Nebulist never sees your password."))
                if let g = web.facebookGroup {
                    addButton(g, kind: .facebookGroups, label: LS("Add this group"))
                } else if let r = web.subreddit {
                    addButton(r, kind: .reddit, label: LS("Add this subreddit"))
                } else if web.url?.host?.contains("facebook.com") == true {
                    Button(LS("My groups")) { web.load(URL(string: "https://www.facebook.com/groups/joins/")!) }
                        .help(LS("Your groups on Facebook: open one, then “Add this group”"))
                }
            }
            .padding(8)
            Divider()
            SocialWebHost(web: web)
            if let i = web.queueIndex, i < web.queue.count {
                Divider()
                HStack(spacing: 10) {
                    Image(systemName: "person.3")
                    Text(LS("Group {0} of {1}: {2}", i + 1, web.queue.count, web.queue[i].target.name)).bold().lineLimit(1)
                    Text(LS("Check the post, press Post on Facebook, then:")).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Button(i + 1 < web.queue.count ? LS("Posted – next group") : LS("Posted – finish")) { web.nextInQueue(skip: false) }
                        .buttonStyle(.borderedProminent)
                        .help(LS("Opens the next ticked group and fills in its post"))
                    Button(LS("Skip this group")) { web.nextInQueue(skip: true) }
                    Button(LS("Stop")) { web.stopQueue() }
                }
                .font(.callout)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.12))
            }
            Divider()
            HStack(spacing: 10) {
                Button(LS("Copy caption")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.caption, forType: .string)
                    note = LS("Caption copied: paste it with ⌘V.")
                }
                .disabled(model.caption.isEmpty)
                Button(LS("Show images in Finder")) { NSWorkspace.shared.activateFileViewerSelecting(model.exported) }
                    .disabled(model.exported.isEmpty)
                Button(LS("Fill in the post")) {
                    Task {
                        await web.fill(SocialWeb.Fill(text: model.caption.isEmpty ? nil : model.caption, images: model.exported,
                                                      openComposer: web.url?.host?.contains("facebook.com") == true,
                                                      host: web.url?.host ?? ""))
                    }
                }
                .disabled(model.exported.isEmpty)
                .help(LS("Opens the post box if needed and pastes the caption and the image(s) into it, as ⌘V would. You then check the post and send it yourself."))
                Text(web.fillStatus ?? note ?? LS("“Open & post” fills in the post by itself; you check and send it yourself."))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                if let u = web.url { Text(u.host ?? "").font(.caption).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
        }
        .frame(minWidth: 900, minHeight: 640)
        .onChange(of: web.url) { u in address = u?.absoluteString ?? ""; note = nil }
        .onAppear {
            address = web.url?.absoluteString ?? ""
            if groupQuery.isEmpty { groupQuery = "astrophotography" }
            if !web.hasPage { web.load(URL(string: "https://www.facebook.com/groups/joins/")!) }
        }
    }

    private func addButton(_ t: SocialTarget, kind: SocialKind, label: String) -> some View {
        let known = store.settings.channels.first { $0.kind == kind }?.targets.contains { $0.address.lowercased() == t.address.lowercased() } ?? false
        return Button(known ? LS("✓ In your channels") : label) {
            SocialChannelsEdit.add(t, to: kind)
            note = LS("Added “{0}” to your {1} (preselected).", t.name, kind == .reddit ? "subreddits" : LS("Facebook groups"))
        }
        .buttonStyle(.borderedProminent)
        .disabled(known)
    }
}

enum SocialSignIn {
    struct Page { let kind: SocialKind; let name: String; let url: URL }
    static let pages: [Page] = [
        Page(kind: .facebook, name: "Facebook", url: URL(string: "https://www.facebook.com/login/")!),
        Page(kind: .instagram, name: "Instagram", url: URL(string: "https://www.instagram.com/accounts/login/")!),
        Page(kind: .threads, name: "Threads", url: URL(string: "https://www.threads.net/login")!),
        Page(kind: .x, name: "X", url: URL(string: "https://x.com/i/flow/login")!),
        Page(kind: .bluesky, name: "Bluesky", url: URL(string: "https://bsky.app/")!),
        Page(kind: .reddit, name: "Reddit", url: URL(string: "https://www.reddit.com/login/")!),
        Page(kind: .astrobin, name: "AstroBin", url: URL(string: "https://www.astrobin.com/account/login/")!),
        Page(kind: .flickr, name: "Flickr", url: URL(string: "https://www.flickr.com/signin/")!),
    ]
}

@MainActor
enum SocialChannelsEdit {
    /// Adds a group or subreddit (once) and switches the channel on.
    static func add(_ t: SocialTarget, to kind: SocialKind) {
        let store = SocialStore.shared
        guard let i = store.settings.channels.firstIndex(where: { $0.kind == kind }) else { return }
        store.settings.channels[i].enabled = true
        if !store.settings.channels[i].targets.contains(where: { $0.address.lowercased() == t.address.lowercased() }) {
            store.settings.channels[i].targets.append(t)
        }
    }
}

// MARK: - Reddit: import the subreddits you joined

@MainActor
final class RedditImport: ObservableObject {
    static let shared = RedditImport()
    static let redirect = "http://localhost/draco-sho"
    @Published private(set) var busy = false
    @Published private(set) var status: String?
    private var state = ""

    /// Signs in with Reddit (in the sign-in browser) and adds the subreddits you joined.
    func start(clientID: String, openBrowser: () -> Void) {
        let id = clientID.trimmingCharacters(in: .whitespaces)
        guard !id.isEmpty else { status = LS("Enter your Reddit app ID first (see “How to get an app ID”)."); return }
        state = UUID().uuidString
        var c = URLComponents(string: "https://www.reddit.com/api/v1/authorize")!
        c.queryItems = [URLQueryItem(name: "client_id", value: id), URLQueryItem(name: "response_type", value: "code"),
                        URLQueryItem(name: "state", value: state), URLQueryItem(name: "redirect_uri", value: Self.redirect),
                        URLQueryItem(name: "duration", value: "temporary"), URLQueryItem(name: "scope", value: "mysubreddits")]
        guard let u = c.url else { return }
        busy = true
        status = LS("Sign in to Reddit and press Allow in the browser window.")
        SocialWeb.shared.intercept(prefix: Self.redirect) { [weak self] back in
            Task { await self?.finish(back, clientID: id) }
        }
        SocialWeb.shared.load(u)
        openBrowser()
    }

    private func finish(_ back: URL, clientID: String) async {
        defer { busy = false }
        let q = URLComponents(url: back, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let e = q.first(where: { $0.name == "error" })?.value {
            status = e == "access_denied" ? "Reddit sign-in was cancelled." : "Reddit refused the sign-in (\(e))."
            return
        }
        guard q.first(where: { $0.name == "state" })?.value == state,
              let code = q.first(where: { $0.name == "code" })?.value else {
            status = LS("Reddit's answer did not match; please try again.")
            return
        }
        let agent = "macos:Nebulist:1.0 (subreddit import)"
        do {
            // the sign-in code for a short-lived access key (an "installed app" has no secret)
            var req = URLRequest(url: URL(string: "https://www.reddit.com/api/v1/access_token")!)
            req.httpMethod = "POST"
            req.setValue("Basic " + Data((clientID + ":").utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
            req.setValue(agent, forHTTPHeaderField: "User-Agent")
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let redirect = Self.redirect.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
            req.httpBody = "grant_type=authorization_code&code=\(code)&redirect_uri=\(redirect)".data(using: .utf8)
            let (d, _) = try await URLSession.shared.data(for: req)
            guard let o = try JSONSerialization.jsonObject(with: d) as? [String: Any], let token = o["access_token"] as? String else {
                status = LS("Reddit did not give access. Check that the app ID is right and the app's redirect URI is {0}.", Self.redirect)
                return
            }
            defer { Task { await Self.revoke(token, clientID: clientID, agent: agent) } }
            // the subreddits you joined, 100 at a time
            var names: [(String, String)] = []
            var after: String?
            repeat {
                var c = URLComponents(string: "https://oauth.reddit.com/subreddits/mine/subscriber")!
                c.queryItems = [URLQueryItem(name: "limit", value: "100")] + (after.map { [URLQueryItem(name: "after", value: $0)] } ?? [])
                var r = URLRequest(url: c.url!)
                r.setValue("bearer " + token, forHTTPHeaderField: "Authorization")
                r.setValue(agent, forHTTPHeaderField: "User-Agent")
                let (data, _) = try await URLSession.shared.data(for: r)
                guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let dat = obj["data"] as? [String: Any], let kids = dat["children"] as? [[String: Any]] else { break }
                for k in kids {
                    if let s = k["data"] as? [String: Any], let n = s["display_name"] as? String {
                        names.append((n, (s["title"] as? String) ?? ""))
                    }
                }
                after = dat["after"] as? String
            } while after != nil && names.count < 1000
            // astrophotography subreddits are preselected; the others are added unticked
            let astro = ["astro", "space", "telescope", "nebula", "deepsky", "galax", "cosmos", "stargaz", "night", "seestar", "dwarf", "eaa"]
            var added = 0
            for (n, t) in names {
                let lower = (n + " " + t).lowercased()
                let before = SocialStore.shared.settings.channels.first { $0.kind == .reddit }?.targets.count ?? 0
                SocialChannelsEdit.add(SocialTarget(name: "r/\(n)", address: n, selected: astro.contains { lower.contains($0) }), to: .reddit)
                if (SocialStore.shared.settings.channels.first { $0.kind == .reddit }?.targets.count ?? 0) > before { added += 1 }
            }
            status = names.isEmpty ? "No joined subreddits found."
                : "\(names.count) subreddits found, \(added) new added; astrophotography ones are ticked."
        } catch {
            status = LS("Reddit import failed: {0}", error.localizedDescription)
        }
    }

    /// The access key is given back straight away (nothing is kept).
    private static func revoke(_ token: String, clientID: String, agent: String) async {
        var req = URLRequest(url: URL(string: "https://www.reddit.com/api/v1/revoke_token")!)
        req.httpMethod = "POST"
        req.setValue("Basic " + Data((clientID + ":").utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        req.setValue(agent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = "token=\(token)&token_type_hint=access_token".data(using: .utf8)
        _ = try? await URLSession.shared.data(for: req)
    }
}

/// Reddit import controls (inside the Reddit channel of the social media settings).
struct RedditImportControls: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var importer = RedditImport.shared
    @AppStorage("redditClientID") private var clientID = ""
    @State private var showHelp = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField(LS("Reddit app ID"), text: $clientID).textFieldStyle(.roundedBorder).frame(width: 200)
                Button(LS("Import my subreddits")) {
                    importer.start(clientID: clientID) { openWindow(id: "social-browser") }
                }
                .disabled(importer.busy || clientID.trimmingCharacters(in: .whitespaces).isEmpty)
                InfoButton(text: LS("Signs in with Reddit's own sign-in page and adds the subreddits you joined. This always uses the Nebulist browser window (whatever browser you chose), because the app has to receive Reddit's answer there. Astrophotography ones are ticked; the others are added unticked. Your password is typed on Reddit's page only, and the access is given back right after the import."))
            }
            DisclosureGroup(LS("How to get an app ID"), isExpanded: $showHelp) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(LS("1. Open reddit.com/prefs/apps (signed in) and click “create another app…”."))
                    Text(LS("2. Name: Nebulist. Type: installed app."))
                    Text(LS("3. Redirect URI: {0}", RedditImport.redirect))
                    Text(LS("4. Click “create app” and copy the ID shown under the app's name (a short code)."))
                    Button(LS("Open reddit.com/prefs/apps")) {
                        let u = URL(string: "https://www.reddit.com/prefs/apps")!
                        if UserDefaults.standard.object(forKey: "socialUseAppBrowser") as? Bool ?? true {
                            SocialWeb.shared.load(u)
                            openWindow(id: "social-browser")
                        } else {
                            NSWorkspace.shared.open(u)
                        }
                    }
                }
                .font(.caption)
                .textSelection(.enabled)
            }
            .font(.caption)
            if let s = importer.status { Text(s).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }
    }
}
