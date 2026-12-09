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

// MARK: - Tile-compressed FITS (lossless, for saved projects)
//
// The FITS standard's tiled image compression (FITS 4.0, section 10), as fpack and CFITSIO write it:
// the image is cut into tiles of whole rows, each tile's 32-bit floats are byte-shuffled (all first
// bytes, then all second bytes…) and gzip-compressed ("GZIP_2"), without quantisation, so every value
// comes back exactly. The tiles sit in a binary table's heap. Siril, PixInsight and astropy read these
// files; external tools may not, so Nebulist expands them again before a tool gets one.
// About half the size of a plain 32-bit FITS for typical stacks.

extension FITS {
    /// Keywords of the compressed table that are not part of the image's own header.
    static let compressionKeywords: Set<String> = [
        "TFIELDS", "TTYPE1", "TFORM1", "THEAP", "ZIMAGE", "ZBITPIX", "ZNAXIS", "ZNAXIS1", "ZNAXIS2", "ZNAXIS3",
        "ZTILE1", "ZTILE2", "ZTILE3", "ZCMPTYPE", "ZQUANTIZ", "ZNAME1", "ZVAL1", "ZNAME2", "ZVAL2",
        "ZSIMPLE", "ZEXTEND", "ZTENSION", "ZPCOUNT", "ZGCOUNT", "ZHECKSUM", "ZDATASUM",
    ]

    /// Whether the file is a tile-compressed FITS (reads the headers only).
    static func isCompressed(_ url: URL) -> Bool {
        ((try? hdus(url)) ?? []).contains { $0.compressed }
    }

