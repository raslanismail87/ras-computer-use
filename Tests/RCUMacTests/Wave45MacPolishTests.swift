import ApplicationServices
import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import RCUCore
@testable import RCUMac

/// Runs synchronous CoreGraphics / Vision work off Swift's cooperative thread pool at utility QoS
/// so parallel timer tests never contend for cooperative pool threads.
private func runOffPool<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .utility).async {
            continuation.resume(returning: work())
        }
    }
}

private func runOffPoolThrowing<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .utility).async {
            do {
                continuation.resume(returning: try work())
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

private func makeW45CanvasImage(
    width: Int,
    height: Int,
    background: (r: UInt8, g: UInt8, b: UInt8),
    rects: [(x0: Int, y0: Int, x1: Int, y1: Int, r: UInt8, g: UInt8, b: UInt8)] = []
) -> CGImage {
    let ctx = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    ctx.setFillColor(red: CGFloat(background.r) / 255, green: CGFloat(background.g) / 255, blue: CGFloat(background.b) / 255, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    for rect in rects {
        ctx.setFillColor(red: CGFloat(rect.r) / 255, green: CGFloat(rect.g) / 255, blue: CGFloat(rect.b) / 255, alpha: 1)
        let cgY = height - rect.y1
        ctx.fill(CGRect(x: rect.x0, y: cgY, width: rect.x1 - rect.x0, height: rect.y1 - rect.y0))
    }
    return ctx.makeImage()!
}

/// Renders a synthetic `1728×1020` dark Electron modal containing an `11 pt` `"Get Started"` button and
/// stacked dark-theme layer labels (`"Blue"` / `"Background"`) in top-left screen coordinates.
private func makeDarkElectronModalImage(
    width: Int = 1728,
    height: Int = 1020,
    buttonRect: ScreenRect,
    layerRows: [(label: String, origin: ScreenPoint)]
) -> CGImage {
    let ctx = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.setAllowsFontSmoothing(true)
    ctx.setShouldSmoothFonts(true)

    // VS Code dark window background (#1E1E1E)
    ctx.setFillColor(red: 30.0 / 255, green: 30.0 / 255, blue: 30.0 / 255, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

    // Centered dark modal card (#252526) with subtle border (#3C3C3C)
    let modalRect = CGRect(x: 564, y: height - 680, width: 600, height: 340)
    ctx.setFillColor(red: 37.0 / 255, green: 37.0 / 255, blue: 38.0 / 255, alpha: 1)
    ctx.fill(modalRect)
    ctx.setStrokeColor(red: 60.0 / 255, green: 60.0 / 255, blue: 60.0 / 255, alpha: 1)
    ctx.setLineWidth(1)
    ctx.stroke(modalRect)

    // Primary blue Electron button (#007ACC) at `buttonRect` (top-left screen coords -> CG bottom-left)
    let cgBtn = CGRect(
        x: buttonRect.x,
        y: Double(height) - buttonRect.maxY,
        width: buttonRect.width,
        height: buttonRect.height
    )
    ctx.setFillColor(red: 0.0 / 255, green: 122.0 / 255, blue: 204.0 / 255, alpha: 1)
    ctx.fill(cgBtn)

    func drawText(_ text: String, size: CGFloat, centerInTopLeft rect: ScreenRect, color: CGColor) {
        let font = CTFontCreateWithName("HelveticaNeue" as CFString, size, nil)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color,
        ]
        let attrStr = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attrStr)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let textWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let cgYTopLeft = Double(height) - rect.maxY
        let baselineX = CGFloat(rect.x) + (CGFloat(rect.width) - textWidth) * 0.5
        let baselineY = CGFloat(cgYTopLeft) + (CGFloat(rect.height) - (ascent + descent)) * 0.5 + descent
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: baselineX, y: baselineY)
        CTLineDraw(line, ctx)
    }

    let white = CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [1, 1, 1, 1])!
    let lightGray = CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [0.88, 0.88, 0.88, 1])!

    // Modal title (16 pt) + 11 pt "Get Started" button label (~7.8 pt cap-height < old 0.008 * 1020 = 8.16 pt cutoff!)
    drawText("Welcome to Editor", size: 16, centerInTopLeft: ScreenRect(x: 660, y: 380, width: 400, height: 32), color: lightGray)
    drawText("Get Started", size: 11, centerInTopLeft: buttonRect, color: white)

    // Stacked dark-theme layer dock rows on the right side (e.g. Krita Layers panel)
    for row in layerRows {
        let rowRect = ScreenRect(x: row.origin.x, y: row.origin.y, width: 140, height: 22)
        ctx.setFillColor(red: 48.0 / 255, green: 50.0 / 255, blue: 54.0 / 255, alpha: 1)
        ctx.fill(CGRect(x: rowRect.x, y: Double(height) - rowRect.maxY, width: rowRect.width, height: rowRect.height))
        drawText(row.label, size: 11, centerInTopLeft: rowRect, color: lightGray)
    }

    return ctx.makeImage()!
}

