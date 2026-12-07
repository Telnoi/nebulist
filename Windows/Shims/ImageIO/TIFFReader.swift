import Foundation
import Compression

/// A small TIFF decoder: first image, strips or tiles, chunky or planar, 8/16/32-bit unsigned integer and
/// 32/64-bit float, 1 (grey) or 3+ (RGB, extra channels ignored) samples; uncompressed, LZW, Deflate or
/// PackBits; horizontal (2) and floating-point (3) predictors. Values come out as 0…1 floats (floats as stored).
public enum TIFFReader {
    public struct Info { public let width, height, planes, bits: Int; public let isFloat: Bool }
    public struct Image { public let width, height, planes, bits: Int; public let pixels: [Float] }

    struct IFD {
        var tags: [Int: [Int]] = [:]
        func one(_ t: Int, _ d: Int = 0) -> Int { tags[t]?.first ?? d }
    }

    static func readIFD(_ d: [UInt8]) -> IFD? {
        guard d.count >= 8 else { return nil }
        let little: Bool
        if d[0] == 0x49 && d[1] == 0x49 { little = true } else if d[0] == 0x4D && d[1] == 0x4D { little = false } else { return nil }
        func u16(_ o: Int) -> Int { little ? Int(d[o]) | Int(d[o + 1]) << 8 : Int(d[o]) << 8 | Int(d[o + 1]) }
        func u32(_ o: Int) -> Int {
            little ? Int(d[o]) | Int(d[o + 1]) << 8 | Int(d[o + 2]) << 16 | Int(d[o + 3]) << 24
                   : Int(d[o]) << 24 | Int(d[o + 1]) << 16 | Int(d[o + 2]) << 8 | Int(d[o + 3])
        }
        guard u16(2) == 42 else { return nil }          // BigTIFF (43) is not supported
        let off = u32(4)
        guard off + 2 <= d.count else { return nil }
        let n = u16(off)
        var ifd = IFD()
        ifd.tags[-1] = [little ? 1 : 0]
        for k in 0..<n {
            let e = off + 2 + k * 12
            guard e + 12 <= d.count else { return nil }
            let tag = u16(e), type = u16(e + 2), count = u32(e + 4)
            let size = [0, 1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8][min(type, 12)]
            guard size > 0, count > 0 else { continue }
            let inline = size * count <= 4
            let base = inline ? e + 8 : u32(e + 8)
            guard base + size * count <= d.count else { continue }
            var vals: [Int] = []
            vals.reserveCapacity(min(count, 1 << 20))
            for i in 0..<count {
                let o = base + i * size
                switch size {
                case 1: vals.append(Int(d[o]))
                case 2: vals.append(u16(o))
                case 4: vals.append(u32(o))
                default: vals.append(u32(o))           // rationals: numerator only (not needed here)
                }
            }
            ifd.tags[tag] = vals
        }
        return ifd
    }

    public static func info(_ data: Data) -> Info? {
        guard let ifd = readIFD([UInt8](data)) else { return nil }
        let spp = ifd.one(277, 1)
        let bits = ifd.one(258, 8)
        return Info(width: ifd.one(256), height: ifd.one(257), planes: spp >= 3 ? 3 : 1, bits: bits, isFloat: ifd.one(339, 1) == 3)
    }

