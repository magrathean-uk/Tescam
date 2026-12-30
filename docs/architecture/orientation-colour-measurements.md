# Orientation, pixel aspect and colour: measurements (#36)

Synthetic clips only. Reproduce everything below with:

```sh
TESCAM_PRODUCTS=<DerivedData>/Build/Products/Debug script/measure_export.sh /tmp/harness/export_harness
python3 script/measure_orientation.py <new folder outside Git> --harness /tmp/harness/export_harness
```

`measure_export.sh` removes its earlier program first and stops if the build fails. The program refuses an occupied movie name. The report repeats the request and checks that the earlier movie and the generated input clips keep their original bytes.

`measure_orientation.py` counts the native frames drawn with Metal and on the CPU and stops if the wrong path ran. It checks the whole canvas against 1440x540 for CLI marks, 480x360 for CLI patches and the plan for native exports. It reports `BAD` and returns 1 for an unexpected size, a missing mark, a mark more than 4 px off or a difference from the policy above 1 in luma, 2 in grey or 4 in colour. An FFmpeg other than 9.1 can fail the colour limits (see "Not measured").


`script/make_orientation_samples.py` writes the clips. Every `marks-*` clip *shows* the same 480x270 picture once its metadata is applied once: grey field, red 60x40 top left, green 20x20 top right, blue 30x20 bottom left, white 40x10 bottom right. The stored pixels are the inverse transform, so a reader that ignores the metadata shows a turned, mirrored or squeezed picture. Variants: upright, rot90, rot180, rot270, mirror, rot90+mirror, anamorphic (stored 240x270, sample aspect 2:1), and two portrait ones (shown 270x480). `patch-*` clips hold nine grey bands (0, 16, 32, 64, 128, 192, 219, 235, 255) and nine colour patches, made as limited BT.709, limited BT.601, full-range BT.709 and untagged. `script/orientation_measure.py` decodes frames with FFmpeg and finds each mark's bounding box inside the fitted picture rectangle of its cell. The native exporter is driven by `script/export_harness` (the real `NativeExportController`, Metal and forced-CPU composite). Mac with an Apple M3 Pro, FFmpeg 9.1, macOS 27. Each path is measured on its own.

## Orientation and size

Six cameras per export: front rot90, back rot180, left mirror, right rot90+mirror, left_pillar anamorphic, right_pillar rot270. Expected: all marks in the right corners of a 480x270 picture in 480x270 cells (canvas 1440x540).

| Path | Before | After |
| --- | --- | --- |
| Seek image (`AVAssetImageGenerator`) | upright (#36 preview half) | unchanged |
| Playback reader | stored orientation, stored size (320x180 for a 180x320 clip) | upright, presentation size, square pixels: 480x270 (portrait clips 270x480) for all nine variants |
| Native export, Metal | 5 of 6 cells wrong: no mark in a correct place, pictures turned, mirrored or squeezed | 6 of 6 cells correct: marks at 60x40, 20x20, 30x20, 40x10 (within 2 px) |
| Native export, CPU | identical to Metal: 5 of 6 wrong | 6 of 6 correct, identical to Metal |
| Native, portrait and landscape mixed (cells 480x480) | portrait clips wrong | 270x480 pictures centred, pillar boxes black, marks at the right corners |
| CLI | pictures upright (FFmpeg autorotates) but cells sized from the *stored* 270x480: canvas 1440x960 with letterboxed 480x270 pictures; anamorphic clip squeezed to half width | cells sized from the displayed size: canvas 1440x540, all six pictures correct, anamorphic widened |

Native mixed-orientation export, defect before the fix: the Metal and CPU decoders both used `AVAssetReaderTrackOutput`, which returns stored pixels and ignores the track transform, while planning (`naturalSizes`) already used the transformed size. So cells were planned for the upright picture and filled with an unrotated one.

## Colour

Policy and conversions are in [the domain contract](domain-contract.md#orientation-pixel-aspect-and-colour). Greys cannot show a matrix error (U and V stay neutral), so every patch clip also carries nine saturated and skin-tone colours. Values are read back from the exported movie; "RGB max err" is the largest channel difference to the RGB the clip was made from after decoding the output with its own tags.

| Output | Luma Y of grey 0 / 16 / 32 / 64 / 128 / 192 / 219 / 235 / 255 | Neutral chroma (U,V of white) | grey RGB max err | colour RGB max err |
| --- | --- | --- | --- | --- |
| Policy: limited-range BT.709 | 16 / 30 / 43 / 71 / 126 / 181 / 204 / 218 / 235 | 128, 128 | | |
| CLI HEVC 4:2:0 | 16 / 30 / 43 / 71 / 126 / 181 / 204 / 218 / 235 | 128, 128 | 1 | 2 to 3 |
| Native HEVC 4:2:0, Metal | identical to policy | 128, 128 | 1 | 2 to 3 |
| Native HEVC 4:2:0, CPU | identical to Metal (bit for bit on these patches) | 128, 128 | 1 | 2 to 3 |
| Native ProRes 422 HQ, Metal and CPU (no longer offered) | 16 / 30 / 43 / 71 / 126 / 182 / 205 / 219 / 236 | 129, 128 | 2 | 4 |

For each of the four source types (BT.709 limited, BT.601 limited, BT.709 full range, untagged) the result is the same in every row: black is Y=16, white is Y=235 (not 0 and 255), the middle grey 128 sits at Y=126.

Tags on the output: native HEVC and ProRes carry primaries, transfer and matrix BT.709 (`color_range=tv`). The CLI output had matrix and range only (`color_transfer` and `color_primaries` unknown). Now all four.

### The CLI colour defect that was found

With every camera present the CLI output was BT.709. With a camera missing (a black `color` placeholder input) FFmpeg 9.1's link negotiation made the output untagged BT.601 values instead: red 255,0,0 in the source decoded as 255,24,0 under the output's own tags, for every camera in the movie. The colour of a movie therefore depended on whether a camera happened to be missing. The CLI now converts each camera and each placeholder explicitly to limited BT.709 before the tiles meet and labels the frames: same patches, missing cameras present, max error 3.

## Not measured

The native H.264 output: `measure_orientation.py` measures it in the place that ProRes had, but no figures are recorded yet. Also HDR, BT.2020, HLG/PQ sources; interlaced or 4:2:2/10-bit sources; clean-aperture cropping; the preview's pixel-aspect behaviour on screen (only the reader output size and corners, above); behaviour of untagged SD-sized clips in AVFoundation (the 160x180 patch clip was treated as BT.709, like the CLI); an FFmpeg other than 9.1 (the explicit conversion does not depend on link negotiation, but the untagged-as-BT.709 behaviour of `scale` was observed on 9.1 only; 6.1 takes BT.601 there, so the CLI now labels untagged clips BT.709 before the conversion); captions and optional overlays on rotated clips (they draw on the canvas and take the cell rectangle, which now matches the picture; no pixels were measured).
