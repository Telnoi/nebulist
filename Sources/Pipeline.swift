// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import Foundation
import SwiftUI
import AppKit

enum Stage: Int, CaseIterable, Identifiable, Codable, Comparable {
    // The lines are separated right after Crop, while the data is still linear; every later step works
    // on the S, H and O lines.
    case input, crop, extract, background, colour, deconvolution, denoise, stretch, starRemoval, combine, processing, starComposer, signature, social
    var id: Int { rawValue }
    static func < (a: Stage, b: Stage) -> Bool { a.rawValue < b.rawValue }

    var title: String {
        switch self {
        case .input: return LS("Load stacks")
        case .crop: return LS("Crop")
        case .background: return LS("Background extraction")
        case .colour: return LS("Colour calibration")
        case .deconvolution: return LS("Deconvolution")
        case .denoise: return LS("Noise reduction")
        case .stretch: return LS("Stretch")
        case .starRemoval: return LS("Star removal")
        case .extract: return LS("Generate S, H, O")
        case .combine: return LS("LRGB combination")
        case .processing: return LS("Processing")
        case .starComposer: return LS("Star composer")
        case .signature: return LS("Signature builder")
        case .social: return LS("Social Media")
        }
    }

    var tool: String {
        switch self {
        case .input: return LS("Draco, colour, RGB, three-plane or mono stacks")
        case .crop: return LS("DynamicCrop")
        case .background: return LS("GraXpert · DeepGradient · built-in")
        case .colour: return LS("Gaia SPCC · broadband colour")
        case .deconvolution: return LS("BlurX · GraXpert · Parallax")
        case .denoise: return LS("NoiseX · GraXpert · Prism")
        case .stretch: return LS("Adaptive stretch")
        case .starRemoval: return LS("StarX · StarNet2 · Axiom")
        case .extract: return LS("Lines from each stack, noise-weighted")
        case .combine: return LS("SHO · HOO · RGB · mono")
        case .processing: return LS("NBN · Curves · Vector Color Grading")
        case .starComposer: return LS("PSCM star colors · StarComposer")
        case .signature: return LS("AI signature designs")
        case .social: return LS("Captions and posting")
        }
    }

    var icon: String {
        switch self {
        case .input: return "tray.and.arrow.down"
        case .crop: return "crop"
        case .background: return "circle.lefthalf.filled"
        case .colour: return "eyedropper.halffull"
        case .deconvolution: return "scope"
        case .denoise: return "wand.and.stars"
        case .stretch: return "chart.line.uptrend.xyaxis"
        case .starRemoval: return "sparkles"
        case .extract: return "square.3.layers.3d"
        case .combine: return "paintpalette"
        case .processing: return "slider.horizontal.3"
        case .starComposer: return "sparkle"
        case .signature: return "signature"
        case .social: return "square.and.arrow.up"
        }
    }

    /// Images before the stretch are linear and need a display stretch to be visible.
    var isLinear: Bool { self < .stretch }

}

enum StageState: Equatable {
    case pending, running(Double), done, skipped, failed(String)
}

/// Which stacks the crop detection looks at (when there are several).
enum CropSource: String, Codable, CaseIterable, Identifiable {
    case both = "All stacks"
    case so = "Stacks with SII"
    case ho = "Stacks with Hα"
    var id: String { rawValue }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "SO only": self = .so
        case "HO only": self = .ho
        default: self = CropSource(rawValue: raw) ?? .both
        }
    }
}

/// How the OIII measured in the SO stack and in the HO stack are combined.
enum OCombine: String, Codable, CaseIterable, Identifiable {
    case preferSO = "Prefer O from SO (fixed weights)"
    case noise = "By noise (1/σ²)"
    var id: String { rawValue }
}

enum StarMethod: String, Codable, CaseIterable, Identifiable {
    case keep = "Keep stars"
    case starX = "StarXTerminator"
    case starNet = "StarNet2"
    case axiom = "SyQon Axiom (SyQon Studio)"
    case syqon = "SyQon Starless (older app)"
    var id: String { rawValue }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = StarMethod(rawValue: raw) ?? (raw == "SyQon Starless" ? .syqon : .starX)
    }
}

enum BackgroundMethod: String, Codable, CaseIterable, Identifiable {
    case graxpert = "GraXpert (AI)"
    case graxpertSampleFree = "GraXpert (sample-free)"
    case deepGradient = "SyQon DeepGradient"
    case reference = "Reference survey (DSS2 or Hα map)"
    case native = "Nebulist (built-in, samples)"
    var id: String { rawValue }
    var usesGraXpert: Bool { self == .graxpert || self == .graxpertSampleFree }
    /// Short name for the menu.
    var menuTitle: String {
        switch self {
        case .graxpert: return LS("GraXpert AI")
        case .graxpertSampleFree: return LS("GraXpert sample-free")
        case .deepGradient: return LS("SyQon DeepGradient")
        case .reference: return LS("Reference survey")
        case .native: return LS("Built-in (samples)")
        }
    }
}

/// GraXpert 4's sample-free background extraction (Siril-style automatic model, no sample points).
/// The defaults are GraXpert's own.
struct GraxpertSampleFree: Codable, Equatable {
    /// 1…10: size of the structures counted as background (larger = only broader gradients).
    var scale = 5.0
    /// ≥ 0: how smooth the fitted background is.
    var smoothness = 1.0
    /// Keeps bright, extended objects (nebula, galaxy) out of the background estimate.
    var protect = true
    /// 0…1: brightness above the background from which structure is protected.
    var protectThreshold = 0.05
    /// 0…1: how strongly protected areas are left out.
    var protectAmount = 0.5
    /// Fits a low-order polynomial instead of a free surface.
    var simplified = true
    /// 1…6: polynomial degree of the simplified model.
    var degree = 1
    /// 1, 2, 4 or 8: works on a reduced copy (faster; the model is smooth anyway).
    var downsample = 4

    init() {}
    private enum CodingKeys: String, CodingKey {
        case scale, smoothness, protect, protectThreshold, protectAmount, simplified, degree, downsample
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = GraxpertSampleFree()
        func v<T: Decodable>(_ k: CodingKeys, _ x: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? x }
        scale = v(.scale, d.scale)
        smoothness = v(.smoothness, d.smoothness)
        protect = v(.protect, d.protect)
        protectThreshold = v(.protectThreshold, d.protectThreshold)
        protectAmount = v(.protectAmount, d.protectAmount)
        simplified = v(.simplified, d.simplified)
        degree = v(.degree, d.degree)
        downsample = v(.downsample, d.downsample)
    }

    /// GraXpert's command-line options for this mode (GraXpert 4.0 or newer).
    var arguments: [String] {
        let ds = [1, 2, 4, 8].contains(downsample) ? downsample : 4
        return ["-interpolation", "sample-free",
                "-sample_free_scale", String(format: "%.1f", min(10, max(1, scale))),
                "-sample_free_smoothness", String(format: "%.2f", max(0, smoothness)),
                "-sample_free_protect", protect ? "true" : "false",
                "-sample_free_protect_threshold", String(format: "%.3f", min(1, max(0, protectThreshold))),
                "-sample_free_protect_amount", String(format: "%.2f", min(1, max(0, protectAmount))),
                "-sample_free_simplified", simplified ? "true" : "false",
                "-sample_free_degree", String(min(6, max(1, degree))),
                "-sample_free_downsample", String(ds)]
    }
}

enum DeconvolutionMethod: String, Codable, CaseIterable, Identifiable {
    case bxt = "BlurXTerminator"
    case graxpert = "GraXpert (AI)"
    case parallax = "SyQon Parallax"
    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: value) ?? .bxt
    }
    var id: String { rawValue }
}

enum DenoiseMethod: String, Codable, CaseIterable, Identifiable {
    case nxt = "NoiseXTerminator"
    case graxpert = "GraXpert (AI)"
    case prism = "SyQon Prism"
    var id: String { rawValue }
}

/// The deconvolution settings of one line.
struct DeconvSet: Codable, Equatable {
    var bxtEnabled = true
    var bxtArgs = ""
    var bxt = RCSettings()
    var deconvMethod: DeconvolutionMethod = .bxt
    var graxpertDeconvMode = "both"
    var graxpertDeconvStrength = 0.5
    var graxpertDeconvPSF = 0.3
    var parallaxModel = "parallax-nano"
    var parallaxFamily = "aesthetics"
    var parallaxCorrection = true
    var parallaxReduction = false
    var parallaxReductionLevel = 5.0
    var parallaxDeblur = true
    var parallaxDeblurStrength = 0.5
}

/// The noise reduction settings of one line.
struct DenoiseSet: Codable, Equatable {
    var nxtEnabled = true
    var nxtArgs = ""
    var nxt = RCSettings()
    var denoiseMethod: DenoiseMethod = .nxt
    var graxpertDenoiseStrength = 0.5
    var prismModel = "prism-essential"
    var prismApplication = 1.0
}

extension PipelineSettings {
    /// The deconvolution settings in use (those of the line being edited when not linked).
    var deconvSet: DeconvSet {
        get {
            DeconvSet(bxtEnabled: bxtEnabled, bxtArgs: bxtArgs, bxt: bxt, deconvMethod: deconvMethod,
                      graxpertDeconvMode: graxpertDeconvMode, graxpertDeconvStrength: graxpertDeconvStrength,
                      graxpertDeconvPSF: graxpertDeconvPSF, parallaxModel: parallaxModel, parallaxFamily: parallaxFamily,
                      parallaxCorrection: parallaxCorrection, parallaxReduction: parallaxReduction,
                      parallaxReductionLevel: parallaxReductionLevel, parallaxDeblur: parallaxDeblur,
                      parallaxDeblurStrength: parallaxDeblurStrength)
        }
        set {
            bxtEnabled = newValue.bxtEnabled; bxtArgs = newValue.bxtArgs; bxt = newValue.bxt
            deconvMethod = newValue.deconvMethod; graxpertDeconvMode = newValue.graxpertDeconvMode
            graxpertDeconvStrength = newValue.graxpertDeconvStrength; graxpertDeconvPSF = newValue.graxpertDeconvPSF
            parallaxModel = newValue.parallaxModel; parallaxFamily = newValue.parallaxFamily
            parallaxCorrection = newValue.parallaxCorrection; parallaxReduction = newValue.parallaxReduction
            parallaxReductionLevel = newValue.parallaxReductionLevel; parallaxDeblur = newValue.parallaxDeblur
            parallaxDeblurStrength = newValue.parallaxDeblurStrength
        }
    }

    /// The noise reduction settings in use (those of the line being edited when not linked).
    var denoiseSet: DenoiseSet {
        get {
            DenoiseSet(nxtEnabled: nxtEnabled, nxtArgs: nxtArgs, nxt: nxt, denoiseMethod: denoiseMethod,
                       graxpertDenoiseStrength: graxpertDenoiseStrength, prismModel: prismModel,
                       prismApplication: prismApplication)
        }
        set {
            nxtEnabled = newValue.nxtEnabled; nxtArgs = newValue.nxtArgs; nxt = newValue.nxt
            denoiseMethod = newValue.denoiseMethod; graxpertDenoiseStrength = newValue.graxpertDenoiseStrength
            prismModel = newValue.prismModel; prismApplication = newValue.prismApplication
        }
    }
}

struct PipelineSettings: Codable, Equatable {
    var cropEnabled = true
    var cropAutomatic = true
    var crop = CropRect()
    var cropMargin = 8
    /// SHO: which stacks the edge detection uses (both = union of the two).
    var cropSource: CropSource = .both
    /// HO only: also test every colour channel separately.
    var cropCheckChannels = false
    /// HO only: find the low-overlap band from its higher noise.
    var cropNoiseProfile = true
    /// HO only: rows/columns stacked from fewer than this share of the frames are cropped (%).
    /// Noise grows as 1/√frames, so 70 % coverage ≈ 20 % more noise than the inside.
    var cropMinCoverage = 70.0
    /// HO only: how far in from each border the noise profile searches (px).
    var cropSearchDepth = 400
    /// The shape preset applied to the current crop frame.
    var cropAspect: CropAspect = .free

    var backgroundEnabled = true
    var backgroundMethod: BackgroundMethod = .graxpert
    var graxpertSmoothing = 0.0
    var graxpertCorrection = "Subtraction"
    var graxpertAIVersion = ""
    var graxpertSampleFree = GraxpertSampleFree()
    /// Built-in sample-based background extraction.
    var nativeBG = NativeBGParams()
    /// Gradient correction against a reference survey (Finkbeiner's Hα map).
    var referenceBG = ReferenceBGParams()
    /// GraXpert: use the graphics chip for its AI models.
    var graxpertGPU = true
    /// GraXpert: image tiles processed at once (denoising and deconvolution).
    var graxpertBatch = 4

    var bxtEnabled = true
    var bxtArgs = ""
    var bxt = RCSettings()
    var nxtEnabled = true
    var nxtArgs = ""
    var nxt = RCSettings()

    var deconvMethod: DeconvolutionMethod = .bxt
    /// GraXpert deconvolution: "deconv-stellar", "deconv-obj" or "both" (stars first, then nebula).
    var graxpertDeconvMode = "both"
    var graxpertDeconvStrength = 0.5
    var graxpertDeconvPSF = 0.3
    var parallaxModel = "parallax-nano"
    var parallaxFamily = "aesthetics"
    var parallaxCorrection = true
    var parallaxReduction = false
    var parallaxReductionLevel = 5.0
    var parallaxDeblur = true
    var parallaxDeblurStrength = 0.5

    var denoiseMethod: DenoiseMethod = .nxt
    var graxpertDenoiseStrength = 0.5
    var prismModel = "prism-essential"
    var prismApplication = 1.0

    /// Deconvolution and noise reduction: one set of settings for all lines (linked), or one per line.
    /// Not linked, the settings above are those of the line being edited (`deconvLine`, `denoiseLine`);
    /// the other lines' are kept in `lineDeconv` / `lineDenoise`.
    var linkDeconv = true
    var linkDenoise = true
    var deconvLine = ""
    var denoiseLine = ""
    var lineDeconv: [String: DeconvSet] = [:]
    var lineDenoise: [String: DenoiseSet] = [:]

    var stretch = Stretch.Params()
    /// For inverting existing stretch files in Star Composer only.
    var legacyStretchSkyBalance = false
    /// Stretch settings of each narrowband line (S, H, O) when the lines are not linked.
    var lineStretch: [String: Stretch.Params] = [:]
    /// Broadband colour: photometric colour calibration against Gaia (after background extraction).
    var colourCalibration = true
    var colourWhite: WhiteReference = .averageGalaxy
    var colourOptics = SPCCOptics()
    /// Broadband colour: green cast removal before the stretch.
    var greenRemoval: GreenRemoval = .automatic
    /// RGB with an Hα line: the Hα is added to the red of the RGB image (HaRGB).
    var haIntoRGB = true
    /// How strongly the continuum-subtracted Hα is added (1 = once more its own strength in red).
    var haStrength: Double = 2.0

    var starMethod: StarMethod = .starX
    var sxtArgs = ""
    var sxt = RCSettings()
    var syqonDevice = "GPU"
    var starnetStride = 256
    var starnetUpsample = false
    var axiomModel = "axiom-mini"

    /// O = blue·blueWeight + green·greenWeight (Cuiv: 0.3 / 0.7), when not weighted by noise
    var blueWeight = 0.3
    var greenWeight = 0.7
    /// Green and blue of a colour stack are matched and weighted by their noise (instead of the fixed weights).
    var autoGreenBlue = true
    /// Final O = O1·o1Weight + O2·(1 − o1Weight) (Cuiv: 0.8 / 0.2), with "Prefer O from SO"
    var o1Weight = 0.8
    var oCombine: OCombine = .preferSO
    /// Stacks from different files are registered to the Hα (or first) stack on their stars.
    var alignInputs = true
    /// Treat the input as linear even if it looks stretched.
    var forceLinear = false

    var lrgb = LRGB.Params()
    var outputName = "SHO"
    var tools = ToolPaths()
    /// Where the work files go; empty = a "DracoSHO work" folder next to the output.
    var workFolder = ""

    init() {}

