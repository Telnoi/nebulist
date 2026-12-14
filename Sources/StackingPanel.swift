import SwiftUI
import AppKit
import UniformTypeIdentifiers

@MainActor
final class StackingModel: ObservableObject {
    static let shared = StackingModel()
    @Published var folders: [StackRole:URL] = [:]
    @Published var output: URL?
    @Published var reference: URL?
    @Published var options = StackOptions()
    @Published var products: [StackProduct] = []
    @Published var status = StackStatus(progress:0,message:"Choose a folder of light frames.")
    @Published var estimated: (scratch: Int64, results: Int64, free: Int64?)?
    @Published var inputFrames: [StackExposure] = []
    @Published var excludedLights: Set<URL> = []
    @Published var subQualityScores: [URL:Int] = [:]
    @Published var minimumSubQuality = 0

    var cutoffExclusions: Set<URL> {
        StackEngine.belowQuality(subQualityScores, minimum:minimumSubQuality)
    }
    var effectiveExclusions: Set<URL> { excludedLights.union(cutoffExclusions) }
    var includedCount: Int {
        let excluded = effectiveExclusions
        return inputFrames.count { !excluded.contains($0.url) }
    }
    @Published var estimating = false
    @Published var busy = false
    @Published var frameStats: StackFrameStats?
    @Published private(set) var livePreview: StackPreview?
    @Published private(set) var phase: StackPhase?
    @Published private(set) var starLinks: [StackLink] = []
    var usesTIFF: Bool { !inputFrames.isEmpty && inputFrames.allSatisfy(\.isTIFF) }
    private var worker: Task<[StackProduct],Error>?
    private var estimateTask: Task<Void,Never>?

    func destination(_ project: URL?) -> URL? {
        output ?? (project ?? folders[.lights])?.appendingPathComponent("stacking",isDirectory:true)
    }

    func estimate(_ project: URL?) {
        estimateTask?.cancel()
        estimated = nil
        guard let lights = folders[.lights], let destination = destination(project) else { inputFrames = []; estimating = false; return }
        estimating = true
        let config = options, reference = reference, excluded = effectiveExclusions
        estimateTask = Task {
            let measurement = await Task.detached { () -> (Int64,Int64,Int64?,[StackExposure])? in
                guard let frames = try? StackEngine.scanLights(lights), !frames.isEmpty else { return nil }
                let master = reference.flatMap { try? StackEngine.exposure($0) }
                let space = StackEngine.space(frames.filter { !excluded.contains($0.url) },config,reference:master)
                var base = destination
                while !FileManager.default.fileExists(atPath:base.path), base.path != "/" {
                    base.deleteLastPathComponent()
                }
                let free = (try? FileManager.default.attributesOfFileSystem(forPath:base.path)[.systemFreeSize]) as? NSNumber
                return (space.scratch,space.results,free?.int64Value,frames)
            }.value
            guard !Task.isCancelled else { return }
            estimating = false
            inputFrames = measurement?.3 ?? []
            estimated = measurement.map { ($0.0, $0.1, $0.2) }
        }
    }

