// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Accelerate

/// Planar float image, values normally 0…1, rows stored top-down.
struct AstroImage {
    var width: Int
    var height: Int
    var channels: Int
    var pixels: [Float]
    /// Extra FITS header cards (80 characters each) carried from the source file.
    var header: [String] = []

    var planeSize: Int { width * height }

    init(width: Int, height: Int, channels: Int, pixels: [Float], header: [String] = []) {
        self.width = width
        self.height = height
        self.channels = channels
        self.pixels = pixels
        self.header = header
    }

    init(width: Int, height: Int, channels: Int, fill: Float = 0) {
        self.init(width: width, height: height, channels: channels,
                  pixels: [Float](repeating: fill, count: width * height * channels))
    }

    func plane(_ c: Int) -> [Float] {
        let n = planeSize
        return Array(pixels[(c * n)..<((c + 1) * n)])
    }

    static func fromPlanes(_ planes: [[Float]], width: Int, height: Int, header: [String] = []) -> AstroImage {
        var px: [Float] = []
        px.reserveCapacity(width * height * planes.count)
        for p in planes { px.append(contentsOf: p) }
        return AstroImage(width: width, height: height, channels: planes.count, pixels: px, header: header)
    }
}

enum ImageFileError: LocalizedError {
    case notFITS(String)
    case unsupported(String)
    case io(String)

    var errorDescription: String? {
        switch self {
        case .notFITS(let s): return LS("Not a FITS file: {0}", s)
        case .unsupported(let s): return LS("Unsupported image: {0}", s)
        case .io(let s): return s
        }
    }
}

// MARK: - FITS

enum FITS {
    private static let structural: Set<String> = [
        "SIMPLE", "BITPIX", "NAXIS", "NAXIS1", "NAXIS2", "NAXIS3", "EXTEND", "BZERO", "BSCALE",
        "DATAMIN", "DATAMAX", "ROWORDER", "END", "PCOUNT", "GCOUNT", "XTENSION", "EXTNAME",
    ]

    private static func keyword(_ card: String) -> String {
        String(card.prefix(8)).trimmingCharacters(in: .whitespaces)
    }

    private static func value(_ card: String) -> String? {
        let chars = Array(card)
        guard chars.count > 10, chars[8] == "=", chars[9] == " " else { return nil }
        let rest = String(chars[10...]).trimmingCharacters(in: .whitespaces)
        if rest.hasPrefix("'") {
            let inner = rest.dropFirst()
            if let end = inner.firstIndex(of: "'") {
                return String(inner[..<end]).trimmingCharacters(in: .whitespaces)
            }
            return String(inner)
        }
        if let slash = rest.firstIndex(of: "/") {
            return String(rest[..<slash]).trimmingCharacters(in: .whitespaces)
        }
        return rest
    }

    /// One header-data unit (the primary image or an IMAGE extension).
    struct HDU {
        let index: Int
        let cards: [String]
        let kv: [String: String]
        let dataOffset: Int
        let width: Int
        let height: Int
        let channels: Int
        let bitpix: Int
        /// A tile-compressed image (stored in a binary table).
        var compressed = false

        var isImage: Bool { width > 0 && height > 0 }
        /// The size the image stands for: a smooth image stored reduced (see `FITS.writeSmall`) is scaled
        /// back up to it when read.
        var fullWidth: Int { Int((kv["NEBFULLW"] ?? "").trimmingCharacters(in: .whitespaces)) ?? width }
        var fullHeight: Int { Int((kv["NEBFULLH"] ?? "").trimmingCharacters(in: .whitespaces)) ?? height }
        var filter: String { (kv["FILTER"] ?? "").trimmingCharacters(in: .whitespaces) }
        var extname: String { (kv["EXTNAME"] ?? "").trimmingCharacters(in: .whitespaces) }
        var frames: Int? { Int(kv["STACKCNT"] ?? "") }
        var exposure: Double? { Double(kv["EXPTIME"] ?? "") }
    }

    /// Lists every HDU in the file (headers only; the pixels are not read).
    static func hdus(_ url: URL) throws -> [HDU] {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        return try hdus(in: data, name: url.lastPathComponent)
    }

