import Accelerate
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import RCUCore
@preconcurrency import Vision

extension VisionPerception {
    /// Composites optional parent-window fractional coordinate grid (10% major / 5% minor ticks), hybrid
    /// Set-of-Marks (`[m#]` red visual marks + `[e#]` amber unlabeled AX controls with anti-overlap badge nudging),
    /// and/or a magenta `CanvasFrame`-calibrated sheet border + `0..1000 × 0..H` ruler grid directly in CoreGraphics.
    static func renderOverlay(_ image: CapturedImage, overlay: VisualOverlay, marks: [VisualMark],
                              normalizedRegion: ScreenRect?, canvasFrame: CanvasFrame? = nil,
                              unlabeledElements: [UIElement] = []) -> CapturedImage {
        guard overlay != .none, image.width > 0, image.height > 0, image.scale > 0,
              let baseCG = Capture.cgImage(image, opaque: true) else { return image }

        let w = image.width, h = image.height
        var out = [UInt8](repeating: 0, count: w * h * 4)
        let drew: Bool = out.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }

            ctx.interpolationQuality = .high
            ctx.draw(baseCG, in: CGRect(x: 0, y: 0, width: w, height: h))

            let s = max(1.0, image.scale)
            let isCanvasOverlay = overlay == .canvas || overlay == .canvasAndGrid
            let drawWindowGrid = overlay == .grid || overlay == .gridAndMarks || (isCanvasOverlay && canvasFrame == nil)
            let drawMarks = overlay == .marks || overlay == .gridAndMarks
            let reg = normalizedRegion ?? ScreenRect(x: 0, y: 0, width: 1, height: 1)
            let regW = max(1e-6, reg.width)
            let regH = max(1e-6, reg.height)

            if drawWindowGrid {
                let gridFont = CTFontCreateWithName("Helvetica-Bold" as CFString, max(10, 8.5 * s), nil)

                // Draw 5% minor lines and 10% major lines in parent-window fractional coordinates (0.05..0.95).
                for step in 1..<20 {
                    let frac = Double(step) * 0.05
                    let isMajor = (step % 2 == 0)

                    // Vertical grid line at window-fraction `frac`.
                    if frac > reg.minX + 1e-4 && frac < reg.maxX - 1e-4 {
                        let px = ((frac - reg.minX) / regW) * Double(w)
                        ctx.setStrokeColor(CGColor(red: 0.1, green: 0.85, blue: 1.0, alpha: isMajor ? 0.38 : 0.15))
                        ctx.setLineWidth(isMajor ? max(1.0, 0.75 * s) : max(0.5, 0.4 * s))
                        ctx.move(to: CGPoint(x: px, y: 0))
                        ctx.addLine(to: CGPoint(x: px, y: Double(h)))
                        ctx.strokePath()
                        if isMajor {
                            let label = String(format: "%.1f", frac)
                            drawBadge(label, at: CGPoint(x: px + 2, y: Double(h) - 14 * s), font: gridFont,
                                      bg: CGColor(red: 0.05, green: 0.15, blue: 0.25, alpha: 0.82),
                                      fg: CGColor(red: 0.85, green: 0.98, blue: 1.0, alpha: 1.0),
                                      in: ctx, bounds: CGSize(width: w, height: h))
                        }
                    }

                    // Horizontal grid line at window-fraction `frac` (0 = top, 1 = bottom).
                    if frac > reg.minY + 1e-4 && frac < reg.maxY - 1e-4 {
                        let pyTopDown = ((frac - reg.minY) / regH) * Double(h)
                        let pyCG = Double(h) - pyTopDown
                        ctx.setStrokeColor(CGColor(red: 0.1, green: 0.85, blue: 1.0, alpha: isMajor ? 0.38 : 0.15))
                        ctx.setLineWidth(isMajor ? max(1.0, 0.75 * s) : max(0.5, 0.4 * s))
                        ctx.move(to: CGPoint(x: 0, y: pyCG))
                        ctx.addLine(to: CGPoint(x: Double(w), y: pyCG))
                        ctx.strokePath()
                        if isMajor {
                            let label = String(format: "%.1f", frac)
                            drawBadge(label, at: CGPoint(x: 3 * s, y: pyCG + 2), font: gridFont,
                                      bg: CGColor(red: 0.05, green: 0.15, blue: 0.25, alpha: 0.82),
                                      fg: CGColor(red: 0.85, green: 0.98, blue: 1.0, alpha: 1.0),
                                      in: ctx, bounds: CGSize(width: w, height: h))
                        }
                    }
                }
            }

