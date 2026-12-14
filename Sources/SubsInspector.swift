import SwiftUI

struct SubsInspector: View {
    private struct Row: Identifiable {
        let id: URL
        let quality: StackEngine.SubQuality?
    }

    let frames: [StackExposure]
    let folders: [StackRole:URL]
    let options: StackOptions
    @Binding var excluded: Set<URL>
    @Binding var scores: [URL:Int]
    @Binding var minimumQuality: Int
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<URL> = []
    @State private var measured: [URL:StackEngine.SubQuality] = [:]
    @State private var attempted: Set<URL> = []
    @State private var measuring = true
    @State private var error: String?
    @State private var shownFrame: DisplayFrame?
    @State private var shownURL: URL?
    @State private var previewError = false
    @State private var previewFit = true
    @State private var previewZoom: CGFloat = 1
    @State private var previewCenter = CGPoint(x:0.5,y:0.5)

    private var filtered: Set<URL> { StackEngine.belowQuality(scores, minimum:minimumQuality) }
    private var visibleFrame: URL? { rows.first(where:{ selected.contains($0.id) })?.id }
    private var included: Int {
        let effective = excluded.union(filtered)
        return frames.count { !effective.contains($0.url) }
    }

    private var rows: [Row] {
        frames.map { Row(id:$0.url, quality:measured[$0.url]) }.sorted {
            let a = $0.quality?.rank ?? .infinity
            let b = $1.quality?.rank ?? .infinity
            if a != b { return a < b }
            return $0.id.lastPathComponent.localizedStandardCompare($1.id.lastPathComponent) == .orderedAscending
        }
    }

