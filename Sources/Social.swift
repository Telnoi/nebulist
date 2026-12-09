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
import ImageIO
import UniformTypeIdentifiers

// MARK: - Social media (step 14)
//
// Prepares the finished images for the usual astrophotography channels: a caption with the object and
// the data from the FITS header (integration time, number of subs, date and time, equipment), images
// exported at a good size for posting, and per channel a button that copies the caption, shows the images
// in Finder (to drag into the post) and opens the right page in your browser.
//
// Nothing is posted automatically: you check and send every post yourself. Facebook has not allowed
// other apps to post into groups since April 2024 (it removed its Groups API), and the other networks
// need developer accounts for it, so this is the way that works for every channel.

enum SocialKind: String, Codable, CaseIterable, Identifiable {
    case facebook, facebookGroups, instagram, x, threads, bluesky, mastodon, reddit, astrobin, flickr
    var id: String { rawValue }

    var name: String {
        switch self {
        case .facebook: return LS("Facebook (profile or page)")
        case .facebookGroups: return LS("Facebook groups")
        case .instagram: return "Instagram"
        case .x: return "X (Twitter)"
        case .threads: return "Threads"
        case .bluesky: return "Bluesky"
        case .mastodon: return "Mastodon"
        case .reddit: return "Reddit"
        case .astrobin: return "AstroBin"
        case .flickr: return "Flickr"
        }
    }

    var icon: String {
        switch self {
        case .facebook: return "person.crop.square"
        case .facebookGroups: return "person.3"
        case .instagram: return "camera"
        case .x: return "xmark.square"
        case .threads: return "at"
        case .bluesky: return "cloud"
        case .mastodon: return "bubble.left.and.bubble.right"
        case .reddit: return "text.bubble"
        case .astrobin: return "sparkles"
        case .flickr: return "photo.on.rectangle"
        }
    }

    /// Channels with several places to post (groups, subreddits).
    var hasTargets: Bool { self == .facebookGroups || self == .reddit }

    /// Longest caption the channel takes (nil: long enough for the whole caption).
    var limit: Int? {
        switch self {
        case .x: return 280
        case .threads, .bluesky: return 300
        case .mastodon: return 500
        case .instagram: return 2200
        default: return nil
        }
    }

    var help: String {
        switch self {
        case .facebook: return LS("Opens Facebook (or your page, if you enter its address). The caption is copied; paste it and drag the images in.")
        case .facebookGroups: return LS("The astrophotography groups you post in. Add each group's address (open the group in your browser and copy it from the address bar). Ticked groups are preselected in step 14. Facebook does not let apps post into groups, so each group opens in your browser with the caption copied.")
        case .instagram: return LS("Opens Instagram on the web, where you can create a post. The caption is copied.")
        case .x: return LS("Opens a new post with the caption filled in (shortened to fit 280 characters). Drag the image in.")
        case .threads: return LS("Opens a new Threads post with the caption filled in (shortened to fit).")
        case .bluesky: return LS("Opens a new Bluesky post with the caption filled in (shortened to 300 characters).")
        case .mastodon: return LS("Opens a new post on your Mastodon server with the caption filled in. Enter your server, e.g. mastodon.social or astrodon.social.")
        case .reddit: return LS("The subreddits you post in, e.g. astrophotography or AskAstrophotography. Opens the image-post page with the title filled in; the full caption is copied for the first comment, as many astro subreddits ask for acquisition details there.")
        case .astrobin: return LS("Opens AstroBin's upload page. The caption is copied for the description.")
        case .flickr: return LS("Opens Flickr's upload page. The caption is copied for the description.")
        }
    }
}

struct SocialTarget: Codable, Identifiable, Equatable {
    var id = UUID()
    var name = ""
    /// Group address (Facebook) or subreddit name (Reddit).
    var address = ""
    /// Preselected in step 14.
    var selected = true
}

struct SocialChannel: Codable, Identifiable, Equatable {
    var kind: SocialKind
    var enabled = false
    var targets: [SocialTarget] = []
    /// Mastodon server, or the address of your Facebook page.
    var address = ""
    var id: String { kind.rawValue }
}

struct SocialSettings: Codable, Equatable {
    var channels: [SocialChannel] = SocialKind.allCases.map { k in
        var c = SocialChannel(kind: k)
        if k == .reddit { c.targets = [SocialTarget(name: "r/astrophotography", address: "astrophotography")] }
        return c
    }
    var hashtags = "#astrophotography #astronomy #narrowband #deepsky #dwarflab"
    var includeEquipment = true
    var includeCoordinates = false
    var useEmoji = true
    var mention = true
    /// Set once the channels have been chosen.
    var setUp = false

    var anyEnabled: Bool { channels.contains { $0.enabled } }

    /// Keeps saved settings working when channels are added in later versions.
    mutating func completeChannels() {
        for k in SocialKind.allCases where !channels.contains(where: { $0.kind == k }) {
            channels.append(SocialChannel(kind: k))
        }
        channels.sort { SocialKind.allCases.firstIndex(of: $0.kind)! < SocialKind.allCases.firstIndex(of: $1.kind)! }
    }
}

@MainActor
final class SocialStore: ObservableObject {
    static let shared = SocialStore()
    private static let key = "socialSettings"
    @Published var settings: SocialSettings {
        didSet { if let d = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(d, forKey: Self.key) } }
    }
    init() {
        var s = (UserDefaults.standard.data(forKey: Self.key)).flatMap { try? JSONDecoder().decode(SocialSettings.self, from: $0) } ?? SocialSettings()
        s.completeChannels()
        settings = s
    }
}

// MARK: - Settings form (Settings window, and the setup sheet in step 14)

struct SocialSettingsForm: View {
    @ObservedObject var store = SocialStore.shared
    @Environment(\.openWindow) private var openWindow
    @AppStorage("socialUseAppBrowser") private var inAppBrowser = true
    @State private var pasteNote: String?

