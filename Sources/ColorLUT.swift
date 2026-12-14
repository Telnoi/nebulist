import SwiftUI
import UniformTypeIdentifiers

struct ColorLUT: Codable {
    let name: String
    let size: Int
    let low: [Float]
    let high: [Float]
    let table: [Float]

    init(url: URL) throws {
        let contents = try String(contentsOf: url, encoding: .utf8)
        let invalid = ImageFileError.unsupported(LS("Expected a valid 3D .cube LUT (size 2–128)."))
        var size = 0
        var low: [Float] = [0, 0, 0], high: [Float] = [1, 1, 1]
        var table: [Float] = []
        for line in contents.split(whereSeparator: \.isNewline) {
            let tokens = line.prefix(while: { $0 != "#" }).split(whereSeparator: \.isWhitespace)
            guard let first = tokens.first, first != "TITLE" else { continue }
            if first == "LUT_3D_SIZE" {
                guard size == 0, tokens.count == 2, let n = Int(tokens[1]), (2...128).contains(n) else { throw invalid }
                size = n
            } else if first == "DOMAIN_MIN" || first == "DOMAIN_MAX" || first == "LUT_3D_INPUT_RANGE" {
                let values = tokens.dropFirst().compactMap { Float($0) }
                guard values.count == tokens.count - 1, values.allSatisfy(\.isFinite) else { throw invalid }
                if first == "LUT_3D_INPUT_RANGE" {
                    guard values.count == 2 else { throw invalid }
                    low = Array(repeating: values[0], count: 3)
                    high = Array(repeating: values[1], count: 3)
                } else {
                    guard values.count == 3 else { throw invalid }
                    if first == "DOMAIN_MIN" { low = values } else { high = values }
                }
            } else {
                let values = tokens.compactMap { Float($0) }
                guard size > 0, table.count < size * size * size * 3, tokens.count == 3,
                      values.count == 3, values.allSatisfy(\.isFinite) else { throw invalid }
                table.append(contentsOf: values)
            }
        }
        guard size > 0, table.count == size * size * size * 3,
              zip(low, high).allSatisfy({ $0 < $1 && ($1 - $0).isFinite }) else { throw invalid }
        name = url.lastPathComponent
        self.size = size
        self.low = low
        self.high = high
        self.table = table
    }

    func apply(_ image: AstroImage, amount: Double) -> AstroImage {
        guard image.channels >= 3, amount.isFinite, amount > 0, (2...128).contains(size),
              table.count == size * size * size * 3, low.count == 3, high.count == 3,
              zip(low, high).allSatisfy({ $0 < $1 && ($1 - $0).isFinite }) else { return image }
        let mix = Float(min(1, amount)), n = image.planeSize, limit = Float(size - 1)
        let sy = size * 3, sz = size * sy
        var result = image
        result.pixels.withUnsafeMutableBufferPointer { buffer in
            guard let p = buffer.baseAddress else { return }
            Par.ranges(n) { range in
                for i in range {
                    let r = p[i], g = p[n + i], b = p[2 * n + i]
                    guard r.isFinite, g.isFinite, b.isFinite else { continue }
                    func position(_ value: Float, _ channel: Int) -> Float {
                        min(limit, max(0, (value - low[channel]) / (high[channel] - low[channel]) * limit))
                    }
                    let x = position(r, 0), y = position(g, 1), z = position(b, 2)
                    let ix = min(size - 2, Int(x)), iy = min(size - 2, Int(y)), iz = min(size - 2, Int(z))
                    let dx = x - Float(ix), dy = y - Float(iy), dz = z - Float(iz)
                    // .cube stores the red index fastest.
                    let origin = 3 * ix + sy * iy + sz * iz
                    func lerp(_ a: Float, _ b: Float, _ t: Float) -> Float { a * (1 - t) + b * t }
                    for c in 0..<3 {
                        let j = origin + c, k = j + sz
                        let a = lerp(table[j], table[j + 3], dx)
                        let b = lerp(table[j + sy], table[j + sy + 3], dx)
                        let d = lerp(table[k], table[k + 3], dx)
                        let e = lerp(table[k + sy], table[k + sy + 3], dx)
                        p[c * n + i] = lerp(p[c * n + i], lerp(lerp(a, b, dy), lerp(d, e, dy), dz), mix)
                    }
                }
            }
        }
        return result
    }
}