@Suite(.serialized) struct Wave45MacPolishTests {

    // MARK: - 1. High-Recall ANE OCR (`minimumTextHeight = 0.0035`, default `accurate = true`)

    @Test func ocrRequestDefaultsToHighRecallThresholdsAndPreservesExplicitFastOptIn() {
        let accurateReq = OCR.makeTextRequest(accurate: true)
        #expect(accurateReq.recognitionLevel == .accurate)
        #expect(accurateReq.usesLanguageCorrection == true)
        #expect(abs(accurateReq.minimumTextHeight - 0.0035) < 1e-6)

        let fastReq = OCR.makeTextRequest(accurate: false)
        #expect(fastReq.recognitionLevel == .fast)
        #expect(fastReq.usesLanguageCorrection == false)
        #expect(abs(fastReq.minimumTextHeight - 0.0035) < 1e-6)
    }

    @Test func ocrRecognizeFinds11PtGetStartedButtonOn1728x1020DarkElectronModal() async throws {
        let w = 1728, h = 1020
        let winFrame = ScreenRect(x: 0, y: 0, width: Double(w), height: Double(h))
        let buttonRect = ScreenRect(x: 794, y: 560, width: 140, height: 28)
        let blueRowOrigin = ScreenPoint(x: 1500, y: 420)
        let bgRowOrigin = ScreenPoint(x: 1500, y: 446)

        let boxes: [TextBox] = try await runOffPoolThrowing {
            let cg = makeDarkElectronModalImage(
                width: w,
                height: h,
                buttonRect: buttonRect,
                layerRows: [
                    ("Blue", blueRowOrigin),
                    ("Background", bgRowOrigin),
                ]
            )
            // Uses OCR.recognize's new default `accurate: true` and `minimumTextHeight = 0.0035`.
            return try OCR.recognize(cgImage: cg, frame: winFrame)
        }

        let getStarted = boxes.first { $0.text.localizedCaseInsensitiveContains("Get Started") }
        #expect(getStarted != nil, "expected OCR.recognize to detect 11 pt 'Get Started' button; got: \(boxes.map(\.text))")
        if let hit = getStarted {
            #expect(buttonRect.contains(hit.frame.center),
                    "expected 'Get Started' center \(hit.frame.center) inside button \(buttonRect)")
        }

