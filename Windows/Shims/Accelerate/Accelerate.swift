// Portable versions of the Accelerate (vDSP, vImage) functions the engine uses, with the same results.
public typealias vDSP_Length = UInt
public typealias vDSP_Stride = Int

public func vDSP_maxv(_ a: UnsafePointer<Float>, _ ia: vDSP_Stride, _ c: UnsafeMutablePointer<Float>, _ n: vDSP_Length) {
    var m = -Float.infinity
    var i = 0
    for _ in 0..<Int(n) { m = Swift.max(m, a[i]); i += ia }
    c.pointee = m
}

public func vDSP_minv(_ a: UnsafePointer<Float>, _ ia: vDSP_Stride, _ c: UnsafeMutablePointer<Float>, _ n: vDSP_Length) {
    var m = Float.infinity
    var i = 0
    for _ in 0..<Int(n) { m = Swift.min(m, a[i]); i += ia }
    c.pointee = m
}

/// c = a · b
public func vDSP_vsmul(_ a: UnsafePointer<Float>, _ ia: vDSP_Stride, _ b: UnsafePointer<Float>,
                       _ c: UnsafeMutablePointer<Float>, _ ic: vDSP_Stride, _ n: vDSP_Length) {
    let s = b.pointee
    for k in 0..<Int(n) { c[k * ic] = a[k * ia] * s }
}

/// d = a · b + c
public func vDSP_vsma(_ a: UnsafePointer<Float>, _ ia: vDSP_Stride, _ b: UnsafePointer<Float>,
                      _ c: UnsafePointer<Float>, _ ic: vDSP_Stride,
                      _ d: UnsafeMutablePointer<Float>, _ id: vDSP_Stride, _ n: vDSP_Length) {
    let s = b.pointee
    for k in 0..<Int(n) { d[k * id] = a[k * ia] * s + c[k * ic] }
}

/// d = min(max(a, lo), hi)
public func vDSP_vclip(_ a: UnsafePointer<Float>, _ ia: vDSP_Stride, _ lo: UnsafePointer<Float>, _ hi: UnsafePointer<Float>,
                       _ d: UnsafeMutablePointer<Float>, _ id: vDSP_Stride, _ n: vDSP_Length) {
    let l = lo.pointee, h = hi.pointee
    for k in 0..<Int(n) { d[k * id] = Swift.min(Swift.max(a[k * ia], l), h) }
}

public typealias vImagePixelCount = UInt
public typealias vImage_Flags = UInt32
public typealias vImage_Error = Int
public let kvImageNoFlags: Int = 0
public let kvImageEdgeExtend: Int = 8

public struct vImage_Buffer {
    public var data: UnsafeMutableRawPointer?
    public var height: vImagePixelCount
    public var width: vImagePixelCount
    public var rowBytes: Int
    public init(data: UnsafeMutableRawPointer?, height: vImagePixelCount, width: vImagePixelCount, rowBytes: Int) {
        self.data = data; self.height = height; self.width = width; self.rowBytes = rowBytes
    }
}

/// Convolution of a float plane with a kernel (edges extended), as vImageConvolve_PlanarF. Rows are done in
/// parallel; source and destination must not overlap (as in vImage).
@discardableResult
public func vImageConvolve_PlanarF(_ src: UnsafePointer<vImage_Buffer>, _ dest: UnsafePointer<vImage_Buffer>,
                                   _ tempBuffer: UnsafeMutableRawPointer?, _ srcOffsetToROI_X: vImagePixelCount,
                                   _ srcOffsetToROI_Y: vImagePixelCount, _ kernel: UnsafePointer<Float>,
                                   _ kernelHeight: UInt32, _ kernelWidth: UInt32, _ backgroundColor: Float,
                                   _ flags: vImage_Flags) -> vImage_Error {
    let s = src.pointee, d = dest.pointee
    guard let sp = s.data, let dp = d.data else { return -21773 }   // kvImageNullPointerArgument
    let w = Int(d.width), h = Int(d.height)
    let sw = Int(s.width), sh = Int(s.height)
    let kh = Int(kernelHeight), kw = Int(kernelWidth)
    let ry = kh / 2, rx = kw / 2
    let ox = Int(srcOffsetToROI_X), oy = Int(srcOffsetToROI_Y)
    let sStride = s.rowBytes / MemoryLayout<Float>.stride
    let dStride = d.rowBytes / MemoryLayout<Float>.stride
    let sf = sp.assumingMemoryBound(to: Float.self)
    let df = dp.assumingMemoryBound(to: Float.self)
    let kernelCopy = Array(UnsafeBufferPointer(start: kernel, count: kh * kw))
    let extend = Int(flags) & kvImageEdgeExtend != 0
    let rowsPerChunk = Swift.max(1, h / 64)
    let chunks = (h + rowsPerChunk - 1) / rowsPerChunk
    DispatchQueue.concurrentPerform(iterations: chunks) { c in
        let y0 = c * rowsPerChunk, y1 = Swift.min(h, y0 + rowsPerChunk)
        for y in y0..<y1 {
            for x in 0..<w {
                var acc: Float = 0
                for j in 0..<kh {
                    var sy = y + oy + j - ry
                    if sy < 0 || sy >= sh {
                        if !extend { acc += backgroundColor * kernelCopy[j * kw..<(j + 1) * kw].reduce(0, +); continue }
                        sy = Swift.min(Swift.max(sy, 0), sh - 1)
                    }
                    let row = sf + sy * sStride
                    for i in 0..<kw {
                        var sx = x + ox + i - rx
                        if sx < 0 || sx >= sw {
                            if !extend { acc += backgroundColor * kernelCopy[j * kw + i]; continue }
                            sx = Swift.min(Swift.max(sx, 0), sw - 1)
                        }
                        acc += row[sx] * kernelCopy[j * kw + i]
                    }
                }
                df[y * dStride + x] = acc
            }
        }
    }
    return 0
}

import Dispatch
