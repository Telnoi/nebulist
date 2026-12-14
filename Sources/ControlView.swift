// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import SwiftUI
import MapKit
import UniformTypeIdentifiers
import AppKit
import ImageIO

// MARK: - The Control category
//
// Shown above Workflow when Smart telescope control is turned on. Four panels: the night planner (what is in
// view over the horizon tonight), the horizon traced from a photo, the cloud and Moon forecast, and the
// Vespera itself.

enum ControlPanel: String, CaseIterable, Identifiable {
    case planner, cone, horizon, weather, telescope, ftp, stacking
    var id: String { rawValue }
    var title: String {
        switch self {
        case .planner: return LS("Tonight")
        case .cone: return LS("Sky cone")
        case .horizon: return LS("Horizon")
        case .weather: return LS("Sky forecast")
        case .telescope: return LS("Telescope")
        case .ftp: return LS("FTP")
        case .stacking: return LS("Stacking")
        }
    }
    var icon: String {
        switch self {
        case .planner: return "sparkles"
        case .cone: return "location.north.line"
        case .horizon: return "mountain.2"
        case .weather: return "cloud.moon"
        case .telescope: return "dot.scope"
        case .ftp: return "arrow.down.to.line"
        case .stacking: return "square.3.layers.3d"
        }
    }
}

/// Centre and capture settings for one native camera field.
enum ScopeStorageCategory: String, CaseIterable, Identifiable {
    case raw = "RAW", output = "OUTPUT", direct = "DIRECT", tiff = "TIFF", debug = "DEBUG"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .raw: return LS("Raw FITS")
        case .output: return LS("Processed JPEG")
        case .direct: return LS("Direct observation frames")
        case .tiff: return LS("TIFF")
        case .debug: return LS("Debug files")
        }
    }
}

struct Framing: Equatable, Codable {
    var offsetRA = 0.0
    var offsetDec = 0.0
    var exposure = 10.0
    var gain = 200.0
    var stacking = true
    var dithering = true
    var mosaic: Bool { widthScale > 1 || heightScale > 1 }
    var usesCovalENS: Bool { mosaic || abs(rotation) >= 0.05 }
    var widthScale = 1.0
    var heightScale = 1.0
    var rotation = 0.0

    func field(for model: ScopeModel) -> (w: Double, h: Double) {
        let w = min(model.mosaicAreaScale, max(1, widthScale))
        let h = min(model.mosaicAreaScale / w, max(1, heightScale))
        return (model.fov.w * w, model.fov.h * h)
    }

    mutating func resize(_ scale: Double, horizontal: Bool, model: ScopeModel) {
        let other = horizontal ? heightScale : widthScale
        let bounded = max(1, min(scale, model.mosaicAreaScale / other))
        let snapped = bounded <= 1.015 ? 1 : bounded
        if horizontal { widthScale = snapped } else { heightScale = snapped }
    }

    mutating func resetSize() {
        widthScale = 1
        heightScale = 1
    }

    mutating func resize(width: Double, height: Double, model: ScopeModel) {
        let area = model.mosaicAreaScale
        var w = min(area, max(1, width))
        var h = min(area, max(1, height))
        if w * h > area {
            let fit = sqrt(area / (w * h))
            w *= fit
            h *= fit
            if w < 1 { w = 1; h = area }
            if h < 1 { h = 1; w = area }
        }
        widthScale = w <= 1.015 ? 1 : w
        heightScale = h <= 1.015 ? 1 : h
    }

    var angle: Double { rotation }


    var validCapture: Bool {
        exposure.isFinite && (0.001...2147).contains(exposure) &&
        gain.isFinite && (0...300).contains(gain)
    }

    func centre(ra: Double, dec: Double) -> (ra: Double, dec: Double) {
        let shifted = (ra + offsetRA).truncatingRemainder(dividingBy: 360)
        return (shifted < 0 ? shifted + 360 : shifted, min(89.999, max(-89.999, dec + offsetDec)))
    }
}

enum ScheduleEdge: Equatable {
    case start, end
}

struct ScheduleResizeBounds {
    let range: ClosedRange<Date>
    let lowerReason: String
    let upperReason: String
}

struct ScheduledCapture: Identifiable {
    let id = UUID()
    let target: TargetPlan
    var framing: Framing
    var start: Date
    var end: Date
}

private struct CaptureScheduleFile: Codable {
    struct Block: Codable {
        let name: String
        let common: String
        let ra: Double
        let dec: Double
        let start: Date
        let end: Date
        let framing: Framing
    }
    let name: String
    let savedAt: Date
    let nightDate: Date
    let blocks: [Block]
}

enum ScheduleAvailability: Equatable {
    case valid, outsideWindow, notVisible
}

struct NightConditions: Equatable {
    let observer: Observer
    let cone: AzCone
    let horizon: [Double]
    let scope: ScopeModel
}

/// Fetches a colour image of a field from CDS hips2fits (DSS2 colour), for the framing map.
@MainActor final class FieldImageLoader: ObservableObject {
    @Published var image: NSImage?
    @Published var loading = false
    @Published var failed = false
    private var key = ""
    private let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 5
        return cache
    }()


    /// Loads the field centred on ra/dec spanning `fov` degrees wide (north up). Skips when unchanged.
    func load(ra: Double, dec: Double, fovW: Double) async {
        let k = String(format: "%.4f_%.4f_%.3f", ra, dec, fovW)
        guard k != key else { return }
        key = k
        if let cached = cache.object(forKey: k as NSString) {
            image = cached
            loading = false
            failed = false
            return
        }
        image = nil
        loading = true; failed = false
        defer { if key == k { loading = false } }
        let wPx = 1600, hPx = 1600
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
            guard key == k, !Task.isCancelled else { return }
            guard (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false,
                  let img = NSImage(data: data) else { failed = true; return }
            cache.setObject(img, forKey: k as NSString)
            image = img
        } catch {
            if key == k { failed = true; if Task.isCancelled { key = ""; loading = false } }
        }
    }
}

@MainActor final class ControlModel: ObservableObject {
    static let shared = ControlModel()
    @Published var panel: ControlPanel = .planner
    @Published var project = HorizonProject()
    @Published var plans: [TargetPlan] = []
    @Published var selected: TargetPlan? {
        didSet { if oldValue?.id != selected?.id { framing = defaultFraming() } }
    }
    @Published private(set) var selectedCaptureID: UUID?
    var selectedCapture: ScheduledCapture? { schedule.first { $0.id == selectedCaptureID } }

    func selectTarget(_ target: TargetPlan) {
        if selectedCaptureID != nil { framing = defaultFraming() }
        selectedCaptureID = nil
        selected = target
    }

    func selectCapture(_ capture: ScheduledCapture) {
        if selectedCaptureID == capture.id { return }
        selectedCaptureID = capture.id
        selected = plans.first { $0.id == capture.target.id } ?? framedPlan(capture.target, framing: Framing())
        framing = capture.framing
    }

    func applyCaptureFraming() {
        guard canResizeSchedule, let capture = selectedCapture, framing.validCapture,
              let index = schedule.firstIndex(where: { $0.id == capture.id }) else { return }
        guard framedPlan(capture.target, framing: framing).windows.contains(where: {
            $0.start <= capture.start && capture.end <= $0.end
        }) else {
            schedulingMessage = LS("This framing does not clear the cone and treeline for the entire scheduled block.")
            return
        }
        schedule[index].framing = framing
        schedulingMessage = ""
    }

    @Published var planning = false
    let weather = WeatherModel()
    let client = VesperaClient()
    @Published var framing = Framing()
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

    @Published var confirmHorizonScheduleChange = false
    @Published var loadedLocationID: UUID?

    func saveHorizon() {
        if let d = try? JSONEncoder().encode(project) { try? d.write(to: store, options: .atomic) }
        if !schedule.isEmpty { confirmHorizonScheduleChange = true }
        Task { await planTonight() }
    }

    func removeUnavailableCaptures() {
        guard !autoRun, activeID == nil else { return }
        let invalid = schedule.filter { availability(of: $0) != .valid }.map(\.id)
        for id in invalid { removeSlot(id) }
    }

    func availability(of capture: ScheduledCapture) -> ScheduleAvailability {
        let windows = framedPlan(capture.target, framing: capture.framing).windows
        if windows.isEmpty { return .notVisible }
        if schedule.contains(where: {
            $0.id != capture.id && $0.start < capture.end && capture.start < $0.end
        }) { return .outsideWindow }
        return windows.contains { $0.start <= capture.start && capture.end <= $0.end } ? .valid : .outsideWindow
    }

    var canOpenSchedule: Bool { !autoRun && activeID == nil && watchTask == nil }

