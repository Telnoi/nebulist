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

// MARK: - XISF (PixInsight's image format), read only
//
// Written from the published XISF 1.0 specification (pixinsight.com/xisf). A file starts with
// "XISF0100", the XML header's length (UInt32, little-endian) and 4 reserved bytes, then the XML header;
// each <Image> points at its pixels with location="attachment:offset:size". Pixels are stored top row
// first, planar (one channel after the other) unless pixelStorage="Normal" (interleaved), little-endian
// unless byteOrder="big". Data blocks may be compressed (zlib, lz4, lz4hc; zstd is not available on
// macOS), optionally byte-shuffled ("+sh"), optionally in sub-blocks. The FITS keywords an XISF file
// carries become the image's header cards, so filter, exposure and sky position are found as in FITS.

enum XISF {
    /// One image of an XISF file (its header only).
    struct ImageInfo {
        let index: Int
        let width: Int
        let height: Int
        let channels: Int
        let sampleFormat: String
        let bounds: (Float, Float)?
        let planar: Bool
        let bigEndian: Bool
        let offset: Int
        let size: Int
        let compression: String?
        let subblocks: [(compressed: Int, uncompressed: Int)]
        let keywords: [(name: String, value: String, comment: String)]
        let colorFilter: String?

        func keyword(_ name: String) -> String? {
            keywords.first { $0.name.uppercased() == name }.map { XISF.unquoted($0.value) }
        }
        var filter: String { keyword("FILTER") ?? "" }
        var frames: Int? { keyword("STACKCNT").flatMap { Int($0) } ?? keyword("NCOMBINE").flatMap { Int($0) } }
        var exposure: Double? { keyword("EXPTIME").flatMap { Double($0) } ?? keyword("EXPOSURE").flatMap { Double($0) } }

        /// The keywords as 80-character FITS header cards.
        var cards: [String] {
            keywords.compactMap { k -> String? in
                let name = k.name.uppercased()
                guard !name.isEmpty, name.count <= 8, !["SIMPLE", "BITPIX", "NAXIS", "NAXIS1", "NAXIS2", "NAXIS3",
                                                         "EXTEND", "BZERO", "BSCALE", "END"].contains(name) else { return nil }
                if name == "COMMENT" || name == "HISTORY" { return FITS.pad80(name.padding(toLength: 8, withPad: " ", startingAt: 0) + k.comment) }
                return FITS.card(name, k.value.isEmpty ? "''" : k.value, k.comment)
            }
        }
    }

