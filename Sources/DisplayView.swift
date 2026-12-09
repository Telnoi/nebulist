// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import AppKit
import Accelerate
import Metal
import MetalKit
import QuartzCore

// MARK: - Showing images on the graphics chip
//
// The preview keeps the full image once on the graphics chip and draws only what is on screen, at the
// screen's resolution, whatever the zoom (as PixInsight does). The display stretch and a Live stretch that
// is one curve per channel are applied while drawing, so moving such a slider only changes the curve,
// and Fit and the zoomed view are the same picture: nothing is rendered again or swapped when zooming.

/// What a preview panel shows: the image and, where the stretch is one curve per channel, the curves.
final class DisplayFrame: @unchecked Sendable {
    let image: AstroImage
    /// One curve per channel, applied while drawing (nil: the values are shown as they are).
    let curves: [Stretch.Curve]?
    /// Clipping is judged after the curves (a stretch the step will make) or before them (a display stretch).
    let judgeStretched: Bool
    /// The image on the graphics chip (shared by frames of the same image with other curves).
    let source: FrameSource

    var width: Int { picture?.width ?? image.width }
    var height: Int { picture?.height ?? image.height }
    /// A finished picture (a tool window's preview, the Star composer): drawn as it is.
    let picture: CGImage?

    init(image: AstroImage, curves: [Stretch.Curve]?, judgeStretched: Bool) {
        self.image = image
        self.curves = curves
        self.judgeStretched = judgeStretched
        picture = nil
        source = FrameSource.shared(for: image)
    }

    /// A finished picture, drawn by the graphics chip like everything else (one view for Fit and zoom).
    init(picture: CGImage) {
        image = AstroImage(width: 1, height: 1, channels: 1)
        curves = nil
        judgeStretched = false
        self.picture = picture
        source = FrameSource(picture: picture)
    }

    private let lock = NSLock()
    private var lutTexture: MTLTexture?
    private var lutMade = false
    private var bitmaps: [String: CGImage] = [:]

    /// The curves as a table on the graphics chip: 65536 values per channel, 256 × 256 texels each.
    func lut() -> MTLTexture? {
        lock.lock(); defer { lock.unlock() }
        if lutMade { return lutTexture }
        lutMade = true
        guard let cs = curves, !cs.isEmpty, let device = DisplayGPU.device else { return nil }
        var table = [Float](repeating: 0, count: 65536 * 3)
        for ch in 0..<3 {
            let c = cs[min(ch, cs.count - 1)]
            for i in 0..<65536 { table[ch * 65536 + i] = c.apply(Float(i) / 65535) }
        }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: 256, height: 768, mipmapped: false)
        d.usage = .shaderRead
        d.storageMode = .shared
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        table.withUnsafeBytes { b in
            if let p = b.baseAddress { t.replace(region: MTLRegionMake2D(0, 0, 256, 768), mipmapLevel: 0, withBytes: p, bytesPerRow: 256 * 4) }
        }
        lutTexture = t
        return t
    }

    /// Everything the graphics chip needs, made ahead (off the main thread).
    func prepareGPU() {
        _ = source.texture()
        _ = lut()
    }

    /// Drawn on the processor, for places that show a plain picture (the Crop step's framing view).
    func cgImage(channel: ChannelView, clipping: Bool) -> CGImage? {
        if let picture { return picture }
        let k = "\(channel.rawValue)|\(clipping)"
        lock.lock()
        if let b = bitmaps[k] { lock.unlock(); return b }
        lock.unlock()
        let b = Preview.bitmap(self, channel: channel, clipping: clipping)
        lock.lock(); bitmaps[k] = b; lock.unlock()
        return b
    }
}

/// An image on the graphics chip, half-float, with smaller copies (mipmaps) so that Fit is drawn smooth.
/// The same image (the same pixel buffer) gets one texture, however many frames show it.
final class FrameSource: @unchecked Sendable {
    let image: AstroImage
    /// Each channel's lowest value, taken off before the values go to half floats and added back while
    /// drawing: half floats are precise relative to the value, so faint signal on a high pedestal (a
    /// background at 6 % of the range with nebulosity 0.01 % above it) would otherwise fall into a few
    /// steps and show as terraces once the noise is reduced.
    private(set) var offsets: [Float] = [0, 0, 0]
    private let lock = NSLock()
    private var tex: MTLTexture?
    private var made = false

    private let picture: CGImage?
    private init(_ image: AstroImage) { self.image = image; picture = nil }
    init(picture: CGImage) { image = AstroImage(width: 1, height: 1, channels: 1); self.picture = picture }

