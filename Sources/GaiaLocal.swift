// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.
// Reads PixInsight's XPSD Gaia database files; the format follows the open-source PixInsight Class
// Library (PCL, <https://gitlab.com/pixinsight/PCL>). No PCL code is included.

import Foundation
import Compression

// MARK: - PixInsight XPSD Gaia databases (read-only)
//
// Format as implemented in PixInsight's open-source PCL (XPSD.h, StarDatabaseFile.h, GaiaDatabaseFile.h):
// 16-byte signature "XPSD0100" + XML header length; XML header with <Data> and <Tree> elements;
// per tree an array of 48-byte quadtree nodes; leaf nodes point to compressed, byte-shuffled blocks of
// star records (32 bytes, or 40 + spectrum for the DR3/SP variant).

enum XPSDError: LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        switch self { case .invalid(let s): return s }
    }
}

final class XPSDFile {
    struct Node {
        var x0: Double, y0: Double, x1: Double, y1: Double
        var children: (UInt32, UInt32, UInt32, UInt32)
        var isLeaf: Bool
        var offset: UInt64
        var size: UInt32
        var compressedSize: UInt32
    }

    struct Tree {
        var azimuthal: Bool
        var centerRA: Double
        var centerDec: Double
        var rootPosition: UInt64
        var nodeCount: Int
        var nodes: [Node] = []
    }

    let url: URL
    let identifier: String
    let magLow: Double
    let magHigh: Double
    let dataPosition: UInt64
    let itemSize: Int
    let codec: String
    let shuffled: Bool
    let hasSpectrum: Bool
    let spectrumStart: Float
    let spectrumStep: Float
    let spectrumCount: Int
    let spectrumBits: Int
    private(set) var trees: [Tree]
    private let lock = NSLock()

    var isGaia: Bool { identifier.lowercased().hasPrefix("gaia") }