    /// Opens a page in the Nebulist browser or in your default browser, as chosen in step 14.
    private func show(_ u: URL) {
        if inAppBrowser {
            SocialWeb.shared.load(u)
            openWindow(id: "social-browser")
        } else {
            NSWorkspace.shared.open(u)
        }
    }

    /// Adds the Facebook group or subreddit whose address is on the clipboard (copied from any browser).
    private func pasteTarget(_ kind: SocialKind) {
        let text = (NSPasteboard.general.string(forType: .string) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: text), let host = u.host else {
            pasteNote = LS("No address on the clipboard: copy the address from your browser's address bar first.")
            return
        }
        let parts = u.path.split(separator: "/").map(String.init)
        if kind == .facebookGroups, host.contains("facebook.com"), parts.count >= 2, parts[0] == "groups" {
            let id = parts[1]
            // the group's name is not readable from outside Facebook: its address name, editable here
            let name = id.allSatisfy(\.isNumber) ? "Facebook group \(id)" : id.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: ".", with: " ").capitalized
            SocialChannelsEdit.add(SocialTarget(name: name, address: "https://www.facebook.com/groups/\(id)/", selected: true), to: .facebookGroups)
            pasteNote = "Added “\(name)”. You can change its name in the list."
        } else if kind == .reddit, host.contains("reddit.com"), parts.count >= 2, parts[0] == "r" {
            SocialChannelsEdit.add(SocialTarget(name: "r/\(parts[1])", address: parts[1], selected: true), to: .reddit)
            pasteNote = "Added r/\(parts[1])."
        } else {
            pasteNote = kind == .reddit ? "The clipboard holds no subreddit address (reddit.com/r/…)." : LS("The clipboard holds no Facebook group address (facebook.com/groups/…).")
        }
    }

    var body: some View {
        ForEach($store.settings.channels) { $ch in
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: ch.kind.icon).frame(width: 18)
                    Toggle(ch.kind.name, isOn: $ch.enabled)
                    InfoButton(text: ch.kind.help)
                    Spacer()
                }
                if ch.enabled {
                    switch ch.kind {
                    case .mastodon:
                        TextField(LS("Your server (e.g. mastodon.social)"), text: $ch.address)
                            .textFieldStyle(.roundedBorder).padding(.leading, 26)
                    case .facebook:
                        TextField(LS("Your page address (optional, e.g. facebook.com/yourpage)"), text: $ch.address)
                            .textFieldStyle(.roundedBorder).padding(.leading, 26)
                    case .facebookGroups:
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Button(LS("Your groups on Facebook…")) {
                                    show(URL(string: "https://www.facebook.com/groups/joins/")!)
                                }
                                Button(LS("Paste group link")) { pasteTarget(.facebookGroups) }
                                InfoButton(text: inAppBrowser
                                    ? "Opens your groups on Facebook in the Nebulist browser (sign in there once). Open a group and click “Add this group” there; it is added here, ticked. Or copy a group's address in any browser and click “Paste group link”. Facebook does not let apps read your list of groups."
                                    : LS("Opens your groups on Facebook in your default browser. Open a group, copy its address from the address bar (⌘L, ⌘C) and click “Paste group link”: it is added here, ticked. Facebook does not let apps read your list of groups."))
                            }
                            .padding(.leading, 26)
                            if let n = pasteNote { Text(n).font(.caption).foregroundStyle(.secondary).padding(.leading, 26) }
                            targetsEditor($ch)
                        }
                    case .reddit:
                        VStack(alignment: .leading, spacing: 6) {
                            RedditImportControls().padding(.leading, 26)
                            HStack {
                                Button(LS("Paste subreddit link")) { pasteTarget(.reddit) }
                                if let n = pasteNote { Text(n).font(.caption).foregroundStyle(.secondary) }
                            }
                            .padding(.leading, 26)
                            targetsEditor($ch)
                        }
                    default:
                        EmptyView()
                    }
                }
            }
            .padding(.vertical, 2)
        }
        Toggle(LS("Equipment in the caption (telescope, focal length, gain, sensor temperature)"), isOn: $store.settings.includeEquipment)
        Toggle(LS("Coordinates in the caption (RA / Dec)"), isOn: $store.settings.includeCoordinates)
        Toggle(LS("Emoji in the caption"), isOn: $store.settings.useEmoji)
        Toggle(LS("Mention “Processed with Nebulist” with its download link"), isOn: $store.settings.mention)
    }

    @ViewBuilder private func targetsEditor(_ ch: Binding<SocialChannel>) -> some View {
        let groups = ch.wrappedValue.kind == .facebookGroups
        VStack(alignment: .leading, spacing: 4) {
            ForEach(ch.targets) { $t in
                HStack(spacing: 6) {
                    Toggle("", isOn: $t.selected).labelsHidden()
                        .help(LS("Preselected in step 14"))
                    TextField(groups ? LS("Group name") : LS("Name"), text: $t.name).textFieldStyle(.roundedBorder).frame(width: 150)
                    TextField(groups ? "https://www.facebook.com/groups/…" : LS("subreddit, e.g. astrophotography"), text: $t.address)
                        .textFieldStyle(.roundedBorder)
                    Button {
                        ch.wrappedValue.targets.removeAll { $0.id == t.id }
                    } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                }
            }
            Button {
                ch.wrappedValue.targets.append(SocialTarget())
            } label: {
                Label(groups ? LS("Add a group") : LS("Add a subreddit"), systemImage: "plus.circle")
            }
            .buttonStyle(.borderless)
            Text(groups ? LS("Ticked groups are preselected when you post.") : LS("Ticked subreddits are preselected when you post."))
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.leading, 26)
    }
}

