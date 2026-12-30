# Small-tile scaling: measurement report (#37)

**Today:** a paused, native-size preview frame is drawn from a mip chain when its tile is under half scale; every other picture uses linear sampling (see "Implementation"). The measurement below was made before that and is the basis for it. Linear sampling is visibly unstable below half scale, and both candidate reductions fix most of it, but the cases where it matters are the minority, the native export never minifies at all, and the candidate cannot be verified in the app from this environment. The design for the one cheap variant worth building, which was then built, is at the end.

## What was measured

`script/measure_minification.sh` (about 20 s, needs a Metal device, no footage) builds `script/minification_harness`, which renders synthetic patterns from a 1280x960 source into six-camera tiles with **the product's own shader file** (`Tescam/MetalShaders.metal`), a linear clamp-to-edge sampler and the same fullscreen quad per tile viewport, on an Apple M3 Pro, macOS 27. It reproduces the pipeline state of `MetalRenderer` and `MetalExportCompositor`; it does not drive `MetalRenderer` itself, so everything below is the sampling filter, not the app's draw loop.

Methods:

- **linear**: what both renderers did when this was measured, and still do except for small paused tiles in the preview. One pass, no mip chain.
- **mips**: copy the frame into a mip-mapped texture and `generateMipmaps` each frame, then one trilinear pass (1 blit + 1 render pass).
- **staged**: 2x2 box halving passes (bilinear sample at the texel corner) while the next step stays at least as large as the tile, then the usual linear pass. One extra pass per halving.
- **area**: exact coverage-weighted box average of the same source on the CPU. It is the reference for error, not a candidate.

Patterns, all 1 px features, moving 1 source px per frame for 48 frames unless noted: `lines3` (1 px black line every 3 px), `grid8` (1 px grid every 8 px, moving diagonally), `line1` (one isolated 1 px line), `ticks` (1 px x 16 px lane-marker ticks every 40 px). `lines2` and `lines5` are in the harness output and tell the same story. Metrics: RMSE against the area reference (levels, 0-255); *shimmer* = mean absolute frame-to-frame change of that error (what the eye sees as crawling, excess over what the true picture changes); *contrast* of an isolated mark = 255 minus its darkest output value, over all frames, with the area reference in brackets. The harness also records a static pattern rendered at 24 consecutive tile widths (a paused frame while the window is dragged), GPU time (median of 150 command buffers, six tiles) and extra GPU memory.

No sharpening anywhere. None of the methods invents detail; "area" is the ceiling for what a reduction can keep.

## Where minification happens

- **Native export: only at the encoder limit.** Cells are sized from the largest readable source in the selection (`CameraLayoutPlan`, `TimelineFrameLayout`), so a source is drawn at scale 1 or larger; `ExportTileScaleTests` pins it for mixed 640x480 to 2896x1876 sets. The exception is an H.265 or H.264 canvas with a side above 8192 pixels, which is scaled down as a whole: six cells of 2896x1876 are drawn at 0.94, where linear sampling is stable (0.75 and 0.5 rows below). The Metal export compositor therefore needs no reduction filter and none was tried. (The CLI downscales with Lanczos, which is an area-aware filter.)
- **Preview: yes, by the size of the tile.** While scrubbing the image generator already reduces to the tile (`PreviewDecodeSize`). At rest the frame is native size and the GPU does the reduction. When this was measured, that was also true during playback; the playback reader now delivers frames reduced to the tile (see "Playback frames" at the end). Tile scale = tile pixels / source pixels. From the assumed layouts (arithmetic, not measured on devices): Mac Retina window about 0.8; iPad landscape about 0.7; iPad portrait or a 1080p external display about 0.45 to 0.55; iPhone six-up in portrait 0.35 to 0.5; split-view and small windows 0.15 to 0.3. Most users sit at or above 0.5, where all three methods are identical or within noise (0.75 and 0.5 rows below).

## Results: moving patterns