    private enum CodingKeys: String, CodingKey {
        case cropEnabled, cropAutomatic, crop, cropMargin, cropSource, cropCheckChannels, cropNoiseProfile, cropMinCoverage, cropSearchDepth
        case cropAspect
        case backgroundEnabled, graxpertSmoothing, graxpertCorrection, graxpertAIVersion, graxpertSampleFree, nativeBG, referenceBG
        case bxtEnabled, bxtArgs, bxt, nxtEnabled, nxtArgs, nxt, stretch, legacyStretchSkyBalance, starMethod, sxtArgs, syqonDevice
        case blueWeight, greenWeight, o1Weight, lrgb, outputName, tools, workFolder
        case autoGreenBlue, oCombine, alignInputs, forceLinear, lineStretch
        case linkDeconv, linkDenoise, deconvLine, denoiseLine, lineDeconv, lineDenoise
        case colourCalibration, colourWhite, colourOptics, greenRemoval, haIntoRGB, haStrength
        case backgroundMethod, graxpertGPU, graxpertBatch
        case deconvMethod, graxpertDeconvMode, graxpertDeconvStrength, graxpertDeconvPSF
        case parallaxModel, parallaxFamily, parallaxCorrection, parallaxReduction, parallaxReductionLevel
        case parallaxDeblur, parallaxDeblurStrength
        case denoiseMethod, graxpertDenoiseStrength, prismModel, prismApplication
        case sxt, starnetStride, starnetUpsample, axiomModel
    }

    /// Tolerant decoding: settings saved by an older version keep working when new options are added.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ k: CodingKeys, _ d: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? d }
        let d = PipelineSettings()
        cropEnabled = v(.cropEnabled, d.cropEnabled)
        crop = v(.crop, d.crop)
        cropAutomatic = v(.cropAutomatic, crop.isEmpty)
        cropMargin = v(.cropMargin, d.cropMargin)
        cropSource = v(.cropSource, d.cropSource)
        cropCheckChannels = v(.cropCheckChannels, d.cropCheckChannels)
        cropNoiseProfile = v(.cropNoiseProfile, d.cropNoiseProfile)
        cropMinCoverage = v(.cropMinCoverage, d.cropMinCoverage)
        cropSearchDepth = v(.cropSearchDepth, d.cropSearchDepth)
        cropAspect = v(.cropAspect, d.cropAspect)
        backgroundEnabled = v(.backgroundEnabled, d.backgroundEnabled)
        graxpertSmoothing = v(.graxpertSmoothing, d.graxpertSmoothing)
        graxpertCorrection = v(.graxpertCorrection, d.graxpertCorrection)
        graxpertAIVersion = v(.graxpertAIVersion, d.graxpertAIVersion)
        graxpertSampleFree = v(.graxpertSampleFree, d.graxpertSampleFree)
        referenceBG = v(.referenceBG, d.referenceBG)
        nativeBG = v(.nativeBG, d.nativeBG)
        bxtEnabled = v(.bxtEnabled, d.bxtEnabled)
        bxtArgs = v(.bxtArgs, d.bxtArgs)
        bxt = v(.bxt, d.bxt)
        nxtEnabled = v(.nxtEnabled, d.nxtEnabled)
        nxtArgs = v(.nxtArgs, d.nxtArgs)
        nxt = v(.nxt, d.nxt)
        stretch = v(.stretch, d.stretch)
        struct OldStretch: Decodable { let neutralBackground: Bool? }
        let oldStretch = try? c.decode(OldStretch.self, forKey: .stretch)
        legacyStretchSkyBalance = v(.legacyStretchSkyBalance, oldStretch?.neutralBackground ?? false)
        starMethod = v(.starMethod, d.starMethod)
        sxtArgs = v(.sxtArgs, d.sxtArgs)
        syqonDevice = v(.syqonDevice, d.syqonDevice)
        blueWeight = v(.blueWeight, d.blueWeight)
        greenWeight = v(.greenWeight, d.greenWeight)
        o1Weight = v(.o1Weight, d.o1Weight)
        autoGreenBlue = v(.autoGreenBlue, d.autoGreenBlue)
        oCombine = v(.oCombine, d.oCombine)
        alignInputs = v(.alignInputs, d.alignInputs)
        forceLinear = v(.forceLinear, d.forceLinear)
        lineStretch = v(.lineStretch, d.lineStretch)
        linkDeconv = v(.linkDeconv, d.linkDeconv)
        linkDenoise = v(.linkDenoise, d.linkDenoise)
        deconvLine = v(.deconvLine, d.deconvLine)
        denoiseLine = v(.denoiseLine, d.denoiseLine)
        lineDeconv = v(.lineDeconv, d.lineDeconv)
        lineDenoise = v(.lineDenoise, d.lineDenoise)
        colourCalibration = v(.colourCalibration, d.colourCalibration)
        colourWhite = v(.colourWhite, d.colourWhite)
        colourOptics = v(.colourOptics, d.colourOptics)
        greenRemoval = v(.greenRemoval, d.greenRemoval)
        haIntoRGB = v(.haIntoRGB, d.haIntoRGB)
        haStrength = v(.haStrength, d.haStrength)
        lrgb = v(.lrgb, d.lrgb)
        outputName = v(.outputName, d.outputName)
        tools = v(.tools, d.tools)
        workFolder = v(.workFolder, d.workFolder)
        backgroundMethod = v(.backgroundMethod, d.backgroundMethod)
        graxpertGPU = v(.graxpertGPU, d.graxpertGPU)
        graxpertBatch = v(.graxpertBatch, d.graxpertBatch)
        deconvMethod = v(.deconvMethod, d.deconvMethod)
        graxpertDeconvMode = v(.graxpertDeconvMode, d.graxpertDeconvMode)
        graxpertDeconvStrength = v(.graxpertDeconvStrength, d.graxpertDeconvStrength)
        graxpertDeconvPSF = v(.graxpertDeconvPSF, d.graxpertDeconvPSF)
        parallaxModel = v(.parallaxModel, d.parallaxModel)
        parallaxFamily = v(.parallaxFamily, d.parallaxFamily)
        parallaxCorrection = v(.parallaxCorrection, d.parallaxCorrection)
        parallaxReduction = v(.parallaxReduction, d.parallaxReduction)
        parallaxReductionLevel = v(.parallaxReductionLevel, d.parallaxReductionLevel)
        parallaxDeblur = v(.parallaxDeblur, d.parallaxDeblur)
        parallaxDeblurStrength = v(.parallaxDeblurStrength, d.parallaxDeblurStrength)
        denoiseMethod = v(.denoiseMethod, d.denoiseMethod)
        graxpertDenoiseStrength = v(.graxpertDenoiseStrength, d.graxpertDenoiseStrength)
        prismModel = v(.prismModel, d.prismModel)
        prismApplication = v(.prismApplication, d.prismApplication)
        sxt = v(.sxt, d.sxt)
        starnetStride = v(.starnetStride, d.starnetStride)
        starnetUpsample = v(.starnetUpsample, d.starnetUpsample)
        axiomModel = v(.axiomModel, d.axiomModel)
    }
}

enum InputMode: String, CaseIterable, Identifiable {
    case combined = "One Draco file"
    case separate = "Two files"
    var id: String { rawValue }
}

/// An image found inside the combined Draco file.
struct DracoLayer: Identifiable, Equatable {
    let index: Int
    let filter: String
    let extname: String
    let frames: Int?
    let exposure: Double?
    let width: Int
    let height: Int
    var id: Int { index }

    var label: String {
        var parts = ["#\(index + 1)"]
        if !filter.isEmpty { parts.append(LS("FILTER {0}", filter)) }
        if !extname.isEmpty { parts.append(LS("EXTNAME {0}", extname)) }
        if let f = frames { parts.append(LS("{0} frames", f)) }
        if let e = exposure { parts.append(String(format: LS("%.0f min"), e / 60)) }
        return parts.joined(separator: " · ")
    }

    /// "SO", "HO" or nil, from the FILTER keyword first, then EXTNAME.
    var role: String? {
        for raw in [filter, extname] {
            let t = raw.uppercased().replacingOccurrences(of: " ", with: "")
            if t.isEmpty { continue }
            if t.hasPrefix("SO") || t.contains("SII") || t.contains("S2") { return "SO" }
            if t.hasPrefix("HO") || t.contains("HA") || t.contains("H-ALPHA") { return "HO" }
        }
        return nil
    }
}

@MainActor
final class Pipeline: ObservableObject {
    /// Where the lines' pixels lie on the sky (for the position under the pointer): from step 4's
    /// reference method, the Star composer, or solved once for the readout. `size`: the image it was
    /// solved on (the same field as every result from Crop on, at that size).
    @Published var skySolution: (solution: PlateSolution, size: CGSize)?
    private var skySolveKey: String?
    private var skySolveTask: Task<Void, Never>?
    private var solvedSky: (key: String, solution: PlateSolution)?

    private func skySolveKey(for url: URL) -> String {
        let version = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let modified = version?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
        return "\(url.path)|\(modified)|\(version?.fileSize ?? -1)|\(BlindCatalogue.folder)"
    }

    /// Solves the first line once, quietly, when the pointer readout needs a solution and none exists.
    func ensureSkySolution() {
        // the first line's earliest result still on disk (Generate S, H, O's files may have been left out)
        guard skySolution == nil, !running, let item = items(.extract).first,
              let url = [Stage.background, .extract, .colour, .deconvolution, .denoise].lazy
                .compactMap({ self.output($0, item) })
                .first(where: { FileManager.default.fileExists(atPath: $0.path) }) else { return }
        let key = skySolveKey(for: url)
        guard skySolveKey != key else { return }
        skySolveTask?.cancel()
        skySolveKey = key
        skySolveTask = Task { [self] in
            defer { if skySolveKey == key { skySolveTask = nil } }
            do {
                let img = try await Task.detached { try FITS.read(url) }.value
                let sol = try await PlateSolver.solve(image: img, hints: SolveHints.from(header: img.header), log: { _ in })
                guard skySolveKey == key, !Task.isCancelled else { return }
                solvedSky = (key, sol)
                skySolution = (sol, CGSize(width: img.width, height: img.height))
                addLog("Plate solved for the sky position under the pointer: \(sol.summary)")
            } catch {
                guard skySolveKey == key, !Task.isCancelled else { return }
                addLog("Sky position under the pointer: plate solving failed (\(error.localizedDescription)).")
            }
        }
    }

    func clearSkySolution() {
        skySolveTask?.cancel()
        skySolveTask = nil
        solvedSky = nil
        skySolution = nil
        skySolveKey = nil
    }
    /// Kept for older callers; loading no longer has modes (every file becomes one or more sources).
    @Published var inputMode: InputMode = .combined

    /// The stacks loaded, each with the lines it gives. Change through `setSources` (names them).
    @Published private(set) var sources: [InputSource] = [] {
        didSet {
            guard oldValue != sources else { return }
            if !restoringProject {
                workDirOverride = nil             // new stacks: no longer the open project's folder
                settings.crop = CropRect()        // another set of stacks: detect the edges again
                settings.cropAutomatic = true
                cropDetectionRevision += 1
                clearLaterResults(.input)         // Processing and the Star composer held the previous image
            }
            resetAll()
            updateInputSize()
        }
    }
    /// A note on the loaded stacks (kinds to check, unreadable files).
    @Published private(set) var sourceMessage: String?
    /// The input looks stretched (not linear): the linear steps are skipped (set by "Load stacks").
    @Published private(set) var inputStretched = false
    /// What the linearity check found (per stack), shown under Load stacks.
    @Published private(set) var linearityNote: String?

    /// The first stack's file (names, recent files, AstroBin search).
    var combinedURL: URL? {
        get { sources.first?.url }
        set { if let u = newValue { assign(urls: [u]) } else { setSources([]) } }
    }
    var soURL: URL? { sources.first { $0.kind == .so }?.url }
    var hoURL: URL? { sources.first { $0.kind == .ho }?.url }

    /// Stacks that take part (not set to "Not used").
    var activeSources: [InputSource] { sources.filter { $0.kind != .ignore } }

    /// The lines the workflow has (S, H, O, then the broadband R, G, B).
    var lines: [Line] { Array(Set(activeSources.flatMap(\.kind.lines))).sorted() }

    /// The narrowband lines (S, H, O).
    var narrowLines: [Line] { lines.filter { !$0.isBroadband } }

    /// A broadband RGB stack is loaded (the image itself without narrowband, else the star colours).
    var hasBroadband: Bool { lines.contains(.R) && lines.contains(.G) && lines.contains(.B) }

    /// No SII line: the HOO palette (R = H, G = B = O).
    var hoOnly: Bool { !narrowLines.contains(.S) && narrowLines.contains(.H) && narrowLines.contains(.O) }

    /// "SHO", "HOO", "Hα", "RGB"… (for file names, captions and the signature).
    var palette: String {
        let l = narrowLines
        if l.isEmpty { return hasBroadband ? "RGB" : "–" }
        if haRGB { return "HaRGB" }
        if l == [.S, .H, .O] { return "SHO" }
        if l == [.H, .O] { return "HOO" }
        if l.count == 1 { return l[0].name }
        return l.map(\.rawValue).joined() + (l.count == 2 ? l.last!.rawValue : "")
    }

    /// The palette as shown: with broadband next to narrowband, the RGB stack gives the star colours.
    var paletteName: String {
        !narrowLines.isEmpty && hasBroadband ? palette + " + RGB stars" : palette
    }

    /// The stacks are being recognised from their pixels.
    @Published private(set) var analysingSources = false
    private var analysisTask: Task<Void, Never>?

    /// Line names as items ("S", "H", "O"); a broadband-only workflow has one colour image, "RGB".
    var stacks: [String] {
        if broadbandOnly { return ["RGB"] }
        if haRGB { return ["RGB", "H"] }
        return lines.map(\.rawValue)
    }

    /// RGB with Hα as its only narrowband line, and Hα to be added to it: one colour image results.
    var haRGB: Bool { hasBroadband && narrowLines == [.H] && settings.haIntoRGB }

    /// The result is one broadband colour image (RGB, or HaRGB).
    var colourWorkflow: Bool { broadbandOnly || haRGB }

    /// What a step works on: in HaRGB the Hα joins the colour image in the Stretch step, after which
    /// only the colour image goes on.
    func workItems(_ stage: Stage) -> [String] {
        haRGB && stage >= .stretch ? ["RGB"] : stacks
    }

    /// Only broadband colour (no narrowband line): the image stays one colour image from start to end,
    /// as the tools (GraXpert, BlurX, NoiseX, StarX…) work best on colour images, and is stretched with
    /// the colour-preserving HyperMetric stretch.
    var broadbandOnly: Bool { narrowLines.isEmpty && hasBroadband }

    /// Steps that have nothing to do for this data: shown greyed out and passed through when run.
    func notApplicable(_ stage: Stage) -> Bool {
        // colour calibration only helps a broadband colour result (narrowband colours are a palette;
        // their stars are calibrated in the Star composer), judged from the stacks loaded right now
        if stage == .colour {
            // nothing loaded yet: not decided, so not greyed out
            guard !activeSources.isEmpty else { return false }
            return !colourWorkflow || !settings.colourCalibration
        }
        // separate mono stacks, one per line: every stack already is its line
        if stage == .extract && monoLinesOnly { return true }
        guard colourWorkflow else { return false }
        switch stage {
        case .extract: return broadbandOnly && activeSources.count == 1
        case .combine: return true
        default: return false
        }
    }

    /// Only mono stacks (not raw colour mosaics), each line once: nothing to take out of the stacks or to
    /// merge in “Generate S, H, O”. A second stack of the same line, or a colour stack, needs it again.
    var monoLinesOnly: Bool {
        let list = activeSources
        guard !list.isEmpty, list.allSatisfy({ $0.effectivePlanes == 1 }) else { return false }
        let lines = list.flatMap(\.kind.lines)
        return Set(lines).count == lines.count
    }

    /// The next step that has something to do for this data (greyed-out steps are passed over).
    func nextStage(after stage: Stage) -> Stage? {
        var r = stage.rawValue + 1
        while let s = Stage(rawValue: r) {
            if !notApplicable(s) { return s }
            r += 1
        }
        return nil
    }

    /// The step's short description in the workflow list, for this data.
    func stageTool(_ stage: Stage) -> String {
        if stage == .colour {
            if activeSources.isEmpty { return stage.tool }
            if !colourWorkflow { return LS("Not needed: narrowband (stars are calibrated in the Star composer)") }
            if !settings.colourCalibration { return LS("Off") }
            return stage.tool
        }
        if stage == .extract && monoLinesOnly { return LS("Not needed: each line has its own stack") }
        guard colourWorkflow else { return stage.tool }
        switch stage {
        case .extract:
            if haRGB { return LS("Hα and the colour image from the stacks") }
            return activeSources.count == 1 ? "Not needed: one colour stack" : LS("R, G, B from the stacks, merged")
        case .stretch: return haRGB ? "Hα added, HyperMetric stretch" : LS("HyperMetric stretch (colour-preserving)")
        case .combine: return LS("Not needed: already a colour image")
        default: return stage.tool
        }
    }

