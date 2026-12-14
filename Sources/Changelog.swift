// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import SwiftUI

// MARK: - Version changelist
//
// What changed in each version, shown in Settings → Version changelist (newest first).

struct ChangeRelease: Identifiable {
    let version: String
    let date: String
    let summary: String
    let groups: [(title: String, items: [String])]
    var id: String { version }
}

enum Changelog {
    static let releases: [ChangeRelease] = [
        ChangeRelease(
            version: "1.5.0", date: "December 2026",
            summary: "Nebulist now calibrates and stacks your raw sub-frames itself, with memory-bounded tiled 2x drizzle, a sub-frame quality inspector, a new Finaltouch colour tool, 3D .cube colour LUTs, and a star-chart signature.",
            groups: [
                ("Stacking", [
                    "New: Nebulist stacks your raw light frames itself. Point it at a folder of lights (with optional bias, darks, flats and flat-darks); it debayers, registers on the stars, rejects outliers (Winsorized sigma, Median/MAD or sigma), weights the frames (inverse sky variance, or stellar signal and sharpness) and integrates, with a live preview. You can still load stacks made elsewhere.",
                    "2x drizzle is rendered in tiles (buckets), reprojecting each sub from its native-resolution frame on the fly, so the upscaled frames are never written to disk: scratch space stays at native resolution (about four times less than staging a drizzled sequence) and memory stays bounded (about 128 MB) however many subs or however large the output.",
                    "New: a sub-frame inspector. Score every light frame, exclude the worst by eye or with a quality cutoff, and see what will be kept before stacking.",
                ]),
                ("Processing", [
                    "New tool: Finaltouch, for final colour. Vibrance, brightness and contrast, and colour balance (temperature, tint, saturation, and shadows / midtones / highlights). Adapted from PhotoCraft (MIT).",
                    "New tool: Color LUT. Apply a 3D .cube colour grade at an adjustable strength, with a drag-and-drop library of your own .cube presets.",
                    "A unified progress-and-cancel overlay across every image view.",
                ]),
                ("Signature builder", [
                    "New: a star-chart signature style that draws deep-sky objects, named stars and constellation lines over the image, with Constellation and Line ornaments. Sky data from d3-celestial (Olaf Frohn, BSD-3-Clause).",
                ]),
                ("Star composer", [
                    "Fixed: the Star composer failing on narrowband (S/H/O) projects. It no longer stops with no stars when the star removal tool wrote a 3-channel starless for a mono line, and it rebuilds the per-line stretched image it needs when a saved project had left it out, so reopened projects recover too.",
                ]),
            ]),
        ChangeRelease(
            version: "1.3.1", date: "December 2026",
            summary: "A fix for the Smart telescope Sky cone and traced horizon: clearing a photo's treeline now actually removes it from the saved horizon and redraws the cone, and the horizon is rebuilt from the remaining photos so a removed or re-calibrated trace leaves nothing behind.",
            groups: [
                ("Control", [
                    "\u{201C}Clear trace\u{201D} now removes the current photo's treeline from the saved horizon \u{2014} not just the clicks you have not added yet \u{2014} and immediately redraws the Sky cone and re-plans tonight's windows. The traced horizon is rebuilt from scratch from the photos that remain, so a trace you remove or re-calibrate no longer leaves its old coverage fused in. (The horizon profile only ever raised the skyline at each azimuth before, so one early trace with a bad calibration could make the treeline reappear across almost the whole sky, and re-tracing could not pull it back.) Each trace now stores the exact azimuth/altitude samples it contributed, which is what makes a clean rebuild possible, and adding a trace re-plans at once. Note: a horizon saved before this build still has its old traces fused in \u{2014} clear the whole horizon once and re-trace to start clean.",
                    "Loading a saved observing location now rebuilds its horizon from the traces' own samples, so a location saved while a bad trace was fused into the horizon no longer comes back showing a treeline across almost the whole sky. A saved photo that can no longer be opened still loads its treeline, so \u{201C}Clear trace\u{201D} can remove it.",
                    "The Tonight sky-path now reads as a real timeline: the usable capture window is drawn bright over the dimmed full track, with clock times at its start, at transit (with the peak altitude) and at its end, hourly tick marks and a live \u{201C}now\u{201D} marker. A small to-scale inset shows the camera frame with the target drawn at its catalogue size, so you can see whether it fits one frame or needs a mosaic; and a dusk-to-dawn strip under the path marks tonight's windows on a clock axis, ready for several targets in one evening.",
                ]),
                ("Processing", [
                    "Background extraction on a broadband image: a case left by the disk-space cleanup is fixed. When one broadband colour stack passes straight through Load stacks, Crop and Generate S, H, O, those steps share one file; removing it marked only one of them to be made again, so re-running background extraction could hand GraXpert a path to a file that was gone (\u{201C}image can no longer be found\u{201D}) and the background model was not kept. Every step that shares a file is now scheduled to be made again together, so background extraction re-runs and stores its gradient reliably.",
                ]),
            ]),
        ChangeRelease(
            version: "1.3.0", date: "December 2026",
            summary: "Changes compared with 1.2.0: a preview drawn by the graphics chip (Fit and zoom in one view, no reloading or jumps), background extraction against sky surveys (NSNS, Finkbeiner's Hα map, DSS2) chosen per line, a new Processing tool Retouch, a Matched stretch with a clipping preview, projects that keep their work files in place, XISF stacks, and a check for new versions.",
            groups: [
                ("Control", [
                    "More telescope control, all mapped from the Vaonis REST interface (openstellina): mega-mosaics (a grid of panels — set a grid in the framing map, each panel within the model's field-of-view limits — sent via writeMosaicProgram/runObservationProgram); an “End session & park” button and an optional “park the arm when the night's targets are done”, which stops imaging and folds the arm (the scope then sleeps; Vaonis has no power-off); and an “Abort all” hard stop. The framing/DSO preview is larger and the sliders are smaller.",
                    "Vespera go-to now sends the real Vaonis fields for the mosaic (field width and height in degrees), rotation, exposure (microseconds) and gain, mapped from the open-source openstellina project's account of the Vaonis REST interface, instead of best-effort guesses. It is still unofficial and may need per-model tweaks that a traffic capture would confirm.",
                    "Panorama calibration is now accurate to the degree: next to each bearing point, “From map” opens a satellite map of your spot — click the same landmark you marked on the panorama and the exact compass bearing from your telescope is filled in, with no reliance on the phone's compass or lens. Also, clearing the whole horizon now refreshes the Sky cone overlay and tonight's windows at once.",
                    "Horizon tab: the last calibration photo and the treeline traced on it now reappear when you switch back to the tab or load a saved location, instead of starting blank. Sky cone map: the cone, handles and treeline are now pinned to the ground at a fixed size, so they scale as you zoom the map, and the map zooms out further. Framing preview: the minus button now zooms out past the frame too, fetching a wider patch of sky around the target.",
                    "New: saved observing locations. In the Horizon tab you can save your current spot under a name — its coordinates, the azimuth cone and the whole traced horizon, with its calibration photos copied in so they travel with it — and pick it back from a scrollable menu (a thumbnail of each spot's first photo, up to five shown at once, scroll for more). Handy when you image from more than one place.",
                    "Framing: the mosaic limits now match what CovalENS can actually frame — each side up to 2× when both are enlarged (a block), but a side may stretch to the full four-times area only while the other stays at the native 1× (a strip), so an impossible in-between ratio can no longer be set; the limits move with the other side as you drag. The frame handles are split: the corner dots rotate, and new dots on the middle of each edge resize that one axis on its own (rotation and resizing are no longer combined). Dragging the frame up and down is no longer inverted. Changing the Sky cone now re-plans tonight's windows automatically a moment after you stop adjusting it.",
                    "New: a Sky cone panel — a top-down Apple Maps satellite view of your spot (from the horizon photo's GPS), north up, with an adjustable azimuth cone drawn on it. Drag the two handles (A and B) on the map, or type the bearings, to set the sector the telescope may shoot in. The cone is the hard start/stop fence: a target is captured only while its azimuth is inside the cone, so the scope never slews toward a hill, a building or a light you want to avoid; the traced treeline stays the second cutoff, for altitude. The planner's capture windows now honour both, and an optional Automatic capture mode starts the telescope when a target enters the cone and is clear of the trees, stops it when it leaves either, and restarts it if it comes back (needs the telescope connected; the commands are unofficial and best-effort). The map also overlays your traced treeline as a radial curve (further from the centre = higher horizon) and marks, on the rim, the azimuth span you have actually traced — drawn only where you have traced, so untraced directions are left blank rather than guessed.",
                    "New: Smart telescope control (Settings → Smart telescope control, off by default). When on, a Smart telescope button appears above Workflow and opens a dedicated control window with: a night planner that lists which catalogue objects clear your horizon tonight and the exact capture windows, worked out from your location, the telescope's field of view and the trees; a horizon you trace from a photo of your spot, either a daytime photo (using the phone's compass and lens) or a plate-solved night photo (exact direction per pixel), and an iPhone panorama is auto-detected and calibrated either by clicking two points of known compass bearing or, automatically, from one ordinary photo of the same spot: that photo is placed exactly (plate-solved or by its compass and lens) and matched to the panorama pixel for pixel, which recovers the panorama's width, compass offset and horizon with nothing to click; a cloud, seeing and Moon forecast (low, middle and high cloud from Open-Meteo, a seeing estimate from the upper-level wind, and the Moon's phase, altitude and distance from the target); and direct control of a Vaonis Vespera (choose the model, including Passengers). Vespera control is unofficial — Vaonis does not support it and it may stop working after a Vespera update; the planner, forecast and horizon work for any telescope. Under each target's capture windows is an interactive framing map: a real colour image of the field (DSS2 colour from CDS), with the camera frame drawn over it, a 1:1 or mosaic size up to four times the area (the frame rotatable, as CovalENS allows), the frame draggable on the target, and exposure and gain. A handle in each corner of the frame both rotates and resizes it in one drag, held within the chosen telescope's single-frame and mosaic limits, and the map zooms in and out with scroll bars. The target list has a search field that matches catalogue names and common names (Horsehead Nebula, Andromeda Galaxy, Pleiades, and so on), so you can frame any object without listing the whole sky first. Picking a target re-centres it. Loading a horizon photo sets your observing location from its GPS automatically (the photo is taken at the telescope's spot), which the planner, the Moon and the plate-solved trace use. Go-to sends the centre, exposure and gain; the mosaic size and rotation are sent best-effort until a traffic capture confirms the exact commands.",
                ]),

                ("Processing", [
                    "Tool windows open over the main window wherever it is, in full screen too: they join its Space as helper windows instead of opening a Space of their own, which made macOS switch away from the main window for some of them.",
                    "Tool windows and the Star composer: their previews are now drawn by the graphics chip too, with Fit and zoom in one view, so leaving Fit no longer swaps the picture or makes it jump.",
                    "Processing: the main view now shows the image the same way as the workflow's preview, by the graphics chip, with Fit and zoom in one view: leaving Fit no longer reloads or swaps the picture, so it no longer flickers or jumps; the display stretch is applied while drawing.",
                    "New tool: Retouch, for the starless image. Spot healing, star halo removal, content-aware fill and clone stamp, all matched to the surrounding nebulosity: brightness and colour come from all around, structure and grain from the nebulosity nearby (patch-based, with PatchMatch for speed), so filaments and dust lanes continue through every change.",
                    "Retouch: Heal spots by clicking, with an adjustable brush.",
                    "Retouch: Remove halo by clicking. Click a bright star and the tool finds how far its glow reaches, then replaces the glow's smooth brightness with a surface carried in from the surroundings on every side, keeping the nebula's structure and grain (frequency separation), so lopsided glows go as cleanly as round ones. The clipped centre and the ring star removal leaves around it are filled; Halo strength, Largest halo and Halo edge adjust it.",
                    "Retouch: content-aware fill. Draw a selection (rectangle, ellipse, lasso or magic wand) and press Fill selection; stars around it are never copied in.",
                    "Retouch: clone stamp. Option-click a source, then click to stamp; a yellow dot and ring always show the source, and the exact result is shown under the pointer before you click. Seamless (Poisson cloning) bends the copy's brightness and colour to meet its surroundings.",
                    "Selection tools: the ellipse is drawn from its centre (where you press) outward.",
                    "Selection tools: the Remove button is now called Deselect (it clears the drawn selection, not the image) and sits with the other selection controls on the left of the bar.",
                    "Retouch: the fill settings (fill method, noise, feather, mask view) moved into a compact button at the right end of the selection bar, since they apply to every Retouch tool.",
                    "Retouch: three brushes next to Magic Fill, painted by dragging: Noise smoothing (edge-aware, keeps filaments), Colour blotches (evens out mottled colour, brightness untouched) and Soften. While a brush is chosen the bar shows its Size, Feather, Strength and Radius (and Edges for Noise smoothing); choosing a selection tool brings the selection settings back.",
                    "Retouch: an ⓘ in the Processing list describes all of its tools.",
                    "Stretch (narrowband and HyperMetric): the automatic background target and highlight protection are now measured with the stars taken out, so the curve follows the nebulosity, as if the starless image were stretched, while it is still applied to the whole image. Fields with a few bright stars next to faint nebulosity get a better stretch of the nebula's bright parts. Re-run the Stretch step for projects already past it, so the Star composer uses the same curve.",
                    "Stretch window: with Live stretch off (space bar) the unstretched input from Noise reduction is shown, also after the step has run, so the Display method applies and the stretch can be compared with the linear data.",
                    "Display menu: on images that are already stretched, Auto is marked as the same as None and a note says the image is shown as it is (Auto never stretches a stretched image twice).",
                    "HyperMetric stretch rebuilt after VeraLux HyperMetric Stretch's own engine (v1.5), so it gives the same result as Siril's script: one adaptive anchor for all channels, the asinh(D·x + b) curve with Protect b, colour convergence towards white, and in Ready-to-use the output expansion (sky floor to black, brightest 1 % to 0.98, sky at the target background, soft clip). All of VeraLux's sensor profiles, including Narrowband HOO and SHO; target background 0.20 by default; Scientific gains Colour convergence, Shadow convergence and VeraLux's Linear expansion. Re-run the Stretch step for existing projects.",
                    "Signature builder: the last signature files used are remembered; the file menu offers the five newest (by file name) next to Load from file.",
                    "Faster throughout: the app is compiled with whole-module optimization; FITS files are converted on all cores (and flipped in the same pass); previews are drawn on all cores; image statistics use selection instead of sorting; parallel work is split by the Mac's number of cores; the live HyperMetric stretch keeps what only depends on the image while the sliders move and uses lookup tables for its curves; zoomed live previews show a quick pass at once and full resolution when the sliders rest; image caches are limited by memory; filters reuse their buffers.",
                    "Match Reference: detail (Local Contrast & Texture) and the final colour check are measured only where the reference covers your image, away from its edges and stars, on both images. Before, the black area around a rotated or cropped reference made it look far less detailed than it is, so no local contrast was ever proposed. The log now also shows what the shadow check consists of.",
                    "Match Reference: the saturation limit is set per colour. A colour the reference shows much stronger than your image may be raised further (up to 1.25× the gap, at most ×3.5); the others keep the overall limit. Every step is still only kept when the image gets closer to the reference.",
                    "Match Reference: large-scale contrast is also tried with the tone curve fitted to the reference again afterwards (dark lanes stand out without going darker than the reference's black), and masked colour steps count towards the saturation limit by the share of the image they act on.",
                    "Noise Reduction: a Play/Pause button at the top of the panel. It starts paused, so nothing runs when the window opens; while playing, the preview runs on a reduced copy again after every change. Esc stops a run and pauses, and Preview size (low, medium or high) trades speed for detail.",
                    "Tool windows: the zoomed preview no longer jumps when the preview copy changes size (another preview size, or Original against Preview); zoom and position are kept.",
                    "Fixed compiler warnings in the Processing history.",
                    "Local Contrast & Texture: Large scale no longer cuts dark areas to pure black (or bright ones to white): darkening and brightening now approach black and white softly, so a dark nebula gets darker but keeps its detail.",
                ]),
                ("Background extraction (step 4)", [
                    "Background extraction, reference method: light that stands out of its surroundings (a faint arc or knot the survey missed) is left out of the gradient model, as only nebulosity adds such light; and with the automatic gradient scale, local departures such as a light-pollution dome or a dark corner are followed at the smallest safe scale where they cannot be nebulosity: below the sky, or where no map of the field (NSNS Hα, [OIII], [SII], the line's own reference, the corrected Hα line) shows emission. In a simulation this removed four times as much of a local dome and lost a third as much of an unrecorded arc.",
                    "Background extraction, reference method: new reference NSNS, the Northern Sky Narrowband Survey's Hα, [OIII] and [SII] maps (about 10″, without continuum, north of −16°), so each line gets a reference of its own. Reference “Automatic” (the new default) tries, per line, its own NSNS map, then Finkbeiner's Hα map (Hα), then the DSS2 plate holding it, and uses the first that covers the field and matches the image; the log says which. The gradient scale can be chosen automatically for each line, from the nebulosity of the field that the reference shows: the smallest scale at which the gradient model would take up at most 10 % of it, had the reference missed it (compact objects get a small scale, large diffuse nebulosity a large one). A survey that comes back blank is no longer kept in the cache.",
                    "Background extraction, reference method: when the reference does not match a line, the survey as fetched is still shown in the Survey view, and the log says whether the reference was blank or added nothing beyond the smooth surface, with its range of values.",
                    "New method: Reference survey. The image is plate-solved, a sky survey of the same field is fetched through CDS's hips2fits service, and what each line shows at large scales that the survey does not is removed as gradient. Faint nebulosity spread over the whole frame stays, because the survey shows it too, where models made from the image alone take it for gradient.",
                    "Reference survey: where DSS2 records nothing (its photographic plates stop below a threshold), the image is left out of the fit, so faint nebulosity a deep stack shows there is no longer taken for gradient; the gradient there follows from the parts the survey does record. The new Survey view shows the survey as it was used, next to Before, After and Background.",
                    "References: the Digitized Sky Survey (DSS2), whose red plates hold Hα, SII and broadband red and blue plates OIII and broadband blue (green is fitted with both), or Douglas Finkbeiner's calibrated Hα map (Hα only). Broadband colour images are corrected channel by channel, as light pollution has a colour of its own. If the survey does not match the image well enough (the Hα map has stitching stripes in some regions), GraXpert's AI is used for that line and the log says why; the same happens when plate solving or the download fails. Lines without a reference get GraXpert's AI or the built-in method, or, experimentally, the corrected Hα line as their reference.",
                ]),
                ("Projects", [
                    "Work files take far less space (about a third on a typical session), with nothing lost: Processing keeps a file only for the latest action, the slow ones (NoiseXTerminator, residue removal) and every fifth, and makes the others again from the nearest one when needed; a step run again removes its earlier results that the new run did not make (a switched background method no longer leaves files behind), as well as the tools' raw outputs; background models and the reference survey, smooth by nature, are stored at 1/8 size and scaled up when read; noise reduction and star removal results are compressed without loss (tools still get plain files); and once a later step has its result, the files of Load stacks, Crop and Generate S, H, O are removed and made again exactly when a step or a view needs them.",
                    "Projects: the work folder is now the project's own. The first save moves it into the project (its Work folder; on the same disk an instant rename, no copy), so nothing is kept twice; later saves only write project.json and what lives elsewhere, and opening a project uses its files where they are, with no unpacking. File › Compact Project… stores the images compressed and removes the plain files, for archiving or moving a project. Optionally, results that are quick to make again leave the project when Nebulist quits (Settings). At launch, work folders of sessions never saved and unused for two weeks are offered for removal once; the old copies of opened projects in the app's caches are removed. Projects saved before open as before; the next save moves them to the new layout.",
                    "Much smaller saved projects. Images are stored as tile-compressed FITS (the standard's lossless compression, which Siril, PixInsight and astropy read), about half the size.",
                    "Results that are quick to make again exactly (the input copies, Crop, the lines, the stretch and background models) are no longer stored: they are made again in the background after opening. Slow results and those of external tools (GraXpert, BlurXTerminator, NoiseXTerminator, star removal, SyQon) are kept.",
                    "Processing keeps every action's settings, but stores only every fifth result, Noise Reduction and Retouch results, and the last one. Undo, Redo and the history work as before; a result that was not stored is computed again when it is needed.",
                    "Saving into an existing project moves files of earlier saves that it no longer uses to the Trash (old versions of signed and star images piled up there).",
                ]),
                ("Interface", [
                    "Preview: the image is now shown by the graphics chip, as PixInsight does: the full image is kept on it once and only the visible part is drawn, at the screen's resolution, in Fit and zoomed alike. Zooming out of Fit no longer loads or swaps the picture (the cause of the jumps), the display stretch and a Live stretch that is one curve per line are applied while drawing (a slider changes only the curve), and switching R / G / B or the clipping marks needs no new render. The Crop step keeps its framing view in Fit.",
                    "Clipping preview: in Stretch, a Clipping switch in the preview's toolbar marks pixels at full white in red and at pure black in blue, and shows their share in the corner. With Live stretch it judges the stretched values, so a black point that cuts into the sky shows as a blue sky. In Processing, Curves, Vector Color Grading and Local Contrast & Texture have the same as “Show clipping (C)” under the preview, one switch for all three (C turns it on and off).",
                    "Sky position under the pointer: once the image is plate-solved (by step 4's reference method, the Star composer, or a quick solve of its own when the stack's header has RA and DEC), the preview's corner shows the right ascension and declination under the pointer and the deep-sky object there, from 1640 objects of the OpenNGC catalogue. Can be turned off in Settings ▸ General.",
                    "A faint shooting star crosses the constellation in the title bar when a process finishes or a tool is applied (not when it was stopped with Esc). Can be turned off in Settings ▸ General.",
                    "The Settings and Set up buttons (and About Nebulist) open the Settings window again on macOS 14 and later, or bring it to the front when it is already open; before, they could do nothing.",
                    "Crop detection no longer stops with an error on stacks 900 to 917 pixels high or wide.",
                    "Noise reduction: the preview button is called Run instead of Play.",
                    "Zooming in the preview (pinch, ⌘/⌥ + scroll, and from Fit) keeps the point under the pointer where it is, also near the edge of the image and in split view: the image may move past the panel's edge for that, instead of staying flush with it, and comes back as you pan. Before, the image stuck to the panel's edge and the zoom drifted away from the pointer, then jumped when the scroll bars appeared.",
                ]),
                ("Deconvolution and noise reduction", [
                    "Deconvolution (step 6) and noise reduction (step 7) can link the lines or not, as Stretch does: linked, every line gets the same settings; not linked, each line has its own (method, strength and everything else, even whether it runs at all), picked with the line switch in the step or in the preview. The log says which settings each line got.",
                ]),
                ("Stretch (step 8)", [
                    "Stretch: a third way to treat the lines, Matched (LinearFit). Each line is first fitted to the strongest one (Hα) as a·line + b, robustly and on the starless nebula and sky, the way PixInsight's LinearFit does; then one curve for all, each line with its own black point. OIII and SII arrive at a level comparable to Hα as measured, so the palette works the same from image to image. A weak line is lifted at most until it is twice as noisy as Hα; the log gives each line's factors and says when that limit applied. The live preview shows it too.",
                    "Stretch: Compress bright cores (off by default). After the stretch, large bright areas are brought down while their fine detail stays, with the same setting for every line; for targets with a burnt-out core.",
                    "Stretch with linked lines: each line now keeps its own black point. Before, one black point was taken from all lines together, and a line whose sky lies lower than the others' (often OIII after background extraction) was cut off: in a test image 97 % of OIII became pure black. The curve's shape is still shared, so the lines keep their ratios. Re-run the Stretch step for images already past it.",
                ]),
                ("Files and speed", [
                    "Stacks in XISF, PixInsight's format (as WBPP saves them), open directly: plain or compressed with zlib or LZ4 (with or without byte shuffling), 8-, 16- or 32-bit or floating point. Their FITS keywords come along, so filter, exposure and sky position are found as in FITS files. Zstandard-compressed files cannot be read on macOS; the message says how to save them instead.",
                    "Wide blurs (sigma 12 and up, used for large-scale masks and local contrast) run on the graphics chip through Metal, in about the same time whatever their size (on an M4: sigma 20 in 0.02 s instead of 0.05 s, sigma 80 in 0.02 s instead of 0.38 s); every Mac without Metal stays on the processor.",
                    "For development: bash build.sh --quick compiles only the changed files, and bash build.sh --test builds and then runs the self-test, which checks crop detection, the reference gradient, framing, FITS and XISF reading and the graphics-chip blur on made-up images with known answers, and times the heavy operations.",
                ]),
                ("Load stacks (step 1)", [
                    "Load stacks (step 1): Check sensor tilt measures the stars' size (FWHM) in the four corners and the centre of each stack, as Siril's and ASTAP's tilt tools do, on the linear data. It shows the values on a small diagram of the frame and says how much tilt there is and which side is out of focus, or, when every corner is alike softer, that it is backfocus or field curvature instead.",
                ]),
                ("Crop (step 2) and framing", [
                    "The crop frame has handles: drag its inside to move it, an edge or a corner to resize it, on the preview (on Before once the step has run). Shape keeps its proportions (1:1, 3:2, 4:3, 16:9, 4:5 and their upright versions, or the original).",
                    "Signature builder: Frame turns the finished picture by any angle and crops it, with the same handles and shapes. The empty corners a turn leaves are always cropped away, and the picture is resampled once, at full resolution (bicubic, without dark rings around stars). The frame applies to the signed images and to what Social Media posts.",
                ]),
                ("Updates", [
                    "Check for Updates: once a day (can be switched off under Settings → General) or from the Nebulist menu, Nebulist looks on GitHub for a newer release and offers to open its release page. Nothing is downloaded or installed automatically.",
                ]),
            ]
        ),
        ChangeRelease(
            version: "1.2.0", date: "December 2026",
            summary: "Changes compared with 1.1.0: Undo and Redo for every step in Processing, with a history to jump back to any step, a resizable settings panel, fixes in Curves, Vector Color Grading and Local Contrast & Texture, a calmer title bar, American spelling, and projects and recipes ready for the coming Windows version.",
            groups: [
                ("Processing", [
                    "Undo and Redo for the whole of Processing (⌘Z / ⇧⌘Z, and buttons above the preview): every applied step can be taken back and redone, separately from each tool window's own Undo.",
                    "History menu next to Undo and Redo: lists every step and jumps back (or forward) to any of them. The history is kept in memory in compressed form, so it stays fast without using much memory.",
                    "Recipes work with the new history: the steps of an automatic run can be undone one by one afterwards.",
                    "The settings panel of the tool windows can be made wider or narrower by dragging its edge. Labels wrap between words and never take more than two lines.",
                    "Local Contrast & Texture: Range Limiting responds much faster.",
                    "Curves: the curve editor keeps its shape when the window is made smaller.",
                    "Vector Color Grading: Link neighboring colors links and unlinks the vectors every time it is switched; the links are remembered until Reset, and Reset turns every option off and sets every value back.",
                    "The recipe menu is gray like the other controls and visible from the start.",
                ]),
                ("Interface", [
                    "The title bar has one color across its whole width, sidebar included, in a window and in full screen, without flickering.",
                    "The language and bug tracker buttons sit right after the name Nebulist; the stars and the version number stay on the right.",
                    "American spelling throughout the English interface.",
                ]),
                ("Projects and recipes", [
                    "Save Project opens in the folder of your stacks.",
                    "Projects and recipes use the same files as the coming Windows version, so they can be opened on either.",
                ]),
                ("Bug tracker", [
                    "The list of open and closed reports updates after you post a report, and Refresh always loads the latest list.",
                    "Sign in explains how to set up GitHub sign-in when it is not set up yet.",
                    "The Keychain is only asked for the sign-in when the bug tracker is used, not at every start.",
                ]),
                ("Windows (in development)", [
                    "Nebulist for Windows is in development, with the same image engine as the Mac app (results are identical), in a window of its own: the workflow, Processing with Undo, Redo and history, and the tool windows with live preview. It is not yet available as a download.",
                ]),
            ]
        ),
        ChangeRelease(
            version: "1.1.0", date: "December 2026",
            summary: "Changes compared with 1.0.0: any mix of stacks (not only Draco dual-band files), a new Colour calibration step, a colour-preserving stretch for broadband images, built-in background extraction, more external tools, and a much closer Match Reference.",
            groups: [
                ("Loading stacks", [
                    "Any mix of stacks: Draco dual-band files as before, separate mono stacks per line (S, H, O), three-plane S/H/O files, broadband RGB colour stacks, and RGB with an Hα stack (HaRGB).",
                    "TIFF stacks as well as FITS, read at full float precision; mono files stay mono.",
                    "Drag several files onto the sidebar or the preview: they are added to the loaded stacks instead of replacing them.",
                    "The line of a mono file is recognised from its name when it is clearly marked (for example “- H”, “_OIII”, “/SII”), not from random letters inside a word.",
                ]),
                ("Workflow", [
                    "14 steps instead of 13: Generate S, H, O now comes right after Crop, while the data is still linear, and Colour calibration is the new step 5.",
                    "Steps that do not apply to the loaded stacks are greyed out, with a note why, and are skipped by Next step and by Run (for example Generate S, H, O for separate mono lines, or Colour calibration for narrowband).",
                    "Star composer chooses Keep for broadband colour images.",
                    "Projects saved with 1.0 open as before; their steps are moved to the new numbering automatically.",
                    "Output folder: “Default output folder” with Show in Finder, and an “Alternative output folder…” button below it.",
                ]),
                ("Crop", [
                    "Also detects and crops the coloured fringes along the edges where the stacked frames do not overlap.",
                ]),
                ("Background extraction (step 4)", [
                    "Built-in sample-based background extraction: automatic samples on empty sky, editable by hand, with S, H and O labels showing on which line a sample sits on nebulosity.",
                    "Before/after updates while you place samples; Clear really shows the uncorrected image. When it is done, the step switches to the result and clears the samples.",
                    "GraXpert 4's sample-free extraction and SyQon DeepGradient as alternatives.",
                ]),
                ("Colour calibration (step 5, new)", [
                    "Spectrophotometric colour calibration (SPCC) of broadband colour stacks against Gaia DR3.",
                    "Green cast removal before the stretch.",
                    "Hα blended into the red of an RGB image (HaRGB), with adjustable strength.",
                ]),
                ("Deconvolution, noise reduction and star removal", [
                    "More tools to choose from: GraXpert deconvolution and denoising, SyQon Parallax, Prism and Axiom (through SyQon Studio) and StarNet2, next to RC-Astro's tools and SyQon Starless.",
                    "Star removal has a Before/After view.",
                ]),
                ("Stretch (step 8)", [
                    "Each line (S, H, O) can have its own stretch settings, or they can be linked. New installations start unlinked and fully automatic.",
                    "Highlight protection based on the Generalised Hyperbolic Stretch, with a Highlight ceiling, keeps the bright parts from blowing out in every line. Fixed: OIII turning black with protection on.",
                    "HyperMetric stretch for broadband colour images, after VeraLux HyperMetric Stretch: Ready-to-use and Scientific modes, sensor profiles, Log D with automatic calculation from the target background, Protect b, Star core recovery, Colour strategy, Linear expansion and Adaptive anchor. Narrowband images keep the adaptive stretch.",
                    "Background contrast slider to darken the sky between the nebulae.",
                ]),
                ("LRGB combination", [
                    "The preview updates live while you change the settings.",
                    "Chroma blur strength works as expected again.",
                ]),
                ("Processing (step 11)", [
                    "New tool: Green Cast Removal (SCNR), with a live preview.",
                    "Local Contrast & Texture: new Large scale setting that shapes large, faint dark nebulae.",
                    "Vector Color Grading: linked vectors. Picking a colour links the vectors that carry the colours around the spot (for example Blue and Magenta in a dark nebula); they act as one colour band with one set of sliders, one Spread, an automatic limit to the picked colour's family (so other colours such as orange gas stay untouched) and an optional saturation match. Link or unlink by hand with the chain button; the vector scope shows the band, its spread and its limits.",
                    "Vector Color Grading: Spread, Brightness and Contrast per colour.",
                    "Vector Color Grading: Tone protection (Shadows and Highlights) keeps Brightness and Contrast from crushing to black or burning to white, and Show clipping (C) marks the pixels that would.",
                    "Vector Color Grading: the vector scope floats over the preview; drag it by its bar and resize it by its corners.",
                    "Selection tools for Curves, Vector Color Grading and Local Contrast & Texture: rectangle, ellipse, custom outline (closes itself with a smooth curve) and Magic Fill (click or drag across areas of similar colour, with a tolerance), with feather, invert and an Outside dimmer while you work.",
                    "A selection combines with each tool's own masks: Range Limiting and Colour Range in Curves, the picked colour or automatic mask in Vector Color Grading, and Shadow Authority and Large scale in Local Contrast & Texture. Show mask (M) shows the combined result.",
                    "Drag the tools by their ≡ handle to put them in the order you like; the order is remembered.",
                    "More info buttons, among them Green Cast Removal, Large scale and Shadow Authority (and how the two relate).",
                ]),
                ("Match Reference", [
                    "Works with broadband colour images too (no NarrowbandNormalization there).",
                    "Gets much closer in colour and contrast: tone and colour curves fitted to the reference's distribution, green cast removal candidates, and a score that compares the spread of brightness and colour strength, not only the average colour.",
                    "Darker, better-defined dark nebulae: lanes darkened by a curve no longer count as lost detail, and lanes that are too light, too soft or too colourful are noticed.",
                    "Noise is judged against the reference's own grain, and the saturation limit follows the reference instead of a fixed value.",
                    "Final steps for large-scale contrast and neutral dark lanes.",
                    "Reference sets per object, with Clear reference set.",
                    "The log lists every palette and correction step it tried, with its score and why it was kept or rejected.",
                ]),
                ("Preview and interface", [
                    "Display switches to None on its own from the Stretch step on, where the images are no longer linear.",
                    "Live stretch falls back to the Noise reduction images when the Stretch step has not run yet; the space bar turns it on and off.",
                    "The help next to the preview follows the step and tool you are working on.",
                    "Scrollbars float over the image, so zooming in from Fit no longer makes the image jump; the image stays centred and the background no longer turns grey.",
                    "Menus show short names when closed, and text is no longer cut off in the settings, the file rows, the preview toolbar and the colour picker.",
                    "Log messages are also written to the terminal (and to run-log.txt when Nebulist is started from the build command).",
                ]),
                ("Building from source", [
                    "bash build.sh --dev: the fastest rebuild for testing on your own Mac.",
                ]),
            ]),
        ChangeRelease(
            version: "1.0.0", date: "December 2026",
            summary: "First release.",
            groups: []),
    ]
}

struct ChangelogView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                ForEach(Changelog.releases) { r in
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(LS("Version {0}", r.version)).font(.title3.weight(.semibold))
                            Text(r.date).foregroundStyle(.secondary)
                            if r.version == Credits.shortVersion {
                                Text(LS("this version"))
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.2)))
                            }
                        }
                        Text(LS(r.summary)).font(.callout).fixedSize(horizontal: false, vertical: true)
                        ForEach(r.groups, id: \.title) { g in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(LS(g.title).uppercased()).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                ForEach(g.items, id: \.self) { item in
                                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                                        Text("•").foregroundStyle(.secondary)
                                        Text(LS(item)).font(.callout).fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                        }
                    }
                    .textSelection(.enabled)
                    if r.id != Changelog.releases.last?.id { Divider() }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
    }
}
