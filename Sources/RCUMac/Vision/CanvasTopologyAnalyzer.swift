import Accelerate
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import RCUCore
@preconcurrency import Vision

extension VisionPerception {
    // MARK: - Wave 2: ~50 ms `CanvasTopology` Gap/Leak Analyzer + Felzenszwalb DT Seeds

    /// Read-only Apple Silicon pixel topology analyzer on a live window's `CanvasFrame`:
    /// GPU-crops `frame.normalizedRect` up to `1440 px`, extracts dual-cue barrier mask, finds lineart leak gaps
    /// via `Accelerate`/`vImage` morphological closing, computes exact Felzenszwalb-Huttenlocher Euclidean DT
    /// pole-of-inaccessibility seeds, and optionally simulates flood-fill at `previewFill` (`canvas@(u,v)`).
    static func analyzeCanvasTopology(windowId: UInt32, frame: CanvasFrame, gapPx: Int = 6,
                                      previewFill: ScreenPoint? = nil) async throws -> CanvasTopologyResult {
        let native = try await Capture.windowCGImage(
            windowId: windowId, maxSide: 1440, normalizedRect: frame.normalizedRect
        )
        return analyzeCanvasTopology(
            cgImage: native.cgImage, frame: frame, alreadyCropped: true,
            gapPx: gapPx, previewFill: previewFill
        )
    }

    /// Pure deterministic `CapturedImage` entry point for `analyzeCanvasTopology`.
    static func analyzeCanvasTopology(image: CapturedImage, frame: CanvasFrame, gapPx: Int = 6,
                                      previewFill: ScreenPoint? = nil) -> CanvasTopologyResult {
        guard let cg = Capture.cgImage(image, opaque: true) else { return CanvasTopologyResult() }
        return analyzeCanvasTopology(cgImage: cg, frame: frame, alreadyCropped: false, gapPx: gapPx, previewFill: previewFill)
    }

