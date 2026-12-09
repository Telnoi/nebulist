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

// MARK: - The Control category
//
// Shown above Workflow when Smart telescope control is turned on. Four panels: the night planner (what is in
// view over the horizon tonight), the horizon traced from a photo, the cloud and Moon forecast, and the
// Vespera itself.

enum ControlPanel: String, CaseIterable, Identifiable {
    case planner, cone, horizon, weather, telescope
    var id: String { rawValue }
    var title: String {
        switch self {
        case .planner: return LS("Tonight")
        case .cone: return LS("Sky cone")
        case .horizon: return LS("Horizon")
        case .weather: return LS("Sky forecast")
        case .telescope: return LS("Telescope")
        }
    }
    var icon: String {
        switch self {
        case .planner: return "sparkles"
        case .cone: return "location.north.line"
        case .horizon: return "mountain.2"
        case .weather: return "cloud.moon"
        case .telescope: return "dot.scope"
        }
    }
}

/// How the frame is placed over the target: the mosaic size (as a multiple of the native frame, 1 = 1:1,
/// up to the model's maximum, ×2 in each axis for the full four-times-area mosaic), its rotation, where its
/// centre sits relative to the target, and the camera's exposure and gain. Sent to the telescope on go-to.
struct Framing: Equatable {
    var scaleX = 1.0          // 1 … maxScale (native width multiples)
    var scaleY = 1.0
    var rotation = 0.0        // degrees
    var offsetRA = 0.0        // degrees, added to the target's RA (×cos dec on screen)
    var offsetDec = 0.0       // degrees
    var exposure = 10.0       // seconds
    var gain = 80.0           // telescope units
    var gridW = 1             // mega-mosaic grid: panels across
    var gridH = 1             // and down (1×1 = a single frame/mosaic)
    var isMosaic: Bool { scaleX > 1.01 || scaleY > 1.01 }
    var isGrid: Bool { gridW > 1 || gridH > 1 }
}

/// Fetches a colour image of a field from CDS hips2fits (DSS2 colour), for the framing map.
@MainActor final class FieldImageLoader: ObservableObject {
    @Published var image: NSImage?
    @Published var loading = false
    @Published var failed = false
    private var key = ""

    /// Loads the field centred on ra/dec spanning `fov` degrees wide (north up). Skips when unchanged.
    func load(ra: Double, dec: Double, fovW: Double) async {
        let k = String(format: "%.4f_%.4f_%.3f", ra, dec, fovW)
        guard k != key else { return }
        key = k
        loading = true; failed = false
        defer { loading = false }
        let wPx = 640, hPx = 640
        var c = URLComponents(string: "https://alasky.cds.unistra.fr/hips-image-services/hips2fits")!
        c.queryItems = [
            .init(name: "hips", value: "CDS/P/DSS2/color"),
            .init(name: "width", value: "\(wPx)"), .init(name: "height", value: "\(hPx)"),
            .init(name: "fov", value: String(format: "%.5f", fovW)),
            .init(name: "projection", value: "TAN"),
            .init(name: "coordsys", value: "icrs"),
            .init(name: "ra", value: String(format: "%.6f", ra)),
            .init(name: "dec", value: String(format: "%.6f", dec)),
            .init(name: "stretch", value: "asinh"),
            .init(name: "format", value: "jpg"),
        ]
        do {
            let (data, resp) = try await URLSession.shared.data(from: c.url!)
            guard (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false,
                  let img = NSImage(data: data) else { failed = true; return }
            image = img
        } catch { failed = true }
    }
}

@MainActor final class ControlModel: ObservableObject {
    static let shared = ControlModel()
    @Published var panel: ControlPanel = .planner
    @Published var project = HorizonProject()
    @Published var plans: [TargetPlan] = []
    @Published var selected: TargetPlan?
    @Published var planning = false
    let weather = WeatherModel()
    let client = VesperaClient()
    @Published var framing = Framing()
    let field = FieldImageLoader()
    /// The last calibration/horizon photo loaded, so the Horizon tab can show it (and its trace) again after
    /// a tab switch or when a saved location is loaded.
    @Published var lastPhotoURL: URL?

    private let settings = ScopeSettings.shared
    private var store: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Nebulist", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("horizon.json")
    }

    init() {
        if let d = try? Data(contentsOf: store), let p = try? JSONDecoder().decode(HorizonProject.self, from: d) {
            project = p
        }
    }

    func saveHorizon() {
        if let d = try? JSONEncoder().encode(project) { try? d.write(to: store) }
    }

    /// Works out what is in view tonight (off the main thread).
    func planTonight() async {
        planning = true
        defer { planning = false }
        let obs = settings.observer, hor = project.horizon, fov = settings.fov, blocked = settings.blockedFraction, cone = settings.cone
        let result = await Task.detached { NightPlanner.inViewTonight(observer: obs, horizon: hor, fov: fov, maxBlocked: blocked, cone: cone) }.value
        plans = result
        if selected == nil { selected = result.first }
    }

    func plan(ra: Double, dec: Double, name: String, common: String) async {
        let obs = settings.observer, hor = project.horizon, fov = settings.fov, blocked = settings.blockedFraction, cone = settings.cone
        selected = await Task.detached { NightPlanner.plan(name: name, common: common, ra: ra, dec: dec,
                                                           observer: obs, horizon: hor, fov: fov, maxBlocked: blocked, cone: cone) }.value
    }

    // MARK: Automatic start/stop at the cone and treeline

    /// On while the watcher drives the telescope from the cone and treeline.
    @Published var autoRun = false { didSet { if autoRun != oldValue { autoRunChanged() } } }
    /// True while a capture is running under the watcher.
    @Published var shooting = false
    /// A short word on why the selected target is or is not being captured right now.
    @Published var shootStatus = ""
    private var watchTask: Task<Void, Never>?

    /// Whether the selected target may be captured at a moment, and why: the cone first (hard fence), then the
    /// frame against the treeline and minimum altitude, in the dark.
    func shootable(_ p: TargetPlan, at date: Date = Date()) -> (ok: Bool, reason: String, alt: Double, az: Double) {
        let obs = settings.observer, jd = Astro.julianDate(date)
        let aa = Astro.altAz(ra: p.ra, dec: p.dec, jd: jd, lat: obs.latitude, lon: obs.longitude)
        let sun = Astro.sun(jd)
        let sunAlt = Astro.altAz(ra: sun.ra, dec: sun.dec, jd: jd, lat: obs.latitude, lon: obs.longitude).alt
        if sunAlt >= -18 { return (false, LS("waiting for darkness"), aa.alt, aa.az) }
        if !settings.cone.allows(aa.az) { return (false, LS("outside the cone"), aa.alt, aa.az) }
        let b = NightPlanner.blockedShare(ra: p.ra, dec: p.dec, jd: jd, fov: settings.fov, observer: obs, horizon: project.horizon)
        if b.share > settings.blockedFraction { return (false, LS("behind the treeline"), aa.alt, aa.az) }
        return (true, LS("cleared to shoot"), aa.alt, aa.az)
    }

    private func autoRunChanged() {
        watchTask?.cancel(); watchTask = nil
        if !autoRun { shootStatus = ""; return }
        watchTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tickAuto()
                try? await Task.sleep(nanoseconds: 20_000_000_000)   // every 20 s
            }
        }
    }

    private func tickAuto() async {
        guard let p = selected else { return }
        // the night's targets are done: park the arm and stop watching, if asked
        if settings.parkWhenDone, !p.windows.isEmpty, p.windows.allSatisfy({ $0.end < Date() }) {
            shootStatus = LS("night's targets done")
            if client.connected { shooting = false; await client.endSession() }
            autoRun = false
            return
        }
        let s = shootable(p)
        shootStatus = s.reason
        guard client.connected else { return }
        if s.ok && !shooting {
            shooting = true
            client.log.append(LS("Auto start: {0} is in the cone and clear of the horizon.", p.name))
            await client.observe(ra: p.ra, dec: p.dec, name: p.name, framing: framing, model: settings.model)
        } else if !s.ok && shooting {
            shooting = false
            client.log.append(LS("Auto stop: {0} — {1}.", p.name, s.reason))
            await client.stop()
        }
    }
}