| Tile scale | Pattern | Method | RMSE | Shimmer | 1 px mark contrast (area reference) |
| --- | --- | --- | --- | --- | --- |
| 0.75 (960x720) | lines3 | linear | 13.8 | 18.56 |  |
| 0.75 (960x720) | lines3 | mips | 25.2 | 33.65 |  |
| 0.75 (960x720) | lines3 | staged | 13.8 | 18.56 |  |
| 0.75 (960x720) | grid8 | linear | 11.2 | 10.97 |  |
| 0.75 (960x720) | grid8 | mips | 17.2 | 18.65 |  |
| 0.75 (960x720) | grid8 | staged | 11.2 | 10.97 |  |
| 0.75 (960x720) | line1 | linear | 0.7 | 0.04 | 127–212 [128–191] |
| 0.75 (960x720) | line1 | mips | 1.0 | 0.08 | 101–168 [128–191] |
| 0.75 (960x720) | line1 | staged | 0.7 | 0.04 | 127–212 [128–191] |
| 0.75 (960x720) | ticks | linear | 2.7 | 0.70 | 127–212 [128–191] |
| 0.75 (960x720) | ticks | mips | 4.3 | 1.30 | 101–177 [128–191] |
| 0.75 (960x720) | ticks | staged | 2.7 | 0.70 | 127–212 [128–191] |
| 0.50 (640x480) | lines3 | linear | 0.4 | 0.33 |  |
| 0.50 (640x480) | lines3 | mips | 0.4 | 0.33 |  |
| 0.50 (640x480) | lines3 | staged | 0.4 | 0.33 |  |
| 0.50 (640x480) | grid8 | linear | 0.3 | 0.14 |  |
| 0.50 (640x480) | grid8 | mips | 0.3 | 0.14 |  |
| 0.50 (640x480) | grid8 | staged | 0.3 | 0.14 |  |
| 0.50 (640x480) | line1 | linear | 0.0 | 0.00 | 127–127 [128–128] |
| 0.50 (640x480) | line1 | mips | 0.0 | 0.00 | 127–127 [128–128] |
| 0.50 (640x480) | line1 | staged | 0.0 | 0.00 | 127–127 [128–128] |
| 0.50 (640x480) | ticks | linear | 0.1 | 0.01 | 127–127 [128–128] |
| 0.50 (640x480) | ticks | mips | 0.1 | 0.01 | 127–127 [128–128] |
| 0.50 (640x480) | ticks | staged | 0.1 | 0.01 | 127–127 [128–128] |
| 0.35 (448x336) | lines3 | linear | 80.4 | 118.07 |  |
| 0.35 (448x336) | lines3 | mips | 23.9 | 36.06 |  |
| 0.35 (448x336) | lines3 | staged | 40.6 | 61.94 |  |
| 0.35 (448x336) | grid8 | linear | 60.2 | 77.56 |  |
| 0.35 (448x336) | grid8 | mips | 26.4 | 25.37 |  |
| 0.35 (448x336) | grid8 | staged | 26.3 | 32.92 |  |
| 0.35 (448x336) | line1 | linear | 3.8 | 0.32 | 0–237 [51–89] |
| 0.35 (448x336) | line1 | mips | 1.7 | 0.13 | 41–81 [51–89] |
| 0.35 (448x336) | line1 | staged | 1.6 | 0.14 | 45–118 [51–89] |
| 0.35 (448x336) | ticks | linear | 15.0 | 5.21 | 0–237 [51–89] |
| 0.35 (448x336) | ticks | mips | 6.4 | 2.08 | 41–81 [51–89] |
| 0.35 (448x336) | ticks | staged | 6.4 | 2.34 | 45–118 [51–89] |
| 0.25 (320x240) | lines3 | linear | 89.9 | 127.16 |  |
| 0.25 (320x240) | lines3 | mips | 0.4 | 0.50 |  |
| 0.25 (320x240) | lines3 | staged | 0.4 | 0.50 |  |
| 0.25 (320x240) | grid8 | linear | 66.0 | 68.68 |  |
| 0.25 (320x240) | grid8 | mips | 0.3 | 0.07 |  |
| 0.25 (320x240) | grid8 | staged | 0.3 | 0.07 |  |
| 0.25 (320x240) | line1 | linear | 3.5 | 0.30 | 0–127 [64–64] |
| 0.25 (320x240) | line1 | mips | 0.0 | 0.00 | 64–64 [64–64] |
| 0.25 (320x240) | line1 | staged | 0.0 | 0.00 | 64–64 [64–64] |
| 0.25 (320x240) | ticks | linear | 14.2 | 4.74 | 0–127 [64–64] |
| 0.25 (320x240) | ticks | mips | 0.1 | 0.01 | 64–64 [64–64] |
| 0.25 (320x240) | ticks | staged | 0.1 | 0.01 | 64–64 [64–64] |
| 0.15 (192x144) | lines3 | linear | 72.2 | 108.27 |  |
| 0.15 (192x144) | lines3 | mips | 13.1 | 20.52 |  |
| 0.15 (192x144) | lines3 | staged | 21.9 | 26.17 |  |
| 0.15 (192x144) | grid8 | linear | 79.7 | 79.26 |  |
| 0.15 (192x144) | grid8 | mips | 13.5 | 13.02 |  |
| 0.15 (192x144) | grid8 | staged | 22.7 | 17.54 |  |
| 0.15 (192x144) | line1 | linear | 5.0 | 0.35 | 0–212 [26–38] |
| 0.15 (192x144) | line1 | mips | 1.3 | 0.08 | 18–35 [26–38] |
| 0.15 (192x144) | line1 | staged | 1.4 | 0.09 | 21–64 [26–38] |
| 0.15 (192x144) | ticks | linear | 20.1 | 5.65 | 0–212 [26–38] |
| 0.15 (192x144) | ticks | mips | 4.6 | 1.28 | 18–35 [26–38] |
| 0.15 (192x144) | ticks | staged | 5.4 | 1.47 | 21–64 [26–38] |

