// Nebulist — the exact, compact history behind Processing's Undo and Redo for all steps.
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Compression

/// The difference between the image before and after one processing step, kept in memory in little
/// space: the two images' bits are XORed (unchanged pixels become 0), the 32-bit values are split into
/// four byte planes (the high bytes of neighbouring pixels are alike, often 0) and each block of a
/// million values is compressed with LZ4. Blocks without any change take no space at all, so a step
/// limited to a selection or a range costs almost nothing.
///
/// The same difference turns the "after" image back into the "before" image (undo) and the "before"
/// image into the "after" image (redo), bit for bit, in a fraction of a second.
struct PackedDelta {
    let width: Int, height: Int, channels: Int
    /// Checksums of the image before and after, so it is only ever applied to the image it belongs to.
    let fromKey: Int, toKey: Int
    private let count: Int
    private static let block = 1 << 20
    /// Per block: empty = unchanged, else LZ4 data (or the raw planes when they would not shrink).
    private let blocks: [Data]
    private let raw: [Bool]

    var bytes: Int { blocks.reduce(0) { $0 + $1.count } + 64 }

    static func key(_ img: AstroImage) -> Int { LocalContrastOp.fingerprint(img) }

    static func make(from a: AstroImage, to b: AstroImage, fromKey: Int? = nil, toKey: Int? = nil) -> PackedDelta? {
        guard a.width == b.width, a.height == b.height, a.channels == b.channels,
              a.pixels.count == b.pixels.count, !a.pixels.isEmpty else { return nil }
        let n = a.pixels.count, blk = block
        let m = (n + blk - 1) / blk
        var datas = [Data](repeating: Data(), count: m)
        var raws = [Bool](repeating: false, count: m)
        a.pixels.withUnsafeBufferPointer { pa in
            b.pixels.withUnsafeBufferPointer { pb in
                datas.withUnsafeMutableBufferPointer { db in
                    raws.withUnsafeMutableBufferPointer { rb in
                        guard let sa = pa.baseAddress, let sb = pb.baseAddress,
                              let dOut = db.baseAddress, let rOut = rb.baseAddress else { return }
                        DispatchQueue.concurrentPerform(iterations: m) { c in
                            let s = c * blk, len = min(n, s + blk) - s
                            var planes = [UInt8](repeating: 0, count: len * 4)
                            var changed = false
                            planes.withUnsafeMutableBufferPointer { pl in
                                guard let p = pl.baseAddress else { return }
                                for i in 0..<len {
                                    let x = sa[s + i].bitPattern ^ sb[s + i].bitPattern
                                    if x != 0 { changed = true }
                                    p[i] = UInt8(truncatingIfNeeded: x)
                                    p[len + i] = UInt8(truncatingIfNeeded: x >> 8)
                                    p[2 * len + i] = UInt8(truncatingIfNeeded: x >> 16)
                                    p[3 * len + i] = UInt8(truncatingIfNeeded: x >> 24)
                                }
                            }
                            guard changed else { dOut[c] = Data(); rOut[c] = false; return }
                            var dst = [UInt8](repeating: 0, count: planes.count + 4096)
                            let w = compression_encode_buffer(&dst, dst.count, planes, planes.count, nil, COMPRESSION_LZ4)
                            if w == 0 || w >= planes.count {
                                dOut[c] = Data(planes); rOut[c] = true
                            } else {
                                dOut[c] = Data(dst[0..<w]); rOut[c] = false
                            }
                        }
                    }
                }
            }
        }
        return PackedDelta(width: a.width, height: a.height, channels: a.channels,
                           fromKey: fromKey ?? key(a), toKey: toKey ?? key(b),
                           count: n, blocks: datas, raw: raws)
    }

    /// Applies the difference: the "after" image from the "before" image, or the other way round.
    func apply(to img: AstroImage) -> AstroImage? {
        guard img.width == width, img.height == height, img.channels == channels, img.pixels.count == count else { return nil }
        var out = img
        let blk = Self.block, n = count
        let blocks = self.blocks, raw = self.raw
        var ok = true
        let lock = NSLock()
        out.pixels.withUnsafeMutableBufferPointer { po in
            guard let base = po.baseAddress else { return }
            DispatchQueue.concurrentPerform(iterations: blocks.count) { c in
                let d = blocks[c]
                if d.isEmpty { return }
                let s = c * blk, len = min(n, s + blk) - s
                var planes = [UInt8](repeating: 0, count: len * 4)
                if raw[c] {
                    planes = [UInt8](d)
                } else {
                    let got = d.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Int in
                        guard let sp = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                        return compression_decode_buffer(&planes, planes.count, sp, d.count, nil, COMPRESSION_LZ4)
                    }
                    if got != planes.count { lock.lock(); ok = false; lock.unlock(); return }
                }
                planes.withUnsafeBufferPointer { pl in
                    guard let p = pl.baseAddress else { return }
                    for i in 0..<len {
                        let x = UInt32(p[i]) | UInt32(p[len + i]) << 8 | UInt32(p[2 * len + i]) << 16 | UInt32(p[3 * len + i]) << 24
                        base[s + i] = Float(bitPattern: base[s + i].bitPattern ^ x)
                    }
                }
            }
        }
        return ok ? out : nil
    }

    /// The memory the history may use for these differences: a sixth of the Mac's memory, at most 4 GB.
    static var budget: Int {
        let mem = Int(clamping: ProcessInfo.processInfo.physicalMemory)
        return min(4 << 30, max(256 << 20, mem / 6))
    }
}
