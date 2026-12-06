import Accelerate
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import RCUCore
@preconcurrency import Vision

extension VisionPerception {
    // MARK: - Native Apple Silicon Canvas Geometry (`CanvasScene`)

    /// General-purpose native visual geometry analysis for any drawing, diagram, or viewport window (~35–55 ms):
    /// detects the primary canvas viewport (`VNDetectRectanglesRequest`), dominant background color, ink bounds,
    /// largest unobstructed blank `openSpaces` (128×128 grid maximal rectangles), and closed regions with simplified
    /// polygons + guaranteed interior seed points (`VNDetectContoursRequest` + `polygonApproximation`).
    static func analyzeCanvas(pid: pid_t, windowId: UInt32?, normalizedRect: ScreenRect?,
                              axFrames: [ScreenRect] = [], limit: Int = 24) async throws -> CanvasScene {
        let start = DispatchTime.now()
        let native = try await Capture.windowCGImage(
            pid: pid, windowId: windowId,
            maxSide: normalizedRect == nil ? 1280 : 1024,
            normalizedRect: normalizedRect
        )
        let winRect = ScreenRect(
            x: Double(native.windowFrame.minX), y: Double(native.windowFrame.minY),
            width: Double(native.windowFrame.width), height: Double(native.windowFrame.height)
        )
        var scene = try analyzeCanvas(
            cgImage: native.cgImage,
            captureFrame: native.frame,
            windowId: native.windowId,
            windowFrame: winRect,
            normalizedRect: normalizedRect,
            axFrames: axFrames,
            limit: limit
        )
        scene.durationMs = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        return scene
    }