    private static func hdus(in data: Data, name: String) throws -> [HDU] {
        var result: [HDU] = []
        var offset = 0
        while offset + 2880 <= data.count && result.count < 32 {
            var cards: [String] = []
            var ended = false
            while !ended {
                guard offset + 2880 <= data.count else { break }
                for i in 0..<36 {
                    let s = offset + i * 80
                    let card = String(decoding: data[s..<(s + 80)], as: UTF8.self)
                    if keyword(card) == "END" { ended = true; break }
                    cards.append(card)
                }
                offset += 2880
            }
            guard ended else { break }
            if result.isEmpty {
                guard let first = cards.first, keyword(first) == "SIMPLE" else { throw ImageFileError.notFITS(name) }
            }
            var kv: [String: String] = [:]
            for c in cards { if let v = value(c) { kv[keyword(c)] = v } }
            let bitpix = Int(kv["BITPIX"] ?? "8") ?? 8
            let naxis = Int(kv["NAXIS"] ?? "0") ?? 0
            var dims: [Int] = []
            if naxis > 0 { for i in 1...naxis { dims.append(Int(kv["NAXIS\(i)"] ?? "0") ?? 0) } }
            let pcount = Int(kv["PCOUNT"] ?? "0") ?? 0
            let gcount = Int(kv["GCOUNT"] ?? "1") ?? 1
            let elements = dims.isEmpty ? 0 : dims.reduce(1, *)
            let bytes = (abs(bitpix) / 8) * (elements + pcount) * max(1, gcount)
            let isTable = (kv["XTENSION"] ?? "").uppercased().contains("TABLE")
            if isTable, (kv["ZIMAGE"] ?? "").uppercased() == "T" {
                // a tile-compressed image: its size is in the Z keywords
                let zn = Int(kv["ZNAXIS"] ?? "0") ?? 0
                var hdu = HDU(index: result.count, cards: cards, kv: kv, dataOffset: offset,
                              width: zn >= 2 ? Int(kv["ZNAXIS1"] ?? "0") ?? 0 : 0,
                              height: zn >= 2 ? Int(kv["ZNAXIS2"] ?? "0") ?? 0 : 0,
                              channels: zn >= 3 ? Int(kv["ZNAXIS3"] ?? "1") ?? 1 : 1,
                              bitpix: Int(kv["ZBITPIX"] ?? "0") ?? 0)
                hdu.compressed = true
                result.append(hdu)
            } else {
                result.append(HDU(index: result.count, cards: cards, kv: kv, dataOffset: offset,
                                  width: (!isTable && naxis >= 2) ? dims[0] : 0,
                                  height: (!isTable && naxis >= 2) ? dims[1] : 0,
                                  channels: naxis >= 3 ? dims[2] : 1,
                                  bitpix: bitpix))
            }
            offset += ((bytes + 2879) / 2880) * 2880
        }
        guard !result.isEmpty else { throw ImageFileError.notFITS(name) }
        return result
    }