    func saveSchedule() {
        guard !schedule.isEmpty else { return }
        let directory = LibraryHomes.schedules
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd_HHmm"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = LS("Capture schedule") + " " + stamp.string(from: Date())
        let alert = NSAlert()
        alert.messageText = LS("Save capture schedule")
        alert.informativeText = LS("Save to the Schedules folder selected in Settings → Work files.")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: LS("Save"))
        alert.addButton(withTitle: LS("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let entry = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = entry.lowercased().hasSuffix(".json") ? String(entry.dropLast(5)) : entry
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            schedulingMessage = LS("Enter a valid schedule name.")
            return
        }
        let url = directory.appendingPathComponent(name).appendingPathExtension("json")
        guard !FileManager.default.fileExists(atPath: url.path) else {
            schedulingMessage = LS("A schedule named {0} already exists. Choose a different name.", name)
            return
        }
        let file = CaptureScheduleFile(name: url.deletingPathExtension().lastPathComponent,
                                       savedAt: Date(), nightDate: darkness?.start ?? planOrigin,
                                       blocks: schedule.map {
            .init(name: $0.target.name, common: $0.target.common, ra: $0.target.ra, dec: $0.target.dec,
                  start: $0.start, end: $0.end, framing: $0.framing)
        })
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(file).write(to: url, options: .atomic)
            schedulingMessage = LS("Saved {0}.", file.name)
        } catch { schedulingMessage = error.localizedDescription }
    }

    func openSchedule() async {
        guard canOpenSchedule else { return }
        let panel = NSOpenPanel()
        panel.title = LS("Open capture schedule")
        let directory = LibraryHomes.schedules
        if FileManager.default.fileExists(atPath: directory.path) {
            panel.directoryURL = directory
        }
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let file = try JSONDecoder().decode(CaptureScheduleFile.self, from: Data(contentsOf: url))
            guard file.blocks.allSatisfy({ $0.start < $0.end && $0.ra.isFinite && $0.dec.isFinite &&
                                          (-90...90).contains($0.dec) && $0.framing.validCapture }) else {
                schedulingMessage = LS("This file contains invalid capture blocks.")
                return
            }
            await planTonight()
            guard canOpenSchedule else { return }
            let calendar = Calendar.current
            // A night is identified by its local evening date, including its hours after midnight.
            func evening(_ date: Date) -> Date {
                let day = calendar.startOfDay(for: date)
                return calendar.component(.hour, from: date) < 12
                    ? calendar.date(byAdding: .day, value: -1, to: day) ?? day : day
            }
            let current = evening(darkness?.start ?? planOrigin)
            let previous = evening(file.nightDate)
            let shift = calendar.dateComponents([.day], from: previous, to: current).day ?? 0
            schedule = file.blocks.map { block in
                let start = calendar.date(byAdding: .day, value: shift, to: block.start) ?? block.start
                let target = TargetPlan(name: block.name, common: block.common, ra: block.ra, dec: block.dec,
                                        windows: [], totalMinutes: 0, maxAltitude: 0, moonSeparation: 0, track: [])
                return ScheduledCapture(target: target, framing: block.framing, start: start,
                                        end: start.addingTimeInterval(block.end.timeIntervalSince(block.start)))
            }.sorted { $0.start < $1.start }
            selectedCaptureID = nil
            scheduledConditions = conditions
            if let first = schedule.first { selectCapture(first) }
            schedulingMessage = LS("Loaded {0}. Check the marked blocks before arming.", file.name)
        } catch { schedulingMessage = error.localizedDescription }
    }

    var conditions: NightConditions {
        NightConditions(observer: settings.observer, cone: settings.cone,
                        horizon: project.horizon.altitudes, scope: settings.model)
    }

    @Published private(set) var darkness: DateInterval?
    @Published private(set) var schedule: [ScheduledCapture] = []
    @Published private(set) var autoRun = false
    @Published private(set) var shooting = false
    @Published private(set) var shootStatus = ""
    @Published var schedulingMessage = ""
    private var initializationDeadline: Date?
    private var watchTask: Task<Void, Never>?
    private var activeID: UUID?
    private var planOrigin = Date()
    private var planGeneration = UUID()
    private var scheduledConditions: NightConditions?
    private var sleepActivity: NSObjectProtocol?

    func planTonight() async {
        let generation = UUID()
        planGeneration = generation
        planning = true
        let config = conditions, hor = project.horizon, now = Date()
        let previousName = selected?.id
        guard config.observer.latitude.isFinite, config.observer.longitude.isFinite,
              (-90...90).contains(config.observer.latitude), (-180...180).contains(config.observer.longitude) else {
            planning = false
            plans = []
            darkness = nil
            selected = nil
            schedulingMessage = LS("Enter valid observer coordinates in Settings.")
            return
        }
        let origin = now
        let result = await Task.detached {
            let dark = NightPlanner.darkWindow(from: origin, observer: config.observer)
            let targets = NightPlanner.inViewTonight(observer: config.observer, horizon: hor,
                                                      fov: config.scope.fov, maxBlocked: 0,
                                                      cone: config.cone, from: origin)
            return (dark, targets)
        }.value
        guard generation == planGeneration else { return }
        planning = false
        guard conditions == config, !Task.isCancelled else { return }
        planOrigin = origin
        darkness = result.0.map { DateInterval(start: $0.start, end: $0.end) }
        plans = result.1
        selected = plans.first { $0.id == previousName } ?? selectedCapture?.target ?? plans.first
        if !autoRun { scheduledConditions = schedule.isEmpty ? nil : config }
    }

    func plan(ra: Double, dec: Double, name: String, common: String) async {
        await planTonight()
        if let match = plans.first(where: { $0.name == name }) { selected = match }
    }

    private func defaultFraming() -> Framing {
        Framing(gain: settings.model.defaultGain(filter: client.status.filter, reportedModel: client.status.model))
    }

    func framedPlan(_ target: TargetPlan, framing: Framing) -> TargetPlan {
        let centre = framing.centre(ra: target.ra, dec: target.dec)
        return NightPlanner.plan(name: target.name, common: target.common, ra: centre.ra, dec: centre.dec,
                                 observer: settings.observer, horizon: project.horizon, fov: framing.field(for: settings.model),
                                 maxBlocked: 0, cone: settings.cone, from: planOrigin, rotation: framing.angle)
    }

    func addSlot(_ target: TargetPlan, at proposed: Date?, duration: Int) -> Bool {
        guard !autoRun, !planning, activeID == nil, (1...360).contains(duration) else { return false }
        if let scheduledConditions, scheduledConditions != conditions, !schedule.isEmpty {
            schedulingMessage = LS("Clear the schedule before adding blocks for a different site or telescope.")
            return false
        }
        let frame = selected?.id == target.id ? framing : defaultFraming()
        guard frame.validCapture else {
            schedulingMessage = LS("Enter a valid exposure and gain.")
            return false
        }
        let now = Date()
        let seconds = TimeInterval(duration * 60)
        let windows = framedPlan(target, framing: frame).windows
        for window in windows {
            var start = max(now, window.start, proposed ?? window.start)
            if let proposed, proposed < window.start || proposed >= window.end { continue }
            if proposed == nil {
                for existing in schedule where start < existing.end {
                    if start.addingTimeInterval(seconds) <= existing.start { break }
                    start = existing.end
                }
            }
            let end = start.addingTimeInterval(seconds)
            guard end <= window.end,
                  !schedule.contains(where: { $0.start < end && start < $0.end }) else { continue }
            let capture = ScheduledCapture(target: target, framing: frame, start: start, end: end)
            schedule.append(capture)
            schedule.sort { $0.start < $1.start }
            if schedule.count == 1 { scheduledConditions = conditions }
            selectCapture(capture)
            schedulingMessage = ""
            return true
        }
        schedulingMessage = LS("This block needs a free interval entirely inside a clear, dark window.")
        return false
    }

    var canResizeSchedule: Bool {
        !autoRun && !planning && watchTask == nil && activeID == nil && scheduledConditions == conditions
    }

    /// Keep the fixed edge in its existing clear interval so a drag cannot bridge a gap in visibility.
    func resizeBounds(_ id: UUID, edge: ScheduleEdge) -> ScheduleResizeBounds? {
        guard canResizeSchedule, let index = schedule.firstIndex(where: { $0.id == id }),
              let dark = darkness else { return nil }
        let slot = schedule[index]
        guard let window = framedPlan(slot.target, framing: slot.framing).windows.first(where: {
            $0.start <= slot.start && slot.end <= $0.end
        }) else { return nil }
        let before = index > 0 ? schedule[index - 1].end : dark.start
        let after = index + 1 < schedule.count ? schedule[index + 1].start : dark.end
        let now = Date()
        let earliest: Date
        let latest: Date
        switch edge {
        case .start:
            earliest = max(dark.start, window.start, before, now)
            latest = slot.end.addingTimeInterval(-60)
        case .end:
            guard slot.start >= now else { return nil }
            earliest = slot.start.addingTimeInterval(60)
            latest = min(dark.end, window.end, after)
        }
        guard earliest <= latest else { return nil }
        let lowerReason: String
        let upperReason: String
        if edge == .start {
            lowerReason = earliest == before && index > 0 ? LS("Previous capture ends") :
                earliest == now ? LS("Current time") :
                earliest == dark.start ? LS("Astronomical darkness starts") : LS("Clear window opens")
            upperReason = LS("One-minute minimum")
        } else {
            lowerReason = LS("One-minute minimum")
            upperReason = latest == after && index + 1 < schedule.count ? LS("Next capture starts") :
                latest == dark.end ? LS("Astronomical twilight starts") : LS("Clear window closes")
        }
        return ScheduleResizeBounds(range: earliest...latest, lowerReason: lowerReason, upperReason: upperReason)
    }

    func moveRanges(for slot: ScheduledCapture) -> [ClosedRange<Date>] {
        guard canResizeSchedule, let dark = darkness else { return [] }
        let duration = slot.end.timeIntervalSince(slot.start)
        let obstacles = schedule.filter { $0.id != slot.id }
        let now = Date(timeIntervalSinceReferenceDate: ceil(Date().timeIntervalSinceReferenceDate) + 1)
        return framedPlan(slot.target, framing: slot.framing).windows.flatMap { window -> [ClosedRange<Date>] in
            var start = max(window.start, dark.start, now)
            let finish = min(window.end, dark.end)
            var ranges: [ClosedRange<Date>] = []
            for other in obstacles where other.start < finish {
                if other.end <= start { continue }
                let latest = other.start.addingTimeInterval(-duration)
                if start <= latest { ranges.append(start...latest) }
                start = max(start, other.end)
            }
            let latest = finish.addingTimeInterval(-duration)
            if start <= latest { ranges.append(start...latest) }
            return ranges
        }
    }

    func moveSlot(_ id: UUID, to start: Date) {
        guard canResizeSchedule, let index = schedule.firstIndex(where: { $0.id == id }) else { return }
        let slot = schedule[index]
        let end = start.addingTimeInterval(slot.end.timeIntervalSince(slot.start))
        guard start >= Date(), !schedule.contains(where: {
            $0.id != id && $0.start < end && start < $0.end
        }) else { return }
        schedule[index].start = start
        schedule[index].end = end
        schedule.sort { $0.start < $1.start }
        schedulingMessage = ""
    }

    func resizeSlot(_ id: UUID, edge: ScheduleEdge, date: Date, bounds: ClosedRange<Date>) {
        guard canResizeSchedule, let i = schedule.firstIndex(where: { $0.id == id }) else { return }
        let slot = schedule[i]
        let value = min(bounds.upperBound, max(bounds.lowerBound, date))
        let start = edge == .start ? value : slot.start
        let end = edge == .end ? value : slot.end
        guard end.timeIntervalSince(start) >= 60,
              (i == 0 || schedule[i - 1].end <= start),
              (i + 1 == schedule.count || end <= schedule[i + 1].start) else { return }
        if edge == .start { schedule[i].start = value } else { schedule[i].end = value }
        schedulingMessage = ""
    }

    func removeSlot(_ id: UUID) {
        guard !autoRun, activeID == nil else { return }
        schedule.removeAll { $0.id == id }
        if selectedCaptureID == id { selectedCaptureID = nil }
        schedulingMessage = ""
    }

    func clearSchedule() {
        guard !autoRun, activeID == nil else { return }
        schedule.removeAll()
        selectedCaptureID = nil
        scheduledConditions = nil
        schedulingMessage = ""
    }

    func shootable(_ target: TargetPlan, framing: Framing? = nil, at date: Date = Date())
        -> (ok: Bool, reason: String, alt: Double, az: Double) {
        let frame = framing ?? self.framing
        let centre = frame.centre(ra: target.ra, dec: target.dec)
        let obs = settings.observer
        let b = NightPlanner.blockedShare(ra: centre.ra, dec: centre.dec, jd: Astro.julianDate(date),
                                         fov: frame.field(for: settings.model), observer: obs, horizon: project.horizon, cone: settings.cone, rotation: frame.angle)
        if !NightPlanner.isDark(date, observer: obs) {
            return (false, LS("waiting for darkness"), b.centreAlt, b.centreAz)
        }
        if !settings.cone.allows(b.centreAz) {
            return (false, LS("outside the cone"), b.centreAlt, b.centreAz)
        }
        if b.share > 0 {
            return (false, LS("frame crosses the cone, treeline or minimum altitude"), b.centreAlt, b.centreAz)
        }
        return (true, LS("cleared to shoot"), b.centreAlt, b.centreAz)
    }

    func armSchedule() {
        guard !autoRun, watchTask == nil, !client.busy, client.canCommand else { return }
        guard !client.status.observing else {
            shootStatus = LS("Stop the current capture before arming.")
            return
        }
        guard scheduledConditions == conditions, !schedule.isEmpty,
              schedule.allSatisfy({ slot in
                  slot.end > Date() && slot.framing.validCapture && availability(of: slot) == .valid
              }) else {
            shootStatus = LS("Review or rebuild the schedule for the current site and telescope.")
            return
        }
        initializationDeadline = nil
        autoRun = true
        sleepActivity = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled,
                                                               reason: "Nebulist telescope schedule")
        shootStatus = LS("Waiting for the first scheduled capture.")
        watchTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if let activity = self.sleepActivity { ProcessInfo.processInfo.endActivity(activity) }
                self.sleepActivity = nil
                self.watchTask = nil
            }
            while self.autoRun && !Task.isCancelled {
                await self.tickSchedule()
                if self.autoRun { try? await Task.sleep(nanoseconds: 1_000_000_000) }
            }
        }
    }

    func disarmSchedule() async {
        autoRun = false
        // Let an in-flight command settle so a successful start is followed by a stop.
        await watchTask?.value
        if activeID != nil { await stopCapture() }
        if activeID == nil { shootStatus = LS("Schedule disarmed.") }
    }

    private func stopCapture() async {
        guard activeID != nil else { return }
        if await client.command("general/stopObservation") {
            captureStopped()
        } else {
            autoRun = false
            shootStatus = LS("Stop could not be confirmed. Check the telescope and stop it manually.")
        }
    }

    func captureStopped() {
        activeID = nil
        shooting = false
    }

    private func tickSchedule() async {
        guard let last = schedule.last else { autoRun = false; return }
        guard client.canCommand, conditions == scheduledConditions else {
            autoRun = false
            if activeID != nil { await stopCapture() }
            shootStatus = activeID == nil ? LS("Schedule disarmed after connection or settings changed.") :
                LS("Connection or settings changed. Stop the telescope manually.")
            return
        }
        let now = Date()
        let slot = schedule.first { $0.start <= now && now < $0.end }
        let available = slot.map { shootable($0.target, framing: $0.framing, at: now).ok } ?? false
        if activeID != nil && (activeID != slot?.id || !available) {
            await stopCapture()
            return
        }
        if now >= last.end {
            autoRun = false
            shootStatus = await client.command("general/park") ? LS("Schedule complete. Parking requested.") :
                LS("Schedule complete. Parking failed. Check the telescope.")
            return
        }
        if client.status.initialized == true {
            initializationDeadline = nil
        } else if let deadline = initializationDeadline {
            if now >= deadline {
                autoRun = false
                shootStatus = LS("Initialization timed out. Schedule disarmed.")
            } else {
                shootStatus = LS("Waiting for telescope initialization…")
            }
            return
        } else if slot != nil, available, activeID == nil {
            initializationDeadline = now.addingTimeInterval(300)
            shootStatus = LS("Initializing the telescope…")
            let accepted = await client.initialize(observer: settings.observer) {
                self.autoRun && self.conditions == self.scheduledConditions
            }
            if self.autoRun && !accepted && client.status.initialized != true {
                autoRun = false
                shootStatus = LS("Initialization could not be confirmed. Schedule disarmed.")
            }
            return
        }
        guard let slot, available else {
            shootStatus = LS("Waiting for a clear, scheduled capture.")
            return
        }
        guard activeID == nil else { return }
        let centre = slot.framing.centre(ra: slot.target.ra, dec: slot.target.dec)
        activeID = slot.id
        if await client.observe(ra: centre.ra, dec: centre.dec, name: slot.target.name, framing: slot.framing,
                                beforeSend: {
            self.autoRun && self.client.status.initialized == true && Date() < slot.end && self.conditions == self.scheduledConditions &&
            self.shootable(slot.target, framing: slot.framing).ok
        }) {
            shooting = true
            shootStatus = LS("Capturing {0}.", slot.target.name)
        } else {
            autoRun = false
            await stopCapture()
            if activeID == nil { shootStatus = LS("Capture failed. Schedule disarmed.") }
        }
    }
}


