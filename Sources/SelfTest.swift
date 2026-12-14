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
        run("Packed plate-solving catalogue records", blindCatalogueRecords)
        run("SPCC robust fit and sky reference", spccCalibration)
        run("Stacking calibration, registration, integration and drizzle", stacking)
        run("XISF reading (plain, zlib + shuffle, interleaved)", xisf)
        run("Panorama auto-calibration from one photo", panoRegister)
        run("Azimuth cone (the shooting fence)", azCone)
        run("Subs Inspector ranks round stars ahead of elongated stars", subQuality)
        run("Retouch tile preview and legacy deconvolution settings", retouchTiles)
        run("Narrowband input layouts and missing lines", narrowbandLayouts)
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

    private static func retouchTiles() throws -> String? {
        let w = 517, h = 393
        let image = AstroImage(width: w, height: h, channels: 3, fill: 0.1)
        var edited = image
        let dirty = CGRect(x: 125, y: 126, width: 7, height: 6)
        for channel in 0..<3 {
            for y in 126..<132 {
                for x in 125..<132 {
                    edited.pixels[channel * w * h + y * w + x] = Float(channel + 1) / 4
                }
            }
        }
        guard let base = Preview.render(image, display: .none),
              let tiled = ResidueDialog.renderTiles(edited, over: base, dirty: [dirty]),
              let full = Preview.render(edited, display: .none),
              let tileData = tiled.dataProvider?.data, let fullData = full.dataProvider?.data,
              (tileData as Data) == (fullData as Data) else { return "dirty tiles differed from a full preview" }
        let legacy = try JSONDecoder().decode(DeconvolutionMethod.self, from: Data("\"ImageMM · Seti Astro\"".utf8))
        return legacy == .bxt ? nil : "legacy ImageMM selection failed to migrate"
    }

    private static func subQuality() -> String? {
        func field(axis: Float) -> AstroImage {
            let w = 320, h = 240
            var image = AstroImage(width:w,height:h,channels:1,fill:0.03)
            for y in stride(from:25,to:h-20,by:34) {
                for x in stride(from:24,to:w-20,by:39) {
                    for dy in -8...8 {
                        for dx in -8...8 {
                            let radius = Float(dx*dx)/(axis*axis) + Float(dy*dy)/2.25
                            image.pixels[(y+dy)*w+x+dx] += 0.6*exp(-0.5*radius)
                        }
                    }
                }
            }
            return image
        }
        guard let round = StackEngine.subQuality(field(axis:1.5)),
              let long = StackEngine.subQuality(field(axis:2.5)) else { return "missing star measurements" }
        guard round.eccentricity < 0.12, long.eccentricity > 0.65, round.rank < long.rank,
              abs(round.fwhm - 3.53) < 0.35 else { return "unexpected width, elongation, or quality rank" }
        let best = URL(fileURLWithPath:"/round.fit"), worst = URL(fileURLWithPath:"/elongated.fit")
        let scores = StackEngine.subScores([best:round,worst:long])
        guard scores[best] == 100, let low = scores[worst], low < 100,
              StackEngine.belowQuality(scores,minimum:low) == [],
              StackEngine.belowQuality(scores,minimum:low+1) == [worst],
              StackEngine.belowQuality(scores,minimum:0).isEmpty else {
            return "quality cutoff did not follow the displayed scores"
        }
        return nil
    }

    private static func narrowbandLayouts() throws -> String? {
        let w = 20, h = 16, count = w * h
        let image = AstroImage.fromPlanes([0.2,0.5,0.8].map { value in [Float](repeating:value,count:count) },
                                          width:w,height:h)
        let url = URL(fileURLWithPath:"/unnamed.fits")
        guard NBNInputLayout.detect(header:[],url:url) == nil,
              NBNInputLayout.detect(header:[FITS.card("NEBNBMAP","'RGB'")],url:URL(fileURLWithPath:"/HOO_final.fits")) == nil,
              NBNInputLayout.detect(header:["HISTORY Nebulist LRGB combination R=H G=O B=O L=H"],url:url)?.code == "HOO"
        else { return "metadata detection silently assumed an input layout" }
        for code in NBNInputLayout.choices {
            guard let layout = NBNInputLayout(code) else { return "invalid input choice" }
            let lines = try NBNOp.mappedLines(image,layout:layout)
            guard lines.available == Set(layout.planes) else { return "incorrect availability for \(code)" }
            for (line, values) in [(Line.H,lines.h),(.S,lines.s),(.O,lines.o)] {
                let hits = layout.planes.indices.filter { layout.planes[$0] == line }
                let levels: [Float] = [0.2,0.5,0.8]
                let expected = hits.isEmpty ? 0 : hits.map { levels[$0] }.reduce(0,+) / Float(hits.count)
                guard abs(values[0]-expected) < 1e-6 else { return "wrong input plane selected for \(code)" }
            }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("neb-lines-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let ha = dir.appendingPathComponent("07_starless_H.fits"), ox = dir.appendingPathComponent("07_starless_O.fits")
        let sulfur = dir.appendingPathComponent("07_starless_S.fits")
        let sub = AstroImage(width:w,height:h,channels:1,pixels:(0..<count).map { 0.02 + Float($0)*0.001 })
        for line in [ha, ox, sulfur] { try FITS.write(sub,to:line) }
        let ho = try NBNOp.loadLines([ha,ha,ox],baseURL:url,image:image)
        guard ho.available == [.H,.O], ho.s.allSatisfy({ $0 == 0 }) else {
            return "a legacy duplicate file filled a missing sulfur channel"
        }
        let sky: Float = 0.1
        let hValues: [Float] = [0, sky, 0.35, 0.6, 1, 1.3]
        let lifted = NBNOp.boostHaMidtones(hValues, sky: sky, amount: 0.5)
        guard lifted[0] == 0, lifted[1] == sky, lifted[2] > hValues[2], lifted[3] > lifted[2],
              lifted[4] == 1, lifted[5] == hValues[5],
              NBNOp.boostHaMidtones(hValues, sky: sky, amount: 0) == hValues else {
            return "Hα midtone boost moved an anchor or did not lift the midtones"
        }
        let neutral = NBNOp.normalized(ho, NBNParams())
        var boost = NBNParams()
        boost.haMidtoneBoost = 0.5
        let enhanced = NBNOp.normalized(ho, boost)
        guard neutral.o == enhanced.o, neutral.s == enhanced.s, neutral.h != enhanced.h,
              try JSONDecoder().decode(NBNParams.self, from: Data("{}".utf8)).haMidtoneBoost == 0,
              try JSONDecoder().decode(NBNParams.self, from: JSONEncoder().encode(boost)).haMidtoneBoost == 0.5 else {
            return "Hα boost leaked to other lines or did not round-trip"
        }
        for (files, expected) in [([sulfur,ox],NBNPalette.soo),([sulfur,ha],.shh),([ox],.monoO)] {
            let lines = try NBNOp.loadLines(files,baseURL:url,image:image).withStats()
            let palette = NBNPalette.standard(for:lines.available)
            let result = NBNOp.apply(lines,original:nil,NBNParams())
            guard palette == expected, (result.pixels.max() ?? 0) > 0.2 else {
                return "missing hydrogen suppressed the remaining emission"
            }
        }
        return nil
    }

    private static func stacking() throws -> String? {
        var config = StackOptions()
        var scratch = [Float]()
        let samples = [-3,0.98,0.99,1,1.01,1.02,6].map { StackEngine.Sample(value:Float($0),weight:1) }
        let rejected = StackEngine.reduce(samples,config,workspace:&scratch)
        guard rejected.low == 1, rejected.high == 1, abs(rejected.value-1) < 1e-5 else {
            return "winsorized clipping did not recover the central values"
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("neb-stack-"+UUID().uuidString)
        let lights = dir.appendingPathComponent("lights"), darks = dir.appendingPathComponent("darks")
        let flats = dir.appendingPathComponent("flats"), bias = dir.appendingPathComponent("bias")
        let out = dir.appendingPathComponent("out")
        for u in [lights,darks,flats,bias] { try FileManager.default.createDirectory(at:u,withIntermediateDirectories:true) }
        defer { try? FileManager.default.removeItem(at:dir) }
        let w = 320, h = 240
        let exposure = FITS.card("EXPTIME","30")
        let filter = FITS.card("FILTER","'L'")
        var dark = AstroImage(width:w,height:h,channels:1,fill:0.01)
        dark.header = [exposure]
        var pedestal = dark; pedestal.header = []; pedestal.pixels = dark.pixels.map { _ in 0.002 }
        var flat = pedestal; flat.header = [filter]
        for i in flat.pixels.indices { flat.pixels[i] += 0.4 * (0.8 + 0.4*Float(i%w)/Float(w-1)) }
        try FITS.write(dark,to:darks.appendingPathComponent("master.fits"))
        try FITS.write(pedestal,to:bias.appendingPathComponent("master.fits"))
        try FITS.write(flat,to:flats.appendingPathComponent("master.fits"))
        for k in 0..<6 {
            var image = dark
            image.header.append(filter)
            for i in image.pixels.indices { image.pixels[i] += (flat.pixels[i]-0.002)*0.1/0.4 }
            for n in 0..<42 {
                let x = 14+(n*97+n*n*7)%(w-28)+k%3
                let y = 14+(n*61+n*n*3)%(h-28)+k/3
                for dy in -4...4 { for dx in -4...4 {
                    let i = (y+dy)*w+x+dx
                    image.pixels[i] += (flat.pixels[i]-0.002)/0.4 * (0.65+0.002*Float(n)) * exp(-Float(dx*dx+dy*dy)/3)
                } }
            }
            if k == 5 { image.pixels[95*w+75] += 0.65 }
            try FITS.write(image,to:lights.appendingPathComponent("light-\(k).fits"))
        }
        let folders: [StackRole:URL] = [.lights:lights,.darks:darks,.biases:bias,.flats:flats]
        config.normalize = false
        let product = try StackEngine.run(folders:folders,output:out,options:config,status:{ _ in })[0]
        let image = try FITS.read(product.stack,normalize:false)
        let rejectedMap = try FITS.read(product.high,normalize:false)
        guard image.width == w, abs(image.pixels[100*w+10]-0.1) < 0.006,
              (rejectedMap.pixels.max() ?? 0) > 0 else { return "calibrated stack or high rejection map is incorrect" }
        let omitted = lights.appendingPathComponent("light-5.fits")
        let screened = try StackEngine.run(folders:folders,output:out,options:config,
                                           reference:omitted,excluding:[omitted],status:{ _ in })[0]
        guard try FITS.hdus(screened.stack)[0].frames == 5 else {
            return "a manually excluded reference contributed to integration"
        }
        config.drizzle = true
        config.rejection = .sigma
        var startedDrizzle = false, finishedDrizzle = false
        let drizzled = try StackEngine.run(folders:folders,output:out,options:config,status:{ event in
            guard let tile = event.drizzle else { return }
            if tile.completed == 0, tile.active != nil { startedDrizzle = true }
            if tile.completed == tile.total, tile.active == nil { finishedDrizzle = true }
        })[0]
        guard startedDrizzle, finishedDrizzle else { return "missing drizzle tile progress events" }
        let naming: [(String, String?)] = [
            ("Dataset-1-stack_NAT.fits", "_NAT"), ("Dataset-1-stack_DRZ2x.fits", "_DRZ2x"),
            ("Dataset-1-stack_MM.fits", "_MM"), ("Dataset-1-stack_imagemm.fits", "_MM"),
            ("Dataset-1-stack_MM_SR.fits", "_MM_SR"),
            ("Dataset-1-stack_drizzle 2x.fits", "_DRZ2x"), ("Dataset-1-coverage_MM.fits", nil)
        ]
        for (name, method) in naming {
            if StackEngine.savedStackSuffix(out.appendingPathComponent(name)) != method {
                return "Incorrect integration method for \(name)"
            }
        }
        guard product.stack.lastPathComponent.hasSuffix("-stack_NAT.fits"),
              drizzled.stack.lastPathComponent.hasSuffix("-stack_DRZ2x.fits") else {
            return "Stack output is missing its integration-method suffix."
        }
        let prior = out.appendingPathComponent("legacy-stack.fits")
        try FITS.write(AstroImage(width:2,height:2,channels:1),to:prior,history:["Native sampling"])
        if StackEngine.savedStackSuffix(prior) != "_NAT" {
            return "Legacy stack without a suffix was not recognized."
        }
        let coverage = try FITS.read(drizzled.coverage,normalize:false)
        guard coverage.width == w*2, coverage.height == h*2,
              (coverage.pixels.max() ?? 0) >= 5 else { return "drizzle output or coverage is incorrect" }
        // TIFF stacks bypass FITS masters and register to a common grid.
        let tiffLights = dir.appendingPathComponent("tiff-lights")
        try FileManager.default.createDirectory(at: tiffLights, withIntermediateDirectories: false)
        try TIFF.write16(image, to: tiffLights.appendingPathComponent("01-reference.tiff"))
        let tiffURL = tiffLights.appendingPathComponent("02-double.tiff")
        let doubleSize = AstroImage(width: w * 2, height: h * 2, channels: 1,
                                    pixels: (0..<(w * h * 4)).map { index in
            let x = index % (w * 2), y = index / (w * 2)
            return image.pixels[(y / 2) * w + x / 2]
        })
        try TIFF.write16(doubleSize, to: tiffURL)
        let imported = try StackEngine.scanLights(tiffLights)
        guard let tiff = imported.first(where: { $0.url.lastPathComponent == tiffURL.lastPathComponent }),
              tiff.isTIFF, StackEngine.pattern(tiff, config).isEmpty,
              tiff.hdu.channels == 1, tiff.hdu.width == 2 * w else {
            return "TIFF input metadata or processed state is incorrect: \(imported.map { "\($0.url.lastPathComponent): \($0.hdu.width)×\($0.hdu.height), \($0.hdu.channels) channels" })"
        }
        var tiffFolders = folders
        tiffFolders[.lights] = tiffLights
        config.bayer = .rggb
        for drizzle in [false, true] {
            config.drizzle = drizzle
            let stacks = try StackEngine.run(folders: tiffFolders, output: out, options: config, status: { _ in })
            let header = try FITS.hdus(stacks[0].stack)[0]
            let scale = drizzle ? 2 : 1
            guard stacks.count == 1, header.frames == 2, header.width == w * scale,
                  header.height == h * scale, header.channels == 1 else {
                return "mixed-resolution TIFFs did not integrate on the reference grid"
            }
        }
        let differentLights = dir.appendingPathComponent("different-fits")
        try FileManager.default.createDirectory(at: differentLights, withIntermediateDirectories: false)
        try FITS.write(image, to: differentLights.appendingPathComponent("01-reference.fits"))
        var larger = doubleSize
        larger.header = image.header
        try FITS.write(larger, to: differentLights.appendingPathComponent("02-double.fits"))
        config.bayer = .auto
        config.drizzle = false
        let differentSubs = try StackEngine.run(folders: [.lights: differentLights], output: out,
                                                options: config, status: { _ in })
        let differentHeader = try FITS.hdus(differentSubs[0].stack)[0]
        guard differentSubs.count == 1, differentHeader.frames == 2, differentHeader.width == w,
              differentHeader.height == h else { return "mixed-resolution FITS subs did not integrate" }
        let external = dir.appendingPathComponent("external-reference.tiff")
        try FileManager.default.copyItem(at:tiffURL,to:external)
        try TIFF.write16(AstroImage(width:w,height:h,channels:1,fill:0.1),
                         to:tiffLights.appendingPathComponent("03-no-stars.tiff"))
        var stats: StackFrameStats?
        let referenced = try StackEngine.run(folders:tiffFolders,output:out,options:config,
                                             reference:external,status:{ if let frames = $0.frames { stats = frames } })
        let referencedHeader = try FITS.hdus(referenced[0].stack)[0]
        guard referencedHeader.width == 2*w, referencedHeader.height == 2*h, referencedHeader.frames == 2,
              stats?.total == 3, stats?.integrated == 2, stats?.excluded.count == 1,
              stats?.excluded.first?.reason == .stars else {
            return "external reference grid or frame rejection statistics are incorrect"
        }
        let included = try StackEngine.run(folders:tiffFolders,output:out,options:config,
                                           reference:tiffURL,status:{ _ in })
        let includedHeader = try FITS.hdus(included[0].stack)[0]
        guard includedHeader.frames == 2, includedHeader.width == 2*w else {
            return "the selected reference inside Light Frames did not contribute exactly once"
        }
        try FileManager.default.copyItem(at: tiffURL, to: lights.appendingPathComponent("mixed.tiff"))
        do {
            _ = try StackEngine.run(folders: folders, output: out, options: config, status: { _ in })
            return "a mixed FITS/TIFF folder was accepted"
        } catch ImageFileError.unsupported(let message) {
            guard message.contains("either FITS subs or TIFF stacks") else { return message }
        }
        for pattern in ["RGGB","BGGR","GRBG","GBRG"] {
            let code = pattern.map { $0 == "R" ? Float(1) : ($0 == "G" ? 2 : 3) }
            let mosaic = AstroImage(width:12,height:10,channels:1,pixels:(0..<120).map { code[((($0/12)&1)*2)+($0&1)] })
            let rgb = StackEngine.debayer(mosaic,pattern:pattern,xOffset:0,yOffset:0,flipped:false)
            for c in 0..<3 where !rgb.plane(c).allSatisfy({ $0 == Float(c+1) }) { return "incorrect Bayer channel for \(pattern)" }
        }
        // A single Bayer exposure must leave unsampled colors empty on the drizzle grid.
        let layout = StackEngine.BayerLayout(pattern: "GRBG", xOffset: 1, yOffset: 0, flipped: true, height: 4)
        let frame = StackEngine.DrizzleFrame(width: 4, height: 4, transform: StackEngine.identity,
                                             scale: [1,1,1], background: [0,0,0], reference: [0,0,0], bayer: layout)
        let mosaic: [Float] = [2,3,2,3, 1,2,1,2, 2,3,2,3, 1,2,1,2]
        for xStart in [0, 3] {
            let tile = StackEngine.DrizzleTile(x: xStart, y: 0, width: xStart == 0 ? 3 : 5, height: 8)
            var grid = [Float](repeating: 0, count: tile.plane * 6)
            mosaic.withUnsafeBufferPointer { source in
                grid.withUnsafeMutableBufferPointer { result in
                    StackEngine.depositDrizzle(source.baseAddress!, frame, channels: 3, drop: 1,
                                               tile: tile, separateSupport: true, into: result.baseAddress!)
                }
            }
            for y in 0..<tile.height {
                for x in 0..<tile.width {
                    let i = y * tile.width + x
                    let value = mosaic[(y / 2) * 4 + (x + xStart) / 2]
                    for c in 0..<3 {
                        let covered = value == Float(c + 1)
                        guard grid[(3+c)*tile.plane+i] == (covered ? 1 : 0),
                              covered ? grid[c*tile.plane+i] == value : grid[c*tile.plane+i].isNaN else {
                            return "CFA drizzle mixed channels or changed support at a tile edge"
                        }
                    }
                }
            }
        }
        return nil
    }

    private static func spccCalibration() -> String? {
        var measurements = (1...30).map { i -> (expected: Double, observed: Double) in
            let ratio = Double(i) / 15
            return (ratio, 0.1 + 1.2 * ratio + Double(i % 3 - 1) * 0.001)
        }
        measurements.append((1.5, 20))
        guard let gain = SPCC.whiteGain(measurements, whiteRatio: 1), abs(gain - 1 / 1.3) < 0.001
        else { return "The white-balance fit did not reject a bright outlier" }
        let sky: [Float] = [0.010, 0.020, 0.030]
        let gains: [Float] = [0.8, 1, 0.6]
        let img = AstroImage.fromPlanes(sky.map { level in Array(repeating: level, count: 255) + [1] },
                                        width: 16, height: 16)
        let offsets = SPCC.backgroundOffsets(img, gains: gains)
        return zip(zip(sky, gains), offsets).allSatisfy { abs($0.0.0 * $0.0.1 + $0.1 - 0.020) < 1e-6 }
            ? nil : "The sky offsets did not restore a common background"
    }

    private static func blindCatalogueRecords() throws -> String? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("nebulist-blind-\(UUID().uuidString).1476")
        defer { try? FileManager.default.removeItem(at: url) }
        var data = Data(repeating: 32, count: 110)
        data[109] = 5
        // Pack Sirius and a second star at the same declination but a different brightness.
        data.append(contentsOf: [255, 255, 255, 104, 7, 195, 6, 72, 215, 57])
        data.append(contentsOf: [255, 255, 255, 104, 20, 200, 6, 72, 215, 57])
        try data.write(to: url)
        let stars = try BlindCatalogue.readTile(url, limit: 2)
        guard stars.count == 2, abs(stars[0].ra - 101.2871493) < 0.0001,
              abs(stars[0].dec + 16.7161401) < 0.0001, stars[0].magnitude == 7,
              stars[1].ra > stars[0].ra, stars[1].magnitude == 20
        else { return "The packed RA, declination or magnitude was decoded incorrectly" }
        return nil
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
