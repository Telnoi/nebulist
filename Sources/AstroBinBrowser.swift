// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import SwiftUI
import WebKit
import Foundation
import Compression

/// Hands a reference image from the AstroBin browser to the Match Reference window (used on the main thread).
final class ReferenceInbox: ObservableObject {
    static let shared = ReferenceInbox()
    struct Item: Equatable {
        let file: URL
        let title: String
        let page: URL
    }
    @Published var item: Item?
}

// MARK: - Search address

enum AstroBinSearch {
    /// AstroBin's search page keeps its settings in a compressed `p` parameter (zlib + base64 of a query
    /// string); the free-text search matches all words in titles, descriptions and acquisition details.
    static func url(text: String) -> URL? {
        let value = #"{"value":"\#(escapeJSON(text))","matchType":"ALL","onlySearchInTitlesAndDescriptions":false}"#
        let query = "text=" + (value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "") + "&page=1&pageSize=100"
        // The two leading bytes are part of AstroBin's own format (as found in its search links).
        var raw = Data([0xD9, 0x99])
        raw.append(Data(query.utf8))
        guard let packed = zlibCompress(raw) else { return fallback(text) }
        let p = packed.base64EncodedString().addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        return URL(string: "https://app.astrobin.com/search?p=" + p)
    }

    /// The classic search address, used if compression is unavailable.
    static func fallback(_ text: String) -> URL? {
        var c = URLComponents(string: "https://www.astrobin.com/search/")
        c?.queryItems = [URLQueryItem(name: "q", value: text), URLQueryItem(name: "d", value: "i"), URLQueryItem(name: "t", value: "all")]
        return c?.url
    }