    /// Reads one image HDU (index 0 = primary). Extension images also get the primary header's cards.
    /// `normalize: false` keeps the values exactly as stored (for copying a file losslessly).
    static func read(_ url: URL, hdu index: Int = 0, normalize: Bool = true) throws -> AstroImage {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        let list = try hdus(in: data, name: url.lastPathComponent)
        guard index < list.count else { throw ImageFileError.unsupported(LS("{0} has no image #{1}", url.lastPathComponent, index + 1)) }
        var hdu = list[index]
        // A primary HDU without pixels (NAXIS = 0) is common: use the first image extension instead.
        if index == 0 && !hdu.isImage, let firstImage = list.first(where: { $0.isImage }) { hdu = firstImage }
        guard hdu.isImage else { throw ImageFileError.unsupported(LS("missing image size in {0}", url.lastPathComponent)) }

        let kv = hdu.kv
        let bitpix = hdu.bitpix
        let w = hdu.width, h = hdu.height, c = hdu.channels
        guard c == 1 || c == 3 else {
            throw ImageFileError.unsupported(LS("{0} channels (expected 1 or 3) in {1}", c, url.lastPathComponent))
        }
        let bscale = Float(kv["BSCALE"] ?? "1") ?? 1
        let bzero = Float(kv["BZERO"] ?? "0") ?? 0
        let bytes = abs(bitpix) / 8
        let count = w * h * c
        guard [8, 16, 32, -32, -64].contains(bitpix) else {
            throw ImageFileError.unsupported(LS("BITPIX {0}", bitpix))
        }
        let offset = hdu.dataOffset
        guard hdu.compressed || data.count >= offset + count * bytes else {
            throw ImageFileError.io(LS("{0} is truncated", url.lastPathComponent))
        }

        // FITS default row order is bottom-up; stored top-down internally (flipped while converting).
        let topDown = (kv["ROWORDER"] ?? "").uppercased().contains("TOP")
        let dataOffset = offset
        var px: [Float]
        if hdu.compressed {
            let raw = try decodeCompressed(data, hdu, name: url.lastPathComponent)
            if topDown {
                px = raw
            } else {
                px = raw
                flipRows(&px, width: w, height: h, channels: c)
            }
        } else {
        // big-endian samples to floats, rows in parallel
        px = [Float](unsafeUninitializedCapacity: count) { buf, initialized in
            guard let o = buf.baseAddress else { initialized = 0; return }
            data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                guard let start = raw.baseAddress else { return }
                let base = start.advanced(by: dataOffset)
                Par.rows(c * h) { rows in
                    for row in rows {
                        let plane = row / h, y = row % h
                        let src = row * w
                        let dst = plane * w * h + (topDown ? y : h - 1 - y) * w
                        switch bitpix {
                        case 8:
                            for x in 0..<w { o[dst + x] = Float(base.load(fromByteOffset: src + x, as: UInt8.self)) * bscale + bzero }
                        case 16:
                            for x in 0..<w {
                                let u = UInt16(bigEndian: base.loadUnaligned(fromByteOffset: (src + x) * 2, as: UInt16.self))
                                o[dst + x] = Float(Int16(bitPattern: u)) * bscale + bzero
                            }
                        case 32:
                            for x in 0..<w {
                                let u = UInt32(bigEndian: base.loadUnaligned(fromByteOffset: (src + x) * 4, as: UInt32.self))
                                o[dst + x] = Float(Int32(bitPattern: u)) * bscale + bzero
                            }
                        case -32:
                            for x in 0..<w {
                                let u = UInt32(bigEndian: base.loadUnaligned(fromByteOffset: (src + x) * 4, as: UInt32.self))
                                o[dst + x] = Float(bitPattern: u) * bscale + bzero
                            }
                        default: // -64
                            for x in 0..<w {
                                let u = UInt64(bigEndian: base.loadUnaligned(fromByteOffset: (src + x) * 8, as: UInt64.self))
                                o[dst + x] = Float(Double(bitPattern: u)) * bscale + bzero
                            }
                        }
                    }
                }
            }
            initialized = count
        }
        }

        if normalize {
            // Normalize to 0…1.
            var maxV: Float = 0
            var minV: Float = 0
            vDSP_maxv(px, 1, &maxV, vDSP_Length(count))
            vDSP_minv(px, 1, &minV, vDSP_Length(count))
            var scale: Float = 1
            if bitpix > 0 {
                let full = Float((1 << UInt(bitpix)) - 1)
                scale = maxV > 1.0 ? (maxV <= full ? full : maxV) : 1
            } else if maxV > 1.0 {
                scale = maxV
            }
            px.withUnsafeMutableBufferPointer { buf in
                guard let p = buf.baseAddress else { return }
                if scale != 1 {
                    var s = 1 / scale
                    vDSP_vsmul(p, 1, &s, p, 1, vDSP_Length(count))
                }
                var lo: Float = 0
                var hi: Float = 1
                vDSP_vclip(p, 1, &lo, &hi, p, 1, vDSP_Length(count))
            }
        }