/// Section for the Settings window.
struct SocialSettingsSection: View {
    var body: some View {
        Section {
            SocialSettingsForm()
        } header: {
            Text(LS("Social media (step 14)"))
        } footer: {
            Text(LS("Choose where you post your results. Step 13 prepares the caption and images for each channel and opens the page to post on; you check and send every post yourself."))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - What the FITS header says

struct ImageFacts {
    struct Layer { var filter: String; var frames: Int; var seconds: Double }
    var object = ""          // e.g. "NGC 7000"
    var commonName: String?  // e.g. "North America Nebula"
    var catalogue = ""       // as in the header, e.g. "C 20"
    var layers: [Layer] = []
    var subLength: Double?   // seconds, when all layers share it
    var date: Date?
    var telescope = ""
    var focalLength: Double?
    var gain: Int?
    var temperature: Double?
    var ra: Double?, dec: Double?
    var hoOnly = false
    /// "SHO", "HOO", "Hα"… (the lines used).
    var palette = "SHO"

    var frames: Int { layers.reduce(0) { $0 + $1.frames } }
    var seconds: Double { layers.reduce(0) { $0 + $1.seconds } }

    /// Reads the stacks loaded in workflow step 1 (headers only).
    @MainActor static func read(pipe: Pipeline, proc: Processor) -> ImageFacts {
        var f = ImageFacts()
        f.hoOnly = pipe.hoOnly
        f.palette = pipe.palette
        var hdus: [FITS.HDU] = []
        var seenFiles = Set<URL>()
        for u in pipe.activeSources.map(\.url) where !seenFiles.contains(u) {
            seenFiles.insert(u)
            if let list = try? (StackFile.isXISF(u) ? XISF.hdus(u) : FITS.hdus(u)) { hdus += list }
        }
        func value(_ hdu: FITS.HDU, _ k: String) -> String? {
            guard var v = hdu.kv[k]?.trimmingCharacters(in: .whitespaces), !v.isEmpty else { return nil }
            if v.hasPrefix("'") { v = String(v.dropFirst().prefix { $0 != "'" }) }
            v = v.trimmingCharacters(in: .whitespaces)
            return v.isEmpty ? nil : v
        }
        // the object, as the AstroBin search finds it (Caldwell → NGC)
        let header = hdus.flatMap(\.cards) + (proc.full?.header ?? [])
        let name = pipe.combinedURL?.deletingPathExtension().lastPathComponent
        f.object = AstroBinSearch.defaultTerms(header: header, fileName: name, hoOnly: pipe.hoOnly).target
        f.catalogue = hdus.compactMap { value($0, "OBJECT") }.first ?? ""
        f.commonName = commonNames[f.object.replacingOccurrences(of: " ", with: "").uppercased()]
        // layers: the image extensions with a filter and a frame count (the primary HDU repeats one of them)
        var seen = Set<String>()
        for h in hdus where h.isImage {
            guard let n = h.frames, n > 0, let t = h.exposure else { continue }
            let filt = h.filter.isEmpty ? "Stack" : h.filter
            let key = "\(filt)|\(n)|\(t)"
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            if pipe.hoOnly && filt.uppercased().hasPrefix("S") { continue }
            f.layers.append(Layer(filter: filt, frames: n, seconds: t))
        }
        // when the primary HDU is the same data as an extension, it was skipped above; when a layer appears
        // only in the primary, it is kept
        let subs = f.layers.map { $0.seconds / Double(max(1, $0.frames)) }
        if let s = subs.first, subs.allSatisfy({ abs($0 - s) < 0.5 }) { f.subLength = s.rounded() }
        for h in hdus {
            if f.date == nil, let d = value(h, "DATE-OBS") { f.date = parseDate(d) }
            if f.telescope.isEmpty, let t = value(h, "TELESCOP") {
                let origin = value(h, "ORIGIN") ?? ""
                f.telescope = origin.isEmpty || t.uppercased().contains(origin.uppercased()) ? t : "\(origin.capitalized) \(t)"
            }
            if f.focalLength == nil, let v = value(h, "FOCALLEN").flatMap(Double.init) { f.focalLength = v }
            if f.gain == nil, let v = value(h, "GAIN").flatMap({ Double($0) }) { f.gain = Int(v) }
            if f.temperature == nil, let v = (value(h, "DET-TEMP") ?? value(h, "CCD-TEMP")).flatMap(Double.init) { f.temperature = v }
            if f.ra == nil, let v = (value(h, "RA") ?? value(h, "OBJCTRA")).flatMap(Double.init) { f.ra = v }
            if f.dec == nil, let v = (value(h, "DEC") ?? value(h, "OBJCTDEC")).flatMap(Double.init) { f.dec = v }
        }
        return f
    }

    static func parseDate(_ s: String) -> Date? {
        let fmts = ["yyyy-MM-dd'T'HH:mm:ss.SSS", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd"]
        for fm in fmts {
            let d = DateFormatter()
            d.locale = Locale(identifier: "en_US_POSIX")
            d.timeZone = TimeZone(identifier: "UTC")
            d.dateFormat = fm
            if let v = d.date(from: s) { return v }
        }
        return nil
    }

    static func duration(_ s: Double) -> String {
        let m = Int((s / 60).rounded())
        if m < 60 { return "\(m) min" }
        return m % 60 == 0 ? "\(m / 60) h" : "\(m / 60) h \(m % 60) min"
    }

    static func filterName(_ f: String) -> String {
        switch f.uppercased() {
        case "SO", "SOO": return "SII + OIII"
        case "HO", "HOO": return "Hα + OIII"
        case "S", "SII": return "SII"
        case "H", "HA": return "Hα"
        case "O", "OIII": return "OIII"
        case "DUO-BAND", "DUAL": return "dual-band"
        default: return f
        }
    }

    static let commonNames: [String: String] = [
        "NGC7000": LS("North America Nebula"), "IC5070": LS("Pelican Nebula"), "NGC6888": LS("Crescent Nebula"),
        "IC1396": LS("Elephant's Trunk Nebula"), "NGC7635": LS("Bubble Nebula"), "M16": LS("Eagle Nebula"),
        "M8": LS("Lagoon Nebula"), "M20": LS("Trifid Nebula"), "M17": LS("Omega Nebula"), "NGC2237": LS("Rosette Nebula"),
        "NGC2244": LS("Rosette Nebula"), "IC434": LS("Horsehead Nebula"), "NGC6960": LS("Western Veil Nebula"),
        "NGC6992": LS("Eastern Veil Nebula"), "NGC6995": LS("Eastern Veil Nebula"), "IC1805": LS("Heart Nebula"),
        "IC1848": LS("Soul Nebula"), "M27": LS("Dumbbell Nebula"), "M57": LS("Ring Nebula"), "NGC281": LS("Pacman Nebula"),
        "SH2-155": LS("Cave Nebula"), "NGC7380": LS("Wizard Nebula"), "IC405": LS("Flaming Star Nebula"),
        "IC410": LS("Tadpoles Nebula"), "NGC2264": LS("Cone Nebula"), "IC443": LS("Jellyfish Nebula"),
        "NGC1499": LS("California Nebula"), "NGC3372": LS("Carina Nebula"), "M1": LS("Crab Nebula"),
        "M42": LS("Orion Nebula"), "M43": LS("De Mairan's Nebula"), "M31": LS("Andromeda Galaxy"), "M33": LS("Triangulum Galaxy"),
        "NGC7293": LS("Helix Nebula"), "IC5146": LS("Cocoon Nebula"), "NGC7023": LS("Iris Nebula"),
        "SH2-129": LS("Flying Bat Nebula"), "NGC6914": "NGC 6914", "IC1318": LS("Butterfly Nebula"),
        "NGC1976": LS("Orion Nebula"), "SH2-101": LS("Tulip Nebula"), "NGC2359": "Thor's Helmet",
        "IC2177": LS("Seagull Nebula"), "NGC6820": "NGC 6820", "IC417": LS("Spider Nebula"), "NGC1893": LS("Fly Nebula"),
    ]
}

// MARK: - Caption

enum SocialCaption {
    static func build(_ f: ImageFacts, _ s: SocialSettings, images: SocialImages) -> String {
        let e = s.useEmoji
        var lines: [String] = []
        var title = f.object.isEmpty ? "Deep-sky object" : f.object
        if let c = f.commonName, c != f.object { title += " – \(c)" }
        lines.append(title)
        let palette = f.palette == "SHO" ? "SHO narrowband (Hubble palette)"
            : f.palette == "HOO" ? "HOO bicolour"
            : f.palette == "RGB" ? "broadband colour (RGB)" : "\(f.palette) narrowband"
        let which: String = {
            switch images {
            case .stars: return ""
            case .starless: return LS(", starless")
            case .both: return LS(", with and without stars")
            }
        }()
        lines.append(palette + which)
        lines.append("")
        if f.frames > 0 {
            var t = (e ? "📷 " : "") + "Integration: \(ImageFacts.duration(f.seconds))"
            if let sub = f.subLength { t += " (\(f.frames) × \(Int(sub)) s)" } else { t += " (\(f.frames) subs)" }
            lines.append(t)
            if f.layers.count > 1 {
                for l in f.layers {
                    var u = "  • \(ImageFacts.filterName(l.filter)): \(l.frames) subs, \(ImageFacts.duration(l.seconds))"
                    if f.subLength == nil { u += " (\(Int((l.seconds / Double(max(1, l.frames))).rounded())) s each)" }
                    lines.append(u)
                }
            }
        }
        if let d = f.date {
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_GB")
            df.timeZone = TimeZone(identifier: "UTC")
            df.dateFormat = LS("d MMMM yyyy, HH:mm")
            lines.append((e ? "📅 " : "") + "Captured: \(df.string(from: d)) UTC")
        }
        if s.includeEquipment {
            var parts: [String] = []
            if !f.telescope.isEmpty { parts.append(f.telescope) }
            if let fl = f.focalLength { parts.append(LS("{0} mm", Int(fl))) }
            if let g = f.gain { parts.append(LS("gain {0}", g)) }
            if let t = f.temperature { parts.append(LS("sensor {0} °C", Int(t.rounded()))) }
            if !parts.isEmpty { lines.append((e ? "🔭 " : "") + parts.joined(separator: " · ")) }
        }
        if s.includeCoordinates, let ra = f.ra, let dec = f.dec {
            lines.append((e ? "📍 " : "") + "RA \(hms(ra / 15)) · Dec \(dms(dec))")
        }
        if s.mention { lines.append((e ? "🛠 " : "") + "Processed with Nebulist, free for Mac: " + SocialCaption.downloadURL) }
        return lines.joined(separator: "\n")
    }

    /// The caption shortened for a channel's limit: detail lines go first, the title last.
    /// Where people can download Nebulist (always the newest release).
    static let downloadURL = "https://github.com/Telnoi/nebulist/releases/latest"

    static func fit(_ caption: String, limit: Int?) -> String {
        guard let limit, caption.count > limit else { return caption }
        var lines = caption.components(separatedBy: "\n")
        // drop the bullet lines, then the equipment/coordinates
        for pass in 0..<3 {
            if lines.joined(separator: "\n").count <= limit { break }
            switch pass {
            case 0: lines.removeAll { $0.hasPrefix("  • ") }
            case 1: lines.removeAll { $0.contains("🔭") || $0.contains("📍") || $0.contains("Processed with") || $0.contains(" mm ·") }
            default: break
            }
        }
        var out = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if out.count > limit { out = String(out.prefix(limit - 1)) + "…" }
        return out
    }

    /// One line, for Reddit titles.
    static func title(_ f: ImageFacts) -> String {
        var t = f.object.isEmpty ? "Deep-sky object" : f.object
        if let c = f.commonName, c != f.object { t += " – the \(c)" }
        t += " in \(f.palette)"
        var extra: [String] = []
        if f.seconds > 0 { extra.append(ImageFacts.duration(f.seconds)) }
        if !f.telescope.isEmpty { extra.append(f.telescope) }
        if !extra.isEmpty { t += " (" + extra.joined(separator: ", ") + ")" }
        return t
    }

    static func hms(_ h: Double) -> String {
        let total = Int((h * 3600).rounded())
        return String(format: "%02dh %02dm %02ds", total / 3600, (total / 60) % 60, total % 60)
    }

    static func dms(_ d: Double) -> String {
        let s = d < 0 ? "−" : "+"
        let total = Int((abs(d) * 3600).rounded())
        return String(format: "%@%02d° %02d′ %02d″", s, total / 3600, (total / 60) % 60, total % 60)
    }
}

// MARK: - Model

enum SocialImages: String, CaseIterable, Identifiable {
    case stars = "With stars"
    case starless = "Starless"
    case both = "Both"
    var id: String { rawValue }
}

@MainActor
final class SocialModel: ObservableObject {
    static let shared = SocialModel()
    @Published var images: SocialImages = .stars
    /// Post the signed versions from the Signature builder (step 13). Only counts once step 13 is completed
    /// (a signed version saved); see `signed`.
    @Published var withSignature = true
    /// Posting with signature: chosen, and step 13 completed.
    var signed: Bool { withSignature && SignatureModel.shared.saved }
    /// The toggle was set by you or by step 13's Next step (else it follows whether a signature exists).
    var signatureChosen = false
    /// The signed versions are being made for posting.
    @Published var signing = false
    @Published var caption = ""
    /// The caption was edited by hand (so it is not rebuilt by itself).
    @Published var edited = false
    @Published private(set) var exported: [URL] = []
    @Published private(set) var thumbnails: [CGImage] = []
    @Published private(set) var opened: Set<String> = []
    @Published private(set) var busy: String?
    @Published private(set) var status: String?
    /// Something was opened for posting (the step counts as done).
    @Published private(set) var posted = false
    private var exportKey = ""

    func reset() {
        caption = ""
        edited = false
        exported = []
        thumbnails = []
        opened = []
        posted = false
        exportKey = ""
        status = nil
        signatureChosen = false
        signing = false
    }

    /// The files to post: with signature, the signed versions from the Signature builder; without, the
    /// final image (Star composer) and the starless result (Processing).
    typealias Source = (label: String, url: URL?, image: AstroImage?)

    func sources(proc: Processor, comp: StarComposerModel) -> [Source] {
        let sig = SignatureModel.shared
        let stars: Source = (label: "stars", url: signed ? sig.signedFinal : comp.savedURL, image: nil)
        let starless: Source = signed ? (label: "starless", url: sig.signedStarless, image: nil)
                                             : (label: "starless", url: nil, image: proc.full)
        switch images {
        case .stars: return [stars]
        case .starless: return [starless]
        case .both: return [stars, starless]
        }
    }

    func available(proc: Processor, comp: StarComposerModel) -> String? {
        for s in sources(proc: proc, comp: comp) where s.url == nil && s.image == nil {
            if s.label == "stars" && comp.savedURL == nil { return LS("No final image with stars yet: save it in Star composer (step 11).") }
            if s.label == "starless" && proc.full == nil { return LS("No starless image yet (step 10).") }
            return signing ? "Adding your signature…" : LS("The signed version is not made yet.")
        }
        return nil
    }

    /// JPEG copies sized for posting (long side 2560 px), in the work folder's "Social" folder.
    func export(pipe: Pipeline, proc: Processor, comp: StarComposerModel) async -> [URL] {
        let src = sources(proc: proc, comp: comp)
        // a file saved again under the same name counts as new (its modification time is part of the key)
        func stamp(_ u: URL) -> String {
            let d = (try? FileManager.default.attributesOfItem(atPath: u.path)[.modificationDate] as? Date) ?? nil
            return "\(u.path)@\(d?.timeIntervalSince1970 ?? 0)"
        }
        let key = "\(signed);" + src.map { "\($0.label)|\($0.url.map(stamp) ?? "proc\(proc.revision)")" }.joined(separator: ";")
        if key == exportKey, !exported.isEmpty, exported.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) { return exported }
        let dir = (pipe.workDir ?? FileManager.default.temporaryDirectory).appendingPathComponent("Social", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = pipe.settings.outputName.trimmingCharacters(in: .whitespaces)
        let base = (ImageFacts.read(pipe: pipe, proc: proc).object.replacingOccurrences(of: " ", with: "_"))
        let stem = (base.isEmpty ? (name.isEmpty ? "SHO" : name) : base) + ("_" + pipe.palette.replacingOccurrences(of: "α", with: "a"))
        busy = LS("Preparing the images…")
        defer { busy = nil }
        // new names every time (no browser or site can hand on an older copy), the old ones removed
        if let old = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for u in old where u.pathExtension.lowercased() == "jpg" { try? FileManager.default.removeItem(at: u) }
        }
        let tag = (signed ? "_signed" : "") + "_" + String(Int(Date().timeIntervalSince1970) % 1_000_000)
        var out: [URL] = []
        var thumbs: [CGImage] = []
        for s in src {
            let dest = dir.appendingPathComponent(stem + (s.label == "starless" ? "_starless" : "") + tag + ".jpg")
            let ok: Bool
            do {
                ok = try await Jobs.run("Preparing \(s.label) image for posting") {
                    try SocialModel.writeJPEG(url: s.url, image: s.image, to: dest, maxSide: 2560)
                }
            } catch {
                status = error is AbortError ? "Stopped with Esc." : "Could not prepare the image: \(error.localizedDescription)"
                return []
            }
            if ok {
                out.append(dest)
                if let src = CGImageSourceCreateWithURL(dest as CFURL, nil),
                   let t = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                       kCGImageSourceThumbnailMaxPixelSize: 900] as CFDictionary) {
                    thumbs.append(t)
                }
            }
        }
        exported = out
        thumbnails = thumbs
        exportKey = key
        return out
    }

    nonisolated static func writeJPEG(url: URL?, image: AstroImage?, to dest: URL, maxSide: Int) throws -> Bool {
        try? FileManager.default.removeItem(at: dest)
        if let url {
            let ext = url.pathExtension.lowercased()
            if ["jpg", "jpeg", "png", "heic"].contains(ext) {
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let img = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                             kCGImageSourceThumbnailMaxPixelSize: maxSide,
                                                                             kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary),
                      let d = CGImageDestinationCreateWithURL(dest as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return false }
                CGImageDestinationAddImage(d, img, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
                return CGImageDestinationFinalize(d)
            }
            let img = ext == "tif" || ext == "tiff" ? try TIFF.read(url) : try FITS.read(url)
            try SignatureModel.write8(Preview.downsample(img, maxSide: maxSide), to: dest, jpeg: true)
            return true
        }
        if let image {
            try SignatureModel.write8(Preview.downsample(image, maxSide: maxSide), to: dest, jpeg: true)
            return true
        }
        return false
    }

    /// Copies the caption, shows the images in Finder and opens the page to post on (with `show`: in the
    /// sign-in browser, or in your default browser).
    /// `inApp`: the page opens in the Nebulist browser, which fills in the images itself, so no Finder window.
    func open(_ kind: SocialKind, target: SocialTarget?, address: String, facts: ImageFacts, inApp: Bool,
              pipe: Pipeline, proc: Processor, comp: StarComposerModel, show: (URL) -> Void) async {
        let files = await export(pipe: pipe, proc: proc, comp: comp)
        guard !files.isEmpty else { if status == nil { status = LS("No image to post.") }; return }
        SocialWeb.shared.uploadFolder = files.first?.deletingLastPathComponent()
        let text = SocialCaption.fit(caption, limit: kind.limit)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(kind == .reddit ? caption : text, forType: .string)
        if !inApp { NSWorkspace.shared.activateFileViewerSelecting(files) }
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&+=#?"))) ?? "" }
        var url: URL?
        switch kind {
        case .facebook:
            let a = address.trimmingCharacters(in: .whitespaces)
            url = URL(string: a.isEmpty ? "https://www.facebook.com/" : (a.hasPrefix("http") ? a : "https://" + a))
        case .facebookGroups:
            let a = (target?.address ?? "").trimmingCharacters(in: .whitespaces)
            url = URL(string: a.hasPrefix("http") ? a : "https://" + a)
        case .instagram: url = URL(string: "https://www.instagram.com/")
        case .x: url = URL(string: "https://x.com/intent/post?text=" + enc(text))
        case .threads: url = URL(string: "https://www.threads.net/intent/post?text=" + enc(text))
        case .bluesky: url = URL(string: "https://bsky.app/intent/compose?text=" + enc(text))
        case .mastodon:
            var host = address.trimmingCharacters(in: .whitespaces)
            host = host.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "")
            host = host.split(separator: "/").first.map(String.init) ?? host
            url = host.isEmpty ? nil : URL(string: "https://\(host)/share?text=" + enc(text))
        case .reddit:
            var sub = (target?.address ?? "astrophotography").trimmingCharacters(in: .whitespaces)
            if sub.hasPrefix("r/") { sub.removeFirst(2) }
            url = URL(string: "https://www.reddit.com/r/\(sub)/submit?type=IMAGE&title=" + enc(SocialCaption.title(facts)))
        case .astrobin: url = URL(string: "https://www.astrobin.com/upload/")
        case .flickr: url = URL(string: "https://www.flickr.com/photos/upload/")
        }
        guard let url else { status = LS("Enter the address for {0} in Settings first.", kind.name); return }
        show(url)
        opened.insert(kind.rawValue + (target.map { "|" + $0.id.uuidString } ?? ""))
        posted = true
        let where_ = target.map { $0.name.isEmpty ? $0.address : $0.name } ?? kind.name
        let filled: Set<SocialKind> = [.facebook, .facebookGroups, .x, .threads, .bluesky, .mastodon]
        if inApp && filled.contains(kind) {
            status = LS("Opened {0} in the Nebulist browser; the post is filled in there. Check it and send it yourself.", where_)
        } else if inApp {
            status = LS("Opened {0} in the Nebulist browser. The caption is copied (⌘V to paste); add the image{1} with the site's photo button (it opens on them), then check and send it yourself.", where_, files.count > 1 ? "s" : "")
        } else {
            status = kind == .reddit
                ? "Opened \(where_) with the title filled in. The full caption is copied (for the first comment); drag the image from Finder into the post."
                : "Opened \(where_). The caption is copied (⌘V to paste); add the image\(files.count > 1 ? "s" : "") with the post's photo button (it opens on them) or drag them from Finder, then check and send it yourself."
        }
        pipe.addLog("Social Media: opened \(where_)")
    }