/// Reads the library by reference. Dragged items are never copied into or moved out of their folders.
enum LUTLibrary {
    static func presets(in roots: [URL]) -> [URL] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey]
        var files: Set<URL> = []
        func add(_ url: URL) {
            guard url.pathExtension.lowercased() == "cube" else { return }
            let file = url.resolvingSymlinksInPath().standardizedFileURL
            if (try? file.resourceValues(forKeys: keys).isRegularFile) == true { files.insert(file) }
        }
        for root in Set(roots.map({ $0.resolvingSymlinksInPath().standardizedFileURL })) {
            if (try? root.resourceValues(forKeys: keys).isDirectory) == true {
                if let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                                                               options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
                    for case let file as URL in entries { add(file) }
                }
            } else {
                add(root)
            }
        }
        return files.sorted {
            let comparison = $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent)
            return comparison == .orderedSame ? $0.path < $1.path : comparison == .orderedAscending
        }
    }
}

struct ColorLUTDialog: View {
    @EnvironmentObject private var proc: Processor
    @AppStorage(LibraryHomes.lutsKey) private var folder = ""
    @AppStorage("colorLUTAddedPaths") private var addedPaths = Data()
    @State private var presets: [URL] = []
    @State private var selection: URL?
    @State private var loaded: (url: URL, lut: ColorLUT)?
    @State private var base: AstroImage?
    @State private var thumbnailBase: AstroImage?
    @State private var amount = 1.0
    @State private var loadError: String?
    @State private var libraryNotice: String?
    @State private var before: CGImage?
    @State private var after: CGImage?
    @State private var applying = false
    @State private var computing = false
    @State private var dropTargeted = false
    @State private var baseRevision = 0
    @State private var libraryRevision = 0

    private var addedURLs: [URL] {
        (try? JSONDecoder().decode([URL].self, from: addedPaths)) ?? []
    }

