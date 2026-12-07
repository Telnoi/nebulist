// Stand-in for the CoreGraphics types the engine uses: 8-bit preview images it builds from its own pixels,
// and drawing a decoded image into a buffer (for reading TIFF stacks). CGFloat, CGPoint, CGSize and CGRect
// come from Foundation on Windows and Linux.
@_exported import Foundation

public typealias CFData = Data
public typealias CFURL = URL
public typealias CFString = String
public typealias CFDictionary = [String: Any]

public enum CGColorSpaceModel { case unknown, monochrome, rgb, cmyk }

public final class CGColorSpace {
    public static let sRGB = "kCGColorSpaceSRGB"
    public static let linearSRGB = "kCGColorSpaceLinearSRGB"
    public static let genericGrayGamma2_2 = "kCGColorSpaceGenericGrayGamma2_2"
    public let model: CGColorSpaceModel
    public let name: String?
    public init?(name: String) {
        self.name = name
        model = name.contains("Gray") ? .monochrome : .rgb
    }
    init(model: CGColorSpaceModel) { self.model = model; name = nil }
}
public func CGColorSpaceCreateDeviceRGB() -> CGColorSpace { CGColorSpace(model: .rgb) }
public func CGColorSpaceCreateDeviceGray() -> CGColorSpace { CGColorSpace(model: .monochrome) }

public struct CGBitmapInfo: OptionSet {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let alphaInfoMask = CGBitmapInfo(rawValue: 0x1F)
    public static let floatComponents = CGBitmapInfo(rawValue: 1 << 8)
    public static let byteOrderMask = CGBitmapInfo(rawValue: 0x7000)
    public static let byteOrder16Little = CGBitmapInfo(rawValue: 1 << 12)
    public static let byteOrder32Little = CGBitmapInfo(rawValue: 2 << 12)
    public static let byteOrder16Big = CGBitmapInfo(rawValue: 3 << 12)
    public static let byteOrder32Big = CGBitmapInfo(rawValue: 4 << 12)
}

public enum CGImageAlphaInfo: UInt32 {
    case none = 0, premultipliedLast, premultipliedFirst, last, first, noneSkipLast, noneSkipFirst, alphaOnly
}

public enum CGColorRenderingIntent { case defaultIntent, absoluteColorimetric, relativeColorimetric, perceptual, saturation }
public enum CGInterpolationQuality { case `default`, none, low, medium, high }

public final class CGDataProvider {
    public let data: Data
    public init?(data: CFData) { self.data = data }
}

/// An image: either 8-bit (made by the engine for previews) or decoded from a file as float planes 0…1
/// (`planes`: 1 grey or 3 RGB, row by row), which `CGContext.draw` writes into a bitmap.
public final class CGImage {
    public let width: Int
    public let height: Int
    public let bitsPerComponent: Int
    public let bitsPerPixel: Int
    public let bytesPerRow: Int
    public let colorSpace: CGColorSpace?
    public let bitmapInfo: CGBitmapInfo
    public let dataProvider: CGDataProvider?
    /// Decoded pixels (interleaved, `planes` values per pixel, 0…1), for images read from files.
    public let floats: [Float]?
    public let planes: Int

    public init?(width: Int, height: Int, bitsPerComponent: Int, bitsPerPixel: Int, bytesPerRow: Int,
                 space: CGColorSpace, bitmapInfo: CGBitmapInfo, provider: CGDataProvider,
                 decode: UnsafePointer<CGFloat>?, shouldInterpolate: Bool, intent: CGColorRenderingIntent) {
        guard width > 0, height > 0 else { return nil }
        self.width = width; self.height = height
        self.bitsPerComponent = bitsPerComponent; self.bitsPerPixel = bitsPerPixel; self.bytesPerRow = bytesPerRow
        colorSpace = space; self.bitmapInfo = bitmapInfo; dataProvider = provider
        floats = nil; planes = bitsPerPixel / max(1, bitsPerComponent)
    }

    /// A decoded file image (used by the ImageIO stand-in).
    public init(width: Int, height: Int, planes: Int, floats: [Float], bitsPerComponent: Int) {
        self.width = width; self.height = height; self.planes = planes; self.floats = floats
        self.bitsPerComponent = bitsPerComponent; bitsPerPixel = bitsPerComponent * planes
        bytesPerRow = width * planes * max(1, bitsPerComponent / 8)
        colorSpace = CGColorSpace(model: planes == 1 ? .monochrome : .rgb)
        bitmapInfo = []; dataProvider = nil
    }
}

/// A bitmap to draw a decoded image into: 32-bit float or 16-bit integer components, grey or RGB with a
/// fourth (skipped or alpha) component, as the engine asks for them.
public final class CGContext {
    let data: UnsafeMutableRawPointer
    public let width: Int, height: Int, bitsPerComponent: Int, bytesPerRow: Int
    let info: UInt32
    let space: CGColorSpace
    public var interpolationQuality: CGInterpolationQuality = .default

    public init?(data: UnsafeMutableRawPointer?, width: Int, height: Int, bitsPerComponent: Int, bytesPerRow: Int,
                 space: CGColorSpace, bitmapInfo: UInt32) {
        guard let data, width > 0, height > 0, bitsPerComponent == 32 || bitsPerComponent == 16 || bitsPerComponent == 8
        else { return nil }
        self.data = data; self.width = width; self.height = height
        self.bitsPerComponent = bitsPerComponent; self.bytesPerRow = bytesPerRow
        info = bitmapInfo; self.space = space
    }

    /// Copies a decoded image into the bitmap (same size; no scaling or colour conversion).
    public func draw(_ image: CGImage, in rect: CGRect) {
        guard let src = image.floats, image.width == width, image.height == height else { return }
        let alpha = CGImageAlphaInfo(rawValue: info & CGBitmapInfo.alphaInfoMask.rawValue) ?? .none
        let outPlanes = space.model == .monochrome ? (alpha == .none ? 1 : 2) : (alpha == .none ? 3 : 4)
        let isFloat = info & CGBitmapInfo.floatComponents.rawValue != 0
        let inPlanes = image.planes
        for y in 0..<height {
            let row = data + y * bytesPerRow
            for x in 0..<width {
                let si = (y * width + x) * inPlanes
                for c in 0..<outPlanes {
                    let v: Float
                    if outPlanes >= 3 && c == 3 || outPlanes == 2 && c == 1 { v = 1 }
                    else if inPlanes == 1 { v = src[si] }
                    else if outPlanes <= 2 { v = 0.2126 * src[si] + 0.7152 * src[si + 1] + 0.0722 * src[si + 2] }
                    else { v = src[si + c] }
                    let k = x * outPlanes + c
                    if isFloat && bitsPerComponent == 32 {
                        row.storeBytes(of: v, toByteOffset: k * 4, as: Float.self)
                    } else if bitsPerComponent == 16 {
                        row.storeBytes(of: UInt16(max(0, min(65535, (v * 65535).rounded()))), toByteOffset: k * 2, as: UInt16.self)
                    } else {
                        row.storeBytes(of: UInt8(max(0, min(255, (v * 255).rounded()))), toByteOffset: k, as: UInt8.self)
                    }
                }
            }
        }
    }
}