    /// Marks a channel or group as opened (the group queue opens them from the browser).
    func markOpened(_ kind: SocialKind, _ target: SocialTarget?) {
        opened.insert(kind.rawValue + (target.map { "|" + $0.id.uuidString } ?? ""))
        posted = true
    }

    func isOpened(_ kind: SocialKind, _ target: SocialTarget?) -> Bool {
        opened.contains(kind.rawValue + (target.map { "|" + $0.id.uuidString } ?? ""))
    }

    /// macOS share menu (Messages, Mail, AirDrop, Notes, …) with the images and the caption.
    func share(from view: NSView?, pipe: Pipeline, proc: Processor, comp: StarComposerModel) async {
        let files = await export(pipe: pipe, proc: proc, comp: comp)
        guard !files.isEmpty, let view else { return }
        var items: [Any] = [caption]
        items += files.map { $0 as Any }
        let picker = NSSharingServicePicker(items: items)
        picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        posted = true
    }
}

// MARK: - View

struct SocialView: View {
    @Environment(\.openWindow) private var openWindow
    @AppStorage("socialUseAppBrowser") private var inAppBrowser = true
    @ObservedObject private var web = SocialWeb.shared
    @EnvironmentObject var pipe: Pipeline
    @EnvironmentObject var proc: Processor
    @EnvironmentObject var comp: StarComposerModel
    @ObservedObject private var model = SocialModel.shared
    @ObservedObject private var store = SocialStore.shared
    @ObservedObject private var sig = SignatureModel.shared
    @State private var showSetup = false
    @State private var shareAnchor: NSView?