At 0.75 and 0.5 linear and staged are identical (zero or one extra pass) and mips is slightly *worse* than linear at 0.75 (it blurs: RMSE 25 against 14 on `lines3`). At exactly 0.5 and 0.25 the ratios are powers of two, where bilinear already averages whole texels, which is why 0.25 looks fine for `lines2` under every method and bad for `lines3` and `grid8` under linear. The failure is in the non-dyadic ratios.

## Results: static pattern while the tile is resized

| Tile scale | Pattern | Method | RMSE mean–max over 24 sizes | Static 1 px line contrast over sizes (area reference) |
| --- | --- | --- | --- | --- |
| 0.35 (448+) | lines3 | linear | 78.6–80.6 |  |
| 0.35 (448+) | lines3 | mips | 26.2–27.6 |  |
| 0.35 (448+) | lines3 | staged | 41.1–41.2 |  |
| 0.35 (448+) | grid8 | linear | 59.2–62.2 |  |
| 0.35 (448+) | grid8 | mips | 31.2–31.5 |  |
| 0.35 (448+) | grid8 | staged | 26.7–27.0 |  |
| 0.35 (448+) | line1 | linear | 3.2–7.4 | 0–246 [48–94] |
| 0.35 (448+) | line1 | mips | 1.7–3.4 | 41–91 [48–94] |
| 0.35 (448+) | line1 | staged | 1.4–3.0 | 41–126 [48–94] |
| 0.25 (320+) | lines3 | linear | 102.1–104.0 |  |
| 0.25 (320+) | lines3 | mips | 27.1–29.0 |  |
| 0.25 (320+) | lines3 | staged | 49.1–51.9 |  |
| 0.25 (320+) | grid8 | linear | 71.2–74.2 |  |
| 0.25 (320+) | grid8 | mips | 32.5–34.3 |  |
| 0.25 (320+) | grid8 | staged | 30.3–32.4 |  |
| 0.25 (320+) | line1 | linear | 3.8–8.9 | 0–230 [34–68] |
| 0.25 (320+) | line1 | mips | 1.8–3.6 | 34–64 [34–68] |
| 0.25 (320+) | line1 | staged | 1.7–3.3 | 10–126 [34–68] |
| 0.15 (192+) | lines3 | linear | 80.4–92.3 |  |
| 0.15 (192+) | lines3 | mips | 12.4–14.3 |  |
| 0.15 (192+) | lines3 | staged | 21.6–23.4 |  |
| 0.15 (192+) | grid8 | linear | 80.3–97.6 |  |
| 0.15 (192+) | grid8 | mips | 17.7–20.0 |  |
| 0.15 (192+) | grid8 | staged | 24.9–27.1 |  |
| 0.15 (192+) | line1 | linear | 4.0–13.4 | 0–230 [24–43] |
| 0.15 (192+) | line1 | mips | 1.5–3.2 | 18–39 [24–43] |
| 0.15 (192+) | line1 | staged | 1.3–3.4 | 17–63 [24–43] |

## Cost

