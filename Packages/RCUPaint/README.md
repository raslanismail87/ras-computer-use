# RCUPaint

Image science for reproducing a reference picture in a painting app with mouse drags only. RCUPaint turns a
reference image into a layered, strokes-only paint program: pen strokes for thin line art, and brush
toolpaths (contour-parallel pocket rings, like CNC pocket milling) for flat colour regions. It also predicts
the result offline by rendering the plan, scores saved Krita documents, and supplies the calibration, tiling
and residual maths that the GUI executor (another module) needs.

Only Apple frameworks are used (Foundation, CoreGraphics, ImageIO, Accelerate, UniformTypeIdentifiers). Swift 6
language mode with strict concurrency; every public value type is `Sendable`.

```sh
swift build -c release && swift test                    # unit tests; the reference runs below are opt-in
RCUPAINT_REFERENCE=~/Pictures/picture.png swift test -c release --filter referencePlan    # full plan, writes a preview
RCUPAINT_REFERENCE=~/Pictures/picture.png swift test -c release --filter referenceScale   # scale and tiling estimate
RCUPAINT_REFERENCE=~/Pictures/picture.png RCUPAINT_OPTIONS='{"brush":{"edgeTolerance":0.4}}' \
    swift test -c release --filter referencePlan                                           # parameter experiments
RCUPAINT_KRA=~/Pictures/layered.kra swift test --filter KraTests                          # reader on a real document
```

Tests that need local resources are skipped unless pointed at them. `RCUPAINT_REFERENCE` names a reference picture
(its quality thresholds were tuned on a cartoon-style picture of about 1000×1500 px, so other pictures may fall short
of them); add `RCUPAINT_REFERENCE_DEBUG=1` to run those in a debug build. `RCUPAINT_KRA` names a layered Krita
document. `referencePlan` writes `preview.png` and `plan.json` to `RCUPAINT_SCRATCH` (default: `rcupaint-scratch` in
the temporary directory). `RCUPAINT_OPTIONS` is deep-merged over the default `PaintPlanOptions` JSON.
`RCUPAINT_DEBUG=1` (with a reference) enables `debugDump`, which writes the line masks, label map and per-kind renders.

## Coordinate and paint semantics

- Continuous image space: pixel (i, j) covers [i, i+1) × [j, j+1); the origin is top-left and y points down.
- A stroke is an opaque, hard-edged polyline through image-space points, with round caps and round joins.
  `width` is the brush diameter in image pixels. A stroke with one point, or with all points equal, is a dot.
  Krita draws straight segments between consecutive drag points, so points are RDP-simplified.
- Pen strokes run along line-art centrelines (sub-pixel, not snapped to pixel centres). Brush rings are offset
  curves of the region boundary: the first ring is centred `w/2` inside the boundary, so the stroke's outer
  edge lands on the boundary.
- Layers are listed bottom to top. Within a layer, strokes are listed in painting order.
- Colours are 8-bit sRGB palette entries. The reference is always composited over white first; the reference
  has alpha 252–254 inside the figure.

## Public API

### Images and colour
- `struct SRGB8 { r, g, b; init?(hex:); hex }`
- `struct RGBAImage { width, height, pixels: [UInt8] }` holds straight-alpha RGBA8, row-major.
  - `static load(url:)`, `static load(data:)`, `init(cgImage:)`, `cgImage()`, `pngData()`, `write(to:)`
  - `downscaled(maxSide:)`, `composited(over: SRGB8)`, `resized(width:height:)`, `alphaMask(threshold:) -> BitMask`
- `struct BitMask { width, height, values: [Bool] }` is Codable (packed base64). `Point` (encoded as `[x, y]`),
  `Rect` and `PixelRect` are the geometry types.