            if isCanvasOverlay, let cf = canvasFrame {
                let nr = cf.normalizedRect
                let sx0 = ((nr.minX - reg.minX) / regW) * Double(w)
                let sx1 = ((nr.maxX - reg.minX) / regW) * Double(w)
                let sy0Top = ((nr.minY - reg.minY) / regH) * Double(h)
                let sy1Top = ((nr.maxY - reg.minY) / regH) * Double(h)
                let yBottomCG = Double(h) - sy1Top
                let yTopCG = Double(h) - sy0Top
                let sheetW = sx1 - sx0
                let sheetH = yTopCG - yBottomCG

                if sheetW > 4 && sheetH > 4 {
                    let sheetCG = CGRect(x: sx0, y: yBottomCG, width: sheetW, height: sheetH)
                    let magenta = CGColor(red: 1.0, green: 0.12, blue: 0.78, alpha: 0.92)
                    let badgeBg = CGColor(red: 0.28, green: 0.04, blue: 0.22, alpha: 0.86)
                    let badgeFg = CGColor(red: 1.0, green: 0.90, blue: 0.98, alpha: 1.0)
                    let rulerFont = CTFontCreateWithName("Helvetica-Bold" as CFString, max(9.5, 8.0 * s), nil)
                    let unitsW = max(1, cf.unitsWidth)
                    let unitsH = max(1, cf.unitsHeight)
                    let fullGrid = (overlay == .canvasAndGrid)
                    let tickLen = max(6.0, 6.0 * s)

                    ctx.saveGState()
                    ctx.clip(to: sheetCG)

                    // Vertical ruler ticks & grid lines in `0...unitsWidth` canvas units.
                    let xStep = 50
                    var u = xStep
                    while u < unitsW {
                        let frac = Double(u) / Double(unitsW)
                        let px = sx0 + frac * sheetW
                        if px >= 0 && px <= Double(w) {
                            let isMajor = (u % 100 == 0)
                            if fullGrid {
                                ctx.setStrokeColor(CGColor(red: 1.0, green: 0.22, blue: 0.80, alpha: isMajor ? 0.36 : 0.14))
                                ctx.setLineWidth(isMajor ? max(1.0, 0.75 * s) : max(0.5, 0.4 * s))
                                ctx.move(to: CGPoint(x: px, y: yBottomCG))
                                ctx.addLine(to: CGPoint(x: px, y: yTopCG))
                                ctx.strokePath()
                            } else {
                                if u % 200 == 0 {
                                    ctx.setStrokeColor(CGColor(red: 1.0, green: 0.22, blue: 0.80, alpha: 0.18))
                                    ctx.setLineWidth(max(0.75, 0.55 * s))
                                    ctx.move(to: CGPoint(x: px, y: yBottomCG))
                                    ctx.addLine(to: CGPoint(x: px, y: yTopCG))
                                    ctx.strokePath()
                                }
                                ctx.setStrokeColor(magenta)
                                ctx.setLineWidth(isMajor ? max(1.2, 0.85 * s) : max(0.7, 0.5 * s))
                                let len = isMajor ? tickLen : tickLen * 0.55
                                ctx.move(to: CGPoint(x: px, y: yTopCG))
                                ctx.addLine(to: CGPoint(x: px, y: yTopCG - len))
                                ctx.strokePath()
                            }
                            if isMajor && px > sx0 + 24 && px < sx1 - 24 {
                                let labelY = min(Double(h) - 14 * s, yTopCG - 14 * s)
                                drawBadge("\(u)", at: CGPoint(x: px + 2, y: labelY), font: rulerFont,
                                          bg: badgeBg, fg: badgeFg, in: ctx, bounds: CGSize(width: w, height: h))
                            }
                        }
                        u += xStep
                    }

                    // Horizontal ruler ticks & grid lines in `0...unitsHeight` canvas units (0 = top).
                    let yStep = 50
                    var v = yStep
                    while v < unitsH {
                        let frac = Double(v) / Double(unitsH)
                        let pyCG = yTopCG - frac * sheetH
                        if pyCG >= 0 && pyCG <= Double(h) {
                            let isMajor = (v % 100 == 0)
                            if fullGrid {
                                ctx.setStrokeColor(CGColor(red: 1.0, green: 0.22, blue: 0.80, alpha: isMajor ? 0.36 : 0.14))
                                ctx.setLineWidth(isMajor ? max(1.0, 0.75 * s) : max(0.5, 0.4 * s))
                                ctx.move(to: CGPoint(x: sx0, y: pyCG))
                                ctx.addLine(to: CGPoint(x: sx1, y: pyCG))
                                ctx.strokePath()
                            } else {
                                if v % 200 == 0 {
                                    ctx.setStrokeColor(CGColor(red: 1.0, green: 0.22, blue: 0.80, alpha: 0.18))
                                    ctx.setLineWidth(max(0.75, 0.55 * s))
                                    ctx.move(to: CGPoint(x: sx0, y: pyCG))
                                    ctx.addLine(to: CGPoint(x: sx1, y: pyCG))
                                    ctx.strokePath()
                                }
                                ctx.setStrokeColor(magenta)
                                ctx.setLineWidth(isMajor ? max(1.2, 0.85 * s) : max(0.7, 0.5 * s))
                                let len = isMajor ? tickLen : tickLen * 0.55
                                ctx.move(to: CGPoint(x: sx0, y: pyCG))
                                ctx.addLine(to: CGPoint(x: sx0 + len, y: pyCG))
                                ctx.strokePath()
                            }
                            if isMajor && pyCG > yBottomCG + 18 && pyCG < yTopCG - 18 {
                                let labelX = max(2.0, sx0 + 3 * s)
                                drawBadge("\(v)", at: CGPoint(x: labelX, y: pyCG + 2), font: rulerFont,
                                          bg: badgeBg, fg: badgeFg, in: ctx, bounds: CGSize(width: w, height: h))
                            }
                        }
                        v += yStep
                    }

                    ctx.restoreGState()

                    // Crisp magenta sheet frame outline + corner tag (`0,0` / `W×H`).
                    ctx.setStrokeColor(magenta)
                    ctx.setLineWidth(max(2.0, 1.2 * s))
                    ctx.stroke(sheetCG)
                    let tag = "canvas \(unitsW)x\(unitsH)"
                    drawBadge(tag, at: CGPoint(x: max(2.0, sx0 + 2), y: min(Double(h) - 16 * s, yTopCG + 2)),
                              font: rulerFont, bg: magenta, fg: CGColor(red: 1, green: 1, blue: 1, alpha: 1),
                              in: ctx, bounds: CGSize(width: w, height: h))
                }
            }