    private var facts: ImageFacts { ImageFacts.read(pipe: pipe, proc: proc) }

    var body: some View {
        HStack(spacing: 0) {
            preview
            Divider()
            Form { controls }
                .formStyle(.grouped)
                .frame(width: 400)
        }
        .onAppear {
            if !store.settings.setUp || !store.settings.anyEnabled { showSetup = true }
            if !model.signatureChosen { model.withSignature = sig.saved }
            if model.caption.isEmpty || !model.edited { rebuildCaption() }
        }
        .onChange(of: model.images) { _ in if !model.edited { rebuildCaption() } }
        .onChange(of: store.settings) { _ in if !model.edited { rebuildCaption() } }
        .task(id: "\(model.images.rawValue)|\(model.signed)|\(sig.signedFinal?.path ?? "")|\(sig.signedStarless?.path ?? "")|\(comp.savedURL?.path ?? "")|\(proc.revision)") {
            await refreshImages()
        }
        .sheet(isPresented: $showSetup) { setupSheet }
    }

    /// Makes the signed versions first when posting with signature, then the images to post (the preview).
    private func refreshImages() async {
        if model.signed {
            model.signing = true
            let ok = await sig.ensureSigned(stars: model.images != .starless, starless: model.images != .stars,
                                            proc: proc, comp: comp, pipe: pipe)
            model.signing = false
            guard ok else { return }
        }
        if model.available(proc: proc, comp: comp) == nil {
            _ = await model.export(pipe: pipe, proc: proc, comp: comp)
        }
    }