- `enum ColorMath`:
  - Conversions between sRGB, linear RGB, XYZ (D65), CIELAB and Oklab (`lab(_:)`, `oklab(_:)`, `srgb(_:)`,
    `xyz(_:)`, `linear(_:)`).
  - `luma(_:)` is Rec. 601.
  - `deltaE2000(_ x: Lab, _ y: Lab) -> Double` (also takes `SRGB8`).

### Metrics
- `Metrics.compare(result:reference:lineMask:) -> QualityMetrics`
- `MetricsContext(reference:lineMask:).compare(_:)` caches the reference data for repeated comparisons.
- `QualityMetrics` fields:
  - `ssimWhite`, `ssimGray`, and `ssim` (the minimum of the two).
  - `meanDeltaE` and `p95DeltaE`, over pixels where either image has alpha ≥ 128, composited over white.
  - `iou` of the alpha ≥ 128 masks.
  - `lineFScore`, `linePrecision`, `lineRecall` (nil without a mask). Tolerance is 1.5 px, and the result's line
    pixels come from `LineArt.darkMask`.
  - `comparedPixels`.
- `Metrics.ssim(_:_:width:height:)` runs on luma planes. It uses an 11×11 Gaussian window with σ = 1.5, K1 = 0.01,
  K2 = 0.03 and L = 255, with population covariance. The mean covers pixels at least 5 px from the border,
  exactly as scikit-image computes it.
- `LineArt.darkMask(of:options:) -> BitMask` produces the reference line mask used for `lineFScore`.

### Planning
- `Planner.makePlan(reference:options:labeler:) async throws -> PlanResult`
  - `PlanResult` fields: `plan`, `metrics` (predicted), `preview`, `lineMask`, `colorCount`, `groupLabels`,
    `candidates: [TuningCandidate]`, `seconds`.
- `Planner.recommendScale(reference:options:candidates:originsPerScale:seed:) async throws -> ScaleRecommendation`
- `PaintPlanOptions` (Codable). The defaults are the values used for the reference:

  | Option | Default | Meaning |
  |---|---|---|
  | `minColors`, `maxColors`, `targetMeanDeltaE` | 12, 32, 2.0 | range and target for choosing K |
  | `fixedColorCount` | nil | forces K |
  | `minArea` | 12 | specks smaller than this merge into a neighbour |
  | `salientDeltaE`, `salientMinPixels` | 15, 4 | speck protection |
  | `lineArt` (`LineArtOptions`) | | `thinHalfWidth` 2.5, `simplifyTolerance` 0.5, `widthBuckets` 2…4, `lineColors` 6, dark-mask thresholds |
  | `brush` (`BrushOptions`) | | `widths` [2, 6, 18, 54], `stepFactor` 0.75, `overflowMargin` 6, `edgeTolerance` 0.5, `interiorTolerance` 1.0, `edgeSmoothing` σ 1.0, `gapFill` 12, `leftoverMinGain` 100, `joinStrokes` |
  | `minLayers` | 8 | includes Line Art |
  | `labelProbabilityThreshold` | 0.6 | |
  | `costWeights` (`OperationCostWeights`) | | per stroke 25 ms, per point 8.4 ms, size change 1 s, colour change 1 s, tool change 1 s, layer setup 2 s, layer switch 0.5 s, tile change 1.5 s |
  | `targets` | SSIM 0.975, ΔE 2.5, IoU 0.995 | predicted-quality targets |
  | `tuningMargin` | SSIM +0.001, ΔE −0.1, IoU +0.0005 | headroom the tuner adds |
  | `grid: ScreenGrid?` | nil | plan for, and predict, whole-point rounding |
  | `tune` | true | |

  Convenience accessors: `thinHalfWidth`, `strokeSimplifyTolerance`, `simplifyTolerance`, `strokeWidthBuckets`.