struct ControlView: View {
    @ObservedObject private var model = ControlModel.shared
    @ObservedObject private var stacking = StackingModel.shared

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .leading) {
                Picker("", selection: $model.panel) {
                    ForEach(ControlPanel.allCases) { Label($0.title, systemImage: $0.icon).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelStyle(.titleAndIcon)
                .fixedSize()
                .frame(maxWidth: .infinity)

                if model.panel == .planner {
                    Menu {
                        Button(LS("Save schedule…")) { model.saveSchedule() }.disabled(model.schedule.isEmpty)
                        Button(LS("Open schedule…")) { Task { await model.openSchedule() } }
                            .disabled(!model.canOpenSchedule)
                    } label: { Label(LS("Schedule files"), systemImage: "doc.on.doc") }
                    .fixedSize()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            Divider()
            Group {
                switch model.panel {
                case .planner: PlannerPanel(model: model, client: model.client)
                case .cone: ConePanel(model: model, client: model.client)
                case .horizon: HorizonPanel(model: model)
                case .weather: WeatherPanel(model: model, weather: model.weather)
                case .telescope: TelescopePanel(model: model, client: model.client)
                case .ftp: ScopeFTPPanel(client: model.client, canSwitchWiFi: { model.canOpenSchedule })
                case .stacking: StackingPanel(model: stacking)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .alert(LS("Location or treeline changed"), isPresented: $model.confirmHorizonScheduleChange) {
            Button(LS("Keep blocks for review"), role: .cancel) {}
            Button(LS("Remove invalid blocks"), role: .destructive) {
                Task {
                    await model.planTonight()
                    model.removeUnavailableCaptures()
                }
            }.disabled(!model.canOpenSchedule)
        } message: {
            Text(LS("Tonight is recalculating the capture windows. Keep the affected blocks to reposition them, or remove blocks outside the new windows."))
        }
    }
}

// MARK: Tonight

private struct PlannerPanel: View {
    @ObservedObject var model: ControlModel
    @ObservedObject var client: VesperaClient
    @State private var query = ""
    @State private var sort = TargetSort.available

    private enum TargetSort: String, CaseIterable {
        case available, earliest, altitude
        var title: String {
            switch self {
            case .available: return LS("Time available")
            case .earliest: return LS("Next clear window")
            case .altitude: return LS("Peak altitude")
            }
        }
    }

    /// In-view targets matching the search (name or common name).
    private var shownPlans: [TargetPlan] {
        let q = query.lowercased()
        let matches = model.plans.filter { q.isEmpty || $0.name.lowercased().contains(q) || $0.common.lowercased().contains(q) }
        switch sort {
        case .available: return matches
        case .earliest: return matches.sorted { ($0.windows.first?.start ?? .distantFuture) < ($1.windows.first?.start ?? .distantFuture) }
        case .altitude: return matches.sorted { $0.maxAltitude > $1.maxAltitude }
        }
    }

    @ObservedObject private var settings = ScopeSettings.shared
    @State private var duration = 30

    var body: some View {
        VStack(spacing: 0) {
            ScopeStatusBar(model: model, client: client)
            Divider()
            HSplitView {
                targetBrowser
                    .frame(minWidth: 175, idealWidth: 215, maxWidth: 285)
                if let p = model.selected {
                    FramingSection(plan: p, model: model, client: client)
                        .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Text(LS("Select a target to frame it."))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.frame(maxHeight: .infinity)
            Divider()
            ScheduleTimeline(model: model, client: client, weather: model.weather, duration: $duration)
        }
        .task(id: model.conditions) { await model.planTonight() }
        .task(id: settings.observer) { await model.weather.load(observer: settings.observer) }
    }

    private var targetBrowser: some View {
        VStack(spacing: 0) {
                HStack {
                    Button(model.planning ? LS("Working…") : LS("What's in view tonight")) { Task { await model.planTonight() } }
                        .disabled(model.planning || model.autoRun)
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
                Picker(LS("Sort"), selection: $sort) {
                    ForEach(TargetSort.allCases, id: \.self) { Text($0.title).tag($0) }
                }.padding(.horizontal, 8).padding(.bottom, 6)
                Divider()
                List(selection: Binding(get: { model.selectedCaptureID == nil ? model.selected?.id : nil }, set: { id in
                    if let target = model.plans.first(where: { $0.id == id }) { model.selectTarget(target) }
                })) {
                    ForEach(shownPlans) { target in
                        planRow(target).tag(target.id).draggable(target.id)
                    }
                    if shownPlans.isEmpty {
                        Text(model.planning ? LS("Calculating clear windows…") :
                                LS("No matching targets clear the cone and treeline during astronomical darkness."))
                            .foregroundStyle(.secondary)
                    }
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
            if let window = p.windows.first {
                Text("\(window.start.formatted(date: .omitted, time: .shortened)) – \(window.end.formatted(date: .omitted, time: .shortened))")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(String(format: LS("max %.0f° · Moon %.0f° away"), p.maxAltitude, p.moonSeparation))
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func hoursText(_ m: Int) -> String {
        String(format: LS("%dh %02dm"), m / 60, m % 60)
    }
}

private struct ScopeStatusBar: View {
    @ObservedObject var model: ControlModel
    @ObservedObject var client: VesperaClient

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { tick in
            HStack(spacing: 14) {
                Label(client.connected ? LS("Telescope connected") : LS("Telescope disconnected"),
                      systemImage: client.connected ? "dot.radiowaves.left.and.right" : "wifi.slash")
                    .foregroundStyle(client.connected ? Color.green : Color.secondary)
                if !client.signerStatus.isEmpty { Text(client.signerStatus).foregroundStyle(.secondary) }
                if let battery = client.status.battery { Label("\(battery)%", systemImage: "battery.50percent") }
                if let filter = client.status.filter { Label(filter, systemImage: "camera.filters") }
                Spacer()
                if model.autoRun && !model.shootStatus.isEmpty {
                    Text(model.shootStatus).lineLimit(1)
                } else if let next = model.schedule.first(where: { $0.start >= tick.date }) {
                    Text(LS("Next: {0} at {1}", next.target.name,
                            next.start.formatted(date: .omitted, time: .shortened))).lineLimit(1)
                } else if client.status.observing {
                    Text(LS("Capturing"))
                }
                Button(LS("Telescope")) { model.panel = .telescope }.buttonStyle(.borderless)
            }.font(.caption).padding(.horizontal, 12).padding(.vertical, 7)
        }
    }
}

private struct ScheduleTimeline: View {
    @ObservedObject var model: ControlModel
    @ObservedObject var client: VesperaClient
    @ObservedObject var weather: WeatherModel
    @Binding var duration: Int
    @State private var pickedStart: Date?
    @FocusState private var timelineFocused: Bool

    @State private var dragLimit: String?
    @State private var hoveredBlock: UUID?
    @State private var resize: EdgeDrag?

    @State private var move: BlockDrag?

    private struct BlockDrag {
        let id: UUID
        let origin: Date
        let ranges: [ClosedRange<Date>]
        let night: DateInterval
    }

    private struct EdgeDrag {
        let id: UUID
        let edge: ScheduleEdge
        let origin: Date
        let bounds: ScheduleResizeBounds
        let night: DateInterval
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(LS("Capture schedule")).font(.headline)
                Spacer()
                Stepper(LS("{0} min", duration), value: $duration, in: 5...360, step: 5)
                    .fixedSize()
                Button(LS("Add next available slot")) {
                    if let target = model.selected { _ = model.addSlot(target, at: nil, duration: duration) }
                }.disabled(model.selected == nil || model.autoRun || model.planning)
            }
            if let dark = model.darkness {
                let twilight = twilightAxis(for: dark)
                let axis = move?.night ?? resize?.night ?? DateInterval(
                    start: min(twilight.start, model.schedule.first?.start ?? twilight.start),
                    end: max(twilight.end, model.schedule.map(\.end).max() ?? twilight.end))
                GeometryReader { geo in
                    let width = geo.size.width
                    let height = geo.size.height
                    ZStack {
                        RoundedRectangle(cornerRadius: 5).fill(Color.indigo.opacity(0.28))
                        timeBand(start: dark.start, end: dark.end, axis: axis, width: width,
                                 height: height, color: Color(nsColor: .controlBackgroundColor))
                        if let selected = model.selected {
                            let preview = model.framedPlan(selected, framing: model.framing)
                            ForEach(preview.windows) { window in
                                timeBand(start: window.start, end: window.end, axis: axis, width: width,
                                         height: height, color: Color.accentColor.opacity(0.24))
                            }
                        }
                        if let target = model.selected {
                            visibilityStrips(target: target, dark: dark, axis: axis)
                                .allowsHitTesting(false)
                        }
                        ForEach(model.schedule) { slot in
                            scheduleBlock(slot, night: axis, width: width)
                                .zIndex(resize?.id == slot.id || move?.id == slot.id ? 2 : hoveredBlock == slot.id ? 1 : 0)
                        }
                    }
                    .frame(width: width, height: height)
                    .coordinateSpace(name: "scheduleTimeline")
                    .contentShape(Rectangle())
                    .dropDestination(for: String.self) { items, location in
                        guard width > 0, let id = items.first,
                              let target = model.plans.first(where: { $0.id == id }) else { return false }
                        let fraction = Double(min(1, max(0, location.x / width)))
                        let raw = axis.start.addingTimeInterval(fraction * axis.duration)
                        let minute = Date(timeIntervalSinceReferenceDate: ceil(raw.timeIntervalSinceReferenceDate / 60) * 60)
                        return model.addSlot(target, at: minute, duration: duration)
                    }
                }.frame(height: 48)
                    .focusable()
                    .focused($timelineFocused)
                    .onDeleteCommand {
                        guard model.canResizeSchedule, let id = model.selectedCaptureID else { return }
                        model.removeSlot(id)
                    }
                cloudStrip(axis: axis)
                    .frame(height: 10)
                    .clipShape(RoundedRectangle(cornerRadius: 3))

                HStack {
                    Text(time(axis.start))
                    Spacer()
                    if let dragLimit { Text(dragLimit) }
                    Spacer()
                    Text(time(axis.end))
                }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                timelineLegend
                HStack {
                    DatePicker(LS("Start"), selection: Binding(
                        get: { min(dark.end, max(dark.start, pickedStart ?? dark.start)) },
                        set: { pickedStart = $0 }
                    ), in: dark.start...dark.end, displayedComponents: [.date, .hourAndMinute])
                    Button(LS("Add at start time")) {
                        if let target = model.selected {
                            _ = model.addSlot(target, at: pickedStart ?? dark.start, duration: duration)
                        }
                    }
                    Spacer()
                }.disabled(model.selected == nil || model.autoRun || model.planning)
            } else {
                Text(LS("No astronomical darkness in the next 24 hours.")).font(.caption).foregroundStyle(.secondary)
                if let first = model.schedule.first,
                   let last = model.schedule.map(\.end).max(), first.start < last {
                    let axis = DateInterval(start: first.start, end: last)
                    GeometryReader { geo in
                        ZStack {
                            RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.18))
                            ForEach(model.schedule) { slot in
                                scheduleBlock(slot, night: axis, width: geo.size.width)
                            }
                        }.frame(width: geo.size.width, height: geo.size.height)
                    }.frame(height: 48)
                    Label(LS("Target not in view"), systemImage: "square.fill")
                        .foregroundStyle(.white).font(.caption).padding(4).background(.black)
                }
            }
            if !model.schedule.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(model.schedule) { slot in
                            HStack {
                                Text("\(time(slot.start)) – \(time(slot.end))").monospacedDigit()
                                Button(slot.target.name) { selectBlock(slot) }.buttonStyle(.plain)
                                Spacer()
                                if model.availability(of: slot) == .notVisible {
                                    Text(LS("Not in view")).foregroundStyle(.white).padding(.horizontal, 4)
                                        .background(.black, in: RoundedRectangle(cornerRadius: 3))
                                }
                                Button { model.removeSlot(slot.id) } label: { Image(systemName: "minus.circle") }
                                    .buttonStyle(.borderless).disabled(model.autoRun)
                                    .accessibilityLabel(LS("Remove capture"))
                            }
                        }
                    }
                }.frame(maxHeight: 82)
            }
            HStack {
                if model.autoRun {
                    Button(LS("Disarm and stop")) { Task { await model.disarmSchedule() } }
                } else {
                    Button(LS("Arm schedule")) { model.armSchedule() }
                        .disabled(model.schedule.isEmpty || !client.canCommand || client.busy)
                }
                Button(LS("Clear schedule")) { model.clearSchedule() }
                    .disabled(model.schedule.isEmpty || model.autoRun)
                Spacer()
                Text(LS("Park after last capture")).font(.caption).foregroundStyle(.secondary)
            }
            if !model.schedulingMessage.isEmpty { Text(model.schedulingMessage).font(.caption).foregroundStyle(.secondary) }
            if !model.shootStatus.isEmpty { Text(model.shootStatus).font(.caption).foregroundStyle(.secondary) }
        }.padding(10)
    }

    private func selectBlock(_ slot: ScheduledCapture) {
        model.selectCapture(slot)
        timelineFocused = true
    }

    private func timeBand(start: Date, end: Date, axis: DateInterval, width: CGFloat,
                          height: CGFloat, color: Color) -> some View {
        let left = position(start, in: axis, width: width)
        let right = position(end, in: axis, width: width)
        return Rectangle().fill(color)
            .frame(width: max(0, right - left), height: height)
            .position(x: (left + right) / 2, y: height / 2)
            .allowsHitTesting(false)
    }

    private func scheduleBlock(_ slot: ScheduledCapture, night: DateInterval, width: CGFloat) -> some View {
        let left = position(slot.start, in: night, width: width)
        let right = position(slot.end, in: night, width: width)
        let availability = model.availability(of: slot)
        let shown = model.canResizeSchedule && (hoveredBlock == slot.id || resize?.id == slot.id || move?.id == slot.id)
        return Text(slot.target.name)
            .font(.caption2).lineLimit(1)
            .frame(width: max(0, right - left), height: 24)
            .background {
                switch availability {
                case .valid: RoundedRectangle(cornerRadius: 2).fill(Color.accentColor)
                case .notVisible: RoundedRectangle(cornerRadius: 2).fill(Color.black)
                case .outsideWindow:
                    Canvas { context, size in
                        context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color.red.opacity(0.35)))
                        var hatch = Path()
                        for x in stride(from: -size.height, to: size.width, by: 6) {
                            hatch.move(to: CGPoint(x: x, y: size.height))
                            hatch.addLine(to: CGPoint(x: x + size.height, y: 0))
                        }
                        context.stroke(hatch, with: .color(.red), lineWidth: 2)
                    }.clipShape(RoundedRectangle(cornerRadius: 2))
                }
            }
            .foregroundStyle(.white)
            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(
                model.selectedCaptureID == slot.id ? Color.white : Color.clear, lineWidth: 1.5))
            .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .named("scheduleTimeline"))
                .onChanged { drag in
                    guard model.canResizeSchedule, width > 0, resize == nil else { return }
                    if move == nil {
                        selectBlock(slot)
                        move = BlockDrag(id: slot.id, origin: slot.start, ranges: model.moveRanges(for: slot), night: night)
                    }
                    guard let move, move.id == slot.id, move.night == night else { return }
                    let offset = Double(drag.translation.width / width) * night.duration
                    let raw = move.origin.addingTimeInterval(offset)
                    let snapped = Date(timeIntervalSinceReferenceDate: (raw.timeIntervalSinceReferenceDate / 60).rounded() * 60)
                    let candidates = move.ranges.map { min($0.upperBound, max($0.lowerBound, snapped)) }
                    if let start = candidates.min(by: { abs($0.timeIntervalSince(snapped)) < abs($1.timeIntervalSince(snapped)) }) {
                        model.moveSlot(slot.id, to: start)
                        dragLimit = start == snapped ? nil : LS("Snapped to a clear, unoccupied window")
                    } else {
                        dragLimit = LS("No clear interval can fit this capture")
                    }
                }
                .onEnded { _ in move = nil; dragLimit = nil })
            .onTapGesture { selectBlock(slot) }
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { selectBlock(slot) }
            .overlay {
                let half = max(0, right - left) / 2
                let inset = min(5, half / 2)
                ZStack {
                    edgeHandle(slot, edge: .start, x: -half + inset, night: night, width: width)
                    edgeHandle(slot, edge: .end, x: half - inset, night: night, width: width)
                }
                .opacity(shown ? 1 : 0)
                .allowsHitTesting(shown)
            }
            .onHover { inside in
                if inside { hoveredBlock = slot.id }
                else if hoveredBlock == slot.id, resize?.id != slot.id { hoveredBlock = nil }
            }
            .position(x: (left + right) / 2, y: 33)
    }

    private func edgeHandle(_ slot: ScheduledCapture, edge: ScheduleEdge, x: CGFloat,
                            night: DateInterval, width: CGFloat) -> some View {
        let date = edge == .start ? slot.start : slot.end
        return VStack(spacing: 2) {
            Text(time(date)).font(.caption2.monospacedDigit()).fixedSize()
                .padding(.horizontal, 3)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 3))
                .offset(x: edge == .start ? -12 : 12)
                .allowsHitTesting(false)
            Capsule().fill(.white).frame(width: 4, height: 17)
                .frame(width: 9, height: 24)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("scheduleTimeline"))
                    .onChanged { drag in
                        guard width > 0 else { return }
                        if resize == nil, let bounds = model.resizeBounds(slot.id, edge: edge) {
                            resize = EdgeDrag(id: slot.id, edge: edge, origin: date, bounds: bounds, night: night)
                        }
                        guard let resize, resize.id == slot.id, resize.edge == edge, resize.night == night else { return }
                        let delta = Double(drag.translation.width / width) * night.duration
                        let raw = resize.origin.addingTimeInterval(delta)
                        let minute = (raw.timeIntervalSinceReferenceDate / 60).rounded() * 60
                        let proposed = Date(timeIntervalSinceReferenceDate: minute)
                        dragLimit = proposed < resize.bounds.range.lowerBound ? resize.bounds.lowerReason :
                            proposed > resize.bounds.range.upperBound ? resize.bounds.upperReason : nil
                        model.resizeSlot(slot.id, edge: edge, date: proposed, bounds: resize.bounds.range)
                    }
                    .onEnded { _ in resize = nil; hoveredBlock = nil; dragLimit = nil })
                .accessibilityLabel(edge == .start ? LS("Adjust capture start") : LS("Adjust capture end"))
        }
        .offset(x: x, y: -10)
    }

    private var timelineLegend: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .leading)], alignment: .leading, spacing: 7) {
            legendItem(LS("Capture window"), symbol: "rectangle.fill", color: .blue)
            legendItem(LS("Twilight"), symbol: "rectangle.fill", color: .indigo)
            legendItem(LS("Treeline traced"), symbol: "minus", color: .green)
            legendItem(LS("Treeline unknown"), symbol: "line.diagonal", color: Color(red: 0.18, green: 0.55, blue: 0.30))
            legendItem(LS("Allowed azimuth"), symbol: "minus", color: .cyan)
            legendItem(LS("Outside capture window"), symbol: "line.diagonal", color: .red)
            legendItem(LS("Target not in view"), symbol: "square.fill", color: .black)
            HStack(spacing: 6) {
                Capsule().fill(LinearGradient(colors: [.green, .yellow, .red], startPoint: .leading, endPoint: .trailing))
                    .frame(width: 19, height: 6)
                Text(LS("Clouds: clear to overcast"))
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(8)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(LS("Timeline legend"))
    }

    private func legendItem(_ label: String, symbol: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).foregroundStyle(color).frame(width: 19)
                .accessibilityHidden(true)
            Text(label)
        }
    }

    private func cloudStrip(axis: DateInterval) -> some View {
        let hours = weather.hours.filter { $0.cloudTotal.isFinite }.sorted { $0.time < $1.time }
        return Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.gray.opacity(0.25)))
            for (first, last) in zip(hours, hours.dropFirst()) {
                let duration = last.time.timeIntervalSince(first.time)
                guard duration > 0, duration <= 3600 else { continue }
                let start = max(first.time, axis.start)
                let end = min(last.time, axis.end)
                guard start < end else { continue }
                let x = size.width * CGFloat(start.timeIntervalSince(axis.start) / axis.duration)
                let right = size.width * CGFloat(end.timeIntervalSince(axis.start) / axis.duration)
                func color(at date: Date) -> Color {
                    let fraction = date.timeIntervalSince(first.time) / duration
                    let clouds = first.cloudTotal + (last.cloudTotal - first.cloudTotal) * fraction
                    let cover = max(0, min(1, clouds / 100))
                    return Color(hue: (1 - cover) / 3, saturation: 0.8, brightness: 0.9)
                }
                let midpoint = start.addingTimeInterval(end.timeIntervalSince(start) / 2)
                let gradient = Gradient(colors: [color(at: start), color(at: midpoint), color(at: end)])
                let rect = Path(CGRect(x: x, y: 0, width: right - x, height: size.height))
                context.fill(rect, with: .linearGradient(gradient, startPoint: CGPoint(x: x, y: 0),
                                                          endPoint: CGPoint(x: right, y: 0)))
            }
        }
        .help(LS("Total cloud cover from Sky Forecast. Green is clear, red is overcast, grey is unavailable."))
        .accessibilityLabel(LS("Hourly cloud cover forecast"))
    }

    private func visibilityStrips(target: TargetPlan, dark: DateInterval, axis: DateInterval) -> some View {
        let horizon = model.project.horizon
        let unknownSkyline = model.project.tracedCoverage.map { $0 ? -90.0 : 90.0 }
        let openSky = Array(repeating: -90.0, count: 360)
        let cone = model.conditions.cone
        let frame = model.framing
        let centre = frame.centre(ra: target.ra, dec: target.dec)
        let fov = frame.field(for: model.conditions.scope)
        var observer = model.conditions.observer
        // Isolate obstruction from the skyline. The main lane still enforces the cone and altitude floor.
        observer.minAltitude = -90
        let terrainObserver = observer
        return Canvas { context, size in
            var unknownMask = Path()
            var time = dark.start
            while time < dark.end {
                let end = min(dark.end, time.addingTimeInterval(60))
                let mid = time.addingTimeInterval(end.timeIntervalSince(time) / 2)
                let jd = Astro.julianDate(mid)
                let x = size.width * CGFloat(time.timeIntervalSince(axis.start) / axis.duration)
                let w = size.width * CGFloat(end.timeIntervalSince(time) / axis.duration)
                let unknown = NightPlanner.blockedShare(ra: centre.ra, dec: centre.dec, jd: jd, fov: fov,
                                                          observer: terrainObserver, horizon: horizon,
                                                          skyline: unknownSkyline, rotation: frame.angle).share > 0
                let strip = CGRect(x: x, y: size.height - 4, width: w, height: 3)
                if unknown {
                    unknownMask.addRect(strip)
                    context.fill(Path(strip), with: .color(Color(red: 0.03, green: 0.30, blue: 0.14)))
                } else {
                    context.fill(Path(strip), with: .color(.green))
                }
                let insideCone = cone.isFull || NightPlanner.blockedShare(
                    ra: centre.ra, dec: centre.dec, jd: jd, fov: fov,
                    observer: terrainObserver, horizon: horizon, cone: cone,
                    skyline: openSky, rotation: frame.angle).share == 0
                if insideCone {
                    let rect = CGRect(x: x, y: size.height - 8, width: w, height: 3)
                    context.fill(Path(rect), with: .color(.cyan))
                }
                time = end
            }
            var hatchContext = context
            hatchContext.clip(to: unknownMask)
            var hatch = Path()
            for x in stride(from: CGFloat(-5), to: size.width + 5, by: 5) {
                hatch.move(to: CGPoint(x: x, y: size.height))
                hatch.addLine(to: CGPoint(x: x + 5, y: size.height - 5))
            }
            hatchContext.stroke(hatch, with: .color(.green.opacity(0.55)), lineWidth: 1)
        }
        .accessibilityLabel(LS("Treeline coverage and allowed azimuth for the selected camera frame"))
    }

    private func twilightAxis(for dark: DateInterval) -> DateInterval {
        let observer = model.conditions.observer
        func edge(_ date: Date, step: TimeInterval) -> Date {
            let outer = date.addingTimeInterval(step)
            // An ongoing night begins at the current time, with no preceding twilight at that boundary.
            guard !NightPlanner.isDark(outer, observer: observer) else { return date }
            var last = date
            for index in 1...36 {
                let sample = date.addingTimeInterval(Double(index) * step)
                let jd = Astro.julianDate(sample)
                let sun = Astro.sun(jd)
                let altitude = Astro.altAz(ra: sun.ra, dec: sun.dec, jd: jd,
                                           lat: observer.latitude, lon: observer.longitude).alt
                if altitude >= 0 { break }
                last = sample
            }
            return last
        }
        return DateInterval(start: edge(dark.start, step: -300), end: edge(dark.end, step: 300))
    }

    private func time(_ date: Date) -> String {
        DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .short)
    }

    private func position(_ date: Date, in dark: DateInterval, width: CGFloat) -> CGFloat {
        width * CGFloat(min(1, max(0, date.timeIntervalSince(dark.start) / dark.duration)))
    }

    private func span(from start: Date, to end: Date, in dark: DateInterval, width: CGFloat) -> CGFloat {
        max(0, position(end, in: dark, width: width) - position(start, in: dark, width: width))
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
/// see at a glance whether it fits the camera field. Degrees map to pixels equally on both axes.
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
        return String(format: LS("%@ \u{00B7} larger than the native frame"), d)
    }
    private func arcmin(_ deg: Double) -> String {
        let m = deg * 60
        return m >= 60 ? String(format: "%.1f\u{00B0}", deg) : String(format: "%.0f\u{2032}", m)
    }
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

    @State private var telescopeElevation = ""
    @State private var telescopeBase: Double?
    @State private var telescopeSource = ""

    struct CalPoint: Identifiable {
        let id = UUID()
        var x: Double
        var y: Double
        var az: Double
        var coordinate: CLLocationCoordinate2D? = nil
        var base: Double? = nil
        var source = ""
        var elevation = ""
    }

    private var telescopeCoordinate: CLLocationCoordinate2D {
        let observer = ScopeSettings.shared.observer
        return CLLocationCoordinate2D(latitude: observer.latitude, longitude: observer.longitude)
    }

    private var verticalRows: [Double] {
        guard let photo, photo.size.height > 0, let width = panoramaWidthDeg(), width > 0,
              let height = HorizonElevation.value(telescopeElevation, base: telescopeBase) else { return [] }
        let degreesPerRow = width * Double(photo.size.height / photo.size.width)
        let origin = CLLocation(latitude: telescopeCoordinate.latitude, longitude: telescopeCoordinate.longitude)
        return cal.compactMap { point in
            guard let coordinate = point.coordinate,
                  let landmark = HorizonElevation.value(point.elevation, base: point.base) else { return nil }
            let distance = origin.distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
            guard distance >= 1 else { return nil }
            let curvature = distance * distance / (2 * 6_371_000)
            let altitude = atan2(landmark - height - curvature, distance) / Astro.deg
            return point.y + altitude / degreesPerRow
        }
    }

    private var calibratedHorizon: Double {
        let rows = verticalRows
        return rows.isEmpty ? horizonY : rows.reduce(0, +) / Double(rows.count)
    }

    private func fetchTelescopeElevation() {
        let coordinate = telescopeCoordinate
        telescopeBase = photoLoc.flatMap { $0.elevation == 0 ? nil : $0.elevation }
        telescopeSource = telescopeBase == nil ? "" : LS("Photo GPS")
        Task {
            let result = await HorizonElevation.lookup(coordinate)
            guard coordinate.latitude == telescopeCoordinate.latitude,
                  coordinate.longitude == telescopeCoordinate.longitude else { return }
            if let elevation = result?.elevation {
                telescopeBase = elevation
                telescopeSource = result?.dataset ?? LS("Public elevation")
            }
        }
    }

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
                                let y = rect.minY + CGFloat(calibratedHorizon) * rect.height
                                if (rect.minY...rect.maxY).contains(y) {
                                    p.move(to: CGPoint(x: rect.minX, y: y)); p.addLine(to: CGPoint(x: rect.maxX, y: y))
                                }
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
                Section {
                    elevationRow(LS("Telescope elevation (m)"), text: $telescopeElevation,
                                 base: telescopeBase, source: telescopeSource)
                    Button(LS("Pick telescope position on map")) { bearingIndex = -1 }
                } header: { Text(LS("Telescope elevation")) }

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
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Image(systemName: "mappin.circle").foregroundStyle(.cyan)
                                    Text(LS("Landmark {0}", i + 1))
                                    Spacer()
                                    TextField(LS("Bearing"), value: $cal[i].az, format: .number)
                                        .labelsHidden().frame(width: 60).multilineTextAlignment(.trailing)
                                    Text("°").foregroundStyle(.secondary)
                                }
                                Button { bearingIndex = i } label: { Label(LS("From map"), systemImage: "map") }
                                elevationRow(LS("Landmark elevation (m)"), text: $cal[i].elevation,
                                             base: cal[i].base, source: cal[i].source)
                            }.padding(.vertical, 3)
                        }
                        if verticalRows.count == 2, let width = panoramaWidthDeg(), let photo {
                            let spread = abs(verticalRows[0] - verticalRows[1]) * width * Double(photo.size.height / photo.size.width)
                            Text(String(format: LS("Vertical references differ by %.1f°."), spread))
                                .font(.caption).foregroundStyle(spread > 1 ? Color.orange : Color.secondary)
                        }
                        Text(LS("Use the height of the exact point in the photo. Enter an absolute elevation, or +10 to add 10 m to the lookup."))
                            .font(.caption).foregroundStyle(.secondary)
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
                            InfoButton(text: LS("A panorama has no reliable field of view in its data, so two points of known compass bearing set the width and the compass offset exactly. Azimuth runs left to right across the panorama; the dashed line is altitude 0. Elevation references refine its position when supplied."))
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
                    }
                } header: { Text(LS("Horizon")) }
            }
            .formStyle(.grouped)
            .frame(width: 320)
        }
        .onAppear { reloadFromLast() }
        .onChange(of: model.lastPhotoURL) { _ in reloadFromLast() }
        .sheet(isPresented: Binding(get: { bearingIndex != nil }, set: { if !$0 { bearingIndex = nil } })) {
            BearingSheet(observer: ScopeSettings.shared.observer,
                         landmarks: cal.compactMap(\.coordinate), placingTelescope: bearingIndex == -1) { coordinate in
                if bearingIndex == -1 {
                    ScopeSettings.shared.observer.latitude = coordinate.latitude
                    ScopeSettings.shared.observer.longitude = coordinate.longitude
                    photoLoc = nil
                    telescopeElevation = ""
                    fetchTelescopeElevation()
                    for i in cal.indices {
                        if let point = cal[i].coordinate { cal[i].az = geoBearing(from: coordinate, to: point) }
                    }
                } else if let i = bearingIndex, cal.indices.contains(i) {
                    cal[i].az = geoBearing(from: telescopeCoordinate, to: coordinate)
                    cal[i].coordinate = coordinate
                    cal[i].base = nil
                    cal[i].source = ""
                    cal[i].elevation = ""
                    let id = cal[i].id
                    Task {
                        let found = await HorizonElevation.lookup(coordinate)
                        guard let j = cal.firstIndex(where: { $0.id == id }),
                              cal[j].coordinate?.latitude == coordinate.latitude,
                              cal[j].coordinate?.longitude == coordinate.longitude else { return }
                        cal[j].base = found?.elevation
                        cal[j].source = found?.dataset ?? ""
                    }
                }
                bearingIndex = nil
            }
        }
    }

    private func elevationRow(_ label: String, text: Binding<String>, base: Double?, source: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption)
            if let base {
                Text(String(format: LS("Lookup: %.1f m"), base) + (source.isEmpty ? "" : " · " + source))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Text(LS("Your elevation or adjustment")).font(.caption2)
            TextField(LS("Your elevation or adjustment"), text: text,
                      prompt: Text(base == nil ? LS("e.g. 360") : LS("e.g. +10")))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .accessibilityLabel(label + " · " + LS("Your elevation or adjustment"))
                .frame(minHeight: 24)
            if let value = HorizonElevation.value(text.wrappedValue, base: base) {
                Text(String(format: LS("Effective elevation: %.1f m"), value))
                    .font(.caption2).foregroundStyle(.secondary)
            } else if !text.wrappedValue.isEmpty {
                Text(LS("Invalid elevation or missing lookup value.")).font(.caption2).foregroundStyle(.orange)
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
            if let saved = t.elevationCalibration {
                cal = saved.anchors.map { anchor in
                    CalPoint(x: anchor.point.x, y: anchor.point.y, az: anchor.azimuth,
                             coordinate: anchor.coordinate.map {
                                 CLLocationCoordinate2D(latitude: $0.x, longitude: $0.y)
                             }, base: anchor.base, source: anchor.source, elevation: anchor.entry)
                }
                telescopeBase = saved.base
                telescopeSource = saved.source
                telescopeElevation = saved.entry
                horizonY = saved.fallbackRow
                tracing = true
            }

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
            telescopeElevation = ""
            fetchTelescopeElevation()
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
                                        calibration: cal.map { (x: $0.x, az: $0.az) }, horizonY: calibratedHorizon)
            guard let s = sky else { status = LS("The two calibration points are at the same place; move them apart."); return }
            var pts: [HorizonPoint] = []
            for p in points { if let aa = s.map(p) { pts.append(HorizonPoint(az: aa.az, alt: aa.alt)) } }
            let calibration = HorizonProject.ElevationCalibration(anchors: cal.map { point in
                HorizonProject.ElevationAnchor(point: Point2(x: point.x, y: point.y), azimuth: point.az,
                    coordinate: point.coordinate.map { Point2(x: $0.latitude, y: $0.longitude) },
                    base: point.base, source: point.source, entry: point.elevation)
            }, base: telescopeBase, source: telescopeSource, entry: telescopeElevation, fallbackRow: horizonY)
            if let elevation = HorizonElevation.value(telescopeElevation, base: telescopeBase) {
                ScopeSettings.shared.observer.elevation = elevation
            }
            model.project.traces.removeAll { $0.photoPath == url.path }
            model.project.traces.append(.init(photoPath: url.path, points: points.map(Point2.init), solvedDate: nil, basis: s.basis, samples: pts,
                                               elevationCalibration: calibration))
            model.project.rebuildHorizon()
            model.saveHorizon()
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

    @ObservedObject private var projects = ProjectManager.shared
    @State private var storageDraft: Set<ScopeStorageCategory> = []
    @State private var showDiagnostics = false
    @State private var storageEdited = false

    var body: some View {
        HStack(spacing: 0) {
            Form {
                Section {
                    LabeledContent(LS("Model"), value: settings.model.name)
                    TextField(LS("Telescope address"), text: $settings.host)
                        .disabled(client.connected || client.connecting || model.autoRun)
                    Toggle(LS("Use OpenStellina signing server"), isOn: $settings.useOpenStellinaSigner)
                        .disabled(model.autoRun || client.busy)
                        .onChange(of: settings.useOpenStellinaSigner) { _ in client.refreshAuthorization() }
                    if !client.signerStatus.isEmpty {
                        LabeledContent(LS("Signer"), value: client.signerStatus)
                    }
                    HStack {
                        Text(client.connecting ? LS("Connecting…") : client.connected ? LS("Connected") : LS("Disconnected"))
                        Spacer()
                        if client.connected || client.connecting {
                            Button(LS("Disconnect")) {
                                Task { await model.disarmSchedule(); client.disconnect() }
                            }.disabled(client.busy)
                        } else { Button(LS("Connect")) { client.connect() } }
                    }
                    if client.status.reachable {
                        if !client.status.state.isEmpty { LabeledContent(LS("State"), value: client.status.state) }
                        if let b = client.status.battery { LabeledContent(LS("Battery"), value: "\(b)%") }
                        if let initialized = client.status.initialized {
                            LabeledContent(LS("Initialized"), value: initialized ? LS("Yes") : LS("No"))
                        }
                    }
                    Button(client.hasControl ? LS("Release control") : LS("Take control")) {
                        Task { await client.requestControl(!client.hasControl) }
                    }.disabled(!client.connected || client.busy || model.autoRun)
                } header: { Text(LS("Telescope")) } footer: {
                    Text(LS("The external OpenStellina signer at api.openstellina.uk receives the telescope ID, boot count and challenge over HTTPS. Your Mac needs a route to both the telescope and the internet."))
                }
                if client.status.reachable {
                    Section {
                        LabeledContent(LS("Reported model"), value: client.status.model ?? "—")
                        LabeledContent(LS("Filter"), value: client.status.filter ?? LS("Unavailable"))
                        LabeledContent(LS("Temperature"), value: reading(client.status.temperature, unit: "°C"))
                        LabeledContent(LS("Hygrometer"), value: reading(client.status.humidity, unit: "%"))
                        LabeledContent(LS("Above dew point"), value: reading(client.status.dewpointDepression, unit: "°C"))
                        if let defog = client.status.defogStatus {
                            LabeledContent(LS("Defog"), value: defog)
                        }
                        if let count = client.status.stackingCount {
                            LabeledContent(LS("Stacked frames"), value: String(count))
                        }
                    } header: { Text(LS("Sensors and capture")) }
                    Section {
                        if client.status.storage != nil {
                            ForEach(ScopeStorageCategory.allCases) { category in
                                Toggle(category.title, isOn: Binding(
                                    get: { storageDraft.contains(category) },
                                    set: { enabled in
                                        storageEdited = true
                                        if enabled { storageDraft.insert(category) }
                                        else { storageDraft.remove(category) }
                                    }))
                            }
                            Button(LS("Apply storage options")) {
                                Task {
                                    if await client.applyStorage(storageDraft) { storageEdited = false }
                                }
                            }.disabled(!storageEdited || !canMove || client.status.observing)
                        } else {
                            Text(LS("The telescope has not reported its storage options."))
                        }
                    } header: { Text(LS("Storage")) }
                }
                Section {
                    Button(LS("Open arm")) { Task { await client.command("general/openForMaintenance") } }
                        .disabled(!canMove)
                    Button(LS("Initialize")) { Task { await client.initialize(observer: settings.observer) } }
                        .disabled(!canMove)
                    Button(LS("Stop capture")) { Task { await stopOrPark("general/stopObservation") } }
                        .disabled(!client.canCommand)
                    Button(LS("Park arm")) { Task { await stopOrPark("general/park") } }
                        .disabled(!client.canCommand)
                    Button(LS("Abort operations"), role: .destructive) {
                        Task { await stopOrPark("app/abortAllOperations") }
                    }.disabled(!client.canCommand)
                } header: { Text(LS("Controls")) }
                if settings.model.supportsFTPPreview {
                    Section {
                        Picker(LS("After capture"), selection: $settings.captureDownload) {
                            ForEach(ScopeDownload.allCases) { Text($0.title).tag($0) }
                        }.disabled(model.autoRun || client.status.observing)
                        if let project = projects.current {
                            LabeledContent(LS("Project"), value: project.lastPathComponent)
                        } else {
                            Label(LS("Save or open a project for automatic downloads."), systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        }
                    } header: { Text(LS("Capture downloads")) }
                }
            }
            .formStyle(.grouped)
            .frame(width: 340)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                if settings.model.supportsFTPPreview {
                    ScopeJPEGPreview(client: client)
                    Divider()
                }
                DisclosureGroup(LS("Diagnostics"), isExpanded: $showDiagnostics) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(client.log.indices, id: \.self) { i in
                                Text(client.log[i]).font(.system(.caption, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }.padding(.top, 6)
                    }
                }.padding(8)
                Spacer(minLength: 0)
            }
        }
        .onAppear { if let storage = client.status.storage { storageDraft = storage } }
        .onChange(of: client.status.storage) { storage in
            if !storageEdited, let storage { storageDraft = storage }
        }
        .onChange(of: client.connected) { connected in
            if !connected { storageEdited = false; storageDraft.removeAll() }
        }
    }

    private func reading(_ value: Double?, unit: String) -> String {
        guard let value else { return LS("Unavailable") }
        return String(format: "%.1f %@", value, unit)
    }

    private var canMove: Bool { client.canCommand && !client.busy && !model.autoRun }

    private func stopOrPark(_ path: String) async {
        await model.disarmSchedule()
        if path == "general/park", client.status.observing {
            guard await client.command("general/stopObservation") else { return }
        }
        if await client.command(path) { model.captureStopped() }
    }


}