    func existingResults(in project: URL?) -> Bool {
        guard let output = destination(project) else { return false }
        let manager = FileManager.default
        func children(_ url: URL) -> [URL] {
            (try? manager.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey],
                                              options: [.skipsHiddenFiles])) ?? []
        }
        let entries = children(output)
        let suffix = options.fileSuffix
        func matchesMode(_ url: URL) -> Bool {
            StackEngine.savedStackSuffix(url) == suffix
        }
        return entries.contains { url in
            if matchesMode(url) { return true }
            guard url.lastPathComponent.hasPrefix("Stack "),
                  (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return false }
            return children(url).contains(where: matchesMode)
        }
    }

    func start(_ project: URL?, previewResolution: Int) {
        guard worker == nil, includedCount >= 2, let output = destination(project) else { return }
        let folders = folders, options = options, reference = reference, excluded = effectiveExclusions
        busy = true
        products = []
        frameStats = nil
        livePreview = nil
        starLinks = []
        phase = .preparing
        status = StackStatus(progress:0,message:"Reading frame headers…")
        // The worker has one ordered stream of status updates, independent of lifecycle of the panel.
        let (events, continuation) = AsyncStream<StackStatus>.makeStream(bufferingPolicy:.bufferingNewest(128))
        let job = Task.detached(priority:.userInitiated) {
            defer { continuation.finish() }
            return try StackEngine.run(folders: folders, output: output, options: options, reference: reference,
                                       excluding: excluded, showLivePreview: true, livePreviewResolution: previewResolution) { continuation.yield($0) }
        }
        worker = job
        let token = Jobs.shared.begin(LS("Stacking")) { [weak self] in self?.cancel() }
        Task {
            defer { Jobs.shared.end(token) }
            for await event in events {
                if let phase = event.phase {
                    self.phase = phase
                    if phase == .registering {
                        livePreview = nil
                        starLinks = []
                    }
                }
                if let links = event.links { starLinks = links }
                if let preview = event.preview { livePreview = preview }
                status.progress = event.progress
                status.message = event.message
                status.drizzle = event.drizzle
                if let frames = event.frames { frameStats = frames }
            }
            do {
                products = try await job.value
                phase = .finished
            } catch is CancellationError {
                status.message = "Stacking cancelled."
                phase = nil
            } catch {
                status.message = error.localizedDescription
                phase = nil
            }
            livePreview = nil
            starLinks = []
            status.drizzle = nil
            worker = nil
            busy = false
            estimate(project)
        }
    }

    func cancel() {
        worker?.cancel()
        status.message = "Stopping…"
    }
}

struct StackingPanel: View {
    @ObservedObject var model: StackingModel
    @EnvironmentObject private var pipe: Pipeline
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var project = ProjectManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("StackingLivePreviewResolution") private var livePreviewResolution = StackEngine.defaultLivePreviewResolution
    @State private var selected: URL?
    @State private var map = StackMap.result
    @State private var preview: DisplayFrame?
    @State private var previewSource: (url: URL, image: AstroImage)?
    @State private var stretchMode: DisplayStretch = .auto
    @State private var effectiveStretch: DisplayStretch?
    @State private var liveTone: LiveTone?
    @State private var zoomFit = true
    @State private var magnification: CGFloat = 1
    @State private var zoomCenter = CGPoint(x:0.5,y:0.5)
    @State private var previewSize: CGSize = .zero
    @State private var previewError = false
    @State private var pendingStack: URL?
    @State private var warnExistingStacks = false
    @State private var showSubs = false

    private struct LiveTone {
        let selection: DisplayStretch
        let resolved: DisplayStretch
        let curves: [Stretch.Curve]?
    }

    private struct PreviewKey: Equatable {
        let url: URL?
        let liveID: UUID?
        let stretch: DisplayStretch?
    }

    private enum StackMap: String, CaseIterable, Identifiable {
        case result = "Stack", low = "Low rejection", high = "High rejection", coverage = "Coverage", weight = "Weight"
        var id: Self { self }
        func url(_ product: StackProduct) -> URL {
            switch self {
            case .result: return product.stack
            case .low: return product.low
            case .high: return product.high
            case .coverage: return product.coverage
            case .weight: return product.weight
            }
        }
    }