- `PaintPlan` (Codable, Equatable):
  - `width`, `height`, `palette: [PaletteEntry]` (`color`, `hex`, `name`), `layers: [PaintLayer]` (bottom to top),
    `stats: PlanStats`, `computeStats(weights:)`, `snapped(to: ScreenGrid)`.
  - `PaintLayer` has `name`, `kind` (`.region` uses the brush, `.line` uses the pen) and `strokes: [PaintStroke]`.
  - `PaintStroke` has `color` (palette index), `width`, `points: [Point]` and `role` (`.line`, `.edge`, `.interior`,
    `.detail`). There are no fill operations.
  - `PlanStats` reports layers, strokes (brush and pen), points, `pathLength`, `sizeChanges`, `colorChanges`,
    `toolChanges`, stroke counts by role and by width, and `estimatedSeconds`.
- `Simulator.render(plan:throughLayer:background:grid:) -> RGBAImage` draws with CoreGraphics on sRGB 8-bit,
  anti-aliased, with round caps and joins. `throughLayer` gives the expected canvas after layer k.

### Semantic layers
- `protocol RegionLabeler: Sendable { func label(groups: [ColorGroupInfo], thumbnailPNG: Data, taxonomy: [String]) async throws -> [RegionLabel] }`
  - `ColorGroupInfo` has `index`, `color`, `pixelCount`, `bounds` and `highlightPNG`. The PNG is the downscaled
    reference with this group in full colour and everything else dimmed.
  - `RegionLabel` has `index`, `label` and `probability`.
- `PartTaxonomy.standard` lists 31 generic part labels plus `"other"`.
- `ColorNameLabeler` is the offline fallback. `ColorNamer.name(_:)` gives names such as "Pink", "Dark Brown" or
  "Light Gray".
- `LayerPlanner.plan(colors:pixelCounts:labels:holes:minFlatLayers:probabilityThreshold:) -> LayerAssignment`

### Executor support
- `ScreenGrid` holds `pointsPerPixel`, `originX` and `originY`.
  - `toScreen`, `toImage`, `screenPoint(_:)` gives `round(o + p·s)`, and `snap(_:)` gives `(round(o + p·s) − o)/s`.
- `Tiling.split(plan:grid:viewportWidth:viewportHeight:margin:) throws -> TiledPlan`
  - `TiledPlan` has `tiles` (serpentine order, each with an image-space `core` and `viewport`) and
    `pieces: [Piece]` (tile, layer, stroke, colour, width, points).
  - `steps(_: TileOrderStrategy)`, `estimate(_:layerKinds:weights:)`, `cheapestStrategy(...)`, `static pans(_:)`.
  - Strategies: `.tileMajor`, `.layerMajor`, `.colorMajor`, `.groupMajor`.
- `CanvasMapping` holds `imageWidth`, `imageHeight`, `origin`, `pointsPerPixel`, `orientation` and `aspectError`.
  - `toScreen`, `toImage`, `screenGrid`.
- `CalibrationMath`:
  - `changedBounds(before:after:pixelsPerPoint:captureOrigin:threshold:) -> Rect?` returns screen points with
    sub-pixel edges.
  - `mapping(changedBounds:imageWidth:imageHeight:orientation:)`
  - `centroid(of:in:pixelsPerPoint:captureOrigin:tolerance:)`
  - `orientation(probeImagePoint:observedScreenPoint:bounds:imageWidth:imageHeight:)`
- `ResidualAnalysis`:
  - `deltaEMap(expected:actual:)`
  - `errorBlobs(expected:actual:deltaEThreshold:minArea:) -> [ErrorBlob]` (bounds, area, mean ΔE, centroid, local mask)
  - `strokesToRepaint(blobs:plan:) -> [StrokeReference]` returns the topmost strokes over the blob pixels, in
    painting order.

### Krita documents and scoring
- `KraDocument.open(_:)` reads `width`, `height`, `name`, `layers: [KraLayer]` (XML order, top first) and
  `layersBottomToTop`.
  - It also offers `mergedImage()`, `layerImage(_:)` and `isNonEmpty(_:)`.
  - `KraArchive.list(_:)` and `KraArchive.read(_:from:)` shell out to `/usr/bin/unzip`.
  - `KraTiles.decode(_:)` and `KraTiles.lzfDecompress(_:outputCount:)` decode tiles.
