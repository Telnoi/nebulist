// Stand-in for Apple's Compression library: zlib (raw deflate) and LZ4 (raw blocks) decoding, which the
// local Gaia catalogue uses. Returns the number of bytes written (0 on error), like compression_decode_buffer.
public struct compression_algorithm: Equatable { public let rawValue: Int32 }
public let COMPRESSION_ZLIB = compression_algorithm(rawValue: 0x205)
public let COMPRESSION_LZ4_RAW = compression_algorithm(rawValue: 0x101)

public func compression_decode_buffer(_ dst: UnsafeMutablePointer<UInt8>, _ dstSize: Int,
                                      _ src: UnsafePointer<UInt8>, _ srcSize: Int,
                                      _ scratch: UnsafeMutableRawPointer?, _ algorithm: compression_algorithm) -> Int {
    let input = UnsafeBufferPointer(start: src, count: srcSize)
    let output = UnsafeMutableBufferPointer(start: dst, count: dstSize)
    switch algorithm {
    case COMPRESSION_ZLIB: return Inflate.run(input, output) ?? 0
    case COMPRESSION_LZ4_RAW: return LZ4.run(input, output) ?? 0
    default: return 0
    }
}

/// LZ4 block format (no frame).
enum LZ4 {
    static func run(_ s: UnsafeBufferPointer<UInt8>, _ d: UnsafeMutableBufferPointer<UInt8>) -> Int? {
        var i = 0, o = 0
        while i < s.count {
            let token = Int(s[i]); i += 1
            var lit = token >> 4
            if lit == 15 { while i < s.count { let b = Int(s[i]); i += 1; lit += b; if b != 255 { break } } }
            guard i + lit <= s.count, o + lit <= d.count else { return nil }
            for k in 0..<lit { d[o + k] = s[i + k] }
            i += lit; o += lit
            if i >= s.count { break }                       // the last sequence has only literals
            guard i + 1 < s.count else { return nil }
            let off = Int(s[i]) | Int(s[i + 1]) << 8; i += 2
            guard off > 0, off <= o else { return nil }
            var len = token & 15
            if len == 15 { while i < s.count { let b = Int(s[i]); i += 1; len += b; if b != 255 { break } } }
            len += 4
            guard o + len <= d.count else { return nil }
            for _ in 0..<len { d[o] = d[o - off]; o += 1 }
        }
        return o
    }
}

/// Raw deflate (RFC 1951) decoder.
enum Inflate {
    struct Bits {
        let s: UnsafeBufferPointer<UInt8>
        var pos = 0, bit = 0
        mutating func get(_ n: Int) -> Int? {
            var v = 0
            for k in 0..<n {
                guard pos < s.count else { return nil }
                v |= Int((s[pos] >> UInt8(bit)) & 1) << k
                bit += 1
                if bit == 8 { bit = 0; pos += 1 }
            }
            return v
        }
        mutating func align() { if bit != 0 { bit = 0; pos += 1 } }
    }

    /// Canonical Huffman table: counts per length and symbols in order.
    struct Huffman {
        var counts = [Int](repeating: 0, count: 16)
        var symbols: [Int] = []
        init(_ lengths: [Int]) {
            for l in lengths { counts[l] += 1 }
            counts[0] = 0
            var offs = [Int](repeating: 0, count: 16)
            for l in 1..<16 { offs[l] = offs[l - 1] + counts[l - 1] }
            symbols = [Int](repeating: 0, count: lengths.count)
            for (sym, l) in lengths.enumerated() where l != 0 { symbols[offs[l]] = sym; offs[l] += 1 }
        }
        func decode(_ b: inout Bits) -> Int? {
            var code = 0, first = 0, index = 0
            for len in 1..<16 {
                guard let bit = b.get(1) else { return nil }
                code |= bit
                let count = counts[len]
                if code - count < first { return symbols[index + (code - first)] }
                index += count; first += count
                first <<= 1; code <<= 1
            }
            return nil
        }
    }

    static let lenBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
    static let lenExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    static let distBase = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073,
                           4097, 6145, 8193, 12289, 16385, 24577]
    static let distExtra = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]

    static func run(_ s: UnsafeBufferPointer<UInt8>, _ d: UnsafeMutableBufferPointer<UInt8>) -> Int? {
        var b = Bits(s: s)
        var o = 0
        var last = 0
        repeat {
            guard let fin = b.get(1), let type = b.get(2) else { return nil }
            last = fin
            switch type {
            case 0:
                b.align()
                guard b.pos + 4 <= s.count else { return nil }
                let len = Int(s[b.pos]) | Int(s[b.pos + 1]) << 8
                b.pos += 4
                guard b.pos + len <= s.count, o + len <= d.count else { return nil }
                for k in 0..<len { d[o + k] = s[b.pos + k] }
                b.pos += len; o += len
            case 1, 2:
                let lit: Huffman, dist: Huffman
                if type == 1 {
                    var l = [Int](repeating: 8, count: 288)
                    for i in 144..<256 { l[i] = 9 }
                    for i in 256..<280 { l[i] = 7 }
                    lit = Huffman(l)
                    dist = Huffman([Int](repeating: 5, count: 30))
                } else {
                    guard let hlit = b.get(5), let hdist = b.get(5), let hclen = b.get(4) else { return nil }
                    let order = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]
                    var cl = [Int](repeating: 0, count: 19)
                    for i in 0..<(hclen + 4) { guard let v = b.get(3) else { return nil }; cl[order[i]] = v }
                    let clh = Huffman(cl)
                    var lengths: [Int] = []
                    let total = hlit + 257 + hdist + 1
                    while lengths.count < total {
                        guard let sym = clh.decode(&b) else { return nil }
                        if sym < 16 { lengths.append(sym) }
                        else if sym == 16 {
                            guard let prev = lengths.last, let r = b.get(2) else { return nil }
                            lengths += [Int](repeating: prev, count: 3 + r)
                        } else if sym == 17 {
                            guard let r = b.get(3) else { return nil }
                            lengths += [Int](repeating: 0, count: 3 + r)
                        } else {
                            guard let r = b.get(7) else { return nil }
                            lengths += [Int](repeating: 0, count: 11 + r)
                        }
                    }
                    guard lengths.count == total else { return nil }
                    lit = Huffman(Array(lengths[0..<(hlit + 257)]))
                    dist = Huffman(Array(lengths[(hlit + 257)...]))
                }
                while true {
                    guard let sym = lit.decode(&b) else { return nil }
                    if sym < 256 {
                        guard o < d.count else { return nil }
                        d[o] = UInt8(sym); o += 1
                    } else if sym == 256 {
                        break
                    } else {
                        let li = sym - 257
                        guard li < 29, let le = b.get(lenExtra[li]) else { return nil }
                        let len = lenBase[li] + le
                        guard let ds = dist.decode(&b), ds < 30, let de = b.get(distExtra[ds]) else { return nil }
                        let off = distBase[ds] + de
                        guard off <= o, o + len <= d.count else { return nil }
                        for _ in 0..<len { d[o] = d[o - off]; o += 1 }
                    }
                }
            default:
                return nil
            }
        } while last == 0
        return o
    }
}
