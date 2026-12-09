// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation
import Metal
import MetalPerformanceShaders

// MARK: - Graphics chip (Metal)
//
// A Gaussian blur on the processor costs time in proportion to its radius (vImage convolves with the
// whole kernel), so wide blurs (large-scale masks, background and halo models) are slow on big images.
// Metal Performance Shaders blur on the graphics chip in about the same time whatever the radius.
// Used for wide blurs only; anything that fails here falls back to the processor, and the result is the
// same to within float rounding (checked by the self-test, `Nebulist --selftest`).

enum GPU {
    /// Blurs from this sigma on go to the graphics chip. Measured on an M4 MacBook Pro (self-test,
    /// 4096 × 3072, graphics chip warmed up): sigma 20 takes 0.05 s on the processor and 0.02 s on the
    /// graphics chip, sigma 80 0.38 s against 0.02 s; sigma 2 is 0.02 s on the processor already.
    static let minSigma: Float = 12

    /// Off with `defaults write local.dracosho.app useGPU -bool false`.
    static var enabled: Bool {
        UserDefaults.standard.object(forKey: "useGPU") as? Bool ?? true
    }

    private static let shared: (device: MTLDevice, queue: MTLCommandQueue)? = {
        guard let d = MTLCreateSystemDefaultDevice(), MPSSupportsMTLDevice(d), let q = d.makeCommandQueue() else { return nil }
        return (d, q)
    }()

    static var available: Bool { shared != nil }
    static var name: String { shared?.device.name ?? "none" }

    /// Gaussian blur of one plane on the graphics chip, edges extended. False when it could not run
    /// (no Metal, image too large, an error): the caller then blurs on the processor.
    static func gaussian(_ plane: inout [Float], width w: Int, height h: Int, sigma: Float) -> Bool {
        guard enabled, let s = shared, w > 0, h > 0, plane.count == w * h, w <= 16384, h <= 16384 else { return false }
        let device = s.device, queue = s.queue
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = device.hasUnifiedMemory ? .shared : .managed
        guard let src = device.makeTexture(descriptor: desc), let dst = device.makeTexture(descriptor: desc),
              let cb = queue.makeCommandBuffer() else { return false }
        let region = MTLRegionMake2D(0, 0, w, h)
        plane.withUnsafeBytes { b in
            if let p = b.baseAddress { src.replace(region: region, mipmapLevel: 0, withBytes: p, bytesPerRow: w * 4) }
        }
        let blur = MPSImageGaussianBlur(device: device, sigma: sigma)
        blur.edgeMode = .clamp
        blur.encode(commandBuffer: cb, sourceTexture: src, destinationTexture: dst)
        if dst.storageMode == .managed, let blit = cb.makeBlitCommandEncoder() {
            blit.synchronize(resource: dst)
            blit.endEncoding()
        }
        cb.commit()
        cb.waitUntilCompleted()
        guard cb.status == .completed, cb.error == nil else { return false }
        plane.withUnsafeMutableBytes { b in
            if let p = b.baseAddress { dst.getBytes(p, bytesPerRow: w * 4, from: region, mipmapLevel: 0) }
        }
        return true
    }
}
