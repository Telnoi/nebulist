// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation
import Compression
import CoreGraphics

// MARK: - Self-test (`Nebulist --selftest`, or `bash build.sh --test`)
//
// Checks the core image operations on made-up images with known answers (no files needed), then times
// the heavy operations on a full-size image. Prints PASS / FAIL per check and exits with 0 when all
// pass. The images are generated from a fixed seed, so every run sees the same data.

enum SelfTest {
    private static var failures = 0
    private static var passes = 0

    static func runAndExit() -> Never {
        // every line out at once, so a crash cannot swallow the results before it
        setvbuf(stdout, nil, _IOLBF, 0)
        print("Nebulist self-test")
        print("Graphics chip: \(GPU.available ? GPU.name : "not available")\(GPU.enabled ? "" : " (turned off)")")
        print("")
        run("Crop detection (single stack)", cropDetection)
        run("Reference gradient (keeps the nebula, removes the tilt)", referenceGradient)
        run("Frame geometry and turning", frame)
        run("FITS round trip (plain and compressed)", fitsRoundTrip)
        run("XISF reading (plain, zlib + shuffle, interleaved)", xisf)
        run("Panorama auto-calibration from one photo", panoRegister)
        run("Azimuth cone (the shooting fence)", azCone)
        run("Wide blur: graphics chip = processor", gpuBlur)
        print("")
        benchmark()
        print("")
        print(failures == 0 ? "All \(passes) checks passed." : "\(failures) of \(passes + failures) checks FAILED.")
        exit(failures == 0 ? 0 : 1)
    }

    private static func run(_ name: String, _ test: () throws -> String?) {
        do {
            if let problem = try test() {
                failures += 1
                print("FAIL  \(name): \(problem)")
            } else {
                passes += 1
                print("PASS  \(name)")
            }
        } catch {
            failures += 1
            print("FAIL  \(name): \(error.localizedDescription)")
        }
    }

    // MARK: Made-up data

    /// Repeatable random numbers (xorshift), and Gaussian noise from them.
    private struct Random {
        var s: UInt64
        mutating func next() -> Double {
            s ^= s << 13; s ^= s >> 7; s ^= s << 17
            return Double(s >> 11) / Double(1 << 53)
        }
        mutating func gauss() -> Double {
            let u = max(1e-12, next()), v = next()
            return (-2 * log(u)).squareRoot() * cos(2 * .pi * v)
        }
    }

    // MARK: Checks

    /// A stack with known ragged edges: an empty band left and right, and noisier rows at the top (fewer
    /// frames). The detected crop must cover them, without cutting far into good data.
    private static func cropDetection() -> String? {
        let w = 1200, h = 900, n = w * h
        var rnd = Random(s: 12345)
        var img = AstroImage(width: w, height: h, channels: 3)
        let emptyLeft = 25, emptyRight = 12, noisyTop = 30
        for c in 0..<3 {
            for y in 0..<h {
                for x in 0..<w {
                    var v = 0.05 + 0.01 * Double(x) / Double(w)
                    let sigma = y < noisyTop ? 0.004 : 0.0015
                    v += sigma * rnd.gauss()
                    // the empty bands: nearly black (a stacker fills them with its pedestal, not exact zeros)
                    if x < emptyLeft || x >= w - emptyRight { v = 0.005 + 0.0003 * rnd.gauss() }
                    img.pixels[c * n + y * w + x] = Float(max(0, v))
                }
            }
        }
        let r = Crop.detectSingle(img, margin: 0)
        var problems: [String] = []
        func check(_ side: String, _ got: Int, _ want: Int) {
            if got < want || got > want + 25 { problems.append("\(side) \(got) px (expected \(want)–\(want + 25))") }
        }
        check("left", r.left, emptyLeft)
        check("right", r.right, emptyRight)
        check("top", r.top, noisyTop)
        if r.bottom > 25 { problems.append("bottom \(r.bottom) px (expected 0–25)") }
        return problems.isEmpty ? nil : problems.joined(separator: ", ")
    }