| Tile scale | Method | Passes per camera | GPU ms per six-camera frame (median) | Extra GPU memory |
| --- | --- | --- | --- | --- |
| 0.75 (960x720) | linear | 1 | 0.334 | 0.0 MiB |
| 0.75 (960x720) | mips | 2 | 0.509 | 37.5 MiB |
| 0.75 (960x720) | staged | 1 | 0.299 | 0.0 MiB |
| 0.50 (640x480) | linear | 1 | 0.256 | 0.0 MiB |
| 0.50 (640x480) | mips | 2 | 0.450 | 37.5 MiB |
| 0.50 (640x480) | staged | 2 | 0.461 | 1.2 MiB |
| 0.35 (448x336) | linear | 1 | 0.292 | 0.0 MiB |
| 0.35 (448x336) | mips | 2 | 0.542 | 37.5 MiB |
| 0.35 (448x336) | staged | 2 | 0.434 | 1.2 MiB |
| 0.25 (320x240) | linear | 1 | 0.274 | 0.0 MiB |
| 0.25 (320x240) | mips | 2 | 0.411 | 37.5 MiB |
| 0.25 (320x240) | staged | 3 | 0.519 | 1.5 MiB |
| 0.15 (192x144) | linear | 1 | 0.170 | 0.0 MiB |
| 0.15 (192x144) | mips | 2 | 0.401 | 37.5 MiB |
| 0.15 (192x144) | staged | 3 | 0.533 | 1.5 MiB |

Mips costs a second copy of every frame plus its chain (6.25 MiB per 1280x960 camera) and about 0.45 ms of GPU time for six tiles. Staged costs 1.2 to 1.5 MiB of scratch shared by all cameras and 0.1 to 0.2 ms. For scale: a 30 fps frame is 33 ms.

## Reading

1. Linear sampling does what the issue suspected below half scale. A 1 px mark swings between invisible (contrast 0) and 93 % strength (237) as it moves across a 0.35 tile, where the true value is 51 to 89, and a still frame loses the same line at some window sizes. Fine textures shimmer: shimmer 118 (linear) against 36 (mips) on `lines3` at 0.35.
2. Mips fixes most of it everywhere below 0.5: the isolated mark stays within about 10 levels of the reference range (0.35: 41 to 81 against 51 to 89; 0.25: exactly 64; 0.15: 18 to 35 against 26 to 38) and RMSE falls from 2 times (isolated marks) to 5 or more times (fine lines and grids). Staged is good at the power-of-two scale (0.25: mark contrast exactly 64, RMSE 0.4) but only partly effective elsewhere, because its last pass is still a bilinear step at a scale between 0.5 and 1 (0.35: mark contrast 45 to 118, `lines3` RMSE 41 against 24 for mips).
3. Above 0.5 neither candidate improves anything and mips hurts.
4. Not measured: real footage (none may be used), perceived quality on a display, power, and the draw loop in the app. The patterns are worst cases of 1 px features; road footage has softer detail.

## First decision (superseded by "Implementation")

At first no change shipped. The benefit is real but confined to tiles under half scale, the preview pays for it on every frame in the playback case, and the app cannot be run here to check the draw loop, the cache or the result on screen.

If the lead wants it, the cheapest variant with the clearest payoff is **mips for the paused, native-size frame only, and only when the tile scale is below 0.5** (the paused inspection case the issue prioritises):

- Build the mip chain once per paused frame, not per frame of playback: one blit and no extra pass at draw time, about 0.08 ms GPU per camera once, about 6.25 MiB per camera while paused. Playback keeps the single-pass linear route.
- A trilinear sampler with `mipFilter = .linear` is harmless for textures without mips (level 0 only), so the sampler can be the same for both routes.
- The mip texture depends only on the frame's identity (file, sample, epoch), not on the tile, so a resize needs no invalidation of it; the per-draw viewport already comes from the drawable size on each draw. It must be dropped with the frame on a seek, a source switch, a profile change and a source with different dimensions. Image boundaries are unaffected (clamp to edge, same quad, same viewport).
- It leaves `framebufferOnly = false` and the per-draw viewport maths alone; neither was measured to matter here.

## Implementation (lead decision: paused mips under half scale)

`MetalRenderer` now builds a mip chain once per paused, native-size preview frame and samples it trilinearly, but only for a tile whose aspect-fit scale (tile pixels over source pixels) is below 0.5. Everything else is unchanged: playback, scrubbing, reduced-size scrub images, tiles at or above 0.5 and the export compositor (which never minifies) keep the single linear pass. No sharpening.

