// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import SwiftUI

// MARK: - About & credits
//
// The same credits as THIRD_PARTY_NOTICES.md, shown in Settings → About & credits.

struct CreditEntry: Identifiable {
    let name: String
    let by: String
    let usedFor: String
    let licence: String
    let links: [(String, String)]   // title, URL
    var id: String { name }
}

enum Credits {
    /// The version number alone (e.g. "1.3.0").
    static let shortVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.3.0"

    static let version: String = {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.3.0"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        return b.isEmpty ? v : "\(v) (\(b))"
    }()

    static let sections: [(title: String, note: String, items: [CreditEntry])] = [
        ("Algorithms Nebulist re-implements",
         "These tools are Swift re-implementations. All credit for the original methods belongs to their authors.",
         [
            CreditEntry(name: "VeraLux", by: "Riccardo Paterniti",
                        usedFor: "NarrowbandNormalization's line normalisation (Alchemy), Curves (Curves), Vector Color Grading (Vectra), Local Contrast & Texture (Revela), Star composer's star stretch and blending (StarComposer), and the HyperMetric stretch for broadband colour images with its modes, sensor profiles and settings (HyperMetric Stretch). Because these parts derive from GPL code, Nebulist uses the same licence.",
                        licence: "GPL-3.0-or-later, © 2025 Riccardo Paterniti",
                        links: [("Source (siril-scripts, folder VeraLux)", "https://gitlab.com/free-astro/siril-scripts"),
                                ("Siril script list", "https://siril.readthedocs.io/en/stable/scripts/python-scripts-list.html")]),
            CreditEntry(name: "Generalised Hyperbolic Stretch (GHS)", by: "Mike Cranfield and Dave Payne",
                        usedFor: "The highlight protection and Highlight ceiling of the stretch (step 8) and the Scientific mode of the HyperMetric stretch (Log D, Protect b). Written from the published equations.",
                        licence: "No code included",
                        links: [("GHS", "https://ghsastro.co.uk")]),
            CreditEntry(name: "Siril", by: "Free-Astro team",
                        usedFor: "The display autostretch for linear images (Display: Auto), ideas of the background extraction and of spectrophotometric colour calibration. Written from scratch; Siril is also where the VeraLux scripts live.",
                        licence: "GPL-3.0-or-later; no code included",
                        links: [("siril.org", "https://siril.org"), ("Source", "https://gitlab.com/free-astro/siril")]),
            CreditEntry(name: "NarrowbandNormalization", by: "Bill Blanshan and Mike Cranfield (Cosmic Photons)",
                        usedFor: "The controls and palettes of the NarrowbandNormalization tool (written from scratch from the published behaviour).",
                        licence: "Free PixInsight process; no code included",
                        links: [("Cosmic Photons", "https://www.cosmicphotons.com"),
                                ("PixInsight repository", "https://www.cosmicphotons.com/pi-modules/narrowbandnormalization/")]),
            CreditEntry(name: "Planck Star Color Mapping (PSCM)", by: "DrRaupach",
                        usedFor: "Star composer's “Planck (PSCM)” star colours (written from the method's description).",
                        licence: "No code included",
                        links: [("PSCM", "https://drraupach.github.io/PSCM/")]),
            CreditEntry(name: "PixInsight", by: "Pleiades Astrophoto",
                        usedFor: "Ideas of MultiscaleGradientCorrection (the reference survey method of background extraction, written from its published description), CatalogStarColor, LRGBCombination, SpectrophotometricColorCalibration (colour calibration, step 5), DynamicBackgroundExtraction (built-in background extraction), SCNR (Green Cast Removal) and the midtones transfer function; the XPSD Gaia database format as defined in the open-source PixInsight Class Library (PCL). Written from scratch; no PCL code included.",
                        licence: "PCL: PixInsight Class Library License",
                        links: [("PixInsight", "https://pixinsight.com"), ("PCL source", "https://gitlab.com/pixinsight/PCL")]),
         ]),
        ("Data",
         "Queried while plate solving and calibrating star colours. No catalogue data is included in Nebulist.",
         [
            CreditEntry(name: "ESA Gaia DR3", by: "European Space Agency, Gaia DPAC",
                        usedFor: "This work has made use of data from the European Space Agency (ESA) mission Gaia (https://www.cosmos.esa.int/gaia), processed by the Gaia Data Processing and Analysis Consortium (DPAC, https://www.cosmos.esa.int/web/gaia/dpac/consortium). Funding for the DPAC has been provided by national institutions, in particular the institutions participating in the Gaia Multilateral Agreement.",
                        licence: "Gaia data: CC BY-NC 3.0 IGO",
                        links: [("Gaia credits", "https://www.cosmos.esa.int/web/gaia-users/credits"),
                                ("Gaia DR3 paper (A&A 674, A1)", "https://doi.org/10.1051/0004-6361/202243940"),
                                ("Gaia mission paper (A&A 595, A1)", "https://doi.org/10.1051/0004-6361/201629272")]),
            CreditEntry(name: "CDS VizieR", by: "CDS, Strasbourg, France",
                        usedFor: "This research has made use of the VizieR catalogue access tool, CDS, Strasbourg, France (DOI: 10.26093/cds/vizier). The original description of the VizieR service was published in A&AS 143, 23.",
                        licence: "Service terms of CDS",
                        links: [("VizieR", "https://vizier.cds.unistra.fr"), ("Ochsenbein et al. 2000", "https://doi.org/10.1051/aas:2000169")]),
            CreditEntry(name: "GAVO Data Center", by: "German Astrophysical Virtual Observatory, Heidelberg",
                        usedFor: "Fallback service for Gaia DR3 queries.",
                        licence: "Service terms of GAVO",
                        links: [("GAVO Data Center", "https://dc.g-vo.org")]),
            CreditEntry(name: "AstroBin", by: "AstroBin",
                        usedFor: "Searching reference images in Match Reference. Images remain the property of their authors.",
                        licence: "AstroBin terms of service",
                        links: [("AstroBin", "https://www.astrobin.com")]),
         ]),
        ("Data included in Nebulist",
         "A small part of this catalogue is built into the app.",
         [
            CreditEntry(name: "OpenNGC", by: "Mattia Verga and contributors",
                        usedFor: "The deep-sky objects named under the pointer in the preview (1640 of them: Messier objects, named objects, the larger nebulae and clusters, the brighter galaxies), with their positions and sizes. Selected and shortened from the NGC, IC and addendum files.",
                        licence: "CC BY-SA 4.0 (this shortened list stays under CC BY-SA 4.0)",
                        links: [("OpenNGC", "https://github.com/mattiaverga/OpenNGC"),
                                ("CC BY-SA 4.0", "https://creativecommons.org/licenses/by-sa/4.0/")]),
         ]),
        ("Reference data (fetched for the field when used)",
         "The reference survey method of background extraction (step 4) fetches cut-outs of these surveys for the image's field; nothing is included in Nebulist.",
         [
            CreditEntry(name: "Digitized Sky Survey (DSS2)", by: "Space Telescope Science Institute; plates of the Palomar and UK Schmidt telescopes",
                        usedFor: "The red and blue plates as references of the reference survey method (step 4). The Digitized Sky Surveys were produced at the Space Telescope Science Institute under U.S. Government grant NAG W-2166. The images of these surveys are based on photographic data obtained using the Oschin Schmidt Telescope on Palomar Mountain and the UK Schmidt Telescope. The plates were processed into the present compressed digital form with the permission of these institutions.",
                        licence: "Copyright of the survey institutions (AURA, Caltech, AAO, ROE/PPARC); free for research, teaching and other non-profit use with acknowledgment; commercial use needs permission",
                        links: [("DSS copyright", "https://gsss.stsci.edu/Acknowledgements/DSSCopyrights.htm"),
                                ("MAST data use policy", "https://archive.stsci.edu/hst/proprietary_rights.html")]),
            CreditEntry(name: "Full-sky Hα map", by: "Douglas P. Finkbeiner (2003), from VTSS, SHASSA and WHAM",
                        usedFor: "An Hα reference of the reference survey method (step 4). Finkbeiner, D. P. 2003, ApJS 146, 407.",
                        licence: "Public data (Finkbeiner 2003); HiPS by CDS under ODbL-1.0",
                        links: [("Finkbeiner 2003 (ApJS 146, 407)", "https://doi.org/10.1086/374411"),
                                ("Map and description", "https://faun.rc.fas.harvard.edu/dfink/skymaps/halpha/"),
                                ("HiPS at CDS", "https://alasky.cds.unistra.fr/FinkbeinerHalpha")]),
            CreditEntry(name: "Northern Sky Narrowband Survey (NSNS)", by: "Stefan Ziegenbalg (DR0.2, 2025)",
                        usedFor: "The Hα, [OIII] and [SII] references of the reference survey method (step 4), north of −16°. Northern Sky Narrowband Survey by Stefan Ziegenbalg (doi:10.3847/2515-5172/ad9478). Its Hα data are background-corrected and calibrated with data of the Wisconsin H-Alpha Mapper (WHAM), funded primarily by the National Science Foundation.",
                        licence: "CC BY-NC-SA 4.0 (non-commercial use, with credit); HiPS hosted by CDS",
                        links: [("Survey and data releases", "https://www.simg.de/nebulae3/"),
                                ("Survey paper", "https://doi.org/10.3847/2515-5172/ad9478")]),
            CreditEntry(name: "hips2fits", by: "CDS, Strasbourg, France",
                        usedFor: "Cuts the surveys out for the image's field. This research made use of hips2fits, a service provided by CDS.",
                        licence: "Service terms of CDS",
                        links: [("hips2fits", "https://alasky.cds.unistra.fr/hips-image-services/hips2fits")]),
         ]),
        ("Programs Nebulist starts (installed separately)",
         "Run as separate programs; none of their code is included in Nebulist.",
         [
            CreditEntry(name: "GraXpert", by: "Steffen Hirtle and contributors",
                        usedFor: "AI background extraction (step 4), deconvolution (step 6) and denoising (step 7).", licence: "GPL-3.0",
                        links: [("graxpert.com", "https://graxpert.com"), ("Source", "https://github.com/Steffenhir/GraXpert")]),
            CreditEntry(name: "BlurXTerminator, NoiseXTerminator, StarXTerminator", by: "Russell Croman, RC-Astro",
                        usedFor: "Deconvolution, noise reduction and star removal.", licence: "Commercial; own licence required",
                        links: [("rc-astro.com", "https://www.rc-astro.com")]),
            CreditEntry(name: "SyQon Studio (Axiom, Prism, Parallax, DeepGradient) and SyQon Starless", by: "SyQon",
                        usedFor: "Background extraction (DeepGradient), deconvolution (Parallax), noise reduction (Prism) and star removal (Axiom, Starless), through SyQon Studio's syqon-cli.",
                        licence: "SyQon's terms; free and licensed models",
                        links: [("syqon.eu", "https://syqon.eu"), ("CLI reference", "https://syqon.eu/develop")]),
            CreditEntry(name: "StarNet2", by: "Mikita Misiura",
                        usedFor: "Star removal (alternative).", licence: "Free; © Mikita Misiura, own terms",
                        links: [("starnetastro.com", "https://starnetastro.com")]),
            CreditEntry(name: "llama.cpp", by: "The ggml-org authors",
                        usedFor: "Runs the optional local AI model of the Signature builder (downloaded on request).", licence: "MIT",
                        links: [("Source", "https://github.com/ggml-org/llama.cpp")]),
            CreditEntry(name: "Qwen2.5-1.5B-Instruct", by: "Qwen team, Alibaba Cloud",
                        usedFor: "The optional local AI model of the Signature builder (downloaded on request).", licence: "Apache-2.0",
                        links: [("Model", "https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct-GGUF")]),
         ]),
    ]
}