            if drawMarks && (!marks.isEmpty || !unlabeledElements.isEmpty) {
                struct OverlayBadgeItem {
                    var text: String
                    var boxCG: CGRect
                    var anchorCG: CGRect
                    var outlineColor: CGColor
                    var badgeBg: CGColor
                    var badgeFg: CGColor
                    var badgeBorder: CGColor?
                    var sortY: Double
                    var sortX: Double
                }

                let badgeScale = min(2.5, s)
                let markFont = CTFontCreateWithName("Helvetica-Bold" as CFString, max(11, 8.5 * badgeScale), nil)
                let redColor = CGColor(red: 1.0, green: 0.18, blue: 0.22, alpha: 0.95)
                let white = CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
                let amberOutline = CGColor(red: 0.98, green: 0.70, blue: 0.06, alpha: 0.96)
                let amberBg = CGColor(red: 0.99, green: 0.75, blue: 0.08, alpha: 0.96)
                let amberFg = CGColor(red: 0.08, green: 0.05, blue: 0.01, alpha: 1.0)
                let amberBorder = CGColor(red: 0.36, green: 0.22, blue: 0.0, alpha: 0.92)

                let imgFrame = image.frame
                let bounds = CGSize(width: w, height: h)
                let boundsRect = CGRect(origin: .zero, size: bounds)
                var items: [OverlayBadgeItem] = []
                items.reserveCapacity(marks.count + unlabeledElements.count)

                for el in unlabeledElements {
                    guard !el.ref.isEmpty, let screenR = el.frame, screenR.width > 0, screenR.height > 0 else { continue }
                    guard let hit = screenR.intersection(imgFrame), hit.width > 0, hit.height > 0 else { continue }
                    let rx = (screenR.minX - image.origin.x) * image.scale
                    let ryCG = Double(h) - (screenR.maxY - image.origin.y) * image.scale
                    let rw = screenR.width * image.scale
                    let rh = screenR.height * image.scale
                    let cgRect = CGRect(x: rx, y: ryCG, width: rw, height: rh)
                    let visibleCG = cgRect.intersection(boundsRect)
                    guard !visibleCG.isNull, visibleCG.width >= 1, visibleCG.height >= 1 else { continue }
                    items.append(OverlayBadgeItem(
                        text: el.ref,
                        boxCG: cgRect,
                        anchorCG: visibleCG,
                        outlineColor: amberOutline,
                        badgeBg: amberBg,
                        badgeFg: amberFg,
                        badgeBorder: amberBorder,
                        sortY: hit.minY,
                        sortX: hit.minX
                    ))
                }

                for m in marks {
                    let screenR = ScreenRect(
                        x: m.windowFrame.x + m.normalizedRect.x * m.windowFrame.width,
                        y: m.windowFrame.y + m.normalizedRect.y * m.windowFrame.height,
                        width: m.normalizedRect.width * m.windowFrame.width,
                        height: m.normalizedRect.height * m.windowFrame.height
                    )
                    guard let hit = screenR.intersection(imgFrame), hit.width > 0, hit.height > 0 else { continue }
                    let rx = (screenR.minX - image.origin.x) * image.scale
                    let ryCG = Double(h) - (screenR.maxY - image.origin.y) * image.scale
                    let rw = screenR.width * image.scale
                    let rh = screenR.height * image.scale
                    let cgRect = CGRect(x: rx, y: ryCG, width: rw, height: rh)
                    let visibleCG = cgRect.intersection(boundsRect)
                    guard !visibleCG.isNull, visibleCG.width >= 1, visibleCG.height >= 1 else { continue }
                    items.append(OverlayBadgeItem(
                        text: m.ref,
                        boxCG: cgRect,
                        anchorCG: visibleCG,
                        outlineColor: redColor,
                        badgeBg: redColor,
                        badgeFg: white,
                        badgeBorder: nil,
                        sortY: hit.minY,
                        sortX: hit.minX
                    ))
                }

                items.sort { a, b in
                    let ra = Int((a.sortY / 8.0).rounded(.down))
                    let rb = Int((b.sortY / 8.0).rounded(.down))
                    if ra != rb { return ra < rb }
                    if a.sortX != b.sortX { return a.sortX < b.sortX }
                    if a.sortY != b.sortY { return a.sortY < b.sortY }
                    return a.text < b.text
                }

                // Draw all box outlines first so pill badges placed on top remain unobstructed.
                let lineW = max(1.5, 0.9 * badgeScale)
                for item in items {
                    ctx.setStrokeColor(item.outlineColor)
                    ctx.setLineWidth(lineW)
                    ctx.stroke(item.boxCG)
                }

                var placedBadges: [CGRect] = []
                placedBadges.reserveCapacity(items.count)
                for item in items {
                    let rect = drawPillBadge(
                        item.text, anchor: item.anchorCG, font: markFont,
                        bg: item.badgeBg, fg: item.badgeFg, border: item.badgeBorder,
                        leaderColor: item.outlineColor, in: ctx, bounds: bounds, placed: placedBadges
                    )
                    placedBadges.append(rect)
                }
            }