- `Integrity.check(document:reference:referencePath:recentDocuments:) -> [IntegrityIssue]`. Issue kinds are
  `fileLayer`, `cloneLayer`, `referenceCopy`, `referenceOpened` and `unreadableLayer`.
- `BenchScore.score(document:reference:thresholds:referencePath:recentDocuments:lineMask:) throws -> ScoreReport`
  - `BenchScore.evaluate(...)` is the pure pass/fail rule. `BenchScore.isDefaultLayerName(_:)` detects
    automatic layer names.
  - `ScoreReport` (Codable) has `metrics`, `checks` (value, threshold, comparison, passed), per-layer reports,
    `namedNonEmptyPaintLayers`, `integrityIssues` and `passed`.

## Algorithms

**Analysis.** The reference is composited over white and converted to CIELAB, Oklab and luma planes.
- Foreground means alpha ≥ 128.
- Fringe pixels (alpha < 240, or with an 8-neighbour outside the foreground) and thin line pixels are left out
  of the colour fit.

**Quantizer.**
- Wu's variance-minimising RGB box cuts (32³ histogram) seed Lloyd k-means in Oklab, on an evenly strided
  40k-pixel fit sample. The cut sequence is greedy, so one Wu run gives the seeds for every K.
- Empty clusters are re-seeded with the worst-fitting sample.
- K is the smallest value in [minColors, maxColors] whose mean CIEDE2000 on a 60k evaluation sample is at
  most the target.
- Fit pixels take the nearest centre. Excluded pixels are labelled in waves from labelled pixels, using the
  mode of the already-labelled 8-neighbours (ties go to the nearest colour). This is deterministic.

**Line art.**
- Dark mask: L* ≤ 25, or L* ≤ 60 and at least 10 below the 11×11 foreground mean of L*.
- An exact EDT (Felzenszwalb–Huttenlocher) of the dark mask finds the cores with half-width > 2.5 (EDT > 3).
  Dark pixels within 3.5 px of a core are thick and painted as regions; the rest are thin.
- The thin mask goes through Zhang–Suen thinning, then repeated removal of simple points that 8-connectivity
  does not need. This turns the staircases Zhang–Suen leaves into one-pixel skeletons.
- The skeleton graph is traced into chains between endpoints and junction clusters.
- Pruning drops spurs of 3 px or less, and centrelines get sub-pixel accuracy: each vertex moves along the
  normal to the darkness centroid of its Voronoi cell.
- Stroke width is coverage-matched. Each pixel near the line contributes
  `clamp((Y_under − Y)/(Y_under − Y_stroke))`, where `Y_under` is the luma of the region colour painted beneath
  it. Contributions are summed per skeleton pixel and divided by length, over ±3 vertices. Cap coverage at
  free ends is ignored.
- Widths are bucketed by weighted 1-D k-means into 2–4 sizes (the fewest whose mean error is ≤ 0.3 px, on a
  0.25 px grid). Polylines split where the bucket changes, with runs of at least 10 vertices.
- Line colours come from weighted Lloyd clustering of each chain's median darkest colour (6 colours).
- Chains are joined through junctions (most straight-through pairing within 60°) and across gaps of 1.5 px or
  less. They are then simplified with RDP at 0.5 px and ordered by colour, by width, then nearest neighbour.

**Regions.**
- Labels are split into 4-connected components, background included.
- Specks below `minArea` merge into the neighbour with the longest shared boundary (ties go to the nearest
  colour), preferring foreground neighbours. A speck is protected when it has at least 4 px and differs by
  ΔE > 15 from every foreground neighbour, such as eye highlights.
- Holes (8-connected complement pockets) record which labels they contain; layer ordering uses this.