    private static let cacheLock = NSLock()
    private static var cache: [(key: String, source: FrameSource)] = []

    /// One source per pixel buffer. The cache holds the image, so its buffer (and the key) stays valid.
    static func shared(for img: AstroImage) -> FrameSource {
        let address = img.pixels.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }
        let key = "\(address)|\(img.pixels.count)|\(img.width)x\(img.height)x\(img.channels)"
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let i = cache.firstIndex(where: { $0.key == key }) {
            let hit = cache.remove(at: i)
            cache.append(hit)
            return hit.source
        }
        let s = FrameSource(img)
        cache.append((key, s))
        if cache.count > 4 { cache.removeFirst(cache.count - 4) }
        return s
    }

    func texture() -> MTLTexture? {
        lock.lock(); defer { lock.unlock() }
        if made { return tex }
        made = true
        if let picture {
            tex = DisplayGPU.makeTexture(picture)
            return tex
        }
        let made = DisplayGPU.makeTexture(image)
        tex = made?.texture
        offsets = made?.offsets ?? [0, 0, 0]
        return tex
    }
}

enum DisplayGPU {
    static let device: MTLDevice? = GPU.enabled ? MTLCreateSystemDefaultDevice() : nil
    static let queue: MTLCommandQueue? = device?.makeCommandQueue()