    /// Pure deterministic `CGImage` entry point for `analyzeCanvasTopology` (used in unit tests and live wrapper).
    static func analyzeCanvasTopology(cgImage cg: CGImage, frame: CanvasFrame, alreadyCropped: Bool = false,
                                      gapPx: Int = 6, previewFill: ScreenPoint? = nil) -> CanvasTopologyResult {
        // 1. Crop to `frame.normalizedRect` (if full window) and cap working resolution to `1440 px`.
        let sheetCG: CGImage
        if !alreadyCropped && frame.normalizedRect.area < 0.995 {
            let cx = max(0, min(cg.width - 1, Int((frame.normalizedRect.x * Double(cg.width)).rounded())))
            let cy = max(0, min(cg.height - 1, Int((frame.normalizedRect.y * Double(cg.height)).rounded())))
            let cw = max(1, min(cg.width - cx, Int((frame.normalizedRect.width * Double(cg.width)).rounded())))
            let ch = max(1, min(cg.height - cy, Int((frame.normalizedRect.height * Double(cg.height)).rounded())))
            sheetCG = cg.cropping(to: CGRect(x: cx, y: cy, width: cw, height: ch)) ?? cg
        } else {
            sheetCG = cg
        }

        let maxDim = 1440
        let w: Int
        let h: Int
        let scaleDown: Double
        if max(sheetCG.width, sheetCG.height) > maxDim {
            scaleDown = Double(maxDim) / Double(max(sheetCG.width, sheetCG.height))
            w = max(1, Int((Double(sheetCG.width) * scaleDown).rounded()))
            h = max(1, Int((Double(sheetCG.height) * scaleDown).rounded()))
        } else {
            scaleDown = 1.0
            w = sheetCG.width
            h = sheetCG.height
        }
        guard w >= 4 && h >= 4 else { return CanvasTopologyResult() }

        let rgba: [UInt8]
        if w == sheetCG.width && h == sheetCG.height {
            rgba = Capture.pixels(from: sheetCG, origin: ScreenPoint(x: 0, y: 0), scale: 1.0).pixels
        } else {
            rgba = downsampleRGBA(sheetCG, width: w, height: h)
        }
        let nPix = w * h

        // Build dual-cue barrier mask `B` (0 = open interior, 255 = ink/edge wall).
        // Edges are placed on the higher-`bgDist` side of each transition so boundaries never bleed into
        // background pixels and 1–4 px lineart gaps keep their exact pixel width.
        let bg = dominantBackgroundRGBSampled(rgba, width: w, height: h)
        var bgDist = [Int](repeating: 0, count: nPix)
        var edgeMask = [UInt8](repeating: 0, count: nPix)
        var bgDiffMask = [UInt8](repeating: 0, count: nPix)

        let bgR = Int(bg.r), bgG = Int(bg.g), bgB = Int(bg.b)
        rgba.withUnsafeBufferPointer { pxBuf in
            let px = pxBuf.baseAddress!
            bgDist.withUnsafeMutableBufferPointer { distBuf in
                let dist = distBuf.baseAddress!
                bgDiffMask.withUnsafeMutableBufferPointer { diffBuf in
                    let diff = diffBuf.baseAddress!
                    edgeMask.withUnsafeMutableBufferPointer { edgeBuf in
                        let edge = edgeBuf.baseAddress!
                        var p = 0
                        while p < nPix {
                            let i = p &* 4
                            let d = abs(Int(px[i]) &- bgR) &+ abs(Int(px[i &+ 1]) &- bgG) &+ abs(Int(px[i &+ 2]) &- bgB)
                            dist[p] = d
                            if d > 42 { diff[p] = 255 }
                            p &+= 1
                        }
                        var y = 0
                        while y < h {
                            let row = y &* w
                            var x = 0
                            while x < w {
                                let p = row &+ x
                                let dp = dist[p]
                                // By L1 triangle inequality, since we only test neighbors with dq <= dp,
                                // |p - q|_1 <= dp + dq <= 2*dp, so dp <= 24 can never exceed 48.
                                if dp > 24 {
                                    let i = p &* 4
                                    let r = Int(px[i]), g = Int(px[i &+ 1]), b = Int(px[i &+ 2])
                                    var isEdge = false
                                    if x > 0 {
                                        let q = p &- 1
                                        if dp >= dist[q] {
                                            let j = q &* 4
                                            if abs(r &- Int(px[j])) &+ abs(g &- Int(px[j &+ 1])) &+ abs(b &- Int(px[j &+ 2])) > 48 { isEdge = true }
                                        }
                                    }
                                    if !isEdge && x &+ 1 < w {
                                        let q = p &+ 1
                                        if dp >= dist[q] {
                                            let j = q &* 4
                                            if abs(r &- Int(px[j])) &+ abs(g &- Int(px[j &+ 1])) &+ abs(b &- Int(px[j &+ 2])) > 48 { isEdge = true }
                                        }
                                    }
                                    if !isEdge && y > 0 {
                                        let q = p &- w
                                        if dp >= dist[q] {
                                            let j = q &* 4
                                            if abs(r &- Int(px[j])) &+ abs(g &- Int(px[j &+ 1])) &+ abs(b &- Int(px[j &+ 2])) > 48 { isEdge = true }
                                        }
                                    }
                                    if !isEdge && y &+ 1 < h {
                                        let q = p &+ w
                                        if dp >= dist[q] {
                                            let j = q &* 4
                                            if abs(r &- Int(px[j])) &+ abs(g &- Int(px[j &+ 1])) &+ abs(b &- Int(px[j &+ 2])) > 48 { isEdge = true }
                                        }
                                    }
                                    if isEdge { edge[p] = 255 }
                                }
                                x &+= 1
                            }
                            y &+= 1
                        }
                    }
                }
            }
        }

        // Dilate edges by 8 px via vImage so strokes up to 17 px wide become solid barriers while large
        // flat-filled shapes retain open interiors bounded by their perimeter edges.
        var nearEdge = [UInt8](repeating: 0, count: nPix)
        edgeMask.withUnsafeMutableBufferPointer { srcPtr in
            nearEdge.withUnsafeMutableBufferPointer { dstPtr in
                var sBuf = vImage_Buffer(data: srcPtr.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                var dBuf = vImage_Buffer(data: dstPtr.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                vImageMax_Planar8(&sBuf, &dBuf, nil, 0, 0, 17, 17, vImage_Flags(kvImageEdgeExtend))
            }
        }

        var barrier = [UInt8](repeating: 0, count: nPix)
        edgeMask.withUnsafeBufferPointer { eBuf in
            bgDiffMask.withUnsafeBufferPointer { dBuf in
                nearEdge.withUnsafeBufferPointer { nBuf in
                    barrier.withUnsafeMutableBufferPointer { bBuf in
                        let ep = eBuf.baseAddress!, dp = dBuf.baseAddress!, np = nBuf.baseAddress!, bp = bBuf.baseAddress!
                        var p = 0
                        while p < nPix {
                            if ep[p] == 255 || (dp[p] == 255 && np[p] == 255) {
                                bp[p] = 255
                            }
                            p &+= 1
                        }
                    }
                }
            }
        }

        // 2. Raw 4-connected component labeling on `~B` -> `rawLabels` & exterior `rawExterior`.
        let rawCC = labelOpenComponents4(barrier: barrier, width: w, height: h)

        // 3. Morphological closing on `B` via Accelerate/vImage (`dilate` by `ceil(gapPx/2)` -> `erode`) -> `B_closed`.
        let scaledGap = max(2, min(40, Int((Double(max(2, gapPx)) * scaleDown).rounded())))
        let closeRadius = (scaledGap + 1) / 2
        let kernelSize = vImagePixelCount(closeRadius * 2 + 1)
        var dilated = [UInt8](repeating: 0, count: nPix)
        var closedBarrier = [UInt8](repeating: 0, count: nPix)
        barrier.withUnsafeMutableBufferPointer { bPtr in
            dilated.withUnsafeMutableBufferPointer { dilPtr in
                closedBarrier.withUnsafeMutableBufferPointer { clPtr in
                    var bBuf = vImage_Buffer(data: bPtr.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                    var dBuf = vImage_Buffer(data: dilPtr.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                    var cBuf = vImage_Buffer(data: clPtr.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                    vImageMax_Planar8(&bBuf, &dBuf, nil, 0, 0, kernelSize, kernelSize, vImage_Flags(kvImageEdgeExtend))
                    vImageMin_Planar8(&dBuf, &cBuf, nil, 0, 0, kernelSize, kernelSize, vImage_Flags(kvImageEdgeExtend))
                }
            }
        }

        let closedCC = labelOpenComponents4(barrier: closedBarrier, width: w, height: h)

        // 4. 1-pass O(N) Felzenszwalb-Huttenlocher 2D Euclidean Distance Transform on `~B`.
        let dtSq = euclideanDistanceTransform2D(barrier: barrier, width: w, height: h)

        // Gather stats & exact deepest DT seed for every non-exterior closed component.
        let closedCount = closedCC.count
        var minX = [Int](repeating: w, count: closedCount + 1)
        var minY = [Int](repeating: h, count: closedCount + 1)
        var maxX = [Int](repeating: -1, count: closedCount + 1)
        var maxY = [Int](repeating: -1, count: closedCount + 1)
        var bestDT = [Float](repeating: -1, count: closedCount + 1)
        var bestSeedIdx = [Int](repeating: -1, count: closedCount + 1)
        var sumR = [Int](repeating: 0, count: closedCount + 1)
        var sumG = [Int](repeating: 0, count: closedCount + 1)
        var sumB = [Int](repeating: 0, count: closedCount + 1)
        var closedToRaw = [Int32](repeating: 0, count: closedCount + 1)

        rgba.withUnsafeBufferPointer { pxBuf in
            let px = pxBuf.baseAddress!
            closedCC.labels.withUnsafeBufferPointer { cLabBuf in
                let cLab = cLabBuf.baseAddress!
                closedCC.isExterior.withUnsafeBufferPointer { extBuf in
                    let isExt = extBuf.baseAddress!
                    rawCC.labels.withUnsafeBufferPointer { rLabBuf in
                        let rLab = rLabBuf.baseAddress!
                        dtSq.withUnsafeBufferPointer { dtBuf in
                            let dt = dtBuf.baseAddress!
                            minX.withUnsafeMutableBufferPointer { minXB in
                                maxX.withUnsafeMutableBufferPointer { maxXB in
                                    minY.withUnsafeMutableBufferPointer { minYB in
                                        maxY.withUnsafeMutableBufferPointer { maxYB in
                                            bestDT.withUnsafeMutableBufferPointer { bDTB in
                                                bestSeedIdx.withUnsafeMutableBufferPointer { bSeedB in
                                                    sumR.withUnsafeMutableBufferPointer { sRB in
                                                        sumG.withUnsafeMutableBufferPointer { sGB in
                                                            sumB.withUnsafeMutableBufferPointer { sBB in
                                                                closedToRaw.withUnsafeMutableBufferPointer { c2rB in
                                                                    let mnX = minXB.baseAddress!, mxX = maxXB.baseAddress!
                                                                    let mnY = minYB.baseAddress!, mxY = maxYB.baseAddress!
                                                                    let bDT = bDTB.baseAddress!, bSeed = bSeedB.baseAddress!
                                                                    let sR = sRB.baseAddress!, sG = sGB.baseAddress!, sB = sBB.baseAddress!
                                                                    let c2r = c2rB.baseAddress!
                                                                    var y = 0
                                                                    while y < h {
                                                                        let row = y &* w
                                                                        var x = 0
                                                                        while x < w {
                                                                            let p = row &+ x
                                                                            let cid = Int(cLab[p])
                                                                            if cid != 0 && !isExt[cid] {
                                                                                if c2r[cid] == 0 { c2r[cid] = rLab[p] }
                                                                                if x < mnX[cid] { mnX[cid] = x }
                                                                                if x > mxX[cid] { mxX[cid] = x }
                                                                                if y < mnY[cid] { mnY[cid] = y }
                                                                                if y > mxY[cid] { mxY[cid] = y }
                                                                                let d = dt[p]
                                                                                if d > bDT[cid] {
                                                                                    bDT[cid] = d
                                                                                    bSeed[cid] = p
                                                                                }
                                                                                let i = p &* 4
                                                                                sR[cid] &+= Int(px[i]); sG[cid] &+= Int(px[i &+ 1]); sB[cid] &+= Int(px[i &+ 2])
                                                                            }
                                                                            x &+= 1
                                                                        }
                                                                        y &+= 1
                                                                    }
                                                                }
                                                            }
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        let minRegionPixels = max(25, nPix / 4000)
        var rankedClosed: [Int] = []
        if closedCount > 0 {
            for cid in 1...closedCount {
                guard !closedCC.isExterior[cid], closedCC.areas[cid] >= minRegionPixels, bestSeedIdx[cid] >= 0 else { continue }
                rankedClosed.append(cid)
            }
        }
        rankedClosed.sort { closedCC.areas[$0] > closedCC.areas[$1] }
        let keptClosed = Array(rankedClosed.prefix(24))

        var closedToRegionId: [Int32: String] = [:]
        var regions: [CanvasRegion] = []
        regions.reserveCapacity(keptClosed.count)
        // Map rawId -> list of tracked closed region IDs merged inside it.
        var rawToTrackedClosed: [Int32: [Int32]] = [:]

        for (idx, cid) in keptClosed.enumerated() {
            let rid = "r\(idx + 1)"
            let cid32 = Int32(cid)
            closedToRegionId[cid32] = rid
            let rawId = closedToRaw[cid]
            if rawId > 0 { rawToTrackedClosed[rawId, default: []].append(cid32) }

            let seedP = bestSeedIdx[cid]
            let seedX = (Double(seedP % w) + 0.5) / Double(w)
            let seedY = (Double(seedP / w) + 0.5) / Double(h)
            let clearance = Double(max(0, bestDT[cid]).squareRoot()) / max(1e-6, scaleDown)
            let area = closedCC.areas[cid]
            let avgHex = hexRGB(
                UInt8(min(255, sumR[cid] / max(1, area))),
                UInt8(min(255, sumG[cid] / max(1, area))),
                UInt8(min(255, sumB[cid] / max(1, area)))
            )
            let normRect = ScreenRect(
                x: Double(minX[cid]) / Double(w),
                y: Double(minY[cid]) / Double(h),
                width: Double(maxX[cid] - minX[cid] + 1) / Double(w),
                height: Double(maxY[cid] - minY[cid] + 1) / Double(h)
            )
            regions.append(CanvasRegion(
                id: rid,
                normalizedRect: normRect,
                interiorSeed: ScreenPoint(x: seedX, y: seedY),
                clearancePx: clearance,
                areaFraction: Double(area) / Double(nPix),
                avgRGB: avgHex
            ))
        }

        // 5. Cluster `bridge = B_closed & ~B` bordering a leaking region and its leaked neighbor/exterior into `CanvasGap`s.
        var bridgeMask = [UInt8](repeating: 0, count: nPix)
        var bridgePixels: [Int] = []
        closedBarrier.withUnsafeBufferPointer { cbBuf in
            barrier.withUnsafeBufferPointer { bBuf in
                bridgeMask.withUnsafeMutableBufferPointer { mBuf in
                    let cb = cbBuf.baseAddress!, b = bBuf.baseAddress!, m = mBuf.baseAddress!
                    var p = 0
                    while p < nPix {
                        if cb[p] == 255 && b[p] == 0 {
                            m[p] = 1
                            bridgePixels.append(p)
                        }
                        p &+= 1
                    }
                }
            }
        }

        struct RawGap {
            var point: ScreenPoint
            var widthPx: Double
            var repair: String
            var leaksTo: String?
            var adjClosed: Set<Int32>
            var rawId: Int32
        }

        var rawGaps: [RawGap] = []
        var bVisited = [UInt8](repeating: 0, count: nPix)
        var stack: [Int] = []
        var cluster: [Int] = []
        stack.reserveCapacity(128)
        cluster.reserveCapacity(128)

        for start in bridgePixels where bVisited[start] == 0 {
            bVisited[start] = 1
            stack.removeAll(keepingCapacity: true)
            cluster.removeAll(keepingCapacity: true)
            stack.append(start)
            while let cur = stack.popLast() {
                cluster.append(cur)
                let cx = cur % w, cy = cur / w
                let y0 = max(0, cy - 1), y1 = min(h - 1, cy + 1)
                let x0 = max(0, cx - 1), x1 = min(w - 1, cx + 1)
                for ny in y0...y1 {
                    let row = ny * w
                    for nx in x0...x1 {
                        let q = row + nx
                        if bridgeMask[q] == 1 && bVisited[q] == 0 {
                            bVisited[q] = 1
                            stack.append(q)
                        }
                    }
                }
            }

            let bridgeRawId = rawCC.labels[start]
            guard bridgeRawId > 0 else { continue }

            // Collect adjacent closed components (sharing `bridgeRawId`) and adjacent barrier wall pixels.
            var adjClosed = Set<Int32>()
            var adjClosedPoints: [Int32: (sumX: Double, sumY: Double, count: Int)] = [:]
            var wallPixels: [(x: Double, y: Double)] = []
            var touchesBorder = false

            for p in cluster {
                let cx = p % w, cy = p / w
                if cx == 0 || cx == w - 1 || cy == 0 || cy == h - 1 { touchesBorder = true }
                let y0 = max(0, cy - 1), y1 = min(h - 1, cy + 1)
                let x0 = max(0, cx - 1), x1 = min(w - 1, cx + 1)
                for ny in y0...y1 {
                    let row = ny * w
                    for nx in x0...x1 {
                        let q = row + nx
                        let cl = closedCC.labels[q]
                        if cl > 0 && rawCC.labels[q] == bridgeRawId {
                            adjClosed.insert(cl)
                            var acc = adjClosedPoints[cl] ?? (0, 0, 0)
                            acc.sumX += Double(nx); acc.sumY += Double(ny); acc.count += 1
                            adjClosedPoints[cl] = acc
                        } else if barrier[q] == 255 {
                            wallPixels.append((Double(nx), Double(ny)))
                        }
                    }
                }
            }

            // A genuine leak gap must separate at least one tracked non-exterior region from either exterior or another region.
            let trackedAdj = adjClosed.filter { closedToRegionId[$0] != nil }
            let exteriorAdj = touchesBorder || adjClosed.contains { closedCC.isExterior[Int($0)] }
            guard !trackedAdj.isEmpty && (exteriorAdj || trackedAdj.count >= 2) else { continue }

            let leaksTo: String?
            if exteriorAdj {
                leaksTo = "exterior"
            } else {
                let sortedIds = trackedAdj.compactMap { closedToRegionId[$0] }.sorted()
                leaksTo = sortedIds.count >= 2 ? sortedIds[1] : sortedIds.first
            }

            // Compute gap midpoint in canvas-normalized coords.
            var midX = 0.0, midY = 0.0
            for p in cluster {
                midX += Double(p % w)
                midY += Double(p / w)
            }
            midX /= Double(cluster.count)
            midY /= Double(cluster.count)
            let gapPoint = ScreenPoint(x: (midX + 0.5) / Double(w), y: (midY + 0.5) / Double(h))

            // Estimate the two wall tip endpoints bordering the gap to measure width & build advisory `line` repair.
            let (end1, end2, widthPx) = gapEndpoints(
                cluster: cluster, width: w, adjClosedPoints: adjClosedPoints,
                wallPixels: wallPixels, scaleDown: scaleDown
            )
            let u1Pt = frame.unitsPoint(fromCanvas: ScreenPoint(x: (end1.x + 0.5) / Double(w), y: (end1.y + 0.5) / Double(h)))
            let u2Pt = frame.unitsPoint(fromCanvas: ScreenPoint(x: (end2.x + 0.5) / Double(w), y: (end2.y + 0.5) / Double(h)))
            let repair = "line \(Int(u1Pt.x.rounded())) \(Int(u1Pt.y.rounded())) \(Int(u2Pt.x.rounded())) \(Int(u2Pt.y.rounded()))"

            rawGaps.append(RawGap(
                point: gapPoint, widthPx: widthPx, repair: repair,
                leaksTo: leaksTo, adjClosed: adjClosed, rawId: bridgeRawId
            ))
        }

        // Sort gaps top-to-bottom, left-to-right via quantized row buckets (strict weak ordering) for stable `g1..gK` ids.
        rawGaps.sort { a, b in
            let rowA = Int((a.point.y / 0.01).rounded())
            let rowB = Int((b.point.y / 0.01).rounded())
            if rowA != rowB { return rowA < rowB }
            if a.point.x != b.point.x { return a.point.x < b.point.x }
            return a.point.y < b.point.y
        }
        let cappedGaps = Array(rawGaps.prefix(24))
        let gaps: [CanvasGap] = cappedGaps.enumerated().map { idx, g in
            CanvasGap(id: "g\(idx + 1)", point: g.point, widthPx: g.widthPx, repair: g.repair, leaksTo: g.leaksTo)
        }

        // 6. Optional `< 3 ms` flood-fill preview at `previewFill` (`canvas@(u,v)`).
        var previewEnclosed: Bool? = nil
        var previewLeaksTo: String? = nil
        var previewAreaFraction: Double? = nil
        var previewSeed: ScreenPoint? = nil
        var previewGapIds: [String] = []

        if let pf = previewFill {
            let px = max(0, min(w - 1, Int((pf.x * Double(w)).rounded(.down))))
            let py = max(0, min(h - 1, Int((pf.y * Double(h)).rounded(.down))))
            let idx = py * w + px
            if barrier[idx] == 255 {
                previewEnclosed = false
                previewLeaksTo = "barrier"
                previewAreaFraction = 0.0
            } else {
                let rawId = rawCC.labels[idx]
                let closedId = closedCC.labels[idx]
                previewAreaFraction = rawId > 0 ? Double(rawCC.areas[Int(rawId)]) / Double(nPix) : 0.0

                if rawId > 0 && rawCC.isExterior[Int(rawId)] {
                    previewEnclosed = false
                    previewLeaksTo = "exterior"
                } else if rawId > 0, let peers = rawToTrackedClosed[rawId], peers.count > 1 {
                    previewEnclosed = false
                    let other = peers.first { $0 != closedId } ?? peers[0]
                    previewLeaksTo = closedToRegionId[other] ?? "neighbor"
                } else {
                    previewEnclosed = true
                    previewLeaksTo = nil
                }

                // Collect gap IDs bordering this region (or sharing its raw flood-fill component).
                for (i, rg) in cappedGaps.enumerated() {
                    if (closedId > 0 && rg.adjClosed.contains(closedId)) || (rawId > 0 && rg.rawId == rawId) {
                        previewGapIds.append("g\(i + 1)")
                    }
                }

                // Deepest DT seed inside the clicked closed region (or raw component if on a bridge pixel).
                if closedId > 0, bestSeedIdx[Int(closedId)] >= 0 {
                    let sp = bestSeedIdx[Int(closedId)]
                    previewSeed = ScreenPoint(x: (Double(sp % w) + 0.5) / Double(w), y: (Double(sp / w) + 0.5) / Double(h))
                } else if rawId > 0 {
                    var bestD: Float = -1
                    var bestP = idx
                    for p in 0..<nPix where rawCC.labels[p] == rawId && dtSq[p] > bestD {
                        bestD = dtSq[p]; bestP = p
                    }
                    previewSeed = ScreenPoint(x: (Double(bestP % w) + 0.5) / Double(w), y: (Double(bestP / w) + 0.5) / Double(h))
                }
            }
        }

        return CanvasTopologyResult(
            regions: regions,
            gaps: gaps,
            previewEnclosed: previewEnclosed,
            previewLeaksTo: previewLeaksTo,
            previewAreaFraction: previewAreaFraction,
            previewSeed: previewSeed,
            previewGapIds: previewGapIds
        )
    }

    private struct OpenComponents {
        var labels: [Int32]
        var areas: [Int]
        var isExterior: [Bool]
        var count: Int
    }

    /// Fast two-pass Union-Find 4-connected component labeling on open pixels (`barrier[p] == 0`).
    private static func labelOpenComponents4(barrier: [UInt8], width w: Int, height h: Int) -> OpenComponents {
        let n = w &* h
        var labels = [Int32](repeating: 0, count: n)
        var parent: [Int32] = [0]
        parent.reserveCapacity(1024)
        var nextRaw: Int32 = 0

        @inline(__always)
        func findRoot(_ p: inout [Int32], _ x: Int32) -> Int32 {
            var r = x
            while p[Int(r)] != r {
                r = p[Int(r)]
            }
            var cur = x
            while p[Int(cur)] != r {
                let nxt = p[Int(cur)]
                p[Int(cur)] = r
                cur = nxt
            }
            return r
        }

        barrier.withUnsafeBufferPointer { bBuf in
            let b = bBuf.baseAddress!
            labels.withUnsafeMutableBufferPointer { lBuf in
                let lab = lBuf.baseAddress!
                // Pass 1: single linear scan assigning provisional labels and uniting left/up neighbors.
                var y = 0
                while y < h {
                    let row = y &* w
                    var x = 0
                    while x < w {
                        let p = row &+ x
                        if b[p] == 0 {
                            let left = x > 0 ? lab[p &- 1] : 0
                            let up = y > 0 ? lab[p &- w] : 0
                            if left == 0 && up == 0 {
                                nextRaw &+= 1
                                parent.append(nextRaw)
                                lab[p] = nextRaw
                            } else if left != 0 && up == 0 {
                                lab[p] = left
                            } else if left == 0 && up != 0 {
                                lab[p] = up
                            } else if left == up {
                                lab[p] = left
                            } else {
                                let rl = findRoot(&parent, left)
                                let ru = findRoot(&parent, up)
                                if rl == ru {
                                    lab[p] = rl
                                } else if rl < ru {
                                    parent[Int(ru)] = rl
                                    lab[p] = rl
                                } else {
                                    parent[Int(rl)] = ru
                                    lab[p] = ru
                                }
                            }
                        }
                        x &+= 1
                    }
                    y &+= 1
                }
            }
        }

        // Compress provisional labels into contiguous 1...finalCount IDs.
        let rawCount = Int(nextRaw)
        var remap = [Int32](repeating: 0, count: rawCount + 1)
        var finalCount: Int32 = 0
        if rawCount > 0 {
            for i in 1...rawCount {
                let r = Int(findRoot(&parent, Int32(i)))
                if remap[r] == 0 {
                    finalCount &+= 1
                    remap[r] = finalCount
                }
                remap[i] = remap[r]
            }
        }

        let count = Int(finalCount)
        var areas = [Int](repeating: 0, count: count + 1)
        var isExterior = [Bool](repeating: false, count: count + 1)

        // Pass 2: remap labels in-place and accumulate area + exterior flags.
        labels.withUnsafeMutableBufferPointer { lBuf in
            let lab = lBuf.baseAddress!
            remap.withUnsafeBufferPointer { rBuf in
                let rm = rBuf.baseAddress!
                areas.withUnsafeMutableBufferPointer { aBuf in
                    let ar = aBuf.baseAddress!
                    isExterior.withUnsafeMutableBufferPointer { eBuf in
                        let ext = eBuf.baseAddress!
                        var y = 0
                        while y < h {
                            let row = y &* w
                            let yEdge = (y == 0 || y == h &- 1)
                            var x = 0
                            while x < w {
                                let p = row &+ x
                                let raw = Int(lab[p])
                                if raw != 0 {
                                    let cid = rm[raw]
                                    lab[p] = cid
                                    let ci = Int(cid)
                                    ar[ci] &+= 1
                                    if yEdge || x == 0 || x == w &- 1 {
                                        ext[ci] = true
                                    }
                                }
                                x &+= 1
                            }
                            y &+= 1
                        }
                    }
                }
            }
        }

        return OpenComponents(labels: labels, areas: areas, isExterior: isExterior, count: count)
    }

    /// 1-pass O(N) Felzenszwalb-Huttenlocher exact 2D squared Euclidean Distance Transform on `~barrier`.
    static func euclideanDistanceTransform2D(barrier: [UInt8], width w: Int, height h: Int) -> [Float] {
        let inf: Float = 1e12
        let n = w &* h
        var dt = [Float](repeating: inf, count: n)
        barrier.withUnsafeBufferPointer { bBuf in
            dt.withUnsafeMutableBufferPointer { dtBuf in
                let b = bBuf.baseAddress!, d = dtBuf.baseAddress!
                var p = 0
                while p < n {
                    if b[p] == 255 { d[p] = 0 }
                    p &+= 1
                }
            }
        }

        let maxDim = max(w, h)
        var f = [Float](repeating: inf, count: maxDim)
        var out = [Float](repeating: inf, count: maxDim)
        var v = [Int](repeating: 0, count: maxDim)
        var z = [Float](repeating: 0, count: maxDim + 1)

        dt.withUnsafeMutableBufferPointer { dtBuf in
            let d = dtBuf.baseAddress!
            f.withUnsafeMutableBufferPointer { fBuf in
                let fp = fBuf.baseAddress!
                out.withUnsafeMutableBufferPointer { oBuf in
                    let op = oBuf.baseAddress!
                    v.withUnsafeMutableBufferPointer { vBuf in
                        let vp = vBuf.baseAddress!
                        z.withUnsafeMutableBufferPointer { zBuf in
                            let zp = zBuf.baseAddress!
                            // Pass 1: transform each column.
                            var x = 0
                            while x < w {
                                var idx = x
                                var y = 0
                                while y < h {
                                    fp[y] = d[idx]
                                    idx &+= w
                                    y &+= 1
                                }
                                dt1D(fp, count: h, inf: inf, out: op, v: vp, z: zp)
                                idx = x
                                y = 0
                                while y < h {
                                    d[idx] = op[y]
                                    idx &+= w
                                    y &+= 1
                                }
                                x &+= 1
                            }

                            // Pass 2: transform each row.
                            var y = 0
                            while y < h {
                                let rowPtr = d.advanced(by: y &* w)
                                dt1D(rowPtr, count: w, inf: inf, out: op, v: vp, z: zp)
                                var rx = 0
                                while rx < w {
                                    rowPtr[rx] = op[rx]
                                    rx &+= 1
                                }
                                y &+= 1
                            }
                        }
                    }
                }
            }
        }

        return dt
    }

    private static func dt1D(
        _ f: UnsafePointer<Float>, count n: Int, inf: Float,
        out: UnsafeMutablePointer<Float>, v: UnsafeMutablePointer<Int>, z: UnsafeMutablePointer<Float>
    ) {
        let halfInf = inf * 0.5
        var first = -1
        var q = 0
        while q < n {
            if f[q] < halfInf {
                first = q
                break
            }
            q &+= 1
        }
        guard first >= 0 else {
            var i = 0
            while i < n { out[i] = inf; i &+= 1 }
            return
        }
        var k = 0
        v[0] = first
        z[0] = -Float.infinity
        z[1] = Float.infinity

        q = first &+ 1
        while q < n {
            let fq = f[q]
            if fq < halfInf {
                let qf = Float(q)
                let q2 = fq + qf * qf
                var s: Float
                while true {
                    let vk = v[k]
                    let vkf = Float(vk)
                    s = (q2 - (f[vk] + vkf * vkf)) / (2.0 * (qf - vkf))
                    if s > z[k] { break }
                    k &-= 1
                }
                k &+= 1
                v[k] = q
                z[k] = s
                z[k &+ 1] = Float.infinity
            }
            q &+= 1
        }

        k = 0
        q = 0
        while q < n {
            let qf = Float(q)
            while z[k &+ 1] < qf { k &+= 1 }
            let dq = qf - Float(v[k])
            out[q] = dq * dq + f[v[k]]
            q &+= 1
        }
    }

    /// Estimates the two wall-tip endpoints and opening width (in original canvas px) of a clustered gap bridge.
    private static func gapEndpoints(
        cluster: [Int], width w: Int,
        adjClosedPoints: [Int32: (sumX: Double, sumY: Double, count: Int)],
        wallPixels: [(x: Double, y: Double)],
        scaleDown: Double
    ) -> (end1: (x: Double, y: Double), end2: (x: Double, y: Double), widthPx: Double) {
        // Tangent direction along the broken wall is perpendicular to the vector joining the two leaked regions.
        let sideCentroids: [(x: Double, y: Double)] = adjClosedPoints.values
            .sorted { $0.count > $1.count }
            .prefix(2)
            .map { ($0.sumX / Double(max(1, $0.count)), $0.sumY / Double(max(1, $0.count))) }
        var tx = 1.0, ty = 0.0
        if sideCentroids.count >= 2 {
            let dx = sideCentroids[1].x - sideCentroids[0].x
            let dy = sideCentroids[1].y - sideCentroids[0].y
            let len = hypot(dx, dy)
            if len > 1e-4 {
                tx = -dy / len
                ty = dx / len
            }
        }

        if wallPixels.count >= 2 {
            var minP = Double.greatestFiniteMagnitude
            var maxP = -Double.greatestFiniteMagnitude
            for wp in wallPixels {
                let proj = wp.x * tx + wp.y * ty
                if proj < minP { minP = proj }
                if proj > maxP { maxP = proj }
            }
            let midP = 0.5 * (minP + maxP)
            var s1x = 0.0, s1y = 0.0, c1 = 0
            var s2x = 0.0, s2y = 0.0, c2 = 0
            for wp in wallPixels {
                let proj = wp.x * tx + wp.y * ty
                if proj <= midP {
                    s1x += wp.x; s1y += wp.y; c1 += 1
                } else {
                    s2x += wp.x; s2y += wp.y; c2 += 1
                }
            }
            if c1 > 0 && c2 > 0 {
                let p1 = (x: s1x / Double(c1), y: s1y / Double(c1))
                let p2 = (x: s2x / Double(c2), y: s2y / Double(c2))
                let dist = hypot(p2.x - p1.x, p2.y - p1.y)
                let widthPx = max(1.0, (dist - 1.0) / max(1e-6, scaleDown))
                // Extend 1 px into each wall tip so the advisory repair stroke cleanly closes the gap.
                let ux = dist > 1e-4 ? (p2.x - p1.x) / dist : tx
                let uy = dist > 1e-4 ? (p2.y - p1.y) / dist : ty
                let e1 = (x: p1.x - ux, y: p1.y - uy)
                let e2 = (x: p2.x + ux, y: p2.y + uy)
                return (e1, e2, widthPx)
            }
        }

        // Fallback: min/max of cluster pixels projected onto tangent axis.
        guard !cluster.isEmpty else { return ((0.0, 0.0), (0.0, 0.0), 1.0) }
        var minX = Double.infinity, minY = Double.infinity, maxX = -Double.infinity, maxY = -Double.infinity
        for p in cluster {
            let x = Double(p % w), y = Double(p / w)
            if x < minX { minX = x }; if x > maxX { maxX = x }
            if y < minY { minY = y }; if y > maxY { maxY = y }
        }
        let span = max(1.0, hypot(maxX - minX, maxY - minY) / max(1e-6, scaleDown))
        return ((minX, minY), (maxX, maxY), span)
    }

}