struct ControlView: View {
    @ObservedObject private var model = ControlModel.shared

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $model.panel) {
                ForEach(ControlPanel.allCases) { Label($0.title, systemImage: $0.icon).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelStyle(.titleAndIcon)
            .padding(10)
            .fixedSize()
            Divider()
            Group {
                switch model.panel {
                case .planner: PlannerPanel(model: model, client: model.client)
                case .cone: ConePanel(model: model, client: model.client)
                case .horizon: HorizonPanel(model: model)
                case .weather: WeatherPanel(model: model, weather: model.weather)
                case .telescope: TelescopePanel(model: model, client: model.client)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

// MARK: Tonight

private struct PlannerPanel: View {
    @ObservedObject var model: ControlModel
    @ObservedObject var client: VesperaClient
    @EnvironmentObject var pipe: Pipeline
    @State private var query = ""

    /// In-view targets matching the search (name or common name).
    private var shownPlans: [TargetPlan] {
        guard !query.isEmpty else { return model.plans }
        let q = query.lowercased()
        return model.plans.filter { $0.name.lowercased().contains(q) || $0.common.lowercased().contains(q) }
    }
    /// Catalogue objects matching the search that are not in the in-view list (so any target can be picked).
    private var otherMatches: [SkyCatalog.Object] {
        guard query.count >= 2 else { return [] }
        let q = query.lowercased()
        let have = Set(model.plans.map(\.name))
        return SkyCatalog.objects.filter {
            !have.contains($0.name) && ($0.name.lowercased().contains(q) || $0.common.lowercased().contains(q))
        }.prefix(40).map { $0 }
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack {
                    Button(model.planning ? LS("Working…") : LS("What's in view tonight")) { Task { await model.planTonight() } }
                        .disabled(model.planning)
                    if model.planning { ProgressView().controlSize(.small) }
                    Spacer()
                }
                .padding(.horizontal, 8).padding(.top, 8)
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(LS("Search targets (name or common name)"), text: $query)
                        .textFieldStyle(.plain)
                    if !query.isEmpty { Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(.secondary) }
                }
                .padding(6).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .padding(.horizontal, 8).padding(.vertical, 6)
                Divider()
                if model.plans.isEmpty && query.isEmpty {
                    VStack(spacing: 8) {
                        Spacer()
                        Image(systemName: "sparkles").font(.largeTitle).foregroundStyle(.secondary)
                        Text(LS("Press to list the objects that clear your horizon tonight, longest in view first — or search for any target above."))
                            .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            .frame(maxWidth: 280)
                        Spacer()
                    }.frame(maxWidth: .infinity)
                } else {
                    List(selection: Binding(get: { model.selected?.id }, set: { id in
                        model.selected = model.plans.first { $0.id == id } ?? model.selected
                    })) {
                        if !shownPlans.isEmpty {
                            Section(query.isEmpty ? LS("In view tonight") : LS("In view, matching")) {
                                ForEach(shownPlans) { p in planRow(p).tag(p.id) }
                            }
                        }
                        if !otherMatches.isEmpty {
                            Section(LS("Other catalogue targets")) {
                                ForEach(otherMatches, id: \.name) { o in
                                    Button { Task { await model.plan(ra: o.ra, dec: o.dec, name: o.name, common: o.common) } } label: {
                                        HStack {
                                            Text(o.name)
                                            if !o.common.isEmpty { Text(o.common).foregroundStyle(.secondary).font(.caption) }
                                            Spacer()
                                            Image(systemName: "arrow.right.circle").foregroundStyle(.secondary)
                                        }
                                    }.buttonStyle(.plain)
                                }
                            }
                        }
                        if shownPlans.isEmpty && otherMatches.isEmpty {
                            Text(LS("No target matches “{0}”.", query)).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(width: 320)
            Divider()
            if let p = model.selected {
                TargetDetail(plan: p, model: model, client: client)
            } else {
                Color.clear
            }
        }
    }

    @ViewBuilder private func planRow(_ p: TargetPlan) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(p.name).fontWeight(.medium)
                if !p.common.isEmpty { Text(p.common).foregroundStyle(.secondary).font(.caption) }
                Spacer()
                Text(hoursText(p.totalMinutes)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(String(format: LS("max %.0f° · Moon %.0f° away"), p.maxAltitude, p.moonSeparation))
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func hoursText(_ m: Int) -> String {
        String(format: LS("%dh %02dm"), m / 60, m % 60)
    }
}

private struct TargetDetail: View {
    let plan: TargetPlan
    @ObservedObject var model: ControlModel
    @ObservedObject var client: VesperaClient
    @EnvironmentObject var pipe: Pipeline

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading) {
                        Text(plan.common.isEmpty ? plan.name : "\(plan.name) · \(plan.common)").font(.title3.bold())
                        Text(SkyCatalog.format(ra: plan.ra, dec: plan.dec)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                SkyPathView(plan: plan, horizon: model.project.horizon, observer: ScopeSettings.shared.observer)
                    .frame(height: 170)
                NightTimeline(plan: plan)
                    .frame(height: 30)
                GroupBox(LS("Capture windows tonight")) {
                    if plan.windows.isEmpty {
                        Text(LS("Not clear of the horizon in the dark tonight.")).font(.callout).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ForEach(plan.windows) { w in
                            HStack {
                                Image(systemName: "clock")
                                Text("\(timeText(w.start)) – \(timeText(w.end))").monospacedDigit()
                                Spacer()
                                Text(String(format: LS("%dh %02dm, up to %.0f°"), w.minutes / 60, w.minutes % 60, w.maxAltitude))
                                    .foregroundStyle(.secondary)
                            }
                            .font(.callout)
                        }
                    }
                }
                FramingSection(plan: plan, model: model, client: client)
            }
            .padding(16)
        }
    }

    private func timeText(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm"; return f.string(from: d)
    }
}

/// The target's path across tonight's sky, with the traced horizon under it, the usable capture window(s)
/// highlighted with clock times, hourly ticks, a live "now" marker, and a to-scale frame/size inset.
private struct SkyPathView: View {
    let plan: TargetPlan
    let horizon: Horizon
    let observer: Observer

    private var dark: (start: Date, end: Date)? {
        guard let a = plan.track.first?.time, let b = plan.track.last?.time, b > a else { return nil }
        return (a, b)
    }

    /// The highest point of the track (transit): its time, altitude and azimuth.
    private var transit: (time: Date, alt: Double, az: Double)? {
        plan.track.max(by: { $0.alt < $1.alt })
    }

    /// Interpolated (azimuth, altitude) at a moment inside the track, wrap-aware across north.
    private func samplePosition(at time: Date) -> (az: Double, alt: Double)? {
        let tk = plan.track
        guard let first = tk.first, let last = tk.last, time >= first.time, time <= last.time else { return nil }
        for k in 1..<tk.count {
            let a = tk[k - 1], b = tk[k]
            if time >= a.time && time <= b.time {
                let span = b.time.timeIntervalSince(a.time)
                let f = span > 0 ? time.timeIntervalSince(a.time) / span : 0
                var daz = b.az - a.az
                if daz > 180 { daz -= 360 } else if daz < -180 { daz += 360 }
                var az = a.az + daz * f
                az = (az.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
                return (az, a.alt + (b.alt - a.alt) * f)
            }
        }
        return nil
    }

    private func hourTicks() -> [Date] {
        guard let d = dark else { return [] }
        var out: [Date] = []
        let cal = Calendar.current
        var t = cal.nextDate(after: d.start, matching: DateComponents(minute: 0), matchingPolicy: .nextTime) ?? d.start
        while t <= d.end { out.append(t); t = t.addingTimeInterval(3600) }
        return out
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let x: (Double) -> CGFloat = { CGFloat($0 / 360) * w }
            let y: (Double) -> CGFloat = { h - CGFloat(max(0, $0) / 90) * h }
            ZStack {
                // horizon silhouette (altitude vs azimuth, 0...90 up)
                Path { p in
                    for az in stride(from: 0.0, through: 360.0, by: 2) {
                        let pt = CGPoint(x: x(az), y: y(max(0, horizon.altitude(at: az))))
                        if az == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                    }
                    p.addLine(to: CGPoint(x: w, y: h)); p.addLine(to: CGPoint(x: 0, y: h)); p.closeSubpath()
                }
                .fill(Color.green.opacity(0.2))
                // the minimum-altitude line
                Path { p in
                    let yy = y(observer.minAltitude)
                    p.move(to: CGPoint(x: 0, y: yy)); p.addLine(to: CGPoint(x: w, y: yy))
                }.stroke(Color.secondary.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                // the full track, dimmed
                Path { p in
                    var started = false
                    for t in plan.track where t.alt > -2 {
                        let pt = CGPoint(x: x(t.az), y: y(t.alt))
                        if !started { p.move(to: pt); started = true } else { p.addLine(to: pt) }
                    }
                }.stroke(Color.accentColor.opacity(0.35), lineWidth: 1.5)
                // the usable capture window segment(s), bright
                ForEach(plan.windows) { win in
                    Path { p in
                        var started = false
                        for t in plan.track where t.time >= win.start && t.time <= win.end {
                            let pt = CGPoint(x: x(t.az), y: y(t.alt))
                            if !started { p.move(to: pt); started = true } else { p.addLine(to: pt) }
                        }
                    }.stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                }
                // hourly tick dots along the track
                ForEach(hourTicks(), id: \.self) { tick in
                    if let pos = samplePosition(at: tick) {
                        Circle().fill(Color.white.opacity(0.55)).frame(width: 3, height: 3)
                            .position(x: x(pos.az), y: y(pos.alt))
                    }
                }
                // window open/close dots + clock labels
                ForEach(plan.windows) { win in
                    label(win.start, hm(win.start), x: x, y: y)
                    label(win.end, hm(win.end), x: x, y: y)
                }
                // transit
                if let tr = transit, tr.alt > observer.minAltitude {
                    marker(CGPoint(x: x(tr.az), y: y(tr.alt)), .yellow,
                           String(format: "%@ \u{00B7} %.0f\u{00B0}", hm(tr.time), tr.alt))
                }
                // now
                if let pos = samplePosition(at: Date()) {
                    Path { p in let xx = x(pos.az); p.move(to: CGPoint(x: xx, y: 0)); p.addLine(to: CGPoint(x: xx, y: h)) }
                        .stroke(Color.red.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                    marker(CGPoint(x: x(pos.az), y: y(pos.alt)), .red, LS("now"))
                }
            }
            .overlay(alignment: .topTrailing) { FrameScaleInset(plan: plan).padding(4) }
            .overlay(alignment: .bottomLeading) { axisLabel("N").offset(x: 2) }
            .overlay(alignment: .bottom) { axisLabel("S") }
            .overlay(alignment: .bottomTrailing) { axisLabel("N").offset(x: -2) }
            .overlay(alignment: .topLeading) { Text("90\u{00B0}").font(.caption2).foregroundStyle(.secondary).padding(2) }
        }
    }

    @ViewBuilder private func label(_ time: Date, _ text: String, x: (Double) -> CGFloat, y: (Double) -> CGFloat) -> some View {
        if let pos = samplePosition(at: time) {
            let pt = CGPoint(x: x(pos.az), y: y(pos.alt))
            Circle().fill(Color.accentColor).frame(width: 6, height: 6).position(pt)
            Text(text).font(.system(size: 9).monospacedDigit()).foregroundStyle(.primary)
                .padding(.horizontal, 3).padding(.vertical, 1)
                .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 3))
                .position(x: pt.x, y: max(8, pt.y - 10))
        }
    }

    @ViewBuilder private func marker(_ pt: CGPoint, _ color: Color, _ text: String) -> some View {
        Circle().strokeBorder(color, lineWidth: 2).background(Circle().fill(color.opacity(0.3)))
            .frame(width: 10, height: 10).position(pt)
        Text(text).font(.system(size: 9).monospacedDigit()).foregroundStyle(.primary)
            .padding(.horizontal, 3).padding(.vertical, 1)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 3))
            .position(x: pt.x, y: max(8, pt.y - 12))
    }

    private func hm(_ d: Date) -> String { let f = DateFormatter(); f.dateFormat = "HH:mm"; return f.string(from: d) }
    private func axisLabel(_ s: String) -> some View { Text(s).font(.caption2).foregroundStyle(.secondary).padding(2) }
}

/// A small equal-scale sketch of the camera frame with the target drawn to its catalogue size, so you can
/// see at a glance whether it fits one frame or needs a mosaic. Degrees map to pixels equally on both axes.
private struct FrameScaleInset: View {
    let plan: TargetPlan
    private var fov: (w: Double, h: Double) { ScopeSettings.shared.fov }
    private var radius: Double? { SkyCatalog.object(ra: plan.ra, dec: plan.dec)?.radius }

    var body: some View {
        let dsoDia = (radius ?? 0) * 2
        let span = max(fov.w, fov.h, dsoDia) * 1.25
        let box = 60.0
        let scale = box / max(span, 0.001)
        VStack(spacing: 2) {
            ZStack {
                Rectangle().stroke(Color.accentColor, lineWidth: 1.5)
                    .frame(width: fov.w * scale, height: fov.h * scale)
                if let r = radius, r > 0 {
                    Circle().stroke(Color.orange, lineWidth: 1.5)
                        .frame(width: dsoDia * scale, height: dsoDia * scale)
                }
            }
            .frame(width: box, height: box)
            Text(caption).font(.system(size: 8)).foregroundStyle(.secondary)
                .lineLimit(2).multilineTextAlignment(.center)
        }
        .padding(5).background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
        .frame(width: 84)
    }

    private var caption: String {
        guard let r = radius, r > 0 else { return String(format: LS("Frame %@ \u{00D7} %@"), arcmin(fov.w), arcmin(fov.h)) }
        let d = arcmin(r * 2)
        if r * 2 <= fov.w && r * 2 <= fov.h { return String(format: LS("%@ \u{00B7} fits the frame"), d) }
        let nx = max(1, Int(ceil(r * 2 / fov.w))), ny = max(1, Int(ceil(r * 2 / fov.h)))
        return String(format: LS("%@ \u{00B7} ~%d\u{00D7}%d frames"), d, nx, ny)
    }
    private func arcmin(_ deg: Double) -> String {
        let m = deg * 60
        return m >= 60 ? String(format: "%.1f\u{00B0}", deg) : String(format: "%.0f\u{2032}", m)
    }
}

/// A dusk-to-dawn strip of tonight's dark hours with this target's capture windows at clock-accurate
/// positions. Built so several targets can stack on one time axis once an evening's plan has more than one.
private struct NightTimeline: View {
    let plan: TargetPlan

    private var dark: (start: Date, end: Date)? {
        guard let a = plan.track.first?.time, let b = plan.track.last?.time, b > a else { return nil }
        return (a, b)
    }

    var body: some View {
        GeometryReader { geo in
            if let d = dark {
                let w = geo.size.width, h = geo.size.height
                let total = d.end.timeIntervalSince(d.start)
                let x: (Date) -> CGFloat = { CGFloat($0.timeIntervalSince(d.start) / max(1, total)) * w }
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 4).fill(Color.blue.opacity(0.18))
                    ForEach(hours(d), id: \.self) { t in
                        let xx = x(t)
                        Path { p in p.move(to: CGPoint(x: xx, y: 11)); p.addLine(to: CGPoint(x: xx, y: h)) }
                            .stroke(Color.white.opacity(0.12), lineWidth: 1)
                        Text(hh(t)).font(.system(size: 8).monospacedDigit()).foregroundStyle(.secondary)
                            .position(x: xx, y: 5)
                    }
                    ForEach(plan.windows) { win in
                        let x0 = x(win.start), x1 = x(win.end)
                        RoundedRectangle(cornerRadius: 3).fill(Color.accentColor.opacity(0.85))
                            .frame(width: max(2, x1 - x0), height: max(4, h - 16))
                            .position(x: (x0 + x1) / 2, y: 11 + max(4, h - 16) / 2)
                    }
                    let now = Date()
                    if now >= d.start && now <= d.end {
                        let xx = x(now)
                        Path { p in p.move(to: CGPoint(x: xx, y: 11)); p.addLine(to: CGPoint(x: xx, y: h)) }
                            .stroke(Color.red, lineWidth: 1.5)
                    }
                }
            } else {
                Color.clear
            }
        }
    }

    private func hours(_ d: (start: Date, end: Date)) -> [Date] {
        var out: [Date] = []
        let cal = Calendar.current
        var t = cal.nextDate(after: d.start, matching: DateComponents(minute: 0), matchingPolicy: .nextTime) ?? d.start
        while t <= d.end { out.append(t); t = t.addingTimeInterval(3600) }
        return out
    }
    private func hh(_ d: Date) -> String { let f = DateFormatter(); f.dateFormat = "HH"; return f.string(from: d) }
}