    static let pipeline: MTLRenderPipelineState? = {
        guard let device else { return nil }
        do {
            let lib = try device.makeLibrary(source: shaderSource, options: nil)
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: "displayVertex")
            d.fragmentFunction = lib.makeFunction(name: "displayFragment")
            d.colorAttachments[0].pixelFormat = .bgra8Unorm
            return try device.makeRenderPipelineState(descriptor: d)
        } catch {
            NSLog("Nebulist: display shader unavailable: \(error)")
            return nil
        }
    }()

    static var available: Bool { pipeline != nil && queue != nil }

    /// The image as a half-float texture with mipmaps (r for one channel, rgba for three).
    static func makeTexture(_ img: AstroImage) -> (texture: MTLTexture, offsets: [Float])? {
        guard available, let device, let queue else { return nil }
        let w = img.width, h = img.height, n = img.planeSize, c = img.channels
        guard w > 0, h > 0, w <= 16384, h <= 16384, c == 1 || c == 3, img.pixels.count >= n * c else { return nil }
        // each channel less its lowest value (see FrameSource.offsets), then to half floats, interleaved
        var offsets: [Float] = [0, 0, 0]
        var shifted = [Float](repeating: 0, count: n * c)
        img.pixels.withUnsafeBufferPointer { src in
            shifted.withUnsafeMutableBufferPointer { dst in
                guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                for ch in 0..<c {
                    var lo: Float = 0
                    vDSP_minv(s + ch * n, 1, &lo, vDSP_Length(n))
                    if !lo.isFinite { lo = 0 }
                    offsets[ch] = lo
                    var neg = -lo
                    vDSP_vsadd(s + ch * n, 1, &neg, d + ch * n, 1, vDSP_Length(n))
                }
            }
        }
        if c == 1 { offsets = [offsets[0], offsets[0], offsets[0]] }
        var halves = [UInt16](repeating: 0, count: n * c)
        shifted.withUnsafeBufferPointer { src in
            halves.withUnsafeMutableBufferPointer { dst in
                guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                var a = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: s), height: 1, width: vImagePixelCount(n * c), rowBytes: n * c * 4)
                var b = vImage_Buffer(data: d, height: 1, width: vImagePixelCount(n * c), rowBytes: n * c * 2)
                vImageConvert_PlanarFtoPlanar16F(&a, &b, 0)
            }
        }
        let format: MTLPixelFormat = c == 1 ? .r16Float : .rgba16Float
        let bpp = c == 1 ? 2 : 8
        let one: UInt16 = 0x3C00   // 1.0 as a half float
        guard let staging = device.makeBuffer(length: n * bpp, options: .storageModeShared) else { return nil }
        let out = staging.contents().bindMemory(to: UInt16.self, capacity: n * bpp / 2)
        halves.withUnsafeBufferPointer { hb in
            guard let hp = hb.baseAddress else { return }
            if c == 1 {
                out.update(from: hp, count: n)
            } else {
                Par.ranges(n) { range in
                    for i in range {
                        out[i * 4] = hp[i]
                        out[i * 4 + 1] = hp[n + i]
                        out[i * 4 + 2] = hp[2 * n + i]
                        out[i * 4 + 3] = one
                    }
                }
            }
        }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: true)
        d.usage = .shaderRead
        d.storageMode = .private
        guard let tex = device.makeTexture(descriptor: d), let cb = queue.makeCommandBuffer(),
              let blit = cb.makeBlitCommandEncoder() else { return nil }
        blit.copy(from: staging, sourceOffset: 0, sourceBytesPerRow: w * bpp, sourceBytesPerImage: n * bpp,
                  sourceSize: MTLSize(width: w, height: h, depth: 1), to: tex, destinationSlice: 0,
                  destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.generateMipmaps(for: tex)
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        return cb.status == .completed ? (tex, offsets) : nil
    }

    /// A finished picture as a texture with mipmaps (values as stored: no colour conversion).
    static func makeTexture(_ cg: CGImage) -> MTLTexture? {
        guard available, let device, cg.width <= 16384, cg.height <= 16384 else { return nil }
        let loader = MTKTextureLoader(device: device)
        return try? loader.newTexture(cgImage: cg, options: [
            .SRGB: false,
            .generateMipmaps: true,
            .textureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
            .textureStorageMode: NSNumber(value: MTLStorageMode.private.rawValue),
        ])
    }

    struct Params {
        /// Added back to each channel while drawing (see FrameSource.offsets).
        var offset: SIMD4<Float>
        var uvOrigin: SIMD2<Float>
        var uvSize: SIMD2<Float>
        var channel: Int32
        var mono: Int32
        var hasLut: Int32
        var judgeStretched: Int32
        var clipping: Int32
        var nearest: Int32
    }

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Params {
        float4 offset;
        float2 uvOrigin;
        float2 uvSize;
        int channel;
        int mono;
        int hasLut;
        int judgeStretched;
        int clipping;
        int nearest;
    };

    struct VOut { float4 pos [[position]]; float2 uv; };

    // one triangle that covers the view; uv runs over the visible part of the image
    vertex VOut displayVertex(uint vid [[vertex_id]], constant Params &p [[buffer(0)]]) {
        float2 q = float2((vid << 1) & 2, vid & 2);
        VOut o;
        o.pos = float4(q.x * 2.0 - 1.0, 1.0 - q.y * 2.0, 0.0, 1.0);
        o.uv = p.uvOrigin + q * p.uvSize;
        return o;
    }

    static float curve(texture2d<float, access::read> lut, int ch, float v) {
        float f = clamp(v, 0.0, 1.0) * 65535.0;
        uint i0 = uint(f);
        uint i1 = min(i0 + 1u, 65535u);
        float t = f - float(i0);
        uint row = uint(ch) * 256u;
        float a = lut.read(uint2(i0 & 255u, (i0 >> 8) + row)).r;
        float b = lut.read(uint2(i1 & 255u, (i1 >> 8) + row)).r;
        return mix(a, b, t);
    }

    static float3 curves(texture2d<float, access::read> lut, float3 v, int mono) {
        if (mono != 0) { float s = curve(lut, 0, v.r); return float3(s); }
        return float3(curve(lut, 0, v.r), curve(lut, 1, v.g), curve(lut, 2, v.b));
    }

    fragment float4 displayFragment(VOut in [[stage_in]],
                                    texture2d<float> img [[texture(0)]],
                                    texture2d<float, access::read> lut [[texture(1)]],
                                    constant Params &p [[buffer(0)]]) {
        float2 uv = in.uv;
        if (uv.x < 0.0 || uv.y < 0.0 || uv.x > 1.0 || uv.y > 1.0) return float4(0.0);
        constexpr sampler smooth(min_filter::linear, mag_filter::linear, mip_filter::linear, address::clamp_to_edge);
        constexpr sampler sharp(min_filter::linear, mag_filter::nearest, mip_filter::linear, address::clamp_to_edge);
        constexpr sampler exact(filter::nearest, address::clamp_to_edge);
        float3 v = (p.nearest != 0 ? img.sample(sharp, uv) : img.sample(smooth, uv)).rgb + p.offset.rgb;
        if (p.mono != 0) v = float3(v.r);
        float3 s = p.hasLut != 0 ? curves(lut, v, p.mono) : v;
        if (p.clipping != 0) {
            // judged on one image pixel, as the share in the corner counts them
            float3 r = img.sample(exact, uv, level(0)).rgb + p.offset.rgb;
            if (p.mono != 0) r = float3(r.r);
            float3 j = (p.hasLut != 0 && p.judgeStretched != 0) ? curves(lut, r, p.mono) : r;
            float hi = p.channel == 1 ? j.r : (p.channel == 2 ? j.g : (p.channel == 3 ? j.b : max(j.r, max(j.g, j.b))));
            if (hi >= 0.9995) return float4(1.0, 30.0 / 255.0, 30.0 / 255.0, 1.0);
            if (hi <= 1e-6) return float4(40.0 / 255.0, 110.0 / 255.0, 1.0, 1.0);
        }
        if (p.mono == 0) {
            if (p.channel == 1) s = float3(s.r);
            else if (p.channel == 2) s = float3(s.g);
            else if (p.channel == 3) s = float3(s.b);
        }
        return float4(clamp(s, 0.0, 1.0), 1.0);
    }
    """
}

/// Draws the visible part of a `DisplayFrame` over a zoom view's clip view, at the screen's resolution.
/// It takes no mouse events: they reach the image view below as before.
final class DisplayLayerView: NSView {
    weak var scrollView: NSScrollView?
    var frameShown: DisplayFrame? { didSet { if frameShown !== oldValue { setNeedsDraw() } } }
    var channel: ChannelView = .rgb { didSet { if channel != oldValue { setNeedsDraw() } } }
    var clipping = false { didSet { if clipping != oldValue { setNeedsDraw() } } }
    private var drawPending = false

    /// One drawing per pass of the main loop, however many scroll and zoom steps came in it (drawing each
    /// one used up the layer's few drawables, and the next then waited for one: scrolling stalled).
    func setNeedsDraw() {
        guard !drawPending else { return }
        drawPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.drawPending = false
            self.draw()
        }
    }
    private var metal: CAMetalLayer? { layer as? CAMetalLayer }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func makeBackingLayer() -> CALayer {
        let l = CAMetalLayer()
        l.device = DisplayGPU.device
        l.pixelFormat = .bgra8Unorm
        l.isOpaque = false
        l.framebufferOnly = true
        l.presentsWithTransaction = false
        l.maximumDrawableCount = 3
        l.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        return l
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        setNeedsDraw()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        setNeedsDraw()
    }

    func draw() {
        guard let metal, let sv = scrollView, let doc = sv.documentView, let pipeline = DisplayGPU.pipeline,
              let queue = DisplayGPU.queue else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let size = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        if metal.drawableSize != size { metal.drawableSize = size }
        metal.contentsScale = scale
        guard bounds.width >= 1, bounds.height >= 1, let drawable = metal.nextDrawable(),
              let cb = queue.makeCommandBuffer() else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        if let f = frameShown, let tex = f.source.texture(), doc.frame.width > 0, doc.frame.height > 0 {
            // the visible part of the document (the image at its logical size), as a fraction of it
            let b = sv.contentView.bounds, d = doc.frame.size
            let lut = f.lut()
            // texels per screen pixel: enlarged (fewer than one) are drawn sharp, as before
            let screenPerTexel = (d.width * sv.magnification * scale) / CGFloat(tex.width)
            let o = f.source.offsets
            var p = DisplayGPU.Params(
                offset: SIMD4(o[0], o.count > 1 ? o[1] : o[0], o.count > 2 ? o[2] : o[0], 0),
                uvOrigin: SIMD2(Float(b.minX / d.width), Float(b.minY / d.height)),
                uvSize: SIMD2(Float(b.width / d.width), Float(b.height / d.height)),
                channel: Int32(channel == .rgb ? 0 : channel == .r ? 1 : channel == .g ? 2 : 3),
                mono: Int32(f.picture == nil && f.image.channels == 1 ? 1 : 0),
                hasLut: Int32(lut != nil ? 1 : 0),
                judgeStretched: Int32(f.judgeStretched ? 1 : 0),
                clipping: Int32(clipping ? 1 : 0),
                nearest: Int32(screenPerTexel > 1.01 ? 1 : 0))
            enc.setRenderPipelineState(pipeline)
            enc.setVertexBytes(&p, length: MemoryLayout<DisplayGPU.Params>.stride, index: 0)
            enc.setFragmentBytes(&p, length: MemoryLayout<DisplayGPU.Params>.stride, index: 0)
            enc.setFragmentTexture(tex, index: 0)
            enc.setFragmentTexture(lut ?? tex, index: 1)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        enc.endEncoding()
        cb.present(drawable)
        cb.commit()
    }
}