    var body: some View {
        ToolDialogFrame(title: LS("Color LUT"), subtitle: LS("3D .cube"),
                        before: before, after: after, computing: computing,
                        tool: .lut, applying: applying,
                        onUndo: { perform { await proc.undo(.lut) } },
                        onRedo: { perform { await proc.redo(.lut) } },
                        onReset: { amount = 1 },
                        onApply: {
                            guard let loaded, loaded.url == selection, amount > 0,
                                  (proc.full?.channels ?? 0) >= 3 else { return }
                            let strength = amount
                            perform { _ = await proc.apply(.lut(loaded.lut, strength)) }
                        }, header: AnyView(presetBrowser)) {
            EmptyView()
        } controls: {
            HStack {
                Button(LS("Add files or folders…"), action: choose)
                Button { libraryRevision += 1 } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel(LS("Refresh LUT library"))
            }
            if let selection { Text(selection.lastPathComponent).lineLimit(1).help(selection.path) }
            SliderRow(label: LS("Amount"), value: $amount, range: 0...1, format: "%.2f")
                .disabled(selection == nil)
            if let loadError { Text(loadError).font(.caption).foregroundStyle(.orange) }
            if let libraryNotice { Text(libraryNotice).font(.caption).foregroundStyle(.secondary) }
            if proc.full?.channels == 1 { Text(LS("A color LUT needs an RGB image.")).font(.caption) }
            if !addedURLs.isEmpty {
                Button(LS("Clear added presets")) {
                    addedPaths = Data()
                    libraryNotice = nil
                }
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted, perform: receive)
        .task(id: LUTLibraryKey(folder: folder, added: addedPaths, revision: libraryRevision)) {
            let roots = addedURLs + (folder.isEmpty ? [] : [URL(fileURLWithPath: folder, isDirectory: true)])
            let urls = await Task.detached { LUTLibrary.presets(in: roots) }.value
            guard !Task.isCancelled else { return }
            presets = urls
            if selection.map({ !urls.contains($0) }) ?? true { selection = urls.first }
        }
        .task(id: proc.revision) {
            let image = await proc.dialogImage()
            let previews = await Task.detached {
                (image.flatMap { Preview.render($0, display: .none) },
                 image.map { Preview.downsample($0, maxSide: 240) })
            }.value
            guard !Task.isCancelled else { return }
            base = image
            before = previews.0
            after = previews.0
            thumbnailBase = previews.1
            baseRevision += 1
        }
        .task(id: LUTSelectionKey(url: selection, refresh: libraryRevision)) {
            loaded = nil
            loadError = nil
            guard let url = selection else { return }
            let result = await Task.detached { Result { try ColorLUT(url: url) } }.value
            guard !Task.isCancelled, selection == url else { return }
            switch result {
            case .success(let lut): loaded = (url, lut)
            case .failure(let error): loadError = error.localizedDescription
            }
        }
        .task(id: LUTPreviewKey(url: loaded?.url, amount: amount, base: baseRevision, refresh: libraryRevision)) {
            guard let base, let loaded, loaded.url == selection else {
                computing = false
                after = before
                return
            }
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled else { return }
            computing = true
            let bitmap = await LUTPreviewRenderer.main.render(image: base, lut: loaded.lut, amount: amount)
            guard !Task.isCancelled else { return }
            after = bitmap ?? before
            computing = false
        }
    }

    @ViewBuilder private var presetBrowser: some View {
        if presets.isEmpty {
            Button(action: choose) {
                Label(LS("Drop .cube files or folders here, or choose them"), systemImage: "square.and.arrow.down")
                    .frame(maxWidth: .infinity, minHeight: 74)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(dropTargeted ? Color.accentColor.opacity(0.16) : Color(nsColor: .windowBackgroundColor))
        } else {
            LUTPresetStrip(presets: presets, selection: selection, image: thumbnailBase, amount: amount,
                           baseRevision: baseRevision, refresh: libraryRevision, select: { selection = $0 })
                .frame(height: 106)
                .background(dropTargeted ? Color.accentColor.opacity(0.16) : Color(nsColor: .windowBackgroundColor))
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [UTType(filenameExtension: "cube") ?? .plainText]
        panel.directoryURL = folder.isEmpty ? nil : URL(fileURLWithPath: folder, isDirectory: true)
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        Task { await add(urls) }
    }

    private func receive(_ providers: [NSItemProvider]) -> Bool {
        let files = providers.filter { $0.canLoadObject(ofClass: URL.self) }
        guard !files.isEmpty else { return false }
        Task {
            let urls = await withTaskGroup(of: URL?.self) { group in
                for provider in files {
                    group.addTask {
                        await withCheckedContinuation { reply in
                            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                                reply.resume(returning: url)
                            }
                        }
                    }
                }
                var urls: [URL] = []
                for await url in group { if let url { urls.append(url) } }
                return urls
            }
            await add(urls)
        }
        return true
    }

    private func add(_ urls: [URL]) async {
        let local = urls.filter(\.isFileURL)
        let found = await Task.detached { LUTLibrary.presets(in: local) }.value
        guard let first = found.first else {
            libraryNotice = LS("No .cube files were found in the added items.")
            return
        }
        let roots = Set(addedURLs + local.map { $0.standardizedFileURL })
        if let data = try? JSONEncoder().encode(roots.sorted(by: { $0.path < $1.path })) {
            addedPaths = data
        }
        presets = Array(Set(presets + found)).sorted {
            let comparison = $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent)
            return comparison == .orderedSame ? $0.path < $1.path : comparison == .orderedAscending
        }
        selection = first
        libraryRevision += 1
        libraryNotice = nil
    }

    private func perform(_ action: @escaping () async -> Void) {
        applying = true
        Task {
            await action()
            applying = false
        }
    }
}

private struct LUTLibraryKey: Equatable {
    let folder: String
    let added: Data
    let revision: Int
}

private struct LUTSelectionKey: Equatable {
    let url: URL?
    let refresh: Int
}

private struct LUTPreviewKey: Equatable {
    let url: URL?
    let amount: Double
    let base: Int
    let refresh: Int
}

/// Separate queues keep thumbnails from delaying the large preview.
private actor LUTPreviewRenderer {
    static let main = LUTPreviewRenderer()
    static let cards = LUTPreviewRenderer()

    func render(image: AstroImage, lut: ColorLUT, amount: Double) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        return Preview.render(lut.apply(image, amount: amount), display: .none)
    }

    func thumbnail(image: AstroImage, url: URL, amount: Double) -> CGImage? {
        guard !Task.isCancelled, let lut = try? ColorLUT(url: url) else { return nil }
        return render(image: image, lut: lut, amount: amount)
    }
}

/// A native horizontal scroll view supplies a scrollbar and an exact viewport. Cards outside that
/// viewport are spacers, so neither loading the LUT nor rendering its image starts offscreen.
private struct LUTPresetStrip: NSViewRepresentable {
    let presets: [URL]
    let selection: URL?
    let image: AstroImage?
    let amount: Double
    let baseRevision: Int
    let refresh: Int
    let select: (URL) -> Void

    static let width: CGFloat = 132
    static let spacing: CGFloat = 7
    static let inset: CGFloat = 8
    static let height: CGFloat = 87
    static var stride: CGFloat { width + spacing }

    static func visibleIndices(count: Int, viewport: CGRect) -> Range<Int> {
        guard count > 0, viewport.width > 0 else { return 0..<0 }
        let first = min(count, max(0, Int(floor((viewport.minX - inset - width) / stride)) + 1))
        let end = max(first, min(count, Int(ceil((viewport.maxX - inset) / stride))))
        return first..<end
    }