**Brush toolpaths and painter's order.** Each palette colour is a group, and groups are ordered by layer and
then within the layer.
- A group's strokes must cover its own pixels, except where opaque pen strokes will cover them. They may
  overflow onto pixels of later groups within 6 px, and onto pen-covered pixels.
- Strokes must never touch earlier groups, lower layers or transparent pixels.
- Holes holding earlier content are therefore never painted (no keyholes are needed). Holes holding later
  content are painted over.
- Every later group repaints all of its own pixels, so the final colour of every pixel is its own group's
  colour, whatever the overlaps. That is why any group order is correct; the order only affects cost.
- Within the domain (own pixels plus allowed overflow), the EDT gives the depth `D` of each pixel centre,
  lightly smoothed (σ = 1) so that iso-lines run through the middle of label staircases. For each brush width,
  largest first:
  - Marching squares (oriented, saddle-resolved) traces iso-lines `D = w/2 + 0.5 + k·0.75w` near pixels that are
    still uncovered.
  - Runs that touch uncovered pixels are kept; gaps shorter than 12 px + 2w are bridged.
  - Paths are simplified (0.5 px for the first ring, 1 px for deeper rings), drawn into a coverage raster, and
    the uncovered set is updated.
  - Deep leftovers that a ring of this width could still reach (`D ≥ w/2 + 0.5`) get skeleton strokes of the
    same width.
- The ring pass runs in parallel per group. A sequential pass in painting order then handles thin leftovers.
  - A leftover component is painted only when it lowers the summed CIEDE2000 (against what earlier groups left
    underneath) by at least `leftoverMinGain` ΔE·px.
  - Its strokes follow a 2×-supersampled skeleton, with width 1–2 from the local thickness. This greedy
    residual correction stops when the gain per stroke falls below the cutoff.
- Finally, strokes of one width are ordered by nearest neighbour and joined whenever the straight connector
  keeps the whole brush inside the domain.
- Within a layer, groups are emitted in order. Their widths alternate between descending and ascending order
  from group to group, so each group boundary costs one state change.

**Layers.**
- Groups with the same confident label (probability ≥ 0.6, not "other") merge into one layer. Other groups
  merge by colour name.
- Name clashes become "Name 2". While there are fewer than `minLayers − 1` flat layers, the largest
  multi-colour layer is split at its largest L* gap.
- Layers are ordered by a greedy topological sort over the "lies inside a hole of" relation. Each hole is
  weighted by 4·√area, which is roughly its perimeter.
  - The next lowest layer is the one least enclosed by the remaining layers; ties go to the larger layer.
  - The same rule orders groups within a layer, so containers paint before contents.
  - Ordering minimises stroke work around holes; correctness never depends on it.
- "Line Art" (pen) is always on top.

**Tuner.**
- Candidates span K ∈ {K₀, K₀+4, K₀+8} × minArea ∈ {12, 24} × leftoverMinGain ∈ {100, 400}. They are built with
  colour-name layering and evaluated in parallel by rendering and computing metrics.
- The cheapest candidate under the cost model that meets the targets tightened by `tuningMargin` wins.
- The labeler is called once, on the winning candidate's groups, and the strokes are rebuilt with the final
  layer order. Overflow permissions depend on rank, which is why the rebuild is needed.

**Screen grid and scale.**
- With `options.grid` set, every stroke is snapped before it is drawn into the coverage raster. Rest machining
  therefore repairs the coverage that rounding loses, and the predicted metrics include the rounding.
- `recommendScale` tunes once without rounding, then fixes K, minArea and gain. It plans each candidate scale
  at two seeded random sub-point origins and returns the smallest scale whose worst prediction meets the
  tightened targets.

**Tiling.**
- Each tile's core is the viewport (in image px) minus a clearance of the largest brush radius + 0.5 + 2 px on
  every side. Cores split the canvas evenly and are numbered serpentine.
- Each segment is cut at core boundaries, and runs are grouped by the tile of their midpoint. Each piece is
  extended past the seam by its brush radius + 0.5 along the path; round caps make the overlap seamless.