    public static func decode(_ data: Data) -> Image? {
        let d = [UInt8](data)
        guard let ifd = readIFD(d) else { return nil }
        let little = ifd.one(-1) == 1
        let w = ifd.one(256), h = ifd.one(257)
        let spp = ifd.one(277, 1)
        let bits = ifd.one(258, 8)
        let format = ifd.one(339, 1)                   // 1 uint, 2 int, 3 float
        let compression = ifd.one(259, 1)
        let predictor = ifd.one(317, 1)
        let planar = ifd.one(284, 1)                   // 1 chunky, 2 planar
        guard w > 0, h > 0, spp >= 1, [8, 16, 32, 64].contains(bits) else { return nil }
        guard format != 3 || bits == 32 || bits == 64 else { return nil }
        let bps = bits / 8
        let tiled = ifd.tags[322] != nil
        let tw = tiled ? ifd.one(322) : w
        let th = tiled ? ifd.one(323) : min(h, ifd.one(278, h))
        guard tw > 0, th > 0 else { return nil }
        guard let offsets = ifd.tags[tiled ? 324 : 273], let counts = ifd.tags[tiled ? 325 : 279],
              offsets.count == counts.count else { return nil }
        let samplesPerChunkPixel = planar == 2 ? 1 : spp
        let tilesAcross = (w + tw - 1) / tw, tilesDown = (h + th - 1) / th
        let chunksPerPlane = tilesAcross * tilesDown
        let outPlanes = spp >= 3 ? 3 : 1
        var out = [Float](repeating: 0, count: w * h * outPlanes)

        for (ci, off) in offsets.enumerated() {
            guard off + counts[ci] <= d.count else { return nil }
            let plane = planar == 2 ? ci / chunksPerPlane : 0
            let idx = ci % chunksPerPlane
            let cx = (idx % tilesAcross) * tw, cy = (idx / tilesAcross) * th
            let rows = tiled ? th : min(th, h - cy)
            let rowBytes = tw * samplesPerChunkPixel * bps
            let expected = rowBytes * rows
            let raw = Array(d[off..<(off + counts[ci])])
            guard var buf = decompress(raw, compression, expected: expected), buf.count >= expected else { return nil }
            if predictor == 2 { undoHorizontal(&buf, rowBytes: rowBytes, rows: rows, spp: samplesPerChunkPixel, bps: bps, little: little) }
            if predictor == 3 { undoFloat(&buf, width: tw, rows: rows, spp: samplesPerChunkPixel, bps: bps, little: little) }
            let floatLittle = predictor == 3 ? false : little   // predictor 3 leaves big-endian byte order
            for y in 0..<rows {
                let iy = cy + y
                guard iy < h else { break }
                for x in 0..<tw {
                    let ix = cx + x
                    guard ix < w else { break }
                    for s in 0..<samplesPerChunkPixel {
                        let sample = planar == 2 ? plane : s
                        guard sample < outPlanes else { continue }
                        let o = y * rowBytes + (x * samplesPerChunkPixel + s) * bps
                        out[(iy * w + ix) * outPlanes + sample] = value(buf, o, bits: bits, format: format,
                                                                         little: format == 3 ? floatLittle : little)
                    }
                }
            }
        }
        return Image(width: w, height: h, planes: outPlanes, bits: bits, pixels: out)
    }

    static func value(_ b: [UInt8], _ o: Int, bits: Int, format: Int, little: Bool) -> Float {
        func u(_ n: Int) -> UInt64 {
            var v: UInt64 = 0
            for k in 0..<n { v |= UInt64(b[o + (little ? k : n - 1 - k)]) << (8 * UInt64(k)) }
            return v
        }
        switch (bits, format) {
        case (8, _): return Float(b[o]) / 255
        case (16, 2): return (Float(Int16(bitPattern: UInt16(u(2)))) + 32768) / 65535
        case (16, _): return Float(u(2)) / 65535
        case (32, 3): return Float(bitPattern: UInt32(u(4)))
        case (32, 2): return Float((Double(Int32(bitPattern: UInt32(u(4)))) + 2147483648) / 4294967295)
        case (32, _): return Float(Double(u(4)) / 4294967295)
        case (64, 3): return Float(Double(bitPattern: u(8)))
        default: return 0
        }
    }

    static func decompress(_ s: [UInt8], _ method: Int, expected: Int) -> [UInt8]? {
        switch method {
        case 1: return s
        case 5: return lzw(s, expected: expected)
        case 8, 32946:
            guard s.count > 2 else { return nil }
            var out = [UInt8](repeating: 0, count: expected)
            let n = s.withUnsafeBufferPointer { src in
                out.withUnsafeMutableBufferPointer { dst in
                    compression_decode_buffer(dst.baseAddress!, expected, src.baseAddress! + 2, s.count - 2, nil, COMPRESSION_ZLIB)
                }
            }
            return n == expected ? out : nil
        case 32773: return packBits(s, expected: expected)
        default: return nil
        }
    }

