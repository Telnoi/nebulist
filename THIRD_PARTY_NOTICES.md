# Credits, references and third-party notices

Nebulist is free software, licensed under the GNU General Public License v3.0 or later
(see [LICENSE](LICENSE)). It stands on the work of many others. This file lists every
project, method, data service and program that Nebulist is based on, uses or works
together with, with a link to its original source and its licence.

Names of products and companies are trademarks of their respective owners. Their mention
here only describes compatibility or credits the original authors; it does not imply any
endorsement of Nebulist by them.

---

## 1. Algorithms Nebulist re-implements

### VeraLux — Riccardo Paterniti

Several of Nebulist's processing tools are Swift re-implementations of tools of the
**VeraLux** suite for Siril. All credit for the underlying mathematics and methods belongs
to Riccardo Paterniti.

| Nebulist tool | Based on | Nebulist source |
|---|---|---|
| NarrowbandNormalization: line normalisation (linear fit of SII and OIII to Hα) | VeraLux **Alchemy** (Linear-Phase Narrowband Normalization & Mixing) | `Sources/ProcessingOps.swift` |
| Curves (domains RGB/K, R, G, B, Luminance, Chrominance, Saturation and their order) | VeraLux **Curves** (Spline-Based Photometric Sculpting Engine) | `Sources/ProcessingOps.swift`, `Sources/Processing.swift` |
| Vector Color Grading | VeraLux **Vectra** (Vector Color Grading & Chromatic Surgery Engine) | `Sources/ProcessingOps.swift`, `Sources/Processing.swift` |
| Local Contrast & Texture | VeraLux **Revela** (Photometric Local Contrast & Texture Engine) | `Sources/ProcessingOps.swift`, `Sources/Processing.swift` |
| Star composer: star stretch (Log D, hardness, color grip, shadow convergence), reduction, optical healing, blending | VeraLux **StarComposer** (High-Fidelity Star Reconstruction Engine) | `Sources/StarComposer.swift` |
| Stretch of broadband colour images: HyperMetric stretch (Ready-to-use and Scientific modes, sensor profiles, Log D, Protect b, star core recovery, colour strategy, linear expansion, adaptive anchor) | VeraLux **HyperMetric Stretch** | `Sources/ImageOps.swift`, `Sources/Pipeline.swift` |

- Original: VeraLux scripts for Siril, © 2025 Riccardo Paterniti
- Licence: **GNU GPL-3.0-or-later**
- Source: <https://gitlab.com/free-astro/siril-scripts> (folder `VeraLux`)
- Script list in the Siril documentation: <https://siril.readthedocs.io/en/stable/scripts/python-scripts-list.html>
- Author's discussion thread: <https://app.astrobin.com/forum/topic/206981>

Because these parts are derived from GPL-3.0-or-later code, Nebulist as a whole is
distributed under the same licence.

### Generalised Hyperbolic Stretch (GHS) — Mike Cranfield and Dave Payne

The highlight protection and Highlight ceiling of the stretch (step 8), and the Scientific
mode of the HyperMetric stretch (stretch factor D = 10^Log D, highlight protection Protect b),
use the generalised hyperbolic stretch equations. Written from the published equations; no
code of the GHS script or process is included.

- Website and documentation: <https://ghsastro.co.uk>

### Siril — Free-Astro team

- **Autostretch** — Display: Auto for linear images follows Siril's autostretch (shadows
  2.8 σ below the median, background at 0.25).
- **Background extraction** and **spectrophotometric colour calibration** — Nebulist's
  built-in versions follow the same general methods. Written from scratch.
- Siril: <https://siril.org> — source: <https://gitlab.com/free-astro/siril> (GPL-3.0-or-later)

### NarrowbandNormalization — Bill Blanshan and Mike Cranfield

The NarrowbandNormalization tool follows the controls and palettes of the PixInsight
process of the same name (palettes SHO, HOO, HSO, HOS, OSS, OHH, OSH, OHS, HSS, Realistic 1
and 2, Foraxx; SCNR, OIII and SII boost, shadow point, highlight reduction, brightness, blend
mode). Nebulist's implementation is written from scratch from the published description and
behaviour; no code of the process is included.

- Original: NarrowbandNormalization for PixInsight by Bill Blanshan and Mike Cranfield
  (Cosmic Photons), an evolution of Bill Blanshan's PixelMath expressions
- Distribution: <https://www.cosmicphotons.com/pi-modules/narrowbandnormalization/> (free of charge)
- Author website: <https://www.cosmicphotons.com>

### Planck Star Color Mapping (PSCM) — DrRaupach

Star composer's "Planck (PSCM)" star colours follow the PSCM method: a star's temperature is
estimated from its narrowband line ratios and its colour is taken from Planck's law for a
blackbody of that temperature. Nebulist's implementation is written from scratch from the
method's description; no code of the script is included.

- Original: Planck Star Color Mapping, script for PixInsight, by DrRaupach
- Source and description: <https://drraupach.github.io/PSCM/>

### PixInsight (Pleiades Astrophoto)