    private var product: StackProduct? { model.products.first(where:{ $0.id == selected }) ?? model.products.first }
    private var mapURL: URL? { product.map(map.url) }
    private var output: URL? { model.destination(project.current) }
    private func bytes(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount:value,countStyle:.file) }

    var body: some View {
        VStack(spacing:0) {
            HStack(spacing:12) {
                Image(systemName:"square.3.layers.3d")
                    .font(.system(size:24,weight:.medium)).foregroundStyle(.cyan)
                    .frame(width:44,height:44)
                    .background(.cyan.opacity(0.13),in:RoundedRectangle(cornerRadius:12))
                VStack(alignment:.leading,spacing:4) {
                    Text("Stacking").font(.title2.bold())
                    Text(model.status.message).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                Button { showSubs = true } label: { Label("Subs Inspector", systemImage:"list.bullet.rectangle") }
                    .disabled(model.busy || model.estimating || model.inputFrames.isEmpty || StackEngine.hasMixedFormats(model.inputFrames))
                if model.busy {
                    Button("Cancel",action:model.cancel)
                } else {
                    Button {
                        if model.existingResults(in: project.current) { warnExistingStacks = true }
                        else { model.start(project.current, previewResolution: livePreviewResolution) }
                    } label: { Label("Stack lights",systemImage:"play.fill") }
                        .buttonStyle(.borderedProminent).disabled(StackEngine.hasMixedFormats(model.inputFrames) || model.includedCount < 2 || model.estimating)
                }
            }
            .padding(16)
            Divider()
            HSplitView {
                settings.frame(minWidth:310,idealWidth:350,maxWidth:420)
                display.frame(minWidth:320,maxWidth:.infinity,maxHeight:.infinity)
            }
        }
        .sheet(isPresented:$showSubs) {
            SubsInspector(frames:model.inputFrames, folders:model.folders, options:model.options,
                          excluded:$model.excludedLights, scores:$model.subQualityScores,
                          minimumQuality:$model.minimumSubQuality)
        }
        .onChange(of:model.folders) { _ in
            model.subQualityScores = [:]
            model.minimumSubQuality = 0
        }
        .onChange(of:model.folders[.lights]) { _ in model.excludedLights = [] }
        .onChange(of:model.effectiveExclusions) { _ in model.estimate(project.current) }
        .onAppear { model.estimate(project.current) }
        .onChange(of:project.current) { _ in model.estimate(project.current) }
        .onChange(of:model.options.integration) { _ in model.estimate(project.current) }
        .onChange(of:model.options.bayer) { _ in
            model.subQualityScores = [:]
            model.minimumSubQuality = 0
            model.estimate(project.current)
        }
        .onChange(of:mapURL) { _ in
            zoomFit = true
            zoomCenter = CGPoint(x:0.5,y:0.5)
        }
        .alert("Stacking files already exist", isPresented: $warnExistingStacks) {
            Button("Cancel", role: .cancel) {}
            Button("Stack again") { model.start(project.current, previewResolution: livePreviewResolution) }
        } message: {
            Text("This folder already contains a stack made with \(model.options.methodName). The new run will save to a separate folder.")
        }
        .alert("Replace the loaded stacks?",isPresented:Binding(get:{ pendingStack != nil },set:{ if !$0 { pendingStack = nil } }),
               presenting:pendingStack) { url in
            Button("Cancel",role:.cancel) { pendingStack = nil }
            Button("Load stack") { loadIntoWorkflow(url) }
        } message: { _ in
            Text("Nebulist will open this result in Load stacks. The current workflow will reset.")
        }
        .onChange(of: model.busy) { busy in
            if busy {
                selected = nil
                map = .result
                zoomFit = true
                zoomCenter = CGPoint(x: 0.5, y: 0.5)
            }
        }
        .onChange(of: model.phase) { phase in
            if phase == .preparing || phase == .registering { liveTone = nil }
        }
        .task(id: PreviewKey(url: mapURL, liveID: mapURL == nil ? model.livePreview?.id : nil,
                             stretch: map == .result ? stretchMode : nil)) {
            let mode = stretchMode
            previewError = false
            guard let url = mapURL else {
                previewSource = nil
                guard let live = model.livePreview else {
                    preview = nil
                    effectiveStretch = nil
                    return
                }
                let tone = liveTone?.selection == mode ? liveTone : nil
                let result = await Task.detached(priority: .utility) {
                    Self.renderLiveStack(live.image, mode: mode, tone: tone)
                }.value
                guard !Task.isCancelled else { return }
                liveTone = result.tone
                preview = result.frame
                effectiveStretch = result.tone.resolved
                return
            }
            let isStack = map == .result
            let cached = previewSource?.url == url ? previewSource?.image : nil
            let result = await Task.detached(priority: .utility) {
                Self.loadPreview(url,isStack:isStack,mode:mode,cached:cached)
            }.value
            guard !Task.isCancelled else { return }
            preview = result?.frame
            effectiveStretch = result?.mode
            previewSource = result?.source.map { (url,$0) }
            previewError = result == nil
        }
    }

    private var settings: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:16) {
                section("Input and output") {
                    StackingFolderRow(title:"Light frames",url:model.folders[.lights],enabled:!model.busy) { url in
                        guard !model.busy else { return }
                        model.inputFrames = []
                        model.folders[.lights] = url
                        model.estimate(project.current)
                    }
                    if !model.inputFrames.isEmpty && !model.estimating {
                        Toggle("Pre-stacked TIFFs", isOn: .constant(model.usesTIFF))
                            .toggleStyle(.checkbox)
                            .disabled(true)
                            .info("Detected from the Light Frames folder. TIFF stacks bypass calibration and debayering.")
                        if StackEngine.hasMixedFormats(model.inputFrames) {
                            Text("Choose either FITS subs or TIFF stacks in the light frames folder.")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }
                    StackingFolderRow(title:"Reference frame",url:model.reference,kind:.reference,
                                      initialFolder:model.folders[.lights],enabled:!model.busy) { url in
                        guard !model.busy else { return }
                        model.reference = url
                        model.estimate(project.current)
                    } clear: {
                        model.reference = nil
                        model.estimate(project.current)
                    }
                    .info("Sets the alignment and output grid. A file outside Light Frames only guides alignment. An included file inside the folder also contributes to the stack.")
                    StackingFolderRow(title:"Output",url:output,enabled:!model.busy) { url in
                        guard !model.busy else { return }
                        model.output = url
                        model.estimate(project.current)
                    }
                    if model.output != nil {
                        Button("Use default output") { model.output = nil; model.estimate(project.current) }
                            .buttonStyle(.link)
                    }
                    if let space = model.estimated {
                        VStack(alignment:.leading,spacing:4) {
                            Text("Peak disk estimate: \(bytes(space.scratch+space.results))").font(.callout.weight(.medium))
                            Text("\(bytes(space.scratch)) temporary · \(bytes(space.results)) products")
                            if let free = space.free {
                                Text("\(bytes(free)) free")
                                    .foregroundStyle(free < space.scratch+space.results ? Color.orange : Color.secondary)
                            }
                        }.font(.caption)
                            .info("Peak space includes temporary frames for the largest dataset and all five FITS products. Drizzle keeps temporary frames at native resolution. A 2× drizzle grid has four times as many output pixels.")
                    } else if model.estimating { ProgressView("Reading dimensions…").controlSize(.small) }
                }
                section("Calibration") {
                    ForEach(StackRole.allCases.filter { $0 != .lights }) { role in
                        StackingFolderRow(title:role.rawValue,url:model.folders[role],
                                          enabled:!model.busy && !model.usesTIFF && !model.estimating) { url in
                            guard !model.busy, !model.usesTIFF, !model.estimating else { return }
                            model.folders[role] = url
                        } clear: {
                            model.folders[role] = nil
                        }
                    }
                    Text("Use raw calibration frames or a master FITS in its own folder. TIFF inputs bypass calibration.")
                        .font(.caption).foregroundStyle(.secondary)
                        .info("Dark and flat-dark frames include the bias pedestal. Bias is used where a matching dark is absent. Flats are normalized before combining. Calibration runs on the sensor data before debayering.")
                }
                .disabled(model.usesTIFF)
                section("Registration and integration") {
                    Picker("Debayer",selection:$model.options.bayer) {
                        ForEach(StackBayer.allCases) { Text($0.rawValue).tag($0) }
                    }.info("Auto uses BAYERPAT and Bayer offsets from the FITS header. Use a manual pattern for raw one-shot colour data with missing metadata. Keep mono / RGB preserves mono and already-debayered data.")
                    .disabled(model.usesTIFF)
                    Toggle("Normalize frames",isOn:$model.options.normalize)
                        .info("Matches sky levels and estimates relative throughput from stars shared with the reference frame.")
                    Picker("Integration method",selection:$model.options.integration) {
                        ForEach(StackIntegration.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.info("Native resolution combines frames on the reference grid. Drizzle reconstructs the stack on a 2× grid using the registered input samples.")
                    Picker("Weighting",selection:$model.options.weight) {
                        ForEach(StackWeight.allCases) { Text($0.rawValue).tag($0) }
                    }.info("Inverse sky variance favours quieter calibrated frames. Stellar signal and sharpness also favours smaller star profiles. Equal gives each contributing frame the same weight.")
                    Picker("Rejection",selection:$model.options.rejection) {
                        ForEach(StackRejection.allCases) { Text($0.rawValue).tag($0) }
                    }.info("Winsorized sigma estimates spread after limiting extreme samples. Median / MAD uses an outlier-resistant median and median absolute deviation. Sigma uses the standard deviation. Rejection needs at least five contributing samples at a pixel.")
                    if model.options.rejection != .none {
                        step("Low sigma", $model.options.low, 1...8, 0.1)
                            .info("Lower values reject more dark outliers.")
                        step("High sigma", $model.options.high, 1...8, 0.1)
                            .info("Lower values reject more bright outliers, including trails and hot pixels.")
                    }
                    if model.options.drizzle {
                        step("Drop size", $model.options.drop, 0.3...1, 0.05)
                            .info("Pixfrac is the width of a drop relative to an input pixel. A smaller drop reduces blurring and may leave gaps. Inspect coverage before choosing it.")
                    }
                }
                section("Live preview") {
                    Picker("Resolution", selection: $livePreviewResolution) {
                        ForEach(StackEngine.livePreviewResolutions, id: \.self) { pixels in
                            Text("\(pixels.formatted(.number.grouping(.never))) px").tag(pixels)
                        }
                    }
                    .info("Maximum length of the live preview’s longest side. Higher settings show more detail and take more time to render. This setting is saved and only affects the preview.")
                }
            }.padding(16).disabled(model.busy)
        }
    }

    private func step(_ label: String, _ value: Binding<Double>, _ bounds: ClosedRange<Double>, _ step: Double) -> some View {
        Stepper(value:value,in:bounds,step:step) { Text("\(label) · \(value.wrappedValue.formatted(.number.precision(.fractionLength(2))))") }
    }

    private func section<C:View>(_ title: String,@ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment:.leading,spacing:10) {
            Text(title).font(.headline)
            content()
        }
        .padding(12)
        .frame(maxWidth:.infinity,alignment:.leading)
        .background(.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:12))
    }

    private var display: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Label(model.phase?.rawValue ?? "Stack preview", systemImage: model.phase == .registering ? "sparkles" : "square.stack")
                    .font(.headline)
                Spacer()
                if let product {
                    Button {
                        if pipe.sources.isEmpty { loadIntoWorkflow(product.stack) }
                        else { pendingStack = product.stack }
                    } label: { Label("Load in workflow",systemImage:"tray.and.arrow.down") }
                    .buttonStyle(.borderedProminent)
                    .disabled(pipe.running)
                    .help("Load the displayed dataset into Nebulist’s Load stacks step.")
                    Button { NSWorkspace.shared.activateFileViewerSelecting([product.stack]) } label: {
                        Label("Show FITS",systemImage:"folder")
                    }
                }
            }
            if product != nil {
                HStack {
                    if model.products.count > 1 {
                        Picker("Dataset",selection:Binding(get:{ product?.id },set:{ selected = $0 })) {
                            ForEach(model.products) { Text($0.stack.deletingPathExtension().lastPathComponent).tag(Optional($0.id)) }
                        }
                    }
                    Picker("Map",selection:$map) { ForEach(StackMap.allCases) { Text($0.rawValue).tag($0) } }
                        .info("Low and high rejection maps count removed samples separately. Coverage counts accepted samples per pixel. Weight shows the combined contribution used for the stack.")
                }
            }
            if product != nil || model.busy { previewToolbar }
            ZStack {
                RoundedRectangle(cornerRadius:15).fill(Color(white:0.12))
                if model.phase == .registering {
                    TrackingStars(links: model.starLinks, scanning: !reduceMotion)
                } else if let preview {
                    ZoomableImage(image:nil,magnification:$magnification,center:$zoomCenter,
                                  overlay: drawDrizzleTile, keepsPlace:true,frame:preview,fit:$zoomFit)
                    GeometryReader { geo in
                        Color.clear
                            .onAppear { previewSize = geo.size }
                            .onChange(of:geo.size) { previewSize = $0 }
                    }.allowsHitTesting(false)
                } else if previewError { Text("Could not load preview.").foregroundStyle(.secondary) }
                else if product == nil && !model.busy {
                    VStack(spacing:10) {
                        Image(systemName:"square.3.layers.3d").font(.system(size:33))
                        Text("The stack preview appears here.").font(.callout)
                    }.foregroundStyle(.white.opacity(0.55))
                }
            }
            .processingOverlay(model.busy || (product != nil && preview == nil && !previewError),
                               detail: model.busy ? model.status.message : nil,
                               progress: model.busy ? model.status.progress : nil, cancellableJob: model.busy)
            .clipShape(RoundedRectangle(cornerRadius:15))
            if let stats = model.frameStats {
                frameSummary(stats)
            }
        }.padding(16)
    }

    private func loadIntoWorkflow(_ url: URL) {
        guard !pipe.running, FileManager.default.fileExists(atPath:url.path) else { return }
        pipe.assign(urls:[url])
        pipe.selectedStage = .input
        if let window = UnifiedTitlebar.Probe.workflowWindow, window.isVisible || window.isMiniaturized {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id:"workflow")
        }
    }

    private func drawDrizzleTile(in imageRect: CGRect) {
        guard let tile = model.status.drizzle, product == nil else { return }
        func projected(_ rect: CGRect) -> CGRect {
            CGRect(x: imageRect.minX + rect.minX * imageRect.width,
                   y: imageRect.minY + rect.minY * imageRect.height,
                   width: rect.width * imageRect.width, height: rect.height * imageRect.height)
        }
        if !reduceMotion, let previous = tile.previous {
            NSColor.systemTeal.withAlphaComponent(0.18).setFill()
            NSBezierPath(rect: projected(previous)).fill()
        }
        if let active = tile.active {
            let path = NSBezierPath(rect: projected(active))
            NSColor.systemTeal.withAlphaComponent(0.9).setStroke()
            path.lineWidth = 1.5
            path.stroke()
        }
    }

    private var previewToolbar: some View {
        HStack(spacing:8) {
            if map == .result {
                Picker("Display",selection:$stretchMode) {
                    ForEach(DisplayStretch.allCases) { mode in Text(mode == .none ? LS("Linear") : LS(mode.rawValue)).tag(mode) }
                }
                .labelsHidden()
                .frame(maxWidth:175)
                .accessibilityLabel("Display")
                .help("Auto uses the main preview’s linked/unlinked detection.")
                if stretchMode == .auto, let effectiveStretch {
                    Text(effectiveStretch == .none ? "As saved" : effectiveStretch == .autoLinked ? "Linked" : "Unlinked")
                        .foregroundStyle(.secondary).font(.caption).lineLimit(1)
                }
            }
            if let live = model.livePreview, product == nil {
                Text(model.phase == .live ? "Preview · \(live.frames) frames" : "Live output")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .help("The preview shows completed integration regions as they become available.")
            }
            if product == nil, let tile = model.status.drizzle {
                Text("\(tile.completed) / \(tile.total) tiles")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .accessibilityLabel("Drizzle tiles complete: \(tile.completed) of \(tile.total)")
            }
            Spacer(minLength:4)
            HStack(spacing:4) {
                Button(LS("Fit")) { zoomFit = true }
                    .buttonStyle(.bordered).tint(zoomFit ? .accentColor : nil)
                Button { setZoom(currentZoom/2) } label: { Image(systemName:"minus.magnifyingglass") }
                    .help(LS("Zoom out"))
                Text(zoomFit ? LS("Fit") : "\(Int((magnification*100).rounded())) %")
                    .monospacedDigit().frame(minWidth:48)
                    .help(LS("Zoom: pinch on the trackpad, or hold ⌘ and scroll. Drag to move around."))
                Button { setZoom(currentZoom*2) } label: { Image(systemName:"plus.magnifyingglass") }
                    .help(LS("Zoom in"))
                Button("1:1") { setZoom(1) }
                    .help(LS("100 %: one image pixel per screen point"))
            }
            .fixedSize().disabled(preview == nil)
        }
        .controlSize(.small)
    }

    private var currentZoom: CGFloat {
        guard zoomFit, let preview, previewSize.width > 0, previewSize.height > 0 else { return magnification }
        return min(previewSize.width/CGFloat(preview.width),previewSize.height/CGFloat(preview.height))
    }

    private func setZoom(_ zoom: CGFloat) {
        if zoomFit { zoomCenter = CGPoint(x:0.5,y:0.5) }
        magnification = min(ZoomableImage.maxZoom,max(ZoomableImage.minZoom,zoom))
        zoomFit = false
    }

    private func frameSummary(_ stats: StackFrameStats) -> some View {
        VStack(alignment:.leading,spacing:4) {
            Text("Frames · \(stats.integrated) stacked · \(stats.excluded.count) excluded · \(stats.total) input")
                .font(.caption.weight(.medium)).monospacedDigit()
                .info("These counts describe entire light frames. The rejection maps show pixel-level rejection within the frames that were stacked.")
            if !stats.excluded.isEmpty {
                DisclosureGroup("Excluded frame details") {
                    ScrollView {
                        VStack(alignment:.leading,spacing:5) {
                            ForEach(StackFrameStats.Reason.allCases,id:\.self) { reason in
                                let frames = stats.excluded.filter { $0.reason == reason }
                                if !frames.isEmpty {
                                    Text("\(reason.rawValue) · \(frames.count)").fontWeight(.semibold)
                                    ForEach(Array(frames.enumerated()),id:\.offset) { _, frame in
                                        Text(frame.file).lineLimit(1).truncationMode(.middle).help(frame.file)
                                    }
                                }
                            }
                        }.frame(maxWidth:.infinity,alignment:.leading)
                    }.frame(maxHeight:95)
                }.font(.caption)
            }
        }
        .padding(9)
        .frame(maxWidth:.infinity,alignment:.leading)
        .background(.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:9))
    }

    nonisolated private static func renderLiveStack(_ image: AstroImage, mode: DisplayStretch, tone: LiveTone?)
        -> (frame: DisplayFrame, tone: LiveTone) {
        let frame: DisplayFrame
        let display: LiveTone
        if let tone {
            display = tone
            frame = DisplayFrame(image: image, curves: tone.curves, judgeStretched: false)
        } else {
            // Auto stays on a stable transfer curve while the live stack fills in.
            let resolved = mode == .auto ? (DisplayStretch.shouldLink(image) ? .autoLinked : .autoUnlinked) : mode
            frame = Preview.prepare(image, display: resolved)
            display = LiveTone(selection: mode, resolved: resolved, curves: frame.curves)
        }
        frame.prepareGPU()
        return (frame, display)
    }

    nonisolated private static func renderStack(_ image: AstroImage, mode: DisplayStretch)
        -> (frame: DisplayFrame, mode: DisplayStretch) {
        let resolved = mode.resolved(for: image)
        let frame = Preview.prepare(image, display: resolved)
        frame.prepareGPU()
        return (frame, resolved)
    }

    nonisolated private static func loadPreview(_ url: URL, isStack: Bool, mode: DisplayStretch,
                                                cached: AstroImage?) -> (frame: DisplayFrame, mode: DisplayStretch?, source: AstroImage?)? {
        guard let input = cached ?? (try? FITS.read(url,normalize:isStack)) else { return nil }
        if isStack {
            let result = renderStack(input, mode: mode)
            return (result.frame, result.mode, input)
        }

        // Maps retain their heat scale across zoom levels.
        let mono = StarAlign.luminance(input)
        let maxLevel = max(0.00001,mono.lazy.filter(\.isFinite).max() ?? 1)
        let p = mono.map { $0.isFinite ? sqrt(max(0,min(1,$0/maxLevel))) : 0 }
        let image = AstroImage.fromPlanes([p.map { max(0,2*$0-0.65) }, p,
                                           p.map { min(1,$0*2.2) }],width:input.width,height:input.height)
        let frame = Preview.prepare(image,display:.none)
        frame.prepareGPU()
        return (frame,nil,nil)
    }
}

