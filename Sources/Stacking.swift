import Foundation
import CoreGraphics
import Darwin

enum StackRole: String, CaseIterable, Identifiable {
    case lights = "Lights", biases = "Bias", darks = "Darks", flats = "Flats", flatDarks = "Flat darks"
    var id: Self { self }
}
enum StackBayer: String, CaseIterable, Identifiable {
    case auto = "From FITS header", mono = "Keep mono / RGB", rggb = "RGGB", bggr = "BGGR", grbg = "GRBG", gbrg = "GBRG"
    var id: Self { self }
}
enum StackRejection: String, CaseIterable, Identifiable {
    case winsor = "Winsorized sigma", mad = "Median / MAD", sigma = "Sigma", none = "None"
    var id: Self { self }
}
enum StackWeight: String, CaseIterable, Identifiable {
    case noise = "Inverse sky variance", stars = "Stellar signal and sharpness", equal = "Equal"
    var id: Self { self }
}

enum StackIntegration: String, CaseIterable {
    case native = "Native resolution", drizzle = "2× drizzle"

    var fileSuffix: String {
        switch self {
        case .native: return "_NAT"
        case .drizzle: return "_DRZ2x"
        }
    }
}

struct StackOptions {
    var bayer = StackBayer.auto
    var weight = StackWeight.noise
    var rejection = StackRejection.winsor
    var low = 3.0
    var high = 3.0
    var integration = StackIntegration.native
    var fileSuffix: String { integration.fileSuffix }
    var methodName: String { integration.rawValue }
    var drizzle: Bool {
        get { integration == .drizzle }
        set { integration = newValue ? .drizzle : .native }
    }
    var drop = 0.8
    var normalize = true
}

struct StackExposure {
    let url: URL
    let hdu: FITS.HDU
    var isTIFF: Bool { StackFile.isTIFF(url) }
    var values: [String: String] { hdu.kv }
    var filter: String { values["FILTER"] ?? "" }
    var pattern: String { (values["BAYERPAT"] ?? "").uppercased().trimmingCharacters(in: .whitespaces) }
    var sensor: String {
        [String(hdu.width), String(hdu.height), String(hdu.channels), pattern]
            .joined(separator: "|")
    }
    func matches(_ other: Self, exposure: Bool = false, filter: Bool = false) -> Bool {
        guard hdu.width == other.hdu.width, hdu.height == other.hdu.height,
              hdu.channels == other.hdu.channels else { return false }
        let keys = ["INSTRUME","GAIN","OFFSET","XBINNING","YBINNING"] + (filter ? ["FILTER"] : [])
        guard keys.allSatisfy({ values[$0] == nil || other.values[$0] == nil || values[$0] == other.values[$0] }) else { return false }
        if let a = Double(values["CCD-TEMP"] ?? ""), let b = Double(other.values["CCD-TEMP"] ?? ""), exposure, abs(a-b) > 3 { return false }
        guard exposure, let a = hdu.exposure, let b = other.hdu.exposure else { return true }
        return abs(a-b) <= max(0.001, abs(a)*0.01)
    }
    func read() throws -> AstroImage {
        if isTIFF { return try TIFF.readStack(url) }
        return try FITS.read(url, hdu: hdu.index, normalize: false)
    }
}

enum StackPhase: String {
    case preparing = "Preparing frames"
    case registering = "Star registration"
    case live = "Live integration"
    case integrating = "Integrating stack"
    case saving = "Saving stack and maps"
    case finished = "Final stack"
}

struct StackLink {
    let reference: CGPoint
    let measured: CGPoint
}

struct DrizzleProgress {
    let active: CGRect?
    let previous: CGRect?
    let completed: Int
    let total: Int
}

struct StackStatus {
    var progress: Double
    var message: String
    var phase: StackPhase? = nil
    var links: [StackLink]? = nil
    var preview: StackPreview? = nil
    var frames: StackFrameStats? = nil
    var drizzle: DrizzleProgress? = nil
}
struct StackFrameStats {
    enum Reason: String, CaseIterable {
        case stars = "Too few stars"
        case alignment = "Alignment failed"
        case dataset = "Too few usable frames in dataset"
    }

    struct Exclusion {
        let file: String
        let reason: Reason
    }

    var total: Int
    var integrated = 0
    var excluded: [Exclusion] = []

    mutating func exclude(_ frame: StackExposure, _ reason: Reason) {
        excluded.append(Exclusion(file: frame.url.lastPathComponent, reason: reason))
    }
}
struct StackPreview: Identifiable {
    let id = UUID()
    let image: AstroImage
    let frames: Int
}

struct StackProduct: Identifiable {
    let stack: URL
    let low: URL
    let high: URL
    let coverage: URL
    let weight: URL
    var id: URL { stack }
}

private final class StackMapped {
    let raw: UnsafeMutableRawPointer
    let length: Int
    var pixels: UnsafePointer<Float> { UnsafePointer(raw.assumingMemoryBound(to: Float.self)) }

    init(_ url: URL, length: Int) throws {
        self.length = length
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw ImageFileError.io("Cannot open stacking intermediate.") }
        defer { close(fd) }
        guard let mapped = mmap(nil, length, PROT_READ, MAP_PRIVATE, fd, 0), mapped != MAP_FAILED else {
            throw ImageFileError.io("Cannot map stacking intermediate.")
        }
        raw = mapped
    }
    deinit { munmap(raw, length) }
}

enum StackEngine {
    static var affineExperiment = false
    typealias Status = (StackStatus) -> Void
    static let identity = Affine(c:(0,1,0),d:(0,0,1))

    static func savedStackSuffix(_ url: URL) -> String? {
        guard ["fit", "fits", "fts", "fz"].contains(url.pathExtension.lowercased()) else { return nil }
        let name = url.deletingPathExtension().lastPathComponent.lowercased()
        if name.hasSuffix("-stack_mm_sr") { return "_MM_SR" }
        if name.hasSuffix("-stack_mm") { return "_MM" }
        if let method = StackIntegration.allCases.first(where: { name.hasSuffix("-stack" + $0.fileSuffix.lowercased()) }) {
            return method.fileSuffix
        }
        if name.hasSuffix("-stack_drizzle 2x") { return StackIntegration.drizzle.fileSuffix }
        if name.hasSuffix("-stack_imagemm") { return "_MM" }
        guard name.hasSuffix("-stack"),
              let cards = (try? FITS.hdus(url))?.first(where: { $0.isImage })?.cards else { return nil }
        let history = cards.filter { $0.hasPrefix("HISTORY ") }
            .map { $0.dropFirst(8).trimmingCharacters(in: .whitespaces).lowercased() }
        if history.contains(where: { $0.hasPrefix("seti astro mfdeconv") || $0.hasPrefix("imagemm ") }) {
            return "_MM"
        }
        if history.contains(where: { $0.hasPrefix("2x drizzle") || $0.hasPrefix("2x cfa drizzle") }) {
            return StackIntegration.drizzle.fileSuffix
        }
        return history.contains("native sampling") ? StackIntegration.native.fileSuffix : nil
    }