        // Header to carry: the primary's cards first (for extensions), then this HDU's own.
        var carried: [String] = []
        let skipFromPrimary: Set<String> = ["FILTER", "EXPTIME", "STACKCNT", "EXTNAME"]
        if hdu.index > 0, let primary = list.first {
            carried += primary.cards.filter { !structural.contains(keyword($0)) && !skipFromPrimary.contains(keyword($0)) && !keyword($0).isEmpty }
        }
        carried += hdu.cards.filter {
            !structural.contains(keyword($0)) && !keyword($0).isEmpty
                && !(hdu.compressed && compressionKeywords.contains(keyword($0)))
        }
        let img = AstroImage(width: w, height: h, channels: c, pixels: px,
                             header: carried.filter { !["NEBFULLW", "NEBFULLH"].contains(keyword($0)) })
        // stored reduced (a smooth background model or survey): scaled back up to its full size
        if hdu.fullWidth != w || hdu.fullHeight != h, hdu.fullWidth > 0, hdu.fullHeight > 0 {
            return enlarge(img, to: hdu.fullWidth, hdu.fullHeight)
        }
        return img
    }

    /// Writes a smooth image (a background model, the reference survey: both worked out at about 512 px)
    /// at 1/`factor` of its size; reading it gives the full size again. About 1/64 of the space.
    static func writeSmall(_ img: AstroImage, to url: URL, factor: Int = 8, history: [String] = []) throws {
        let f = max(1, factor)
        let w2 = max(1, (img.width + f - 1) / f), h2 = max(1, (img.height + f - 1) / f)
        var small = AstroImage(width: w2, height: h2, channels: img.channels)
        let n = img.planeSize, n2 = w2 * h2
        img.pixels.withUnsafeBufferPointer { src in
            small.pixels.withUnsafeMutableBufferPointer { dst in
                guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                for c in 0..<img.channels {
                    Par.ranges(h2) { rows in
                        for y2 in rows {
                            let y0 = y2 * f, y1 = min(img.height, y0 + f)
                            for x2 in 0..<w2 {
                                let x0 = x2 * f, x1 = min(img.width, x0 + f)
                                var sum: Float = 0
                                for y in y0..<y1 { for x in x0..<x1 { sum += s[c * n + y * img.width + x] } }
                                d[c * n2 + y2 * w2 + x2] = sum / Float((y1 - y0) * (x1 - x0))
                            }
                        }
                    }
                }
            }
        }
        small.header = img.header.filter { !["NEBFULLW", "NEBFULLH"].contains(keyword($0)) }
            + [card("NEBFULLW", "\(img.width)", "full width (stored reduced: a smooth image)"),
               card("NEBFULLH", "\(img.height)", "full height (stored reduced: a smooth image)")]
        try write(small, to: url, history: history)
    }

    /// Bilinear enlargement to `w` × `h` (pixel centres aligned).
    static func enlarge(_ img: AstroImage, to w: Int, _ h: Int) -> AstroImage {
        var out = AstroImage(width: w, height: h, channels: img.channels)
        out.header = img.header
        let sw = img.width, sh = img.height, n = img.planeSize, n2 = w * h
        let sx = Float(sw) / Float(w), sy = Float(sh) / Float(h)
        img.pixels.withUnsafeBufferPointer { src in
            out.pixels.withUnsafeMutableBufferPointer { dst in
                guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                for c in 0..<img.channels {
                    Par.ranges(h) { rows in
                        for y in rows {
                            let fy = max(0, min(Float(sh - 1), (Float(y) + 0.5) * sy - 0.5))
                            let y0 = Int(fy), y1 = min(sh - 1, y0 + 1), ty = fy - Float(y0)
                            for x in 0..<w {
                                let fx = max(0, min(Float(sw - 1), (Float(x) + 0.5) * sx - 0.5))
                                let x0 = Int(fx), x1 = min(sw - 1, x0 + 1), tx = fx - Float(x0)
                                let a = s[c * n + y0 * sw + x0], b = s[c * n + y0 * sw + x1]
                                let p = s[c * n + y1 * sw + x0], q = s[c * n + y1 * sw + x1]
                                let top = a + (b - a) * tx, bottom = p + (q - p) * tx
                                d[c * n2 + y * w + x] = top + (bottom - top) * ty
                            }
                        }
                    }
                }
            }
        }
        return out
    }

    /// Header cards of every HDU (pixels are not read).
    static func headerCards(_ url: URL) -> [String] {
        ((try? hdus(url)) ?? []).flatMap(\.cards)
    }

    /// Size of the first image in the file: (width, height, channels).
    static func dimensions(_ url: URL) -> (Int, Int, Int)? {
        guard let list = try? hdus(url), let img = list.first(where: { $0.isImage }) else { return nil }
        return (img.fullWidth, img.fullHeight, img.channels)
    }

    static func flipRows(_ px: inout [Float], width: Int, height: Int, channels: Int) {
        px.withUnsafeMutableBufferPointer { buf in
            var tmp = [Float](repeating: 0, count: width)
            for c in 0..<channels {
                let base = c * width * height
                for y in 0..<(height / 2) {
                    let a = base + y * width
                    let b = base + (height - 1 - y) * width
                    for x in 0..<width { tmp[x] = buf[a + x] }
                    for x in 0..<width { buf[a + x] = buf[b + x] }
                    for x in 0..<width { buf[b + x] = tmp[x] }
                }
            }
        }
    }

    static func card(_ key: String, _ value: String, _ comment: String = "") -> String {
        var s = key.padding(toLength: 8, withPad: " ", startingAt: 0) + "= "
        // Strings start in column 11; numbers and logicals are right-justified to column 30.
        let v = value.hasPrefix("'") ? value
            : (value.count < 20 ? String(repeating: " ", count: 20 - value.count) + value : value)
        s += v
        if !comment.isEmpty { s += " / " + comment }
        return pad80(s)
    }

    static func pad80(_ s: String) -> String {
        let ascii = String(s.unicodeScalars.map { $0.isASCII ? Character($0) : "?" })
        if ascii.count >= 80 { return String(ascii.prefix(80)) }
        return ascii.padding(toLength: 80, withPad: " ", startingAt: 0)
    }

    /// Writes 32-bit float FITS, rows top-down (declared with ROWORDER).
    static func write(_ img: AstroImage, to url: URL, history: [String] = []) throws {
        var cards: [String] = []
        cards.append(card("SIMPLE", "T", LS("conforms to FITS standard")))
        cards.append(card("BITPIX", "-32", LS("32-bit floating point")))
        cards.append(card("NAXIS", img.channels == 1 ? "2" : "3"))
        cards.append(card("NAXIS1", "\(img.width)"))
        cards.append(card("NAXIS2", "\(img.height)"))
        if img.channels > 1 { cards.append(card("NAXIS3", "\(img.channels)")) }
        cards.append(card("ROWORDER", "'TOP-DOWN'", LS("order of the rows in the image array")))
        for c in img.header { cards.append(pad80(c)) }
        for h in history { cards.append(pad80("HISTORY " + h)) }
        cards.append(pad80("END"))
        while cards.count % 36 != 0 { cards.append(String(repeating: " ", count: 80)) }

        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: url) else {
            throw ImageFileError.io(LS("Cannot write {0}", url.path))
        }
        defer { try? fh.close() }
        fh.write(cards.joined().data(using: .ascii) ?? Data())

        // Write the pixel data in chunks of rows (big-endian floats).
        let rowsPerChunk = max(1, 16_000_000 / max(1, img.width))
        let n = img.planeSize
        var written = 0
        img.pixels.withUnsafeBufferPointer { src in
            for c in 0..<img.channels {
                var y = 0
                while y < img.height {
                    let rows = min(rowsPerChunk, img.height - y)
                    let start = c * n + y * img.width
                    let len = rows * img.width
                    var chunk = Data(count: len * 4)
                    chunk.withUnsafeMutableBytes { dst in
                        guard let p = dst.bindMemory(to: UInt32.self).baseAddress, let sp = src.baseAddress else { return }
                        // to big-endian in parallel
                        Par.ranges(len) { r in for i in r { p[i] = sp[start + i].bitPattern.bigEndian } }
                    }
                    fh.write(chunk)
                    written += len * 4
                    y += rows
                }
            }
        }
        let rem = written % 2880
        if rem != 0 { fh.write(Data(count: 2880 - rem)) }
    }
}