// MARK: Settings

/// Settings → Smart telescope control.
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
            } header: { Text(LS("Your location")) } footer: {
                Text(LS("Used to work out where each target is in your sky and when it clears your horizon. East longitude positive; for the western hemisphere use a negative value."))
            }
            if s.model.supportsFTPPreview {
                Section {
                    Picker(LS("After capture"), selection: $s.captureDownload) {
                        ForEach(ScopeDownload.allCases) { Text($0.title).tag($0) }
                    }
                } header: { Text(LS("Capture downloads")) }
            }
            Section {
                TextField(LS("Address"), text: $s.host)
            } header: { Text(LS("Vespera connection (unofficial)")) } footer: {
                Text(LS("Connect and choose whether to enable the OpenStellina signing server in the Telescope tab."))
            }
        }
    }
}

// MARK: Framing map

/// DSS survey image with a movable overlay at the telescope's native field of view.
private struct FramingSection: View {
    let plan: TargetPlan
    @ObservedObject var model: ControlModel
    @ObservedObject var client: VesperaClient
    @ObservedObject private var settings = ScopeSettings.shared
    @StateObject private var field = FieldImageLoader()
    @State private var zoom = 2.5
    @State private var pan = CGPoint.zero

    private var captureFov: (w: Double, h: Double) { model.framing.field(for: settings.model) }
    // A square tangent-plane survey field covers the same span in every direction around the target.
    private var fetchFov: Double { 3 * settings.model.mosaicAreaScale * max(settings.fov.w, settings.fov.h) }
    private var fieldSpan: Double { 2 * tan(fetchFov * Astro.deg / 2) / Astro.deg }