    /// Recently opened files (newest first), for File ▸ Open Recent.
    @Published private(set) var recentFiles: [URL] =
        (UserDefaults.standard.stringArray(forKey: "recentFiles") ?? []).map { URL(fileURLWithPath: $0) }

    /// Set while a project is being opened: its input copy is not listed as a recent file itself.
    private var restoringProject = false

    /// A project folder (holds project.json).
    static func isProject(_ url: URL) -> Bool { projectFolder(url) != nil }

    /// The project folder for a folder or its project.json, if it is one.
    static func projectFolder(_ url: URL) -> URL? {
        let folder = url.lastPathComponent == "project.json" ? url.deletingLastPathComponent() : url
        return FileManager.default.fileExists(atPath: folder.appendingPathComponent("project.json").path) ? folder : nil
    }

    /// Lists a saved or opened project under File ▸ Open Recent.
    func noteRecentProject(_ folder: URL) { addRecent(folder) }

    private func addRecent(_ u: URL) {
        let url = Self.projectFolder(u) ?? u   // a project is listed by its folder
        var list = recentFiles.filter { $0.standardizedFileURL != url.standardizedFileURL }
        list.insert(url, at: 0)
        recentFiles = Array(list.prefix(10))
        UserDefaults.standard.set(recentFiles.map(\.path), forKey: "recentFiles")
        NSDocumentController.shared.noteNewRecentDocumentURL(url)   // also lists it on the Dock icon
    }

    func clearRecent() {
        recentFiles = []
        UserDefaults.standard.removeObject(forKey: "recentFiles")
        NSDocumentController.shared.clearRecentDocuments(nil)
    }