    /// Image = 2 × reference (a nebula) + a tilt + noise. The correction must remove the tilt and keep
    /// the nebula's brightness.
    private static func referenceGradient() throws -> String? {
        let w = 1024, h = 768
        var rnd = Random(s: 777)
        var R = [Float](repeating: 0, count: w * h)
        var T = AstroImage(width: w, height: h, channels: 1)
        for y in 0..<h {
            for x in 0..<w {
                let dx = Double(x - 600), dy = Double(y - 380)
                let neb = 0.1 * exp(-(dx * dx + dy * dy) / (2 * 120 * 120))
                    + 0.04 * exp(-pow(Double(x) - 0.5 * Double(y) - 200, 2) / (2 * 30 * 30))
                R[y * w + x] = Float(neb)
                let tilt = 0.02 * Double(x) / Double(w)
                T.pixels[y * w + x] = Float(0.05 + 2 * neb + tilt + 0.001 * rnd.gauss())
            }
        }
        let small = Preview.downsample(AstroImage(width: w, height: h, channels: 1, pixels: R), maxSide: ReferenceGradient.work)
        var p = ReferenceBGParams()
        p.degree = 1
        let res = try ReferenceGradient.correct(T, references: [small.pixels], refFWHM: 2, scaleWork: 20, params: p,
                                                label: "test", sharpReference: false)
        // tilt left: compare the image minus the nebula at both sides
        func band(_ x0: Int, _ x1: Int) -> Double {
            var s = 0.0, k = 0.0
            for y in Swift.stride(from: 0, to: h, by: 4) {
                for x in Swift.stride(from: x0, to: x1, by: 4) {
                    s += Double(res.image.pixels[y * w + x]) - 2 * Double(R[y * w + x]); k += 1
                }
            }
            return s / k
        }
        let tiltLeft = abs(band(w - 100, w) - band(0, 100))
        // the nebula's peak above its surroundings
        let peak = Double(res.image.pixels[380 * w + 600]) - band(0, 100)
        var problems: [String] = []
        if tiltLeft > 0.004 { problems.append(String(format: "tilt left %.4f of 0.0195", tiltLeft)) }
        if abs(peak - 0.2) > 0.03 { problems.append(String(format: "nebula peak %.3f (expected about 0.200)", peak)) }
        return problems.isEmpty ? nil : problems.joined(separator: ", ")
    }

    private static func frame() -> String? {
        var problems: [String] = []
        // no turn, largest frame of the image's own shape: the whole image
        let full = Frame.rect(FrameSpec(), width: 4000, height: 3000)
        if full != CGRect(x: 0, y: 0, width: 4000, height: 3000) { problems.append("identity frame \(full)") }
        // turned: the frame lies on the image and keeps its shape
        var s = FrameSpec(); s.angle = 10
        let r = Frame.rect(s, width: 4000, height: 3000)
        if !Frame.fits(r, 4000, 3000, angle: 10) { problems.append("turned frame not on the image") }
        if abs(r.width / r.height - 4.0 / 3) > 0.01 { problems.append(String(format: "turned frame shape %.3f", r.width / r.height)) }
        // turning a flat image gives the same flat image (no rings, no edges inside the frame)
        let flat = AstroImage(width: 400, height: 300, channels: 1, fill: 0.3)
        var t = FrameSpec(); t.angle = 7
        let out = Frame.apply(flat, t)
        let dev = out.pixels.map { abs($0 - 0.3) }.max() ?? 1
        if dev > 1e-5 { problems.append(String(format: "flat image changed by %.2e", dev)) }
        return problems.isEmpty ? nil : problems.joined(separator: ", ")
    }

    private static func fitsRoundTrip() throws -> String? {
        let w = 333, h = 211
        var rnd = Random(s: 4242)
        let img = AstroImage(width: w, height: h, channels: 3, pixels: (0..<(w * h * 3)).map { _ in Float(rnd.next()) },
                             header: [FITS.card("FILTER", "'Ha'")])
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nebulist-selftest-\(getpid())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var problems: [String] = []
        for compressed in [false, true] {
            let url = dir.appendingPathComponent(compressed ? "c.fits" : "p.fits")
            if compressed { try FITS.writeCompressed(img, to: url) } else { try FITS.write(img, to: url) }
            let back = try FITS.read(url, normalize: false)
            let diff = zip(img.pixels, back.pixels).map { abs($0 - $1) }.max() ?? 1
            if back.width != w || back.height != h || back.channels != 3 || diff != 0 {
                problems.append("\(compressed ? "compressed" : "plain"): \(back.width)×\(back.height)×\(back.channels), difference \(diff)")
            }
            if !back.header.contains(where: { $0.hasPrefix("FILTER") }) { problems.append("FILTER keyword lost") }
        }
        return problems.isEmpty ? nil : problems.joined(separator: ", ")
    }

    // MARK: XISF