/// The label, path and picker share one Finder drop target.
private struct StackingFolderRow: View {
    enum Kind { case folder, reference }

    let title: String
    let url: URL?
    var kind: Kind = .folder
    var initialFolder: URL? = nil
    let enabled: Bool
    let apply: (URL) -> Void
    var clear: (() -> Void)? = nil

    @State private var targeted = false

    private var isFile: Bool { kind == .reference }
    private var fileExtensions: [String] { ["fit","fits","fts","fz","tif","tiff"] }

    var body: some View {
        HStack(spacing:8) {
            VStack(alignment:.leading,spacing:2) {
                Text(title).font(.callout.weight(.medium))
                Text(url?.lastPathComponent ?? (isFile ? "Automatic" : "Choose or drop a folder"))
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength:4)
            Button(action:choose) { Image(systemName:isFile ? "doc" : "folder") }
                .accessibilityLabel(isFile ? "Choose reference file" : "Choose \(title.lowercased()) folder")
            if let clear, url != nil {
                Button(action:clear) { Image(systemName:"xmark") }
                    .accessibilityLabel(isFile ? "Use automatic reference" : "Clear \(title.lowercased()) folder")
            }
        }
        .padding(.horizontal,6).padding(.vertical,4)
        .contentShape(Rectangle())
        .background(targeted && enabled ? Color.accentColor.opacity(0.14) : Color.clear,
                    in:RoundedRectangle(cornerRadius:7))
        .overlay {
            RoundedRectangle(cornerRadius:7)
                .strokeBorder(targeted && enabled ? Color.accentColor : Color.clear)
                .allowsHitTesting(false)
        }
        .help(url?.path ?? (isFile ? "Choose or drop a FITS or TIFF reference." : "Choose or drop a folder here."))
        .disabled(!enabled)
        .onDrop(of:[.fileURL],isTargeted:$targeted,perform:receive)
    }