// MARK: Horizon tracing

private struct HorizonPanel: View {
    @ObservedObject var model: ControlModel
    @State private var photo: NSImage?
    @State private var photoURL: URL?
    @State private var points: [CGPoint] = []
    @State private var method: TraceMethod = .solve
    @State private var status = ""
    @State private var busy = false
    @State private var photoLoc: (lat: Double, lon: Double, elevation: Double)?
    @State private var isPanorama = false
    /// Panorama calibration: up to two points (normalized) with the compass direction the user enters.
    @State private var cal: [CalPoint] = []
    @State private var tracing = false   // panorama: false = placing calibration points, true = tracing the treeline
    @State private var headingHint = 0.0
    @State private var horizonY = 0.5    // normalized row at altitude 0 (mid by default; set by auto-calibration)
    @State private var anchorNight = true   // the anchor photo for auto-calibration: plate-solved vs compass
    @State private var bearingIndex: Int?   // which calibration point is being set from the map

    struct CalPoint: Identifiable { let id = UUID(); var x: Double; var y: Double; var az: Double }

    enum TraceMethod: String, CaseIterable, Identifiable {
        case metadata, solve
        var id: String { rawValue }
        var title: String { self == .metadata ? LS("Daytime photo (compass)") : LS("Night photo (plate-solved)") }
    }