    private func changeZoom(_ factor: Double) {
        zoom = min(24, max(1, zoom * factor))
        constrainPan()
    }

    private func constrainPan() {
        let limit = fieldSpan / 2 * (1 - 1 / zoom)
        pan.x = min(CGFloat(limit), max(CGFloat(-limit), pan.x))
        pan.y = min(CGFloat(limit), max(CGFloat(-limit), pan.y))
    }

    private func fitFrame() {
        let frame = model.framing
        let fov = captureFov
        let a = frame.angle * Astro.deg
        let x = -frame.offsetRA * max(0.05, cos(plan.dec * Astro.deg))
        let y = -frame.offsetDec
        let w = abs(cos(a)) * fov.w + abs(sin(a)) * fov.h
        let h = abs(sin(a)) * fov.w + abs(cos(a)) * fov.h
        let fitZoom = max(1, min(24, fieldSpan / (max(w, h) * 1.25)))
        let halfView = fieldSpan / zoom / 2
        if abs(x + Double(pan.x)) + w / 2 > halfView || abs(y + Double(pan.y)) + h / 2 > halfView {
            zoom = min(zoom, fitZoom)
            pan = CGPoint(x: -x, y: -y)
            constrainPan()
        }
    }

    private func resetView() {
        zoom = 2.5
        pan = .zero
        fitFrame()
    }