    enum Failure: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
    }

    static func isXISF(_ url: URL) -> Bool { url.pathExtension.lowercased() == "xisf" }

    /// The images in the file (headers only; the pixels are not read).
    static func images(_ url: URL) throws -> [ImageInfo] {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        let head = try fh.read(upToCount: 16) ?? Data()
        guard head.count == 16, String(decoding: head.prefix(8), as: UTF8.self) == "XISF0100" else {
            throw Failure.message(LS("{0} is not an XISF 1.0 file.", url.lastPathComponent))
        }
        let length = Int(head[8]) | Int(head[9]) << 8 | Int(head[10]) << 16 | Int(head[11]) << 24
        guard length > 0, length < 256 << 20 else { throw Failure.message(LS("{0} has no readable XISF header.", url.lastPathComponent)) }
        let xml = try fh.read(upToCount: length) ?? Data()
        guard xml.count == length else { throw ImageFileError.io(LS("{0} is truncated", url.lastPathComponent)) }
        let parser = HeaderParser()
        let p = XMLParser(data: xml)
        p.delegate = parser
        guard p.parse() else {
            throw Failure.message(LS("The XISF header of {0} could not be read ({1}).", url.lastPathComponent,
                                     p.parserError?.localizedDescription ?? "?"))
        }
        return parser.images
    }

    /// The images as FITS header units (keywords and size), so XISF stacks are recognised like FITS ones.
    static func hdus(_ url: URL) throws -> [FITS.HDU] {
        try images(url).map { i in
            var kv: [String: String] = [:]
            for k in i.keywords where !k.name.isEmpty { kv[k.name.uppercased()] = unquoted(k.value) }
            if let cfa = i.colorFilter, kv["BAYERPAT"] == nil { kv["BAYERPAT"] = cfa }
            let bitpix: Int
            switch i.sampleFormat {
            case "UInt8": bitpix = 8
            case "UInt16": bitpix = 16
            case "UInt32": bitpix = 32
            case "Float64": bitpix = -64
            default: bitpix = -32
            }
            return FITS.HDU(index: i.index, cards: i.cards, kv: kv, dataOffset: i.offset, width: i.width,
                            height: i.height, channels: i.channels, bitpix: bitpix)
        }
    }

    /// Reads one image (0…1, top row first, planes one after the other), like FITS.read.
    static func read(_ url: URL, index: Int = 0, normalize: Bool = true) throws -> AstroImage {
        let list = try images(url)
        guard !list.isEmpty else { throw ImageFileError.unsupported(LS("{0} has no image", url.lastPathComponent)) }
        guard let info = list.first(where: { $0.index == index }) ?? (index == 0 ? list.first : nil) else {
            throw ImageFileError.unsupported(LS("{0} has no image #{1}", url.lastPathComponent, index + 1))
        }
        let w = info.width, h = info.height, c = info.channels
        guard c == 1 || c == 3 else {
            throw ImageFileError.unsupported(LS("{0} channels (expected 1 or 3) in {1}", c, url.lastPathComponent))
        }
        let itemSize: Int
        switch info.sampleFormat {
        case "UInt8": itemSize = 1
        case "UInt16": itemSize = 2
        case "UInt32", "Float32": itemSize = 4
        case "Float64": itemSize = 8
        default: throw ImageFileError.unsupported(LS("XISF sample format {0}", info.sampleFormat))
        }
        let count = w * h * c
        // the stored block
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        try fh.seek(toOffset: UInt64(info.offset))
        let block = try fh.read(upToCount: info.size) ?? Data()
        guard block.count == info.size else { throw ImageFileError.io(LS("{0} is truncated", url.lastPathComponent)) }
        let raw = try decompress(block, info: info, expected: count * itemSize, name: url.lastPathComponent)
        guard raw.count >= count * itemSize else { throw ImageFileError.io(LS("{0} is truncated", url.lastPathComponent)) }

        // samples to floats, planar
        var px = [Float](repeating: 0, count: count)
        let big = info.bigEndian, planar = info.planar, fmt = info.sampleFormat
        let kind = ["UInt8": 0, "UInt16": 1, "UInt32": 2, "Float32": 3][fmt] ?? 4
        raw.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
            guard let base = src.baseAddress else { return }
            px.withUnsafeMutableBufferPointer { dst in
                Par.ranges(count) { r in
                    for i in r {
                        let o = i * itemSize
                        var v: Float
                        switch kind {
                        case 0: v = Float(base.load(fromByteOffset: o, as: UInt8.self))
                        case 1:
                            let u = base.loadUnaligned(fromByteOffset: o, as: UInt16.self)
                            v = Float(big ? UInt16(bigEndian: u) : UInt16(littleEndian: u))
                        case 2:
                            let u = base.loadUnaligned(fromByteOffset: o, as: UInt32.self)
                            v = Float(big ? UInt32(bigEndian: u) : UInt32(littleEndian: u))
                        case 3:
                            let u = base.loadUnaligned(fromByteOffset: o, as: UInt32.self)
                            v = Float(bitPattern: big ? UInt32(bigEndian: u) : UInt32(littleEndian: u))
                        default:
                            let u = base.loadUnaligned(fromByteOffset: o, as: UInt64.self)
                            v = Float(Double(bitPattern: big ? UInt64(bigEndian: u) : UInt64(littleEndian: u)))
                        }
                        if !v.isFinite { v = 0 }
                        // interleaved (R G B R G B…) → planes
                        let d = planar ? i : (i % c) * w * h + i / c
                        dst[d] = v
                    }
                }
            }
        }

        if normalize {
            var lo: Float = 0, hi: Float = 1
            switch fmt {
            case "UInt8": hi = 255
            case "UInt16": hi = 65535
            case "UInt32": hi = Float(UInt32.max)
            default:
                if let b = info.bounds, b.1 > b.0 { lo = b.0; hi = b.1 } else {
                    hi = max(1, px.max() ?? 1)
                }
            }
            let span = max(1e-30, hi - lo)
            px.withUnsafeMutableBufferPointer { b in
                Par.ranges(count) { r in for i in r { b[i] = min(1, max(0, (b[i] - lo) / span)) } }
            }
        }
        var cards = info.cards
        if let cfa = info.colorFilter, !cards.contains(where: { $0.hasPrefix("BAYERPAT") }) {
            cards.append(FITS.card("BAYERPAT", "'\(cfa)'", "from the XISF colour filter array"))
        }
        return AstroImage(width: w, height: h, channels: c, pixels: px, header: cards)
    }

    // MARK: Data blocks

    private static func decompress(_ block: Data, info: ImageInfo, expected: Int, name: String) throws -> Data {
        guard let spec = info.compression, !spec.isEmpty else { return block }
        let parts = spec.split(separator: ":").map(String.init)
        var codec = parts[0].lowercased()
        let shuffled = codec.hasSuffix("+sh")
        if shuffled { codec = String(codec.dropLast(3)) }
        let total = parts.count > 1 ? Int(parts[1]) ?? expected : expected
        let item = parts.count > 2 ? Int(parts[2]) ?? 1 : 1
        let algorithm: compression_algorithm
        switch codec {
        case "zlib": algorithm = COMPRESSION_ZLIB
        case "lz4", "lz4hc": algorithm = COMPRESSION_LZ4_RAW
        case "zstd":
            throw Failure.message(LS("{0} is compressed with Zstandard, which macOS cannot read. Save it in PixInsight without compression, or with zlib or LZ4.", name))
        default:
            throw Failure.message(LS("{0} uses the unknown compression {1}.", name, codec))
        }
        let blocks = info.subblocks.isEmpty ? [(block.count, total)] : info.subblocks.map { ($0.compressed, $0.uncompressed) }
        var out = Data(capacity: total)
        var pos = 0
        for (csize, usize) in blocks {
            guard pos + csize <= block.count else { throw ImageFileError.io(LS("{0} is truncated", name)) }
            var piece = block.subdata(in: pos..<(pos + csize))
            pos += csize
            // zlib blocks carry a 2-byte zlib header and an Adler-32 trailer around the raw deflate data
            if codec == "zlib", piece.count > 6 { piece = piece.subdata(in: 2..<(piece.count - 4)) }
            var dst = Data(count: usize)
            let n = dst.withUnsafeMutableBytes { (d: UnsafeMutableRawBufferPointer) -> Int in
                piece.withUnsafeBytes { (s: UnsafeRawBufferPointer) -> Int in
                    guard let db = d.bindMemory(to: UInt8.self).baseAddress,
                          let sb = s.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_decode_buffer(db, usize, sb, piece.count, nil, algorithm)
                }
            }
            guard n == usize else {
                throw Failure.message(LS("{0}: a compressed block could not be unpacked ({1}).", name, codec))
            }
            out.append(dst)
        }
        return shuffled ? unshuffle(out, item: item) : out
    }

    /// Undoes byte shuffling: the first bytes of every item, then all second bytes, and so on.
    static func unshuffle(_ d: Data, item: Int) -> Data {
        guard item > 1 else { return d }
        let n = d.count / item
        var out = Data(count: d.count)
        d.withUnsafeBytes { (s: UnsafeRawBufferPointer) in
            out.withUnsafeMutableBytes { (o: UnsafeMutableRawBufferPointer) in
                guard let sb = s.bindMemory(to: UInt8.self).baseAddress,
                      let ob = o.bindMemory(to: UInt8.self).baseAddress else { return }
                for b in 0..<item {
                    let from = sb + b * n
                    for i in 0..<n { ob[i * item + b] = from[i] }
                }
                // bytes left over (not a whole item) stay where they are
                for i in (n * item)..<d.count { ob[i] = sb[i] }
            }
        }
        return out
    }

    static func unquoted(_ v: String) -> String {
        var t = v.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("'") {
            t = String(t.dropFirst())
            if t.hasSuffix("'") { t = String(t.dropLast()) }
            t = t.replacingOccurrences(of: "''", with: "'")
        }
        return t.trimmingCharacters(in: .whitespaces)
    }

    // MARK: Header

    private final class HeaderParser: NSObject, XMLParserDelegate {
        var images: [ImageInfo] = []
        private var current: [String: String]?
        private var keywords: [(String, String, String)] = []
        private var cfa: String?
        private var count = 0

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes a: [String: String]) {
            let local = name.split(separator: ":").last.map(String.init) ?? name
            switch local {
            case "Image":
                current = a
                keywords = []
                cfa = nil
            case "FITSKeyword" where current != nil:
                keywords.append((a["name"] ?? "", a["value"] ?? "", a["comment"] ?? ""))
            case "ColorFilterArray" where current != nil:
                if let p = a["pattern"]?.uppercased(), ["RGGB", "BGGR", "GRBG", "GBRG"].contains(p) { cfa = p }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            let local = name.split(separator: ":").last.map(String.init) ?? name
            guard local == "Image", let a = current else { return }
            defer { current = nil; count += 1 }
            let g = (a["geometry"] ?? "").split(separator: ":").compactMap { Int($0) }
            let loc = (a["location"] ?? "").split(separator: ":").map(String.init)
            guard g.count >= 2, loc.count == 3, loc[0] == "attachment", let off = Int(loc[1]), let size = Int(loc[2]) else { return }
            let channels = g.count >= 3 ? g[2] : 1
            var bounds: (Float, Float)?
            let b = (a["bounds"] ?? "").split(separator: ":").compactMap { Float($0) }
            if b.count == 2 { bounds = (b[0], b[1]) }
            // sub-blocks: "c1,u1:c2,u2…"
            var subs: [(Int, Int)] = []
            for pair in (a["subblocks"] ?? "").split(separator: ":") {
                let v = pair.split(separator: ",").compactMap { Int($0) }
                if v.count == 2 { subs.append((v[0], v[1])) }
            }
            images.append(ImageInfo(index: count, width: g[0], height: g[1], channels: channels,
                                    sampleFormat: a["sampleFormat"] ?? "UInt16", bounds: bounds,
                                    planar: (a["pixelStorage"] ?? "Planar").lowercased() != "normal",
                                    bigEndian: (a["byteOrder"] ?? "little").lowercased() == "big",
                                    offset: off, size: size, compression: a["compression"],
                                    subblocks: subs.map { (compressed: $0.0, uncompressed: $0.1) },
                                    keywords: keywords.map { (name: $0.0, value: $0.1, comment: $0.2) },
                                    colorFilter: cfa))
        }
    }
}