    private static func xisf() throws -> String? {
        let w = 64, h = 48
        var rnd = Random(s: 99)
        let values = (0..<(w * h * 3)).map { _ in UInt16(rnd.next() * 65535) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nebulist-xisf-\(getpid())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var problems: [String] = []
        for variant in ["plain", "zlib+sh", "normal"] {
            // the samples as stored: planar, or interleaved for "normal"
            var stored: [UInt16] = values
            if variant == "normal" {
                stored = (0..<(w * h * 3)).map { i in values[(i % 3) * w * h + i / 3] }
            }
            var data = Data(count: stored.count * 2)
            data.withUnsafeMutableBytes { b in
                for (i, v) in stored.enumerated() { b.storeBytes(of: v.littleEndian, toByteOffset: i * 2, as: UInt16.self) }
            }
            var compression = ""
            if variant == "zlib+sh" {
                let shuffled = shuffle(data, item: 2)
                guard let z = zlib(shuffled) else { return "could not compress the test data" }
                compression = " compression=\"zlib+sh:\(data.count):2\""
                data = z
            }
            let storage = variant == "normal" ? " pixelStorage=\"Normal\"" : ""
            // the header's length decides the data's offset, so it is written with a fixed-width offset
            func header(_ offset: Int) -> String {
                """
                <?xml version="1.0" encoding="UTF-8"?>
                <xisf version="1.0" xmlns="http://www.pixinsight.com/xisf">
                <Image geometry="\(w):\(h):3" sampleFormat="UInt16" colorSpace="RGB"\(storage)\(compression) location="attachment:\(String(format: "%010d", offset)):\(data.count)">
                <FITSKeyword name="FILTER" value="'Ha'" comment="filter"/>
                <FITSKeyword name="EXPTIME" value="300" comment=""/>
                </Image>
                </xisf>
                """
            }
            let xmlLength = header(0).utf8.count
            let offset = 16 + xmlLength
            var file = Data("XISF0100".utf8)
            var len = UInt32(xmlLength).littleEndian
            file.append(Data(bytes: &len, count: 4))
            file.append(Data(count: 4))
            file.append(Data(header(offset).utf8))
            file.append(data)
            let url = dir.appendingPathComponent("\(variant).xisf")
            try file.write(to: url)
            let img = try XISF.read(url)
            let expected = values.map { Float($0) / 65535 }
            let diff = zip(expected, img.pixels).map { abs($0 - $1) }.max() ?? 1
            if img.width != w || img.height != h || img.channels != 3 || diff > 1e-6 {
                problems.append("\(variant): \(img.width)×\(img.height)×\(img.channels), difference \(diff)")
            }
            let hdu = try XISF.hdus(url).first
            if hdu?.filter != "Ha" || hdu?.exposure != 300 { problems.append("\(variant): keywords not read") }
        }
        return problems.isEmpty ? nil : problems.joined(separator: ", ")
    }

    private static func shuffle(_ d: Data, item: Int) -> Data {
        let n = d.count / item
        var out = Data(count: d.count)
        for i in 0..<n { for b in 0..<item { out[b * n + i] = d[i * item + b] } }
        return out
    }

    /// zlib stream (header, raw deflate, Adler-32), as PixInsight writes it.
    private static func zlib(_ d: Data) -> Data? {
        var dst = Data(count: d.count + 1024)
        let n = dst.withUnsafeMutableBytes { (o: UnsafeMutableRawBufferPointer) -> Int in
            d.withUnsafeBytes { (s: UnsafeRawBufferPointer) -> Int in
                guard let ob = o.bindMemory(to: UInt8.self).baseAddress,
                      let sb = s.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(ob, o.count, sb, s.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard n > 0 else { return nil }
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in d { a = (a + UInt32(byte)) % 65521; b = (b + a) % 65521 }
        let adler = (b << 16 | a).bigEndian
        var out = Data([0x78, 0x9C])
        out.append(dst.prefix(n))
        out.append(withUnsafeBytes(of: adler) { Data($0) })
        return out
    }

    // MARK: Panorama auto-calibration

    /// A made-up sky of aperiodic blobs is rendered two ways: a 120°-wide cylindrical panorama (left edge at
    /// azimuth 40°, horizon at the middle) and a rectilinear "anchor" photo facing 100° with a 60° lens. The
    /// anchor is given its exact per-pixel direction, so the matcher should recover the panorama's 120° width,
    /// the azimuth at its centre (100°) and the horizon row (0.5) with no clicking.
    private static func panoRegister() -> String? {
        var rnd = Random(s: 20261)
        // aperiodic landmarks across the field, so the match has a single clear peak
        struct Blob { var az, alt, amp, sa, sl: Double }
        var blobs: [Blob] = []
        for _ in 0..<70 {
            blobs.append(Blob(az: 25 + rnd.next() * 150, alt: -30 + rnd.next() * 62,
                              amp: (rnd.next() - 0.4) * 0.9, sa: 1.5 + rnd.next() * 5, sl: 1.5 + rnd.next() * 5))
        }
        func truth(_ az: Double, _ alt: Double) -> Float {
            var v = 0.5
            for b in blobs {
                let da = az - b.az, dl = alt - b.alt
                v += b.amp * exp(-(da * da / (2 * b.sa * b.sa) + dl * dl / (2 * b.sl * b.sl)))
            }
            return Float(min(1, max(0, v)))
        }
        // panorama: 120° wide, left edge 40°, vertical ±30° about the horizon at mid-height
        let pw = 1200, ph = 600, panoLeft = 40.0, panoWidth = 120.0, panoVert = 60.0
        var pano = [Float](repeating: 0, count: pw * ph)
        for y in 0..<ph { for x in 0..<pw {
            let az = panoLeft + Double(x) / Double(pw - 1) * panoWidth
            let alt = panoVert / 2 - Double(y) / Double(ph - 1) * panoVert
            pano[y * pw + x] = truth(az, alt)
        } }
        // anchor: 600×450, facing 100°, 60° horizontal lens (45° vertical)
        let aw = 600, ah = 450, face = 100.0, hfov = 60.0, vfov = 60.0 * Double(ah) / Double(aw)
        var anchor = [Float](repeating: 0, count: aw * ah)
        for y in 0..<ah { for x in 0..<aw {
            let az = face + (Double(x) / Double(aw - 1) - 0.5) * hfov
            let alt = (0.5 - Double(y) / Double(ah - 1)) * vfov
            anchor[y * aw + x] = truth(az, alt)
        } }
        let sky = PhotoSky(map: { p in
            let az = face + (Double(p.x) - 0.5) * hfov
            let alt = (0.5 - Double(p.y)) * vfov
            guard alt > -20 else { return nil }
            return (((az).truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360), alt)
        }, width: aw, height: ah, basis: "test")

        guard let pc = cgGray(pano, pw, ph), let ac = cgGray(anchor, aw, ah) else { return "could not build test images" }
        guard let r = HorizonRegister.register(anchor: ac, sky: sky, panorama: pc) else {
            return "no match found on a clean synthetic pair"
        }
        // azimuth the recovered calibration gives at the panorama centre (normalized x = 0.5)
        let a0 = r.calibration[0], a1 = r.calibration[1]
        let slope = (a1.az - a0.az) / (a1.x - a0.x)
        let azCentre = a0.az + (0.5 - a0.x) * slope
        var problems: [String] = []
        if abs(r.azWidth - panoWidth) > 12 { problems.append(String(format: "width %.0f° (expected 120°)", r.azWidth)) }
        if abs(azCentre - face) > 6 { problems.append(String(format: "centre %.0f° (expected 100°)", azCentre)) }
        if abs(r.horizonY - 0.5) > 0.1 { problems.append(String(format: "horizon row %.2f (expected 0.50)", r.horizonY)) }
        if r.confidence < 0.6 { problems.append(String(format: "weak peak %.2f on clean data", r.confidence)) }
        return problems.isEmpty ? nil : problems.joined(separator: ", ")
    }

    /// A grayscale CGImage (row 0 = top) from a 0…1 float buffer.
    private static func cgGray(_ buf: [Float], _ w: Int, _ h: Int) -> CGImage? {
        let bytes = buf.map { UInt8(max(0, min(1, $0)) * 255) }
        let cs = CGColorSpaceCreateDeviceGray()
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                       space: cs, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    // MARK: Azimuth cone

    /// The allowed-azimuth fence: a full turn lets everything through, a plain sector keeps its own range, and
    /// a sector that wraps past north behaves across 0°.
    private static func azCone() -> String? {
        var problems: [String] = []
        func want(_ cond: Bool, _ msg: String) { if !cond { problems.append(msg) } }

        let full = AzCone(start: 0, end: 360)
        want(full.isFull && full.allows(0) && full.allows(123) && full.allows(359), "full turn blocks a direction")

        let south = AzCone(start: 90, end: 180)            // E → S
        want(!south.isFull, "90→180 reported as full")
        want(abs(south.span - 90) < 1e-6, "90→180 span \(south.span)")
        want(south.allows(90) && south.allows(135) && south.allows(180), "90→180 drops its own range")
        want(!south.allows(89) && !south.allows(181) && !south.allows(0) && !south.allows(270), "90→180 lets outside through")

        let wrap = AzCone(start: 350, end: 20)             // across north
        want(abs(wrap.span - 30) < 1e-6, "350→20 span \(wrap.span)")
        want(wrap.allows(355) && wrap.allows(0) && wrap.allows(10) && wrap.allows(20) && wrap.allows(365), "350→20 drops a wrapped direction")
        want(!wrap.allows(30) && !wrap.allows(340) && !wrap.allows(200), "350→20 lets outside through")

        return problems.isEmpty ? nil : problems.joined(separator: ", ")
    }

    // MARK: Graphics chip

    private static func gpuBlur() -> String? {
        guard GPU.available, GPU.enabled else { return nil }
        let w = 800, h = 600
        var rnd = Random(s: 5)
        let base = (0..<(w * h)).map { _ in Float(rnd.next()) }
        var problems: [String] = []
        for sigma: Float in [20, 60] {
            var cpu = base, gpu = base
            Blur.gaussian(&cpu, width: w, height: h, sigma: sigma, gpu: false)
            guard GPU.gaussian(&gpu, width: w, height: h, sigma: sigma) else { return "the graphics chip did not run" }
            // compare away from the edges (edge handling may differ by a pixel)
            var maxDiff: Float = 0
            let m = Int(sigma * 3) + 2
            for y in m..<(h - m) { for x in m..<(w - m) { maxDiff = max(maxDiff, abs(cpu[y * w + x] - gpu[y * w + x])) } }
            if maxDiff > 2e-3 { problems.append(String(format: "sigma %.0f: differs by %.4f", sigma, maxDiff)) }
        }
        return problems.isEmpty ? nil : problems.joined(separator: ", ")
    }

    // MARK: Timing

    private static func benchmark() {
        print("Timing on a 4096 × 3072 colour image (seconds):")
        let w = 4096, h = 3072, n = w * h
        var rnd = Random(s: 2026)
        var img = AstroImage(width: w, height: h, channels: 3)
        for i in 0..<(n * 3) { img.pixels[i] = Float(0.05 + 0.01 * rnd.gauss()) }
        // a few hundred stars, so star handling has work to do
        for _ in 0..<400 {
            let cx = Int(rnd.next() * Double(w - 20)) + 10, cy = Int(rnd.next() * Double(h - 20)) + 10
            for c in 0..<3 { for dy in -2...2 { for dx in -2...2 { img.pixels[c * n + (cy + dy) * w + cx + dx] += 0.5 } } }
        }
        func time(_ name: String, _ body: () -> Void) {
            let t0 = Date()
            body()
            print("  " + name.padding(toLength: 46, withPad: " ", startingAt: 0) + String(format: "%6.2f", Date().timeIntervalSince(t0)))
        }
        let plane = img.plane(1)
        // the graphics chip's first use sets it up (a one-off cost that is not part of a blur)
        if GPU.available && GPU.enabled { var warm = Array(plane.prefix(256 * 256)); _ = GPU.gaussian(&warm, width: 256, height: 256, sigma: 20) }
        for sigma: Float in [2, 12, 20, 40, 80] {
            time("Blur sigma \(Int(sigma)), processor (one plane)") {
                var p = plane; Blur.gaussian(&p, width: w, height: h, sigma: sigma, gpu: false)
            }
            if sigma >= 12 && GPU.available && GPU.enabled {
                time("Blur sigma \(Int(sigma)), graphics chip (one plane)") {
                    var p = plane; _ = GPU.gaussian(&p, width: w, height: h, sigma: sigma)
                }
            }
        }
        time("Stars taken out (one plane)") { _ = ResidueOp.withoutStars(plane, w, h, radius: 2) }
        time("Stretch") { _ = Stretch.apply(img, params: Stretch.Params()) }
        time("Preview (downsampled copy)") { _ = Preview.downsample(img) }
        var f = FrameSpec(); f.angle = 3
        time("Turn by 3° (Signature builder frame)") { _ = Frame.apply(img, f) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nebulist-bench-\(getpid())")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let plain = dir.appendingPathComponent("p.fits"), packed = dir.appendingPathComponent("c.fits")
        time("FITS write") { try? FITS.write(img, to: plain) }
        time("FITS read") { _ = try? FITS.read(plain) }
        time("FITS write, compressed (projects)") { try? FITS.writeCompressed(img, to: packed) }
        time("FITS read, compressed") { _ = try? FITS.read(packed) }
    }
}