    @State private var showLive = false
    @State private var showVisibility = false

    var body: some View {
        HSplitView {
            canvas.frame(minWidth: 275, maxWidth: .infinity, maxHeight: .infinity)
            inspector.frame(minWidth: 205, idealWidth: 245, maxWidth: 320, maxHeight: .infinity)
        }
        .task(id: "\(plan.id)|\(fetchFov)") { await field.load(ra: plan.ra, dec: plan.dec, fovW: fetchFov) }
        .onChange(of: plan.id) { _ in resetView() }
        .onChange(of: model.selectedCaptureID) { _ in resetView() }
        .onChange(of: settings.model) { _ in
            model.framing.resetSize()
            resetView()
        }
    }

    private var canvas: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(plan.common.isEmpty ? plan.name : plan.common).font(.headline).lineLimit(1)
                    Text(SkyCatalog.format(ra: plan.ra, dec: plan.dec)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Picker("", selection: $showLive) {
                    Text(LS("Framing")).tag(false)
                    Text(LS("Live stack")).tag(true)
                }.pickerStyle(.segmented).fixedSize()
            }
            if showLive {
                Group {
                    if let image = client.previewImage { Image(nsImage: image).resizable().scaledToFit() }
                    else { Text(LS("Waiting for a telescope preview.")).foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                Text(client.previewStatus).font(.caption).foregroundStyle(.secondary)
            } else {
                GeometryReader { geo in
                    let side = min(geo.size.width, geo.size.height)
                    FrameMap(plan: plan, field: field, framing: $model.framing,
                             fieldSpan: fieldSpan, scope: settings.model, side: side, zoom: zoom, pan: $pan,
                             onFrameChanged: fitFrame, onScrollZoom: changeZoom)
                        .frame(width: side, height: side)
                        .background(.black, in: RoundedRectangle(cornerRadius: 6))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }.frame(minHeight: 160, maxHeight: .infinity)
                HStack {
                    Button { changeZoom(1 / 1.4) } label: {
                        Image(systemName: "minus.magnifyingglass")
                    }.accessibilityLabel(LS("Show more sky"))
                    Button { changeZoom(1.4) } label: {
                        Image(systemName: "plus.magnifyingglass")
                    }.accessibilityLabel(LS("Show less sky"))
                    Button(LS("Reset view")) { resetView() }
                    Button(LS("Centre frame")) { model.framing.offsetRA = 0; model.framing.offsetDec = 0; fitFrame() }
                    Spacer()
                    Text(settings.model.name).font(.caption).foregroundStyle(.secondary)
                    Text(String(format: "%.2f° × %.2f°", captureFov.w, captureFov.h))
                        .font(.caption.monospacedDigit())
                }
            }
        }.padding(10)
    }