- **CatalogStarColor** — Star composer's "Catalog (Gaia)" star colours follow the idea of
  this PixInsight process (the RGB colour a star would show, computed from its Gaia BP−RP
  colour relative to a white reference, with luminance preserved). Written from scratch.
- **LRGBCombination** — the luminance/chrominance combination in CIE L\*a\*b\* follows the
  approach of this PixInsight process. Written from scratch.
- **SpectrophotometricColorCalibration (SPCC)** — the Colour calibration step (step 5) for
  broadband colour stacks, and the narrowband star colours, follow the idea of this process:
  star fluxes measured in the image compared with fluxes computed from Gaia DR3 BP/RP spectra
  through the filter bandpasses. Written from scratch.
- **DynamicBackgroundExtraction / AutomaticBackgroundExtractor** — the built-in background
  extraction (step 4) follows the sample-based approach of these processes. Written from scratch.
- **SCNR** — Green Cast Removal (Processing, Colour calibration and Match Reference) uses the
  average-neutral method of this process. Written from scratch.
- **ScreenTransferFunction** — the stretch uses the standard midtones transfer function
  (MTF) used by PixInsight's STF and HistogramTransformation.
- **XPSD Gaia database files** — Nebulist reads PixInsight's Gaia DR3 and DR3/SP database
  files (`.xpsd`). The reader was written from the file format as defined in the
  open-source PixInsight Class Library (PCL), files `XPSD.h`, `StarDatabaseFile.h` and
  `GaiaDatabaseFile.h`. No PCL code is included. The database files themselves are not
  distributed with Nebulist; users point Nebulist to their own copy.
  - PCL source: <https://gitlab.com/pixinsight/PCL> — PixInsight Class Library License
  - PixInsight: <https://pixinsight.com>

---

## 2. Data services used at run time

Nebulist does not include any catalogue data. When plate solving and colour calibration
run, it queries the following services over the internet (or reads a local copy of the
PixInsight Gaia database, see above).

### ESA Gaia — Gaia Data Release 3