    private func rebuildCaption() {
        model.caption = SocialCaption.build(facts, store.settings, images: model.images)
        model.edited = false
    }

    private var preview: some View {
        VStack(spacing: 0) {
            if model.thumbnails.isEmpty {
                Text(model.available(proc: proc, comp: comp) ?? (model.busy ?? LS("Preparing…")))
                    .foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 8) {
                    ForEach(Array(model.thumbnails.enumerated()), id: \.offset) { _, t in
                        Image(decorative: t, scale: 1).resizable().aspectRatio(contentMode: .fit)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .opacity(model.signing || model.busy != nil ? 0.35 : 1)
                .overlay {
                    if let what = model.signing ? "Adding your signature…" : model.busy {
                        ProgressView(what).padding(16)
                            .background(RoundedRectangle(cornerRadius: 10).fill(.regularMaterial))
                    }
                }
            }
            Divider()
            LogView().frame(height: 110)
        }
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    @ViewBuilder private var controls: some View {
        Section {
            Toggle(LS("With signature"), isOn: Binding(get: { model.signed },
                                                    set: { model.withSignature = $0; model.signatureChosen = true }))
                .disabled(!sig.saved)
                .info(LS("On: the images are posted with your signature from the Signature builder (step 13). Available once step 13 is completed (a signed version saved, for example with its Next step); on by default then. If the signature changed since, or another image is chosen here, the signed version is made now and saved next to your final image. Off: the images are posted without signature.\n\nThe preview on the left always shows exactly what will be posted."))
            if !sig.saved {
                HStack {
                    Text(LS("The Signature builder (step 13) is not completed yet.")).font(.caption).foregroundStyle(.secondary)
                    Button(LS("Open the Signature builder")) {
                        pipe.selectedStage = .signature
                    }
                    .buttonStyle(.link).font(.caption)
                }
            }
        } header: { Text(LS("Signature")) }

        Section {
            Picker(LS("Post"), selection: $model.images) {
                ForEach(SocialImages.allCases) { Text(LS($0.rawValue)).tag($0) }
            }
            .pickerStyle(.segmented)
            .info(LS("Which image to post: the final image with stars, the starless one, or both together. With signature on, the signed versions are used (made now if needed)."))
            if let a = model.available(proc: proc, comp: comp) {
                Text(a).font(.caption).foregroundStyle(.orange)
            } else {
                Text(usedFiles).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        } header: { Text(LS("Images")) }

        Section {
            TextEditor(text: Binding(get: { model.caption }, set: { model.caption = $0; model.edited = true }))
                .font(.system(.body))
                .frame(minHeight: 200)
            HStack {
                Button(LS("Rebuild from the FITS header")) { rebuildCaption() }
                    .info(LS("Writes the caption again from the stack's header: object and common name, integration time, number of subs per filter, date and time, and (as set in Settings) equipment and coordinates."))
                Spacer()
                Text(LS("{0} characters", model.caption.count)).font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text(LS("Caption"))
        } footer: {
            Text(LS("Shortened automatically where a channel has a limit (X 280, Bluesky and Threads 300, Mastodon 500)."))
        }

        Section {
            let enabled = store.settings.channels.filter(\.enabled)
            if enabled.isEmpty {
                Text(LS("No channels chosen yet.")).foregroundStyle(.secondary)
            }
            ForEach(enabled) { ch in
                if ch.kind.hasTargets {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(ch.kind.name, systemImage: ch.kind.icon).font(.headline)
                        let targets = ch.targets.filter(\.selected)
                        if targets.isEmpty {
                            Text(ch.kind == .facebookGroups ? LS("No groups ticked: add or tick them in the setup.") : LS("No subreddits ticked."))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(targets) { t in
                            channelRow(ch, target: t, title: t.name.isEmpty ? t.address : t.name)
                        }
                        if ch.kind == .facebookGroups && targets.count > 1 && inAppBrowser {
                            Button {
                                Task { await postToGroups(targets) }
                            } label: {
                                Label(LS("Post to ticked groups ({0})", targets.count), systemImage: "list.number")
                            }
                            .disabled(model.busy != nil || model.available(proc: proc, comp: comp) != nil || web.queueIndex != nil)
                            .info(LS("Opens the ticked groups one after the other in the Nebulist browser and fills in each post (caption and images). You check every post and press Post yourself, then “Posted – next group”. Tip: posting the same picture and text into many groups within minutes looks like spam to Facebook; leave some time between groups and vary the caption a little (it can be edited in the browser before you post)."))
                        }
                    }
                } else {
                    channelRow(ch, target: nil, title: ch.kind.name, icon: ch.kind.icon)
                }
            }
            Toggle(LS("Open in the Nebulist browser (signed in once)"), isOn: $inAppBrowser)
                .info(LS("On: pages open in a browser window inside Nebulist, where you sign in to your channels once (kept between sessions), the photo button of a post opens on the prepared images, and “Add this group” adds Facebook groups and subreddits while you browse. Off: pages open in your default browser."))
            if inAppBrowser {
                // sign-ins only matter for the Nebulist browser; your default browser has its own
                HStack {
                    Button(LS("Sign in…")) { openWindow(id: "social-browser") }
                        .help(LS("Opens the Nebulist browser: choose a channel under “Sign in” and sign in there once"))
                    Text(signedInText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            HStack {
                Button(LS("Share…")) { Task { await model.share(from: shareAnchor, pipe: pipe, proc: proc, comp: comp) } }
                    .background(AnchorView(view: $shareAnchor))
                    .info(LS("The macOS share menu with the images and the caption: Messages, Mail, AirDrop, Notes and any other sharing extension you have installed."))
                Spacer()
                Button(LS("Channels…")) { showSetup = true }
            }
            if let b = model.busy { Text(b).font(.caption) }
            if let s = model.status { Text(s).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        } header: {
            Text(LS("Post"))
        } footer: {
            Text(inAppBrowser ? LS("Each button opens the page to post on in the Nebulist browser and fills in the caption and image{0} where the site allows it. You check and send every post yourself; nothing is posted automatically.", model.images == .both ? "s" : "") : LS("Each button copies the caption, shows the image{0} in Finder and opens the page to post on in your browser. You check and send every post yourself; nothing is posted automatically.", model.images == .both ? "s" : ""))
        }
    }

    /// The group queue: images prepared, then the first group opened in the Nebulist browser.
    private func postToGroups(_ targets: [SocialTarget]) async {
        let files = await model.export(pipe: pipe, proc: proc, comp: comp)
        guard !files.isEmpty else { return }
        web.uploadFolder = files.first?.deletingLastPathComponent()
        let text = SocialCaption.fit(model.caption, limit: SocialKind.facebookGroups.limit)
        let items: [SocialWeb.QueueItem] = targets.compactMap { t in
            let a = t.address.trimmingCharacters(in: .whitespaces)
            guard let u = URL(string: a.hasPrefix("http") ? a : "https://" + a) else { return nil }
            return SocialWeb.QueueItem(target: t, url: u,
                                       fill: SocialWeb.Fill(text: text, images: files, openComposer: true, host: "facebook.com"))
        }
        guard !items.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        web.startQueue(items)
        openWindow(id: "social-browser")
    }

    private var signedInText: String {
        let names = SocialSignIn.pages.filter { web.signedIn.contains($0.kind.rawValue) }.map(\.name)
        return names.isEmpty ? "Not signed in anywhere yet" : LS("Signed in: ") + names.joined(separator: ", ")
    }

    private var usedFiles: String {
        model.sources(proc: proc, comp: comp).map { s in
            let what = s.label == "stars" ? "With stars" : "Starless"
            if let u = s.url { return "\(what): \(u.lastPathComponent)" }
            return "\(what): Processing's result"
        }.joined(separator: "\n")
    }

    private func channelRow(_ ch: SocialChannel, target: SocialTarget?, title: String, icon: String? = nil) -> some View {
        HStack {
            if let icon { Image(systemName: icon).frame(width: 18) }
            Text(title)
            if model.isOpened(ch.kind, target) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help(LS("Opened"))
            }
            Spacer()
            Button(LS("Open & post")) {
                Task {
                    await model.open(ch.kind, target: target, address: ch.address, facts: facts, inApp: inAppBrowser, pipe: pipe, proc: proc, comp: comp) { url in
                        if inAppBrowser {
                            // fill in the post once the page has loaded: on Facebook caption and images (the post
                            // box opened first); where the address already carries the text, only the images.
                            // Instagram, Reddit, AstroBin and Flickr use their own upload steps (photo button).
                            let k = ch.kind
                            if [SocialKind.facebook, .facebookGroups, .x, .threads, .bluesky, .mastodon].contains(k), let host = url.host {
                                let textInAddress = [SocialKind.x, .threads, .bluesky, .mastodon].contains(k)
                                web.pendingFill = SocialWeb.Fill(
                                    text: textInAddress ? nil : SocialCaption.fit(model.caption, limit: k.limit),
                                    images: model.exported, openComposer: k == .facebook || k == .facebookGroups,
                                    host: host.replacingOccurrences(of: "www.", with: ""))
                            } else {
                                web.pendingFill = nil
                            }
                            web.fillStatus = nil
                            web.load(url)
                            openWindow(id: "social-browser")
                        } else {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
            }
            .disabled(model.busy != nil || model.available(proc: proc, comp: comp) != nil)
        }
    }

    private var setupSheet: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(LS("Where do you post your results?")).font(.title3.bold())
                Text(LS("Choose your channels; you can change them later in Settings. Facebook groups and subreddits can be preselected."))
                    .foregroundStyle(.secondary)
            }
            .padding(16)
            Divider()
            Form { SocialSettingsForm() }
                .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button(LS("Later")) { showSetup = false }
                Button(LS("Done")) {
                    store.settings.setUp = true
                    showSetup = false
                    if !model.edited { rebuildCaption() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!store.settings.anyEnabled)
            }
            .padding(12)
        }
        .frame(width: 620, height: 640)
    }
}

/// Gives SwiftUI code the NSView of a control (for the share menu's position).
struct AnchorView: NSViewRepresentable {
    @Binding var view: NSView?
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { view = v }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