    final class Coordinator: NSObject {
        var config: LUTPresetStrip
        let host = NSHostingView(rootView: AnyView(EmptyView()))
        weak var scroll: NSScrollView?
        private var visible = 0..<0
        private var lastSelection: URL?
        private var lastPresets: [URL] = []

        init(_ config: LUTPresetStrip) { self.config = config }

        func update(_ config: LUTPresetStrip) {
            self.config = config
            guard let scroll else { return }
            let contentWidth = LUTPresetStrip.inset * 2 + CGFloat(config.presets.count) * LUTPresetStrip.stride
                - (config.presets.isEmpty ? 0 : LUTPresetStrip.spacing)
            host.setFrameSize(CGSize(width: contentWidth, height: LUTPresetStrip.height))
            let selectionChanged = lastSelection != config.selection || lastPresets != config.presets
            lastSelection = config.selection
            lastPresets = config.presets
            if selectionChanged, let selection = config.selection, let index = config.presets.firstIndex(of: selection) {
                let viewport = scroll.contentView.bounds
                let x = LUTPresetStrip.inset + CGFloat(index) * LUTPresetStrip.stride
                if x < viewport.minX || x + LUTPresetStrip.width > viewport.maxX {
                    let bounds = CGRect(x: max(0, x - LUTPresetStrip.inset), y: 0,
                                        width: viewport.width, height: viewport.height)
                    scroll.contentView.scroll(to: scroll.contentView.constrainBoundsRect(bounds).origin)
                    scroll.reflectScrolledClipView(scroll.contentView)
                }
            }
            refreshVisible(force: true)
        }

        @objc func viewportChanged(_ notification: Notification) { refreshVisible(force: false) }

        private func refreshVisible(force: Bool) {
            guard let scroll else { return }
            let range = LUTPresetStrip.visibleIndices(count: config.presets.count, viewport: scroll.contentView.bounds)
            guard force || range != visible else { return }
            visible = range
            let config = config
            host.rootView = AnyView(ZStack(alignment: .topLeading) {
                Color.clear
                ForEach(Array(range), id: \.self) { index in
                    let url = config.presets[index]
                    LUTPresetCard(url: url, selected: url == config.selection, image: config.image,
                                  amount: config.amount, baseRevision: config.baseRevision, refresh: config.refresh,
                                  select: { config.select(url) })
                        .id(url)
                        .frame(width: LUTPresetStrip.width, height: LUTPresetStrip.height)
                        .offset(x: LUTPresetStrip.inset + CGFloat(index) * LUTPresetStrip.stride)
                }
            }.frame(width: host.frame.width, height: LUTPresetStrip.height, alignment: .topLeading))
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = false
        scroll.scrollerStyle = .legacy
        scroll.autohidesScrollers = false
        scroll.horizontalScrollElasticity = .none
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.contentView.postsFrameChangedNotifications = true
        scroll.documentView = context.coordinator.host
        context.coordinator.scroll = scroll
        for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
            NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.viewportChanged),
                                                   name: name, object: scroll.contentView)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) { context.coordinator.update(self) }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }
}

private struct LUTPresetCard: View {
    let url: URL
    let selected: Bool
    let image: AstroImage?
    let amount: Double
    let baseRevision: Int
    let refresh: Int
    let select: () -> Void
    @State private var bitmap: CGImage?
    @State private var unavailable = false

    var body: some View {
        Button(action: select) {
            VStack(spacing: 3) {
                ZStack {
                    Color.black.opacity(0.85)
                    if let bitmap {
                        Image(decorative: bitmap, scale: 1).resizable().aspectRatio(contentMode: .fill)
                    } else if unavailable {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
                    } else if image != nil {
                        Image(systemName: "photo").foregroundStyle(.secondary)
                    }
                }
                .frame(width: LUTPresetStrip.width, height: 60)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(selected ? Color.accentColor : Color.white.opacity(0.15), lineWidth: selected ? 2.5 : 1))
                Text(url.deletingPathExtension().lastPathComponent)
                    .font(.caption2.weight(selected ? .bold : .regular))
                    .lineLimit(1)
                    .foregroundStyle(selected ? Color.accentColor : Color.primary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(url.path)
        .task(id: LUTPreviewKey(url: url, amount: amount, base: baseRevision, refresh: refresh)) {
            guard let image else { bitmap = nil; unavailable = false; return }
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let rendered = await LUTPreviewRenderer.cards.thumbnail(image: image, url: url, amount: amount)
            guard !Task.isCancelled else { return }
            bitmap = rendered
            unavailable = rendered == nil
        }
    }
}