        let blueBox = boxes.first { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("Blue") == .orderedSame }
        let bgBox = boxes.first { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("Background") == .orderedSame }
        #expect(blueBox != nil, "expected distinct 'Blue' layer row; got: \(boxes.map(\.text))")
        #expect(bgBox != nil, "expected distinct 'Background' layer row; got: \(boxes.map(\.text))")
        if let blue = blueBox, let bg = bgBox {
            #expect(blue.frame.center.y < bg.frame.center.y, "expected 'Blue' row above 'Background' without row merge")
        }
    }

    // MARK: - 2. Swing/Electron >256-Char Paste Readback When `AXNumberOfCharacters` Is Nil

    @Test func textReadingAndPasteTakenSucceedWhenAXNumberOfCharactersIsNilPast256Chars() async {
        final class Reads: @unchecked Sendable {
            private let lock = NSLock()
            private var index = 0
            private let values: [PasteFocus?]
            init(_ values: [PasteFocus?]) { self.values = values }
            func next() -> PasteFocus? {
                lock.withLock {
                    defer { index += 1 }
                    return values[min(index, values.count - 1)]
                }
            }
        }

        let el = AXUIElementCreateApplication(999_945)
        let before280 = String(repeating: "a", count: 280)
        let pasted18 = " // swing replacement"
        let after298 = before280 + String(pasted18.prefix(18))
        #expect(before280.count == 280 && after298.count == 298)

        // Java Swing (`jvm`) exposes `AXValue` without `AXNumberOfCharacters` (and may expose a stale `AXSelectedTextRange`
        // that doesn't advance by `inserted` on paste, which previously caused `before != nil` with `characters == nil`
        // and `value == nil` past 256 chars -> false `.notDelivered` -> duplicate foreground paste!).
        var staleCFRange = CFRange(location: 0, length: 0)
        let staleRangeVal = AXValueCreate(.cfRange, &staleCFRange)!
        let beforeFocus = MacDesktop.textReading(from: [staleRangeVal, nil, before280 as CFString], includeValue: true, element: el)
        let afterFocus = MacDesktop.textReading(from: [staleRangeVal, nil, after298 as CFString], includeValue: true, element: el)

        #expect(beforeFocus != nil)
        #expect(afterFocus != nil)
        #expect(beforeFocus?.location == 0 && beforeFocus?.length == 0)
        #expect(beforeFocus?.characters == 280)
        #expect(afterFocus?.characters == 298)
        #expect(beforeFocus?.value == before280)
        #expect(afterFocus?.value == after298)

        // Also verify nil `AXSelectedTextRange` + nil `AXNumberOfCharacters` + >256-char `AXValue`.
        let nilRangeBefore = MacDesktop.textReading(from: [nil, nil, before280 as CFString], includeValue: true, element: el)
        let nilRangeAfter = MacDesktop.textReading(from: [nil, nil, after298 as CFString], includeValue: true, element: el)
        #expect(nilRangeBefore?.characters == 280 && nilRangeAfter?.characters == 298)
        #expect(nilRangeAfter?.showsPaste(after: nilRangeBefore!, inserted: 18) == true)

        let pasteReads = Reads([beforeFocus, afterFocus])
        let pasteOK = await MacDesktop.pasteTaken(
            after: beforeFocus, inserted: 18, read: { pasteReads.next() }, timeoutMs: 300, revoked: { false }
        )
        #expect(pasteOK == true, "pasteTaken must confirm 280->298 char growth without AXNumberOfCharacters (preventing .notDelivered duplicate paste)")

        let typeReads = Reads([beforeFocus, afterFocus])
        let typeOK = await MacDesktop.typedTaken(
            after: beforeFocus!, inserted: 18, read: { typeReads.next() }, timeoutMs: 300, revoked: { false }
        )
        #expect(typeOK == true, "typedTaken must confirm 280->298 char growth without AXNumberOfCharacters")

        // Negative guard: unchanged 280-char buffer must NOT falsely claim delivery.
        let unchangedOK = await MacDesktop.pasteTaken(
            after: beforeFocus, inserted: 18, read: { beforeFocus }, timeoutMs: 80, revoked: { false }
        )
        #expect(unchangedOK == false)

        // >512-char buffer growing past index 512 (identical 512-char prefix): `characters` fallback to UTF-16 count still detects growth,
        // while `value` stays bounded to 512 chars.
        let before600 = String(repeating: "x", count: 600)
        let after618 = before600 + String(repeating: "y", count: 18)
        let focus600 = MacDesktop.textReading(from: [nil, nil, before600 as CFString], includeValue: true, element: el)
        let focus618 = MacDesktop.textReading(from: [nil, nil, after618 as CFString], includeValue: true, element: el)
        #expect(focus600?.value?.count == 512)
        #expect(focus618?.value?.count == 512)
        #expect(focus600?.value == focus618?.value)
        #expect(focus600?.characters == 600 && focus618?.characters == 618)

        let longReads = Reads([focus600, focus618])
        let longPasteOK = await MacDesktop.pasteTaken(
            after: focus600, inserted: 18, read: { longReads.next() }, timeoutMs: 300, revoked: { false }
        )
        #expect(longPasteOK == true)

        // Explicit `AXNumberOfCharacters` keeps precedence when provided; `includeValue: false` ignores `values[2]`.
        let explicitCount = MacDesktop.textReading(from: [nil, NSNumber(value: 42), before280 as CFString], includeValue: true, element: el)
        #expect(explicitCount?.characters == 42)
        let noValue = MacDesktop.textReading(from: [nil, nil, before280 as CFString], includeValue: false, element: el)
        #expect(noValue == nil)
    }

    // MARK: - 3. Drop-Shadow-Tolerant Small-Canvas Paper Island Detection

    @Test func detectCanvasFrameBinds256x256WhiteCanvasWith3PxDarkBorderAndShadowOnKrita4D4D4DViewport() async {
        let w = 1728, h = 1020
        let winFrame = ScreenRect(x: 0, y: 0, width: Double(w), height: Double(h))
        // Centered 256×256 white canvas: x 736..992, y 382..638, wrapped in a 3 px dark border + subtle drop shadow.
        let (plainFrame, kritaFrame, lightGrayFrame, initialOK, drawnOK, pannedOK): (CanvasFrame, CanvasFrame, CanvasFrame, Bool, Bool, Bool) = await runOffPool {
            // Case A: #4D4D4D (77, 77, 77) pasteboard with 3 px dark border (18, 18, 18) + soft drop shadow (52, 52, 52).
            let shadowRects: [(x0: Int, y0: Int, x1: Int, y1: Int, r: UInt8, g: UInt8, b: UInt8)] = [
                (731, 377, 1001, 647, 52, 52, 52),   // outer soft drop shadow
                (733, 379, 995, 641, 18, 18, 18),    // 3 px dark canvas border
                (736, 382, 992, 638, 255, 255, 255), // 256×256 white paper canvas
            ]
            let cg = makeW45CanvasImage(width: w, height: h, background: (0x4D, 0x4D, 0x4D), rects: shadowRects)
            let frame = VisionPerception.detectCanvasFrame(cgImage: cg, windowId: 4501, windowFrame: winFrame)
            let initOK = VisionPerception.verifyCanvasBorder(cgImage: cg, frame: frame)

            let drawnCG = makeW45CanvasImage(
                width: w, height: h, background: (0x4D, 0x4D, 0x4D),
                rects: shadowRects + [(810, 460, 910, 560, 210, 45, 45)]
            )
            let dOK = VisionPerception.verifyCanvasBorder(cgImage: drawnCG, frame: frame)

            let pannedCG = makeW45CanvasImage(width: w, height: h, background: (0x4D, 0x4D, 0x4D), rects: [
                (771, 417, 1041, 687, 52, 52, 52),
                (773, 419, 1035, 681, 18, 18, 18),
                (776, 422, 1032, 678, 255, 255, 255),
            ])
            let pOK = VisionPerception.verifyCanvasBorder(cgImage: pannedCG, frame: frame)

            // Case B: Full Krita workspace chrome (#383838 toolbars/docks/timeline) around #4D4D4D pasteboard
            // + 256×256 white canvas with 3 px dark border & drop shadow.
            var kritaRects: [(x0: Int, y0: Int, x1: Int, y1: Int, r: UInt8, g: UInt8, b: UInt8)] = [
                (0, 0, w, 88, 56, 56, 56),
                (0, 88, 68, h, 56, 56, 56),
                (1420, 88, w, h, 56, 56, 56),
                (68, 760, 1420, h, 56, 56, 56),
            ]
            for bx in stride(from: 20, to: 1680, by: 48) {
                kritaRects.append((bx, 44, bx + 24, 72, 150, 155, 165))
            }
            for tx in stride(from: 100, to: 1380, by: 36) {
                kritaRects.append((tx, 780, tx + 18, 810, 120, 135, 155))
            }
            // Centered inside pasteboard x=68..1420, y=88..760 -> canvas x=616..872, y=296..552.
            kritaRects.append((611, 291, 881, 561, 52, 52, 52))
            kritaRects.append((613, 293, 875, 555, 18, 18, 18))
            kritaRects.append((616, 296, 872, 552, 255, 255, 255))
            let kritaCG = makeW45CanvasImage(width: w, height: h, background: (0x4D, 0x4D, 0x4D), rects: kritaRects)
            let kFrame = VisionPerception.detectCanvasFrame(cgImage: kritaCG, windowId: 4502, windowFrame: winFrame)

            // Case C: #808080 pasteboard with 3 px dark border + wider subtle outer drop shadow (ΔRGB=21 <= 24, > 20)
            // extending ~2 grid cells outside the paper edge so only a >= 3-cell halo inner gap clears it cleanly.
            let lightGrayCG = makeW45CanvasImage(width: w, height: h, background: (0x80, 0x80, 0x80), rects: [
                (716, 366, 1012, 654, 121, 121, 121), // subtle 2-cell outer shadow ring
                (733, 379, 995, 641, 20, 20, 20),     // 3 px dark canvas border
                (736, 382, 992, 638, 255, 255, 255),  // 256×256 white paper canvas
            ])
            let lFrame = VisionPerception.detectCanvasFrame(cgImage: lightGrayCG, windowId: 4503, windowFrame: winFrame)

            return (frame, kFrame, lFrame, initOK, dOK, pOK)
        }

        #expect(plainFrame.kind == .sheet)
        #expect(plainFrame.borderVisible == true)
        #expect(abs(plainFrame.normalizedRect.x - (736.0 / Double(w))) < 0.015, "x=\(plainFrame.normalizedRect.x)")
        #expect(abs(plainFrame.normalizedRect.y - (382.0 / Double(h))) < 0.015, "y=\(plainFrame.normalizedRect.y)")
        #expect(abs(plainFrame.normalizedRect.width - (256.0 / Double(w))) < 0.015, "w=\(plainFrame.normalizedRect.width)")
        #expect(abs(plainFrame.normalizedRect.height - (256.0 / Double(h))) < 0.015, "h=\(plainFrame.normalizedRect.height)")
        #expect(initialOK == true)
        #expect(drawnOK == true)
        #expect(pannedOK == false)

        #expect(kritaFrame.kind == .sheet)
        #expect(kritaFrame.borderVisible == true)
        #expect(abs(kritaFrame.normalizedRect.x - (616.0 / Double(w))) < 0.015, "kx=\(kritaFrame.normalizedRect.x)")
        #expect(abs(kritaFrame.normalizedRect.y - (296.0 / Double(h))) < 0.015, "ky=\(kritaFrame.normalizedRect.y)")
        #expect(abs(kritaFrame.normalizedRect.width - (256.0 / Double(w))) < 0.015, "kw=\(kritaFrame.normalizedRect.width)")
        #expect(abs(kritaFrame.normalizedRect.height - (256.0 / Double(h))) < 0.015, "kh=\(kritaFrame.normalizedRect.height)")

        #expect(lightGrayFrame.kind == .sheet)
        #expect(lightGrayFrame.borderVisible == true)
        #expect(abs(lightGrayFrame.normalizedRect.x - (736.0 / Double(w))) < 0.015, "lx=\(lightGrayFrame.normalizedRect.x)")
        #expect(abs(lightGrayFrame.normalizedRect.y - (382.0 / Double(h))) < 0.015, "ly=\(lightGrayFrame.normalizedRect.y)")
        #expect(abs(lightGrayFrame.normalizedRect.width - (256.0 / Double(w))) < 0.015, "lw=\(lightGrayFrame.normalizedRect.width)")
        #expect(abs(lightGrayFrame.normalizedRect.height - (256.0 / Double(h))) < 0.015, "lh=\(lightGrayFrame.normalizedRect.height)")
    }
}