- **Pure policy** (`SmallTileMips`, `PausedMipLedger`, tests in `SmallTileMipTests`): when mips apply, the byte limit, and the bookkeeping of which frame each camera's chain was built from.
- **Draw time:** one blit encoder at the front of the draw's own command buffer (copy level 0, `generateMipmaps`), no extra render pass. The sampler for those tiles has `mipFilter = .linear`; the linear sampler is used for the rest.
- **Invalidation:** a chain is valid only for the same source texture, size, sample index and sample time. A new frame, seek, source switch or profile/source size change therefore rebuilds. A window resize, grid/focus change that keeps the tile under half needs no rebuild (the chain does not depend on the tile); growing a tile to half or more, starting playback, or a camera leaving the layout drops its chain at once; hiding the view, exporting, going to the background or a memory warning drops all of them without waiting for a draw. Only a successful GPU completion makes the chain reusable. A draw that arrives sooner, or after an unsubmitted or failed build, encodes the copy again. A late completion cannot change a newer build. A paused view asks for that draw itself, up to eight times with growing pauses, about four seconds in all (`DrawRetries`); the next refresh starts afresh. Viewports are still computed from the drawable on each draw, so image boundaries, aspect fit and camera order are untouched.
- **Memory:** one chain per camera (4/3 of a frame: 6.25 MiB at 1280x960), reused in place while the size stays the same, held only while paused under 0.5, and never more than 192 MiB in total; a camera that would exceed it keeps the linear route.
- **Left alone on purpose:** `framebufferOnly = false` and the per-draw viewport arithmetic (neither was measured to matter).

### Before and after (harness, Apple M3 Pro, six 1280x960 sources, GPU time median of 150)

| Tile scale | Before: linear (every frame) | After, paused first draw (build + trilinear pass) | After, paused redraw (chain kept) | Chain memory, six cameras |
| --- | --- | --- | --- | --- |
| 0.35 (448x336) | 0.329 ms, 1 pass | 0.494 ms, blit + 1 pass | 0.143 ms, 1 pass | 37.5 MiB |
| 0.25 (320x240) | 0.347 ms, 1 pass | 0.509 ms, blit + 1 pass | 0.131 ms, 1 pass | 37.5 MiB |
| 0.15 (192x144) | 0.193 ms, 1 pass | 0.489 ms, blit + 1 pass | 0.117 ms, 1 pass | 37.5 MiB |

Image stability is the `mips` rows of the tables above (same shader, same trilinear sampler, same chain): at 0.35 the isolated 1 px mark moves from 0..237 to 41..81 (reference 51..89) and `lines3` shimmer from 118 to 36; at 0.25 `lines3` RMSE from 90 to 0.4; a static line no longer disappears while the window is resized. Playback cost is unchanged (the linear path). Paused cost is a one-off 0.15 ms and every later redraw is cheaper than before, because the trilinear read comes from a smaller level. Not verifiable here: the draw loop on screen (needs the running app and a display), real footage, and the memory of a live six-camera session; the numbers are from the harness, which reproduces the pipeline state rather than driving `MetalRenderer`.

## Playback frames

The playback reader asks for frames that cover the tile, not for native size: the bound is the tile in drawable pixels rounded up to steps of 64 (`PreviewDecodeSize.playbackBound`), the frame keeps the shape of the picture and is never larger than the source (`PreviewOrientation.reducedSize`). A reader is started again only when its tile has grown by more than a quarter, for example when a camera is expanded; the last picture stays up meanwhile. At rest the same sample is decoded again at native size, so still inspection and the mip chain above are unchanged. When playback runs faster than the view can draw, only the newest frame at or before the clock becomes a texture.

By arithmetic, a 1280x960 camera in a 360-pixel-wide tile needs 384x288 pixels a frame instead of 1280x960, about one eleventh. Not measured: the time and power this saves on a device, and the image quality of AVFoundation's own scaler against the tables above.

## Memory while the preview is not drawn

Hiding the view closes the playback readers and drops the cached pictures, the image generators and the mip chains; only the picture each camera has on screen is kept, so that the view does not come back black. An export and the background (iPhone and iPad) drop those as well. A memory warning drops everything that is not on screen; during playback the readers stay. The next draw decodes what it needs again.