    private static func escapeJSON(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// zlib stream (header + raw deflate + Adler-32), as Python's zlib / JS pako produce.
    private static func zlibCompress(_ data: Data) -> Data? {
        let capacity = data.count + 64
        var out = Data(count: capacity)
        let n = out.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, capacity,
                                          src.bindMemory(to: UInt8.self).baseAddress!, data.count,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        guard n > 0 else { return nil }
        // COMPRESSION_ZLIB writes raw deflate: add the zlib header and the Adler-32 checksum.
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in data { a = (a + UInt32(byte)) % 65521; b = (b + a) % 65521 }
        let adler = (b << 16) | a
        var result = Data([0x78, 0x9C])
        result.append(out.prefix(n))
        result.append(contentsOf: [UInt8(adler >> 24), UInt8((adler >> 16) & 0xFF), UInt8((adler >> 8) & 0xFF), UInt8(adler & 0xFF)])
        return result
    }

    /// Search words for the loaded image: its target (FITS OBJECT, else the file name) and the palette.
    static func defaultTerms(header: [String], fileName: String?, hoOnly: Bool) -> (target: String, filters: String) {
        var target = ""
        for card in header where card.hasPrefix("OBJECT ") || card.hasPrefix("OBJECT=") {
            guard let eq = card.firstIndex(of: "=") else { continue }
            let v = card[card.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if v.hasPrefix("'") {
                // quoted string: up to the closing quote; the comment after "/" is not part of it
                let body = v.dropFirst()
                target = String(body.prefix { $0 != "'" }).trimmingCharacters(in: .whitespaces)
            } else {
                target = String(v.prefix { $0 != "/" }).trimmingCharacters(in: .whitespaces)
            }
        }
        if target.isEmpty, let f = fileName {
            // e.g. "stacked-16_C 20_300s120_SHO_…" → "C 20"
            let parts = f.split(separator: "_").map(String.init)
            target = parts.first { p in
                p.range(of: #"^(M|NGC|IC|C|Sh2-|SH2-|LBN|LDN|vdB|Abell|Ced|Barnard|B)\s?-?\d+"#, options: [.regularExpression, .caseInsensitive]) != nil
            } ?? ""
        }
        // AstroBin users usually write Caldwell objects as their NGC / IC names.
        target = caldwellToNGC[target.replacingOccurrences(of: " ", with: "").uppercased()] ?? target
        return (target, hoOnly ? "HO" : "SHO")
    }

    /// Search terms for the stack loaded in workflow step 1: the object from its FITS header (or file
    /// name) and HO or SHO as detected there.
    @MainActor static func terms(pipe: Pipeline, proc: Processor) -> (target: String, filters: String) {
        var header = proc.full?.header ?? []
        if header.isEmpty, let u = pipe.combinedURL ?? pipe.hoURL ?? pipe.soURL { header = FITS.headerCards(u) }
        let name = (pipe.combinedURL ?? pipe.hoURL ?? pipe.soURL)?.deletingPathExtension().lastPathComponent
        return defaultTerms(header: header, fileName: name, hoOnly: pipe.hoOnly)
    }

    /// The Caldwell objects most often imaged in narrowband.
    static let caldwellToNGC: [String: String] = [
        "C4": "NGC 7023", "C9": "Sh2-155", "C11": "NGC 7635", "C19": "IC 5146", "C20": "NGC 7000",
        "C27": "NGC 6888", "C31": "IC 405", "C33": "NGC 6992", "C34": "NGC 6960", "C49": "NGC 2237",
        "C46": "NGC 2261", "C55": "NGC 7009", "C63": "NGC 7293", "C92": "NGC 3372", "C99": "Coalsack"
    ]
}

// MARK: - Web view

final class AstroBinWeb: NSObject, ObservableObject, WKNavigationDelegate {
    let view: WKWebView
    @Published var url: URL?
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var loading = false

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()   // stays signed in to AstroBin between sessions
        view = WKWebView(frame: .zero, configuration: config)
        super.init()
        view.navigationDelegate = self
        view.allowsBackForwardNavigationGestures = true
        observe()
    }

    private var observers: [NSKeyValueObservation] = []
    private func observe() {
        observers = [
            view.observe(\.url) { [weak self] v, _ in DispatchQueue.main.async { self?.url = v.url } },
            view.observe(\.canGoBack) { [weak self] v, _ in DispatchQueue.main.async { self?.canGoBack = v.canGoBack } },
            view.observe(\.canGoForward) { [weak self] v, _ in DispatchQueue.main.async { self?.canGoForward = v.canGoForward } },
            view.observe(\.isLoading) { [weak self] v, _ in DispatchQueue.main.async { self?.loading = v.isLoading } },
        ]
    }

    func load(_ u: URL) { view.load(URLRequest(url: u)) }

    /// Text to type into AstroBin's own search box once its search page has loaded.
    private var pendingSearch: String?

    /// Opens AstroBin's search page and searches there, as a visitor would (its search addresses
    /// are internal and change, the search box does not).
    func search(_ text: String) {
        pendingSearch = text
        load(URL(string: "https://app.astrobin.com/search")!)
    }

    private func typeSearch(_ text: String) {
        let quoted = (try? String(data: JSONSerialization.data(withJSONObject: [text]), encoding: .utf8)) ?? "[\"\"]"
        let js = """
        (function(t){
          var tries = 0;
          var timer = setInterval(function(){
            tries++;
            var el = document.querySelector('astrobin-search-bar input, .search-bar input, input[type="search"], input[placeholder^="Search"]');
            if (el) {
              clearInterval(timer);
              el.focus();
              var setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
              setter.call(el, t);
              el.dispatchEvent(new Event('input', {bubbles: true}));
              el.dispatchEvent(new Event('change', {bubbles: true}));
              ['keydown', 'keypress', 'keyup'].forEach(function(type){
                el.dispatchEvent(new KeyboardEvent(type, {key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true}));
              });
            }
            if (tries > 60) clearInterval(timer);
          }, 250);
        })(\(quoted)[0]);
        """
        view.evaluateJavaScript(js, completionHandler: nil)
    }

    /// The AstroBin image id of what is shown: www.astrobin.com/<id>/, app.astrobin.com/i/<id>,
    /// or a search page with an image open in its viewer (…&i=<id>).
    var imageID: String? {
        guard let u = url, u.host?.contains("astrobin.com") == true else { return nil }
        let comps = URLComponents(url: u, resolvingAgainstBaseURL: false)
        if let i = comps?.queryItems?.first(where: { $0.name == "i" })?.value, !i.isEmpty { return i }
        let parts = u.path.split(separator: "/").map(String.init)
        if parts.first == "i", parts.count >= 2 { return parts[1] }
        if let first = parts.first, first.range(of: #"^[a-z0-9]{4,8}$"#, options: .regularExpression) != nil,
           !["search", "forum", "users", "equipment", "explore", "iotd", "groups", "help", "api"].contains(first) {
            return first
        }
        return nil
    }

    var onImagePage: Bool { imageID != nil }

    /// The shown image's address (AstroBin's large rendering, as used for link previews) and title.
    @MainActor
    func currentImage() async -> (image: URL, title: String)? {
        if let id = imageID, let page = URL(string: "https://www.astrobin.com/\(id)/") {
            var req = URLRequest(url: page)
            req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
                         forHTTPHeaderField: "User-Agent")
            if let (data, _) = try? await URLSession.shared.data(for: req),
               let html = String(data: data, encoding: .utf8),
               let img = Self.meta("og:image", in: html), let u = URL(string: img) {
                return (u, Self.meta("og:title", in: html) ?? "AstroBin image \(id)")
            }
        }
        // Otherwise ask the page itself.
        let js = """
        (function(){
          function meta(p){ var m=document.querySelector('meta[property="'+p+'"]'); return m?m.content:null; }
          return JSON.stringify({img: meta('og:image'), title: meta('og:title') || document.title});
        })()
        """
        guard let s = try? await view.evaluateJavaScript(js) as? String,
              let d = s.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let img = o["img"] as? String, let u = URL(string: img) else { return nil }
        return (u, (o["title"] as? String) ?? "AstroBin image")
    }

    private static func meta(_ property: String, in html: String) -> String? {
        let pattern = #"<meta[^>]+property=["']\#(property)["'][^>]+content=["']([^"']+)["']"#
        let alt = #"<meta[^>]+content=["']([^"']+)["'][^>]+property=["']\#(property)["']"#
        for p in [pattern, alt] {
            if let re = try? NSRegularExpression(pattern: p, options: [.caseInsensitive]),
               let m = re.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
               let r = Range(m.range(at: 1), in: html) {
                return String(html[r]).replacingOccurrences(of: "&amp;", with: "&")
            }
        }
        return nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        url = webView.url
        if let t = pendingSearch, webView.url?.path.hasPrefix("/search") == true {
            pendingSearch = nil
            typeSearch(t)
        }
    }
}

struct WebViewHost: NSViewRepresentable {
    let web: AstroBinWeb
    func makeNSView(context: Context) -> WKWebView { web.view }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

// MARK: - Window

struct AstroBinBrowser: View {
    @EnvironmentObject var pipe: Pipeline
    @EnvironmentObject var proc: Processor
    @Environment(\.openWindow) private var openWindow
    @StateObject private var web = AstroBinWeb()
    @State private var target = ""
    @State private var filters = ""
    @State private var status: String?
    @State private var fetching = false
    /// The stack the search terms were filled in for.
    @State private var filledFor: String?

    private var stackKey: String {
        "\((pipe.combinedURL ?? pipe.hoURL ?? pipe.soURL)?.path ?? "")|\(pipe.hoOnly)"
    }

    /// Fills the search with the object and HO / SHO of the stack in step 1 (again whenever the stack
    /// or the workflow changes; your own edits stay until then).
    private func fillTerms() {
        guard filledFor != stackKey else { return }
        filledFor = stackKey
        let t = AstroBinSearch.terms(pipe: pipe, proc: proc)
        target = t.target
        filters = t.filters
        if target.isEmpty {
            if web.url == nil { web.load(URL(string: "https://app.astrobin.com/search")!) }
        } else {
            search()
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { web.view.goBack() } label: { Image(systemName: "chevron.left") }
                    .disabled(!web.canGoBack)
                Button { web.view.goForward() } label: { Image(systemName: "chevron.right") }
                    .disabled(!web.canGoForward)
                ITextField("Target (e.g. NGC 7000)", text: $target)
                    .frame(minWidth: 160)
                    .onSubmit { search() }
                ITextField("Filters / palette (e.g. SHO)", text: $filters)
                    .frame(width: 170)
                    .onSubmit { search() }
                Button("Search") { search() }
                    .disabled(target.trimmingCharacters(in: .whitespaces).isEmpty)
                if web.loading { ProgressView().controlSize(.small) }
                Spacer()
                Button {
                    Task { await useAsReference() }
                } label: {
                    Label("Use as reference", systemImage: "sparkle.magnifyingglass")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!web.onImagePage || fetching)
                .help(web.onImagePage ? "Use the image shown here for Match Reference"
                                      : "Open an image from the results first")
            }
            .padding(8)
            Divider()
            WebViewHost(web: web)
            Divider()
            HStack {
                Text(status ?? "Open a result, then “Use as reference”. Images belong to their authors and are only analysed on this Mac.")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if let u = web.url { Text(u.host ?? "").font(.caption).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
        }
        .frame(minWidth: 900, minHeight: 600)
        .onAppear { fillTerms() }
        .onChange(of: stackKey) { _ in fillTerms() }
    }

    private func search() {
        let text = [target, filters].map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        guard !text.isEmpty else { return }
        status = "Searching AstroBin for “\(text)”…"
        web.search(text)
    }

    private func useAsReference() async {
        fetching = true
        defer { fetching = false }
        guard let page = web.url, let found = await web.currentImage() else {
            status = "Could not find the image on this page."
            return
        }
        status = "Downloading “\(found.title)”…"
        do {
            // The page's share image is only a small preview (about 620 px), too small to find stars in.
            // AstroBin also serves larger renderings of every image; take the largest that comes back.
            var sources: [URL] = []
            if let id = web.imageID {
                for rev in ["final", "0"] {
                    for size in ["qhd", "hd"] {
                        if let u = URL(string: "https://www.astrobin.com/\(id)/\(rev)/rawthumb/\(size)/") { sources.append(u) }
                    }
                }
            }
            sources.append(found.image)
            var got: (URL, URLResponse)?
            for src in sources {
                guard let res = try? await URLSession.shared.download(from: src) else { continue }
                let response = res.1
                guard (response as? HTTPURLResponse)?.statusCode ?? 200 < 400,
                      (response.mimeType ?? "image/").hasPrefix("image/") else { continue }
                let bytes = (try? FileManager.default.attributesOfItem(atPath: res.0.path)[.size] as? Int) ?? 0
                if bytes > 150_000 || src == sources.last { got = res; break }
                if got == nil { got = res }
            }
            guard let result = got else { throw URLError(.badServerResponse) }
            let tmp = result.0, response = result.1
            let mimeExt = response.mimeType?.components(separatedBy: "/").last ?? "jpg"
            let ext = ["jpeg", "jpg", "png", "tiff", "webp", "gif"].contains(mimeExt) ? (mimeExt == "jpeg" ? "jpg" : mimeExt) : "jpg"
            // kept with the work files (so a project can include it), else in the temporary folder
            // kept per deep-sky object (shared by its stacks), else in the temporary folder
            let dir = ReferenceLibrary.folder(pipe: pipe, proc: proc) ?? FileManager.default.temporaryDirectory
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let safe = found.title.components(separatedBy: CharacterSet(charactersIn: "/:\\?%*|\"<>")).joined(separator: "-")
            let dest = dir.appendingPathComponent("\(safe.prefix(60)) \(UUID().uuidString.prefix(4)).\(ext)")
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: tmp, to: dest)
            ReferenceInbox.shared.item = .init(file: dest, title: found.title, page: page)
            status = "“\(found.title)” is now the reference in Match Reference."
            openWindow(id: "match")
        } catch {
            status = "Download failed: \(error.localizedDescription)"
        }
    }
}