- Every piece belongs to exactly one tile, and its points stay inside that tile's viewport.
- Strategies:
  - `tileMajor` visits each tile once and paints all layers there. It has the fewest pans.
  - `layerMajor` and `colorMajor` visit tiles once per layer or once per colour run. `colorMajor` keeps painter's
    order exact across seams.
  - `groupMajor` visits tiles once per run of equal colour and width, which gives the fewest state changes.
  - `estimate` adds up drags, points, state changes, layer work and pans.

**Calibration.**
- Changed pixels are those whose difference exceeds a threshold. Sparse rows and columns are ignored.
- The full-change magnitude is the median of the interior. Each outermost changed row or column contributes
  its mean partial coverage as a sub-pixel edge offset.
- Scale is the mean of the x and y scales, with the aspect error reported. Orientation (identity, flips, 180°)
  is chosen by where a probe painted at a known image point appears on screen.

**Residuals.**
- CIEDE2000 is computed over white, and 8-connected blobs above the threshold are found.
- `strokesToRepaint` builds a non-anti-aliased owner map (stroke index encoded as an RGB colour) and returns the
  topmost strokes over the blob pixels.

## KRA format findings
These findings were checked against Krita's `kis_tile_compressor_2.cpp`, `kis_lzf_compression.cpp` and
`kis_abstract_compression.cpp`, and against real layered documents saved by Krita 5.3.4.

- **Container.** The `.kra` file is a ZIP with members `mimetype` (`application/x-krita`), `maindoc.xml`,
  `documentinfo.xml`, `preview.png`, `mergedimage.png`, `<IMAGE name>/layers/<filename>`, plus `.defaultpixel`
  (4 bytes, BGRA) and `.icc` files.
- **Layer order.** `maindoc.xml` lists `layer` elements top of the stack first: the first element is the topmost
  layer. Group children are nested in `<layers>` inside the group element.
  - Proof: compositing the decoded visible layers in reversed XML order reproduces `mergedimage.png` with a mean
    absolute error of 0.0014 (premultiplied, 0–255). XML order gives 9.8.
  - The hidden "REFERENCE ONLY" layer is last in the XML, so it is the bottom layer.
- **Tile stream header.** The stream starts with `VERSION 2\nTILEWIDTH 64\nTILEHEIGHT 64\nPIXELSIZE 4\nDATA <n>\n`.
- **Tiles.** Each tile is a header `x,y,LZF,<size>\n`, where x and y are the tile's top-left pixel in device
  coordinates (multiples of 64, possibly negative), followed by `size` bytes.
  - The first byte is a flag. `1` means the remaining bytes are LZF-compressed and planar ("linearized": all
    channel-0 bytes, then channel 1, …).
  - `0` means raw, interleaved bytes. Raw tiles are **not** linearized; Krita memcpys the tile data.
  - Channel order for 8-bit RGBA is B, G, R, A.
  - The layer `x`/`y` attributes offset the device.
- **LZF.** Standard liblzf:
  - A control byte below 32 copies `ctrl+1` literals.
  - Otherwise the length is `(ctrl>>5)` (+ next byte when 7) + 2 and the distance is `((ctrl&31)<<8) + next + 1`.
  - Decompressed size is 64·64·4 = 16384.
- **Empty layers.** Only tiles that exist are stored. A layer counts as non-empty when any stored tile has a
  non-zero alpha, or its default pixel is not transparent. Only 8-bit RGBA (PIXELSIZE 4) is decoded.

## Integrity and scoring rules
- **Integrity.** Each of these is reported as an issue:
  - A `filelayer` or `clonelayer` node.
  - Any paint layer (hidden ones included) where at least 98% of the considered pixels match the reference
    within 3 levels per channel over white. Considered pixels are those where either the layer or the reference
    has alpha > 0.
  - The reference path appearing in the supplied recent-documents list. Paths are compared after
    standardising, resolving symlinks, expanding `~` and `file://` URLs, and ignoring case.