// MARK: - TIFF (for SyQon Starless, which reads TIFF/PNG)

/// File types that can be loaded as stacks.
enum StackFile {
    static let fitsExtensions: Set<String> = ["fits", "fit", "fts"]
    static let tiffExtensions: Set<String> = ["tif", "tiff"]
    static let xisfExtensions: Set<String> = ["xisf"]
    static var extensions: Set<String> { fitsExtensions.union(tiffExtensions).union(xisfExtensions) }

    static func isStack(_ url: URL) -> Bool { extensions.contains(url.pathExtension.lowercased()) }
    static func isTIFF(_ url: URL) -> Bool { tiffExtensions.contains(url.pathExtension.lowercased()) }
    static func isXISF(_ url: URL) -> Bool { xisfExtensions.contains(url.pathExtension.lowercased()) }

    /// For open panels.
    static var contentTypes: [UTType] { extensions.sorted().compactMap { UTType(filenameExtension: $0) } }
}

enum TIFF {
    /// Size and number of planes of a TIFF, from its properties (without decoding the pixels).
    static func info(_ url: URL) -> (width: Int, height: Int, planes: Int, bits: Int, float: Bool)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let model = p[kCGImagePropertyColorModel] as? String
        let planes = model == (kCGImagePropertyColorModelGray as String) ? 1 : 3
        let bits = p[kCGImagePropertyDepth] as? Int ?? 16
        let isFloat = (p[kCGImagePropertyIsFloat] as? Bool) ?? false
        return (w, h, planes, bits, isFloat)
    }

    /// A stack saved as TIFF (8/16/32-bit integer or 32-bit float, grey or RGB), read at full precision:
    /// grey stays one plane, values 0…1. TIFFs carry no FITS header (no filter, exposure or position).
    static func readStack(_ url: URL) throws -> AstroImage {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw ImageFileError.io(LS("Cannot read {0}", url.lastPathComponent))
        }
        let w = cg.width, h = cg.height, n = w * h
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        let floatInfo = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        if cg.colorSpace?.model == .monochrome {
            // drawn in the image's own grey space: no conversion
            let space = cg.colorSpace ?? CGColorSpaceCreateDeviceGray()
            var buf = [Float](repeating: 0, count: n)
            let ok = buf.withUnsafeMutableBytes { raw -> Bool in
                guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 32,
                                          bytesPerRow: w * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue | floatInfo) else { return false }
                ctx.interpolationQuality = .none
                ctx.draw(cg, in: rect)
                return true
            }
            if ok { return AstroImage(width: w, height: h, channels: 1, pixels: buf) }
        }
        let space = (cg.colorSpace?.model == .rgb ? cg.colorSpace : nil) ?? CGColorSpaceCreateDeviceRGB()
        var buf = [Float](repeating: 0, count: n * 4)
        var drawn = false
        for alpha in [CGImageAlphaInfo.noneSkipLast, .premultipliedLast] where !drawn {
            drawn = buf.withUnsafeMutableBytes { raw -> Bool in
                guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 32,
                                          bytesPerRow: w * 16, space: space, bitmapInfo: alpha.rawValue | floatInfo) else { return false }
                ctx.interpolationQuality = .none
                ctx.draw(cg, in: rect)
                return true
            }
        }
        guard drawn else { return try read(url) }   // 16-bit fallback
        let grey = cg.colorSpace?.model == .monochrome
        var out = AstroImage(width: w, height: h, channels: grey ? 1 : 3)
        out.pixels.withUnsafeMutableBufferPointer { dst in
            for i in 0..<n {
                if grey {
                    dst[i] = buf[i * 4]
                } else {
                    dst[i] = buf[i * 4]
                    dst[n + i] = buf[i * 4 + 1]
                    dst[2 * n + i] = buf[i * 4 + 2]
                }
            }
        }
        return out
    }

    /// Baseline uncompressed 16-bit TIFF (RGB or grayscale), little endian, one strip.
    static func write16(_ img: AstroImage, to url: URL) throws {
        let spp = img.channels == 1 ? 1 : 3
        let w = img.width, h = img.height
        let entryCount = 10
        let ifdOffset = 8
        let ifdSize = 2 + entryCount * 12 + 4
        let bpsOffset = ifdOffset + ifdSize
        let dataOffset = bpsOffset + (spp == 3 ? 6 : 0)
        let dataBytes = w * h * spp * 2
        guard dataOffset + dataBytes < Int(UInt32.max) else {
            throw ImageFileError.unsupported(LS("image too large for TIFF"))
        }

        var head = Data()
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; withUnsafeBytes(of: &x) { head.append(contentsOf: $0) } }
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { head.append(contentsOf: $0) } }
        func entry(_ tag: Int, _ type: Int, _ count: Int, _ value: Int) {
            u16(tag); u16(type); u32(count)
            if type == 3 && count == 1 { u16(value); u16(0) } else { u32(value) }
        }
        head.append(contentsOf: [0x49, 0x49]) // "II"
        u16(42)
        u32(ifdOffset)
        u16(entryCount)
        entry(256, 4, 1, w)                                   // ImageWidth
        entry(257, 4, 1, h)                                   // ImageLength
        if spp == 3 { entry(258, 3, 3, bpsOffset) } else { entry(258, 3, 1, 16) } // BitsPerSample
        entry(259, 3, 1, 1)                                   // Compression: none
        entry(262, 3, 1, spp == 3 ? 2 : 1)                    // Photometric: RGB / BlackIsZero
        entry(273, 4, 1, dataOffset)                          // StripOffsets
        entry(277, 3, 1, spp)                                 // SamplesPerPixel
        entry(278, 4, 1, h)                                   // RowsPerStrip
        entry(279, 4, 1, dataBytes)                           // StripByteCounts
        entry(284, 3, 1, 1)                                   // PlanarConfiguration: chunky
        u32(0)                                                // no next IFD
        if spp == 3 { u16(16); u16(16); u16(16) }

        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: url) else { throw ImageFileError.io(LS("Cannot write {0}", url.path)) }
        defer { try? fh.close() }
        fh.write(head)

        let n = img.planeSize
        img.pixels.withUnsafeBufferPointer { src in
            var row = Data(count: w * spp * 2)
            for y in 0..<h {
                row.withUnsafeMutableBytes { dst in
                    let p = dst.bindMemory(to: UInt16.self)
                    for x in 0..<w {
                        for c in 0..<spp {
                            let raw = src[c * n + y * w + x]
                            let v: Float = raw.isFinite ? raw : 0
                            let q = UInt16(max(Float(0), min(Float(65535), (v * 65535).rounded())))
                            p[x * spp + c] = q.littleEndian
                        }
                    }
                }
                fh.write(row)
            }
        }
    }

    /// Reads any TIFF/PNG that ImageIO understands into a 3-channel float image.
    static func read(_ url: URL) throws -> AstroImage {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw ImageFileError.io(LS("Cannot read {0}", url.lastPathComponent))
        }
        let w = cg.width, h = cg.height
        // Draw in the image's own RGB color space so no color conversion happens.
        let space = (cg.colorSpace?.model == .rgb ? cg.colorSpace : nil) ?? CGColorSpaceCreateDeviceRGB()
        let attempts: [(UInt32, Bool)] = [
            (CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue, true),
            (CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue, true),
            (CGImageAlphaInfo.noneSkipLast.rawValue, false),
            (CGImageAlphaInfo.premultipliedLast.rawValue, false),
        ]
        var buf = [UInt16](repeating: 0, count: w * h * 4)
        var little = true
        var drawn = false
        for (info, isLittle) in attempts where !drawn {
            drawn = buf.withUnsafeMutableBytes { raw -> Bool in
                guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 16,
                                          bytesPerRow: w * 8, space: space, bitmapInfo: info) else { return false }
                ctx.interpolationQuality = .none
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            little = isLittle
        }
        guard drawn else { throw ImageFileError.io(LS("Cannot decode {0}", url.lastPathComponent)) }
        var out = AstroImage(width: w, height: h, channels: 3)
        let n = w * h
        let k: Float = 1.0 / 65535.0
        out.pixels.withUnsafeMutableBufferPointer { dst in
            for i in 0..<n {
                for c in 0..<3 {
                    let v = buf[i * 4 + c]
                    let u = little ? UInt16(littleEndian: v) : UInt16(bigEndian: v)
                    dst[c * n + i] = Float(u) * k
                }
            }
        }
        return out
    }
}