    private func choose() {
        let picker = NSOpenPanel()
        picker.title = isFile ? "Choose a reference frame" : "Choose \(title.lowercased()) folder"
        picker.canChooseFiles = isFile
        picker.canChooseDirectories = !isFile
        picker.canCreateDirectories = !isFile
        picker.directoryURL = (isFile ? url?.deletingLastPathComponent() : url) ?? initialFolder
        if isFile {
            picker.allowedContentTypes = [.tiff] + fileExtensions.prefix(4).compactMap { UTType(filenameExtension:$0) }
        }
        if picker.runModal() == .OK, let url = picker.url { apply(url) }
    }

    private func receive(_ providers: [NSItemProvider]) -> Bool {
        guard enabled, providers.count == 1, let provider = providers.first,
              provider.canLoadObject(ofClass:URL.self) else { return false }
        let extensions = fileExtensions
        let isFile = isFile
        _ = provider.loadObject(ofClass:URL.self) { url, _ in
            guard let url, url.isFileURL,
                  let values = try? url.resourceValues(forKeys:[.isDirectoryKey,.isRegularFileKey]) else { return }
            if isFile {
                guard values.isRegularFile == true, extensions.contains(url.pathExtension.lowercased()) else { return }
            } else {
                guard values.isDirectory == true else { return }
            }
            Task { @MainActor in apply(url) }
        }
        return true
    }
}