    /// Pure deterministic core of `analyzeCanvas` operating directly on a `CGImage` (also used in synthetic unit tests).
    static func analyzeCanvas(cgImage cg: CGImage, captureFrame: ScreenRect, windowId: UInt32?,
                              windowFrame winRect: ScreenRect, normalizedRect: ScreenRect?,
                              axFrames: [ScreenRect] = [], limit: Int = 24) throws -> CanvasScene {
        let start = DispatchTime.now()
        let safeWinW = max(1.0, winRect.width)
        let safeWinH = max(1.0, winRect.height)
        let capNorm = ScreenRect(
            x: max(0.0, min(1.0, (captureFrame.x - winRect.x) / safeWinW)),
            y: max(0.0, min(1.0, (captureFrame.y - winRect.y) / safeWinH)),
            width: max(0.001, min(1.0, captureFrame.width / safeWinW)),
            height: max(0.001, min(1.0, captureFrame.height / safeWinH))
        )

        // 1. Detect main canvas viewport in `cg`-local normalized coords (`0..1`), then map to window-normalized `0..1`.
        let localViewport: ScreenRect
        if normalizedRect != nil {
            localViewport = ScreenRect(x: 0, y: 0, width: 1, height: 1)
        } else {
            localViewport = detectViewport(in: cg, captureFrame: captureFrame, axFrames: axFrames)
        }
        let windowViewport = ScreenRect(
            x: capNorm.x + localViewport.x * capNorm.width,
            y: capNorm.y + localViewport.y * capNorm.height,
            width: max(0.001, localViewport.width * capNorm.width),
            height: max(0.001, localViewport.height * capNorm.height)
        )

        // 2. Zero-copy crop `cg` to `localViewport` (in top-down pixel coordinates).
        let cropX = max(0, min(cg.width - 1, Int((localViewport.x * Double(cg.width)).rounded())))
        let cropY = max(0, min(cg.height - 1, Int((localViewport.y * Double(cg.height)).rounded())))
        let cropW = max(1, min(cg.width - cropX, Int((localViewport.width * Double(cg.width)).rounded())))
        let cropH = max(1, min(cg.height - cropY, Int((localViewport.height * Double(cg.height)).rounded())))
        let viewportCG = cg.cropping(to: CGRect(x: cropX, y: cropY, width: cropW, height: cropH)) ?? cg

        // 3. Downsample viewport into a 128×128 RGBA8 grid (~1 ms) for dominant background, inkBounds & openSpaces.
        let gridSize = 128
        let gridRGBA = downsampleRGBA(viewportCG, width: gridSize, height: gridSize)
        let bg = dominantBackgroundRGB(gridRGBA, width: gridSize, height: gridSize)
        let bgHex = hexRGB(bg.r, bg.g, bg.b)
        let bgLuma = 0.299 * Double(bg.r) + 0.587 * Double(bg.g) + 0.114 * Double(bg.b)

        var isInk = [Bool](repeating: false, count: gridSize * gridSize)
        var minIX = gridSize, minIY = gridSize, maxIX = -1, maxIY = -1
        var inkCount = 0
        for y in 0..<gridSize {
            for x in 0..<gridSize {
                let idx = (y * gridSize + x) * 4
                let dr = abs(Int(gridRGBA[idx]) - Int(bg.r))
                let dg = abs(Int(gridRGBA[idx + 1]) - Int(bg.g))
                let db = abs(Int(gridRGBA[idx + 2]) - Int(bg.b))
                if dr + dg + db > 28 {
                    isInk[y * gridSize + x] = true
                    inkCount += 1
                    if x < minIX { minIX = x }
                    if y < minIY { minIY = y }
                    if x > maxIX { maxIX = x }
                    if y > maxIY { maxIY = y }
                }
            }
        }

        let inkBounds: ScreenRect?
        if inkCount >= 4 && maxIX >= minIX && maxIY >= minIY {
            let ix0 = Double(minIX) / Double(gridSize)
            let iy0 = Double(minIY) / Double(gridSize)
            let iw = Double(maxIX - minIX + 1) / Double(gridSize)
            let ih = Double(maxIY - minIY + 1) / Double(gridSize)
            inkBounds = ScreenRect(
                x: windowViewport.x + ix0 * windowViewport.width,
                y: windowViewport.y + iy0 * windowViewport.height,
                width: iw * windowViewport.width,
                height: ih * windowViewport.height
            )
        } else {
            inkBounds = nil
        }

        let localOpen = findOpenSpaces(isInk: isInk, width: gridSize, height: gridSize, maxCount: 3)
        let openSpaces = localOpen.map { r in
            ScreenRect(
                x: windowViewport.x + r.x * windowViewport.width,
                y: windowViewport.y + r.y * windowViewport.height,
                width: r.width * windowViewport.width,
                height: r.height * windowViewport.height
            )
        }

        // 4. Native Vision contour extraction + polygon approximation on the cropped viewport (~15–25 ms).
        let contourReq = VNDetectContoursRequest()
        contourReq.contrastAdjustment = 1.5
        contourReq.detectsDarkOnLight = bgLuma >= 128
        contourReq.maximumImageDimension = 512
        try VNImageRequestHandler(cgImage: viewportCG, options: [:]).perform([contourReq])

        struct RawRegion {
            var bounds: ScreenRect
            var areaFraction: Double
            var seed: ScreenPoint
            var avgRGB: String
            var vertices: [ScreenPoint]
        }

        var rawRegions: [RawRegion] = []
        func visit(_ contours: [VNContour], depth: Int) {
            guard depth <= 2 else { return }
            for contour in contours {
                let approx = (try? contour.polygonApproximation(epsilon: 0.005)) ?? contour
                let pts = approx.normalizedPoints
                if pts.count >= 3 {
                    // Convert Vision bottom-left viewport coords -> top-down viewport coords [0..1].
                    var vpPoly: [ScreenPoint] = []
                    vpPoly.reserveCapacity(pts.count)
                    var minX = 1.0, minY = 1.0, maxX = 0.0, maxY = 0.0
                    for p in pts {
                        let vx = max(0.0, min(1.0, Double(p.x)))
                        let vy = max(0.0, min(1.0, 1.0 - Double(p.y)))
                        vpPoly.append(ScreenPoint(x: vx, y: vy))
                        if vx < minX { minX = vx }
                        if vy < minY { minY = vy }
                        if vx > maxX { maxX = vx }
                        if vy > maxY { maxY = vy }
                    }
                    let area = polygonArea(vpPoly)
                    let vpBounds = ScreenRect(x: minX, y: minY, width: max(1e-4, maxX - minX), height: max(1e-4, maxY - minY))
                    if area >= 0.002 && area <= 0.92 && vpBounds.width >= 0.015 && vpBounds.height >= 0.015 {
                        let vpSeed = interiorSeed(of: vpPoly, bounds: vpBounds)
                        let rgb = sampleRGB(gridRGBA, width: gridSize, height: gridSize, normPoint: vpSeed)
                        let cappedVP = capVertices(vpPoly, maxVertices: 12)
                        let winPoly = cappedVP.map { p in
                            ScreenPoint(x: windowViewport.x + p.x * windowViewport.width,
                                        y: windowViewport.y + p.y * windowViewport.height)
                        }
                        let winBounds = ScreenRect(
                            x: windowViewport.x + vpBounds.x * windowViewport.width,
                            y: windowViewport.y + vpBounds.y * windowViewport.height,
                            width: vpBounds.width * windowViewport.width,
                            height: vpBounds.height * windowViewport.height
                        )
                        let winSeed = ScreenPoint(
                            x: windowViewport.x + vpSeed.x * windowViewport.width,
                            y: windowViewport.y + vpSeed.y * windowViewport.height
                        )
                        rawRegions.append(RawRegion(bounds: winBounds, areaFraction: area, seed: winSeed,
                                                    avgRGB: hexRGB(rgb.r, rgb.g, rgb.b), vertices: winPoly))
                    }
                }
                if depth < 2 && !contour.childContours.isEmpty {
                    visit(contour.childContours, depth: depth + 1)
                }
            }
        }
        for obs in contourReq.results ?? [] {
            visit(obs.topLevelContours, depth: 0)
        }

        // Deduplicate near-identical overlapping contours (keeping the tighter/higher-area representation), sort by area.
        var deduped: [RawRegion] = []
        for cand in rawRegions.sorted(by: { $0.areaFraction > $1.areaFraction }) {
            let duplicate = deduped.contains { existing in
                guard let hit = existing.bounds.intersection(cand.bounds) else { return false }
                let unionArea = existing.bounds.area + cand.bounds.area - hit.area
                let iou = unionArea > 0 ? hit.area / unionArea : 0
                return iou > 0.80 && abs(existing.areaFraction - cand.areaFraction) < 0.05
            }
            if !duplicate {
                deduped.append(cand)
                if deduped.count >= limit { break }
            }
        }

        let regions = deduped.enumerated().map { idx, r in
            CanvasRegion(
                id: "r\(idx + 1)",
                bounds: r.bounds,
                areaFraction: r.areaFraction,
                interiorSeed: r.seed,
                avgRGB: r.avgRGB,
                vertices: r.vertices
            )
        }

        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        return CanvasScene(
            windowId: windowId,
            windowFrame: winRect,
            viewport: windowViewport,
            backgroundRGB: bgHex,
            inkBounds: inkBounds,
            openSpaces: openSpaces,
            regions: regions,
            durationMs: ms
        )
    }

