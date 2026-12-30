# Engraved telemetry panel: sizing, rows and drawing cost (#31)

Engraving stays optional (`Engrave telemetry`, off by default). With it off `drawOverlay` returns before drawing, so the full camera composition is untouched; `drawingChangesOnlyPixelsInsideThePanel` pins that nothing outside the panel changes when it is on.

## What changed

- **Size from the canvas and an intended viewing.** `IntendedViewing.phoneLandscape` is a phone in landscape with the movie full screen, 852 pt wide, with 10 pt body text. Body size in canvas pixels = 10 x canvas width / 852, so the same engraving is 10 pt on a phone for a four-camera canvas (2896 px wide: 34 px text) and a six-camera one (4344 px: 51 px). The old fixed 16 px was 4.7 pt on that phone for the four-camera canvas and 3.1 pt for six. A small canvas keeps a 12 px floor. A phone held in portrait shows a six-camera movie about 390 pt wide; no panel that leaves the cameras visible is legible there, so it is not the target.
- **Only the space the rows need.** Width is the widest measured row plus padding (the old panel was always `min(680, 0.42 x canvas)`), capped at 45 % of the canvas width and 36 % of its height; text shrinks (not below the floor) before it would pass the cap, and anything still too wide is truncated with an ellipsis, never clipped mid-glyph. Rows are never dropped: on a canvas so small that the text is at its floor, the panel may be taller than 36 % (122 px for six rows, 68 % of a 320x180 canvas). Margin, padding and row spacing scale with the text.
- **Same rows on both platforms, no icon gutter.** The Mac drew SF Symbols through AppKit and iOS drew nothing, leaving an empty 44 px column. Now no row has a symbol; every row starts with its own label (`Speed`, `Brake`, `Steer`, `GPS`, `Signal`, `Assist`) and the clock row is emphasised. This also removes AppKit drawing from the export's background queue. Core Text only, identical on macOS and iOS.
- **One layout for both render paths.** The GPU path (`MetalExportCompositor` then CPU overlay) and the CPU fallback both call `drawOverlay`, which calls the same `TelemetryPanelRenderer`. The panel is anchored top left, as before.
- **Placement indication.** `TelemetryPanelGeometry.indicativeBounds(canvas:rowCount:)` is the region the panel can take, with the same top-left corner as the drawn panel; the drawn panel always lies inside it (`indicatedPlacementContainsTheDrawnPanelAndSharesItsCorner`). Its height comes from the drawn layout itself, so it follows the text floor on small canvases too. The export controls show the visible part in the diagram and its size in pixels. If the picture is too short for the panel, the summary warns that the top rows can be cut off.
- **What the panel shows is a choice.** With engraving on, the export controls offer `Detailed` or `Minimal` rows and km/h or mph. The first unit follows the region of the device; both choices are kept for the next start.
- **Brighter text and panel** (panel alpha 0.58 to 0.68, text 0.70/0.78 to 0.90/0.97) so rows hold against a bright scene.

## Inspection (synthetic, `script/measure_overlay.sh render <new folder>`)

Four-camera (2896x1876) and six-camera (4344x1876) canvases of road-like blocks, bright (0.92) and dark (0.06), with detailed, long-value (stale caveat, 1234.5 mph, 9-digit GPS, 100 % pedal), missing-telemetry and minimal rows, written at full size and downscaled to 852 pt x 2 (a phone at 2x). Result: text is 10.0 pt at phone size in every case, no row is truncated or clipped, no gutter, and the panel took:

| Canvas | Detailed | Long values | Missing telemetry | Minimal |
| --- | --- | --- | --- | --- |
| 4 cameras | 23 % x 18 % | 39 % x 18 % | 34 % x 10 % | 18 % x 10 % |
| 6 cameras | 23 % x 28 % | 39 % x 28 % | 33 % x 16 % | 18 % x 16 % |

(width x height of the canvas, top left.) At 10 pt on a phone a six-row panel inevitably covers more than a quarter of the height of a six-camera movie; `Minimal`, beside the switch in the export controls, is the way to give less of the cameras away. Viewed images were read by eye here (bright and dark, full and phone size); no device was used.

## Drawing cost (`script/measure_overlay.sh cost`, Apple M3 Pro, 600 frames, rows changing as in a real export)

| Canvas | Old, text only (what iOS drew) | Old, with AppKit symbols (Mac) | New |
| --- | --- | --- | --- |
| 4 cameras | 0.35 ms | 1.25 ms | 0.59 ms |
| 6 cameras | 0.37 ms | 1.44 ms | 1.27 ms |

The new panel is bigger, so it fills and rasterises more pixels: on iOS drawing costs more than before (+0.24 ms and +0.9 ms per frame), on the Mac less (the symbol drawing is gone). All of it is small beside encoding a frame of this size.

**Caching.** Fonts are cached per size. Keeping laid-out lines for rows whose text did not change was measured and rejected: it removed 67 % of line builds but saved about 4 % of drawing time (0.58 against 0.60 ms at four cameras, 1.27 against 1.29 ms at six), because most rows change on nearly every frame. Font caching alone was not measured separately. Not measured: real exports end to end, power, a device.