    /// Writes `img` as a lossless tile-compressed FITS (GZIP_2), rows top-down as `write` does.
    static func writeCompressed(_ img: AstroImage, to url: URL, history: [String] = []) throws {
        let w = img.width, h = img.height, c = img.channels
        let rowsPerTile = max(1, min(h, (1 << 20) / max(1, w * 4)))
        let tilesY = (h + rowsPerTile - 1) / rowsPerTile
        let tiles = tilesY * c
        var blobs = [Data](repeating: Data(), count: tiles)
        var failed = false
        let lock = NSLock()
        img.pixels.withUnsafeBufferPointer { src in
        blobs.withUnsafeMutableBufferPointer { bp in
            guard let sp = src.baseAddress else { return }
            DispatchQueue.concurrentPerform(iterations: tiles) { t in
                let plane = t / tilesY, ty = t % tilesY
                let y0 = ty * rowsPerTile, rows = min(rowsPerTile, h - y0)
                let n = rows * w
                let start = plane * w * h + y0 * w
                // big-endian bytes, shuffled: byte k of every value together
                var shuffled = [UInt8](repeating: 0, count: n * 4)
                for i in 0..<n {
                    let u = sp[start + i].bitPattern
                    shuffled[i] = UInt8(truncatingIfNeeded: u >> 24)
                    shuffled[n + i] = UInt8(truncatingIfNeeded: u >> 16)
                    shuffled[2 * n + i] = UInt8(truncatingIfNeeded: u >> 8)
                    shuffled[3 * n + i] = UInt8(truncatingIfNeeded: u)
                }
                if let g = gzip(shuffled) {
                    bp[t] = g
                } else {
                    lock.lock(); failed = true; lock.unlock()
                }
            }
        }
        }
        if failed { throw ImageFileError.io(LS("Cannot write {0}", url.path)) }

        // primary HDU without data, then the compressed image as a binary table
        var primary = [card("SIMPLE", "T", LS("conforms to FITS standard")), card("BITPIX", "8"),
                       card("NAXIS", "0"), card("EXTEND", "T"), pad80("END")]
        while primary.count % 36 != 0 { primary.append(String(repeating: " ", count: 80)) }

        let heapSize = blobs.reduce(0) { $0 + $1.count }
        let maxLen = blobs.map(\.count).max() ?? 0
        var cards: [String] = [
            card("XTENSION", "'BINTABLE'", "binary table extension"),
            card("BITPIX", "8"), card("NAXIS", "2"),
            card("NAXIS1", "8", "width of a table row in bytes"),
            card("NAXIS2", "\(tiles)", "number of tiles"),
            card("PCOUNT", "\(heapSize)", "size of the heap"),
            card("GCOUNT", "1"), card("TFIELDS", "1"),
            card("TTYPE1", "'COMPRESSED_DATA'"),
            card("TFORM1", "'1PB(\(maxLen))'"),
            card("ZIMAGE", "T", "extension contains a compressed image"),
            card("ZBITPIX", "-32", "32-bit floating point"),
            card("ZNAXIS", c == 1 ? "2" : "3"),
            card("ZNAXIS1", "\(w)"), card("ZNAXIS2", "\(h)"),
        ]
        if c > 1 { cards.append(card("ZNAXIS3", "\(c)")) }
        cards.append(card("ZTILE1", "\(w)"))
        cards.append(card("ZTILE2", "\(rowsPerTile)"))
        if c > 1 { cards.append(card("ZTILE3", "1")) }
        cards.append(card("ZCMPTYPE", "'GZIP_2'", "byte-shuffled gzip, lossless"))
        cards.append(card("ZQUANTIZ", "'NONE'", "floating point values not quantised"))
        cards.append(card("ROWORDER", "'TOP-DOWN'", LS("order of the rows in the image array")))
        for line in img.header { cards.append(pad80(line)) }
        for line in history { cards.append(pad80("HISTORY " + line)) }
        cards.append(pad80("END"))
        while cards.count % 36 != 0 { cards.append(String(repeating: " ", count: 80)) }

        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: url) else {
            throw ImageFileError.io(LS("Cannot write {0}", url.path))
        }
        defer { try? fh.close() }
        fh.write(primary.joined().data(using: .ascii) ?? Data())
        fh.write(cards.joined().data(using: .ascii) ?? Data())
        // the table: per tile (length, offset in the heap), big-endian
        var table = Data(capacity: tiles * 8)
        var offset = 0
        for b in blobs {
            var len = UInt32(b.count).bigEndian, off = UInt32(offset).bigEndian
            withUnsafeBytes(of: &len) { table.append(contentsOf: $0) }
            withUnsafeBytes(of: &off) { table.append(contentsOf: $0) }
            offset += b.count
        }
        fh.write(table)
        for b in blobs { fh.write(b) }
        let total = table.count + heapSize
        if total % 2880 != 0 { fh.write(Data(count: 2880 - total % 2880)) }
    }

    /// The pixels of a compressed image HDU in file order (plane by plane, rows as stored).
    static func decodeCompressed(_ data: Data, _ hdu: HDU, name: String) throws -> [Float] {
        let kv = hdu.kv
        let kind = (kv["ZCMPTYPE"] ?? "").uppercased()
        guard kind == "GZIP_1" || kind == "GZIP_2" else {
            throw ImageFileError.unsupported(LS("compression {0} in {1}", kind, name))
        }
        let zbitpix = Int(kv["ZBITPIX"] ?? "") ?? 0
        guard zbitpix == -32 else { throw ImageFileError.unsupported(LS("BITPIX {0}", zbitpix)) }
        // quantised floats carry their scale (a ZSCALE column or keyword); without one the floats are
        // stored as they are, whatever ZQUANTIZ says (astropy writes NO_DITHER for lossless files)
        guard (Int(kv["TFIELDS"] ?? "1") ?? 1) == 1, kv["ZSCALE"] == nil else {
            throw ImageFileError.unsupported(LS("quantised compression in {0}", name))
        }
        let w = hdu.width, h = hdu.height, c = hdu.channels
        let tileW = Int(kv["ZTILE1"] ?? "") ?? w
        let tileH = Int(kv["ZTILE2"] ?? "") ?? 1
        guard tileW == w, tileH > 0, (Int(kv["ZTILE3"] ?? "1") ?? 1) == 1 else { throw ImageFileError.unsupported(LS("tile layout in {0}", name)) }
        let rows = Int(kv["NAXIS2"] ?? "0") ?? 0
        let rowBytes = Int(kv["NAXIS1"] ?? "8") ?? 8
        let tform = (kv["TFORM1"] ?? "").uppercased()
        let wide = tform.contains("Q")   // 64-bit descriptors
        let theap = Int(kv["THEAP"] ?? "") ?? rows * rowBytes
        let tilesY = (h + tileH - 1) / tileH
        guard rows == tilesY * c else { throw ImageFileError.unsupported(LS("tile layout in {0}", name)) }
        let count = w * h * c
        let shuffle = kind == "GZIP_2"
        var out = [Float](repeating: 0, count: count)
        var bad = false
        let lock = NSLock()
        // the tiles are decoded in parallel into disjoint ranges of `out`; the pointer is shared read/write
        // but each tile writes only its own range, so wrap it to cross the concurrent closure safely.
        struct OutPtr: @unchecked Sendable { let p: UnsafeMutablePointer<Float> }
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { throw ImageFileError.io(LS("{0} is truncated", name)) }
            let table = hdu.dataOffset, heap = hdu.dataOffset + theap
            guard raw.count >= table + rows * rowBytes else { throw ImageFileError.io(LS("{0} is truncated", name)) }
            out.withUnsafeMutableBufferPointer { ob in
                guard let obase = ob.baseAddress else { return }
                let dst = OutPtr(p: obase)
                DispatchQueue.concurrentPerform(iterations: rows) { t in
                    let d = table + t * rowBytes
                    let len: Int, off: Int
                    if wide {
                        len = Int(UInt64(bigEndian: base.loadUnaligned(fromByteOffset: d, as: UInt64.self)))
                        off = Int(UInt64(bigEndian: base.loadUnaligned(fromByteOffset: d + 8, as: UInt64.self)))
                    } else {
                        len = Int(UInt32(bigEndian: base.loadUnaligned(fromByteOffset: d, as: UInt32.self)))
                        off = Int(UInt32(bigEndian: base.loadUnaligned(fromByteOffset: d + 4, as: UInt32.self)))
                    }
                    let plane = t / tilesY, ty = t % tilesY
                    let y0 = ty * tileH, n = min(tileH, h - y0) * w
                    guard heap + off + len <= raw.count,
                          let bytes = gunzip(UnsafeRawBufferPointer(start: base + heap + off, count: len), expected: n * 4) else {
                        lock.lock(); bad = true; lock.unlock(); return
                    }
                    let start = plane * w * h + y0 * w
                    bytes.withUnsafeBufferPointer { b in
                        for i in 0..<n {
                            let u: UInt32
                            if shuffle {
                                u = UInt32(b[i]) << 24 | UInt32(b[n + i]) << 16 | UInt32(b[2 * n + i]) << 8 | UInt32(b[3 * n + i])
                            } else {
                                u = UInt32(b[4 * i]) << 24 | UInt32(b[4 * i + 1]) << 16 | UInt32(b[4 * i + 2]) << 8 | UInt32(b[4 * i + 3])
                            }
                            dst.p[start + i] = Float(bitPattern: u)
                        }
                    }
                }
            }
        }
        if bad { throw ImageFileError.io(LS("{0} is damaged (a compressed tile could not be read)", name)) }
        return out
    }

    // MARK: gzip (RFC 1952) around raw DEFLATE from the Compression framework

    private static let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func crc32(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        crcTable.withUnsafeBufferPointer { t in
            for b in bytes { c = t[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        }
        return c ^ 0xFFFF_FFFF
    }

    static func gzip(_ bytes: [UInt8]) -> Data? {
        let cap = bytes.count + bytes.count / 2 + 1024
        var dst = [UInt8](repeating: 0, count: cap)
        let n = bytes.withUnsafeBufferPointer { s -> Int in
            guard let sp = s.baseAddress else { return 0 }
            return compression_encode_buffer(&dst, cap, sp, bytes.count, nil, COMPRESSION_ZLIB)
        }
        guard n > 0 || bytes.isEmpty else { return nil }
        var out = Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 0xFF])
        out.append(contentsOf: dst[0..<n])
        var crc = bytes.withUnsafeBufferPointer { crc32($0) }.littleEndian
        var size = UInt32(truncatingIfNeeded: bytes.count).littleEndian
        withUnsafeBytes(of: &crc) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &size) { out.append(contentsOf: $0) }
        return out
    }

    /// Inflates one gzip (or zlib) stream of known decompressed size.
    static func gunzip(_ src: UnsafeRawBufferPointer, expected: Int) -> [UInt8]? {
        let b = src.bindMemory(to: UInt8.self)
        guard b.count >= 2 else { return nil }
        var start = 0, end = b.count
        if b[0] == 0x1F && b.count >= 18 && b[1] == 0x8B {
            let flags = b[3]
            start = 10
            if flags & 4 != 0, start + 2 <= b.count { start += 2 + (Int(b[start]) | Int(b[start + 1]) << 8) }
            if flags & 8 != 0 { while start < b.count && b[start] != 0 { start += 1 }; start += 1 }
            if flags & 16 != 0 { while start < b.count && b[start] != 0 { start += 1 }; start += 1 }
            if flags & 2 != 0 { start += 2 }
            end = b.count - 8
        } else if (b[0] & 0x0F) == 8 {
            start = 2; end = b.count - 4   // zlib header and Adler-32
        }
        guard start < end, let base = b.baseAddress else { return expected == 0 ? [] : nil }
        var out = [UInt8](repeating: 0, count: max(1, expected))
        let n = compression_decode_buffer(&out, expected, base + start, end - start, nil, COMPRESSION_ZLIB)
        guard n == expected else { return nil }
        return out
    }
}