    private var inspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let capture = model.selectedCapture {
                    Text(LS("Scheduled capture")).font(.headline)
                    Text("\(capture.start.formatted(date: .omitted, time: .shortened)) – \(capture.end.formatted(date: .omitted, time: .shortened))")
                        .font(.caption.monospacedDigit())
                    Button(LS("Apply changes to block")) { model.applyCaptureFraming() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.canResizeSchedule || model.framing == capture.framing)
                    if model.framing != capture.framing {
                        Button(LS("Revert changes")) { model.framing = capture.framing }.buttonStyle(.borderless)
                    }
                } else {
                    Text(LS("Capture settings")).font(.headline)
                }
                DisclosureGroup(LS("Sky visibility"), isExpanded: $showVisibility) {
                    SkyPathView(plan: model.framedPlan(plan, framing: model.framing),
                                horizon: model.project.horizon, observer: settings.observer)
                        .frame(height: 125)
                }
                HStack {
                    Text(model.framing.mosaic ? LS("Mosaic (CovalENS)") :
                           model.framing.usesCovalENS ? LS("Native size · rotated (CovalENS)") : LS("Native frame"))
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(LS("Native size")) {
                        model.framing.resetSize()
                        resetView()
                    }.disabled(!model.framing.mosaic)
                    Button(LS("Reset angle")) { model.framing.rotation = 0 }
                        .disabled(!model.framing.usesCovalENS || abs(model.framing.rotation) < 0.05)
                }
                if model.framing.usesCovalENS {
                    Label(LS("CovalENS stacks automatically. Separate dithering is off."), systemImage: "square.stack")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Toggle(LS("Live stacking"), isOn: $model.framing.stacking)
                    if settings.model.supportsDithering {
                        Toggle(LS("Dithering for this capture"), isOn: $model.framing.dithering)
                    }
                }
                LabeledContent(LS("Exposure (s)")) {
                    TextField("", value: $model.framing.exposure, format: .number).frame(width: 62)
                }
                LabeledContent(LS("Gain (raw)")) {
                    TextField("", value: $model.framing.gain, format: .number).frame(width: 62)
                }
                Button(LS("Model defaults")) {
                    model.framing.exposure = 10
                    model.framing.gain = settings.model.defaultGain(filter: client.status.filter, reportedModel: client.status.model)
                }
                if model.selectedCapture == nil {
                    Button(LS("Start capture now")) {
                        let frame = model.framing
                        let centre = frame.centre(ra: plan.ra, dec: plan.dec)
                        Task {
                            await client.observe(ra: centre.ra, dec: centre.dec, name: plan.name, framing: frame) {
                                !model.autoRun && model.shootable(plan, framing: frame).ok
                            }
                        }
                    }.disabled(!client.canCommand || client.busy || model.autoRun || !model.framing.validCapture ||
                               !model.shootable(plan).ok)
                }
            }.padding(10)
        }
    }
}