    var body: some View {
        HStack(spacing: 0) {
            // the photo with the trace
            ZStack {
                Color(nsColor: .underPageBackgroundColor)
                if let photo {
                    GeometryReader { geo in
                        let rect = fit(photo.size, in: geo.size)
                        Image(nsImage: photo).resizable().frame(width: rect.width, height: rect.height).position(x: rect.midX, y: rect.midY)
                        Path { p in
                            for (i, pt) in points.enumerated() {
                                let q = CGPoint(x: rect.minX + pt.x * rect.width, y: rect.minY + pt.y * rect.height)
                                if i == 0 { p.move(to: q) } else { p.addLine(to: q) }
                            }
                        }.stroke(Color.yellow, lineWidth: 2)
                        ForEach(points.indices, id: \.self) { i in
                            Circle().fill(Color.yellow).frame(width: 7, height: 7)
                                .position(x: rect.minX + points[i].x * rect.width, y: rect.minY + points[i].y * rect.height)
                        }
                        if isPanorama {
                            // the assumed horizon (altitude 0) line
                            Path { p in
                                p.move(to: CGPoint(x: rect.minX, y: rect.midY)); p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
                            }.stroke(Color.cyan.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                            ForEach(cal) { c in
                                ZStack {
                                    Circle().strokeBorder(Color.cyan, lineWidth: 2).frame(width: 12, height: 12)
                                    Text(String(format: "%.0f°", c.az)).font(.caption2).foregroundStyle(.cyan).offset(y: -14)
                                }.position(x: rect.minX + c.x * rect.width, y: rect.minY + c.y * rect.height)
                            }
                        }
                        Color.clear.contentShape(Rectangle())
                            .frame(width: rect.width, height: rect.height).position(x: rect.midX, y: rect.midY)
                            .gesture(DragGesture(minimumDistance: 0).onEnded { g in
                                let x = (g.location.x - rect.minX) / rect.width
                                let y = (g.location.y - rect.minY) / rect.height
                                guard (0...1).contains(x) && (0...1).contains(y) else { return }
                                if isPanorama && !tracing {
                                    if cal.count < 2 { cal.append(CalPoint(x: x, y: y, az: cal.isEmpty ? headingHint : headingHint + 90)) }
                                } else {
                                    points.append(CGPoint(x: x, y: y))
                                }
                            })
                    }
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "mountain.2").font(.largeTitle).foregroundStyle(.secondary)
                        Text(LS("Load a photo taken from your telescope's spot and click along the treeline.")).font(.callout)
                            .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 300)
                    }
                }
            }
            Divider()
            // controls
            Form {
                Section {
                    SavedLocationsControl(model: model)
                } header: { Text(LS("Saved locations")) }
                Section {
                    Button(LS("Load photo…")) { loadPhoto() }
                    if isPanorama {
                        Text(LS("Panorama detected.")).font(.caption).foregroundStyle(.secondary)
                    } else {
                        IPicker("Photo type", selection: $method, info: LS("A daytime photo uses the phone's compass and lens to place each pixel; quick but the compass can be several degrees off. A night photo with stars is plate-solved, so the direction of every pixel is exact.")) {
                            ForEach(TraceMethod.allCases) { Text($0.title).tag($0) }
                        }
                    }
                } header: { Text(LS("Photo")) }
                if isPanorama {
                    Section {
                        Picker(LS("Anchor photo"), selection: $anchorNight) {
                            Text(LS("Night (plate-solved)")).tag(true)
                            Text(LS("Daytime (compass)")).tag(false)
                        }
                        Button(busy ? LS("Matching…") : LS("Auto-calibrate from a regular photo…")) { Task { await autoCalibrate() } }
                            .disabled(busy)
                    } header: {
                        HStack(spacing: 4) {
                            Text(LS("Automatic calibration"))
                            InfoButton(text: LS("Load one ordinary photo taken from the same spot. It is placed exactly (plate-solved, or by its compass and lens), then matched to the panorama pixel for pixel to work out the panorama's width, compass offset and horizon automatically — no points to click. Best with a photo taken in similar light to the panorama; a night plate-solved photo is exact but its dark foreground will not match a daytime panorama."))
                        }
                    } footer: {
                        Text(LS("Or set the two points below by hand."))
                    }
                    Section {
                        ForEach(cal.indices, id: \.self) { i in
                            HStack {
                                Image(systemName: "mappin.circle").foregroundStyle(.cyan)
                                Text(LS("Bearing")).frame(width: 58, alignment: .leading)
                                TextField("", value: $cal[i].az, format: .number).frame(width: 52).multilineTextAlignment(.trailing)
                                Text("°").foregroundStyle(.secondary)
                                Spacer()
                                Button { bearingIndex = i } label: { Label(LS("From map"), systemImage: "map") }
                            }
                        }
                        if cal.count == 2 {
                            let width = panoramaWidthDeg()
                            HStack {
                                Text(LS("Panorama width"))
                                Spacer()
                                Text(width == nil ? "—" : String(format: "%.0f°", width!))
                                    .monospacedDigit().foregroundStyle((width ?? 0) > 300 ? .orange : .secondary)
                            }
                            if abs(cal[0].x - cal[1].x) < 0.15 {
                                Text(LS("The two points are very close together on the panorama. Place them far apart — near the left and right edges — or the width will be wildly off."))
                                    .font(.caption).foregroundStyle(.orange)
                            }
                        }
                        if cal.count < 2 {
                            Text(cal.isEmpty ? LS("Click a point whose compass direction you know (a landmark, or due north), then set its bearing.")
                                             : LS("Click a second point and set its bearing."))
                                .font(.caption).foregroundStyle(.secondary)
                        } else if !tracing {
                            Button(LS("Done — now trace the treeline")) { tracing = true }
                        }
                        if !cal.isEmpty {
                            Button(LS("Clear calibration")) { cal = []; tracing = false }
                        }
                    } header: {
                        HStack(spacing: 4) {
                            Text(LS("Azimuth calibration"))
                            InfoButton(text: LS("A panorama has no reliable field of view in its data, so two points of known compass bearing set the width and the compass offset exactly. Azimuth runs left to right across the panorama; the dashed line is the assumed horizon (altitude 0), taken as the level centre of an iPhone panorama."))
                        }
                    } footer: {
                        Text(LS("North is 0°, east 90°, south 180°, west 270°. Two well-separated points give the best accuracy. Use “From map” to read a point's exact bearing off the satellite map — far more accurate than the phone's compass."))
                    }
                }
                Section {
                    Button(LS("Undo last point")) { if !points.isEmpty { points.removeLast() } }.disabled(points.isEmpty)
                    Button(LS("Clear trace")) { clearTrace() }.disabled(points.isEmpty && !hasCommittedTrace)
                    Button(busy ? LS("Adding…") : LS("Add this trace to the horizon")) { Task { await addTrace() } }
                        .disabled(points.count < 2 || photoURL == nil || busy)
                } header: { Text(LS("Treeline")) } footer: {
                    Text(LS("Click along the top of the trees, roofs or hills. Add several photos around you for the whole horizon."))
                }
                if let loc = photoLoc {
                    Section {
                        LabeledContent(LS("Observing location"),
                                       value: String(format: "%.4f°%@ %.4f°%@", abs(loc.lat), loc.lat < 0 ? "S" : "N",
                                                     abs(loc.lon), loc.lon < 0 ? "W" : "E"))
                    } header: { Text(LS("Location")) } footer: {
                        Text(LS("Set automatically from the photo's GPS (the photo was taken at your telescope's spot). Change it by hand in Settings → Smart telescope control if needed."))
                    }
                } else if photoURL != nil {
                    Section {
                        Text(LS("The photo has no GPS location; set your latitude and longitude in Settings → Smart telescope control, or the planner and the plate-solved trace use the default location."))
                            .font(.callout).foregroundStyle(.secondary)
                    } header: { Text(LS("Location")) }
                }
                if !status.isEmpty { Section { Text(status).font(.callout).foregroundStyle(.secondary) } }
                Section {
                    LabeledContent(LS("Traced so far"), value: String(format: LS("%d of 360°"), tracedDegrees()))
                    Button(LS("Clear the whole horizon"), role: .destructive) {
                        model.project = HorizonProject(); points = []; model.saveHorizon()
                        Task { await model.planTonight() }   // the Sky cone and the windows follow the horizon
                    }
                } header: { Text(LS("Horizon")) }
            }
            .formStyle(.grouped)
            .frame(width: 320)
        }
        .onAppear { reloadFromLast() }
        .onChange(of: model.lastPhotoURL) { _ in reloadFromLast() }
        .sheet(isPresented: Binding(get: { bearingIndex != nil }, set: { if !$0 { bearingIndex = nil } })) {
            BearingSheet(observer: ScopeSettings.shared.observer) { az in
                if let i = bearingIndex, cal.indices.contains(i) { cal[i].az = az }
                bearingIndex = nil
            }
        }
    }

    /// Shows the last loaded photo and the treeline traced on it again — after a tab switch (which resets the
    /// view's own state) or when a saved location is loaded (which changes model.lastPhotoURL).
    private func reloadFromLast() {
        guard let url = model.lastPhotoURL else { photo = nil; photoURL = nil; points = []; return }
        guard photoURL != url else { return }       // already showing this photo
        photoURL = url                              // set first, so the trace stays selectable even if the image can't be opened
        let img = NSImage(contentsOf: url)
        photo = img
        isPanorama = (img.map { $0.size.height > 0 && $0.size.width / $0.size.height > 2.5 }) ?? false
        photoLoc = PhotoSky.location(url)
        headingHint = PhotoSky.heading(url) ?? 0
        cal = []; tracing = false; horizonY = 0.5
        status = img == nil ? LS("The saved photo could not be opened, but its treeline is loaded. “Clear trace” still removes it, or use “Clear the whole horizon”.") : ""
        if let t = model.project.traces.last(where: { $0.photoPath == url.path }) {
            points = t.points.map { $0.cg }
        } else { points = [] }
    }

    /// The panorama width the two calibration points imply (degrees across the full frame), or nil.
    private func panoramaWidthDeg() -> Double? {
        guard cal.count == 2 else { return nil }
        let dx = cal[1].x - cal[0].x
        guard abs(dx) > 1e-3 else { return nil }
        var daz = cal[1].az - cal[0].az
        while daz > 180 { daz -= 360 }
        while daz < -180 { daz += 360 }
        return abs(daz / dx)
    }

    private func tracedDegrees() -> Int { model.project.horizon.altitudes.filter { $0 >= 0 }.count }

    private func fit(_ size: CGSize, in box: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0 else { return .zero }
        let f = min(box.width / size.width, box.height / size.height)
        let w = size.width * f, h = size.height * f
        return CGRect(x: (box.width - w) / 2, y: (box.height - h) / 2, width: w, height: h)
    }

    private func loadPhoto() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url, let img = NSImage(contentsOf: url) else { return }
        photo = img; photoURL = url; points = []; status = ""
        model.lastPhotoURL = url
        photoLoc = PhotoSky.location(url)
        // a very wide image is a panorama: switch to the cylindrical two-point calibration
        isPanorama = img.size.height > 0 && img.size.width / img.size.height > 2.5
        cal = []; tracing = false; horizonY = 0.5
        headingHint = PhotoSky.heading(url) ?? 0
        if isPanorama { status = LS("Panorama detected — calibrate the azimuth with two points of known bearing.") }
        // the photo is taken at the observing spot: set the location from it at once (the plate-solved
        // trace needs it to turn each pixel into an altitude and azimuth)
        if let loc = photoLoc {
            ScopeSettings.shared.observer.latitude = loc.lat
            ScopeSettings.shared.observer.longitude = loc.lon
            ScopeSettings.shared.observer.elevation = loc.elevation
            status = LS("Observing location set from the photo's GPS.")
        }
    }

    private func cgOf(_ img: NSImage) -> CGImage? {
        var r = CGRect(origin: .zero, size: img.size)
        return img.cgImage(forProposedRect: &r, context: nil, hints: nil)
    }

    /// Place one ordinary photo (plate-solve or compass + lens) and match it to the loaded panorama to fill
    /// the two calibration points and the horizon row automatically — no clicking.
    private func autoCalibrate() async {
        guard let pano = photo, let panoCG = cgOf(pano) else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy = true; defer { busy = false }
        let obs = ScopeSettings.shared.observer
        status = LS("Placing the anchor photo…")
        var sky: PhotoSky?
        if anchorNight {
            guard let date = photoDate(url) else {
                status = LS("The anchor photo has no capture time; needed to place the stars. Use a daytime anchor, or a night photo that kept its time."); return
            }
            do {
                let img = try await Task.detached { try TIFF.readStack(url) }.value
                let sol = try await PlateSolver.solve(image: img, hints: SolveHints(), log: { _ in })
                sky = PhotoSky.fromSolve(sol, size: CGSize(width: img.width, height: img.height), date: date, observer: obs)
            } catch {
                status = LS("Could not plate-solve the anchor photo ({0}). It needs enough stars, or use a daytime anchor.", error.localizedDescription); return
            }
        } else {
            sky = PhotoSky.fromMetadata(url)
            if sky == nil { status = LS("The anchor photo has no compass direction or focal length in it; use a night plate-solved anchor instead."); return }
        }
        guard let placed = sky, let anchorImg = NSImage(contentsOf: url), let aCG = cgOf(anchorImg) else {
            status = LS("Could not read the anchor photo."); return
        }
        status = LS("Matching the photo to the panorama…")
        let result = await Task.detached { HorizonRegister.register(anchor: aCG, sky: placed, panorama: panoCG) }.value
        guard let r = result else {
            status = LS("Could not match the anchor to the panorama confidently. Try a photo taken in similar light with clear landmarks, or set the two points by hand.")
            return
        }
        cal = r.calibration.map { CalPoint(x: $0.x, y: r.horizonY, az: $0.az) }
        horizonY = r.horizonY
        tracing = true
        status = LS("Calibrated automatically: panorama {0}° wide, match {1}%. Now trace the treeline.",
                    String(format: "%.0f", r.azWidth), String(format: "%.0f", r.confidence * 100))
    }

    /// Clears the current photo's treeline: the in-progress clicks and any trace already committed to the
    /// horizon for this photo. The horizon is rebuilt from the remaining traces (so the removed coverage is
    /// gone, not left behind by the running max), saved, and the Sky cone / tonight's windows re-planned.
    private func clearTrace() {
        points = []
        guard let url = photoURL else { return }
        let before = model.project.traces.count
        model.project.traces.removeAll { $0.photoPath == url.path }
        if model.project.traces.count != before {
            model.project.rebuildHorizon()
            model.saveHorizon()
            status = LS("Removed this photo's treeline from the horizon.")
            Task { await model.planTonight() }   // the Sky cone and the windows follow the horizon
        }
    }

    private func addTrace() async {
        guard let url = photoURL else { return }
        busy = true; defer { busy = false }
        let obs = ScopeSettings.shared.observer
        var sky: PhotoSky?
        if isPanorama {
            guard cal.count == 2 else { status = LS("Set two calibration points first."); return }
            sky = PhotoSky.fromPanorama(width: Int(photo?.size.width ?? 0), height: Int(photo?.size.height ?? 0),
                                        calibration: cal.map { (x: $0.x, az: $0.az) }, horizonY: horizonY)
            guard let s = sky else { status = LS("The two calibration points are at the same place; move them apart."); return }
            var pts: [HorizonPoint] = []
            for p in points { if let aa = s.map(p) { pts.append(HorizonPoint(az: aa.az, alt: aa.alt)) } }
            model.project.traces.append(.init(photoPath: url.path, points: points.map(Point2.init), solvedDate: nil, basis: s.basis, samples: pts))
            model.project.horizon.set(from: pts)
            model.saveHorizon()
            Task { await model.planTonight() }
            status = LS("Added {0} points. {1}", pts.count, s.basis)
            points = []
            return
        }
        if method == .metadata {
            sky = PhotoSky.fromMetadata(url)
            if sky == nil { status = LS("The photo has no compass direction or focal length in it; use a plate-solved night photo instead."); return }
        } else {
            status = LS("Plate-solving the photo…")
            guard let date = photoDate(url) else { status = LS("The photo has no capture time; needed to place the stars."); return }
            do {
                let img = try await Task.detached { try TIFF.readStack(url) }.value   // reads jpg/heic/png/tiff
                let sol = try await PlateSolver.solve(image: img, hints: SolveHints(), log: { _ in })
                sky = PhotoSky.fromSolve(sol, size: CGSize(width: img.width, height: img.height), date: date, observer: obs)
            } catch {
                status = LS("Could not plate-solve the photo ({0}). It needs enough stars above the trees.", error.localizedDescription); return
            }
        }
        guard let sky else { return }
        var pts: [HorizonPoint] = []
        for p in points { if let aa = sky.map(p) { pts.append(HorizonPoint(az: aa.az, alt: aa.alt)) } }
        model.project.traces.append(.init(photoPath: url.path, points: points.map(Point2.init),
                                          solvedDate: method == .solve ? photoDate(url) : nil, basis: sky.basis, samples: pts))
        model.project.horizon.set(from: pts)
        model.saveHorizon()
        Task { await model.planTonight() }
        status = LS("Added {0} points. {1}", pts.count, sky.basis)
        points = []
    }

    /// Whether a committed trace already lives in the horizon for the photo on screen — so "Clear trace" can
    /// offer to remove it even when there are no fresh in-progress points.
    private var hasCommittedTrace: Bool {
        guard let url = photoURL else { return false }
        return model.project.traces.contains { $0.photoPath == url.path }
    }

    private func photoDate(_ url: URL) -> Date? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let s = exif[kCGImagePropertyExifDateTimeOriginal] as? String else { return nil }
        let f = DateFormatter(); f.dateFormat = "yyyy:MM:dd HH:mm:ss"; f.timeZone = .current
        return f.date(from: s)
    }
}