    var body: some View {
        VStack(alignment:.leading, spacing:12) {
            HStack(alignment:.firstTextBaseline) {
                Text("Subs Inspector").font(.title2.bold())
                Spacer()
                Text("\(included) of \(frames.count) included")
                    .foregroundStyle(.secondary).monospacedDigit()
            }
            Text("Sorted from best to worst using star width and elongation. Lower FWHM means narrower stars. Eccentricity is zero for a round star.")
                .font(.callout).foregroundStyle(.secondary)
            cutoffControls
            HSplitView {
                frameTable.frame(minWidth:650,idealWidth:760)
                previewPane.frame(minWidth:300,idealWidth:400,maxWidth:.infinity)
            }
            if let error {
                Text(error).font(.callout).foregroundStyle(.orange)
            } else {
                Text("Shift-click to select a range. Command-click to select individual rows.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if included < 2 {
                Text("Include at least two lights before stacking.").font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Button("Include selected") { excluded.subtract(selected) }.disabled(selected.isEmpty || measuring)
                Button("Exclude selected") { excluded.formUnion(selected) }.disabled(selected.isEmpty || measuring)
                Button("Clear manual exclusions") { excluded.subtract(frames.map(\.url)) }
                    .disabled(measuring || !frames.contains { excluded.contains($0.url) })
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(minWidth:980, idealWidth:1180, minHeight:480, idealHeight:610)
        .task(id:visibleFrame) { await loadPreview(visibleFrame) }
        .task { await measure() }
    }

    private var frameTable: some View {
        let automatic = filtered
        return Table(rows, selection:$selected) {
            TableColumn("Include") { row in
                Toggle(isOn:Binding(get:{ !excluded.contains(row.id) && !automatic.contains(row.id) },set:{ include in
                    if include { excluded.remove(row.id) } else { excluded.insert(row.id) }
                })) { Text("Include \(row.id.lastPathComponent)") }
                .labelsHidden()
                .disabled(automatic.contains(row.id))
                .help(automatic.contains(row.id) ? "Below the automatic quality cutoff." : "Manually include or exclude this light.")
            }.width(60)
            TableColumn("Light frame") { row in
                Text(row.id.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    .help(row.id.path)
            }.width(min:230, ideal:430)
            TableColumn("Quality") { row in
                metric(scores[row.id].map { String($0) }, row:row)
                    .foregroundStyle(automatic.contains(row.id) ? Color.orange : Color.primary)
            }.width(60)
            TableColumn("FWHM (px)") { row in
                metric(row.quality.map { String(format:"%.2f", $0.fwhm) }, row:row)
            }.width(95)
            TableColumn("Eccentricity") { row in
                metric(row.quality.map { String(format:"%.3f", $0.eccentricity) }, row:row)
            }.width(100)
            TableColumn("Stars") { row in
                metric(row.quality.map { String($0.stars) }, row:row)
            }.width(55)
        }
        .disabled(measuring)
    }

    private var cutoffControls: some View {
        HStack(spacing:12) {
            Toggle("Minimum quality",isOn:Binding(get:{ minimumQuality > 0 },set:{
                minimumQuality = $0 ? 70 : 0
            }))
            if minimumQuality > 0 {
                Slider(value:Binding(get:{ Double(minimumQuality) },set:{ minimumQuality = Int($0) }),
                       in:1...100,step:1)
                    .frame(maxWidth:145)
                    .accessibilityLabel("Minimum quality score")
                Text("\(minimumQuality) / 100").monospacedDigit()
                Text("\(filtered.count) below cutoff").foregroundStyle(.secondary)
            }
            Spacer()
        }
        .disabled(measuring || scores.isEmpty)
        .help("The best measured light scores 100. Lower scores indicate wider or more elongated stars. Unmeasured lights remain eligible. Turning off the cutoff restores automatically excluded lights.")
    }

    private var previewPane: some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Text(visibleFrame?.lastPathComponent ?? "Light preview")
                    .font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength:4)
                Button("Fit") { previewFit = true }.disabled(shownFrame == nil)
                Button("1:1") { previewFit = false; previewZoom = 1 }.disabled(shownFrame == nil)
                    .help("Show one input pixel per screen point. Drag to pan.")
            }
            ZStack {
                Color(white:0.12)
                if let shownFrame, shownURL == visibleFrame {
                    ZoomableImage(image:nil,magnification:$previewZoom,center:$previewCenter,
                                  keepsPlace:true, frame:shownFrame,fit:$previewFit)
                } else if visibleFrame == nil {
                    Text("Select a light to preview it.").foregroundStyle(.secondary)
                } else if previewError {
                    Text("Could not read the light preview.").foregroundStyle(.secondary)
                }
            }
            .processingOverlay(measuring || (visibleFrame != nil && shownURL != visibleFrame && !previewError),
                               detail: measuring ? LS("Measuring stars · {0} of {1}", attempted.count, frames.count) : nil,
                               progress: measuring ? Double(attempted.count) / Double(max(1, frames.count)) : nil)
            .clipShape(RoundedRectangle(cornerRadius:10))
            Text("Auto-stretched light before calibration and registration.")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(.leading,8)
    }

    @MainActor
    private func loadPreview(_ url: URL?) async {
        shownFrame = nil
        shownURL = nil
        previewError = false
        guard let url, let frame = frames.first(where:{ $0.url == url }) else { return }
        // Avoid decoding a series of full-size lights while the user moves through the list.
        try? await Task.sleep(nanoseconds:140_000_000)
        guard !Task.isCancelled else { return }
        let options = options
        let job = Task.detached(priority:.userInitiated) { () -> DisplayFrame? in
            let raw = StackEngine.Calibration(pedestal:nil,flat:nil)
            guard !Task.isCancelled, let image = try? StackEngine.prepare(frame,raw,options),
                  !Task.isCancelled else { return nil }
            return Preview.prepare(image,display:.autoLinked)
        }
        let result = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
        guard !Task.isCancelled else { return }
        shownURL = url
        shownFrame = result
        previewError = result == nil
    }

    private func metric(_ value: String?, row: Row) -> some View {
        Text(value ?? "—").monospacedDigit()
            .foregroundStyle(value == nil ? .secondary : .primary)
            .help(attempted.contains(row.id) && value == nil ? "Star quality could not be measured for this frame." : "")
    }

    @MainActor
    private func measure() async {
        let frames = frames, folders = folders, options = options
        let (events, continuation) = AsyncStream<(URL,StackEngine.SubQuality?)>.makeStream()
        let worker = Task.detached(priority:.userInitiated) {
            defer { continuation.finish() }
            try StackEngine.inspectSubs(frames,folders:folders,options:options) { url, quality in
                continuation.yield((url,quality))
            }
        }
        await withTaskCancellationHandler {
            for await (url, quality) in events {
                if Task.isCancelled { break }
                attempted.insert(url)
                measured[url] = quality
            }
            do { try await worker.value }
            catch is CancellationError {}
            catch { self.error = error.localizedDescription }
            guard !Task.isCancelled else { return }
            scores = StackEngine.subScores(measured)
            if let first = rows.first, selected.isEmpty { selected.insert(first.id) }
            measuring = false
        } onCancel: { worker.cancel() }
    }
}