    /// Opens a file from Open Recent; drops it from the list when it no longer exists.
    func openRecent(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            recentFiles.removeAll { $0 == url }
            UserDefaults.standard.set(recentFiles.map(\.path), forKey: "recentFiles")
            addLog("“\(url.lastPathComponent)” no longer exists at \(url.deletingLastPathComponent().path).")
            return
        }
        guard StackFile.isStack(url) else {
            addLog("“\(url.lastPathComponent)” is not a FITS, XISF or TIFF file or a project.")
            return
        }
        assign(urls: [url])
    }

    @Published var outputFolder: URL?

    /// Items of a step: the stacks up to Crop, then the lines.
    func items(_ stage: Stage) -> [String] {
        let names = activeSources.map(\.name)
        let l = stacks
        switch stage {
        case .input, .crop: return names
        case .extract: return l + extractParts
        case .stretch: return workItems(.stretch)
        case .starRemoval:
            let w = workItems(.starRemoval)
            return w + w.map { "\($0) stars" }
        case .combine: return ["SHO"]
        case .processing: return ["Result"]
        case .starComposer, .signature, .social: return ["Final"]
        default: return l
        }
    }

    /// The single measurements of a line that is combined from several stacks ("O from SO"…).
    var extractParts: [String] {
        var out: [String] = []
        for line in lines {
            let from = activeSources.filter { $0.kind.lines.contains(line) }
            if from.count > 1 { out += from.map { "\(line.rawValue) from \($0.name)" } }
        }
        return out
    }

    @Published var settings: PipelineSettings { didSet { save() } }

    @Published private(set) var states: [Stage: StageState] = [:]
    @Published private(set) var outputs: [String: URL] = [:]
    @Published private(set) var log: [String] = []
    @Published private(set) var running = false
    @Published private(set) var currentStage: Stage?
    @Published private(set) var finalFile: URL?
    @Published private(set) var inputSize: CGSize?

    /// Parameter documents from `rc-astro <product> --json`, keyed "bxt" / "nxt".
    @Published private(set) var rcProducts: [String: RCProduct] = [:]
    @Published private(set) var rcErrors: [String: String] = [:]

    @Published var selectedStage: Stage = .input {
        didSet {
            // the shown image must be one this step has (coming back from Processing, Star composer…)
            let list = items(selectedStage)
            if !list.contains(selectedItem) { selectedItem = list.first ?? "" }
        }
    }
    @Published var selectedItem = ""

    private var task: Task<Void, Never>?
    private var previewCache: [String: AstroImage] = [:]
    /// The last three full-resolution images shown while zoomed (S, H, O for the live combination).
    private var fullCache: [(key: String, image: AstroImage)] = []
    /// Pixel size of result files, read from their headers (key: path, size and date of the file).
    private var pixelSizes: [String: CGSize] = [:]

    /// The real pixel size of a step's result (from its file), or nil when it has none yet.
    func pixelSize(_ stage: Stage, _ item: String) -> CGSize? {
        guard let url = output(stage, item) else { return nil }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let stamp = "\((attrs?[.size] as? NSNumber)?.intValue ?? 0)|\((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        let key = url.path + "|" + stamp
        if let s = pixelSizes[key] { return s }
        guard url.pathExtension.lowercased().hasPrefix("fit"),
              let h = try? FITS.hdus(url).first(where: { $0.isImage }) else { return nil }
        let s = CGSize(width: h.fullWidth, height: h.fullHeight)
        if pixelSizes.count > 200 { pixelSizes.removeAll() }
        pixelSizes[key] = s
        return s
    }
    /// Preview keys, least recently used first.
    private var previewOrder: [String] = []
    private static let fullCacheLimit = max(Int64(1) << 30, Int64(ProcessInfo.processInfo.physicalMemory / 5))
    private static let previewCacheLimit = max(Int64(256) << 20, Int64(ProcessInfo.processInfo.physicalMemory / 24))
    private static func bytes(_ images: [AstroImage]) -> Int64 {
        images.reduce(Int64(0)) { $0 + Int64($1.pixels.count) * 4 }
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: "pipelineSettings"),
           let s = try? JSONDecoder().decode(PipelineSettings.self, from: data) {
            settings = s
        } else {
            settings = PipelineSettings()
        }
        for s in Stage.allCases { states[s] = .pending }
        Task { await loadRCProducts() }
    }

    /// Asks rc-astro for the full list of BlurXTerminator / NoiseXTerminator options.
    func loadRCProducts() async {
        let path = settings.tools.rcAstro
        for key in ["bxt", "nxt", "sxt"] {
            rcErrors[key] = nil
            let box = LineBox()
            do {
                let r = try await ToolProcess.run(path, [key, "--json"]) { box.append($0) }
                let text = box.text
                if let doc = RCProduct.parse(Data(text.utf8)) {
                    rcProducts[key] = doc
                } else {
                    rcErrors[key] = r.code == 77
                        ? "Not licensed on this Mac."
                        : "Could not read the option list (exit \(r.code)). \(r.tail)"
                }
            } catch {
                rcErrors[key] = error.localizedDescription
            }
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: "pipelineSettings")
        }
    }

    static func key(_ stage: Stage, _ item: String) -> String { "\(stage.rawValue)|\(item)" }

    func output(_ stage: Stage, _ item: String) -> URL? { outputs[Self.key(stage, item)] }

    /// Folder of the input file(s): default place for results.
    var inputFolder: URL? { sources.first?.url.deletingLastPathComponent() }

    /// While a saved project is open: its own work folder (in the app's caches), so working on it does
    /// not fill the project folder; Save writes the results into the project, compressed.
    var workDirOverride: URL?

    var workDir: URL? {
        if let o = workDirOverride { return o }
        let custom = settings.workFolder.trimmingCharacters(in: .whitespaces)
        if !custom.isEmpty {
            // One subfolder per image, named after the (first) input file.
            let name = sources.first?.url.deletingPathExtension().lastPathComponent ?? "Untitled"
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
                .appendingPathComponent(name, isDirectory: true)
        }
        guard let base = outputFolder ?? inputFolder else { return nil }
        return base.appendingPathComponent("DracoSHO work", isDirectory: true)
    }

    var inputsReady: Bool { !activeSources.isEmpty && !lines.isEmpty }

    var canRun: Bool { inputsReady && !running }

    // MARK: Loading

    /// Gives every stack a unique name ("HO", "SO", "Ha", "HO 2"…) and uses the list.
    func setSources(_ list: [InputSource]) {
        var named = list
        var used: [String: Int] = [:]
        for i in named.indices {
            let base = named[i].kind.short
            let n = (used[base] ?? 0) + 1
            used[base] = n
            named[i].name = n == 1 ? base : "\(base) \(n)"
        }
        let guessed = named.filter { $0.guessed && $0.kind != .ignore }
        sourceMessage = guessed.isEmpty ? nil
            : "Please check \(guessed.map(\.name).joined(separator: ", ")): \(guessed.count == 1 ? "it was" : "they were") not recognised with certainty."
        sources = named
        if !items(selectedStage).contains(selectedItem) { selectedItem = items(selectedStage).first ?? "" }
    }

    /// Changes what one stack is (from the table).
    func setKind(_ kind: SourceKind, for id: UUID) {
        var list = sources
        guard let i = list.firstIndex(where: { $0.id == id }) else { return }
        list[i].kind = kind
        list[i].guessed = false
        list[i].basis = "you"
        // a raw mosaic set to a colour kind is debayered (RGGB unless the header said otherwise)
        if list[i].planes == 1 && kind.isColourStack && list[i].bayer == nil { list[i].bayer = "RGGB" }
        if kind.isColourStack == false && list[i].planes == 1 { list[i].bayer = nil }
        setSources(list)
    }

    func removeSource(_ id: UUID) {
        setSources(sources.filter { $0.id != id })
    }

    /// Opens dropped or chosen files: their stacks replace the current ones.
    func assign(urls: [URL]) {
        setSources(scan(urls))
        if let u = urls.first { addRecent(u) }
        logSources()
        recognise()
    }

    /// Adds stacks from more files (for example a mono SII stack next to a Draco file).
    func add(urls: [URL]) {
        setSources(sources + scan(urls))
        logSources()
        recognise()
    }

    /// Stacks the header or name did not identify are recognised from their pixels (in the background):
    /// which channels carry nebula, whether green and blue share OIII, how bright each red line is, and how
    /// mono stacks match the colour ones.
    private func recognise() {
        analysisTask?.cancel()
        let list = sources
        guard list.contains(where: { $0.basis == "guess" || ($0.planes == 1 && $0.bayer == nil) }) else { return }
        analysingSources = true
        analysisTask = Task { [weak self] in
            let feats = await Task.detached { () -> [UUID: SourceFeatures] in
                var out: [UUID: SourceFeatures] = [:]
                for src in list where src.kind != .ignore {
                    if Task.isCancelled { break }
                    guard let img = try? src.read() else { continue }
                    out[src.id] = SourceAnalysis.features(img, exposure: src.exposure)
                }
                return out
            }.value
            guard let self, !Task.isCancelled else { return }
            self.analysingSources = false
            // only if the stacks are still the ones analysed (the user may have changed a kind meanwhile)
            guard self.sources.map(\.id) == list.map(\.id) else { return }
            // refine() keeps what the header, the name or the user decided
            let current = SourceAnalysis.refine(self.sources, features: feats)
            if current != self.sources {
                self.setSources(current)
                for src in current where src.basis == "image" {
                    self.addLog("\(src.name): \(src.kind.menuTitle) — \(src.note ?? "")")
                }
                self.logSources()
            }
        }
    }

    private func scan(_ urls: [URL]) -> [InputSource] {
        var out: [InputSource] = []
        for u in urls where StackFile.isStack(u) {
            do {
                var found = try SourceScanner.scan(u)
                // Two colour images that the header does not tell apart (a Draco file without FILTER
                // keywords): the first is taken as SO, the second as HO, to be checked in the table.
                let colour = found.indices.filter { found[$0].planes >= 3 }
                if colour.count == 2, found[colour[0]].kind == found[colour[1]].kind, found[colour[0]].guessed {
                    found[colour[0]].kind = .so
                    found[colour[1]].kind = .ho
                }
                out += found
            } catch {
                addLog("“\(u.lastPathComponent)” could not be read: \(error.localizedDescription)")
            }
        }
        return out
    }

    private func logSources() {
        guard !sources.isEmpty else { return }
        let list = activeSources.map { "\($0.name) (\($0.kind.lines.map(\.rawValue).joined(separator: "+")))" }
        addLog("Stacks: " + list.joined(separator: ", ") + " → " + (lines.isEmpty ? "no lines" : paletteName))
    }

    /// The stack the others are aligned to: the first with Hα, else the first narrowband one, else the first.
    var referenceSource: InputSource? {
        activeSources.first { $0.kind.lines.contains(.H) }
            ?? activeSources.first { $0.kind.lines.contains { !$0.isBroadband } }
            ?? activeSources.first
    }

    func addLog(_ text: String) {
        // English log lines in American spelling too (German ones come translated already)
        let s = Lang.isGerman ? text : American.spelling(text)
        let f = DateFormatter()
        f.timeStyle = .medium
        log.append("\(f.string(from: Date()))  \(s)")
        print(s)   // also to the terminal (and run-log.txt when started with tee)
        fflush(stdout)
        if log.count > 500 { log.removeFirst(log.count - 500) }
    }

    private func updateInputSize() {
        if let r = referenceSource { inputSize = CGSize(width: r.width, height: r.height) } else { inputSize = nil }
    }

    /// File ▸ New: forgets the inputs, results and log (files on disk stay).
    func newSession() {
        task?.cancel()
        analysisTask?.cancel()
        analysingSources = false
        setSources([])
        outputFolder = nil
        sourceMessage = nil
        inputStretched = false
        linearityNote = nil
        log = []
        selectedStage = .input
        selectedItem = ""
        resetAll()
    }

    func resetAll() {
        // every cached preview (here and in the views) belonged to the previous stacks
        outputRevision += 1
        clearSkySolution()
        for s in Stage.allCases { states[s] = .pending }
        droppedKeys = []
        // the signed image belonged to the previous file
        SignatureModel.shared.reset()
        SocialModel.shared.reset()
        outputs = [:]
        previewCache = [:]
        previewOrder = []
        fullCache = []
        finalFile = nil
    }

    // MARK: Running

    /// True when every step before `stage` has produced its files in this session.
    func prerequisitesDone(for stage: Stage) -> Bool {
        guard stage > .input, let prev = Stage(rawValue: stage.rawValue - 1) else { return true }
        return items(prev).filter { !$0.contains("stars") && !$0.contains(" from ") }.allSatisfy { output(prev, $0) != nil }
    }

    // MARK: Project save / restore

    struct ProjectState {
        var sources: [InputSource]
        var inputStretched: Bool
        var settings: PipelineSettings
        var outputs: [String: URL]
        var done: [Stage]
        var skipped: [Stage]
        var finalFile: URL?
        var selectedStage: Stage
    }

    /// The work folder moved (into a saved project): results that pointed into it point to the new place.
    func relocate(from old: URL, to new: URL) {
        let o = old.standardizedFileURL.path, n = new.standardizedFileURL.path
        func map(_ u: URL) -> URL {
            let p = u.standardizedFileURL.path
            guard p.hasPrefix(o + "/") else { return u }
            return URL(fileURLWithPath: n + p.dropFirst(o.count))
        }
        outputs = outputs.mapValues(map)
        finalFile = finalFile.map(map)
    }

    func projectState() -> ProjectState {
        var done: [Stage] = [], skipped: [Stage] = []
        for (st, v) in states {
            if case .done = v { done.append(st) }
            if case .skipped = v { skipped.append(st) }
        }
        return ProjectState(sources: sources, inputStretched: inputStretched, settings: settings,
                            outputs: outputs, done: done, skipped: skipped, finalFile: finalFile, selectedStage: selectedStage)
    }

    /// Puts a saved project back: the stacks, settings, every step's result and which steps are done.
    func restoreProject(_ p: ProjectState) {
        restoringProject = true
        defer { restoringProject = false }
        droppedKeys = []
        settings = p.settings
        let missing = p.sources.filter { !FileManager.default.fileExists(atPath: $0.url.path) }
        for m in missing { addLog("The stack \(m.url.path) is not there any more; the saved results are still available.") }
        setSources(p.sources)
        inputStretched = p.inputStretched
        outputs = p.outputs
        var st: [Stage: StageState] = [:]
        for s in Stage.allCases { st[s] = .pending }
        for s in p.done { st[s] = .done }
        for s in p.skipped { st[s] = .skipped }
        states = st
        finalFile = p.finalFile
        outputRevision += 1
        selectedStage = p.selectedStage
        selectedItem = items(p.selectedStage).first ?? ""
    }

    /// Results a saved project left out because they are quick to make again exactly (the input copies,
    /// Crop, the lines, the stretch and the background models): made again in order after opening, in
    /// the project's work folder, without changing anything else. The other results came with the project.
    func rebuildMissing(_ keys: [String]) async {
        let missing = keys.filter { outputs[$0] == nil }
        guard !missing.isEmpty, !running, inputsReady else { return }
        func stageOf(_ k: String) -> Stage? { Int(k.split(separator: "|").first ?? "").flatMap(Stage.init(rawValue:)) }
        let isModel: (String) -> Bool = { $0.hasSuffix(" background") }
        let stages = Set(missing.filter { !isModel($0) }.compactMap(stageOf)).sorted()
        running = true
        let job = Jobs.shared.begin(LS("Restoring the workflow's results"))
        let kept = states
        defer {
            states = kept
            running = false
            Jobs.shared.end(job)
        }
        addLog("Making the results the project left out again (quick steps: \(stages.map(\.title).joined(separator: ", ")))…")
        for stage in stages {
            do {
                try await run(stage)
            } catch {
                addLog("✖ \(stage.title) could not be made again: \(error.localizedDescription). Run it again to continue from it.")
                return
            }
        }
        for k in missing where isModel(k) {
            let parts = k.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2, let st = stageOf(k), let work = workDir else { continue }
            let item = String(parts[1].dropLast(" background".count))
            guard let before = output(.extract, item), let after = output(st, item) else { continue }
            let out = work.appendingPathComponent("03_model_\(item.replacingOccurrences(of: " ", with: "_")).fits")
            do {
                try await Self.backgroundModel(before: before, after: after, to: out)
                await Task.detached { Pipeline.storeSmall(out) }.value
                store(st, "\(item) background", out)
            } catch {
                addLog("The background model of \(item) could not be made again: \(error.localizedDescription)")
            }
        }
        addLog("✔ The workflow's results are complete again.")
    }

    /// A pending "process again?" question.
    struct RerunRequest {
        /// Done steps in the range that will be processed again.
        let steps: [String]
        /// Done steps after it whose results are removed.
        var later: [String] = []
        let action: () -> Void
    }
    @Published var rerunRequest: RerunRequest?

    /// Processing, Star composer and Signature builder keep their own results; the window tells the
    /// pipeline which of them are done and how to clear them (set by the main window).
    var laterResults: () -> Set<Stage> = { [] }
    var clearLaterResults: (Stage) -> Void = { _ in }

    /// Steps after `stage` that have a result.
    func doneAfter(_ stage: Stage) -> [Stage] {
        let own = laterResults()
        return Stage.allCases.filter { s in
            guard s > stage else { return false }
            if own.contains(s) { return true }
            if case .done = states[s] ?? .pending { return true }
            return false
        }
    }

    /// Processing a step again: every later step's result is removed (its state back to not done, its
    /// files in the work folder moved to the Trash, and Processing, Star composer and Signature builder
    /// cleared), so nothing left over from the old result is used further down.
    func invalidate(after stage: Stage) {
        // a new crop or new lines: the field may have moved
        if stage < .extract { clearSkySolution() }
        let work = workDir?.standardizedFileURL.path
        for (k, url) in outputs {
            guard let n = Int(k.split(separator: "|").first ?? ""), n > stage.rawValue else { continue }
            outputs[k] = nil
            // only files this app wrote into the work folder; never the stacks you loaded
            if let work, url.standardizedFileURL.path.hasPrefix(work + "/"), FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
            }
        }
        for s in Stage.allCases where s > stage { states[s] = .pending }
        droppedKeys = droppedKeys.filter { (Self.stageOfKey($0) ?? .input) <= stage }
        previewCache = previewCache.filter { (Int($0.key.split(separator: "|").first ?? "") ?? 0) <= stage.rawValue }
        fullCache.removeAll { (Int($0.key.split(separator: "|").first ?? "") ?? 0) > stage.rawValue }
        outputRevision += 1
        clearLaterResults(stage)
        addLog("Results after “\(stage.title)” removed.")
    }

    /// Runs `action` straight away, or first asks whether to process again when any step in the
    /// range has already been processed in this session. `alsoDone` adds steps whose state the
    /// pipeline does not track (Processing, Star composer).
    func confirmRerun(from start: Stage, through end: Stage, alsoDone: Set<Stage> = [], _ action: @escaping () -> Void) {
        let done = Stage.allCases.filter { s in
            guard s >= start && s <= end else { return false }
            if alsoDone.contains(s) || laterResults().contains(s) { return true }
            if case .done = states[s] ?? .pending { return true }
            return false
        }
        let later = doneAfter(end)
        let run: () -> Void = { [weak self] in
            // everything after the first step that runs again is out of date
            self?.invalidate(after: start)
            action()
        }
        if done.isEmpty && later.isEmpty {
            if !doneAfter(start).isEmpty { invalidate(after: start) }
            action()
        } else {
            rerunRequest = RerunRequest(steps: done.map(\.title), later: later.map(\.title), action: run)
        }
    }

    /// Runs one step only (its earlier steps must already have run).
    func runOnly(_ stage: Stage) {
        runAll(from: stage, through: stage)
    }

    /// Runs the steps and waits; true when the last one finished.
    func runAllAndWait(from start: Stage = .input, through end: Stage) async -> Bool {
        runAll(from: start, through: end)
        await task?.value
        for s in Stage.allCases where s >= start && s <= end {
            switch states[s] ?? .pending {
            case .done, .skipped: continue
            default: return false
            }
        }
        return true
    }

    func runAll(from start: Stage = .input, through requestedEnd: Stage = .combine) {
        guard canRun else { return }
        // steps with nothing to do for this data only pass the image on: one that has not run yet right
        // before the range is run with it, and those right after it too, so the next real step has its input
        var startStage = start
        while let prev = Stage(rawValue: startStage.rawValue - 1), notApplicable(prev) {
            if case .done = states[prev] ?? .pending { break }
            if case .skipped = states[prev] ?? .pending { break }
            startStage = prev
        }
        var end = requestedEnd
        while let next = Stage(rawValue: end.rawValue + 1), next <= .combine, notApplicable(next) { end = next }
        let first = startStage
        let previous = outputs
        for s in Stage.allCases where s >= first && s <= end { states[s] = .pending }
        for k in outputs.keys where (Int(k.split(separator: "|").first ?? "") ?? 0) >= first.rawValue && first != .input {
            outputs[k] = nil
        }
        previewCache = previewCache.filter { (Int($0.key.split(separator: "|").first ?? "") ?? 0) < first.rawValue }
        running = true
        let job = Jobs.shared.begin(first == end ? first.title : LS("Workflow (steps {0}–{1})", first.rawValue + 1, end.rawValue + 1)) { [weak self] in
            self?.cancel()
        }
        task = Task { [weak self] in
            guard let self else { Jobs.shared.end(job); return }
            defer { Jobs.shared.end(job) }
            // results left out to save space that this run starts from: made again first
            do {
                try await self.rebuildDropped(before: first)
            } catch {
                self.addLog("✖ The earlier results could not be made again: \(error.localizedDescription)")
                self.running = false
                self.currentStage = nil
                return
            }
            for stage in Stage.allCases where stage >= first && stage <= end {
                if Task.isCancelled { break }
                self.currentStage = stage
                self.states[stage] = .running(0)
                self.addLog("▶ \(stage.title)")
                do {
                    try await self.run(stage)
                    if case .running = self.states[stage] ?? .pending { self.states[stage] = .done }
                    await self.tidy(after: stage, previous: previous)
                    // a pass-through step is not shown on its own
                    if !self.notApplicable(stage) {
                        self.selectedStage = stage
                        self.selectedItem = self.items(stage).first ?? ""
                    }
                } catch {
                    let msg = error.localizedDescription
                    self.states[stage] = .failed(msg)
                    self.addLog("✖ \(stage.title): \(msg)")
                    break
                }
            }
            self.running = false
            self.currentStage = nil
        }
    }

    func cancel() {
        task?.cancel()
        addLog("Cancelling…")
    }

    // MARK: Keeping the work folder small

    nonisolated static func stageOfKey(_ k: String) -> Stage? {
        Int(k.split(separator: "|").first ?? "").flatMap(Stage.init(rawValue:))
    }

    /// Results of Load stacks, Crop and Generate S, H, O whose files were removed once a later step had
    /// its result (made again exactly, in a moment, when a step or a view needs them).
    @Published private(set) var droppedKeys: Set<String> = []

    /// Results a saved project left out that are quick to make again: made when a step or view needs them.
    func markDropped(_ keys: [String]) {
        for k in keys where outputs[k] == nil { droppedKeys.insert(k) }
    }

    /// A plain copy of a compressed step file, for an external tool (they read plain FITS only).
    private func plainInput(_ url: URL) async throws -> URL {
        guard FITS.isCompressed(url) else { return url }
        let plain = url.deletingLastPathComponent().appendingPathComponent("tmpplain_" + url.lastPathComponent)
        try await Task.detached { try FITS.write(try FITS.read(url, normalize: false), to: plain) }.value
        return plain
    }

    /// After a step has its result:
    /// 1. the step's results of an earlier run that this run did not make again are removed (a switched
    ///    method's files no longer pile up);
    /// 2. the tools' raw outputs, once turned into results, and plain copies made for a tool, are removed;
    /// 3. background models and the reference survey (smooth, worked out at about 512 px) are stored at
    ///    1/8 size and scaled up when read;
    /// 4. results no tool reads (noise reduction, star removal) are compressed without loss;
    /// 5. once a step after Generate S, H, O is done, the files of Load stacks, Crop and Generate S, H, O
    ///    are removed (made again exactly when needed).
    func tidy(after stage: Stage, previous: [String: URL]) async {
        let fm = FileManager.default
        guard let workURL = workDir else { return }
        let work = workURL.standardizedFileURL.path
        func inWork(_ u: URL) -> Bool { u.standardizedFileURL.path.hasPrefix(work + "/") }
        let current = Set(outputs.values.map { $0.standardizedFileURL.path })
        for (k, u) in previous where Self.stageOfKey(k) == stage && inWork(u) && !current.contains(u.standardizedFileURL.path) {
            try? fm.removeItem(at: u)
        }
        if let names = try? fm.contentsOfDirectory(atPath: workURL.path) {
            for name in names where name.contains("_raw_") || name.hasPrefix("tmpplain_")
                || name.hasPrefix("07_syqon_in_") || name.hasPrefix("07_syqon_out_") {
                let u = workURL.appendingPathComponent(name)
                if !current.contains(u.standardizedFileURL.path) { try? fm.removeItem(at: u) }
            }
        }
        // files that are also an earlier step's result (a step passing its input on) are left as they are
        let earlier = Set(outputs.filter { (Self.stageOfKey($0.key) ?? stage) < stage }.values.map { $0.standardizedFileURL.path })
        var shrink: [URL] = [], pack: [URL] = []
        for (k, u) in outputs where Self.stageOfKey(k) == stage && inWork(u) && !earlier.contains(u.standardizedFileURL.path) {
            if k.hasSuffix(" background") || k.hasSuffix(" survey") { shrink.append(u) }
            else if stage == .denoise || stage == .starRemoval { pack.append(u) }
        }
        if !shrink.isEmpty || !pack.isEmpty {
            await Task.detached {
                for u in shrink { Pipeline.storeSmall(u) }
                for u in pack where !FITS.isCompressed(u) {
                    guard let img = try? FITS.read(u, normalize: false) else { continue }
                    try? ProjectCache.writePacked(img, to: u)
                }
            }.value
        }
        if stage > .extract { dropQuickFiles() }
    }

    /// A smooth image rewritten at 1/8 size (once).
    nonisolated static func storeSmall(_ u: URL) {
        guard let h = try? FITS.hdus(u).first(where: { $0.isImage }), !h.compressed,
              h.fullWidth == h.width, h.fullHeight == h.height, h.width > 64,
              let img = try? FITS.read(u, normalize: false) else { return }
        let part = u.appendingPathExtension("part")
        guard (try? FITS.writeSmall(img, to: part)) != nil else { try? FileManager.default.removeItem(at: part); return }
        try? FileManager.default.removeItem(at: u)
        try? FileManager.default.moveItem(at: part, to: u)
    }

    /// Removes the files of Load stacks, Crop and Generate S, H, O (only when the stacks are there to make
    /// them again; never a stack itself, nor a file a later step uses as its own result).
    ///
    /// A pass-through step (Generate S, H, O for one broadband colour stack, Crop when off) stores its
    /// input's URL as its own result, so several quick keys point at the same file. Every such key must be
    /// marked dropped when that file is removed, not just the first one reached — the dictionary order is
    /// not fixed, and if only the downstream key (extract) were marked while the producer (crop) were left,
    /// the rebuild would re-run extract against a crop file that was deleted but never made again, leaving
    /// the next step (background/GraXpert) with a path to a file that no longer exists.
    private func dropQuickFiles() {
        let fm = FileManager.default
        guard let work = workDir?.standardizedFileURL.path,
              activeSources.allSatisfy({ fm.fileExists(atPath: $0.url.path) }) else { return }
        let quick: Set<Stage> = [.input, .crop, .extract]
        // Paths a later (non-quick) step uses as its own result are kept, whatever points at them.
        let keepPaths = Set(outputs.compactMap { (k, u) -> String? in
            guard let st = Self.stageOfKey(k), !quick.contains(st) else { return nil }
            return u.standardizedFileURL.path
        })
        // Group the quick results by file, so each file is removed once and every key that pointed at it is
        // marked dropped together.
        var keysByPath: [String: [String]] = [:]
        for (k, url) in outputs {
            guard let st = Self.stageOfKey(k), quick.contains(st) else { continue }
            let p = url.standardizedFileURL.path
            guard p.hasPrefix(work + "/") else { continue }
            keysByPath[p, default: []].append(k)
        }
        for (p, keys) in keysByPath where !keepPaths.contains(p) {
            try? fm.removeItem(at: URL(fileURLWithPath: p))
            for k in keys { droppedKeys.insert(k) }
        }
    }

    /// Makes the left-out results of the steps before `first` again (inside a run; step states kept).
    private func rebuildDropped(before first: Stage) async throws {
        // the steps this run makes anyway are not made twice
        droppedKeys = droppedKeys.filter { (Self.stageOfKey($0) ?? .input) < first }
        let keys = droppedKeys
        guard !keys.isEmpty else { return }
        for k in keys { outputs[k] = nil }
        droppedKeys = []
        let stages = Set(keys.compactMap(Self.stageOfKey)).sorted()
        let kept = states
        defer { states = kept }
        addLog("Making \(stages.map(\.title).joined(separator: ", ")) again (left out to save space)…")
        for st in stages { try await run(st) }
    }

    /// Makes left-out results again for a view that shows them (Crop, Generate S, H, O, the background
    /// step's before view and samples).
    func restoreDropped() async {
        guard !running, !droppedKeys.isEmpty, inputsReady else { return }
        running = true
        let job = Jobs.shared.begin(LS("Restoring the workflow's results"))
        defer {
            running = false
            Jobs.shared.end(job)
        }
        do { try await rebuildDropped(before: .background) } catch {
            addLog("✖ The earlier results could not be made again: \(error.localizedDescription)")
        }
    }

    private func setProgress(_ stage: Stage, _ p: Double) {
        states[stage] = .running(max(0, min(1, p)))
    }

    /// Goes up every time a step writes a result, so rendered previews of the old result are dropped.
    @Published private(set) var outputRevision = 0

    private func store(_ stage: Stage, _ item: String, _ url: URL) {
        outputRevision += 1
        outputs[Self.key(stage, item)] = url
        previewCache[Self.key(stage, item)] = nil
        fullCache.removeAll { $0.key.hasPrefix(Self.key(stage, item) + "|") }
    }

    private func require(_ stage: Stage, _ item: String) throws -> URL {
        if let u = output(stage, item) { return u }
        throw ImageFileError.io(LS("Missing output of “{0}” ({1}). Run the earlier steps first.", stage.title, item))
    }

    /// Progress of one stack inside a step that handles several (each stack is its share of the ring).
    private func stageProgress(_ stage: Stage, _ index: Int, _ count: Int) -> @Sendable (Double) -> Void {
        { [weak self] p in
            Task { @MainActor in self?.setProgress(stage, (Double(index) + p * 0.97) / Double(max(1, count))) }
        }
    }

    /// Background model = before − after, shifted so it stays visible.
    nonisolated static func backgroundModel(before: URL, after: URL, to out: URL) async throws {
        try await Task.detached {
            let b = try FITS.read(before), c = try FITS.read(after)
            var model = b
            model.pixels.withUnsafeMutableBufferPointer { m in
                c.pixels.withUnsafeBufferPointer { cc in
                    for i in 0..<min(m.count, cc.count) { m[i] = m[i] - cc[i] }
                }
            }
            let lo = model.pixels.min() ?? 0
            if lo < 0 { for i in 0..<model.pixels.count { model.pixels[i] -= lo } }
            try FITS.write(model, to: out, history: ["Nebulist background model = before - after"])
        }.value
    }

    /// A tool's result with the input's FITS header (object, exposure, coordinates…) and a history line.
    nonisolated static func adoptHeader(from input: URL, result: URL, to out: URL, history: String) async throws {
        try await Task.detached {
            var img = try FITS.read(result)
            img.header = (try? FITS.read(input).header) ?? img.header
            try FITS.write(img, to: out, history: [history])
        }.value
    }

    private func run(_ stage: Stage) async throws {
        guard inputsReady, let work = workDir, let inFolder = inputFolder else { return }
        // a link left where an earlier work folder moved into a saved project: a new session must not
        // write into that project
        if workDirOverride == nil && WorkCache.isLink(work) { try? FileManager.default.removeItem(at: work) }
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        WorkCache.register(work)
        let s = settings
        let logger: @Sendable (String) -> Void = { [weak self] line in
            Task { @MainActor in self?.addLog(line) }
        }

        switch stage {
        case .processing, .starComposer, .signature, .social:
            break
        case .input:
            let list = activeSources
            guard let ref = referenceSource else { throw ImageFileError.io(LS("Load the stacks first.")) }
            let align = s.alignInputs, forceLinear = s.forceLinear
            let total = list.count
            let result = try await Task.detached { () throws -> (files: [(String, URL)], stretched: [String], notes: [String]) in
                let refImg = try ref.read()
                var files: [(String, URL)] = []
                var stretched: [String] = []
                var notes: [String] = []
                for src in list {
                    var img = try (src.id == ref.id ? refImg : src.read())
                    if src.id != ref.id {
                        let sameFile = src.url == ref.url
                        if align {
                            if let r = Registration.measure(image: img, reference: refImg) {
                                if r.identity {
                                    logger("\(src.name) is already aligned to \(ref.name) (\(r.matched) stars).")
                                } else {
                                    logger(String(format: "Aligning %@ to %@: shift %.2f px, rotation %.3f°, scale %.5f (%d stars)",
                                                  src.name, ref.name, r.shift, r.rotation, r.scale, r.matched))
                                    if let t = r.transform {
                                        img = Registration.warp(img, transform: t, width: refImg.width, height: refImg.height)
                                    }
                                }
                            } else if img.width == refImg.width && img.height == refImg.height {
                                logger("\(src.name): too few stars to check the alignment with \(ref.name)"
                                       + (sameFile ? " (same file, so most likely aligned)." : "; it is used as it is."))
                            } else {
                                throw ImageFileError.unsupported(LS("{0} and {1} differ in size and could not be aligned on their stars. Align them before loading.", src.name, ref.name))
                            }
                        } else if img.width != refImg.width || img.height != refImg.height {
                            throw ImageFileError.unsupported(LS("{0} ({1}×{2}) and {3} ({4}×{5}) differ in size. Turn on alignment, or align them before loading.", src.name, img.width, img.height, ref.name, refImg.width, refImg.height))
                        }
                    }
                    let (bg, sig) = Registration.background(img)
                    let looks = Registration.looksStretched(img)
                    if !forceLinear && looks { stretched.append(src.name) }
                    notes.append(String(format: LS("%@: %@ (background at %.2f %% of the range, %.0f× its noise)"),
                                        src.name, looks ? "looks stretched" : "linear", Double(bg) * 100, Double(bg / max(1e-7, sig))))
                    let url = work.appendingPathComponent("00_input_\(src.name.replacingOccurrences(of: " ", with: "_")).fits")
                    // Single-image 32-bit copies: the external tools read these reliably.
                    try FITS.write(img, to: url, history: ["Nebulist input \(src.name): \(src.kind.rawValue)"])
                    files.append((src.name, url))
                    logger("\(src.name): \(img.width)×\(img.height), \(img.channels) plane(s) → \(src.kind.lines.map(\.name).joined(separator: ", "))")
                }
                return (files, stretched, notes)
            }.value
            linearityNote = result.notes.joined(separator: "\n")
            for n in result.notes { addLog(n) }
            for (name, url) in result.files { store(.input, name, url) }
            setProgress(.input, 1)
            inputStretched = !result.stretched.isEmpty
            if inputStretched {
                addLog("⚠︎ \(result.stretched.joined(separator: ", ")) look\(result.stretched.count == 1 ? "s" : "") stretched (not linear). Background extraction, deconvolution, noise reduction and the stretch are skipped, as they need linear data. If the data is linear after all, turn on “Treat as linear” under Load stacks.")
            }
            addLog("Lines: \(lines.map(\.name).joined(separator: ", ")) (\(total) stack\(total == 1 ? "" : "s")) → \(paletteName)")

        case .crop:
            var rect = s.cropEnabled ? s.crop : CropRect()
            let inputs = try activeSources.map { ($0.name, try require(.input, $0.name)) }
            if s.cropEnabled && s.cropAutomatic && rect.isEmpty {
                addLog("No crop set: detecting stacking edges…")
                rect = try await detectCrop()
            }
            let r = rect
            for (i, (item, url)) in inputs.enumerated() {
                let out = work.appendingPathComponent("01_crop_\(item.replacingOccurrences(of: " ", with: "_")).fits")
                try await Task.detached {
                    let img = try FITS.read(url)
                    try FITS.write(Crop.apply(img, r), to: out,
                                   history: ["Nebulist crop L\(r.left) T\(r.top) R\(r.right) B\(r.bottom)"])
                }.value
                store(.crop, item, out)
                setProgress(.crop, Double(i + 1) / Double(inputs.count))
            }
            if !s.cropEnabled { states[.crop] = .skipped }
            addLog("Cropped: left \(r.left), top \(r.top), right \(r.right), bottom \(r.bottom) px")

        case .extract:
            if monoLinesOnly {
                // every mono stack already is its line (aligned in Load stacks): passed on as it is
                for src in activeSources {
                    guard let line = src.kind.lines.first else { continue }
                    store(.extract, line.rawValue, try require(.crop, src.name))
                }
                states[.extract] = .skipped
                addLog("Separate mono stacks, one per line: nothing to take out or merge, the lines go on as they are.")
            } else if colourWorkflow {
                try await extractBroadband(work: work, settings: s, log: logger)
            } else {
                try await extractLines(work: work, settings: s, log: logger)
            }

        case .background:
            var stacks = self.stacks
            let enabled = s.backgroundEnabled && !inputStretched
            let refMode = enabled && s.backgroundMethod == .reference
            let survey = s.referenceBG.survey
            /// The method each line gets: with the reference survey, the lines it has a band for use it,
            /// the others their own.
            func method(_ item: String) -> BackgroundMethod {
                guard s.backgroundMethod == .reference else { return s.backgroundMethod }
                if ReferenceGradient.bands(for: item, survey: survey) != nil { return .reference }
                switch s.referenceBG.otherLines {
                case .graxpert: return .graxpert
                case .graxpertSampleFree: return .graxpertSampleFree
                case .native: return .native
                case .haGuided: return stacks.contains(Line.H.rawValue) ? .reference : s.referenceBG.fallback.method
                }
            }
            // Hα first: the other lines may follow its corrected image
            if refMode, let h = stacks.firstIndex(of: Line.H.rawValue) { stacks.insert(stacks.remove(at: h), at: 0) }
            var refSolution: PlateSolution?
            var correctedHa: (values: [Float], size: (Int, Int))?
            if refMode && stacks.contains(where: { method($0) == .reference }), let first = stacks.first {
                // solved once, on Hα if there is one (it comes first), for every line
                let hURL = try require(.extract, first)
                let hImg = try await Task.detached { try FITS.read(hURL) }.value
                do {
                    refSolution = try await PlateSolver.solve(image: hImg, hints: SolveHints.from(header: hImg.header), log: logger)
                    if let sol = refSolution {
                        addLog("Plate solved for the reference: \(sol.summary)")
                        skySolution = (sol, CGSize(width: hImg.width, height: hImg.height))
                    }
                } catch {
                    if Task.isCancelled || error is AbortError { throw AbortError() }
                    addLog("⚠︎ Plate solving failed (\(error.localizedDescription)): the lines get \(s.referenceBG.fallback.title) instead of the reference.")
                }
            } else if refMode {
                addLog("The reference survey has no band for these lines; they get \(s.referenceBG.otherLines.title).")
            }
            // Built-in method: the sample positions of each line (shared by all lines unless switched off)
            var nativeSamples: [String: [BGSample]] = [:]
            if enabled && stacks.contains(where: { method($0) == .native }) {
                let p = s.nativeBG
                if p.placement == .manual {
                    for item in stacks { nativeSamples[item] = p.manual[p.key(item)] ?? [] }
                } else if p.shared && stacks.count > 1 {
                    let urls = try stacks.map { try require(.extract, $0) }
                    let shared = try await Task.detached { () throws -> [BGSample] in
                        let works = try urls.map { GradientEngine.workingCopy(try FITS.read($0)) }
                        return GradientEngine.sharedAutoSamples(works, p)
                    }.value
                    for item in stacks { nativeSamples[item] = shared }
                    addLog("Background extraction: \(shared.count) samples placed automatically, on sky that is empty in every line (\(stacks.joined(separator: ", "))).")
                }
            }
            for (i, item) in stacks.enumerated() {
                let input = try require(.extract, item)
                if !enabled { store(.background, item, input); continue }
                var m = method(item)
                // without a plate solution (or the Hα result to follow) the reference cannot be used
                // the references to try, best first (Automatic: the line's own NSNS map, Finkbeiner, DSS2)
                let candidates = ReferenceGradient.candidates(for: item, survey: survey, dec: refSolution?.centerDec)
                if m == .reference && (refSolution == nil || (candidates.isEmpty && correctedHa == nil)) { m = s.referenceBG.fallback.method }
                var refResult: ReferenceGradient.Result?
                var refHeader: [String] = []
                if m == .reference, let sol = refSolution {
                    let img = try await Task.detached { try FITS.read(input) }.value
                    refHeader = img.header
                    let (scaleWork, f) = ReferenceGradient.workScale(sol, width: img.width, height: img.height)
                    // no survey band for this line: the corrected Hα line as its guide (Hα-guided)
                    let attempts: [[[ReferenceGradient.Band]]?] = candidates.isEmpty ? [nil] : candidates.map { Optional($0) }
                    var lastSurvey: AstroImage?
                    var reasons: [String] = []
                    // other maps of the field, so local departures where any of them shows emission are not
                    // taken for gradient: NSNS's three lines (where it covers the field) and the corrected Hα
                    var evidence: [[Float]] = []
                    let ew = img.width / f, eh = img.height / f
                    if let ha = correctedHa, ha.size.0 == ew, ha.size.1 == eh { evidence.append(ha.values) }
                    for b in [ReferenceGradient.nsnsHa, ReferenceGradient.nsnsO, ReferenceGradient.nsnsS] where sol.centerDec >= b.minDec {
                        guard let map = try? await ReferenceGradient.fetchReference(sol, width: img.width, height: img.height,
                                                                                     band: b, log: { _ in }),
                              let sm = try? await Task.detached(operation: { try ReferenceGradient.sample(map, sol: sol, ww: ew, wh: eh, f: f) }).value
                        else { continue }
                        evidence.append(sm)
                    }
                    let ev = evidence
                    tries: for (n, attempt) in attempts.enumerated() {
                        let p = s.referenceBG
                        do {
                            /// references per plane, on the work grid
                            var perPlane: [[[Float]]] = []
                            var fwhm = 0.0
                            var sharp = false
                            var label = "\(item) against the corrected Hα line"
                            if var bands = attempt {
                                // a plane count other than expected: every plane gets all the bands
                                if bands.count != img.channels {
                                    var all: [ReferenceGradient.Band] = []
                                    for b in bands.joined() where !all.contains(where: { $0.hips == b.hips }) { all.append(b) }
                                    bands = [[ReferenceGradient.Band]](repeating: all, count: img.channels)
                                }
                                let ww0 = img.width / f, wh0 = img.height / f
                                var sampled: [String: [Float]] = [:]
                                var names: [String] = []
                                for b in bands.joined() where sampled[b.hips] == nil {
                                    let map = try await ReferenceGradient.fetchReference(sol, width: img.width, height: img.height, band: b, log: logger)
                                    sampled[b.hips] = try await Task.detached {
                                        try ReferenceGradient.sample(map, sol: sol, ww: ww0, wh: wh0, f: f)
                                    }.value
                                    names.append(b.name)
                                    fwhm = max(fwhm, b.fwhm * 60 / scaleWork)
                                    sharp = sharp || b.sharp
                                }
                                perPlane = bands.map { $0.compactMap { sampled[$0.hips] } }
                                label = "\(item) against \(names.joined(separator: " and "))"
                            } else if let guide = correctedHa {
                                perPlane = [[guide.values]]
                            } else {
                                throw ReferenceGradient.Failure.message(LS("no reference for this line"))
                            }
                            // a one-plane guide for a colour image: one model for all planes, as before
                            let params = p
                            if perPlane.count == 1 && img.channels > 1 && attempt == nil {
                                let ref = perPlane[0][0], lbl = label
                                refResult = try await Task.detached {
                                    try ReferenceGradient.correct(img, reference: ref, refFWHM: 0, scaleWork: scaleWork, params: params,
                                                                  label: lbl, evidence: ev)
                                }.value
                            } else {
                                let refs = perPlane, lbl = label, sharpRef = sharp, fw = fwhm
                                let planeNames = img.channels == 3 ? [LS("red"), LS("green"), LS("blue")] : []
                                refResult = try await Task.detached {
                                    try ReferenceGradient.correctChannels(img, references: refs, names: planeNames, refFWHM: fw,
                                                                          scaleWork: scaleWork, params: params, label: lbl,
                                                                          sharpReference: sharpRef, evidence: ev)
                                }.value
                            }
                            break tries
                        } catch {
                            if case ReferenceGradient.Failure.noMatch(_, let sv) = error { lastSurvey = sv }
                            let name = attempt.map { Array($0.joined()).map(\.name).joined(separator: " and ") } ?? LS("the corrected Hα line")
                            reasons.append("\(name): \(error.localizedDescription)")
                            if n < attempts.count - 1 {
                                logger("\(item): \(name) not used (\(error.localizedDescription)); trying the next reference.")
                            }
                        }
                    }
                    if refResult == nil {
                        addLog("⚠︎ \(item): the reference method failed (\(reasons.joined(separator: "; "))); \(s.referenceBG.fallback.title) is used for this line.")
                        m = s.referenceBG.fallback.method
                        // the survey as fetched stays viewable (Survey view), to see why it did not match
                        if let sv = lastSurvey {
                            let surveyOut = work.appendingPathComponent("03_reference_\(item)_survey.fits")
                            if (try? await Task.detached { try FITS.writeSmall(sv, to: surveyOut) }.value) != nil {
                                store(.background, "\(item) survey", surveyOut)
                            }
                        }
                    }
                }
                switch m {
                case .reference:
                    guard let r = refResult else { break }
                    let out = work.appendingPathComponent("03_reference_\(item).fits")
                    let modelOut = work.appendingPathComponent("03_reference_\(item)_model.fits")
                    let surveyOut = work.appendingPathComponent("03_reference_\(item)_survey.fits")
                    let header = refHeader
                    try await Task.detached {
                        var res = r.image
                        res.header = header
                        try FITS.write(res, to: out, history: ["Nebulist background extraction (reference): " + r.summary])
                        var mod = r.model
                        mod.header = header
                        try FITS.write(mod, to: modelOut, history: ["Nebulist background model (reference)"])
                        var sv = r.survey
                        sv.header = header
                        try FITS.write(sv, to: surveyOut, history: ["Reference survey for the field, as used (CDS hips2fits)"])
                    }.value
                    if item == Line.H.rawValue { correctedHa = (r.correctedWork, r.workSize) }
                    logger("Background extraction: \(r.summary)")
                    store(.background, item, out)
                    store(.background, "\(item) background", modelOut)
                    store(.background, "\(item) survey", surveyOut)
                case .graxpert, .graxpertSampleFree:
                    let base = work.appendingPathComponent("03_graxpert_\(item)")
                    let sampleFree = m == .graxpertSampleFree ? s.graxpertSampleFree : nil
                    let result = try await Tools.graxpert(path: s.tools.graxpert, input: try await plainInput(input), outputBase: base,
                                                          smoothing: s.graxpertSmoothing, correction: s.graxpertCorrection,
                                                          aiVersion: s.graxpertAIVersion, gpu: s.graxpertGPU,
                                                          sampleFree: sampleFree?.arguments, log: logger)
                    store(.background, item, result.image)
                    if let bg = result.background {
                        store(.background, "\(item) background", bg)
                    } else {
                        let bgOut = work.appendingPathComponent("03_graxpert_\(item)_model.fits")
                        try await Self.backgroundModel(before: input, after: result.image, to: bgOut)
                        store(.background, "\(item) background", bgOut)
                    }
                case .deepGradient:
                    let raw = work.appendingPathComponent("03_deepgradient_raw_\(item).fits")
                    let grad = work.appendingPathComponent("03_deepgradient_\(item)_model.fits")
                    let out = work.appendingPathComponent("03_deepgradient_\(item).fits")
                    try await Tools.syqonStudio(path: s.tools.syqonStudio, model: "deep-gradient", input: try await plainInput(input), output: raw,
                                                domain: "linear", options: ["--gradient-output", grad.path],
                                                progress: stageProgress(.background, i, stacks.count), log: logger)
                    try await Self.adoptHeader(from: input, result: raw, to: out,
                                               history: "Nebulist background extraction: SyQon DeepGradient")
                    store(.background, item, out)
                    if FileManager.default.fileExists(atPath: grad.path) {
                        store(.background, "\(item) background", grad)
                    } else {
                        let bgOut = work.appendingPathComponent("03_deepgradient_\(item)_diff.fits")
                        try await Self.backgroundModel(before: input, after: out, to: bgOut)
                        store(.background, "\(item) background", bgOut)
                    }
                case .native:
                    let out = work.appendingPathComponent("03_native_\(item).fits")
                    let modelOut = work.appendingPathComponent("03_native_\(item)_model.fits")
                    let p = s.nativeBG
                    let manual = nativeSamples[item]
                    if p.placement == .manual && (manual?.isEmpty ?? true) {
                        // no samples placed: nothing to model, the line goes on unchanged
                        logger("\(item): no background samples placed, so nothing is removed. Place samples, or use Place automatically.")
                        store(.background, item, input)
                        setProgress(.background, Double(i + 1) / Double(stacks.count))
                        continue
                    }
                    let summary = try await Task.detached { () throws -> String in
                        let img = try FITS.read(input)
                        let r = try GradientEngine.run(img, manual: manual, p)
                        var res = r.image
                        res.header = img.header
                        try FITS.write(res, to: out, history: ["Nebulist background extraction: " + r.summary])
                        var m = r.model
                        m.header = img.header
                        try FITS.write(m, to: modelOut, history: ["Nebulist background model"])
                        return r.summary
                    }.value
                    logger("Background extraction (\(item)): \(summary)")
                    store(.background, item, out)
                    store(.background, "\(item) background", modelOut)
                }
                setProgress(.background, Double(i + 1) / Double(stacks.count))
            }
            if !enabled { states[.background] = .skipped }

        case .colour:
            if colourWorkflow && s.colourCalibration {
                try await calibrateColour(work: work, settings: s, log: logger)
                // an Hα line next to the colour image is not calibrated, it goes on as it is
                for item in stacks where item != "RGB" { store(.colour, item, try require(.background, item)) }
            } else {
                for item in stacks { store(.colour, item, try require(.background, item)) }
                states[.colour] = .skipped
            }

        case .deconvolution, .denoise:
            let isDeconv = stage == .deconvolution
            let base = s
            let perLine = !toolLinked(stage) && self.stacks.count > 1
            if perLine { addLog("\(stage.title): each line with its own settings (not linked).") }
            let prev: Stage = isDeconv ? .colour : .deconvolution
            let prefix = isDeconv ? "04" : "05"
            let stacks = self.stacks
            var anyEnabled = false
            for (i, item) in stacks.enumerated() {
                // the settings of this line (the shared ones when linked)
                let s = toolSettings(stage, item, base: base)
                let enabled = (isDeconv ? s.bxtEnabled : s.nxtEnabled) && !inputStretched
                let usesRC = isDeconv ? s.deconvMethod == .bxt : s.denoiseMethod == .nxt
                let product = isDeconv ? "bxt" : "nxt"
                let doc = rcProducts[product]
                let rc = isDeconv ? s.bxt : s.nxt
                let extra = (doc.map { RCLogic.arguments(product: $0, settings: rc) } ?? [])
                    + Tools.splitArgs(isDeconv ? s.bxtArgs : s.nxtArgs)
                if usesRC && !extra.isEmpty && (perLine || i == 0) {
                    addLog("\(product) options\(perLine ? " for \(item)" : ""): \(extra.joined(separator: " "))")
                }
                let input = try require(prev, item)
                if !enabled {
                    if perLine { addLog("\(stage.title) is off for \(item): passed on unchanged.") }
                    store(stage, item, input)
                    continue
                }
                anyEnabled = true
                let progress = stageProgress(stage, i, stacks.count)
                if usesRC {
                    let out = work.appendingPathComponent("\(prefix)_\(product)_\(item).fits")
                    try await Tools.rcAstro(path: s.tools.rcAstro, product: product, input: try await plainInput(input), output: out,
                                            extraArgs: extra, progress: progress, log: logger)
                    store(stage, item, out)
                } else if isDeconv && s.deconvMethod == .graxpert {
                    // stars first, then the nebula, when both are asked for
                    let commands = s.graxpertDeconvMode == "both" ? ["deconv-stellar", "deconv-obj"] : [s.graxpertDeconvMode]
                    var current = input
                    for cmd in commands {
                        current = try await Tools.graxpertDeconvolve(
                            path: s.tools.graxpert, command: cmd, input: current,
                            outputBase: work.appendingPathComponent("04_graxpert_\(cmd)_\(item)"),
                            strength: s.graxpertDeconvStrength, psfSize: s.graxpertDeconvPSF,
                            batchSize: s.graxpertBatch, gpu: s.graxpertGPU, log: logger)
                    }
                    store(stage, item, current)
                } else if isDeconv {
                    // SyQon Parallax
                    guard s.parallaxCorrection || s.parallaxReduction || s.parallaxDeblur else {
                        throw ToolError.failed(LS("Parallax"), 5, LS("Turn on at least one of star correction, star reduction or deblur."))
                    }
                    var opts: [String] = []
                    if s.parallaxModel == "parallax" { opts += ["--family", s.parallaxFamily] }
                    opts += ["--correction", s.parallaxCorrection ? "true" : "false",
                             "--reduction", s.parallaxReduction ? "true" : "false",
                             "--reduction-level", String(Int(s.parallaxReductionLevel.rounded())),
                             "--deblur", s.parallaxDeblur ? "true" : "false",
                             "--deblur-strength", String(format: "%.2f", s.parallaxDeblurStrength)]
                    let raw = work.appendingPathComponent("04_parallax_raw_\(item).fits")
                    let out = work.appendingPathComponent("04_parallax_\(item).fits")
                    try await Tools.syqonStudio(path: s.tools.syqonStudio, model: s.parallaxModel, input: try await plainInput(input), output: raw,
                                                domain: "linear", options: opts, progress: progress, log: logger)
                    try await Self.adoptHeader(from: input, result: raw, to: out,
                                               history: "Nebulist deconvolution: SyQon \(Tools.syqonModelNames[s.parallaxModel] ?? "Parallax")")
                    store(stage, item, out)
                } else if s.denoiseMethod == .graxpert {
                    let out = try await Tools.graxpertDenoise(
                        path: s.tools.graxpert, input: try await plainInput(input),
                        outputBase: work.appendingPathComponent("05_graxpert_denoise_\(item)"),
                        strength: s.graxpertDenoiseStrength, batchSize: s.graxpertBatch,
                        aiVersion: "", gpu: s.graxpertGPU, log: logger)
                    store(stage, item, out)
                } else {
                    // SyQon Prism
                    let raw = work.appendingPathComponent("05_prism_raw_\(item).fits")
                    let out = work.appendingPathComponent("05_prism_\(item).fits")
                    try await Tools.syqonStudio(path: s.tools.syqonStudio, model: s.prismModel, input: try await plainInput(input), output: raw,
                                                domain: "linear",
                                                options: ["--application", String(format: "%.2f", s.prismApplication)],
                                                progress: progress, log: logger)
                    try await Self.adoptHeader(from: input, result: raw, to: out,
                                               history: "Nebulist noise reduction: SyQon \(Tools.syqonModelNames[s.prismModel] ?? "Prism")")
                    store(stage, item, out)
                }
            }
            if !anyEnabled { states[stage] = .skipped }

        case .stretch:
            let params = s.stretch
            let stacks = self.stacks
            if inputStretched {
                for item in stacks { store(.stretch, item, try require(.denoise, item)) }
                states[.stretch] = .skipped
                addLog("The input is already stretched: the stretch is skipped.")
                break
            }
            if colourWorkflow {
                let input = try require(.denoise, "RGB")
                let haInput = haRGB ? try require(.denoise, "H") : nil
                let out = work.appendingPathComponent("06_stretch_RGB.fits")
                let linOut = work.appendingPathComponent("06_linear_RGB.fits")
                let p = params
                let settingsCopy = s
                let prep = try await Task.detached { () -> String in
                    let rgb = try FITS.read(input)
                    let ha = try haInput.map { try FITS.read($0) }
                    var (lin, notes) = Pipeline.colourLinear(rgb, ha: ha, settings: settingsCopy)
                    lin.header = rgb.header
                    try FITS.write(lin, to: linOut, history: ["Nebulist linear colour image before the stretch: " + notes])
                    return notes
                }.value
                addLog("Before the stretch: " + prep + ".")
                store(.stretch, "RGB linear", linOut)
                let info = try await Task.detached { () -> String in
                    let img = try FITS.read(linOut)
                    let plan = HyperMetric.plan(img, params: p)
                    var res = HyperMetric.apply(img, plan: plan)
                    res.header = img.header
                    let mode = p.scientific ? "Scientific" : "Ready-to-use"
                    var how = String(format: LS("%@, sensor profile %@, Log D %.2f, Protect b %.1f, anchor %.5f, background %.3f"),
                                     mode, LS(p.lumWeights.rawValue), plan.logD, plan.b, Double(plan.anchor), Double(plan.background))
                    if p.scientific {
                        how += String(format: LS(", colour convergence %.1f, colour grip %.2f, shadow convergence %.2f, linear expansion %.2f"),
                                      Double(plan.convergence), Double(plan.grip), Double(plan.shadow), Double(plan.expansion))
                    } else {
                        how += String(format: LS(", colour strategy %+.0f, contrast scaling ×%.2f from %.4f"),
                                      p.colorStrategy * 100, Double(plan.scale), Double(plan.floor))
                    }
                    try FITS.write(res, to: out, history: ["Nebulist HyperMetric stretch: " + how,
                                                          HyperMetric.weightedRGBHistory, HyperMetric.veraLuxSolverHistory,
                                                          StarExtraction.skyCalibratedBeforeStretchHistory])
                    return how
                }.value
                addLog("HyperMetric stretch (colour ratios kept): \(info)")
                store(.stretch, "RGB", out)
                setProgress(.stretch, 1)
                break
            }
            // broadband R, G, B: one curve for all three (linked), so the colours stay natural
            if hasBroadband {
                let inputs = try ["R", "G", "B"].map { try require(.denoise, $0) }
                let outs = ["R", "G", "B"].map { work.appendingPathComponent("06_stretch_\($0).fits") }
                var linkedParams = params
                linkedParams.linked = true
                let lp = linkedParams
                try await Task.detached {
                    let planes = try inputs.map { try FITS.read($0) }
                    let rgb = AstroImage.fromPlanes(planes.map { $0.plane(0) }, width: planes[0].width,
                                                   height: planes[0].height, header: planes[0].header)
                    let st = Stats.channels(rgb)
                    let stretched = Stretch.apply(rgb, params: lp, stats: st)
                    for c in 0..<3 {
                        try FITS.write(AstroImage(width: rgb.width, height: rgb.height, channels: 1,
                                                  pixels: stretched.plane(c), header: planes[c].header),
                                       to: outs[c], history: [String(format: "Nebulist stretch (R, G, B linked) target background %.3f", lp.targetBackground)])
                    }
                }.value
                for (k, item) in ["R", "G", "B"].enumerated() { store(.stretch, item, outs[k]) }
                addLog("Stretched R, G, B together (linked), keeping the colour ratios.")
            }
            let narrow = stacks.filter { !(hasBroadband && ["R", "G", "B"].contains($0)) }
            // linked lines: one curve from all of them, so the lines keep their ratios
            var shared: [Stretch.Curve]? = nil
            if params.linkLines && narrow.count > 1 {
                let inputs = try narrow.map { try require(.denoise, $0) }
                let p = params
                if p.matchLines {
                    let names = narrow
                    let (curves, notes) = try await Task.detached { () -> ([Stretch.Curve]?, [String]) in
                        var n: [String] = []
                        let c = Stretch.matchedCurves(for: try inputs.map { try FITS.read($0) }, names: names, params: p, notes: &n)
                        return (c, n)
                    }.value
                    shared = curves
                    addLog("Stretching " + narrow.joined(separator: ", ") + " matched (LinearFit to the strongest line, then one curve; each line's own black point).")
                    for note in notes { addLog("  " + note) }
                } else {
                    shared = try await Task.detached { () -> [Stretch.Curve]? in
                        Stretch.linkedCurves(for: try inputs.map { try FITS.read($0) }, params: p)
                    }.value
                    addLog("Stretching " + narrow.joined(separator: ", ") + " with one curve (lines linked; each line's own black point, so none is cut off below the others' sky).")
                }
            }
            let cores = params.compressCores ? params.coreStrength : 0
            if cores > 0 { addLog(String(format: "Bright cores compressed after the stretch (strength %.2f, the same for every line).", cores)) }
            for (i, item) in narrow.enumerated() {
                let input = try require(.denoise, item)
                let out = work.appendingPathComponent("06_stretch_\(item).fits")
                let lineParams = stretchParams(for: item)
                let sharedCurve: Stretch.Curve? = shared.flatMap { i < $0.count ? $0[i] : nil }
                let info = try await Task.detached { () -> String in
                    let img = try FITS.read(input)
                    let st = Stats.channels(img)
                    let curves: [Stretch.Curve]
                    if let c = sharedCurve {
                        curves = Array(repeating: c, count: img.channels)
                    } else {
                        curves = Stretch.curves(for: img, stats: st, params: lineParams)
                    }
                    var stretched = Stretch.apply(img, curves: curves)
                    let bgc = sharedCurve != nil ? params.bgContrast : lineParams.bgContrast
                    if bgc > 0 {
                        stretched = BackgroundContrast.apply(stretched, sky: curves.map(\.background), strength: bgc)
                    }
                    if cores > 0 { stretched = Stretch.compressCores(stretched, strength: cores) }
                    let c = curves[0]
                    let how = String(format: LS("background %.3f, black point %.5f"), c.background > 0 ? c.background : Float(lineParams.targetBackground), c.c0)
                        + (c.protected ? String(format: LS(", bright areas protected (brightest nebulosity at %.2f)"), c.peak) : (lineParams.protectHighlights ? String(format: LS(", brightest nebulosity at %.2f"), c.peak) : ""))
                    try FITS.write(stretched, to: out, history: ["Nebulist stretch: " + how])
                    let meds = st.map { String(format: "%.5f", $0.median) }.joined(separator: " / ")
                    return "median before stretch \(meds); " + how
                }.value
                addLog("Stretched \(item): \(info)")
                store(.stretch, item, out)
                setProgress(.stretch, Double(i + 1) / Double(narrow.count))
            }

        case .starRemoval:
            let stacks = workItems(.starRemoval)
            /// Stacks whose stars layer came from the tool itself (no subtraction needed).
            var starsGiven = Set<String>()
            for (i, item) in stacks.enumerated() {
                let input = try require(.stretch, item)
                switch s.starMethod {
                case .keep:
                    store(.starRemoval, item, input)
                case .starX:
                    let out = work.appendingPathComponent("07_starless_\(item).fits")
                    let sxtArgs = (rcProducts["sxt"].map { RCLogic.arguments(product: $0, settings: s.sxt) } ?? [])
                        + Tools.splitArgs(s.sxtArgs)
                    try await Tools.rcAstro(path: s.tools.rcAstro, product: "sxt", input: try await plainInput(input), output: out,
                                            extraArgs: sxtArgs,
                                            progress: { [weak self] p in
                                                Task { @MainActor in self?.setProgress(.starRemoval, (Double(i) + p) / Double(stacks.count)) }
                                            },
                                            log: logger)
                    store(.starRemoval, item, out)
                case .starNet:
                    let tifIn = work.appendingPathComponent("07_starnet_in_\(item).tif")
                    let tifOut = work.appendingPathComponent("07_starnet_out_\(item).tif")
                    let tifStars = work.appendingPathComponent("07_starnet_stars_\(item).tif")
                    let out = work.appendingPathComponent("07_starless_\(item).fits")
                    let starsOut = work.appendingPathComponent("07_stars_\(item).fits")
                    let withStars = Tools.starnetUsesFlags(s.tools.starnet)
                    try await Task.detached { try TIFF.write16(Pipeline.asRGB(try FITS.read(input)), to: tifIn) }.value
                    try await Tools.starnet(path: s.tools.starnet, input: tifIn, output: tifOut,
                                            stars: withStars ? tifStars : nil,
                                            stride: s.starnetStride, upsample: s.starnetUpsample,
                                            progress: stageProgress(.starRemoval, i, stacks.count), log: logger)
                    let gotStars = try await Task.detached { () -> Bool in
                        let header = (try? FITS.read(input).header) ?? []
                        let mono = (try? FITS.read(input).channels) == 1
                        var starless = Pipeline.match(try TIFF.read(tifOut), mono: mono)
                        starless.header = header
                        try FITS.write(starless, to: out, history: ["Nebulist star removal: StarNet2"])
                        guard FileManager.default.fileExists(atPath: tifStars.path) else { return false }
                        var stars = Pipeline.match(try TIFF.read(tifStars), mono: mono)
                        stars.header = header
                        try FITS.write(stars, to: starsOut, history: ["Nebulist stars: StarNet2 unscreen layer"])
                        return true
                    }.value
                    store(.starRemoval, item, out)
                    if gotStars { store(.starRemoval, "\(item) stars", starsOut); starsGiven.insert(item) }
                case .axiom:
                    let raw = work.appendingPathComponent("07_axiom_raw_\(item).fits")
                    let rawStars = work.appendingPathComponent("07_axiom_stars_raw_\(item).fits")
                    let out = work.appendingPathComponent("07_starless_\(item).fits")
                    let starsOut = work.appendingPathComponent("07_stars_\(item).fits")
                    try await Tools.syqonStudio(path: s.tools.syqonStudio, model: s.axiomModel, input: try await plainInput(input), output: raw,
                                                domain: "nonlinear",
                                                options: ["--axiom-stretch", "identity", "--stars-output", rawStars.path],
                                                progress: stageProgress(.starRemoval, i, stacks.count), log: logger)
                    let name = Tools.syqonModelNames[s.axiomModel] ?? "Axiom"
                    try await Self.adoptHeader(from: input, result: raw, to: out, history: "Nebulist star removal: SyQon \(name)")
                    store(.starRemoval, item, out)
                    if FileManager.default.fileExists(atPath: rawStars.path) {
                        try await Self.adoptHeader(from: input, result: rawStars, to: starsOut, history: "Nebulist stars: SyQon \(name)")
                        store(.starRemoval, "\(item) stars", starsOut)
                        starsGiven.insert(item)
                    }
                case .syqon:
                    let tifIn = work.appendingPathComponent("07_syqon_in_\(item).tif")
                    let tifOut = work.appendingPathComponent("07_syqon_out_\(item).tif")
                    let out = work.appendingPathComponent("07_starless_\(item).fits")
                    try await Task.detached { try TIFF.write16(Pipeline.asRGB(try FITS.read(input)), to: tifIn) }.value
                    // Each line is its own share of the ring.
                    try await Tools.syqon(path: s.tools.syqon, input: tifIn, output: tifOut,
                                          device: s.syqonDevice,
                                          progress: { [weak self] p in
                                              Task { @MainActor in
                                                  self?.setProgress(.starRemoval, (Double(i) + p * 0.97) / Double(stacks.count))
                                              }
                                          },
                                          log: logger)
                    try await Task.detached {
                        let src = try FITS.read(input)
                        var starless = Pipeline.match(try TIFF.read(tifOut), mono: src.channels == 1)
                        starless.header = src.header
                        try FITS.write(starless, to: out, history: ["Nebulist star removal: SyQon Starless"])
                    }.value
                    store(.starRemoval, item, out)
                }
                if s.starMethod != .keep && !starsGiven.contains(item) {
                    let starless = try require(.starRemoval, item)
                    let starsOut = work.appendingPathComponent("07_stars_\(item).fits")
                    try await Task.detached {
                        let a = try FITS.read(input), b = try FITS.read(starless)
                        try FITS.write(ChannelMath.difference(a, b), to: starsOut, history: ["Nebulist stars = stretched - starless"])
                    }.value
                    store(.starRemoval, "\(item) stars", starsOut)
                }
                setProgress(.starRemoval, Double(i + 1) / Double(stacks.count))
            }
            if s.starMethod == .keep { states[.starRemoval] = .skipped }

        case .combine where colourWorkflow:
            // already one colour image: it becomes the final FIT as it is
            let input = try require(.starRemoval, "RGB")
            let folder = outputFolder ?? inFolder
            let base = Pipeline.outputBase(s.outputName, palette: palette)
            let out = folder.appendingPathComponent("\(base)_final.fits")
            let kind = haRGB ? "HaRGB" : "broadband"
            try await Task.detached {
                var img = try FITS.read(input)
                img.header.removeAll { $0.hasPrefix("NEBNBMAP") }
                img.header.append(FITS.card("NEBNBMAP","'RGB'"))
                try FITS.write(img, to: out, history: ["Nebulist \(kind) colour image (no line combination needed)"])
            }.value
            store(.combine, "SHO", out)
            finalFile = out
            states[.combine] = .skipped
            addLog("✔ Final FIT written (\(palette), colour image, no combination needed): \(out.path)")

        case .combine:
            // the starless, stretched lines (Star removal keeps them when the stars are kept)
            // narrowband lines make the image; broadband alone gives a natural-colour RGB image
            let use = combineLines
            var urls: [Line: URL] = [:]
            for l in use { urls[l] = try require(.starRemoval, l.rawValue) }
            let have = use
            let lineURLs = urls
            let params = s.lrgb
            let folder = outputFolder ?? inFolder
            let base = Pipeline.outputBase(s.outputName, palette: palette)
            let out = folder.appendingPathComponent("\(base)_final.fits")
            let mapping = try await Task.detached { () throws -> String in
                var img: [Line: AstroImage] = [:]
                for (l, u) in lineURLs { img[l] = try FITS.read(u) }
                guard let firstImg = img.values.first else { throw ImageFileError.io(LS("No lines to combine.")) }
                let (out1, mapping, mono) = Pipeline.combineLines(img, have: have, params: params)
                var result = out1
                result.header = firstImg.header.filter { !$0.hasPrefix("NEBNBMAP") }
                let code = NBNInputLayout.combination(Set(have))?.code ?? "RGB"
                result.header.append(FITS.card("NEBNBMAP","'\(code)'","emission line order"))
                try FITS.write(result, to: out, history: [
                    "Nebulist LRGB combination " + mapping,
                    params.chrominanceNoiseReduction && !mono
                        ? String(format: LS("Nebulist chrominance noise reduction sigma %.1f"), params.chromaSigma)
                        : LS("Nebulist no chrominance noise reduction"),
                ])
                return mapping
            }.value
            store(.combine, "SHO", out)
            finalFile = out
            addLog("✔ Final FIT written (\(mapping)): \(out.path)")
        }
    }

    /// The final file's name: the output name, or the palette (HOO, RGB…) when it is empty or the old default "SHO".
    nonisolated static func outputBase(_ name: String, palette: String) -> String {
        let n = name.trimmingCharacters(in: .whitespaces)
        return n.isEmpty || n == "SHO" ? palette : n
    }

    /// The lines the combination uses: the narrowband lines, or broadband alone for natural colour.
    var combineLines: [Line] { narrowLines.isEmpty ? lines : narrowLines }

    /// How the lines become the colour image, in words (matches `combineLines(_:have:params:)`).
    var combineMappingText: String {
        let have = Set(combineLines)
        let lum = settings.lrgb.useLuminance
        if have == [.R, .G, .B] { return LS("R, G, B as they are (natural colour), no separate lightness.") }
        if have.count == 1 { return LS("One line: a mono image.") }
        if have.contains(.S) && have.contains(.H) && have.contains(.O) {
            return "R = S, G = H, B = O" + (lum ? ", lightness from H." : ".")
        }
        if have.contains(.H) && have.contains(.O) { return LS("R = H, G = O, B = O (HOO)") + (lum ? ", lightness from H." : ".") }
        if have.contains(.S) && have.contains(.O) { return "R = S, G = O, B = O" + (lum ? ", lightness from S." : ".") }
        if have.contains(.S) && have.contains(.H) { return "R = S, G = H, B = H" + (lum ? ", lightness from H." : ".") }
        return LS("The lines as they are.")
    }

    /// The LRGB combination of the starless, stretched lines (also used for the live preview):
    /// the image, the mapping for the log, and whether it is mono.
    nonisolated static func combineLines(_ img: [Line: AstroImage], have: [Line], params: LRGB.Params) -> (AstroImage, String, Bool) {
        let firstImg = img.values.first!
        // R, G, B and L from the lines there are
        let S = img[.S], H = img[.H], O = img[.O]
        var r = firstImg, g = firstImg, b = firstImg
        var lum: AstroImage? = nil
        var name = LS("mono (R=G=B)"), lText = ""
        if let rr = img[.R], let gg = img[.G], let bb = img[.B], S == nil, H == nil, O == nil {
            r = rr; g = gg; b = bb; name = LS("RGB (natural colour)")
        } else if let sl = S, let hl = H, let ol = O {
            r = sl; g = hl; b = ol; lum = hl; name = "R=S G=H B=O"; lText = " L=H"
        } else if let hl = H, let ol = O {
            r = hl; g = ol; b = ol; lum = hl; name = "R=H G=O B=O"; lText = " L=H"
        } else if let sl = S, let ol = O {
            r = sl; g = ol; b = ol; lum = sl; name = "R=S G=O B=O"; lText = " L=S"
        } else if let sl = S, let hl = H {
            r = sl; g = hl; b = hl; lum = hl; name = "R=S G=H B=H"; lText = " L=H"
        }
        let mono = have.count == 1
        let broadband = have.allSatisfy(\.isBroadband)
        let useL = params.useLuminance && !mono && !broadband && lum != nil
        let out = LRGB.combine(r: r.pixels, g: g.pixels, b: b.pixels,
                               luminance: useL ? lum?.pixels : nil,
                               width: r.width, height: r.height, params: mono ? Pipeline.monoParams(params) : params)
        return (out, name + (useL ? lText : ""), mono)
    }

    /// Mono result: no chrominance noise reduction (there is no colour).
    nonisolated static func monoParams(_ p: LRGB.Params) -> LRGB.Params {
        var q = p
        q.chrominanceNoiseReduction = false
        q.useLuminance = false
        return q
    }

    /// Tools that read TIFF get three planes; a mono line is repeated in each.
    nonisolated static func asRGB(_ img: AstroImage) -> AstroImage {
        guard img.channels == 1 else { return img }
        return AstroImage.fromPlanes([img.pixels, img.pixels, img.pixels], width: img.width, height: img.height, header: img.header)
    }

    /// A tool's three-plane result back to one plane (their mean) when the line was mono.
    nonisolated static func match(_ img: AstroImage, mono: Bool) -> AstroImage {
        guard mono, img.channels >= 3 else { return img }
        let n = img.planeSize
        let p = Par.fill(n) { i in (img.pixels[i] + img.pixels[n + i] + img.pixels[2 * n + i]) / 3 }
        return AstroImage(width: img.width, height: img.height, channels: 1, pixels: p, header: img.header)
    }

    // MARK: Generate S, H, O (linear)

    /// Takes every line from the cropped stacks: the red line of a dual-band colour stack, OIII from its
    /// green and blue (matched to each other and weighted by noise, or by the fixed weights), the planes
    /// of a three-plane file, mono stacks as they are. A line measured in several stacks (OIII in SO and
    /// HO) is combined after matching scale and offset.
    /// Broadband colour: the native solver locates the field, then Gaia DR3 stars are measured
    /// in R, G and B and compared with their catalogue colours
    /// through the colour camera's bands, and the channels are scaled so the chosen white reference
    /// comes out neutral. Without a solution or catalogue, the average star in the field becomes white.
    private func calibrateColour(work: URL, settings s: PipelineSettings, log: @escaping @Sendable (String) -> Void) async throws {
        let input = try require(.background, "RGB")
        let out = work.appendingPathComponent("04_calibrated_RGB.fits")
        let white = s.colourWhite
        addLog("Colour calibration: plate solving the colour image…")
        let img = try await Task.detached { try FITS.read(input) }.value
        let response = try white.temperature == nil || s.colourOptics.mode == .generic ? nil
            : SPCCProfiles.load(directory: SPCCProfiles.directory).response(for: s.colourOptics, white: white)
        var factors: [Float]
        var how: String
        do {
            guard let T = white.temperature else { throw ImageFileError.unsupported(LS("field average chosen")) }
            let size = CGSize(width: img.width, height: img.height)
            let key = skySolveKey(for: input)
            if skySolveKey == key, let task = skySolveTask {
                log("Colour calibration: using the plate solve already running for this image…")
                await withTaskCancellationHandler {
                    await task.value
                } onCancel: {
                    task.cancel()
                }
                try Task.checkCancellation()
            }
            let sol: PlateSolution
            if let saved = solvedSky, saved.key == key {
                sol = saved.solution
            } else {
                var hints = SolveHints.from(header: img.header)
                if let saved = skySolution, saved.size == size {
                    // A solution from another stage gives a search hint only; verify on this image.
                    hints = SolveHints(ra: saved.solution.centerRA, dec: saved.solution.centerDec, scale: saved.solution.scale)
                }
                sol = try await PlateSolver.solve(image: img, hints: hints, log: log)
            }
            log("Plate solved: " + sol.summary)
            skySolveTask?.cancel()
            skySolveTask = nil
            skySolveKey = key
            solvedSky = (key, sol)
            skySolution = (sol, size)
            let cal = try await SPCC.calibrate(lines: img, solution: sol, bands: SPCC.colourCameraBands, response: response, log: log)
            let f = SPCC.factors(cal, white: T, bands: SPCC.colourCameraBands)
            factors = cal.broadbandGains ?? [f.0, 1, f.1]
            how = "from \(cal.stars) Gaia DR3 stars, white reference \(white.rawValue), "
                + (response?.label ?? "generic colour camera")

        } catch {
            if Task.isCancelled || error is AbortError { throw AbortError() }
            factors = await Task.detached { ColourTools.fieldWhiteBalance(img) }.value
            how = white.temperature == nil
                ? "the average star in the field made white"
                : "Gaia calibration not possible (\(error.localizedDescription)); the average star in the field made white instead"
        }
        let f = factors
        let offsets = try await Task.detached {
            let offsets = SPCC.backgroundOffsets(img, gains: f)
            var res = ColourTools.scale(img, f)
            let n = res.planeSize
            res.pixels.withUnsafeMutableBufferPointer { pixels in
                guard let p = pixels.baseAddress else { return }
                for c in 0..<3 {
                    let offset = offsets[c]
                    Par.ranges(n) { block in
                        for i in block { p[c * n + i] = max(0, p[c * n + i] + offset) }
                    }
                }
            }
            try FITS.write(res, to: out, history: [
                String(format: "Nebulist colour calibration R x %.3f, G x %.3f, B x %.3f", f[0], f[1], f[2]),
                String(format: "Nebulist neutral sky offsets R %+.3g, G %+.3g, B %+.3g", offsets[0], offsets[1], offsets[2])
            ])
            return offsets
        }.value
        addLog(String(format: "SPCC sky offsets: R %+.5f, G %+.5f, B %+.5f.", offsets[0], offsets[1], offsets[2]))
        store(.colour, "RGB", out)
        addLog(String(format: "Colour calibration: R × %.3f, B × %.3f (", factors[0], factors[2]) + how + ").")
    }

    /// Before the stretch (broadband colour, linear): Hα added (HaRGB) and the green cast removed.
    /// Used by the Stretch step and its live preview alike.
    nonisolated static func colourLinear(_ rgb: AstroImage, ha: AstroImage?, settings s: PipelineSettings) -> (AstroImage, String) {
        var img = rgb
        var notes: [String] = []
        if let ha {
            let r = ColourTools.haBlend(rgb: img, ha: ha, strength: Float(s.haStrength))
            img = r.0
            notes.append(String(format: LS("Hα added to red (strength %.1f, continuum %.3f of red subtracted)"), s.haStrength, r.1))
        }
        let green: GreenRemoval = s.stretch.scientific ? .off : s.greenRemoval
        switch green {
        case .off: break
        case .always:
            img = ColourTools.scnr(img)
            notes.append(LS("green cast removed"))
        case .automatic:
            let e = ColourTools.greenExcess(img)
            if e > 0.05 {
                img = ColourTools.scnr(img)
                notes.append(String(format: LS("green cast of %.0f %% found and removed"), e * 100))
            } else {
                notes.append(LS("no green cast"))
            }
        }
        return (img, notes.joined(separator: ", "))
    }

    /// Broadband only: one stack goes on as it is (nothing to separate); several RGB stacks are merged
    /// channel by channel (noise-weighted, as lines are) into one colour image.
    private func extractBroadband(work: URL, settings s: PipelineSettings, log: @escaping @Sendable (String) -> Void) async throws {
        if broadbandOnly, activeSources.count == 1, let src = activeSources.first {
            store(.extract, "RGB", try require(.crop, src.name))
            states[.extract] = .skipped
            addLog("One broadband colour stack: nothing to separate, it goes on as one colour image.")
            return
        }
        try await extractLines(work: work, settings: s, log: log)
        let parts = try ["R", "G", "B"].map { try require(.extract, $0) }
        let out = work.appendingPathComponent("02_RGB.fits")
        try await Task.detached {
            let planes = try parts.map { try FITS.read($0) }
            let rgb = AstroImage.fromPlanes(planes.map { $0.plane(0) }, width: planes[0].width,
                                            height: planes[0].height, header: planes[0].header)
            try FITS.write(rgb, to: out, history: ["Nebulist: R, G, B merged from the broadband stacks"])
        }.value
        store(.extract, "RGB", out)
        addLog(haRGB ? "Hα taken out; R, G and B put together as one colour image (Hα is added to it in the Stretch step)."
                     : "Broadband stacks merged channel by channel into one colour image.")
    }

    private func extractLines(work: URL, settings s: PipelineSettings, log: @escaping @Sendable (String) -> Void) async throws {
        var crops: [(InputSource, URL)] = []
        for src in activeSources { crops.append((src, try require(.crop, src.name))) }
        let cropList = crops
        let want = lines
        let autoGB = s.autoGreenBlue, gw = Float(s.greenWeight), bw = Float(s.blueWeight)
        let oMode = s.oCombine, w1 = Float(s.o1Weight)
        let files = try await Task.detached { () throws -> [(String, URL)] in
            var images: [(InputSource, AstroImage)] = []
            for (src, u) in cropList { images.append((src, try FITS.read(u))) }
            guard let first = images.first?.1 else { return [] }
            let w = first.width, h = first.height
            for (src, img) in images where img.width != w || img.height != h {
                throw ImageFileError.unsupported(LS("{0} differs in size from the other stacks after cropping.", src.name))
            }
            var out: [(String, URL)] = []
            for line in want {
                var parts: [LinePart] = []
                // cleanest first: mono and three-plane, then SO, then HO (its OIII carries some Hα)
                let ordered = images.filter { $0.0.kind.lines.contains(line) }
                    .sorted { Pipeline.sourceRank($0.0.kind) < Pipeline.sourceRank($1.0.kind) }
                for (src, img) in ordered {
                    let (plane, what) = Pipeline.plane(of: line, in: img, kind: src.kind, autoGB: autoGB, gw: gw, bw: bw)
                    var part = LinePart(label: LS("{0} from {1}", LS(line.rawValue), src.name), pixels: plane,
                                        noise: LineStats.noise(plane, width: w, height: h))
                    if !what.isEmpty { log("\(part.label): \(what)") }
                    if line == .O && oMode == .preferSO && src.kind.isColourDualBand {
                        part.weight = src.kind == .so ? w1 : 1 - w1
                    }
                    parts.append(part)
                }
                // fixed O weights only when the line comes from exactly the SO and the HO stack
                if !(line == .O && oMode == .preferSO && parts.count == 2 && parts.allSatisfy({ $0.weight != nil })) {
                    for i in parts.indices { parts[i].weight = nil }
                }
                let (pixels, desc) = LineMerge.merge(parts, width: w, height: h)
                let header = ordered.first?.1.header ?? first.header
                if parts.count > 1 {
                    for p in parts {
                        let url = work.appendingPathComponent("02_\(p.label.replacingOccurrences(of: " ", with: "_")).fits")
                        try FITS.write(AstroImage(width: w, height: h, channels: 1, pixels: p.pixels, header: header),
                                       to: url, history: ["Nebulist " + p.label])
                        out.append((p.label, url))
                    }
                    log("\(line.rawValue) combined from \(parts.count) stacks: \(desc)")
                }
                let url = work.appendingPathComponent("02_\(line.rawValue).fits")
                try FITS.write(AstroImage(width: w, height: h, channels: 1, pixels: pixels, header: header),
                               to: url, history: ["Nebulist line \(line.rawValue) (\(line.name)), linear: " + (parts.count > 1 ? desc : parts.first?.label ?? "")])
                out.append((line.rawValue, url))
            }
            return out
        }.value
        for (item, url) in files { store(.extract, item, url) }
        addLog("Generated \(lines.map(\.rawValue).joined(separator: ", ")) (linear)")
    }

    /// Which measurement of a line is the reference when combining: the cleanest first.
    nonisolated static func sourceRank(_ k: SourceKind) -> Int {
        switch k {
        case .monoH, .monoO, .monoS, .sho, .hos: return 0
        case .so, .hColour, .sColour: return 1
        case .ho: return 2
        case .rgb, .ignore: return 3
        }
    }

    /// One line from a stack, with a note on how it was made.
    nonisolated static func plane(of line: Line, in img: AstroImage, kind: SourceKind,
                                  autoGB: Bool, gw: Float, bw: Float) -> ([Float], String) {
        switch kind {
        case .monoH, .monoO, .monoS, .ignore, .hColour, .sColour:
            return (img.plane(0), "")
        case .rgb:
            return (img.plane(line == .R ? 0 : line == .G ? 1 : 2), "")
        case .sho:
            return (img.plane(line == .S ? 0 : line == .H ? 1 : 2), "")
        case .hos:
            return (img.plane(line == .H ? 0 : line == .O ? 1 : 2), "")
        case .ho, .so:
            if line != .O { return (img.plane(0), "") }
            let G = img.plane(1), B = img.plane(2)
            let w = img.width, h = img.height
            let parts = [LinePart(label: "green", pixels: G, noise: LineStats.noise(G, width: w, height: h),
                                  weight: autoGB ? nil : gw),
                         LinePart(label: "blue", pixels: B, noise: LineStats.noise(B, width: w, height: h),
                                  weight: autoGB ? nil : bw)]
            let (o, desc) = LineMerge.merge(parts, width: w, height: h)
            return (o, LS("OIII from green and blue, ") + desc)
        }
    }

    // MARK: Crop detection

    @Published private(set) var detectingCrop = false
    private var cropDetectionRevision = 0

    func beginManualCrop(freeShape: Bool = false) {
        cropDetectionRevision += 1
        var edited = settings
        edited.cropAutomatic = false
        if freeShape { edited.cropAspect = .free }
        if edited != settings { settings = edited }
    }

    func setManualCrop(_ rect: CropRect) {
        beginManualCrop()
        if settings.crop != rect { settings.crop = rect }
    }

    func detectCrop() async throws -> CropRect {
        guard inputsReady else { throw ImageFileError.io(LS("Load the stacks first.")) }
        let revision = cropDetectionRevision
        let margin = settings.cropMargin
        let source = settings.cropSource
        // the aligned copies from "Load stacks" when there are any, else the stacks themselves
        var list: [(InputSource, URL?)] = activeSources.map { ($0, output(.input, $0.name)) }
        if list.count > 1 && source != .both {
            let want: Line = source == .so ? .S : .H
            let chosen = list.filter { $0.0.kind.lines.contains(want) }
            if !chosen.isEmpty { list = chosen }
        }
        let single = Crop.SingleOptions(perChannel: settings.cropCheckChannels, noiseProfile: settings.cropNoiseProfile,
                                        tolerance: Float(1 / (min(99, max(10, settings.cropMinCoverage)) / 100).squareRoot() - 1),
                                        depth: settings.cropSearchDepth)
        let items = list
        let rect = try await Task.detached { () throws -> CropRect in
            func load(_ e: (InputSource, URL?)) throws -> AstroImage {
                if let u = e.1 { return try FITS.read(u) }
                return try e.0.read()
            }
            // One stack only: no second dithering pattern to compare with, so search the borders for
            // stacking artefacts more thoroughly (per channel and by noise level).
            if items.count == 1 { return Crop.detectSingle(try load(items[0]), margin: margin, options: single) }
            var r: CropRect?
            for e in items {
                let a = Crop.detect(try load(e), margin: margin)
                r = r.map { Crop.union($0, a) } ?? a
            }
            return r ?? CropRect()
        }.value
        guard revision == cropDetectionRevision, settings.cropAutomatic else { return settings.crop }
        settings.crop = rect
        addLog("Detected crop: left \(rect.left), top \(rect.top), right \(rect.right), bottom \(rect.bottom) px")
        return rect
    }

    func runDetectCrop() {
        guard inputsReady, !running, !detectingCrop else { return }
        var edited = settings
        edited.cropEnabled = true
        edited.cropAutomatic = true
        edited.cropAspect = .free
        settings = edited
        detectingCrop = true
        Task {
            defer { detectingCrop = false }
            do { _ = try await detectCrop() } catch { addLog("Crop detection failed: \(error.localizedDescription)") }
        }
    }

    // MARK: Previews

    /// Small copy of a stage output, cached.
    /// Image for display: a small cached copy (`full == false`) or the full-resolution image for zooming.
    /// The stretch settings used for one line: the shared ones when the lines are linked (or for R, G, B),
    /// otherwise the line's own.
    func stretchParams(for item: String) -> Stretch.Params {
        let st = settings.stretch
        if colourWorkflow || st.linkLines || ["R", "G", "B"].contains(item) { return st }
        var p = settings.lineStretch[item] ?? st
        p.linkLines = false
        return p
    }

    // MARK: Deconvolution and noise reduction per line

    /// The settings a line is deconvolved or denoised with: the shared ones when linked, else its own.
    func toolSettings(_ stage: Stage, _ item: String, base: PipelineSettings) -> PipelineSettings {
        var s = base
        guard stacks.count > 1 else { return s }
        if stage == .deconvolution, !s.linkDeconv, item != s.deconvLine, let set = s.lineDeconv[item] { s.deconvSet = set }
        if stage == .denoise, !s.linkDenoise, item != s.denoiseLine, let set = s.lineDenoise[item] { s.denoiseSet = set }
        return s
    }

    /// Whether the lines share one set of settings in this step.
    func toolLinked(_ stage: Stage) -> Bool {
        stage == .deconvolution ? settings.linkDeconv : settings.linkDenoise
    }

    /// The line whose settings are shown (not linked).
    func toolLine(_ stage: Stage) -> String {
        let line = stage == .deconvolution ? settings.deconvLine : settings.denoiseLine
        return stacks.contains(line) ? line : (stacks.first ?? "")
    }

    /// Links or unlinks the lines' settings. Unlinking starts every line from the current settings.
    func setToolLinked(_ stage: Stage, _ linked: Bool) {
        var s = settings
        let edited = stacks.contains(selectedItem) ? selectedItem : (stacks.first ?? "")
        if stage == .deconvolution {
            if !linked && s.linkDeconv {
                for l in stacks where s.lineDeconv[l] == nil || l == edited { s.lineDeconv[l] = s.deconvSet }
                if let own = s.lineDeconv[edited] { s.deconvSet = own }
                s.deconvLine = edited
            } else if linked && !s.linkDeconv {
                s.lineDeconv[s.deconvLine] = s.deconvSet
            }
            s.linkDeconv = linked
        } else {
            if !linked && s.linkDenoise {
                for l in stacks where s.lineDenoise[l] == nil || l == edited { s.lineDenoise[l] = s.denoiseSet }
                if let own = s.lineDenoise[edited] { s.denoiseSet = own }
                s.denoiseLine = edited
            } else if linked && !s.linkDenoise {
                s.lineDenoise[s.denoiseLine] = s.denoiseSet
            }
            s.linkDenoise = linked
        }
        settings = s
    }

    /// Shows another line's settings (not linked): the edited line's are kept, the other's loaded.
    func switchToolLine(_ stage: Stage, to item: String) {
        var s = settings
        if stage == .deconvolution {
            let cur = toolLine(stage)
            guard item != cur || s.deconvLine != item else { return }
            s.lineDeconv[cur] = s.deconvSet
            s.deconvSet = s.lineDeconv[item] ?? s.deconvSet
            s.deconvLine = item
        } else {
            let cur = toolLine(stage)
            guard item != cur || s.denoiseLine != item else { return }
            s.lineDenoise[cur] = s.denoiseSet
            s.denoiseSet = s.lineDenoise[item] ?? s.denoiseSet
            s.denoiseLine = item
        }
        settings = s
    }

    /// The lines stretched together with `item` by one curve, if any (R, G, B always; S, H, O when linked).
    func linkedGroup(for item: String) -> [String]? {
        if hasBroadband && ["R", "G", "B"].contains(item) { return ["R", "G", "B"] }
        let narrow = narrowLines.map(\.rawValue)
        if settings.stretch.linkLines && narrow.count > 1 && narrow.contains(item) { return narrow }
        return nil
    }

    func previewImage(_ stage: Stage, _ item: String, full: Bool = false) async -> AstroImage? {
        let k = Self.key(stage, item) + (full ? "|full" : "")
        // a load that finishes after the stacks or results changed must not land in the cache
        let revision = outputRevision
        if full, let at = fullCache.firstIndex(where: { $0.key == k }) {
            // most recently used last
            let hit = fullCache.remove(at: at)
            fullCache.append(hit)
            return hit.image
        }
        if !full, let c = previewCache[k] {
            previewOrder.removeAll { $0 == k }
            previewOrder.append(k)
            return c
        }
        let small = !full
        let img: AstroImage?
        if let url = output(stage, item) {
            img = try? await Task.detached { () -> AstroImage in
                let i = try FITS.read(url)
                return small ? Preview.downsample(i) : i
            }.value
        } else if stage == .input, let src = sources.first(where: { $0.name == item }) {
            img = try? await Task.detached { () -> AstroImage in
                let i = try src.read()
                return small ? Preview.downsample(i) : i
            }.value
        } else {
            img = nil
        }
        guard revision == outputRevision else { return nil }
        if let img {
            if full {
                fullCache.append((key: k, image: img))
                // at most 6 full images (the preview shows full images in Fit too), and no more memory
                // than a share of this Mac's
                while fullCache.count > 1 && (fullCache.count > 6 || Self.bytes(fullCache.map { $0.image }) > Self.fullCacheLimit) {
                    fullCache.removeFirst()
                }
            } else {
                previewCache[k] = img
                previewOrder.removeAll { $0 == k }
                previewOrder.append(k)
                // small copies: the least recently used go first beyond the limit
                while previewOrder.count > 1 && Self.bytes(Array(previewCache.values)) > Self.previewCacheLimit {
                    let old = previewOrder.removeFirst()
                    previewCache[old] = nil
                }
            }
        }
        return img
    }

    func revealFinal() {
        if let f = finalFile { NSWorkspace.shared.activateFileViewerSelecting([f]) }
    }

    func revealWork() {
        if let w = workDir { NSWorkspace.shared.activateFileViewerSelecting([w]) }
    }
}