// MARK: Sky forecast

private struct WeatherPanel: View {
    @ObservedObject var model: ControlModel
    @ObservedObject var weather: WeatherModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button(weather.loading ? LS("Loading…") : LS("Update forecast")) {
                    Task { await weather.load(observer: ScopeSettings.shared.observer) }
                }.disabled(weather.loading)
                Spacer()
                moonBadge
            }
            .padding(8)
            Divider()
            if let s = weather.status {
                Text(s).foregroundStyle(.secondary).padding()
            } else if weather.hours.isEmpty {
                Text(LS("Press Update to fetch the cloud and seeing forecast for your location.")).foregroundStyle(.secondary).padding()
            } else {
                Table(nightHours) {
                    TableColumn(LS("Time")) { h in Text(timeText(h.time)).monospacedDigit() }.width(90)
                    TableColumn(LS("Sky")) { h in verdictDot(h.verdict) }.width(40)
                    TableColumn(LS("Low")) { h in cloudCell(h.cloudLow) }.width(52)
                    TableColumn(LS("Mid")) { h in cloudCell(h.cloudMid) }.width(52)
                    TableColumn(LS("High")) { h in cloudCell(h.cloudHigh) }.width(52)
                    TableColumn(LS("Seeing")) { h in Text(String(format: "%.1f″ %@", h.seeing, h.seeingLabel)).foregroundStyle(.secondary) }
                    TableColumn(LS("Dew")) { h in Text(String(format: "%.0f°", h.dewSpread)).foregroundStyle(h.dewSpread < 2 ? .orange : .secondary) }.width(52)
                    TableColumn(LS("Moon")) { h in Text(h.moonAlt > 0 ? String(format: "%.0f°", h.moonAlt) : "–").foregroundStyle(.secondary) }.width(52)
                }
            }
        }
    }

    /// Only the dark hours (the Moon/Sun and night matter; daylight rows are dropped).
    private var nightHours: [NightHour] {
        weather.hours.filter { h in
            let jd = Astro.julianDate(h.time)
            let s = Astro.sun(jd)
            return Astro.altAz(ra: s.ra, dec: s.dec, jd: jd, lat: ScopeSettings.shared.observer.latitude,
                               lon: ScopeSettings.shared.observer.longitude).alt < -6
        }
    }

    private var moonBadge: some View {
        let m = WeatherModel.moon(observer: ScopeSettings.shared.observer, target: model.selected.map { ($0.ra, $0.dec) })
        return HStack(spacing: 6) {
            Image(systemName: "moon.fill").foregroundStyle(.yellow.opacity(0.8))
            Text(String(format: LS("%@, %.0f%% lit"), m.phase, m.illumination * 100))
            if m.up { Text(String(format: LS("· %.0f° up"), m.altitude)).foregroundStyle(.secondary) }
            else { Text(LS("· below horizon")).foregroundStyle(.secondary) }
            if let sep = m.separation { Text(String(format: LS("· %.0f° from target"), sep)).foregroundStyle(.secondary) }
        }.font(.callout)
    }

    private func cloudCell(_ v: Double) -> some View {
        Text("\(Int(v))%").foregroundStyle(v < 20 ? .green : v < 50 ? .yellow : .red)
    }
    private func verdictDot(_ v: SkyVerdict) -> some View {
        Circle().fill(v == .clear ? Color.green : v == .mixed ? .yellow : .red).frame(width: 10, height: 10)
    }
    private func timeText(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "EEE HH:mm"; return f.string(from: d)
    }
}