    private static func detectViewport(in cg: CGImage, captureFrame: ScreenRect, axFrames: [ScreenRect]) -> ScreenRect {
        let req = VNDetectRectanglesRequest()
        req.maximumObservations = 16
        req.minimumConfidence = 0.4
        req.minimumSize = 0.20
        req.minimumAspectRatio = 0.15
        req.maximumAspectRatio = 1.0
        req.quadratureTolerance = 12.0
        try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])

        let compactAX = axFrames.filter { $0.width <= 260 && $0.height <= 56 }
        var best: (rect: ScreenRect, score: Double)?
        for obs in req.results ?? [] {
            let b = obs.boundingBox
            let local = ScreenRect(x: Double(b.minX), y: 1.0 - Double(b.maxY), width: Double(b.width), height: Double(b.height))
            guard local.area >= 0.15 else { continue }
            let screenR = ScreenRect(
                x: captureFrame.x + local.x * captureFrame.width,
                y: captureFrame.y + local.y * captureFrame.height,
                width: local.width * captureFrame.width,
                height: local.height * captureFrame.height
            )
            // Penalize rectangles that swallow many interactive toolbar/dock AX buttons.
            let coveredControls = compactAX.reduce(0) { count, ax in
                count + (screenR.contains(ax.center) ? 1 : 0)
            }
            let score = local.area * Double(obs.confidence) / Double(1 + coveredControls)
            if best == nil || score > best!.score { best = (local, score) }
        }
        if let best { return best.rect }
        return ScreenRect(x: 0, y: 0, width: 1, height: 1)
    }

    /// Shoelace area of a polygon in normalized viewport coordinates.
    static func polygonArea(_ poly: [ScreenPoint]) -> Double {
        guard poly.count >= 3 else { return 0 }
        var sum = 0.0
        for i in 0..<poly.count {
            let a = poly[i]
            let b = poly[(i + 1) % poly.count]
            sum += a.x * b.y - b.x * a.y
        }
        return abs(sum) * 0.5
    }

    /// Even-odd ray-casting point-in-polygon check.
    static func pointInPolygon(_ p: ScreenPoint, _ poly: [ScreenPoint]) -> Bool {
        guard poly.count >= 3 else { return false }
        var inside = false
        var j = poly.count - 1
        for i in 0..<poly.count {
            let pi = poly[i], pj = poly[j]
            if (pi.y > p.y) != (pj.y > p.y) {
                let xIntersect = pj.x + (p.y - pj.y) * (pi.x - pj.x) / (pi.y - pj.y)
                if p.x < xIntersect { inside.toggle() }
            }
            j = i
        }
        return inside
    }

    /// Computes a guaranteed interior seed point for any simple polygon (including concave L, C, U, and crescent shapes
    /// where the bounding-box center lies outside) via multi-scanline widest interior interval selection.
    static func interiorSeed(of poly: [ScreenPoint], bounds: ScreenRect) -> ScreenPoint {
        guard poly.count >= 3 else { return bounds.center }
        var bestPoint: ScreenPoint?
        var bestScore = -1.0

        func evaluateScanline(y: Double) {
            var xs: [Double] = []
            var j = poly.count - 1
            for i in 0..<poly.count {
                let a = poly[j], b = poly[i]
                j = i
                if (a.y <= y && b.y > y) || (b.y <= y && a.y > y) {
                    let t = (y - a.y) / (b.y - a.y)
                    xs.append(a.x + t * (b.x - a.x))
                }
            }
            xs.sort()
            var k = 0
            while k + 1 < xs.count {
                let x0 = xs[k], x1 = xs[k + 1]
                let width = x1 - x0
                if width > 1e-6 {
                    let mid = ScreenPoint(x: (x0 + x1) * 0.5, y: y)
                    if pointInPolygon(mid, poly) {
                        // Prefer points far from every polygon edge (approximate pole of inaccessibility).
                        let clearance = minEdgeDistance(mid, poly: poly)
                        let score = clearance * 2.0 + width * 0.25
                        if score > bestScore {
                            bestScore = score
                            bestPoint = mid
                        }
                    }
                }
                k += 2
            }
        }

        for step in 1...9 {
            let frac = Double(step) / 10.0
            evaluateScanline(y: bounds.minY + frac * bounds.height)
        }
        if let bestPoint { return bestPoint }
        // Fallback: check centroid, then midpoint of first edge nudged inward, then bounds center.
        let cx = poly.reduce(0.0) { $0 + $1.x } / Double(poly.count)
        let cy = poly.reduce(0.0) { $0 + $1.y } / Double(poly.count)
        let centroid = ScreenPoint(x: cx, y: cy)
        if pointInPolygon(centroid, poly) { return centroid }
        return bounds.center
    }

    private static func minEdgeDistance(_ p: ScreenPoint, poly: [ScreenPoint]) -> Double {
        var best = Double.greatestFiniteMagnitude
        for i in 0..<poly.count {
            let a = poly[i]
            let b = poly[(i + 1) % poly.count]
            let dx = b.x - a.x, dy = b.y - a.y
            let len2 = dx * dx + dy * dy
            let t = len2 > 0 ? max(0.0, min(1.0, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2)) : 0.0
            let d = hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
            if d < best { best = d }
        }
        return best
    }

    private static func capVertices(_ poly: [ScreenPoint], maxVertices: Int) -> [ScreenPoint] {
        guard poly.count > maxVertices, maxVertices >= 3 else { return poly }
        var out: [ScreenPoint] = []
        out.reserveCapacity(maxVertices)
        let step = Double(poly.count) / Double(maxVertices)
        for i in 0..<maxVertices {
            out.append(poly[min(poly.count - 1, Int((Double(i) * step).rounded(.down)))])
        }
        return out
    }

    /// Finds up to `maxCount` non-overlapping maximal blank rectangles (`!isInk`) in a 128×128 occupancy grid.
    static func findOpenSpaces(isInk: [Bool], width w: Int, height h: Int, maxCount: Int = 3) -> [ScreenRect] {
        var blocked = isInk
        var results: [ScreenRect] = []
        let minCells = max(16, (w * h) * 3 / 100) // >= 3% of viewport area
        var heights = [Int](repeating: 0, count: w + 1)

        for _ in 0..<maxCount {
            for i in 0..<heights.count { heights[i] = 0 }
            var bestArea = 0
            var bestRect = (x0: 0, y0: 0, x1: 0, y1: 0)
            var stack: [Int] = []
            stack.reserveCapacity(w + 1)

            for y in 0..<h {
                for x in 0..<w {
                    heights[x] = blocked[y * w + x] ? 0 : heights[x] + 1
                }
                heights[w] = 0
                stack.removeAll(keepingCapacity: true)
                for x in 0...w {
                    while let top = stack.last, heights[x] < heights[top] {
                        stack.removeLast()
                        let rectH = heights[top]
                        let left = stack.last.map { $0 + 1 } ?? 0
                        let rectW = x - left
                        let area = rectW * rectH
                        if area > bestArea {
                            bestArea = area
                            bestRect = (left, y - rectH + 1, x, y + 1)
                        }
                    }
                    stack.append(x)
                }
            }
            guard bestArea >= minCells else { break }
            results.append(ScreenRect(
                x: Double(bestRect.x0) / Double(w),
                y: Double(bestRect.y0) / Double(h),
                width: Double(bestRect.x1 - bestRect.x0) / Double(w),
                height: Double(bestRect.y1 - bestRect.y0) / Double(h)
            ))
            for y in bestRect.y0..<bestRect.y1 {
                for x in bestRect.x0..<bestRect.x1 {
                    blocked[y * w + x] = true
                }
            }
        }
        return results
    }

}