struct AboutView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .top, spacing: 14) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 64, height: 64)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Nebulist").font(.title.weight(.semibold))
                        Text(LS("Version {0}", Credits.version)).foregroundStyle(.secondary)
                        Text("Copyright © 2026 Bernd Zweverink").font(.callout)
                    }
                }
                Text(LS("Nebulist is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version. It is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE."))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Link("GNU General Public License v3.0", destination: URL(string: "https://www.gnu.org/licenses/gpl-3.0.html")!)
                    .font(.callout)

                ForEach(Credits.sections, id: \.title) { section in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(LS(section.title).uppercased()).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Text(LS(section.note)).font(.caption).foregroundStyle(.secondary)
                        ForEach(section.items) { c in
                            VStack(alignment: .leading, spacing: 3) {
                                (Text(c.name).font(.headline) + Text("  ·  " + LS(c.by)).foregroundColor(.secondary))
                                Text(LS(c.usedFor)).font(.callout).fixedSize(horizontal: false, vertical: true)
                                Text(LS(c.licence)).font(.caption).foregroundStyle(.secondary)
                                HStack(spacing: 12) {
                                    ForEach(c.links, id: \.1) { l in
                                        if let u = URL(string: l.1) { Link(LS(l.0), destination: u).font(.caption) }
                                    }
                                }
                            }
                            .textSelection(.enabled)
                        }
                    }
                }

                Text(LS("Nebulist is made for stacks from DWARFLAB Draco / Dwarf telescopes. It is an independent project and is not affiliated with or endorsed by DWARFLAB, Pleiades Astrophoto, RC-Astro, SyQon, ESA, Meta, Reddit or any other company mentioned. All trademarks belong to their owners."))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
    }
}