- **Score.**
  - Metrics come from `mergedimage.png`, resampled to the reference size if needed.
  - Thresholds: SSIM ≥ 0.97, mean ΔE ≤ 3, IoU ≥ 0.99, and at least 8 named, non-empty, visible paint layers.
    Values exactly at a threshold pass.
  - Default names do not count: "Paint Layer 3", "Layer 2", "Ebene 1", "Background", "Hintergrund" and similar
    localised names.
  - `passed` also requires that there are no integrity issues.
  - `lineFScore` is informational. It uses the reference dark mask when no mask is given.

## Verification

- **Tests.** There are 45 tests, one of them parameterised over 5 line widths. `swift test` (debug) runs 42 and
  all pass in about 41 s, most of it the real-KRA and reference cross-check tests. `referencePlan` and
  `referenceScale` run in release (`swift test -c release`) and pass. `debugDump` runs only on demand.
  - Colour: all 34 Sharma–Wu–Dalal CIEDE2000 pairs within 1e-4 (the Float path within 2e-3), round trips, and
    reference values.
  - Images: PNG straight-alpha round trip, compositing and downscaling.
  - Metrics: SSIM identity, behaviour on known differences, and the skimage cross-check.
  - Quantizer: recovers a synthetic 8-colour image exactly, with K = 8.
  - Line art: widths 1.5–5 px are recovered within 0.5 px, endpoints are correct, the caret becomes one stroke
    through its corner, and a T-junction bar is joined.
  - Regions: painter's order reproduces a synthetic label map with ≥ 99.5% agreement. The map includes a hole
    holding a lower-layer group, a transparent hole, later content in a hole and a 1–2 px sliver, and is checked
    in both stacking orders. Rings leave no seams in interiors. Speck merging and salient protection work, and
    hole contents are recorded. Planning is deterministic.
  - Layer planner, with a fake labeler: label merging, colour-name fallback, splitting to reach the minimum,
    container-first ordering, and Line Art on top through `Planner.makePlan`.
  - KRA: LZF round trip, compressed and raw tiles, a full document round trip through the test-only `KraWriter`
    (`/usr/bin/zip`), and the real Eevee document.
  - Integrity rejects a reference copy, file and clone layers, and an opened reference.
  - Score thresholds pass exactly at each boundary and fail just beyond it.
  - Calibration bounds are within 0.05 pt, and orientation and centroid are checked. Residual blobs map back to
    the missing stroke.
  - Tiling: pieces stay inside their viewports and repaint the plan exactly (max channel difference ≤ 2).
  - Screen grid: snapping, and rendering with a grid equals rendering the snapped plan.
- **SSIM cross-check against scikit-image.** skimage's `structural_similarity` was run with
  `gaussian_weights=True, sigma=1.5, use_sample_covariance=False, data_range=255`, on the same luma planes:
  composites rounded as `round((c·a + bg·(255−a))/255)` and Rec. 601 luma.

  | Image vs reference | Swift | scikit-image | difference |
  |---|---|---|---|
  | 3×3 box blur, over white | 0.97951027 | 0.97950970 | 5.7e-7 |
  | 3×3 box blur, over gray | 0.97757110 | 0.97757110 | < 1e-8 |
  | posterised to 8 levels, over white | 0.96536766 | 0.96536587 | 1.8e-6 |
  | posterised to 8 levels, over gray | 0.96560330 | 0.96560183 | 1.5e-6 |
  | synthetic 48×40 ramp + noise | 0.82842036 | 0.82842006 | 3e-7 |
  | reference plan preview, over white / gray | 0.98108 / 0.97859 | identical to 1e-6 | |