    static func packBits(_ s: [UInt8], expected: Int) -> [UInt8] {
        var out: [UInt8] = []; out.reserveCapacity(expected)
        var i = 0
        while i < s.count && out.count < expected {
            let n = Int(Int8(bitPattern: s[i])); i += 1
            if n >= 0 {
                let e = min(s.count, i + n + 1); out += s[i..<e]; i = e
            } else if n != -128, i < s.count {
                out += [UInt8](repeating: s[i], count: 1 - n); i += 1
            }
        }
        return out
    }

    /// TIFF LZW (MSB-first codes, early change).
    static func lzw(_ s: [UInt8], expected: Int) -> [UInt8]? {
        var out: [UInt8] = []; out.reserveCapacity(expected)
        var dict: [[UInt8]] = (0..<256).map { [UInt8($0)] } + [[], []]
        var width = 9
        var bitPos = 0
        var prev: [UInt8]? = nil
        func next() -> Int? {
            guard bitPos + width <= s.count * 8 else { return nil }
            var v = 0
            for k in 0..<width {
                let p = bitPos + k
                v = v << 1 | Int((s[p >> 3] >> UInt8(7 - (p & 7))) & 1)
            }
            bitPos += width
            return v
        }
        while let code = next() {
            if code == 256 {
                dict.removeSubrange(258...)
                width = 9; prev = nil
                continue
            }
            if code == 257 { break }
            var entry: [UInt8]
            if code < dict.count {
                entry = dict[code]
                if let p = prev { dict.append(p + [entry[0]]) }
            } else if let p = prev, code == dict.count {
                entry = p + [p[0]]
                dict.append(entry)
            } else { return nil }
            out += entry
            prev = entry
            if dict.count + 1 >= (1 << width) && width < 12 { width += 1 }
            if out.count >= expected { break }
        }
        return out
    }

    static func undoHorizontal(_ b: inout [UInt8], rowBytes: Int, rows: Int, spp: Int, bps: Int, little: Bool) {
        let perRow = rowBytes / (bps * spp)
        for y in 0..<rows {
            for x in 1..<max(1, perRow) {
                for s in 0..<spp {
                    let o = y * rowBytes + (x * spp + s) * bps, p = o - spp * bps
                    switch bps {
                    case 1: b[o] = b[o] &+ b[p]
                    case 2:
                        func get(_ i: Int) -> UInt16 { little ? UInt16(b[i]) | UInt16(b[i + 1]) << 8 : UInt16(b[i]) << 8 | UInt16(b[i + 1]) }
                        let v = get(o) &+ get(p)
                        if little { b[o] = UInt8(v & 0xFF); b[o + 1] = UInt8(v >> 8) } else { b[o] = UInt8(v >> 8); b[o + 1] = UInt8(v & 0xFF) }
                    default:
                        func get(_ i: Int) -> UInt32 {
                            var v: UInt32 = 0
                            for k in 0..<4 { v |= UInt32(b[i + (little ? k : 3 - k)]) << (8 * UInt32(k)) }
                            return v
                        }
                        let v = get(o) &+ get(p)
                        for k in 0..<4 { b[o + (little ? k : 3 - k)] = UInt8((v >> (8 * UInt32(k))) & 0xFF) }
                    }
                }
            }
        }
    }

    /// Floating-point predictor: per row, undo byte differencing, then regroup the byte planes
    /// (stored most significant first) into values; the result is big-endian.
    static func undoFloat(_ b: inout [UInt8], width: Int, rows: Int, spp: Int, bps: Int, little: Bool) {
        let rowBytes = width * spp * bps
        for y in 0..<rows {
            let r = y * rowBytes
            for i in (spp)..<rowBytes { b[r + i] = b[r + i] &+ b[r + i - spp] }
            let row = Array(b[r..<(r + rowBytes)])
            let count = width * spp
            for i in 0..<count {
                for k in 0..<bps { b[r + i * bps + k] = row[k * count + i] }
            }
        }
    }
}