    init(url: URL) throws {
        self.url = url
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        guard let sig = try fh.read(upToCount: 16), sig.count == 16,
              String(decoding: sig.prefix(8), as: UTF8.self) == "XPSD0100" else {
            throw XPSDError.invalid(LS("{0} is not an XPSD file.", url.lastPathComponent))
        }
        let xmlLength = Int(sig[8]) | Int(sig[9]) << 8 | Int(sig[10]) << 16 | Int(sig[11]) << 24
        guard xmlLength > 0, xmlLength < 10_000_000, let xmlData = try fh.read(upToCount: xmlLength) else {
            throw XPSDError.invalid(LS("Bad XPSD header in {0}.", url.lastPathComponent))
        }
        let xml = String(decoding: xmlData, as: UTF8.self)

        func element(_ name: String) -> [String] {
            let pattern = "<\(name)\\b[^>]*>"
            guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
            let ns = xml as NSString
            return re.matches(in: xml, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
        }
        func attr(_ el: String, _ name: String) -> String? {
            guard let re = try? NSRegularExpression(pattern: "\\b\(name)=\"([^\"]*)\"") else { return nil }
            let ns = el as NSString
            guard let m = re.firstMatch(in: el, range: NSRange(location: 0, length: ns.length)) else { return nil }
            return ns.substring(with: m.range(at: 1))
        }
        func text(_ name: String) -> String {
            guard let a = xml.range(of: "<\(name)>"), let b = xml.range(of: "</\(name)>"), a.upperBound <= b.lowerBound else { return "" }
            return String(xml[a.upperBound..<b.lowerBound])
        }

        identifier = text("DatabaseIdentifier")
        guard let data = element("Data").first,
              let pos = attr(data, "position").flatMap({ UInt64($0) }) else {
            throw XPSDError.invalid(LS("No data section in {0}.", url.lastPathComponent))
        }
        dataPosition = pos
        let range = (attr(data, "magnitudeRange") ?? "-2,30").split(separator: ",").compactMap { Double($0) }
        magLow = range.first ?? -2
        magHigh = range.count > 1 ? range[1] : 30
        let comp = attr(data, "compression") ?? ""
        shuffled = comp.hasSuffix("+sh")
        codec = comp.replacingOccurrences(of: "+sh", with: "")
        var start: Float = 0, step: Float = 0, count = 0, bits = 0
        for item in (attr(data, "parameters") ?? "").split(separator: ",") {
            let kv = item.split(separator: "=")
            guard kv.count == 2 else { continue }
            switch kv[0] {
            case "spectrumStart": start = Float(kv[1]) ?? 0
            case "spectrumStep": step = Float(kv[1]) ?? 0
            case "spectrumCount": count = Int(kv[1]) ?? 0
            case "spectrumBits": bits = Int(kv[1]) ?? 0
            default: break
            }
        }
        hasSpectrum = count > 0 && step > 0 && (bits == 8 || bits == 16)
        spectrumStart = start; spectrumStep = step; spectrumCount = count; spectrumBits = bits
        let defaultSize = hasSpectrum ? 40 + (bits / 8) * (count + (count & 1)) : 32
        itemSize = attr(data, "itemSize").flatMap { Int($0) } ?? defaultSize

        trees = element("Tree").compactMap { el in
            guard let root = attr(el, "rootPosition").flatMap({ UInt64($0) }),
                  let n = attr(el, "nodeCount").flatMap({ Int($0) }) else { return nil }
            let c = (attr(el, "center") ?? "0,0").split(separator: ",").compactMap { Double($0) }
            return Tree(azimuthal: (attr(el, "projection") ?? "") == "AzimuthalEquidistant",
                        centerRA: c.first ?? 0, centerDec: c.count > 1 ? c[1] : 0,
                        rootPosition: root, nodeCount: n)
        }
        guard !trees.isEmpty else { throw XPSDError.invalid(LS("No index trees in {0}.", url.lastPathComponent)) }
    }

    // MARK: Index

    private func loadNodes(_ t: Int, _ fh: FileHandle) throws {
        if !trees[t].nodes.isEmpty { return }
        try fh.seek(toOffset: trees[t].rootPosition)
        let bytes = trees[t].nodeCount * 48
        guard let d = try fh.read(upToCount: bytes), d.count == bytes else {
            throw XPSDError.invalid(LS("Truncated index in {0}.", url.lastPathComponent))
        }
        var nodes: [Node] = []
        nodes.reserveCapacity(trees[t].nodeCount)
        d.withUnsafeBytes { raw in
            for k in 0..<trees[t].nodeCount {
                let o = k * 48
                let x0 = raw.loadUnaligned(fromByteOffset: o, as: Double.self)
                let y0 = raw.loadUnaligned(fromByteOffset: o + 8, as: Double.self)
                let x1 = raw.loadUnaligned(fromByteOffset: o + 16, as: Double.self)
                let y1 = raw.loadUnaligned(fromByteOffset: o + 24, as: Double.self)
                let w = raw.loadUnaligned(fromByteOffset: o + 32, as: UInt64.self)
                let leaf = (w >> 63) == 1
                let a = raw.loadUnaligned(fromByteOffset: o + 32, as: UInt32.self)
                let b = raw.loadUnaligned(fromByteOffset: o + 36, as: UInt32.self)
                let c = raw.loadUnaligned(fromByteOffset: o + 40, as: UInt32.self)
                let dd = raw.loadUnaligned(fromByteOffset: o + 44, as: UInt32.self)
                nodes.append(Node(x0: x0, y0: y0, x1: x1, y1: y1, children: (a, b, c, dd), isLeaf: leaf,
                                  offset: w & ((1 << 63) - 1), size: c, compressedSize: dd))
            }
        }
        trees[t].nodes = nodes
    }

    private static func unproject(_ tree: Tree, _ x: Double, _ y: Double) -> (Double, Double) {
        if !tree.azimuthal {
            var ra = x + tree.centerRA
            if ra < 0 { ra += 360 } else if ra >= 360 { ra -= 360 }
            return (ra, y)
        }
        let xr = x * .pi / 180, yr = y * .pi / 180
        var ra = atan2(xr, yr) * 180 / .pi
        if ra < 0 { ra += 360 }
        var dec = asin(cos((xr * xr + yr * yr).squareRoot())) * 180 / .pi
        if tree.centerDec < 0 { dec = -dec }
        return (ra, dec)
    }

    /// Projected search boxes (with RA wrap-around for equirectangular trees).
    private static func boxes(_ tree: Tree, ra: Double, dec: Double, radius: Double) -> [(Double, Double, Double, Double)] {
        if !tree.azimuthal {
            let hy = radius
            let worst = min(89.9, abs(dec) + radius)
            let hx = abs(dec) + radius >= 89.9 ? 180 : radius / cos(worst * .pi / 180)
            var xc = ra - tree.centerRA
            while xc < -180 { xc += 360 }
            while xc >= 180 { xc -= 360 }
            return [xc, xc + 360, xc - 360].map { ($0 - hx, dec - hy, $0 + hx, dec + hy) }
        }
        // Azimuthal equidistant around the pole of this tree.
        if (tree.centerDec > 0 && dec + radius < 0) || (tree.centerDec < 0 && dec - radius > 0) { return [] }
        let r = 90 - abs(dec)
        let s = sin(ra * .pi / 180), c = cos(ra * .pi / 180)
        let xc = r * s, yc = r * c
        let h = radius * 1.5 + 0.01
        return [(xc - h, yc - h, xc + h, yc + h)]
    }

    private func decompress(_ src: Data, size: Int) throws -> Data {
        if codec.isEmpty || src.count == size { return src }
        var out = Data(count: size)
        var produced = 0
        if codec == "zlib" {
            // zlib stream: skip the 2-byte header; Compression's ZLIB decoder reads raw deflate.
            guard src.count > 6 else { throw XPSDError.invalid(LS("Bad compressed block.")) }
            produced = out.withUnsafeMutableBytes { dst in
                src.withUnsafeBytes { s in
                    compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, size,
                                              s.bindMemory(to: UInt8.self).baseAddress! + 2, src.count - 2,
                                              nil, COMPRESSION_ZLIB)
                }
            }
        } else if codec.hasPrefix("lz4") {
            produced = out.withUnsafeMutableBytes { dst in
                src.withUnsafeBytes { s in
                    compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, size,
                                              s.bindMemory(to: UInt8.self).baseAddress!, src.count,
                                              nil, COMPRESSION_LZ4_RAW)
                }
            }
        } else {
            throw XPSDError.invalid(LS("Compression {0} is not supported ({1}).", codec, url.lastPathComponent))
        }
        guard produced == size else { throw XPSDError.invalid(LS("Could not decompress a block of {0}.", url.lastPathComponent)) }
        if !shuffled || itemSize <= 1 { return out }
        // Undo byte shuffling: byte j of every item is stored contiguously.
        let n = size / itemSize
        var plain = Data(count: size)
        out.withUnsafeBytes { sb in
            plain.withUnsafeMutableBytes { db in
                let s = sb.bindMemory(to: UInt8.self), d = db.bindMemory(to: UInt8.self)
                for j in 0..<itemSize {
                    let base = j * n
                    for i in 0..<n { d[i * itemSize + j] = s[base + i] }
                }
                let tail = n * itemSize
                if tail < size { for k in tail..<size { d[k] = s[k] } }
            }
        }
        return plain
    }

    // MARK: Search

    func search(ra: Double, dec: Double, radius: Double, maxMag: Double) throws -> [GaiaStar] {
        if magLow > maxMag { return [] }
        lock.lock()
        defer { lock.unlock() }
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var out: [GaiaStar] = []
        let cosR = cos(radius * .pi / 180)
        let r0 = ra * .pi / 180, d0 = dec * .pi / 180
        let sd0 = sin(d0), cd0 = cos(d0)
        for t in 0..<trees.count {
            let boxes = Self.boxes(trees[t], ra: ra, dec: dec, radius: radius)
            if boxes.isEmpty { continue }
            try loadNodes(t, fh)
            let tree = trees[t]
            var stack: [Int] = [0]
            while let k = stack.popLast() {
                guard k < tree.nodes.count else { continue }
                let nd = tree.nodes[k]
                let nx0 = min(nd.x0, nd.x1), nx1 = max(nd.x0, nd.x1), ny0 = min(nd.y0, nd.y1), ny1 = max(nd.y0, nd.y1)
                let hit = boxes.contains { b in b.0 <= nx1 && b.2 >= nx0 && b.1 <= ny1 && b.3 >= ny0 }
                if !hit { continue }
                if !nd.isLeaf {
                    for c in [nd.children.0, nd.children.1, nd.children.2, nd.children.3] where c != 0 {
                        stack.append(Int(c))
                    }
                    continue
                }
                try fh.seek(toOffset: dataPosition + nd.offset)
                guard let comp = try fh.read(upToCount: Int(nd.compressedSize)) else { continue }
                let block = try decompress(comp, size: Int(nd.size))
                let count = block.count / itemSize
                block.withUnsafeBytes { raw in
                    for i in 0..<count {
                        let o = i * itemSize
                        let magG = Double(raw.loadUnaligned(fromByteOffset: o + 20, as: UInt16.self)) * 0.001 - 1.5
                        if magG > maxMag { continue }
                        let dx = raw.loadUnaligned(fromByteOffset: o, as: UInt32.self)
                        let dy = raw.loadUnaligned(fromByteOffset: o + 4, as: UInt32.self)
                        let x = nd.x0 + Double(dx) / 3600 / 1000 / 500
                        let y = nd.y0 + Double(dy) / 3600 / 1000 / 500
                        var (sra, sdec) = Self.unproject(tree, x, y)
                        let dra = raw.loadUnaligned(fromByteOffset: o + 26, as: Int16.self)
                        if dra != 0 {
                            sra += Double(dra) / 3600 / 1000 / 100
                            if sra < 0 { sra += 360 } else if sra >= 360 { sra -= 360 }
                        }
                        let r1 = sra * .pi / 180, d1 = sdec * .pi / 180
                        let cosd = sd0 * sin(d1) + cd0 * cos(d1) * cos(r1 - r0)
                        if cosd < cosR { continue }
                        let flags = raw.loadUnaligned(fromByteOffset: o + 28, as: UInt32.self)
                        let bp = Double(raw.loadUnaligned(fromByteOffset: o + 22, as: UInt16.self)) * 0.001 - 1.5
                        let rp = Double(raw.loadUnaligned(fromByteOffset: o + 24, as: UInt16.self)) * 0.001 - 1.5
                        let hasColor = flags & 0x6 == 0
                        var spectrum: [Float]? = nil
                        if hasSpectrum {
                            let fmin = raw.loadUnaligned(fromByteOffset: o + 32, as: Float.self)
                            let fmul = raw.loadUnaligned(fromByteOffset: o + 36, as: Float.self)
                            var s = [Float](repeating: 0, count: spectrumCount)
                            if spectrumBits == 16 {
                                for j in 0..<spectrumCount {
                                    s[j] = Float(raw.loadUnaligned(fromByteOffset: o + 40 + 2 * j, as: UInt16.self)) * fmul + fmin
                                }
                            } else {
                                for j in 0..<spectrumCount {
                                    s[j] = Float(raw[o + 40 + j]) * fmul + fmin
                                }
                            }
                            spectrum = s
                        }
                        out.append(GaiaStar(id: 0, ra: sra, dec: sdec, g: magG, bpRp: hasColor ? bp - rp : nil,
                                            spectrum: spectrum))
                    }
                }
            }
        }
        return out
    }
}

