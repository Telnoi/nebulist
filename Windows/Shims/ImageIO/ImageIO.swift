// Stand-in for ImageIO: reads TIFF files (8/16/32-bit integer and 32-bit float, grey or RGB, uncompressed,
// LZW, Deflate or PackBits) into a CGImage that CGContext.draw can copy, plus the properties the engine asks for.
@_exported import CoreGraphics

public let kCGImageSourceShouldCache = "kCGImageSourceShouldCache"
public let kCGImagePropertyPixelWidth = "PixelWidth"
public let kCGImagePropertyPixelHeight = "PixelHeight"
public let kCGImagePropertyColorModel = "ColorModel"
public let kCGImagePropertyColorModelGray = "Gray"
public let kCGImagePropertyColorModelRGB = "RGB"
public let kCGImagePropertyDepth = "Depth"
public let kCGImagePropertyIsFloat = "IsFloat"

public final class CGImageSource {
    let url: URL
    init(url: URL) { self.url = url }
    lazy var tiff: TIFFReader.Image? = (try? Data(contentsOf: url)).flatMap { TIFFReader.decode($0) }
    lazy var header: TIFFReader.Info? = (try? Data(contentsOf: url)).flatMap { TIFFReader.info($0) }
}

public func CGImageSourceCreateWithURL(_ url: CFURL, _ options: CFDictionary?) -> CGImageSource? {
    FileManager.default.fileExists(atPath: url.path) ? CGImageSource(url: url) : nil
}

public func CGImageSourceCopyPropertiesAtIndex(_ src: CGImageSource, _ index: Int, _ options: CFDictionary?) -> CFDictionary? {
    guard index == 0, let i = src.header else { return nil }
    return [kCGImagePropertyPixelWidth: i.width, kCGImagePropertyPixelHeight: i.height,
            kCGImagePropertyColorModel: i.planes == 1 ? kCGImagePropertyColorModelGray : kCGImagePropertyColorModelRGB,
            kCGImagePropertyDepth: i.bits, kCGImagePropertyIsFloat: i.isFloat]
}

public func CGImageSourceCreateImageAtIndex(_ src: CGImageSource, _ index: Int, _ options: CFDictionary?) -> CGImage? {
    guard index == 0, let t = src.tiff else { return nil }
    return CGImage(width: t.width, height: t.height, planes: t.planes, floats: t.pixels, bitsPerComponent: t.bits)
}