// MARK: Telescope

private struct TelescopePanel: View {
    @ObservedObject var model: ControlModel
    @ObservedObject var client: VesperaClient
    @ObservedObject private var settings = ScopeSettings.shared
    @EnvironmentObject var pipe: Pipeline

    var body: some View {
        HStack(spacing: 0) {
            Form {
                Section {
                    LabeledContent(LS("Model"), value: settings.model.name)
                    LabeledContent(LS("Address"), value: settings.host)
                    HStack {
                        Circle().fill(client.connected ? .green : .secondary).frame(width: 9, height: 9)
                        Text(client.connected ? LS("Connected") : LS("Not connected"))
                        Spacer()
                        if client.connected { Button(LS("Disconnect")) { client.disconnect() } }
                        else { Button(LS("Connect")) { client.connect() } }
                    }
                    if client.status.reachable {
                        if !client.status.state.isEmpty { LabeledContent(LS("State"), value: client.status.state) }
                        if let b = client.status.battery { LabeledContent(LS("Battery"), value: "\(b)%") }
                    }
                } header: { Text(LS("Telescope")) } footer: {
                    Text(LS("The telescope must be on its own Wi-Fi. This control is unofficial; Vaonis does not support it and it may stop working after a Vespera update."))
                }
                Section {
                    Button { Task { await client.stop() } } label: { Label(LS("Stop"), systemImage: "stop.fill") }
                        .disabled(!client.connected)
                    Button { Task { await client.park() } } label: { Label(LS("Park"), systemImage: "arrow.down.to.line") }
                        .disabled(!client.connected)
                    Button { Task { await client.endSession() } } label: { Label(LS("End session & park"), systemImage: "moon.zzz") }
                        .disabled(!client.connected)
                    Button(role: .destructive) { Task { await client.abort() } } label: { Label(LS("Abort all"), systemImage: "exclamationmark.octagon") }
                        .disabled(!client.connected)
                } header: { Text(LS("Controls")) } footer: {
                    Text(LS("End session stops imaging and parks the arm; the telescope then sleeps on its own (Vaonis has no power-off command)."))
                }
                Section {
                    Button(LS("Import tonight's images into step 1")) { Task { await importImages() } }
                        .disabled(!client.connected)
                } header: { Text(LS("Images")) } footer: {
                    Text(LS("Downloads the finished stacks off the telescope over its Wi-Fi into Load stacks. Nothing on the telescope is changed."))
                }
            }
            .formStyle(.grouped)
            .frame(width: 340)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                Text(LS("Log")).font(.headline).padding(8)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(client.log.indices, id: \.self) { i in
                            Text(client.log[i]).font(.system(.caption, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.padding(8)
                }
            }
        }
    }

    private func importImages() async {
        // The library path layout differs per model/firmware; the user picks the night's folder in the
        // telescope's shared files, and Nebulist copies the stacks into the workflow.
        client.log.append(LS("Image import needs the night's folder on the telescope; open its Wi-Fi share and drop the stacks onto Load stacks."))
    }
}

// MARK: Settings

/// Settings → Smart telescope control: turn it on, choose the telescope, the place and the control key.
struct SmartControlSettingsSection: View {
    @ObservedObject private var s = ScopeSettings.shared