// MARK: - Local catalog manager

enum GaiaLocal {
    private static let key = "GaiaLocalFolders"
    private static let lock = NSLock()
    private static var cache: [String: [XPSDFile]] = [:]

    /// Gaia sampled-spectrum grid of the DR3/SP databases.
    static let spectrumStart: Float = 336
    static let spectrumStep: Float = 2

    static var folders: [URL] {
        get { (UserDefaults.standard.stringArray(forKey: key) ?? []).map { URL(fileURLWithPath: $0) } }
        set { UserDefaults.standard.set(newValue.map(\.path), forKey: key) }
    }

    static func add(_ url: URL) {
        var f = folders
        if !f.contains(url) { f.append(url) }
        folders = f
    }

    static func remove(_ url: URL) {
        folders = folders.filter { $0 != url }
        lock.lock(); cache[url.path] = nil; lock.unlock()
    }

    /// The Gaia XPSD files in a folder (cached).
    static func files(in folder: URL) -> [XPSDFile] {
        lock.lock()
        if let c = cache[folder.path] { lock.unlock(); return c }
        lock.unlock()
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let files = urls.filter { $0.pathExtension.lowercased() == "xpsd" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { try? XPSDFile(url: $0) }
            .filter(\.isGaia)
        lock.lock(); cache[folder.path] = files; lock.unlock()
        return files
    }

    static var allFiles: [XPSDFile] { folders.flatMap { files(in: $0) } }

    static var hasSpectra: Bool { allFiles.contains(where: \.hasSpectrum) }

    /// One line per folder for the panel.
    static var summary: [String] {
        folders.map { folder in
            let f = files(in: folder)
            if f.isEmpty { return LS("{0}: no Gaia .xpsd files", folder.path) }
            let ids = Set(f.map(\.identifier)).sorted().joined(separator: ", ")
            let lo = f.map(\.magLow).min() ?? 0, hi = f.map(\.magHigh).max() ?? 0
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let shown = folder.path.hasPrefix(home) ? "~" + folder.path.dropFirst(home.count) : folder.path
            return String(format: LS("%@: %d file%@ (G %.1f…%.1f%@) in %@"), ids, f.count, f.count == 1 ? "" : "s", lo, hi,
                          f.contains(where: \.hasSpectrum) ? ", with BP/RP spectra" : "", shown)
        }
    }

    /// Cone search over all local databases, brightest first; nil when no local database is set.
    static func cone(ra: Double, dec: Double, radius: Double, maxMag: Double, top: Int) throws -> [GaiaStar]? {
        let files = allFiles
        guard !files.isEmpty else { return nil }
        var stars: [GaiaStar] = []
        for f in files where f.magLow < maxMag {
            stars += try f.search(ra: ra, dec: dec, radius: radius, maxMag: maxMag)
        }
        stars.sort { $0.g < $1.g }
        return Array(stars.prefix(top))
    }
}