            // Force opaque alpha byte = 255 for straight-alpha RGBA8 consistency.
            for i in stride(from: 3, to: raw.count, by: 4) { raw[i] = 255 }
            return true
        }
        guard drew else { return image }
        return CapturedImage(width: w, height: h, pixels: out, origin: image.origin, scale: image.scale)
    }

    /// Selects a clamped, non-overlapping (or minimum-overlap) badge rect around `anchor` within `bounds`.
    static func placeBadgeRect(size: CGSize, anchor: CGRect, bounds: CGSize, placed: [CGRect]) -> CGRect {
        let bw = min(size.width, bounds.width)
        let bh = min(size.height, bounds.height)
        let maxX = max(0, bounds.width - bw)
        let maxY = max(0, bounds.height - bh)
        func clamped(_ x: CGFloat, _ y: CGFloat) -> CGRect {
            CGRect(x: max(0, min(maxX, x)), y: max(0, min(maxY, y)), width: bw, height: bh)
        }

        let gap: CGFloat = 1.5
        let stepY = bh + 2.0
        let stepX = max(8.0, bw * 0.55)

        let candidates: [CGPoint] = [
            CGPoint(x: anchor.minX, y: anchor.maxY + gap),
            CGPoint(x: anchor.minX, y: anchor.minY - bh - gap),
            CGPoint(x: anchor.maxX - bw, y: anchor.maxY + gap),
            CGPoint(x: anchor.maxX - bw, y: anchor.minY - bh - gap),
            CGPoint(x: anchor.midX - bw * 0.5, y: anchor.maxY + gap),
            CGPoint(x: anchor.midX - bw * 0.5, y: anchor.minY - bh - gap),
            CGPoint(x: anchor.minX, y: anchor.maxY + gap + stepY),
            CGPoint(x: anchor.minX, y: anchor.minY - bh - gap - stepY),
            CGPoint(x: anchor.maxX + gap, y: anchor.midY - bh * 0.5),
            CGPoint(x: anchor.minX - bw - gap, y: anchor.midY - bh * 0.5),
            CGPoint(x: anchor.minX + stepX, y: anchor.maxY + gap + stepY),
            CGPoint(x: anchor.minX - stepX, y: anchor.maxY + gap + stepY),
            CGPoint(x: anchor.minX + stepX, y: anchor.minY - bh - gap - stepY),
            CGPoint(x: anchor.minX - stepX, y: anchor.minY - bh - gap - stepY),
            CGPoint(x: anchor.minX, y: anchor.maxY + gap + stepY * 2),
            CGPoint(x: anchor.minX, y: anchor.minY - bh - gap - stepY * 2),
            CGPoint(x: anchor.minX, y: anchor.maxY - bh),
            CGPoint(x: anchor.minX, y: anchor.minY),
        ]

        var bestRect = clamped(anchor.minX, anchor.maxY + gap)
        var bestOverlap = CGFloat.greatestFiniteMagnitude
        for pt in candidates {
            let rect = clamped(pt.x, pt.y)
            let padded = rect.insetBy(dx: -1.0, dy: -1.0)
            var overlap: CGFloat = 0
            for other in placed {
                let inter = padded.intersection(other)
                if !inter.isNull && !inter.isEmpty {
                    overlap += inter.width * inter.height
                }
            }
            if overlap == 0 {
                return rect
            }
            if overlap < bestOverlap {
                bestOverlap = overlap
                bestRect = rect
            }
        }
        return bestRect
    }

    private static func drawPillBadge(_ text: String, anchor: CGRect, font: CTFont,
                                      bg: CGColor, fg: CGColor, border: CGColor?, leaderColor: CGColor,
                                      in ctx: CGContext, bounds: CGSize, placed: [CGRect]) -> CGRect {
        let attr = NSAttributedString(
            string: text,
            attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): fg,
            ]
        )
        let line = CTLineCreateWithAttributedString(attr as CFAttributedString)
        let tb = CTLineGetBoundsWithOptions(line, [])
        let padX: CGFloat = 3.5
        let padY: CGFloat = 1.5
        let size = CGSize(width: tb.width + padX * 2, height: tb.height + padY * 2)
        let tag = placeBadgeRect(size: size, anchor: anchor, bounds: bounds, placed: placed)

        // Draw a crisp 1 px leader line if collision avoidance nudged the pill away from its box.
        let vGap = max(0, max(tag.minY - anchor.maxY, anchor.minY - tag.maxY))
        let hGap = max(0, max(tag.minX - anchor.maxX, anchor.minX - tag.maxX))
        if vGap > 4.0 || hGap > 4.0 {
            let startX = max(tag.minX, min(tag.maxX, anchor.midX))
            let startY = max(tag.minY, min(tag.maxY, anchor.midY))
            let endX = max(anchor.minX, min(anchor.maxX, startX))
            let endY = max(anchor.minY, min(anchor.maxY, startY))
            ctx.setStrokeColor(leaderColor)
            ctx.setLineWidth(1.0)
            ctx.move(to: CGPoint(x: startX, y: startY))
            ctx.addLine(to: CGPoint(x: endX, y: endY))
            ctx.strokePath()
        }

        let radius = min(3.5, min(tag.width, tag.height) * 0.35)
        let pill = CGPath(roundedRect: tag, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.addPath(pill)
        ctx.setFillColor(bg)
        ctx.fillPath()
        if let border {
            ctx.addPath(pill)
            ctx.setStrokeColor(border)
            ctx.setLineWidth(0.9)
            ctx.strokePath()
        }
        ctx.textPosition = CGPoint(x: tag.minX + padX - tb.minX, y: tag.minY + padY - tb.minY)
        CTLineDraw(line, ctx)
        return tag
    }

    private static func drawBadge(_ text: String, at origin: CGPoint, font: CTFont,
                                  bg: CGColor, fg: CGColor, in ctx: CGContext, bounds: CGSize) {
        let attr = NSAttributedString(
            string: text,
            attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): fg,
            ]
        )
        let line = CTLineCreateWithAttributedString(attr as CFAttributedString)
        let tb = CTLineGetBoundsWithOptions(line, [])
        let padX: CGFloat = 3.0
        let padY: CGFloat = 1.5
        let bw = min(tb.width + padX * 2, bounds.width)
        let bh = min(tb.height + padY * 2, bounds.height)
        let clampedX = max(0, min(max(0, bounds.width - bw), origin.x))
        let clampedY = max(0, min(max(0, bounds.height - bh), origin.y))
        let tag = CGRect(x: clampedX, y: clampedY, width: bw, height: bh)
        ctx.setFillColor(bg)
        ctx.fill(tag)
        ctx.textPosition = CGPoint(x: tag.minX + padX - tb.minX, y: tag.minY + padY - tb.minY)
        CTLineDraw(line, ctx)
    }

}