This work has made use of data from the European Space Agency (ESA) mission Gaia
(<https://www.cosmos.esa.int/gaia>), processed by the Gaia Data Processing and Analysis
Consortium (DPAC, <https://www.cosmos.esa.int/web/gaia/dpac/consortium>). Funding for the
DPAC has been provided by national institutions, in particular the institutions
participating in the Gaia Multilateral Agreement.
Full Gaia data credits: <https://www.cosmos.esa.int/web/gaia-users/credits>

- Gaia Collaboration et al. (2016), "The Gaia mission", A&A 595, A1,
  <https://doi.org/10.1051/0004-6361/201629272>
- Gaia Collaboration, Vallenari et al. (2023), "Gaia Data Release 3. Summary of the content
  and survey properties", A&A 674, A1, <https://doi.org/10.1051/0004-6361/202243940>
- Gaia DR3 dataset DOI: <https://doi.org/10.5270/esa-qa4lep3>
- Gaia data licence: CC BY-NC 3.0 IGO, <https://www.cosmos.esa.int/web/gaia-users/license>
- Service: ESA Gaia Archive, <https://gea.esac.esa.int/archive/>

### CDS VizieR

This research has made use of the VizieR catalogue access tool, CDS, Strasbourg, France
(DOI: 10.26093/cds/vizier). The original description of the VizieR service was published in
Ochsenbein, Bauer & Marcout (2000), A&AS 143, 23, <https://doi.org/10.1051/aas:2000169>.
Catalogue used: Gaia DR3 (I/355). Service: <https://vizier.cds.unistra.fr>

### GAVO Data Center

Used as a fallback for Gaia DR3 queries ("Gaia DR3 lite"). This work has made use of the
GAVO Data Center, operated by the German Astrophysical Virtual Observatory at
Zentrum für Astronomie Heidelberg. Service: <https://dc.g-vo.org>

### AstroBin

Match Reference can search AstroBin for reference images, in a browser window inside the
app. Images found there remain the property of their authors; Nebulist only uses a chosen
image on your computer, to measure its colours. <https://www.astrobin.com>

---

## 2a. OpenNGC (built-in object list)

The names of deep-sky objects shown under the pointer come from OpenNGC by Mattia Verga and contributors,
<https://github.com/mattiaverga/OpenNGC>, licensed under the Creative Commons Attribution-ShareAlike 4.0
International licence (CC BY-SA 4.0, <https://creativecommons.org/licenses/by-sa/4.0/>). Nebulist
includes a selection of 1640 objects (name, position, half the major axis, first common name) from
the NGC, IC and addendum files, in Sources/SkyCatalog.swift; that selection is shared under the same
licence.

## 2b. Reference surveys fetched for the field

The reference survey method of background extraction fetches, for the image's field, a cut-out of
Douglas P. Finkbeiner's full-sky Hα map (Finkbeiner 2003, ApJS 146, 407; a composite of VTSS, SHASSA
and WHAM), through the hips2fits service of CDS (HiPS distributed by CDS under ODbL-1.0). This
research made use of hips2fits, a service provided by CDS. Nothing of the map is included in Nebulist.
<https://faun.rc.fas.harvard.edu/dfink/skymaps/halpha/>, <https://alasky.cds.unistra.fr/hips-image-services/hips2fits>

It can also fetch cut-outs of the Northern Sky Narrowband Survey (NSNS, DR0.2: Hα, [OIII] and [SII])
through the same service. Northern Sky Narrowband Survey by Stefan Ziegenbalg, licensed CC BY-NC-SA 4.0
(doi:10.3847/2515-5172/ad9478). Nothing of the survey is included in Nebulist.
<https://www.simg.de/nebulae3/>

It can also fetch cut-outs of the Digitized Sky Survey (DSS2, red and blue plates) through the same
service. The Digitized Sky Surveys were produced at the Space Telescope Science Institute under U.S.
Government grant NAG W-2166. The images of these surveys are based on photographic data obtained using
the Oschin Schmidt Telescope on Palomar Mountain and the UK Schmidt Telescope. The plates were processed
into the present compressed digital form with the permission of these institutions. DSS images are
copyright of the survey institutions; they may be used freely for research, teaching and other
non-profit activities with acknowledgment, and commercial use needs permission from the copyright
holders. <https://gsss.stsci.edu/Acknowledgements/DSSCopyrights.htm>

The method follows the published description of PixInsight's MultiscaleGradientCorrection; no
PixInsight code or MARS data is used.

---

## 3. Programs Nebulist starts (not included)

These programs are installed separately by the user. Nebulist runs them as separate
programs; none of their code is included in or linked into Nebulist.

| Program | Used for | Licence | Source |
|---|---|---|---|
| **GraXpert** | AI background extraction (step 3), deconvolution (step 4), denoising (step 5) | GPL-3.0 | <https://graxpert.com>, <https://github.com/Steffenhir/GraXpert> |
| **BlurXTerminator, NoiseXTerminator, StarXTerminator** (rc-astro command-line program) by Russell Croman, RC-Astro | Deconvolution, noise reduction, star removal | Commercial, own licence required | <https://www.rc-astro.com> |
| **SyQon Studio** (syqon-cli: DeepGradient, Parallax, Prism, Axiom) by SyQon | Background extraction, deconvolution, noise reduction, star removal | SyQon's terms; some models free, others licensed | <https://syqon.eu>, CLI reference: <https://syqon.eu/develop> |
| **SyQon Starless** (older stand-alone app) by SyQon | Star removal (alternative) | See SyQon's terms | <https://syqon.eu> |
| **StarNet2** (and the older StarNet++ v2) by Mikita Misiura | Star removal (alternative) | Free; © Mikita Misiura, own terms | <https://starnetastro.com> |
| **Siril** | Only as an install location of SyQon Starless | GPL-3.0-or-later | <https://siril.org> |

### Optional local AI model (Signature builder)

Downloaded only when the user chooses so in Settings; not included in Nebulist.

| Component | Licence | Source |
|---|---|---|
| **llama.cpp** (llama-server), by the ggml-org authors | MIT | <https://github.com/ggml-org/llama.cpp> |
| **Qwen2.5-1.5B-Instruct** (GGUF, Q4_K_M), by the Qwen team, Alibaba Cloud | Apache-2.0 | <https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct-GGUF> |

---

## 4. Web sites used by the Social Media step

Step 13 opens the posting pages of Facebook, Instagram, Reddit, X, Threads, Bluesky,
Mastodon, AstroBin and Flickr, in a browser window inside the app or in your default
browser. Nebulist never posts by itself and never sees your passwords: you sign in on the
sites' own pages and press their Post button yourself. Use of these sites is subject to
their own terms. The optional subreddit import uses Reddit's Data API with your own
"installed app" client ID, as described in the app; the access key is revoked right after
the import.

---

## 5. Hardware

Nebulist is made for stacks from the DWARFLAB **Dwarf / Draco** smart telescopes with the
SHO (dual duo-band) filter edition. Nebulist is an independent project and is not affiliated
with, endorsed by or sponsored by DWARFLAB.

---

If you are an author of one of the works above and would like the credit worded
differently, or anything to change, please open an issue.

## d3-celestial sky annotation data

Named star positions and constellation line data from [d3-celestial](https://github.com/ofrohn/d3-celestial), compacted for Nebulist.

Copyright (c) 2015, Olaf Frohn
All rights reserved.

Redistribution and use in source and binary forms, with or without modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice, this list of conditions and the following disclaimer in the documentation and/or other materials provided with the distribution.

3. Neither the name of the copyright holder nor the names of its contributors may be used to endorse or promote products derived from this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
## Finaltouch

Swift adaptations of the PhotoCraft 0.24.6 RGB adjustments and decoded response tables.
https://github.com/storytold/photocraft/tree/v0.24.6/crates/compose/src/adjust

MIT License

Copyright (c) 2026 ArtCraft Team and the PhotoCraft contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