    var body: some View {
        Section {
            IToggle("Enable smart telescope control", isOn: $s.enabled,
                    info: LS("Adds a Control category above Workflow: the night planner, the sky forecast, the horizon you trace from a photo, and direct control of a Vespera."))
        } footer: {
            if s.enabled { Text(LS("A Control category now appears above Workflow in the main window.")).foregroundStyle(.secondary) }
        }
        if s.enabled {
            Section {
                IPicker("Telescope", selection: $s.model, info: LS("The model sets the camera's field of view, used to frame targets and work out exactly when the whole frame is clear of the horizon.")) {
                    ForEach(ScopeModel.allCases) { Text($0.name).tag($0) }
                }
                LabeledContent(LS("Field of view"), value: String(format: "%.2f° × %.2f°", s.model.fov.w, s.model.fov.h))
                if s.model.mosaicFov != nil {
                    IToggle("Plan for the mosaic field", isOn: $s.useMosaic,
                            info: LS("Use the larger live-mosaic (CovalENS) field of view when checking the horizon and framing, instead of the single frame."))
                }
            } header: { Text(LS("Telescope")) }
            Section {
                HStack {
                    Text(LS("Latitude"))
                    Spacer()
                    TextField("", value: $s.observer.latitude, format: .number.precision(.fractionLength(4))).frame(width: 90).multilineTextAlignment(.trailing)
                    Text("°N").foregroundStyle(.secondary)
                }
                HStack {
                    Text(LS("Longitude"))
                    Spacer()
                    TextField("", value: $s.observer.longitude, format: .number.precision(.fractionLength(4))).frame(width: 90).multilineTextAlignment(.trailing)
                    Text("°E").foregroundStyle(.secondary)
                }
                SliderRow(label: LS("Lowest altitude to image"), value: $s.observer.minAltitude, range: 0...45, format: "%.0f°",
                          info: LS("Targets below this altitude are treated as not worth imaging (haze and thick air near the horizon), on top of the trees you trace."))
                SliderRow(label: LS("Frame may be blocked up to"), value: $s.blockedFraction, range: 0...0.3, format: "%.0f%%",
                          info: LS("How much of the camera frame may be behind the trees before a target counts as blocked. 0 %: the whole frame must be clear."))
            } header: { Text(LS("Your location")) } footer: {
                Text(LS("Used to work out where each target is in your sky and when it clears your horizon. East longitude positive; for the western hemisphere use a negative value."))
            }
            Section {
                TextField(LS("Address"), text: $s.host)
                SecureField(LS("Control key"), text: $s.authKey)
            } header: { Text(LS("Vespera connection (unofficial)")) } footer: {
                Text(LS("The telescope's address on its own Wi-Fi (Vaonis uses 10.0.0.1). Control commands are signed with a key that Nebulist does not ship; without it, the planner, forecast and horizon still work, and the telescope's status can still be read. This control is unofficial and unsupported by Vaonis."))
            }
        }
    }
}

// MARK: Framing map

/// The interactive framing map under the capture windows: a real colour image of the target with the camera
/// frame drawn over it, a 1:1 / mosaic control (up to four times the area, the frame rotatable), where the
/// frame sits, and the exposure and gain. Picking a different target re-centres it. Sent to the telescope on
/// go-to (exposure and gain are honoured; mosaic size and rotation are sent best-effort — see VesperaClient).
private struct FramingSection: View {
    let plan: TargetPlan
    @ObservedObject var model: ControlModel
    @ObservedObject var client: VesperaClient
    @ObservedObject private var settings = ScopeSettings.shared
    @State private var field = FieldImageLoader()

    /// CovalENS limits the mosaic to 2× each axis (a block), unless one side stays at the native 1×, when the
    /// other may stretch to the full area budget (a strip): with both sides enlarged, a ratio like 2.77×1.44
    /// is not a framing the telescope can take, so the limits move with the other side.
    private var maxW: Double { settings.model.maxMosaic.w / settings.model.fov.w }
    private var maxH: Double { settings.model.maxMosaic.h / settings.model.fov.h }
    private var maxScaleX: Double { max(1.001, model.framing.scaleY <= 1.02 ? maxW * maxH : maxW) }
    private var maxScaleY: Double { max(1.001, model.framing.scaleX <= 1.02 ? maxW * maxH : maxH) }
    /// Zooming out widens the fetched field (so you can see more sky around the frame); 1 = the biggest mosaic
    /// with a margin.
    @State private var fovScale = 1.0
    private var fetchFov: Double { settings.model.maxMosaic.w * 1.3 * fovScale }