- **Reference plan.** Run with `ColorNameLabeler` on an M4 Pro, release build, in 5.1 s including the tuner's 12
  candidates.
  - K = 26 colours, minArea 12, leftover gain 400. The palette has 31 entries: 26 regions and 5 extra line
    colours.
  - 15 layers, bottom to top: Light Yellow, Beige, Yellow, Brown, White, Light Gray, Peach, Pink, Orange,
    Dark Maroon, Dark Brown, Crimson, Red, Green, Line Art.
  - 3132 strokes: 2627 brush (2183 edge, 151 interior, 293 detail) and 505 pen.
  - 18,417 points, path length 91,468 px.
  - 90 size changes, 32 colour changes, 2 tool changes.
  - Estimated execution time without tiling: 387 s.
  - Predicted metrics: SSIM 0.9786 (white 0.9811, gray 0.9786), mean ΔE 2.272, p95 ΔE 9.50, IoU 0.9980,
    line F 0.978.
  - Repeated runs produce byte-identical `plan.json`.
- **Scale recommendation.** The executor receives whole screen points. Metrics below are the worse of two random
  origins:

  | points per image px | SSIM | mean ΔE | IoU | meets tightened targets |
  |---|---|---|---|---|
  | unrounded | 0.9786 | 2.272 | 0.9980 | yes |
  | 0.59 | 0.9650 | 2.796 | 0.9949 | no |
  | 1.0 | 0.9742 | 2.462 | 0.9971 | no |
  | **2.0** | 0.9773 | 2.341 | 0.9976 | **yes (recommended)** |
  | 4.0 | 0.9782 | 2.291 | 0.9979 | yes |

  At 2 pt/px with a 1290×877 pt viewport, the canvas splits into 8 tiles (4 rows × 2 columns). The 3070 strokes
  become 3270 pieces and 19,396 points. Estimated execution time per strategy:

  | Strategy | Estimate | Main cost |
  |---|---|---|
  | `tileMajor` | 886 s (14.8 min) | 354 size changes, 189 colour changes, 8 pans |
  | `layerMajor` | 918 s | 86 pans |
  | `colorMajor` | 963 s | |
  | `groupMajor` | 966 s | 92 size changes, 32 colour changes, 377 pans |

## Caveats and open issues
- The original brief's polygon fills (crack-following contours, keyholes, even-odd fills) were replaced by the
  strokes-only design: brush pocket rings from the EDT and marching squares, plus pen strokes. No plan contains
  fill operations.
- The cost model is an estimate from the measured input rates. Real Krita behaviour can differ: brush
  smoothing, stabiliser and edge softness must match the simulator's hard, round, opaque brush.
- **Rounding.** Predictions at a given scale assume random sub-point origins. If the executor calibrates the
  origin per tile, it could re-snap or adjust edge vertices for that origin; this is not implemented.
- **Tiling.** At 2 pt/px, tiling roughly doubles the cost through repeated colour and size changes per tile.
  Possible improvements are multi-scale execution (big interior brushes at 1 pt/px, edges and lines at 2) or
  colour-group-aware tile orders. In `tileMajor` and `layerMajor`, a piece of an earlier colour that extends
  across a seam can land after a later colour of the same layer in the neighbouring tile. `colorMajor` avoids
  this.
- **Line art.**
  - Lines are uniform per stroke in colour (6 line colours) and width (2–4 buckets). Thin-line pixels still
    carry the largest ΔE share: about 10 on line pixels.
  - Faint lines (coverage width < 0.6 px) are dropped.
  - Parts of a line darker than the adaptive threshold but thicker than 5 px (hair, pupils) become regions.
- The colour-name fallback produces many layers (14 flat layers for the reference). A vision-model labeler
  usually merges more groups.
- Integrity only detects pixel-exact copies of the reference at document size (within 3 levels). Shifted or
  scaled copies are not detected.
- KRA decoding supports 8-bit RGBA paint layers only. Other colour depths throw `KraError.unsupportedPixelSize`.
- The scikit-image cross-check depends on the reference image path. The synthetic SSIM test runs everywhere.