    static func scan(_ folder: URL, includeTIFF: Bool = false) throws -> [StackExposure] {
        let list = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey],
                                                               options: [.skipsHiddenFiles])
        return try list.filter { (["fit","fits","fts","fz"].contains($0.pathExtension.lowercased()) ||
            (includeTIFF && StackFile.isTIFF($0))) &&
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }.map(exposure)
    }

    static func exposure(_ url: URL) throws -> StackExposure {
        if StackFile.isTIFF(url) {
            guard let info = TIFF.info(url) else {
                throw ImageFileError.io("Cannot read \(url.lastPathComponent).")
            }
            let hdu = FITS.HDU(index: 0, cards: [], kv: [:], dataOffset: 0, width: info.width,
                               height: info.height, channels: info.planes, bitpix: 0)
            return StackExposure(url: url, hdu: hdu)
        }
        guard let hdu = try FITS.hdus(url).first(where: { $0.isImage }), [1,3].contains(hdu.channels) else {
            throw ImageFileError.unsupported("Expected mono, Bayer or RGB FITS: \(url.lastPathComponent)")
        }
        return StackExposure(url: url, hdu: hdu)
    }

    static func scanLights(_ folder: URL) throws -> [StackExposure] {
        try scan(folder, includeTIFF: true).filter { frame in
            let role = (frame.values["IMAGETYP"] ?? "").lowercased()
            return !["bias", "dark", "flat"].contains { role.contains($0) }
        }
    }

    static func hasMixedFormats(_ frames: [StackExposure]) -> Bool {
        guard let first = frames.first else { return false }
        return frames.contains { $0.isTIFF != first.isTIFF }
    }

    private struct Dataset: Hashable {
        let channels: Int
        let filter: String
        let object: String
    }

    private static func datasets(_ lights: [StackExposure], _ options: StackOptions) -> [[StackExposure]] {
        func channels(_ frame: StackExposure) -> Int {
            pattern(frame, options).isEmpty ? frame.hdu.channels : 3
        }
        var groups: [Dataset: [StackExposure]] = [:]
        var order = [Dataset]()
        for frame in lights {
            let count = channels(frame)
            let key = Dataset(channels: count, filter: frame.filter, object: frame.values["OBJECT"] ?? "")
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(frame)
        }
        return order.compactMap { groups[$0] }
    }

    static func space(_ lights: [StackExposure], _ options: StackOptions, reference: StackExposure? = nil) -> (scratch: Int64, results: Int64) {
        let groups = datasets(lights, options)
        let factor: Int64 = options.drizzle ? 4 : 1
        var scratch: Int64 = 0, results: Int64 = 0
        for group in groups {
            guard let f = group.first else { continue }
            let channels: Int64 = f.hdu.channels == 3 || (!pattern(f, options).isEmpty) ? 3 : 1
            let plane = (reference.map { Int64($0.hdu.fullWidth) * Int64($0.hdu.fullHeight) }
                ?? group.map { Int64($0.hdu.fullWidth) * Int64($0.hdu.fullHeight) }.max() ?? 0) * factor
            let samples = options.drizzle ? group.reduce(Int64(0)) {
                $0 + Int64($1.hdu.fullWidth) * Int64($1.hdu.fullHeight) * Int64($1.hdu.channels)
            } : plane * Int64(group.count) * channels
            let frameBytes = samples * 4
            let outputBytes = plane * channels * 4
            scratch = max(scratch, frameBytes)
            results += outputBytes*5 + 32768
        }
        return (scratch, results)
    }

    static func pattern(_ frame: StackExposure, _ options: StackOptions) -> String {
        guard frame.hdu.channels == 1, !frame.isTIFF else { return "" }
        switch options.bayer {
        case .auto: return frame.pattern
        case .mono: return ""
        default: return options.bayer.rawValue
        }
    }

    private static func sameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.resolvingSymlinksInPath().standardizedFileURL == rhs.resolvingSymlinksInPath().standardizedFileURL
    }

    static func median(_ values: [Float]) -> Float {
        let a = values.sorted()
        return a.isEmpty ? 0 : (a[(a.count-1)/2] + a[a.count/2])*0.5
    }

    private static func master(_ frames: [StackExposure], offsets: [Float]? = nil, flat: Bool = false, mosaic: Bool = false) throws -> [Float]? {
        guard !frames.isEmpty else { return nil }
        var sum = [Float]()
        for frame in frames {
            try Task.checkCancellation()
            var image = try frame.read()
            if let offsets {
                for i in image.pixels.indices { image.pixels[i] -= offsets[i] }
            }
            if flat {
                let groups = mosaic ? 4 : image.channels
                for c in 0..<groups {
                    let step = max(1, image.planeSize/16000)
                    let sample: [Float]
                    if mosaic {
                        let ny = image.height/2, nx = image.width/2
                        sample = Swift.stride(from:0,to:ny*nx,by:max(1,step/4)).map {
                            image.pixels[(2*($0/nx)+c/2)*image.width+2*($0%nx)+c%2]
                        }
                    } else {
                        let start = c*image.planeSize
                        sample = Swift.stride(from:start,to:start+image.planeSize,by:step).map { image.pixels[$0] }
                    }
                    let level = median(sample.filter(\.isFinite))
                    guard level > 0 else { throw ImageFileError.unsupported("Flat has no positive signal: \(frame.url.lastPathComponent)") }
                    if mosaic {
                        for y in Swift.stride(from:c/2,to:image.height,by:2) {
                            for x in Swift.stride(from:c%2,to:image.width,by:2) { image.pixels[y*image.width+x] /= level }
                        }
                    } else {
                        let start = c*image.planeSize
                        for i in start..<start+image.planeSize { image.pixels[i] /= level }
                    }
                }
            }
            if sum.isEmpty { sum = image.pixels }
            else { for i in sum.indices { sum[i] += image.pixels[i] } }
        }
        let count = Float(frames.count)
        if count > 1 { for i in sum.indices { sum[i] /= count } }
        return sum
    }

    struct Calibration {
        let pedestal: [Float]?
        let flat: [Float]?
    }

    static func calibration(_ light: StackExposure, _ frames: [StackRole:[StackExposure]], _ options: StackOptions) throws -> Calibration {
        if light.isTIFF { return Calibration(pedestal: nil, flat: nil) }
        let bias = try master((frames[.biases] ?? []).filter { light.matches($0) })
        let darks = (frames[.darks] ?? []).filter { light.matches($0, exposure: true) }
        if !(frames[.darks] ?? []).isEmpty && darks.isEmpty {
            throw ImageFileError.unsupported("No dark matches \(light.url.lastPathComponent) (sensor, gain, exposure and temperature).")
        }
        let pedestal = try master(darks) ?? bias
        let flats = (frames[.flats] ?? []).filter { light.matches($0, filter: true) }
        if !(frames[.flats] ?? []).isEmpty && flats.isEmpty {
            throw ImageFileError.unsupported("No flat matches \(light.url.lastPathComponent) (sensor, gain and filter).")
        }
        let flat = try flats.first.flatMap { first -> [Float]? in
            guard flats.allSatisfy({ first.matches($0, exposure: true) }) else {
                throw ImageFileError.unsupported("Flats for one filter have mixed exposures. Use a matched flat set.")
            }
            let matching = (frames[.flatDarks] ?? []).filter { first.matches($0, exposure:true) }
            if !(frames[.flatDarks] ?? []).isEmpty && matching.isEmpty {
                throw ImageFileError.unsupported("No flat dark matches the selected flats.")
            }
            return try master(flats, offsets: try master(matching) ?? bias, flat:true, mosaic:!pattern(light,options).isEmpty)
        }
        return Calibration(pedestal: pedestal, flat: flat)
    }

    struct BayerLayout {
        private let colors: [Int]
        private let xParity: Int
        private let yParity: Int

        init(pattern: String, xOffset: Int, yOffset: Int, flipped: Bool, height: Int) {
            colors = pattern.map { $0 == "R" ? 0 : ($0 == "G" ? 1 : 2) }
            xParity = xOffset & 1
            yParity = (yOffset & 1) ^ (flipped ? (height - 1) & 1 : 0)
        }

        func color(_ x: Int, _ y: Int) -> Int {
            colors[(((y & 1) ^ yParity) * 2) + ((x & 1) ^ xParity)]
        }
    }

    private static func bayerLayout(_ frame: StackExposure, _ options: StackOptions, height: Int) throws -> BayerLayout? {
        let p = pattern(frame, options)
        guard !p.isEmpty else { return nil }
        guard ["RGGB","BGGR","GRBG","GBRG"].contains(p) else {
            throw ImageFileError.unsupported("Unsupported Bayer pattern \(p). Choose the camera pattern explicitly.")
        }
        return BayerLayout(pattern: p, xOffset: Int(frame.values["XBAYROFF"] ?? "") ?? 0,
                           yOffset: Int(frame.values["YBAYROFF"] ?? "") ?? 0,
                           flipped: !(frame.values["ROWORDER"] ?? "").uppercased().contains("TOP"), height: height)
    }

    private static func calibrate(_ frame: StackExposure, _ cal: Calibration) throws -> AstroImage {
        var img = try frame.read()
        let unit: Float = frame.hdu.bitpix > 0 ? Float(pow(2.0,Double(frame.hdu.bitpix))-1) : 1
        for i in img.pixels.indices {
            let gain = cal.flat?[i] ?? 1
            img.pixels[i] = gain > 0.05 ? (img.pixels[i] - (cal.pedestal?[i] ?? 0)) / (gain * unit) : .nan
        }
        return img
    }

    static func prepare(_ frame: StackExposure, _ cal: Calibration, _ options: StackOptions) throws -> AstroImage {
        let img = try calibrate(frame, cal)
        guard let layout = try bayerLayout(frame, options, height: img.height) else { return img }
        return debayer(img, layout: layout)
    }

    static func debayer(_ img: AstroImage, pattern: String, xOffset: Int, yOffset: Int, flipped: Bool) -> AstroImage {
        debayer(img, layout: BayerLayout(pattern: pattern, xOffset: xOffset, yOffset: yOffset,
                                       flipped: flipped, height: img.height))
    }

    private static func debayer(_ img: AstroImage, layout: BayerLayout) -> AstroImage {
        var output = AstroImage(width: img.width, height: img.height, channels: 3)
        output.header = img.header.filter { !["BAYERPAT","XBAYROFF","YBAYROFF"].contains(keyword($0)) }
        output.pixels.withUnsafeMutableBufferPointer { buf in
            guard let dst = buf.baseAddress else { return }
            Par.rows(img.height) { rows in
                for y in rows { for x in 0..<img.width {
                    let index = y*img.width+x, native = layout.color(x,y)
                    for c in 0..<3 {
                        if c == native { dst[c*img.planeSize+index] = img.pixels[index]; continue }
                        var sum: Float = 0, count: Float = 0
                        for yy in max(0,y-1)...min(img.height-1,y+1) {
                            for xx in max(0,x-1)...min(img.width-1,x+1) where layout.color(xx,yy) == c {
                                let v = img.pixels[yy*img.width+xx]
                                if v.isFinite { sum += v; count += 1 }
                            }
                        }
                        dst[c*img.planeSize+index] = count > 0 ? sum/count : .nan
                    }
                } }
            }
        }
        return output
    }

    static func keyword(_ card: String) -> String { String(card.prefix(8)).trimmingCharacters(in: .whitespaces) }

    struct Analysis {
        var stars: [DetectedStar]
        var background: [Float]
        var noise: Float
        var sharpness: Float
    }

    static func analyze(_ image: AstroImage) -> Analysis {
        let p = Preview.downsample(image, maxSide: 1400)
        let l = StarAlign.luminance(p).map { $0.isFinite ? $0 : 0 }
        let stars = PlateSolver.detect(l,width:p.width,height:p.height,maxStars:180,sigmas:8)
        let sx = Double(image.width)/Double(p.width), sy = Double(image.height)/Double(p.height)
        let coords = stars.map { DetectedStar(x:($0.x+0.5)*sx-0.5,y:($0.y+0.5)*sy-0.5,flux:$0.flux) }
        var bg = [Float](), noise = [Float]()
        for c in 0..<image.channels {
            let start = c*image.planeSize, stride = max(1,image.planeSize/18000)
            let sample = Swift.stride(from:start,to:start+image.planeSize,by:stride).map { image.pixels[$0] }.filter(\.isFinite)
            let m = median(sample)
            bg.append(m)
            noise.append(max(1e-8,1.4826*median(sample.map { abs($0-m) })))
        }
        let widths = stars.prefix(45).compactMap { s -> Float? in
            let x = Int(s.x.rounded()), y = Int(s.y.rounded())
            guard x >= 4, y >= 4, x < p.width-4, y < p.height-4 else { return nil }
            let floor = median((-4...4).flatMap { dy in [-4,4].map { dx in l[(y+dy)*p.width+x+dx] } })
            var sum: Float = 0, r2: Float = 0
            for dy in -3...3 { for dx in -3...3 {
                let v = max(0,l[(y+dy)*p.width+x+dx]-floor)
                sum += v
                r2 += Float(dx*dx+dy*dy)*v
            } }
            return sum > 0 ? sqrt(r2/sum) : nil
        }
        return Analysis(stars:coords,background:bg,noise:median(noise),sharpness:max(0.5,median(widths)))
    }

    struct SubQuality {
        let fwhm: Float
        let eccentricity: Float
        let stars: Int

        // Geometric mean width penalized by the minor-to-major axis ratio.
        var rank: Float { fwhm / sqrt(max(0.05, 1 - eccentricity * eccentricity)) }
    }

    static func subScores(_ quality: [URL:SubQuality]) -> [URL:Int] {
        let ranks = quality.mapValues(\.rank)
        guard let best = ranks.values.min(), best > 0 else { return [:] }
        return ranks.mapValues { max(1, min(100, Int((100 * best / $0).rounded()))) }
    }

    static func belowQuality(_ scores: [URL:Int], minimum: Int) -> Set<URL> {
        Set(scores.compactMap { $0.value < minimum ? $0.key : nil })
    }

    private static func calibrationKey(_ frame: StackExposure) -> [String] {
        [frame.sensor, String(frame.isTIFF), frame.filter]
            + ["INSTRUME", "GAIN", "OFFSET", "XBINNING", "YBINNING", "EXPTIME", "CCD-TEMP"]
                .map { frame.values[$0] ?? "" }
    }

    static func inspectSubs(_ lights: [StackExposure], folders: [StackRole:URL], options: StackOptions,
                            progress: (URL, SubQuality?) -> Void) throws {
        let calibrationFrames = lights.first?.isTIFF == true ? [:] :
            try folders.filter { $0.key != .lights }.mapValues { try scan($0) }
        var previousKey: [String]?
        var masters: Calibration?
        for frame in lights {
            try Task.checkCancellation()
            do {
                let key = calibrationKey(frame)
                if previousKey != key || masters == nil {
                    masters = try calibration(frame, calibrationFrames, options)
                    previousKey = key
                }
                if let masters {
                    let image = try prepare(frame, masters, options)
                    progress(frame.url, subQuality(image))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                progress(frame.url,nil)
            }
        }
    }

    static func subQuality(_ image: AstroImage) -> SubQuality? {
        let detected = analyze(image).stars
        let signal = StarAlign.luminance(image)
        let w = image.width, h = image.height
        var widths = [Float](), shapes = [Float]()
        for star in detected.prefix(120) {
            let x = Int(star.x.rounded()), y = Int(star.y.rounded())
            let r = 9
            guard x >= r, y >= r, x + r < w, y + r < h else { continue }
            let top = (y-r)*w+x, bottom = (y+r)*w+x
            var border: [Float] = []
            for i in -r...r {
                let row = (y+i)*w+x
                border.append(contentsOf:[signal[top+i],signal[bottom+i],signal[row-r],signal[row+r]])
            }
            border.removeAll { !$0.isFinite }
            let bg = median(border)
            let noise: Float = 1.4826 * median(border.map { abs($0 - bg) })
            var peak = bg
            for dy in -2...2 {
                let row = (y+dy)*w+x
                for dx in -2...2 { peak = max(peak,signal[row+dx]) }
            }
            let amplitude = peak - bg
            guard amplitude.isFinite, amplitude > max(8 * noise, 1e-8) else { continue }
            let threshold: Float = max(3 * noise, amplitude * 0.08)
            var mass: Float = 0, sx: Float = 0, sy: Float = 0, xx: Float = 0, yy: Float = 0, xy: Float = 0
            for dy in (-r+1)..<r {
                for dx in (-r+1)..<r {
                    let v = signal[(y+dy)*w+x+dx] - bg
                    guard v.isFinite, v >= threshold else { continue }
                    let a = Float(dx), b = Float(dy)
                    mass += v; sx += a*v; sy += b*v
                    xx += a*a*v; yy += b*b*v; xy += a*b*v
                }
            }
            guard mass > 0 else { continue }
            let cx = sx/mass, cy = sy/mass
            let a = xx/mass-cx*cx, b = yy/mass-cy*cy, cross = xy/mass-cx*cy
            let delta = hypot(a-b,2*cross)
            let major = (a+b+delta)*0.5, minor = (a+b-delta)*0.5
            guard minor > 0.1, major < 24, abs(cx) < 3, abs(cy) < 3 else { continue }
            // Correct the second moment for truncation at 8% of a Gaussian peak.
            let fraction = threshold / amplitude
            let tail = fraction * log(fraction) / (1 - fraction)
            let correction: Float = 1 + tail
            guard correction.isFinite, correction > 0.1 else { continue }
            widths.append(2.35482 * sqrt(sqrt(major*minor)/correction))
            shapes.append(sqrt(max(0,1-minor/major)))
        }
        guard widths.count >= 5 else { return nil }
        return SubQuality(fwhm:median(widths),eccentricity:median(shapes),stars:widths.count)
    }

    private struct RegistrationReference {
        let analysis: Analysis
        let width: Int
        let height: Int
        let index: StarAlign.TriangleIndex
        let coordinates: [UInt64]

        init(_ analysis: Analysis, width: Int, height: Int) {
            self.analysis = analysis
            self.width = width
            self.height = height
            // Stacking detects at most 180 stars, so both forward searches use the same target list.
            index = StarAlign.TriangleIndex(analysis.stars, limit: 450)
            coordinates = analysis.stars.flatMap { [$0.x.bitPattern, $0.y.bitPattern] }
        }
    }

    private struct AlignmentKey: Hashable {
        let source: [UInt64]
        let reference: [UInt64]
        let width: Int
        let height: Int
        let sourceWidth: Int
        let sourceHeight: Int
        let allowMirror: Bool
    }

    private final class AlignmentCache: @unchecked Sendable {
        typealias Match = (Affine, [(Int, Int)])
        private let lock = NSLock()
        private var entries: [AlignmentKey: Match] = [:]

        func lookup(_ key: AlignmentKey) -> Match? {
            lock.lock()
            defer { lock.unlock() }
            return entries[key]
        }

        func insert(_ match: Match, for key: AlignmentKey) {
            lock.lock()
            defer { lock.unlock() }
            if entries.count >= 4096 { entries.removeAll(keepingCapacity: true) }
            entries[key] = match
        }
    }

    private static let alignmentCache = AlignmentCache()

    private struct PreparedLight {
        let calibrated: AstroImage
        let image: AstroImage
        let bayer: BayerLayout?
        let measured: Analysis
        let match: AlignmentCache.Match?
    }

    private static func prepareLight(_ frame: StackExposure, calibration: Calibration, options: StackOptions,
                                     master: Analysis?, reference: RegistrationReference?, allowMirror: Bool) throws -> PreparedLight {
        let calibrated = try calibrate(frame, calibration)
        let bayer = try bayerLayout(frame, options, height: calibrated.height)
        let image = bayer.map { debayer(calibrated, layout: $0) } ?? calibrated
        guard image.channels == (pattern(frame, options).isEmpty ? frame.hdu.channels : 3) else {
            throw ImageFileError.unsupported("Unexpected channel layout in \(frame.url.lastPathComponent).")
        }
        let measured = master ?? analyze(image)
        var match: AlignmentCache.Match?
        if master == nil, let reference, measured.stars.count >= 8 {
            // Key on exact ordered centroids and geometry. Edits to inputs or calibration that
            // change detection cannot reuse a stale alignment; flux and weights are recomputed.
            let key = AlignmentKey(source: measured.stars.flatMap { [$0.x.bitPattern, $0.y.bitPattern] },
                                   reference: reference.coordinates, width: reference.width, height: reference.height,
                                   sourceWidth: image.width, sourceHeight: image.height, allowMirror: allowMirror)
            match = alignmentCache.lookup(key)
            if match == nil {
                match = register(measured, reference.analysis, width: reference.width, height: reference.height,
                                 sourceWidth: image.width, sourceHeight: image.height, allowMirror: allowMirror,
                                 referenceIndex: reference.index)
                if let match { alignmentCache.insert(match, for: key) }
            }
        }
        return PreparedLight(calibrated: calibrated, image: image, bayer: bayer, measured: measured, match: match)
    }

    static func register(_ current: Analysis, _ reference: Analysis, width: Int, height: Int,
                         sourceWidth: Int, sourceHeight: Int, allowMirror: Bool,
                         referenceIndex: StarAlign.TriangleIndex? = nil) -> (Affine, [(Int,Int)])? {
        let src = current.stars.map { Pt(x:$0.x,y:$0.y) }
        func verified(_ candidates: [(Affine, Int)]) -> (Affine, [(Int, Int)])? {
            for (candidate, _) in candidates {
                guard candidate.det.isFinite, abs(candidate.det) > 1e-8,
                      allowMirror || candidate.det > 0 else { continue }
                let pairs = PlateSolver.matches(candidate, catalog: src, image: reference.stars,
                                                tolerance: 2.5, width: width, height: height)
                guard pairs.count >= 8 else { continue }
                let residual = pairs.map { a, b -> Float in
                    let p = candidate.apply(src[a]), q = reference.stars[b]
                    return Float(hypot(p.x-q.x, p.y-q.y))
                }
                if median(residual) < 1.8 { return (candidate, pairs) }
            }
            return nil
        }
        if let match = verified(StarAlign.register(current.stars, reference.stars, bWidth: width, bHeight: height,
                                                   targetIndex: referenceIndex, recordDiagnostics: false)) {
            return match
        }
        if let match = verified(StarAlign.register(reference.stars, current.stars, bWidth: sourceWidth, bHeight: sourceHeight,
                                                   recordDiagnostics: false)
            .map { ($0.0.inverted, $0.1) }) { return match }
        return verified(StarAlign.registerWide(current.stars, reference.stars, aWidth: sourceWidth,
                                               aHeight: sourceHeight, bWidth: width, bHeight: height,
                                               targetIndex: referenceIndex, recordDiagnostics: false))
    }

    private static func resample(_ image: AstroImage, _ transform: Affine, scale: [Float], background: [Float],
                             reference: [Float], width: Int, height: Int) -> [Float] {
        let w = image.width, h = image.height, ch = image.channels
        let inverse = transform.inverted
        let plane = width * height
        var result = [Float](repeating:.nan,count:plane*ch)
        result.withUnsafeMutableBufferPointer { buf in
            guard let out = buf.baseAddress else { return }
            Par.rows(height) { rows in
                for y in rows { for x in 0..<width {
                    let p = inverse.apply(Pt(x:Double(x),y:Double(y)))
                    guard p.x >= -1e-8, p.y >= -1e-8, p.x <= Double(w-1)+1e-8, p.y <= Double(h-1)+1e-8 else { continue }
                    let q = Pt(x:min(Double(w-1),max(0,p.x)),y:min(Double(h-1),max(0,p.y)))
                    for c in 0..<ch {
                        if let v = StarAlign.sample(image,c,q) {
                            out[c*plane+y*width+x] = (v-background[c])*scale[c]+reference[c]
                        }
                    }
                } }
            }
        }
        return result
    }

    struct Sample {
        let value: Float
        let weight: Float
    }
    private static func medianPairSum(_ values: inout [Float]) -> Float {
        let middle = values.count / 2
        let upper = Quantile.select(&values, index: middle)
        guard values.count.isMultiple(of: 2) else { return upper + upper }

        // Quickselect partitions the lower half, so its maximum is the other middle value.
        var lower = values[0]
        for i in 1..<middle { lower = max(lower, values[i]) }
        return lower + upper
    }

    static func reduce(_ samples: [Sample], _ options: StackOptions, workspace: inout [Float])
        -> (value: Float, low: Float, high: Float, coverage: Float, weight: Float) {
        guard !samples.isEmpty else { return (0,0,0,0,0) }
        var lo = -Float.infinity, hi = Float.infinity
        if samples.count >= 5, options.rejection != .none {
            workspace.removeAll(keepingCapacity:true)
            for s in samples { workspace.append(s.value) }
            let mid = medianPairSum(&workspace)*0.5
            var center = mid, spread: Float = 0
            if options.rejection != .sigma {
                for i in workspace.indices { workspace[i] = abs(workspace[i]-mid) }
                spread = 1.4826 * medianPairSum(&workspace)*0.5
            }
            if options.rejection == .sigma || (options.rejection == .winsor && spread > 0) {
                for _ in 0..<(options.rejection == .sigma ? 1 : 4) {
                    var sum: Double = 0, variance: Double = 0
                    let a = center-1.5*spread, b = center+1.5*spread
                    for sample in samples {
                        let x = Double(options.rejection == .sigma ? sample.value : max(a,min(b,sample.value)))
                        sum += x
                        variance += x*x
                    }
                    let n = Double(samples.count), mean = sum/n
                    center = Float(mean)
                    spread = Float(sqrt(max(0,(variance - sum*mean)/(n-1)))) * (options.rejection == .sigma ? 1 : 1.134)
                }
            }
            let floor = max(1e-10,abs(center)*1e-6)
            lo = center-Float(options.low)*max(floor,spread)
            hi = center+Float(options.high)*max(floor,spread)
        }
        var sum: Double = 0, weight: Double = 0, low: Float = 0, high: Float = 0, accepted: Float = 0
        for s in samples {
            if s.value < lo { low += 1 }
            else if s.value > hi { high += 1 }
            else { sum += Double(s.value)*Double(s.weight); weight += Double(s.weight); accepted += 1 }
        }
        if weight <= 0, let nearest = samples.min(by: { abs($0.value-(lo+hi)*0.5) < abs($1.value-(lo+hi)*0.5) }) {
            return (nearest.value,0,0,1,nearest.weight)
        }
        return (Float(sum/weight),low,high,accepted,Float(weight))
    }

    struct DrizzleFrame {
        let width: Int
        let height: Int
        let transform: Affine
        let scale: [Float]
        let background: [Float]
        let reference: [Float]
        var bayer: BayerLayout? = nil
    }

    struct Registered {
        let file: URL
        let weight: Float
        let exposure: Double
        var drizzle: DrizzleFrame? = nil
    }

    struct DrizzleTile {
        let x: Int
        let y: Int
        let width: Int
        let height: Int

        var plane: Int { width*height }
    }

    private static func clippedArea(_ vertices: [Pt], x: Double, y: Double,
                                    scratch: inout [Pt], clipped: inout [Pt]) -> Double {
        scratch.removeAll(keepingCapacity: true)
        scratch.append(contentsOf: vertices)
        for edge in 0..<4 {
            guard var previous = scratch.last else { return 0 }
            let horizontal = edge < 2
            let bound = (horizontal ? x : y) + (edge % 2 == 0 ? -0.5 : 0.5)
            let sign = edge % 2 == 0 ? 1.0 : -1.0
            clipped.removeAll(keepingCapacity: true)
            var previousDistance = sign * ((horizontal ? previous.x : previous.y) - bound)
            for vertex in scratch {
                let distance = sign * ((horizontal ? vertex.x : vertex.y) - bound)
                if (previousDistance < 0) != (distance < 0) {
                    let t = previousDistance / (previousDistance - distance)
                    clipped.append(Pt(x: previous.x + t * (vertex.x - previous.x),
                                      y: previous.y + t * (vertex.y - previous.y)))
                }
                if distance >= 0 { clipped.append(vertex) }
                previousDistance = distance
                previous = vertex
            }
            swap(&scratch, &clipped)
        }
        guard scratch.count >= 3, var previous = scratch.last else { return 0 }
        var twiceArea = 0.0
        for vertex in scratch {
            twiceArea += previous.x * vertex.y - previous.y * vertex.x
            previous = vertex
        }
        return abs(twiceArea) * 0.5
    }

    /// The original forward drop integration, restricted to an output rectangle. Source pixels
    /// retain their original row-major order so overlapping drops accumulate identically.
    static func depositDrizzle(_ source: UnsafePointer<Float>, _ frame: DrizzleFrame,
                               channels: Int, drop: Double, tile: DrizzleTile, separateSupport: Bool = false,
                               into result: UnsafeMutablePointer<Float>) {
        let w = frame.width, h = frame.height, n = w*h
        let plane = tile.plane, radius = max(0.01,drop*sqrt(abs(frame.transform.det)))
        let maxX = tile.x+tile.width-1, maxY = tile.y+tile.height-1
        let t = frame.transform
        let exact = affineExperiment
        let u = Pt(x: drop*t.c.1, y: drop*t.d.1), v = Pt(x: drop*t.c.2, y: drop*t.d.2)
        let rx = exact ? abs(u.x) + abs(v.x) : radius
        let ry = exact ? abs(u.y) + abs(v.y) : radius
        let vertices = [Pt(x:-u.x-v.x,y:-u.y-v.y), Pt(x:u.x-v.x,y:u.y-v.y),
                        Pt(x:u.x+v.x,y:u.y+v.y), Pt(x:-u.x+v.x,y:-u.y+v.y)]
        var scratch = [Pt](), clipped = [Pt]()
        scratch.reserveCapacity(8)
        clipped.reserveCapacity(8)
        let inverse = frame.transform.inverted
        // Expand by a full drop and half an output pixel before inverse-projecting the corners.
        var left = Double.infinity, right = -Double.infinity, top = Double.infinity, bottom = -Double.infinity
        for y in [Double(tile.y)-0.5-ry,Double(maxY)+0.5+ry] {
            for x in [Double(tile.x)-0.5-rx,Double(maxX)+0.5+rx] {
                let p = inverse.apply(Pt(x:(x+0.5)*0.5-0.5,y:(y+0.5)*0.5-0.5))
                left = min(left,p.x); right = max(right,p.x)
                top = min(top,p.y); bottom = max(bottom,p.y)
            }
        }
        let startX = max(0,Int(floor(left))-1), endX = min(w-1,Int(ceil(right))+1)
        let startY = max(0,Int(floor(top))-1), endY = min(h-1,Int(ceil(bottom))+1)
        let supportPlanes = separateSupport ? channels : 1
        let count = plane * (channels + supportPlanes)
        result.update(repeating:0,count:count)
        if startX <= endX, startY <= endY {
            for y in startY...endY { for x in startX...endX {
                let i = y*w+x
                let nativeColor = frame.bayer?.color(x, y)
                if nativeColor != nil {
                    guard source[i].isFinite else { continue }
                } else {
                    guard (0..<channels).allSatisfy({ source[$0*n+i].isFinite }) else { continue }
                }
                let p = frame.transform.apply(Pt(x:Double(x),y:Double(y)))
                let cx = (p.x+0.5)*2-0.5, cy = (p.y+0.5)*2-0.5
                let x0 = max(tile.x,Int(floor(cx-rx+0.5))), x1 = min(maxX,Int(floor(cx+rx+0.5)))
                let y0 = max(tile.y,Int(floor(cy-ry+0.5))), y1 = min(maxY,Int(floor(cy+ry+0.5)))
                guard x0 <= x1, y0 <= y1 else { continue }
                let valueBase: UnsafeMutablePointer<Float>
                let supportBase: UnsafeMutablePointer<Float>
                let cfaValue: Float
                if let c = nativeColor {
                    valueBase = result + c * plane
                    supportBase = result + (channels + c) * plane
                    cfaValue = (source[i] - frame.background[c]) * frame.scale[c] + frame.reference[c]
                } else {
                    valueBase = result
                    supportBase = result + channels * plane
                    cfaValue = 0
                }
                for yy in y0...y1 {
                    let dy = max(0, min(cy+radius, Double(yy)+0.5) - max(cy-radius, Double(yy)-0.5))
                    let row = (yy - tile.y) * tile.width - tile.x
                    for xx in x0...x1 {
                        let dx = max(0, min(cx+radius, Double(xx)+0.5) - max(cx-radius, Double(xx)-0.5))
                        let overlap = exact
                            ? Float(clippedArea(vertices, x: Double(xx)-cx, y: Double(yy)-cy,
                                                scratch: &scratch, clipped: &clipped))
                            : Float(dx * dy)
                        let j = row + xx
                        if nativeColor != nil {
                            supportBase[j] += overlap
                            valueBase[j] += cfaValue * overlap
                        } else {
                            if !separateSupport { supportBase[j] += overlap }
                            for c in 0..<channels {
                                if separateSupport { supportBase[c*plane+j] += overlap }
                                let value = (source[c*n+i]-frame.background[c])*frame.scale[c]+frame.reference[c]
                                valueBase[c*plane+j] += value * overlap
                            }
                        }
                    }
                }
            } }
        }
        for c in 0..<channels {
            let supportStart = (channels + (separateSupport ? c : 0)) * plane
            let channelStart = c * plane
            for i in 0..<plane {
                let support = result[supportStart+i]
                result[channelStart+i] = support > 0 ? result[channelStart+i] / support : .nan
            }
        }
    }

    /// Replaces a provisional pixel only when its area samples are ready in every color channel.
    private final class IntegrationOverview {
        private struct Tap {
            let position: Int
            let cell: Int
        }

        private let provisional: StackPreview
        private var image: AstroImage
        private let outputWidth: Int
        private let outputHeight: Int
        private let xs: [Tap]
        private let ys: [Tap]
        private let expected: [Int]
        private var received: [Int]
        private var totals: [Float]

        init(_ preview: StackPreview, width: Int, height: Int) {
            provisional = preview
            image = preview.image
            outputWidth = width
            outputHeight = height
            let w = preview.image.width, h = preview.image.height
            let (xs, xCounts) = Self.taps(source: width, cells: w)
            let (ys, yCounts) = Self.taps(source: height, cells: h)
            self.xs = xs
            self.ys = ys
            expected = yCounts.flatMap { y in xCounts.map { $0 * y * preview.image.channels } }
            received = Array(repeating: 0, count: w * h)
            totals = Array(repeating: 0, count: preview.image.pixels.count)
        }

        private static func taps(source: Int, cells: Int) -> ([Tap], [Int]) {
            var taps: [Tap] = [], counts: [Int] = []
            for cell in 0..<cells {
                let first = cell * source / cells
                let end = (cell + 1) * source / cells
                let span = max(1, end - first)
                let count = min(3, span)
                counts.append(count)
                for k in 0..<count {
                    taps.append(Tap(position: first + (2 * k + 1) * span / (2 * count), cell: cell))
                }
            }
            return (taps, counts)
        }

        private func firstTap(_ taps: [Tap], at position: Int) -> Int {
            var lo = 0, hi = taps.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if taps[mid].position < position { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }

        func replace(_ values: UnsafePointer<Float>, channel: Int, x: Int, y: Int, width: Int, height: Int) {
            let firstX = firstTap(xs, at: x), firstY = firstTap(ys, at: y)
            guard firstX < xs.count, xs[firstX].position < x + width else { return }
            let plane = image.planeSize, stride = image.width
            for j in firstY..<ys.count {
                let yt = ys[j]
                guard yt.position < y + height else { break }
                let row = (yt.position - y) * width
                for i in firstX..<xs.count {
                    let xt = xs[i]
                    guard xt.position < x + width else { break }
                    let pixel = yt.cell * stride + xt.cell
                    let value = values[row + xt.position - x]
                    totals[channel * plane + pixel] += value.isFinite ? value : 0
                    received[pixel] += 1
                    if received[pixel] == expected[pixel] {
                        let samples = Float(expected[pixel] / image.channels)
                        for c in 0..<image.channels {
                            let index = c * plane + pixel
                            image.pixels[index] = totals[index] / samples
                        }
                    }
                }
            }
        }

        func replaceLinear(_ values: UnsafePointer<Float>, start: Int, count: Int) {
            let plane = outputWidth * outputHeight
            var i = start
            let end = start + count
            while i < end {
                let x = i % outputWidth
                let length = min(outputWidth - x, end - i)
                replace(values + i, channel: i / plane, x: x, y: (i % plane) / outputWidth,
                        width: length, height: 1)
                i += length
            }
        }

        func restart() {
            image = provisional.image
            received = Array(repeating: 0, count: image.planeSize)
            totals = Array(repeating: 0, count: image.pixels.count)
        }

        func snapshot() -> StackPreview { StackPreview(image: image, frames: provisional.frames) }
    }

    private static func integrateDrizzle(_ frames: [Registered], width: Int, height: Int, channels: Int,
                                         options: StackOptions, overview: IntegrationOverview?, progress: (Double, DrizzleProgress) -> Void) throws -> [AstroImage] {
        let geometry = frames.compactMap(\.drizzle)
        guard geometry.count == frames.count else { throw ImageFileError.io("Missing drizzle alignment.") }
        let maps = try zip(frames,geometry).map { frame, g in
            try StackMapped(frame.file, length: g.width * g.height * (g.bayer == nil ? channels : 1) * 4)
        }
        let inputs = maps.map(\.pixels), plane = width*height, count = plane*channels
        let baseWeight = max(1e-12,median(frames.map(\.weight)))
        let weights = frames.map { min(20,max(0.05,$0.weight/baseWeight)) }
        let metal = options.rejection == .sigma || options.rejection == .none ? StackingMetal() : nil
        // Cap the per-frame projection buffers independently of the size of the reference grid.
        let separateSupport = geometry.contains { $0.bayer != nil }
        let supportPlanes = separateSupport ? channels : 1
        let bytesPerTilePixel = frames.count * (channels + supportPlanes) * MemoryLayout<Float>.stride
        let side = min(128,max(1,Int(sqrt(Double(128*1024*1024 / bytesPerTilePixel)))))
        let tileCapacity = min(width,side)*min(height,side)
        let frameCapacity = tileCapacity * (channels + supportPlanes)
        let projected = UnsafeMutablePointer<Float>.allocate(capacity:frames.count*frameCapacity)
        projected.initialize(repeating:0,count:frames.count*frameCapacity)
        defer { projected.deallocate() }
        let tileResult = UnsafeMutablePointer<Float>.allocate(capacity:tileCapacity*channels*5)
        defer { tileResult.deallocate() }
        let result = UnsafeMutablePointer<Float>.allocate(capacity:count*5)
        defer { result.deallocate() }
        let sources = frames.indices.map { UnsafePointer(projected+$0*frameCapacity) }
        let totalTiles = ((width - 1) / side + 1) * ((height - 1) / side + 1)
        var completed = 0
        var completedTiles = 0
        var previous: CGRect?

        try withExtendedLifetime(maps) {
            for y in stride(from:0,to:height,by:side) {
                for x in stride(from:0,to:width,by:side) {
                    try Task.checkCancellation()
                    let tile = DrizzleTile(x:x,y:y,width:min(side,width-x),height:min(side,height-y))
                    let rect = CGRect(x: Double(x)/Double(width), y: Double(y)/Double(height),
                                      width: Double(tile.width)/Double(width), height: Double(tile.height)/Double(height))
                    progress(Double(completed)/Double(plane), DrizzleProgress(active:rect, previous:previous,
                                                                              completed:completedTiles, total:totalTiles))
                    let pixels = tile.plane*channels
                    DispatchQueue.concurrentPerform(iterations:frames.count) { i in
                        depositDrizzle(inputs[i],geometry[i],channels:channels,drop:options.drop,tile:tile,
                                       separateSupport: separateSupport, into:projected+i*frameCapacity)
                    }
                    var gpu = false
                    if let metal {
                        do {
                            gpu = try metal.run(sources:sources,weights:weights,pixels:pixels,plane:tile.plane,
                                                drizzle:true, separateSupport:separateSupport,
                                                options:options,output:tileResult,progress:{ _ in })
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            gpu = false
                        }
                    }
                    if !gpu {
                        // Each worker reuses rejection scratch for its rows and traverses one color plane at a time.
                        let workers = min(tile.height, ProcessInfo.processInfo.activeProcessorCount)
                        DispatchQueue.concurrentPerform(iterations: workers) { worker in
                            var samples = [Sample](), workspace = [Float]()
                            samples.reserveCapacity(frames.count)
                            workspace.reserveCapacity(frames.count)
                            for c in 0..<channels {
                                let colorStart = c * tile.plane
                                let supportStart = pixels + (separateSupport ? colorStart : 0)
                                let firstRow = worker * tile.height / workers
                                let lastRow = (worker + 1) * tile.height / workers
                                for i in (firstRow * tile.width)..<(lastRow * tile.width) {
                                    let j = colorStart + i
                                    let supportIndex = supportStart + i
                                    samples.removeAll(keepingCapacity: true)
                                    for k in sources.indices {
                                        let source = sources[k]
                                        let weight = weights[k] * source[supportIndex]
                                        guard weight > 0 else { continue }
                                        let value = source[j]
                                        if value.isFinite { samples.append(Sample(value: value, weight: weight)) }
                                    }
                                    let a = reduce(samples, options, workspace: &workspace)
                                    tileResult[j] = a.value
                                    tileResult[pixels+j] = a.low
                                    tileResult[2*pixels+j] = a.high
                                    tileResult[3*pixels+j] = a.coverage
                                    tileResult[4*pixels+j] = a.weight
                                }
                            }
                        }
                    }
                    for layer in 0..<(5*channels) {
                        for row in 0..<tile.height {
                            let dest = layer*plane+(y+row)*width+x
                            let source = layer*tile.plane+row*tile.width
                            (result+dest).update(from:tileResult+source,count:tile.width)
                        }
                    }
                    if let overview {
                        for c in 0..<channels {
                            overview.replace(UnsafePointer(tileResult + c * tile.plane), channel: c, x: x, y: y,
                                             width: tile.width, height: tile.height)
                        }
                    }
                    completed += tile.plane
                    completedTiles += 1
                    previous = rect
                    if completedTiles == totalTiles {
                        progress(1, DrizzleProgress(active:nil,previous:rect,completed:completedTiles,total:totalTiles))
                    }
                }
            }
        }
        return (0..<5).map { AstroImage(width:width,height:height,channels:channels,
              pixels:Array(UnsafeBufferPointer(start:result+$0*count,count:count))) }
    }

    private static func integrate(_ frames: [Registered], width: Int, height: Int, channels: Int, options: StackOptions,
                                  overview: IntegrationOverview?, progress: (Double) -> Void) throws -> [AstroImage] {
        let n = width*height, count = n*channels
        let maps = try frames.map { try StackMapped($0.file,length:count*4) }
        let sources = maps.map(\.pixels)
        let result = UnsafeMutablePointer<Float>.allocate(capacity: count*5)
        defer { result.deallocate() }
        let baseWeight = max(1e-12, median(frames.map(\.weight)))
        let weights = frames.map { min(20,max(0.05,$0.weight/baseWeight)) }
        let usedGPU = try withExtendedLifetime(maps) {
            guard options.rejection == .sigma || options.rejection == .none, let metal = StackingMetal() else { return false }
            do {
                return try metal.run(sources:sources,weights:weights,pixels:count,plane:n,drizzle:false,
                                     options:options,output:result,completedRange:{ start, length in
                                         overview?.replaceLinear(UnsafePointer(result), start: start, count: length)
                                     },progress:progress)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return false
            }
        }
        if !usedGPU {
            overview?.restart()
            // Stage contiguous reads from each frame, then gather the samples from a reusable RAM buffer.
            let budget = Int(min(256 * 1024 * 1024, ProcessInfo.processInfo.physicalMemory / 32))
            let bytesPerRow = width * frames.count * MemoryLayout<Float>.stride
            let bandRows = max(1, min(32, height, budget / bytesPerRow))
            let bandCapacity = width * bandRows
            let staged = UnsafeMutablePointer<Float>.allocate(capacity: bandCapacity * frames.count)
            defer { staged.deallocate() }
            let readers = min(8, frames.count)
            let totalRows = height * channels

            try withExtendedLifetime(maps) {
                for channel in 0..<channels {
                    for y in stride(from: 0, to: height, by: bandRows) {
                        try Task.checkCancellation()
                        let rows = min(bandRows, height - y)
                        let firstPixel = channel * n + y * width
                        DispatchQueue.concurrentPerform(iterations: readers) { reader in
                            for frame in stride(from: reader, to: sources.count, by: readers) {
                                (staged + frame * bandCapacity)
                                    .initialize(from: sources[frame] + firstPixel, count: rows * width)
                            }
                        }
                        DispatchQueue.concurrentPerform(iterations: rows) { row in
                            var samples = [Sample](), workspace = [Float]()
                            samples.reserveCapacity(frames.count)
                            workspace.reserveCapacity(frames.count)
                            for x in 0..<width {
                                let offset = row * width + x
                                let j = firstPixel + offset
                                samples.removeAll(keepingCapacity: true)
                                for k in sources.indices {
                                    let value = staged[k * bandCapacity + offset]
                                    let weight = weights[k]
                                    if value.isFinite, weight > 0 {
                                        samples.append(Sample(value: value, weight: weight))
                                    }
                                }
                                let a = reduce(samples, options, workspace: &workspace)
                                result[j] = a.value
                                result[count+j] = a.low
                                result[2*count+j] = a.high
                                result[3*count+j] = a.coverage
                                result[4*count+j] = a.weight
                            }
                        }
                        overview?.replace(UnsafePointer(result + firstPixel), channel: channel, x: 0, y: y,
                                          width: width, height: rows)
                        progress(Double(channel * height + y + rows) / Double(totalRows))
                    }
                }
            }
        }
        return (0..<5).map { AstroImage(width:width,height:height,channels:channels,
              pixels:Array(UnsafeBufferPointer(start:result+$0*count,count:count))) }
    }

    /// Small, registered weighted mean for the display while the full stack is being prepared.
    static let livePreviewResolutions = [384, 640, 960, 1280, 1600, 1920]
    static let defaultLivePreviewResolution = 640

    static func livePreviewSize(width: Int, height: Int, longestSide: Int) -> (width: Int, height: Int) {
        let cap = max(384, min(1920, longestSide))
        let ratio = min(1, Double(cap) / Double(max(1, width, height)))
        return (max(1, Int((Double(width) * ratio).rounded())),
                max(1, Int((Double(height) * ratio).rounded())))
    }

    private struct LiveIntegration {
        let width: Int
        let height: Int
        let channels: Int
        let xStep: Double
        let yStep: Double
        private var sum: [Float]
        private var coverage: [Float]
        private var baseWeight: Float?
        private(set) var frames = 0

        init(width: Int, height: Int, channels: Int, longestSide: Int) {
            let (w, h) = StackEngine.livePreviewSize(width: width, height: height, longestSide: longestSide)
            self.width = w
            self.height = h
            self.channels = channels
            xStep = Double(width) / Double(w)
            yStep = Double(height) / Double(h)
            sum = Array(repeating: 0, count: w * h * channels)
            coverage = Array(repeating: 0, count: sum.count)
        }

        mutating func add(_ image: AstroImage, transform: Affine, scale: Float, background: [Float],
                          reference: [Float], weight: Float) {
            guard image.width >= 2, image.height >= 2, weight.isFinite, weight > 0 else { return }
            if baseWeight == nil { baseWeight = weight }
            let w = min(20, max(0.05, weight / (baseWeight ?? weight)))
            let inverse = transform.inverted
            let plane = width * height
            // Filter before resampling so undersampled stars and Bayer structure do not jump between pixels.
            let small = Preview.downsample(image, maxSide: max(width, height) * 2)
            let reduction = Double(max(1, Int(ceil(Double(max(image.width, image.height)) / Double(max(width, height) * 2)))))
            guard small.width >= 2, small.height >= 2 else { return }
            let dx = xStep > 1 ? xStep * 0.25 : 0
            let dy = yStep > 1 ? yStep * 0.25 : 0
            let offsets = [(dx, dy), (-dx, dy), (dx, -dy), (-dx, -dy)]
            for y in 0..<height {
                let ry = (Double(y) + 0.5) * yStep - 0.5
                for x in 0..<width {
                    let rx = (Double(x) + 0.5) * xStep - 0.5
                    for (ox, oy) in offsets {
                        let p = inverse.apply(Pt(x: rx + ox, y: ry + oy))
                        let sample = Pt(x: (p.x + 0.5) / reduction - 0.5, y: (p.y + 0.5) / reduction - 0.5)
                        for c in 0..<channels {
                            guard let value = StarAlign.sample(small, c, sample), value.isFinite else { continue }
                            let i = c * plane + y * width + x
                            let tapWeight = w * 0.25
                            sum[i] += ((value - background[c]) * scale + reference[c]) * tapWeight
                            coverage[i] += tapWeight
                        }
                    }
                }
            }
            frames += 1
        }

        func snapshot() -> StackPreview {
            let pixels = sum.indices.map { coverage[$0] > 0 ? sum[$0] / coverage[$0] : 0 }
            return StackPreview(image: AstroImage(width: width, height: height, channels: channels, pixels: pixels),
                                frames: frames)
        }
    }

    static func run(folders: [StackRole:URL], output: URL, options: StackOptions, reference: URL? = nil,
                    excluding: Set<URL> = [], showLivePreview: Bool = false, livePreviewResolution: Int = defaultLivePreviewResolution,
                    status: @escaping Status) throws -> [StackProduct] {
        let allLights = try folders[.lights].map(scanLights) ?? []
        let excludedPaths = Set(excluding.map { $0.resolvingSymlinksInPath().standardizedFileURL.path })
        let lights = allLights.filter { !excludedPaths.contains($0.url.resolvingSymlinksInPath().standardizedFileURL.path) }
        guard lights.count >= 2 else { throw ImageFileError.unsupported("Include at least two FITS or TIFF light frames.") }
        guard !hasMixedFormats(lights) else {
            throw ImageFileError.unsupported("Choose either FITS subs or TIFF stacks in the light frames folder.")
        }
        let inputFolders = lights[0].isTIFF ? folders.filter { $0.key == .lights } : folders
        let frames = try inputFolders.filter { $0.key != .lights }.mapValues { try scan($0) }
        if Set(inputFolders.values.map { $0.resolvingSymlinksInPath().standardizedFileURL }).count != inputFolders.count {
            throw ImageFileError.unsupported("Choose a separate folder for each frame type.")
        }
        let directory = FileManager.default
        try directory.createDirectory(at:output,withIntermediateDirectories:true)
        let master = try reference.map { url in
            try allLights.first(where: { sameFile($0.url, url) }) ?? exposure(url)
        }
        let masterData = try master.map { frame -> (analysis: Analysis, width: Int, height: Int) in
            let isLight = allLights.contains { sameFile($0.url, frame.url) }
            let image = try isLight ? prepare(frame,calibration(frame,frames,options),options) : frame.read()
            return (analyze(image), image.width, image.height)
        }
        let masterAnalysis = masterData?.analysis
        if let masterAnalysis, masterAnalysis.stars.count < 8 {
            throw ImageFileError.unsupported("The reference needs at least eight detected stars.")
        }
        let bytes = space(lights,options,reference:master)
        let needed = bytes.scratch + bytes.results
        if let available = (try? directory.attributesOfFileSystem(forPath:output.path)[.systemFreeSize]) as? NSNumber,
           needed > available.int64Value {
            throw ImageFileError.io("The output volume has insufficient free space for temporary frames and FITS products.")
        }
        let id = UUID().uuidString
        let temp = output.appendingPathComponent(".stacking-\(id)",isDirectory:true)
        let publish = output.appendingPathComponent("Stack \(id.prefix(8))",isDirectory:true)
        try directory.createDirectory(at:temp,withIntermediateDirectories:false)
        defer { try? directory.removeItem(at:temp) }
        let pending = temp.appendingPathComponent("Results",isDirectory:true)
        try directory.createDirectory(at:pending,withIntermediateDirectories:false)
        let groups = datasets(lights, options)
        var products = [StackProduct]()
        var stats = StackFrameStats(total: lights.count)
        for (index, items) in groups.enumerated() {
            try Task.checkCancellation()
            let baseProgress = Double(index)/Double(groups.count), share = 1/Double(groups.count)
            guard let first = items.first, items.count >= 2 else {
                for frame in items { stats.exclude(frame, .dataset) }
                status(StackStatus(progress:baseProgress,message:"Skipped dataset with only one light.",frames:stats))
                continue
            }
            let stage = first.isTIFF ? "Preparing" : "Calibrating"
            status(StackStatus(progress:baseProgress,message:"\(stage) dataset \(index+1) of \(groups.count)", phase: .registering))
            let cache = temp.appendingPathComponent("Frames",isDirectory:true)
            try directory.createDirectory(at:cache,withIntermediateDirectories:false)
            var reference = masterData.map { RegistrationReference($0.analysis, width: $0.width, height: $0.height) }
            var referenceExposure = master
            var registrations = [Registered]()
            var registeredFrames: [StackExposure] = []
            var width = masterData?.width ?? 0, height = masterData?.height ?? 0
            let channels = pattern(first,options).isEmpty ? first.hdu.channels : 3
            var normalizationAnchor: (gain: Float, background: [Float])?
            var livePreview: LiveIntegration?
            var lastLiveUpdate = -Double.infinity
            var firstMatchTime: Double?
            var lastPreviewFrames = 0
            // Higher-resolution updates cost more. Keep sampling across the sequence at every setting.
            let resolution = max(384, min(1920, livePreviewResolution))
            let previewFrameLimit = min(48, 48 * Self.defaultLivePreviewResolution / resolution)
            let previewStride = max(1, (items.count + previewFrameLimit - 1) / previewFrameLimit)
            var previousCalibrationKey: [String]?, cal: Calibration?
            let mirrorMaster = master?.isTIFF == true
            let largestFrame = items.map { $0.hdu.width * $0.hdu.height }.max() ?? 1
            let workers = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 2,
                                     192 * 1024 * 1024 / max(1, largestFrame * 24)))
            var next = 0
            while next < items.count {
                try Task.checkCancellation()
                let activeReference = reference
                let batchCount = min(activeReference == nil ? 1 : workers, items.count - next)
                let start = next
                var calibrations: [Calibration] = []
                var isMaster: [Bool] = []
                let progress = baseProgress + share * 0.62 * Double(start)/Double(items.count)
                status(StackStatus(progress:progress,message:"Registering \(start+1)/\(items.count) · \(items[start].url.lastPathComponent)"))
                for i in start..<(start + batchCount) {
                    let frame = items[i]
                    let key = calibrationKey(frame)
                    if previousCalibrationKey != key {
                        cal = try calibration(frame, frames, options)
                        previousCalibrationKey = key
                    }
                    calibrations.append(cal!)
                    isMaster.append(master.map { sameFile($0.url, frame.url) } ?? false)
                }
                var batch = [Result<PreparedLight, Error>?](repeating: nil, count: batchCount)
                batch.withUnsafeMutableBufferPointer { slots in
                    // Each worker owns a distinct slot. Consume in input order after all workers return.
                    DispatchQueue.concurrentPerform(iterations: batchCount) { [calibrations, isMaster] offset in
                        let frame = items[start + offset]
                        slots[offset] = Result {
                            try prepareLight(frame, calibration: calibrations[offset], options: options,
                                             master: isMaster[offset] ? masterAnalysis : nil, reference: activeReference,
                                             allowMirror: frame.isTIFF || mirrorMaster)
                        }
                    }
                }
                next += batchCount
                for offset in 0..<batchCount {
                    try Task.checkCancellation()
                    let i = start + offset
                    let frame = items[i]
                    let prepared = try batch[offset]!.get()
                    batch[offset] = nil
                    let image = prepared.image, measured = prepared.measured
                    let progress = baseProgress + share * 0.62 * Double(i)/Double(items.count)
                    guard measured.stars.count >= 8 else {
                        stats.exclude(frame, .stars)
                        status(StackStatus(progress:progress,message:"Skipped \(frame.url.lastPathComponent): too few detected stars."))
                        continue
                    }
                    var affine = identity, gain: Float = 1
                    var matchedStars = 0
                    var links: [StackLink]?
                    if let ref = reference?.analysis, !isMaster[offset] {
                        guard let (transform,pairs) = prepared.match else {
                            stats.exclude(frame, .alignment)
                            status(StackStatus(progress:progress,message:"Skipped \(frame.url.lastPathComponent): registration failed."))
                            continue
                        }
                        affine = transform
                        gain = max(1e-8,median(pairs.compactMap { a,b in
                            measured.stars[a].flux > 0 ? Float(ref.stars[b].flux / measured.stars[a].flux / abs(transform.det)) : nil
                        }))
                        matchedStars = pairs.count
                        if showLivePreview, lastLiveUpdate == -Double.infinity {
                            if firstMatchTime == nil { firstMatchTime = ProcessInfo.processInfo.systemUptime }
                            links = pairs.prefix(80).map { a, b in
                                let p = transform.apply(Pt(x: measured.stars[a].x, y: measured.stars[a].y))
                                let q = ref.stars[b]
                                return StackLink(reference: CGPoint(x: q.x / Double(width), y: q.y / Double(height)),
                                                 measured: CGPoint(x: p.x / Double(width), y: p.y / Double(height)))
                            }
                        }
                    } else if reference == nil {
                        width = image.width; height = image.height
                        reference = RegistrationReference(measured, width: width, height: height)
                        referenceExposure = frame
                    }
                    // A reference defines the grid only. Normalize the stack to the first usable light.
                    if normalizationAnchor == nil { normalizationAnchor = (gain, measured.background) }
                    let relativeGain = min(4,max(0.25,gain / normalizationAnchor!.gain))
                    let normalized = options.normalize ? relativeGain : 1
                    let zero = [Float](repeating:0,count:channels)
                    let noise = max(1e-8, measured.noise * normalized)
                    let weight: Float
                    switch options.weight {
                    case .equal: weight = 1
                    case .noise: weight = 1/(noise*noise)
                    case .stars:
                        let relativeSignal = options.normalize ? 1 : 1/relativeGain
                        let width = measured.sharpness * Float(sqrt(abs(affine.det)))
                        weight = relativeSignal*relativeSignal/(noise*noise*width*width)
                    }
                    let scales = Array(repeating:normalized,count:channels)
                    let background = options.normalize ? measured.background : zero
                    let referenceBackground = options.normalize ? normalizationAnchor!.background : zero
                    var snapshot: StackPreview?
                    if showLivePreview, registrations.count % previewStride == 0 {
                        if livePreview == nil {
                            livePreview = LiveIntegration(width: width, height: height, channels: channels, longestSide: resolution)
                        }
                        livePreview?.add(image, transform: affine, scale: normalized, background: background,
                                         reference: referenceBackground, weight: weight)
                    }
                    let now = ProcessInfo.processInfo.systemUptime
                    if let firstMatchTime, now - firstMatchTime >= 0.8, now - lastLiveUpdate >= 0.65,
                       let livePreview, livePreview.frames > max(1, lastPreviewFrames) {
                        snapshot = livePreview.snapshot()
                        lastLiveUpdate = now
                        lastPreviewFrames = livePreview.frames
                        links = nil
                    }
                    status(StackStatus(progress: progress, message: "Matched \(matchedStars) stars · \(frame.url.lastPathComponent)",
                                       phase: snapshot == nil ? nil : .live, links: links, preview: snapshot))
                    let drizzle = options.drizzle ? DrizzleFrame(width:image.width,height:image.height,transform:affine,
                                                                 scale:scales,background:background,reference:referenceBackground,
                                                                 bayer: prepared.bayer) : nil
                    let packed = options.drizzle ? prepared.calibrated.pixels : resample(image,affine,scale:scales,background:background,
                                                                           reference:referenceBackground,width:width,height:height)
                    let url = cache.appendingPathComponent("\(i).raw")
                    try packed.withUnsafeBytes { try Data($0).write(to:url) }
                    registeredFrames.append(frame)
                    registrations.append(Registered(file:url,weight:weight,exposure:frame.hdu.exposure ?? 0,drizzle:drizzle))
                }
            }
            guard registrations.count >= 2 else {
                try directory.removeItem(at:cache)
                for frame in registeredFrames { stats.exclude(frame, .dataset) }
                status(StackStatus(progress:baseProgress+share,message:"Fewer than two frames registered for \(first.filter.isEmpty ? "this dataset" : first.filter).",frames:stats))
                continue
            }
            stats.integrated += registrations.count
            let scale = options.drizzle ? 2 : 1
            let provisional = livePreview?.snapshot()
            let overview = provisional.map { IntegrationOverview($0, width: width * scale, height: height * scale) }
            status(StackStatus(progress: baseProgress + share * 0.62, message: "Integrating \(registrations.count) frames",
                               phase: .integrating, preview: provisional))
            var last = -1
            var lastIntegrationPreview = ProcessInfo.processInfo.systemUptime
            var lastOverlay = -Double.infinity
            let progress: (Double, DrizzleProgress?) -> Void = { fraction, drizzle in
                let percent = Int(fraction * 100)
                let now = ProcessInfo.processInfo.systemUptime
                let render = overview != nil && (now - lastIntegrationPreview >= 0.65 || (percent == 100 && percent != last))
                let updateOverlay = drizzle != nil && now - lastOverlay >= 0.075
                if percent != last || render || updateOverlay {
                    lastOverlay = now
                    last = percent
                    if render { lastIntegrationPreview = now }
                    status(StackStatus(progress: baseProgress + share * (0.62 + 0.34 * fraction),
                                       message: "Integrating \(registrations.count) frames · \(percent)%",
                                       preview: render ? overview?.snapshot() : nil, drizzle: drizzle))
                }
            }
            var result: [AstroImage]
            switch options.integration {
            case .native:
                result = try integrate(registrations,width:width,height:height,channels:channels,
                                       options:options,overview:overview) { progress($0,nil) }
            case .drizzle:
                if CommandLine.arguments.contains("--affine-probe") {
                    let roiX = 4288, roiY = 3072, roiW = 2112, roiH = 1792
                    let local = registrations.map { reg -> Registered in
                        guard let frame = reg.drizzle else { return reg }
                        var t = frame.transform
                        print("transform", t.c.1, t.c.2, t.d.1, t.d.2)
                        t.c.0 -= Double(roiX)/2
                        t.d.0 -= Double(roiY)/2
                        let geometry = DrizzleFrame(width:frame.width,height:frame.height,transform:t,
                            scale:frame.scale,background:frame.background,reference:frame.reference,bayer:frame.bayer)
                        return Registered(file:reg.file,weight:reg.weight,exposure:reg.exposure,drizzle:geometry)
                    }
                    for exact in [false,true] {
                        affineExperiment = exact
                        let start = ProcessInfo.processInfo.systemUptime
                        let comparison = try integrateDrizzle(local,width:roiW,height:roiH,channels:channels,
                            options:options,overview:nil) { _,_ in }
                        let label = exact ? "affine" : "axis-aligned"
                        print(label, "seconds", ProcessInfo.processInfo.systemUptime-start)
                        fflush(stdout)
                        for (index, product) in [(0,"stack"),(3,"coverage")] {
                            try FITS.write(comparison[index],to:output.appendingPathComponent(label+"-"+product+".fits"))
                        }
                    }
                    return []
                }
                result = try integrateDrizzle(registrations,width:width*scale,height:height*scale,channels:channels,
                                              options:options,overview:overview) { progress($0,$1) }
            }
            status(StackStatus(progress: baseProgress + share * 0.96, message: "Saving stack and maps…", phase: .saving))
            try directory.removeItem(at:cache)
            let accepted = registrations.count
            let exposure = registrations.reduce(0.0) { $0+$1.exposure }
            let cards = registeredFrames.first?.hdu.cards ?? []
            result[0].header = cards.filter { card in
                let key = keyword(card)
                return ["OBJECT","FILTER","INSTRUME","TELESCOP","DATE-OBS"].contains(key)
            }
            result[0].header.append(FITS.card("STACKCNT","\(accepted)"))
            if exposure > 0 {
                result[0].header.append(FITS.card("EXPTIME",String(format:"%.6f",exposure)))
            }
            let safe = first.filter.map { $0.isLetter || $0.isNumber ? $0 : "-" }
            let prefix = "Dataset-\(index+1)" + (safe.isEmpty ? "" : "-"+String(safe.prefix(36)))
            let suffix = options.fileSuffix
            let names = ["stack","rejection-low","rejection-high","coverage","weight"].map { prefix+"-"+$0+suffix+".fits" }
            let cfaDrizzle = registrations.contains { $0.drizzle?.bayer != nil }
            let sampling = options.drizzle
                ? "2x \(cfaDrizzle ? "CFA drizzle" : "drizzle"), pixfrac \(options.drop)"
                : "Native sampling"
            for i in names.indices {
                try Task.checkCancellation()
                try FITS.write(result[i],to:pending.appendingPathComponent(names[i]),history:[
                    "Nebulist Stacking: \(accepted)/\(items.count) registered",
                    "Registration reference: \(referenceExposure?.url.lastPathComponent ?? "Automatic")",
                    "Rejection \(options.rejection.rawValue); weights \(options.weight.rawValue)",
                    sampling
                ])
            }
            let urls = names.map { publish.appendingPathComponent($0) }
            products.append(StackProduct(stack:urls[0],low:urls[1],high:urls[2],coverage:urls[3],weight:urls[4]))
        }
        status(StackStatus(progress:1,message:"Finished processing frames.",frames:stats))
        guard !products.isEmpty else { throw ImageFileError.unsupported("No dataset had two successfully registered light frames.") }
        try Task.checkCancellation()
        try directory.moveItem(at:pending,to:publish)
        status(StackStatus(progress:1,message:"Finished · \(stats.integrated)/\(lights.count) lights stacked · \(products.count) dataset(s)",frames:stats))
        return products
    }
}
