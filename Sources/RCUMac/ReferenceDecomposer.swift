import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Darwin
import Foundation
import ImageIO
import RCUCore
import UniformTypeIdentifiers
import Vision

/// On-device reference image decomposer: extracts perceptual color layers (Metal CoreImage
/// `CIKMeans` + `CIPalettize` + Felzenszwalb-Huttenlocher DT interior seeds) and single-pass
/// cubic Bezier strokes (Zhang-Suen 1 px centerline skeletonization for `lineart`, or
/// `VNDetectContoursRequest` for `contours`).
public enum ReferenceDecomposer {
    public enum Mode: String, Codable, Hashable, Sendable, CaseIterable {
        case lineart
        case contours
    }

    public struct Failure: Error, CustomStringConvertible, Sendable {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var description: String { message }
    }

    /// Maximum allowed image file size (25 MB), matching safe-file policy.
    public static let maxImageBytes = 25 << 20

    /// Shared Metal-backed CoreImage context (`CIContext` is thread-safe per Apple documentation).
    private static let ciContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .cacheIntermediates: false,
    ])

    // MARK: - Safe File Loading (mirrors `ProgramFile` security rules)

    private static let refusedExactNames: Set<String> = [
        ".env", ".netrc", ".pgpass", ".npmrc", ".pypirc",
        "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa",
        "credentials", "credentials.json", "secrets", "secrets.json",
        "keys.json", "tokens.json", "keychain",
    ]

    private static let refusedExtensions: Set<String> = [
        "pem", "key", "p12", "pfx", "jks", "keystore", "kdbx",
    ]

    /// Reads an image file safely: refuses `.env`/key/credential files, symlinks (`O_NOFOLLOW`),
    /// non-regular files, files not owned by the current user, `keyFiles` inodes, and files > 25 MB.
    public static func loadSafeImageData(at path: String, keyFiles: [String] = []) throws -> Data {
        let expanded = (path as NSString).expandingTildeInPath
        guard !expanded.isEmpty else {
            throw Failure("the image path is empty")
        }

        let lowerPath = expanded.lowercased()
        let name = (expanded as NSString).lastPathComponent.lowercased()
        let ext = (expanded as NSString).pathExtension.lowercased()

        if name == ".env" || name.hasPrefix(".env.") {
            throw Failure("\(path) is an environment file; it is not read")
        }
        if refusedExactNames.contains(name) || refusedExtensions.contains(ext) {
            throw Failure("\(path) appears to be a credential or key file; it is not read")
        }
        if lowerPath.contains("/.ssh/") || lowerPath.contains("/.aws/") {
            throw Failure("\(path) is inside a credential directory; it is not read")
        }

        let fd = open(expanded, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            if code == ELOOP {
                throw Failure("\(path) is a symbolic link; give the path of the image file itself")
            }
            if code == ENOENT {
                throw Failure("\(path) does not exist")
            }
            throw Failure("\(path) cannot be opened: \(String(cString: strerror(code)))")
        }

        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw Failure("\(path) cannot be inspected")
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw Failure("\(path) is not a regular file")
        }
        guard info.st_uid == getuid() else {
            throw Failure("\(path) is not owned by you")
        }

        let holdsKeys = keyFiles.contains { keyFile in
            var key = stat()
            return stat((keyFile as NSString).expandingTildeInPath, &key) == 0
                && key.st_dev == info.st_dev
                && key.st_ino == info.st_ino
        }
        guard !holdsKeys else {
            throw Failure("\(path) holds model keys; it is not read")
        }

        let tooLarge = Failure("\(path) is larger than \(maxImageBytes >> 20) MB")
        guard info.st_size > 0 else {
            throw Failure("\(path) is empty")
        }
        guard info.st_size <= maxImageBytes else {
            throw tooLarge
        }

        let data = (try? handle.read(upToCount: maxImageBytes + 1)) ?? Data()
        guard !data.isEmpty else {
            throw Failure("\(path) could not be read")
        }
        guard data.count <= maxImageBytes else {
            throw tooLarge
        }
        return data
    }

    // MARK: - Public Decompose Entry Points

    /// Safely loads and decomposes an image file on disk into strokes, perceptual color layers,
    /// and a ~320 px quantized preview JPEG.
    public static func decompose(
        imagePath: String,
        mode: Mode = .lineart,
        maxColors: Int = 10,
        maxStrokes: Int = 120,
        minArea: Double = 0.002,
        smooth: Bool = true,
        keyFiles: [String] = []
    ) throws -> (reference: DecomposedReference, previewJPEG: Data?) {
        let data = try loadSafeImageData(at: imagePath, keyFiles: keyFiles)
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw Failure("\(imagePath) is not a supported image format")
        }
        return try decompose(
            cgImage: cgImage,
            mode: mode,
            maxColors: maxColors,
            maxStrokes: maxStrokes,
            minArea: minArea,
            smooth: smooth
        )
    }

    /// Pure in-memory decomposition of a `CGImage` into centerline/contour cubic Bezier strokes,
    /// perceptual color layers with DT interior seeds, and a ~320 px quantized preview JPEG.
    public static func decompose(
        cgImage: CGImage,
        mode: Mode = .lineart,
        maxColors: Int = 10,
        maxStrokes: Int = 120,
        minArea: Double = 0.002,
        smooth: Bool = true
    ) throws -> (reference: DecomposedReference, previewJPEG: Data?) {
        let origW = cgImage.width
        let origH = cgImage.height
        guard origW >= 2, origH >= 2 else {
            throw Failure("image dimensions (\(origW)x\(origH)) are too small")
        }

        let clampedColors = max(1, min(16, maxColors))
        let clampedStrokes = max(1, min(500, maxStrokes))
        let clampedMinArea = max(0.0001, min(0.5, minArea))

        // 1. Perceptual color-layer decomposition (Metal CoreImage kMeans + palettize + DT seeds).
        let (layers, previewJPEG) = decomposeColorLayers(
            cgImage: cgImage,
            maxColors: clampedColors,
            minArea: clampedMinArea,
            smooth: smooth
        )

        // 2. Stroke extraction (`lineart` = 1 px centerline skeleton + DT pressure; `contours` = Vision).
        let inkStrokes: [DecomposedStroke]
        switch mode {
        case .lineart:
            inkStrokes = extractLineartStrokes(
                cgImage: cgImage,
                maxStrokes: clampedStrokes
            )
        case .contours:
            inkStrokes = extractContourStrokes(
                cgImage: cgImage,
                maxStrokes: clampedStrokes
            )
        }

        let ref = DecomposedReference(
            id: "",
            width: origW,
            height: origH,
            mode: mode.rawValue,
            inkStrokes: inkStrokes,
            layers: layers
        )
        return (ref, previewJPEG)
    }

    // MARK: - Color-Layer Decomposition (Metal CoreImage + DT Interior Seeds)

    private struct RGB8: Hashable {
        let r: UInt8
        let g: UInt8
        let b: UInt8

        var hex: String {
            String(format: "#%02X%02X%02X", r, g, b)
        }
    }

    private static func decomposeColorLayers(
        cgImage: CGImage,
        maxColors: Int,
        minArea: Double,
        smooth: Bool
    ) -> ([DecomposedColorLayer], Data?) {
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        let origW = cgImage.width
        let origH = cgImage.height

        // Working image up to 512 px max side for fast palettization + DT + boundary tracing.
        let (workW, workH) = scaledDimensions(width: origW, height: origH, maxSide: 512)
        let scaleX = CGFloat(workW) / CGFloat(origW)
        let scaleY = CGFloat(workH) / CGFloat(origH)

        var workCI = CIImage(cgImage: cgImage)
            .transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            .cropped(to: CGRect(x: 0, y: 0, width: workW, height: workH))

        if smooth, min(workW, workH) >= 32 {
            let median = CIFilter.median()
            median.inputImage = workCI.clampedToExtent()
            if let smoothed = median.outputImage?.cropped(to: workCI.extent) {
                workCI = smoothed
            }
        }

        // 256 px proxy for CIELAB k-means clustering.
        let (proxyW, proxyH) = scaledDimensions(width: workW, height: workH, maxSide: 256)
        let proxyCI = workCI
            .transformed(by: CGAffineTransform(
                scaleX: CGFloat(proxyW) / CGFloat(workW),
                y: CGFloat(proxyH) / CGFloat(workH)
            ))
            .cropped(to: CGRect(x: 0, y: 0, width: proxyW, height: proxyH))

        let rawPalette = extractKMeansPalette(proxyCI: proxyCI, count: maxColors, colorSpace: sRGB)
        let palette = deduplicatePalette(rawPalette, deltaEThreshold: 6.0)
        guard !palette.isEmpty else {
            return ([], encodePreviewJPEG(from: cgImage, maxSide: 320))
        }

        // Render working image once so non-dark color masks can tuck 1 px under dark ink pixels.
        let workCG = ciContext.createCGImage(workCI, from: workCI.extent, format: .RGBA8, colorSpace: sRGB) ?? cgImage

        // Palettize working image perceptually on GPU.
        let palettizedCG: CGImage
        if let paletteCI = makePaletteCIImage(palette, colorSpace: sRGB) {
            let pal = CIFilter.palettize()
            pal.inputImage = workCI
            pal.paletteImage = paletteCI
            pal.perceptual = true
            if let outCI = pal.outputImage?.cropped(to: workCI.extent),
               let cg = ciContext.createCGImage(outCI, from: workCI.extent, format: .RGBA8, colorSpace: sRGB) {
                palettizedCG = cg
            } else {
                palettizedCG = workCG
            }
        } else {
            palettizedCG = workCG
        }

        let previewJPEG = encodePreviewJPEG(from: palettizedCG, maxSide: 320)

        guard let rgba = renderRGBA8TopLeft(palettizedCG, width: workW, height: workH) else {
            return ([], previewJPEG)
        }
        let workRGBA = renderRGBA8TopLeft(workCG, width: workW, height: workH)

        let totalPixels = workW * workH
        var workLuma = [Float](repeating: 255.0, count: totalPixels)
        if let workRGBA {
            for p in 0..<totalPixels {
                let i = p * 4
                let a = workRGBA[i + 3]
                guard a >= 128 else { continue }
                let luma = 0.299 * Float(workRGBA[i])
                    + 0.587 * Float(workRGBA[i + 1])
                    + 0.114 * Float(workRGBA[i + 2])
                workLuma[p] = a == 255 ? luma : luma * (255.0 / Float(a))
            }
        }
        var labels = [Int](repeating: 0, count: totalPixels)
        var counts = [Int](repeating: 0, count: palette.count)

        // Exact-or-nearest palette index assignment per pixel.
        var exactLookup: [UInt32: Int] = [:]
        exactLookup.reserveCapacity(palette.count)
        for (idx, c) in palette.enumerated() {
            let key = (UInt32(c.r) << 16) | (UInt32(c.g) << 8) | UInt32(c.b)
            exactLookup[key] = idx
        }

        for p in 0..<totalPixels {
            let i = p * 4
            let r = rgba[i], g = rgba[i + 1], b = rgba[i + 2]
            let key = (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
            let idx: Int
            if let exact = exactLookup[key] {
                idx = exact
            } else {
                var bestIdx = 0
                var bestDist = Int.max
                for (ci, c) in palette.enumerated() {
                    let dr = Int(r) - Int(c.r)
                    let dg = Int(g) - Int(c.g)
                    let db = Int(b) - Int(c.b)
                    let d = dr * dr + dg * dg + db * db
                    if d < bestDist {
                        bestDist = d
                        bestIdx = ci
                    }
                }
                idx = bestIdx
            }
            labels[p] = idx
            counts[idx] += 1
        }

        let viewBoxH = 1000.0 * Double(workH) / Double(workW)
        var rawLayers: [DecomposedColorLayer] = []

        for colorIdx in palette.indices {
            let areaFrac = Double(counts[colorIdx]) / Double(totalPixels)
            guard areaFrac >= minArea else { continue }

            // Binary barrier: 0 inside this color, 255 outside.
            var barrier = [UInt8](repeating: 255, count: totalPixels)
            for p in 0..<totalPixels where labels[p] == colorIdx {
                barrier[p] = 0
            }

            let dtSq = VisionPerception.euclideanDistanceTransform2D(barrier: barrier, width: workW, height: workH)
            let comps = filterFringeComponents(
                barrier: &barrier,
                dtSq: dtSq,
                width: workW,
                height: workH,
                minSeedPixels: max(4, Int(Double(totalPixels) * minArea * 0.25))
            )

            let seeds = comps.prefix(6).map { comp in
                ScreenPoint(
                    x: (Double(comp.seedX) + 0.5) / Double(workW),
                    y: (Double(comp.seedY) + 0.5) / Double(workH)
                )
            }
            let maxClearance = comps.first?.clearancePx ?? 0.0

            // Tuck non-dark color layers 1 px under bordering dark ink lines before contour tracing
            // so painted fills do not leave 1 px background slivers against ink without bleeding into light neighbors.
            let c = palette[colorIdx]
            let paletteLuma = 0.299 * Double(c.r) + 0.587 * Double(c.g) + 0.114 * Double(c.b)
            if paletteLuma >= 75.0 {
                dilateMaskIntoDarkInk(
                    barrier: &barrier,
                    workLuma: workLuma,
                    width: workW,
                    height: workH
                )
            }

            let boundaryStrokes = traceMaskBoundaryStrokes(
                barrier: barrier,
                width: workW,
                height: workH,
                viewBoxH: viewBoxH,
                maxLoops: 48
            )

            rawLayers.append(DecomposedColorLayer(
                index: 0,
                hex: palette[colorIdx].hex,
                areaFraction: areaFrac,
                seeds: seeds,
                clearancePx: maxClearance,
                strokes: boundaryStrokes
            ))
        }

        // Order back-to-front by area descending and assign 1-based indices.
        rawLayers.sort { $0.areaFraction > $1.areaFraction }
        for i in rawLayers.indices {
            rawLayers[i].index = i + 1
        }
        return (rawLayers, previewJPEG)
    }

    private static func extractKMeansPalette(proxyCI: CIImage, count: Int, colorSpace: CGColorSpace) -> [RGB8] {
        let targetK = max(1, count)
        let seedColors = deterministicColorSeeds(from: proxyCI, count: targetK, colorSpace: colorSpace)
        let effectiveK = seedColors.isEmpty ? targetK : min(targetK, seedColors.count)

        let filter = CIFilter.kMeans()
        filter.inputImage = proxyCI
        filter.extent = proxyCI.extent
        filter.count = effectiveK
        filter.passes = 5
        filter.perceptual = false
        if !seedColors.isEmpty, let seedCI = makePaletteCIImage(Array(seedColors.prefix(effectiveK)), colorSpace: colorSpace) {
            filter.setValue(seedCI, forKey: "inputMeans")
        }

        guard let outCI = filter.outputImage else { return seedColors }
        let k = Int(outCI.extent.width.rounded())
        guard k > 0 else { return seedColors }

        // `CIKMeans` encodes cluster weight in alpha (premultiplied in linear space);
        // read cluster weights from the raw output and extract exact unscaled sRGB via `settingAlphaOne`.
        var weightsBuf = [UInt8](repeating: 0, count: k * 4)
        ciContext.render(
            outCI,
            toBitmap: &weightsBuf,
            rowBytes: k * 4,
            bounds: outCI.extent,
            format: .RGBA8,
            colorSpace: colorSpace
        )

        let opaqueCI = outCI.settingAlphaOne(in: outCI.extent)
        var rgbBuf = [UInt8](repeating: 0, count: k * 4)
        ciContext.render(
            opaqueCI,
            toBitmap: &rgbBuf,
            rowBytes: k * 4,
            bounds: outCI.extent,
            format: .RGBA8,
            colorSpace: colorSpace
        )

        var colors: [RGB8] = []
        colors.reserveCapacity(k)
        for i in 0..<k {
            let base = i * 4
            if weightsBuf[base + 3] == 0 { continue }
            colors.append(RGB8(r: rgbBuf[base], g: rgbBuf[base + 1], b: rgbBuf[base + 2]))
        }
        return colors.isEmpty ? seedColors : colors
    }

    /// Deterministic farthest-color-first seeding from a tiny 64 px proxy grid so Metal `CIKMeans`
    /// reliably represents every distinct perceptual color region (never missing minority color blocks).
    private static func deterministicColorSeeds(from proxyCI: CIImage, count: Int, colorSpace: CGColorSpace) -> [RGB8] {
        let ext = proxyCI.extent
        let srcW = max(1, Int(ext.width.rounded()))
        let srcH = max(1, Int(ext.height.rounded()))
        let (gw, gh) = scaledDimensions(width: srcW, height: srcH, maxSide: 64)
        let gridCI = proxyCI
            .transformed(by: CGAffineTransform(
                scaleX: CGFloat(gw) / CGFloat(srcW),
                y: CGFloat(gh) / CGFloat(srcH)
            ))
            .cropped(to: CGRect(x: 0, y: 0, width: gw, height: gh))

        var buf = [UInt8](repeating: 0, count: gw * gh * 4)
        ciContext.render(
            gridCI,
            toBitmap: &buf,
            rowBytes: gw * 4,
            bounds: CGRect(x: 0, y: 0, width: gw, height: gh),
            format: .RGBA8,
            colorSpace: colorSpace
        )

        struct Bucket {
            var count: Int = 0
            var sumR: Int = 0
            var sumG: Int = 0
            var sumB: Int = 0
        }
        var buckets: [Int: Bucket] = [:]
        var validPixels = 0
        for p in 0..<(gw * gh) {
            let i = p * 4
            if buf[i + 3] < 128 { continue }
            let r = Int(buf[i]), g = Int(buf[i + 1]), b = Int(buf[i + 2])
            let key = ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3)
            var entry = buckets[key] ?? Bucket()
            entry.count += 1
            entry.sumR += r
            entry.sumG += g
            entry.sumB += b
            buckets[key] = entry
            validPixels += 1
        }
        guard validPixels > 0 else { return [] }

        let minBucketCount = max(1, validPixels / 500)
        var candidates: [(rgb: RGB8, lab: CIELAB, count: Int)] = buckets.values
            .filter { $0.count >= minBucketCount }
            .map { b in
                let rgb = RGB8(
                    r: UInt8(b.sumR / b.count),
                    g: UInt8(b.sumG / b.count),
                    b: UInt8(b.sumB / b.count)
                )
                return (rgb, ColourSample.srgbToLab(r: rgb.r, g: rgb.g, b: rgb.b), b.count)
            }
        if candidates.isEmpty {
            candidates = buckets.values.map { b in
                let rgb = RGB8(
                    r: UInt8(b.sumR / b.count),
                    g: UInt8(b.sumG / b.count),
                    b: UInt8(b.sumB / b.count)
                )
                return (rgb, ColourSample.srgbToLab(r: rgb.r, g: rgb.g, b: rgb.b), b.count)
            }
        }
        candidates.sort { $0.count > $1.count }
        guard let first = candidates.first else { return [] }

        var chosen: [(rgb: RGB8, lab: CIELAB)] = [(first.rgb, first.lab)]
        while chosen.count < count {
            var bestIdx: Int?
            var bestDist = 0.0
            for (idx, cand) in candidates.enumerated() {
                var minD = Double.infinity
                for existing in chosen {
                    let d = ColourSample.deltaE2000(existing.lab, cand.lab)
                    if d < minD { minD = d }
                }
                if minD > bestDist {
                    bestDist = minD
                    bestIdx = idx
                }
            }
            guard let bestIdx, bestDist >= 4.0 else { break }
            chosen.append((candidates[bestIdx].rgb, candidates[bestIdx].lab))
        }
        return chosen.map(\.rgb)
    }

    private static func deduplicatePalette(_ colors: [RGB8], deltaEThreshold: Double) -> [RGB8] {
        var kept: [RGB8] = []
        var keptLabs: [CIELAB] = []
        for c in colors {
            let lab = ColourSample.srgbToLab(r: c.r, g: c.g, b: c.b)
            let isDup = keptLabs.contains { existing in
                ColourSample.deltaE2000(existing, lab) < deltaEThreshold
            }
            if !isDup {
                kept.append(c)
                keptLabs.append(lab)
            }
        }
        return kept
    }

    private static func makePaletteCIImage(_ palette: [RGB8], colorSpace: CGColorSpace) -> CIImage? {
        guard !palette.isEmpty else { return nil }
        var bytes = [UInt8](repeating: 255, count: palette.count * 4)
        for (i, c) in palette.enumerated() {
            let base = i * 4
            bytes[base] = c.r
            bytes[base + 1] = c.g
            bytes[base + 2] = c.b
            bytes[base + 3] = 255
        }
        return CIImage(
            bitmapData: Data(bytes),
            bytesPerRow: palette.count * 4,
            size: CGSize(width: palette.count, height: 1),
            format: .RGBA8,
            colorSpace: colorSpace
        )
    }

    struct ColorComponent: Sendable {
        let area: Int
        let seedX: Int
        let seedY: Int
        let clearancePx: Double
    }

    /// 4-connected component analysis on open pixels (`barrier[p] == 0`):
    /// strips tiny low-clearance anti-aliased ink-fringe speckles (`barrier[p] = 255`) when a layer's
    /// largest component has `>= 80` pixels, while keeping genuine compact round features (`clearancePx >= 1.85`)
    /// and standalone minority-color layers. Returns surviving components meeting `minSeedPixels`, sorted by area descending.
    static func filterFringeComponents(
        barrier: inout [UInt8],
        dtSq: [Float],
        width w: Int,
        height h: Int,
        minSeedPixels: Int
    ) -> [ColorComponent] {
        let n = w * h
        guard n > 0, barrier.count == n, dtSq.count == n else { return [] }

        var compIds = [Int](repeating: -1, count: n)
        var queue = [Int]()
        queue.reserveCapacity(1024)
        var allComponents: [ColorComponent] = []
        var largestCompPixels = 0

        for start in 0..<n {
            if barrier[start] != 0 || compIds[start] != -1 { continue }
            let cid = allComponents.count
            compIds[start] = cid
            queue.removeAll(keepingCapacity: true)
            queue.append(start)

            var head = 0
            var bestIdx = start
            var bestDt = dtSq[start]

            while head < queue.count {
                let p = queue[head]
                head += 1

                if dtSq[p] > bestDt {
                    bestDt = dtSq[p]
                    bestIdx = p
                }

                let x = p % w
                let y = p / w
                if x > 0 {
                    let nb = p - 1
                    if barrier[nb] == 0 && compIds[nb] == -1 { compIds[nb] = cid; queue.append(nb) }
                }
                if x + 1 < w {
                    let nb = p + 1
                    if barrier[nb] == 0 && compIds[nb] == -1 { compIds[nb] = cid; queue.append(nb) }
                }
                if y > 0 {
                    let nb = p - w
                    if barrier[nb] == 0 && compIds[nb] == -1 { compIds[nb] = cid; queue.append(nb) }
                }
                if y + 1 < h {
                    let nb = p + w
                    if barrier[nb] == 0 && compIds[nb] == -1 { compIds[nb] = cid; queue.append(nb) }
                }
            }

            let area = queue.count
            if area > largestCompPixels {
                largestCompPixels = area
            }
            let clearance = bestDt >= 1e11 ? Double(min(w, h)) * 0.5 : Double(bestDt).squareRoot()
            allComponents.append(ColorComponent(
                area: area,
                seedX: bestIdx % w,
                seedY: bestIdx / w,
                clearancePx: clearance
            ))
        }

        var stripped = [Bool](repeating: false, count: allComponents.count)
        if largestCompPixels >= 80 {
            let fringeMaxPixels = max(14, Int(0.00025 * Double(n)))
            var anyStripped = false
            for (cid, comp) in allComponents.enumerated() {
                if comp.area < fringeMaxPixels
                    && comp.area * 12 < largestCompPixels
                    && comp.clearancePx < 1.85 {
                    stripped[cid] = true
                    anyStripped = true
                }
            }
            if anyStripped {
                for p in 0..<n {
                    let cid = compIds[p]
                    if cid >= 0 && stripped[cid] {
                        barrier[p] = 255
                    }
                }
            }
        }

        var components: [ColorComponent] = []
        components.reserveCapacity(allComponents.count)
        for (cid, comp) in allComponents.enumerated() where !stripped[cid] && comp.area >= minSeedPixels {
            components.append(comp)
        }
        components.sort { $0.area > $1.area }
        return components
    }

    /// Dilates a cleaned foreground mask (`barrier == 0`) by 1 px (4-connected) strictly into
    /// dark-ink pixels (`workLuma < inkLumaThreshold`), preventing bleed across adjacent non-ink colors.
    static func dilateMaskIntoDarkInk(
        barrier: inout [UInt8],
        workLuma: [Float],
        width w: Int,
        height h: Int,
        inkLumaThreshold: Float = 60.0
    ) {
        let n = w * h
        guard n > 0, barrier.count == n, workLuma.count == n else { return }
        let source = barrier
        for y in 0..<h {
            let row = y * w
            for x in 0..<w {
                let p = row + x
                guard source[p] != 0, workLuma[p] < inkLumaThreshold else { continue }
                let touchesForeground =
                    (x > 0 && source[p - 1] == 0)
                    || (x + 1 < w && source[p + 1] == 0)
                    || (y > 0 && source[p - w] == 0)
                    || (y + 1 < h && source[p + w] == 0)
                if touchesForeground {
                    barrier[p] = 0
                }
            }
        }
    }

    /// Traces closed boundary loops around `barrier[p] == 0` regions on the pixel-edge grid.
    private static func traceMaskBoundaryStrokes(
        barrier: [UInt8],
        width w: Int,
        height h: Int,
        viewBoxH: Double,
        maxLoops: Int
    ) -> [DecomposedStroke] {
        let strideV = w + 1
        var outgoing: [Int: [Int]] = [:]
        outgoing.reserveCapacity(min(w * h / 4, 16_384))

        @inline(__always)
        func isInside(_ x: Int, _ y: Int) -> Bool {
            x >= 0 && x < w && y >= 0 && y < h && barrier[y * w + x] == 0
        }

        for y in 0..<h {
            let row = y * w
            for x in 0..<w where barrier[row + x] == 0 {
                if !isInside(x, y - 1) {
                    outgoing[y * strideV + x, default: []].append(y * strideV + (x + 1))
                }
                if !isInside(x + 1, y) {
                    outgoing[y * strideV + (x + 1), default: []].append((y + 1) * strideV + (x + 1))
                }
                if !isInside(x, y + 1) {
                    outgoing[(y + 1) * strideV + (x + 1), default: []].append((y + 1) * strideV + x)
                }
                if !isInside(x - 1, y) {
                    outgoing[(y + 1) * strideV + x, default: []].append(y * strideV + x)
                }
            }
        }

        var rawLoops: [[ScreenPoint]] = []
        let keys = Array(outgoing.keys)
        for startV in keys {
            while let nextList = outgoing[startV], !nextList.isEmpty {
                var loop: [ScreenPoint] = []
                var curr = startV
                var guardSteps = 0
                let maxSteps = (w + h) * 8

                while guardSteps < maxSteps {
                    guardSteps += 1
                    let vx = curr % strideV
                    let vy = curr / strideV
                    loop.append(ScreenPoint(x: Double(vx), y: Double(vy)))
                    guard var list = outgoing[curr], !list.isEmpty else { break }
                    let nxt = list.removeLast()
                    outgoing[curr] = list
                    curr = nxt
                    if curr == startV {
                        loop.append(ScreenPoint(x: Double(startV % strideV), y: Double(startV / strideV)))
                        break
                    }
                }

                if loop.count >= 12 {
                    rawLoops.append(loop)
                }
            }
        }

        rawLoops.sort { $0.count > $1.count }
        var strokes: [DecomposedStroke] = []
        strokes.reserveCapacity(min(maxLoops, rawLoops.count))

        let invW = 1.0 / Double(w)
        let invH = 1.0 / Double(h)

        for loop in rawLoops.prefix(maxLoops) {
            let simplified = CurveFitter.rdpSimplify(loop, epsilon: 1.5)
            guard simplified.count >= 3 else { continue }
            let normPts = simplified.map { ScreenPoint(x: $0.x * invW, y: $0.y * invH) }
            let vbPts = normPts.map { ScreenPoint(x: $0.x * 1000.0, y: $0.y * viewBoxH) }
            let segments = CurveFitter.fitCubicBeziers(vbPts, tolerance: 2.0)
            let svg = CurveFitter.svgPath(from: segments, closed: true, precision: 1)
            strokes.append(DecomposedStroke(points: normPts, pressures: nil, svgPath: svg, closed: true))
        }
        return CurveFitter.orderNearestEndpoint(strokes)
    }

    // MARK: - Lineart Centerline Extraction (Zhang-Suen Thinning + DT Pressure)

    private static func extractLineartStrokes(
        cgImage: CGImage,
        maxStrokes: Int
    ) -> [DecomposedStroke] {
        let (w, h) = scaledDimensions(width: cgImage.width, height: cgImage.height, maxSide: 768)
        guard let rgba = renderRGBA8TopLeft(cgImage, width: w, height: h) else { return [] }

        let n = w * h
        // 1. Adaptive luminance / ink thresholding -> binary ink mask (1 = ink, 0 = background).
        let ink = buildInkMask(rgba: rgba, width: w, height: h)

        var inkCount = 0
        for v in ink where v != 0 { inkCount += 1 }
        guard inkCount >= 4 else { return [] }

        // 2. Exact Felzenszwalb-Huttenlocher DT inside ink to measure half-stroke width -> pressure.
        var invBarrier = [UInt8](repeating: 255, count: n)
        for p in 0..<n where ink[p] != 0 {
            invBarrier[p] = 0
        }
        var dtSq = VisionPerception.euclideanDistanceTransform2D(barrier: invBarrier, width: w, height: h)

        // 3. Hollow wide dark-filled regions (e.g. dark hair/coats on colored art) into crisp ~2 px perimeter rings
        //    so Zhang-Suen traces their outer silhouette instead of collapsing a filled blob into a medial stick,
        //    while leaving genuine pen strokes (even ones touching a dark fill) untouched for single-centerline thinning.
        var skel = ink
        hollowWideDarkFills(skel: &skel, dtSq: &dtSq, width: w, height: h)

        // 4. Zhang-Suen 1 px centerline skeletonization (eliminates double-wall outline artifacts).
        zhangSuenThin(&skel, width: w, height: h)
        pruneStaircaseElbows(&skel, width: w, height: h)

        // 4. Trace skeleton chains split at branch/junction points (deg != 2).
        let chains = traceSkeletonChains(skel: skel, width: w, height: h)
        guard !chains.isEmpty else { return [] }

        // Compute 95th-percentile half-width across skeleton pixels for pressure normalization.
        var radii: [Double] = []
        radii.reserveCapacity(chains.reduce(0) { $0 + $1.pixels.count })
        for chain in chains {
            for idx in chain.pixels {
                let d2 = dtSq[idx]
                let r = d2 >= 1e11 ? 1.0 : max(0.5, Double(d2).squareRoot())
                radii.append(r)
            }
        }
        radii.sort()
        let p95Radius = radii.isEmpty ? 1.0 : max(1.0, radii[min(radii.count - 1, Int(Double(radii.count) * 0.95))])

        let invW = 1.0 / Double(w)
        let invH = 1.0 / Double(h)
        let viewBoxH = 1000.0 * Double(h) / Double(w)

        var candidates: [(arcLen: Double, stroke: DecomposedStroke)] = []

        for chain in chains {
            guard chain.pixels.count >= 4 else { continue }
            let rawPts = chain.pixels.map { idx in
                ScreenPoint(x: Double(idx % w) + 0.5, y: Double(idx / w) + 0.5)
            }
            let rawPressures = chain.pixels.map { idx -> Double in
                let d2 = dtSq[idx]
                let r = d2 >= 1e11 ? 1.0 : max(0.5, Double(d2).squareRoot())
                let norm = min(1.0, r / p95Radius)
                return 0.15 + 0.85 * norm
            }

            // Simplify in pixel space while preserving per-vertex pressures.
            let keptIndices = rdpSimplifyIndices(rawPts, epsilon: 1.5)
            let simpPts = keptIndices.map { rawPts[$0] }
            let simpPress = keptIndices.map { rawPressures[$0] }
            guard simpPts.count >= 2 else { continue }

            // Split open polylines at sharp corners (> 45°); keep closed smooth loops intact unless sharp.
            let splitPieces = splitWithPressuresAtCorners(
                points: simpPts,
                pressures: simpPress,
                angleThresholdDeg: 45.0
            )
            let isStillClosed = chain.closed && splitPieces.count == 1

            for piece in splitPieces {
                guard piece.points.count >= 2 else { continue }
                let arcLen = polylineLength(piece.points)
                guard arcLen >= 3.0 else { continue }

                let normPts = piece.points.map { ScreenPoint(x: $0.x * invW, y: $0.y * invH) }
                let vbPts = normPts.map { ScreenPoint(x: $0.x * 1000.0, y: $0.y * viewBoxH) }
                let segments = CurveFitter.fitCubicBeziers(vbPts, tolerance: 1.2 * (1000.0 / Double(w)))
                let svg = CurveFitter.svgPath(from: segments, closed: isStillClosed, precision: 1)

                let stroke = DecomposedStroke(
                    points: normPts,
                    pressures: piece.pressures,
                    svgPath: svg,
                    closed: isStillClosed
                )
                candidates.append((arcLen, stroke))
            }
        }

        // Keep longest `maxStrokes`, then sort spatially by nearest endpoint.
        if candidates.count > maxStrokes {
            candidates.sort { $0.arcLen > $1.arcLen }
            candidates = Array(candidates.prefix(maxStrokes))
        }
        return CurveFitter.orderNearestEndpoint(candidates.map(\.stroke))
    }

    private static func buildInkMask(rgba: [UInt8], width w: Int, height h: Int) -> [UInt8] {
        let n = w * h
        var luma = [UInt8](repeating: 255, count: n)
        var hist = [Int](repeating: 0, count: 256)

        for p in 0..<n {
            let i = p * 4
            let a = rgba[i + 3]
            let yVal: UInt8
            if a < 128 {
                yVal = 255
            } else {
                let r = Double(rgba[i])
                let g = Double(rgba[i + 1])
                let b = Double(rgba[i + 2])
                yVal = UInt8(max(0, min(255, Int((0.2126 * r + 0.7152 * g + 0.0722 * b).rounded()))))
            }
            luma[p] = yVal
            hist[Int(yVal)] += 1
        }

        // Estimate background luminance from border pixels.
        var borderSamples: [UInt8] = []
        borderSamples.reserveCapacity((w + h) * 2)
        for x in 0..<w {
            borderSamples.append(luma[x])
            borderSamples.append(luma[(h - 1) * w + x])
        }
        for y in 0..<h {
            borderSamples.append(luma[y * w])
            borderSamples.append(luma[y * w + (w - 1)])
        }
        borderSamples.sort()
        let bgLuma = borderSamples.isEmpty ? 255 : Int(borderSamples[borderSamples.count / 2])

        // Otsu threshold on global luminance histogram.
        let otsu = otsuThreshold(hist: hist, total: n)

        var mask = [UInt8](repeating: 0, count: n)
        if bgLuma >= 128 {
            // Dark ink on light background.
            let thresh = min(bgLuma - 28, max(otsu, 40))
            if thresh > 0 {
                for p in 0..<n where Int(luma[p]) <= thresh {
                    mask[p] = 1
                }
            }
        } else {
            // Light ink on dark background.
            let thresh = max(bgLuma + 28, min(otsu, 215))
            if thresh < 255 {
                for p in 0..<n where Int(luma[p]) >= thresh {
                    mask[p] = 1
                }
            }
        }
        return mask
    }

    private static func otsuThreshold(hist: [Int], total: Int) -> Int {
        guard total > 0 else { return 128 }
        var sumAll = 0.0
        for i in 0..<256 { sumAll += Double(i * hist[i]) }

        var sumB = 0.0
        var wB = 0
        var maxVar = -1.0
        var bestT = 128

        for t in 0..<256 {
            wB += hist[t]
            if wB == 0 { continue }
            let wF = total - wB
            if wF == 0 { break }
            sumB += Double(t * hist[t])
            let mB = sumB / Double(wB)
            let mF = (sumAll - sumB) / Double(wF)
            let diff = mB - mF
            let betweenVar = Double(wB) * Double(wF) * diff * diff
            if betweenVar > maxVar {
                maxVar = betweenVar
                bestT = t
            }
        }
        return bestT
    }

    /// Hollows deep interiors of wide dark-filled shapes (`r > maxStrokeRadius`) into ~2.2 px perimeter rings so
    /// skeletonization preserves dark-fill silhouettes without introducing double walls on thin touching pen strokes.
    private static func hollowWideDarkFills(skel: inout [UInt8], dtSq: inout [Float], width w: Int, height h: Int) {
        let n = w * h
        guard n > 0 else { return }
        let maxStrokeRadius = max(8.0, 0.015 * Double(max(w, h)))
        let seedSq = Float(maxStrokeRadius * maxStrokeRadius)
        let neckRadius = max(4.5, maxStrokeRadius * 0.45)
        let neckSq = Float(neckRadius * neckRadius)
        let rimSq: Float = 2.2 * 2.2

        var inBlob = [Bool](repeating: false, count: n)
        var queue: [Int] = []
        queue.reserveCapacity(n / 16)
        for p in 0..<n where skel[p] != 0 && dtSq[p] > seedSq {
            inBlob[p] = true
            queue.append(p)
        }
        guard !queue.isEmpty else { return }

        // Flood through thick core pixels (`r >= neckRadius`) so thin touching pen strokes are never entered.
        var head = 0
        while head < queue.count {
            let p = queue[head]; head += 1
            let x = p % w, y = p / w
            if x > 0 {
                let np = p - 1
                if !inBlob[np] && skel[np] != 0 && dtSq[np] >= neckSq { inBlob[np] = true; queue.append(np) }
            }
            if x + 1 < w {
                let np = p + 1
                if !inBlob[np] && skel[np] != 0 && dtSq[np] >= neckSq { inBlob[np] = true; queue.append(np) }
            }
            if y > 0 {
                let np = p - w
                if !inBlob[np] && skel[np] != 0 && dtSq[np] >= neckSq { inBlob[np] = true; queue.append(np) }
            }
            if y + 1 < h {
                let np = p + w
                if !inBlob[np] && skel[np] != 0 && dtSq[np] >= neckSq { inBlob[np] = true; queue.append(np) }
            }
        }

        // Expand outward up to `ceil(neckRadius - 2.2)` steps while stopping strictly inside the ~2.2 px rim.
        let expandSteps = max(1, Int((neckRadius - 2.2).rounded(.up)))
        var frontier = queue
        for _ in 0..<expandSteps where !frontier.isEmpty {
            var next: [Int] = []
            for p in frontier {
                let x = p % w, y = p / w
                if x > 0 {
                    let np = p - 1
                    if !inBlob[np] && skel[np] != 0 && dtSq[np] > rimSq { inBlob[np] = true; next.append(np) }
                }
                if x + 1 < w {
                    let np = p + 1
                    if !inBlob[np] && skel[np] != 0 && dtSq[np] > rimSq { inBlob[np] = true; next.append(np) }
                }
                if y > 0 {
                    let np = p - w
                    if !inBlob[np] && skel[np] != 0 && dtSq[np] > rimSq { inBlob[np] = true; next.append(np) }
                }
                if y + 1 < h {
                    let np = p + w
                    if !inBlob[np] && skel[np] != 0 && dtSq[np] > rimSq { inBlob[np] = true; next.append(np) }
                }
            }
            frontier = next
        }

        for p in 0..<n where inBlob[p] {
            skel[p] = 0
            dtSq[p] = 0
        }
    }

    /// Classic Zhang-Suen parallel thinning algorithm producing an 8-connected 1 px centerline.
    private static func zhangSuenThin(_ img: inout [UInt8], width w: Int, height h: Int) {
        guard w >= 3, h >= 3 else { return }

        // Clear 1 px border so 3x3 neighborhood checks never go out of bounds.
        for x in 0..<w {
            img[x] = 0
            img[(h - 1) * w + x] = 0
        }
        for y in 0..<h {
            img[y * w] = 0
            img[y * w + (w - 1)] = 0
        }

        var active: [Int] = []
        active.reserveCapacity(w * h / 8)
        for y in 1..<(h - 1) {
            let row = y * w
            for x in 1..<(w - 1) where img[row + x] != 0 {
                active.append(row + x)
            }
        }

        var toRemove: [Int] = []
        toRemove.reserveCapacity(active.count / 4)

        var changed = true
        var passes = 0
        let maxPasses = 128

        while changed && passes < maxPasses {
            changed = false
            passes += 1

            for subIter in 0..<2 {
                toRemove.removeAll(keepingCapacity: true)
                img.withUnsafeBufferPointer { buf in
                    let p = buf.baseAddress!
                    for idx in active {
                        if p[idx] == 0 { continue }
                        let p2 = p[idx - w]
                        let p3 = p[idx - w + 1]
                        let p4 = p[idx + 1]
                        let p5 = p[idx + w + 1]
                        let p6 = p[idx + w]
                        let p7 = p[idx + w - 1]
                        let p8 = p[idx - 1]
                        let p9 = p[idx - w - 1]

                        let b = Int(p2) + Int(p3) + Int(p4) + Int(p5) + Int(p6) + Int(p7) + Int(p8) + Int(p9)
                        if b < 2 || b > 6 { continue }

                        var a = 0
                        if p2 == 0 && p3 == 1 { a += 1 }
                        if p3 == 0 && p4 == 1 { a += 1 }
                        if p4 == 0 && p5 == 1 { a += 1 }
                        if p5 == 0 && p6 == 1 { a += 1 }
                        if p6 == 0 && p7 == 1 { a += 1 }
                        if p7 == 0 && p8 == 1 { a += 1 }
                        if p8 == 0 && p9 == 1 { a += 1 }
                        if p9 == 0 && p2 == 1 { a += 1 }
                        if a != 1 { continue }

                        if subIter == 0 {
                            if (p2 & p4 & p6) != 0 { continue }
                            if (p4 & p6 & p8) != 0 { continue }
                        } else {
                            if (p2 & p4 & p8) != 0 { continue }
                            if (p2 & p6 & p8) != 0 { continue }
                        }
                        toRemove.append(idx)
                    }
                }

                if !toRemove.isEmpty {
                    changed = true
                    for idx in toRemove {
                        img[idx] = 0
                    }
                }
            }

            if changed {
                active = active.filter { img[$0] != 0 }
            }
        }
    }

    /// Removes redundant 4-connected diagonal staircase elbows without breaking 8-connectivity.
    private static func pruneStaircaseElbows(_ img: inout [UInt8], width w: Int, height h: Int) {
        guard w >= 3, h >= 3 else { return }
        for y in 1..<(h - 1) {
            let row = y * w
            for x in 1..<(w - 1) {
                let idx = row + x
                if img[idx] == 0 { continue }
                let n = img[idx - w] != 0
                let ne = img[idx - w + 1] != 0
                let e = img[idx + 1] != 0
                let se = img[idx + w + 1] != 0
                let s = img[idx + w] != 0
                let sw = img[idx + w - 1] != 0
                let ww = img[idx - 1] != 0
                let nw = img[idx - w - 1] != 0

                let isElbow =
                    (n && e && !s && !ww && !sw) ||
                    (e && s && !ww && !n && !nw) ||
                    (s && ww && !n && !e && !ne) ||
                    (ww && n && !e && !s && !se)
                if isElbow {
                    img[idx] = 0
                }
            }
        }
    }

    private struct SkeletonChain {
        let pixels: [Int]
        let closed: Bool
    }

    /// Traces 8-connected skeleton pixels into open chains (split at endpoints/junctions) and closed loops.
    private static func traceSkeletonChains(skel: [UInt8], width w: Int, height h: Int) -> [SkeletonChain] {
        let offsets = [-w, -w + 1, 1, w + 1, w, w - 1, -1, -w - 1]
        var skelPixels: [Int] = []
        skelPixels.reserveCapacity(w * h / 32)
        var degree = [UInt8](repeating: 0, count: w * h)

        for y in 1..<(h - 1) {
            let row = y * w
            for x in 1..<(w - 1) {
                let idx = row + x
                if skel[idx] == 0 { continue }
                skelPixels.append(idx)
                var deg: UInt8 = 0
                for off in offsets where skel[idx + off] != 0 {
                    deg += 1
                }
                degree[idx] = deg
            }
        }

        @inline(__always)
        func edgeKey(_ a: Int, _ b: Int) -> UInt64 {
            a < b ? (UInt64(a) << 32) | UInt64(b) : (UInt64(b) << 32) | UInt64(a)
        }

        var visitedEdges = Set<UInt64>()
        visitedEdges.reserveCapacity(skelPixels.count * 2)
        var chains: [SkeletonChain] = []

        func walk(from start: Int, firstNext: Int, allowLoop: Bool) -> SkeletonChain {
            var path: [Int] = [start, firstNext]
            visitedEdges.insert(edgeKey(start, firstNext))
            var prev = start
            var curr = firstNext
            var closed = false

            while degree[curr] == 2 {
                var nextPixel: Int? = nil
                for off in offsets {
                    let nb = curr + off
                    if skel[nb] == 0 || nb == prev { continue }
                    let ek = edgeKey(curr, nb)
                    if !visitedEdges.contains(ek) {
                        nextPixel = nb
                        break
                    }
                }
                guard let nxt = nextPixel else { break }
                visitedEdges.insert(edgeKey(curr, nxt))
                path.append(nxt)
                prev = curr
                curr = nxt
                if allowLoop && curr == start {
                    closed = true
                    break
                }
            }
            return SkeletonChain(pixels: path, closed: closed)
        }

        // Pass 1: Start from endpoints (deg == 1).
        for p in skelPixels where degree[p] == 1 {
            for off in offsets {
                let nb = p + off
                if skel[nb] == 0 { continue }
                if !visitedEdges.contains(edgeKey(p, nb)) {
                    chains.append(walk(from: p, firstNext: nb, allowLoop: false))
                }
            }
        }

        // Pass 2: Start from junctions (deg >= 3).
        for p in skelPixels where degree[p] >= 3 {
            for off in offsets {
                let nb = p + off
                if skel[nb] == 0 { continue }
                if !visitedEdges.contains(edgeKey(p, nb)) {
                    let c = walk(from: p, firstNext: nb, allowLoop: true)
                    if c.pixels.count >= 3 {
                        chains.append(c)
                    }
                }
            }
        }

        // Pass 3: Remaining unvisited deg == 2 pixels form pure closed loops (e.g. circles).
        for p in skelPixels where degree[p] == 2 {
            for off in offsets {
                let nb = p + off
                if skel[nb] == 0 { continue }
                if !visitedEdges.contains(edgeKey(p, nb)) {
                    chains.append(walk(from: p, firstNext: nb, allowLoop: true))
                }
            }
        }

        return chains
    }

    // MARK: - Silhouette Contour Extraction (`mode == .contours`, Vision)

    private static func extractContourStrokes(
        cgImage: CGImage,
        maxStrokes: Int
    ) -> [DecomposedStroke] {
        let request = VNDetectContoursRequest()
        request.maximumImageDimension = 1024
        request.contrastAdjustment = 1.5
        request.detectsDarkOnLight = true

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }

        guard let obs = request.results?.first else { return [] }
        let viewBoxH = 1000.0 * Double(cgImage.height) / Double(cgImage.width)

        var allContours: [VNContour] = []
        var stack = obs.topLevelContours
        while let c = stack.popLast() {
            allContours.append(c)
            if !c.childContours.isEmpty {
                stack.append(contentsOf: c.childContours)
            }
        }

        var candidates: [(arcLen: Double, stroke: DecomposedStroke)] = []
        for contour in allContours {
            guard contour.pointCount >= 4 else { continue }
            // Vision normalizedPoints have bottom-left origin; flip Y to top-left 0...1.
            var vbPts: [ScreenPoint] = []
            vbPts.reserveCapacity(contour.pointCount + 1)
            for pt in contour.normalizedPoints {
                let x = Double(pt.x) * 1000.0
                let y = (1.0 - Double(pt.y)) * viewBoxH
                vbPts.append(ScreenPoint(x: x, y: y))
            }
            if let first = vbPts.first, let last = vbPts.last, first.distance(to: last) > 0.5 {
                vbPts.append(first)
            }

            let simplified = CurveFitter.rdpSimplify(vbPts, epsilon: 1.5)
            guard simplified.count >= 3 else { continue }
            let arcLen = polylineLength(simplified)
            guard arcLen >= 10.0 else { continue }

            let segments = CurveFitter.fitCubicBeziers(simplified, tolerance: 1.2)
            let svg = CurveFitter.svgPath(from: segments, closed: true, precision: 1)
            let normPts = simplified.map { ScreenPoint(x: $0.x / 1000.0, y: $0.y / viewBoxH) }

            candidates.append((
                arcLen,
                DecomposedStroke(points: normPts, pressures: nil, svgPath: svg, closed: true)
            ))
        }

        if candidates.count > maxStrokes {
            candidates.sort { $0.arcLen > $1.arcLen }
            candidates = Array(candidates.prefix(maxStrokes))
        }
        return CurveFitter.orderNearestEndpoint(candidates.map(\.stroke))
    }

    // MARK: - Geometry & Image Utilities

    private static func scaledDimensions(width: Int, height: Int, maxSide: Int) -> (Int, Int) {
        let longest = max(width, height)
        guard longest > maxSide else { return (width, height) }
        let scale = Double(maxSide) / Double(longest)
        return (max(2, Int((Double(width) * scale).rounded())), max(2, Int((Double(height) * scale).rounded())))
    }

    private static func renderRGBA8TopLeft(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        let ok = rgba.withUnsafeMutableBytes { ptr -> Bool in
            guard let ctx = CGContext(
                data: ptr.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: sRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? rgba : nil
    }

    private static func encodePreviewJPEG(from image: CGImage, maxSide: Int) -> Data? {
        let (pw, ph) = scaledDimensions(width: image.width, height: image.height, maxSide: maxSide)
        let target: CGImage
        if pw == image.width && ph == image.height {
            target = image
        } else {
            let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
            guard let ctx = CGContext(
                data: nil,
                width: pw,
                height: ph,
                bitsPerComponent: 8,
                bytesPerRow: pw * 4,
                space: sRGB,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return nil }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: pw, height: ph))
            guard let scaled = ctx.makeImage() else { return nil }
            target = scaled
        }

        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.72]
        CGImageDestinationAddImage(dest, target, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    private static func rdpSimplifyIndices(_ points: [ScreenPoint], epsilon: Double) -> [Int] {
        guard points.count > 2, epsilon > 0 else { return Array(points.indices) }
        let epsSq = epsilon * epsilon
        var keep = [Bool](repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true

        var stack: [(Int, Int)] = [(0, points.count - 1)]
        while let (start, end) = stack.popLast() {
            if end <= start + 1 { continue }
            let a = points[start]
            let b = points[end]
            let dx = b.x - a.x
            let dy = b.y - a.y
            let lenSq = dx * dx + dy * dy
            var maxDistSq = -1.0
            var maxIdx = start

            for i in (start + 1)..<end {
                let p = points[i]
                let dSq: Double
                if lenSq <= 1e-18 {
                    let ex = p.x - a.x, ey = p.y - a.y
                    dSq = ex * ex + ey * ey
                } else {
                    let t = max(0.0, min(1.0, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lenSq))
                    let ex = p.x - (a.x + t * dx)
                    let ey = p.y - (a.y + t * dy)
                    dSq = ex * ex + ey * ey
                }
                if dSq > maxDistSq {
                    maxDistSq = dSq
                    maxIdx = i
                }
            }
            if maxDistSq > epsSq {
                keep[maxIdx] = true
                stack.append((start, maxIdx))
                stack.append((maxIdx, end))
            }
        }
        return points.indices.filter { keep[$0] }
    }

    private static func splitWithPressuresAtCorners(
        points: [ScreenPoint],
        pressures: [Double],
        angleThresholdDeg: Double
    ) -> [(points: [ScreenPoint], pressures: [Double])] {
        guard points.count >= 3, points.count == pressures.count else {
            return [(points, pressures)]
        }
        let cosThreshold = cos(angleThresholdDeg * .pi / 180.0)
        var pieces: [(points: [ScreenPoint], pressures: [Double])] = []
        var start = 0

        for i in 1..<(points.count - 1) {
            let v1x = points[i].x - points[i - 1].x
            let v1y = points[i].y - points[i - 1].y
            let v2x = points[i + 1].x - points[i].x
            let v2y = points[i + 1].y - points[i].y
            let len1 = hypot(v1x, v1y)
            let len2 = hypot(v2x, v2y)
            guard len1 > 1e-6, len2 > 1e-6 else { continue }

            let cosAngle = max(-1.0, min(1.0, (v1x * v2x + v1y * v2y) / (len1 * len2)))
            if cosAngle < cosThreshold {
                pieces.append((Array(points[start...i]), Array(pressures[start...i])))
                start = i
            }
        }

        if start < points.count - 1 {
            pieces.append((Array(points[start..<points.count]), Array(pressures[start..<pressures.count])))
        } else if pieces.isEmpty {
            pieces.append((points, pressures))
        }
        return pieces
    }

    private static func polylineLength(_ pts: [ScreenPoint]) -> Double {
        guard pts.count >= 2 else { return 0 }
        var total = 0.0
        for i in 1..<pts.count {
            total += pts[i - 1].distance(to: pts[i])
        }
        return total
    }
}