private struct TrackingStars: View {
    let links: [StackLink]
    let scanning: Bool
    var body: some View {
        TimelineView(.animation(minimumInterval:1/30,paused:!scanning)) { timeline in
            Canvas { context,size in
                let t = timeline.date.timeIntervalSinceReferenceDate
                var grid = Path()
                for i in 1..<8 {
                    let x = size.width*CGFloat(i)/8, y = size.height*CGFloat(i)/8
                    grid.move(to:CGPoint(x:x,y:0)); grid.addLine(to:CGPoint(x:x,y:size.height))
                    grid.move(to:CGPoint(x:0,y:y)); grid.addLine(to:CGPoint(x:size.width,y:y))
                }
                context.stroke(grid,with:.color(.cyan.opacity(0.10)),lineWidth:1)
                if scanning {
                    let x = CGFloat(t.truncatingRemainder(dividingBy:3)/3)*size.width
                    context.fill(Path(CGRect(x:x,y:0,width:2,height:size.height)),with:.color(.cyan.opacity(0.22)))
                }
                for link in links {
                    let a = CGPoint(x:link.reference.x*size.width,y:link.reference.y*size.height)
                    let b = CGPoint(x:a.x+(link.measured.x-link.reference.x)*size.width*12,
                                    y:a.y+(link.measured.y-link.reference.y)*size.height*12)
                    var residual = Path(); residual.move(to:a); residual.addLine(to:b)
                    context.stroke(residual,with:.color(.orange.opacity(0.75)),lineWidth:1.2)
                    context.stroke(Path(ellipseIn:CGRect(x:a.x-4,y:a.y-4,width:8,height:8)),with:.color(.cyan.opacity(0.8)),lineWidth:1)
                    context.fill(Path(ellipseIn:CGRect(x:b.x-1.6,y:b.y-1.6,width:3.2,height:3.2)),with:.color(.white))
                }
            }
        }.overlay(alignment:.bottomLeading) {
            Text(links.isEmpty ? "Waiting for matched stars…" : "\(links.count) matched stars · residuals ×12")
                .font(.system(.caption2,design:.monospaced)).foregroundStyle(.cyan.opacity(0.8)).padding(12)
        }
    }
}