private struct FrameMap: View {
    let plan: TargetPlan
    @ObservedObject var field: FieldImageLoader
    @Binding var framing: Framing
    let fieldSpan: Double
    let scope: ScopeModel
    let side: CGFloat
    let zoom: Double
    @Binding var pan: CGPoint
    let onFrameChanged: () -> Void
    let onScrollZoom: (Double) -> Void
    @State private var dragStart: Framing?
    @State private var panStart: CGPoint?

    var body: some View {
        let ppd = side * CGFloat(zoom / fieldSpan)
        let cosd = max(0.05, cos(plan.dec * Astro.deg))
        let fov = framing.field(for: scope)
        let width = CGFloat(fov.w) * ppd
        let height = CGFloat(fov.h) * ppd
        let sky = CGPoint(x: side / 2 + pan.x * ppd, y: side / 2 + pan.y * ppd)
        let centre = CGPoint(x: sky.x - CGFloat(framing.offsetRA * cosd) * ppd,
                             y: sky.y - CGFloat(framing.offsetDec) * ppd)
        let radians = -framing.angle * Astro.deg
        ZStack {
            Color.black
                .overlay {
                    if let image = field.image {
                        let imageSide = side * CGFloat(zoom)
                        Image(nsImage: image).resizable()
                            .frame(width: imageSide, height: imageSide)
                            .position(sky)
                    } else if !field.loading {
                        Text(LS("Sky survey image unavailable")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(coordinateSpace: .named("scopeFraming")).onChanged { drag in
                    guard ppd > 0 else { return }
                    let initial = panStart ?? pan
                    panStart = initial
                    let limit = CGFloat(fieldSpan * (1 - 1 / zoom) / 2)
                    pan.x = min(limit, max(-limit, initial.x + drag.translation.width / ppd))
                    pan.y = min(limit, max(-limit, initial.y + drag.translation.height / ppd))
                }.onEnded { _ in panStart = nil })
            Image(systemName: "plus").foregroundStyle(.white.opacity(0.8))
                .position(sky).allowsHitTesting(false)
            if framing.mosaic {
                Rectangle().fill(Color.cyan.opacity(0.12))
                    .overlay(Rectangle().strokeBorder(Color.cyan.opacity(0.8),
                                                      style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                    .frame(width: CGFloat(scope.fov.w) * ppd, height: CGFloat(scope.fov.h) * ppd)
                    .position(centre)
                    .allowsHitTesting(false)
                    .accessibilityLabel(LS("Native field of view"))
            }
            Rectangle().strokeBorder(.yellow, lineWidth: 2)
                .frame(width: width, height: height)
                .contentShape(Rectangle())
                .rotationEffect(.degrees(-framing.angle))
                .position(centre)
                .gesture(DragGesture(coordinateSpace: .named("scopeFraming")).onChanged { drag in
                    guard ppd > 0 else { return }
                    let initial = dragStart ?? framing
                    dragStart = initial
                    let w = abs(cos(radians)) * fov.w + abs(sin(radians)) * fov.h
                    let h = abs(sin(radians)) * fov.w + abs(cos(radians)) * fov.h
                    let x = max(0, (fieldSpan - w) / 2)
                    let y = max(0, (fieldSpan - h) / 2)
                    let ra = initial.offsetRA - Double(drag.translation.width / ppd) / cosd
                    let dec = initial.offsetDec - Double(drag.translation.height / ppd)
                    framing.offsetRA = min(x / cosd, max(-x / cosd, ra))
                    framing.offsetDec = min(y, max(-y, dec))
                }.onEnded { _ in dragStart = nil })
            ForEach(0..<4) { edge in
                resizeHandle(edge, centre: centre, width: width, height: height, ppd: ppd, radians: radians)
            }
            ForEach(0..<4) { corner in
                cornerHandle(corner, centre: centre, width: width, height: height, ppd: ppd, radians: radians)
            }
            rotationHandle(centre: centre, height: height, radians: radians)
        }
        .processingOverlay(field.loading)
        .coordinateSpace(name: "scopeFraming")
        .onZoomScroll(requireModifier: false, allowPinch: true, where: { point in
            let dx = point.x - centre.x
            let dy = point.y - centre.y
            let cosine = CGFloat(cos(radians))
            let sine = CGFloat(sin(radians))
            let localX = dx * cosine + dy * sine
            let localY = -dx * sine + dy * cosine
            return abs(localX) > width / 2 || abs(localY) > height / 2
        }) { onScrollZoom(Double($0)) }
        .clipped()
    }

    private func position(x: CGFloat, y: CGFloat, around centre: CGPoint, angle: Double) -> CGPoint {
        CGPoint(x: centre.x + x * CGFloat(cos(angle)) - y * CGFloat(sin(angle)),
                y: centre.y + x * CGFloat(sin(angle)) + y * CGFloat(cos(angle)))
    }

    private func resizeHandle(_ edge: Int, centre: CGPoint, width: CGFloat,
                              height: CGFloat, ppd: CGFloat, radians: Double) -> some View {
        let horizontal = edge < 2
        let sign: CGFloat = edge.isMultiple(of: 2) ? -1 : 1
        let x = horizontal ? sign * width / 2 : 0
        let y = horizontal ? 0 : sign * height / 2
        return RoundedRectangle(cornerRadius: 2).fill(Color.cyan).frame(width: 11, height: 11)
            .frame(width: 25, height: 25).contentShape(Rectangle())
            .position(position(x: x, y: y, around: centre, angle: radians))
            .accessibilityLabel(horizontal ? LS("Resize mosaic width") : LS("Resize mosaic height"))
            .gesture(DragGesture(coordinateSpace: .named("scopeFraming")).onChanged { drag in
                guard ppd > 0 else { return }
                let initial = dragStart ?? framing
                dragStart = initial
                let a = -initial.angle * Astro.deg
                let dx = Double(drag.translation.width)
                let dy = Double(drag.translation.height)
                let along = horizontal ? dx * cos(a) + dy * sin(a) : -dx * sin(a) + dy * cos(a)
                let size = horizontal ? scope.fov.w : scope.fov.h
                let scale = horizontal ? initial.widthScale : initial.heightScale
                framing.resize(scale + Double(sign) * along * 2 / (Double(ppd) * size),
                               horizontal: horizontal, model: scope)
            }.onEnded { _ in dragStart = nil; onFrameChanged() })
    }

    private func cornerHandle(_ corner: Int, centre: CGPoint, width: CGFloat,
                              height: CGFloat, ppd: CGFloat, radians: Double) -> some View {
        let sx = corner.isMultiple(of: 2) ? -1.0 : 1.0
        let sy = corner < 2 ? -1.0 : 1.0
        let marker = position(x: CGFloat(sx) * width / 2, y: CGFloat(sy) * height / 2,
                              around: centre, angle: radians)
        return RoundedRectangle(cornerRadius: 2).strokeBorder(Color.cyan, lineWidth: 2)
            .frame(width: 11, height: 11)
            .frame(width: 23, height: 23).contentShape(Rectangle())
            .position(marker)
            .accessibilityLabel(LS("Resize mosaic width and height"))
            .gesture(DragGesture(coordinateSpace: .named("scopeFraming")).onChanged { drag in
                guard ppd > 0 else { return }
                let initial = dragStart ?? framing
                dragStart = initial
                let a = -initial.angle * Astro.deg
                let dx = Double(drag.translation.width)
                let dy = Double(drag.translation.height)
                let localX = dx * cos(a) + dy * sin(a)
                let localY = -dx * sin(a) + dy * cos(a)
                framing.resize(width: initial.widthScale + 2 * sx * localX / (Double(ppd) * scope.fov.w),
                               height: initial.heightScale + 2 * sy * localY / (Double(ppd) * scope.fov.h),
                               model: scope)
            }.onEnded { _ in dragStart = nil; onFrameChanged() })
    }

    private func rotationHandle(centre: CGPoint, height: CGFloat, radians: Double) -> some View {
        let top = position(x: 0, y: -height / 2, around: centre, angle: radians)
        let handle = position(x: 0, y: -height / 2 - 25, around: centre, angle: radians)
        return ZStack {
            Path { p in p.move(to: top); p.addLine(to: handle) }
                .stroke(.yellow, lineWidth: 1)
                .allowsHitTesting(false)
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(.black)
                .frame(width: 19, height: 19).background(Color.yellow, in: Circle())
                .frame(width: 29, height: 29).contentShape(Circle())
                .position(handle)
                .accessibilityLabel(LS("Rotate mosaic"))
                .gesture(DragGesture(coordinateSpace: .named("scopeFraming")).onChanged { drag in
                    let initial = dragStart ?? framing
                    dragStart = initial
                    let a = atan2(Double(drag.startLocation.y - centre.y), Double(drag.startLocation.x - centre.x))
                    let b = atan2(Double(drag.location.y - centre.y), Double(drag.location.x - centre.x))
                    let degrees = initial.rotation - (b - a) / Astro.deg
                    framing.rotation = atan2(sin(degrees * Astro.deg), cos(degrees * Astro.deg)) / Astro.deg
                }.onEnded { _ in dragStart = nil; onFrameChanged() })
        }
    }
}