    private func clampFraming() {
        model.framing = clampMosaic(withScaleX: model.framing.scaleX, scaleY: model.framing.scaleY,
                                    of: model.framing, maxW: maxW, maxH: maxH)
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    FrameMap(plan: plan, field: field, framing: $model.framing, fetchFov: fetchFov,
                             nativeFov: settings.model.fov, maxW: maxW, maxH: maxH, fovScale: $fovScale)
                        .frame(width: 470, height: 470)
                        .background(Color.black)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    VStack(alignment: .leading, spacing: 8) {
                        // mosaic size
                        HStack {
                            Text(LS("Mosaic")).frame(width: 70, alignment: .leading)
                            Button(LS("1:1")) { model.framing.scaleX = 1; model.framing.scaleY = 1 }
                                .buttonStyle(.bordered)
                                .tint(model.framing.isMosaic ? nil : .accentColor)
                            Text(String(format: LS("%.1f° × %.1f°  (%.1f× area)"),
                                        settings.model.fov.w * model.framing.scaleX,
                                        settings.model.fov.h * model.framing.scaleY,
                                        model.framing.scaleX * model.framing.scaleY))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        labelled(LS("Width"), value: model.framing.scaleX) {
                            Slider(value: $model.framing.scaleX, in: 1...maxScaleX)
                        }
                        labelled(LS("Height"), value: model.framing.scaleY) {
                            Slider(value: $model.framing.scaleY, in: 1...maxScaleY)
                        }
                        HStack {
                            Text(LS("Rotation")).frame(width: 70, alignment: .leading)
                            Slider(value: $model.framing.rotation, in: -180...180)
                            Text(String(format: "%.0f°", model.framing.rotation)).monospacedDigit().frame(width: 42, alignment: .trailing)
                        }
                        HStack {
                            Text(LS("Grid")).frame(width: 70, alignment: .leading)
                            Stepper("\(model.framing.gridW)", value: $model.framing.gridW, in: 1...6).frame(width: 74)
                            Text("×").foregroundStyle(.secondary)
                            Stepper("\(model.framing.gridH)", value: $model.framing.gridH, in: 1...6).frame(width: 74)
                        }
                        if model.framing.isGrid {
                            let pw = settings.model.fov.w * model.framing.scaleX, ph = settings.model.fov.h * model.framing.scaleY
                            Text(String(format: LS("Mega-mosaic ≈ %.1f° × %.1f°, %d panels"),
                                        pw * (1 + 0.75 * Double(model.framing.gridW - 1)),
                                        ph * (1 + 0.75 * Double(model.framing.gridH - 1)),
                                        model.framing.gridW * model.framing.gridH))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        Divider()
                        HStack {
                            Text(LS("Exposure")).frame(width: 70, alignment: .leading)
                            TextField("", value: $model.framing.exposure, format: .number).frame(width: 56).multilineTextAlignment(.trailing)
                            Text(LS("s")).foregroundStyle(.secondary)
                            Spacer()
                            Text(LS("Gain")).frame(width: 40, alignment: .trailing)
                            TextField("", value: $model.framing.gain, format: .number).frame(width: 56).multilineTextAlignment(.trailing)
                        }
                        HStack(spacing: 6) {
                            Button { model.framing.offsetRA = 0; model.framing.offsetDec = 0; model.framing.rotation = 0 } label: {
                                Label(LS("Centre"), systemImage: "scope")
                            }
                            Spacer()
                        }
                    }
                    .frame(width: 250)
                }
                HStack {
                    Button {
                        let f = model.framing
                        Task { await client.observe(ra: plan.ra + f.offsetRA / cos(plan.dec * Astro.deg),
                                                    dec: plan.dec + f.offsetDec, name: plan.name, framing: f,
                                                    model: settings.model) }
                    } label: { Label(LS("Send telescope here now"), systemImage: "paperplane") }
                        .disabled(!client.connected)
                    if !client.connected {
                        Text(LS("Connect the telescope first (Telescope tab).")).font(.caption).foregroundStyle(.secondary)
                    }
                    if model.framing.isMosaic || model.framing.rotation != 0 {
                        Text(LS("Mosaic size and rotation are sent best-effort; the exact commands follow once a traffic capture confirms them.")).font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
        } label: { Text(LS("Framing")) }
        .task(id: "\(plan.id)|\(fovScale)") { await field.load(ra: plan.ra, dec: plan.dec, fovW: fetchFov) }
        .onAppear { clampFraming() }
        .onChange(of: model.framing.scaleX) { _ in clampFraming() }
        .onChange(of: model.framing.scaleY) { _ in clampFraming() }
    }

    @ViewBuilder private func labelled<C: View>(_ title: String, value: Double, @ViewBuilder _ content: () -> C) -> some View {
        HStack {
            Text(title).frame(width: 70, alignment: .leading)
            content()
            Text(String(format: "%.2f×", value)).monospacedDigit().frame(width: 42, alignment: .trailing)
        }
    }
}

/// The colour field with the camera frame (and, in mosaic, the native frame inside it) drawn over it; drag
/// to nudge the frame on the target.
private struct FrameMap: View {
    let plan: TargetPlan
    @ObservedObject var field: FieldImageLoader
    @Binding var framing: Framing
    let fetchFov: Double
    let nativeFov: (w: Double, h: Double)
    /// The per-axis 2× block limits (width and height multiples). A side may exceed its block limit only when
    /// the other side is at the native 1× (a strip), up to the area budget — see clampMosaic.
    let maxW: Double
    let maxH: Double
    @Binding var fovScale: Double
    @State private var zoom: CGFloat = 1
    @State private var startFraming: Framing?

    var body: some View {
        GeometryReader { geo in
            let view = min(geo.size.width, geo.size.height)
            ZStack(alignment: .bottomTrailing) {
                ScrollView([.horizontal, .vertical]) {
                    let side = view * zoom
                    let ppd = side / fetchFov
                    content(side: side, ppd: ppd)
                        .frame(width: side, height: side)
                }
                zoomBar
            }
        }
    }

    private var zoomBar: some View {
        HStack(spacing: 6) {
            // zoom out: first undo any zoom-in, then widen the fetched field to show more sky
            Button {
                if zoom > 1.01 { zoom = max(1, zoom / 1.5) } else { fovScale = min(5, fovScale * 1.4) }
            } label: { Image(systemName: "minus.magnifyingglass") }
            Text(String(format: "%.1f°", fetchFov / Double(zoom))).font(.caption.monospacedDigit()).frame(width: 42)
            // zoom in: first narrow the field back to normal, then zoom in on the image
            Button {
                if fovScale > 1.01 { fovScale = max(1, fovScale / 1.4) } else { zoom = min(8, zoom * 1.5) }
            } label: { Image(systemName: "plus.magnifyingglass") }
        }
        .buttonStyle(.borderless)
        .padding(5)
        .background(.black.opacity(0.5), in: Capsule())
        .padding(6)
    }

    private func content(side: CGFloat, ppd: CGFloat) -> some View {
        let cosd = max(0.05, cos(plan.dec * Astro.deg))
        let cx = side / 2 - CGFloat(framing.offsetRA * cosd) * ppd
        let cy = side / 2 - CGFloat(framing.offsetDec) * ppd
        let wpx = CGFloat(nativeFov.w * framing.scaleX) * ppd
        let hpx = CGFloat(nativeFov.h * framing.scaleY) * ppd
        return ZStack {
            if let img = field.image {
                Image(nsImage: img).resizable().frame(width: side, height: side).position(x: side / 2, y: side / 2)
            } else if field.loading {
                ProgressView().position(x: side / 2, y: side / 2)
            } else if field.failed {
                Text(LS("No sky image for this field.")).font(.caption).foregroundStyle(.secondary).position(x: side / 2, y: side / 2)
            }
            // target crosshair (image centre)
            Path { p in
                p.move(to: CGPoint(x: side / 2 - 9, y: side / 2)); p.addLine(to: CGPoint(x: side / 2 + 9, y: side / 2))
                p.move(to: CGPoint(x: side / 2, y: side / 2 - 9)); p.addLine(to: CGPoint(x: side / 2, y: side / 2 + 9))
            }.stroke(Color.red.opacity(0.7), lineWidth: 1)
            // native frame (dashed) inside a mosaic
            if framing.isMosaic {
                Rectangle().stroke(.white.opacity(0.5), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                    .frame(width: CGFloat(nativeFov.w) * ppd, height: CGFloat(nativeFov.h) * ppd)
                    .rotationEffect(.degrees(framing.rotation)).position(x: cx, y: cy)
            }
            // the frame body — drag to move (follows the cursor)
            Rectangle().stroke(Color.yellow, lineWidth: 2)
                .frame(width: wpx, height: hpx)
                .rotationEffect(.degrees(framing.rotation))
                .position(x: cx, y: cy)
                .contentShape(Rectangle().inset(by: -8))
                .highPriorityGesture(DragGesture()
                    .onChanged { g in
                        let s = startFraming ?? framing; if startFraming == nil { startFraming = framing }
                        framing.offsetRA = s.offsetRA - Double(g.translation.width) / (cosd * Double(ppd))
                        // image y grows downward and +Dec is up, so a downward drag lowers the Dec offset
                        framing.offsetDec = s.offsetDec - Double(g.translation.height) / Double(ppd)
                    }
                    .onEnded { _ in startFraming = nil })
            let rot = Double(framing.rotation) * Astro.deg
            // corners rotate only
            ForEach(0..<4, id: \.self) { k in
                let sx: Double = (k == 1 || k == 2) ? 1 : -1
                let sy: Double = (k >= 2) ? 1 : -1
                let lx = sx * Double(wpx) / 2, ly = sy * Double(hpx) / 2
                let hx = Double(cx) + lx * cos(rot) - ly * sin(rot)
                let hy = Double(cy) + lx * sin(rot) + ly * cos(rot)
                Circle().fill(Color.yellow).overlay(Circle().stroke(.black.opacity(0.4)))
                    .frame(width: 13, height: 13).position(x: CGFloat(hx), y: CGFloat(hy))
                    .highPriorityGesture(DragGesture()
                        .onChanged { g in
                            if startFraming == nil { startFraming = framing }
                            let vx = Double(g.location.x - cx), vy = Double(g.location.y - cy)
                            let a0 = atan2(sy * nativeFov.h, sx * nativeFov.w)          // home corner direction
                            framing.rotation = (atan2(vy, vx) - a0) / Astro.deg
                        }
                        .onEnded { _ in startFraming = nil })
            }
            // edge midpoints resize one axis each: left/right = width, top/bottom = height
            ForEach(0..<4, id: \.self) { e in
                let wAxis = e < 2                       // 0,1 width ; 2,3 height
                let sign: Double = (e % 2 == 0) ? 1 : -1
                let lx = wAxis ? sign * Double(wpx) / 2 : 0
                let ly = wAxis ? 0 : sign * Double(hpx) / 2
                let hx = Double(cx) + lx * cos(rot) - ly * sin(rot)
                let hy = Double(cy) + lx * sin(rot) + ly * cos(rot)
                RoundedRectangle(cornerRadius: 2).fill(Color.cyan).overlay(RoundedRectangle(cornerRadius: 2).stroke(.black.opacity(0.4)))
                    .frame(width: 13, height: 13).position(x: CGFloat(hx), y: CGFloat(hy))
                    .highPriorityGesture(DragGesture()
                        .onChanged { g in
                            if startFraming == nil { startFraming = framing }
                            let vx = Double(g.location.x - cx), vy = Double(g.location.y - cy)
                            // project the drag onto the frame's own width or height axis
                            let ux = cos(rot), uy = sin(rot)              // width axis
                            if wAxis {
                                let half = abs(vx * ux + vy * uy)         // along width
                                let sc = 2 * half / (nativeFov.w * Double(ppd))
                                framing = clampMosaic(withScaleX: sc, scaleY: framing.scaleY, of: framing, maxW: maxW, maxH: maxH)
                            } else {
                                let half = abs(-vx * uy + vy * ux)        // along height (perpendicular)
                                let sc = 2 * half / (nativeFov.h * Double(ppd))
                                framing = clampMosaic(withScaleX: framing.scaleX, scaleY: sc, of: framing, maxW: maxW, maxH: maxH)
                            }
                        }
                        .onEnded { _ in startFraming = nil })
            }
        }
    }
}

/// Keeps a mosaic within what CovalENS can frame: each side up to its 2× block limit when both sides are
/// enlarged, but a side may stretch to the full area budget only while the other stays at the native 1× (a
/// strip). Returns the framing with the requested scales clamped to that rule.
func clampMosaic(withScaleX sx: Double, scaleY sy: Double, of f: Framing, maxW: Double, maxH: Double) -> Framing {
    var g = f
    var x = max(1, sx), y = max(1, sy)
    let area = maxW * maxH
    if y <= 1.02 { y = 1; x = min(x, area) }          // horizontal strip
    else if x <= 1.02 { x = 1; y = min(y, area) }     // vertical strip
    else { x = min(x, maxW); y = min(y, maxH) }       // block, each side ≤ 2×
    g.scaleX = x; g.scaleY = y
    return g
}
