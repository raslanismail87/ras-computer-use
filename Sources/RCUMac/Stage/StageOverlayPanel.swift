import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// Immutable per-frame snapshot rendered by `StageCanvasView` inside a single display's overlay panel.
/// All coordinates are in global AppKit logical points; `StageCanvasView` shifts them to panel-local space.
struct StageRenderSnapshot {
    enum RippleStyle { case left, right, double, scroll, attention, done }
    enum BracketStyle { case ax, text, uncertain, done }

    struct Ripple {
        var center: CGPoint
        var progress: CGFloat // 0...1
        var style: RippleStyle
        var isBackground: Bool = true
    }

    struct Trail {
        var points: [CGPoint]
        var pressures: [CGFloat]?
        var alpha: CGFloat
        var isBackground: Bool
    }

    struct Bracket {
        var rect: CGRect
        var alpha: CGFloat
        var progress: CGFloat // 0...1
        var style: BracketStyle
        var isBackground: Bool = true
    }

    struct Badge {
        var text: String
        var alpha: CGFloat
        var anchor: CGPoint // AppKit global top-center-ish anchor
    }

    var ghostPos: CGPoint?
    var ghostAlpha: CGFloat = 0
    var ghostAngle: CGFloat = 0
    var ghostPressed = false
    /// When non-nil, ghost cursor and background brackets are clipped to these conservative visible AppKit rects.
    var ghostClipRects: [CGRect]?
    var suppressGhost = false

    var haloPos: CGPoint?
    var haloAlpha: CGFloat = 0

    var ripples: [Ripple] = []
    var trails: [Trail] = []
    var brackets: [Bracket] = []
    var badge: Badge?
}

/// Borderless, transparent, non-activating, click-through overlay panel covering one active display.
/// Uses `.statusBar` level (never `.cursorWindow`) and relies on `StageExclusionRegistry` `SCContentFilter`
/// exclusion (never deprecated `NSWindow.SharingType.none`).
@MainActor
final class StageOverlayPanel {
    let panel: NSPanel
    let canvas: StageCanvasView
    private(set) var isOrderedIn = false

    init(screen: NSScreen) {
        let frame = screen.frame
        let p = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .statusBar
        p.collectionBehavior = [
            .canJoinAllSpaces,
            .canJoinAllApplications,
            .fullScreenAuxiliary,
            .transient,
            .ignoresCycle,
        ]
        p.ignoresMouseEvents = true
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.setFrame(frame, display: false)

        let view = StageCanvasView(frame: CGRect(origin: .zero, size: frame.size))
        view.autoresizingMask = [.width, .height]
        view.wantsLayer = true
        view.layer?.isOpaque = false
        view.layer?.backgroundColor = NSColor.clear.cgColor
        p.contentView = view

        // Created strictly hidden; caller orders in only after `StageExclusionRegistry.syncActiveStreams()` completes.
        p.orderOut(nil)

        self.panel = p
        self.canvas = view
    }

    var windowId: CGWindowID? {
        let num = panel.windowNumber
        return num > 0 ? CGWindowID(num) : nil
    }

    var frame: CGRect { panel.frame }

    func show() {
        guard !isOrderedIn else { return }
        panel.orderFrontRegardless()
        isOrderedIn = true
    }

    func hide() {
        guard isOrderedIn else { return }
        canvas.update(StageRenderSnapshot(), panelFrame: panel.frame)
        panel.orderOut(nil)
        isOrderedIn = false
    }

    func update(_ snapshot: StageRenderSnapshot) {
        canvas.update(snapshot, panelFrame: panel.frame)
    }

    func close() {
        isOrderedIn = false
        panel.orderOut(nil)
        panel.close()
    }
}

@MainActor
final class StageCanvasView: NSView {
    private var snapshot = StageRenderSnapshot()
    private var panelFrame: CGRect = .zero

    override var isOpaque: Bool { false }

    func update(_ next: StageRenderSnapshot, panelFrame: CGRect) {
        self.snapshot = next
        self.panelFrame = panelFrame
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(dirtyRect)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        let localClips: [CGRect]? = snapshot.ghostClipRects?.map { StageCoords.toPanelLocal(rect: $0, panelFrame: panelFrame) }

        // Background effects fail closed when occlusion is unknown (`localClips == nil`) or `suppressGhost` is set.
        // Clipping is decided strictly per effect (`isBackground`), never disabled by a concurrent foreground halo (R2-31).
        func shouldSkipOrClip(isBackground: Bool) -> Bool {
            guard isBackground else { return false }
            if snapshot.suppressGhost { return true }
            guard let clips = localClips, !clips.isEmpty else { return true }
            ctx.clip(to: clips)
            return false
        }

        // 1. Trails
        for trail in snapshot.trails where trail.points.count >= 2 && trail.alpha > 0.01 {
            ctx.saveGState()
            if shouldSkipOrClip(isBackground: trail.isBackground) { ctx.restoreGState(); continue }
            drawTrail(trail, in: ctx)
            ctx.restoreGState()
        }

        // 2. Semantic brackets (AXPress, textEdit, uncertain, done) — clipped per effect when targeting a background window.
        for bracket in snapshot.brackets where bracket.alpha > 0.01 {
            let local = StageCoords.toPanelLocal(rect: bracket.rect, panelFrame: panelFrame)
            guard local.insetBy(dx: -24, dy: -24).intersects(bounds) else { continue }
            ctx.saveGState()
            if shouldSkipOrClip(isBackground: bracket.isBackground) { ctx.restoreGState(); continue }
            drawBracket(bracket, localRect: local, in: ctx)
            ctx.restoreGState()
        }

        // 3. Ripples
        for ripple in snapshot.ripples where ripple.progress < 1.0 {
            let local = StageCoords.toPanelLocal(point: ripple.center, panelFrame: panelFrame)
            guard bounds.insetBy(dx: -80, dy: -80).contains(local) else { continue }
            ctx.saveGState()
            if shouldSkipOrClip(isBackground: ripple.isBackground) { ctx.restoreGState(); continue }
            drawRipple(ripple, at: local, in: ctx)
            ctx.restoreGState()
        }

        // 4. Foreground HID tracking halo (never hides real system cursor)
        if let halo = snapshot.haloPos, snapshot.haloAlpha > 0.01 {
            let local = StageCoords.toPanelLocal(point: halo, panelFrame: panelFrame)
            if bounds.insetBy(dx: -40, dy: -40).contains(local) {
                drawForegroundHalo(at: local, alpha: snapshot.haloAlpha, in: ctx)
            }
        }

        // 5. Background ghost cursor (clipped conservatively when occluded)
        if !snapshot.suppressGhost, let ghost = snapshot.ghostPos, snapshot.ghostAlpha > 0.01 {
            let local = StageCoords.toPanelLocal(point: ghost, panelFrame: panelFrame)
            if bounds.insetBy(dx: -48, dy: -48).contains(local) {
                ctx.saveGState()
                if let clips = localClips {
                    if clips.isEmpty { ctx.restoreGState(); return }
                    ctx.clip(to: clips)
                }
                drawGhostCursor(at: local, angle: snapshot.ghostAngle, pressed: snapshot.ghostPressed,
                                alpha: snapshot.ghostAlpha, in: ctx)
                ctx.restoreGState()
            }
        }

        // 6. Transient menu command badge
        if let badge = snapshot.badge, badge.alpha > 0.01 {
            let local = StageCoords.toPanelLocal(point: badge.anchor, panelFrame: panelFrame)
            if bounds.insetBy(dx: -200, dy: -80).contains(local) {
                drawBadge(badge, at: local, in: ctx)
            }
        }
    }

    private func drawGhostCursor(at pt: CGPoint, angle: CGFloat, pressed: Bool, alpha: CGFloat, in ctx: CGContext) {
        ctx.saveGState()
        ctx.setAlpha(alpha)
        ctx.translateBy(x: pt.x, y: pt.y)
        let scale: CGFloat = pressed ? 0.84 : 1.0
        ctx.scaleBy(x: scale, y: scale)

        // Soft glowing contact ring centered on the exact delivered tip coordinate (0, 0).
        let glowColor = NSColor(calibratedRed: 0.08, green: 0.78, blue: 0.96, alpha: 0.28).cgColor
        ctx.setFillColor(glowColor)
        ctx.fillEllipse(in: CGRect(x: -9, y: -9, width: 18, height: 18))

        // Distinct sleek chevron-dart pointing precisely to (0, 0) (AppKit y-up: tail points down-right).
        // Intentionally styled unlike macOS's black system arrow so the user never mistakes it for their own pointer.
        let tilt = max(-0.18, min(0.18, angle))
        ctx.rotate(by: tilt)
        let path = CGMutablePath()
        path.move(to: .zero)
        path.addLine(to: CGPoint(x: 4.5, y: -22))
        path.addLine(to: CGPoint(x: 10.5, y: -15.5))
        path.addLine(to: CGPoint(x: 19.5, y: -14.5))
        path.closeSubpath()

        ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 6,
                      color: NSColor(calibratedRed: 0.0, green: 0.15, blue: 0.28, alpha: 0.55).cgColor)
        ctx.addPath(path)
        ctx.setFillColor(NSColor(calibratedRed: 0.06, green: 0.68, blue: 0.92, alpha: 0.96).cgColor)
        ctx.fillPath()

        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        ctx.addPath(path)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
        ctx.setLineWidth(1.5)
        ctx.setLineJoin(.round)
        ctx.strokePath()

        // Crisp 2.5 pt pinpoint dot on the exact action coordinate.
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fillEllipse(in: CGRect(x: -1.5, y: -1.5, width: 3, height: 3))
        ctx.restoreGState()
    }

    private func drawForegroundHalo(at pt: CGPoint, alpha: CGFloat, in ctx: CGContext) {
        ctx.saveGState()
        ctx.setAlpha(alpha)
        let outer = CGRect(x: pt.x - 19, y: pt.y - 19, width: 38, height: 38)
        ctx.setFillColor(NSColor(calibratedRed: 0.08, green: 0.78, blue: 0.96, alpha: 0.10).cgColor)
        ctx.fillEllipse(in: outer)
        ctx.setStrokeColor(NSColor(calibratedRed: 0.12, green: 0.80, blue: 0.98, alpha: 0.80).cgColor)
        ctx.setLineWidth(2.0)
        ctx.strokeEllipse(in: outer)
        ctx.restoreGState()
    }

    private func drawRipple(_ ripple: StageRenderSnapshot.Ripple, at pt: CGPoint, in ctx: CGContext) {
        let ease = 1.0 - pow(1.0 - ripple.progress, 3.0)
        let fade = max(0, 1.0 - ripple.progress)
        let color: NSColor
        let maxRadius: CGFloat
        var secondRing = false
        switch ripple.style {
        case .left:
            color = NSColor(calibratedRed: 0.10, green: 0.80, blue: 0.98, alpha: fade)
            maxRadius = 28
        case .right:
            color = NSColor(calibratedRed: 0.65, green: 0.42, blue: 0.98, alpha: fade)
            maxRadius = 30
        case .double:
            color = NSColor(calibratedRed: 0.10, green: 0.80, blue: 0.98, alpha: fade)
            maxRadius = 34
            secondRing = true
        case .scroll:
            color = NSColor(calibratedRed: 0.35, green: 0.85, blue: 0.95, alpha: fade * 0.75)
            maxRadius = 20
        case .attention:
            color = NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.04, alpha: fade)
            maxRadius = 46
            secondRing = true
        case .done:
            color = NSColor(calibratedRed: 0.06, green: 0.73, blue: 0.51, alpha: fade)
            maxRadius = 38
        }
        ctx.saveGState()
        let r = 4 + ease * maxRadius
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(max(1.0, 2.6 * fade))
        ctx.strokeEllipse(in: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2))
        if secondRing && ripple.progress > 0.18 {
            let p2 = (ripple.progress - 0.18) / 0.82
            let r2 = 4 + (1.0 - pow(1.0 - p2, 3.0)) * (maxRadius * 0.72)
            ctx.setStrokeColor(color.withAlphaComponent((1.0 - p2) * 0.85).cgColor)
            ctx.setLineWidth(max(0.8, 2.0 * (1.0 - p2)))
            ctx.strokeEllipse(in: CGRect(x: pt.x - r2, y: pt.y - r2, width: r2 * 2, height: r2 * 2))
        }
        ctx.restoreGState()
    }

    private func drawTrail(_ trail: StageRenderSnapshot.Trail, in ctx: CGContext) {
        let localPts = trail.points.map { StageCoords.toPanelLocal(point: $0, panelFrame: panelFrame) }
        guard localPts.count >= 2 else { return }
        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        let n = localPts.count - 1
        for i in 0..<n {
            let frac = CGFloat(i + 1) / CGFloat(n)
            let segAlpha = trail.alpha * frac * 0.65
            let pressure = (trail.pressures != nil && i < trail.pressures!.count) ? max(0.25, min(1.5, trail.pressures![i])) : 1.0
            ctx.setStrokeColor(NSColor(calibratedRed: 0.10, green: 0.80, blue: 0.98, alpha: segAlpha).cgColor)
            ctx.setLineWidth((1.5 + frac * 3.0) * pressure)
            ctx.beginPath()
            ctx.move(to: localPts[i])
            ctx.addLine(to: localPts[i + 1])
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private func drawBracket(_ bracket: StageRenderSnapshot.Bracket, localRect: CGRect, in ctx: CGContext) {
        ctx.saveGState()
        ctx.setAlpha(bracket.alpha)
        let ease = 1.0 - pow(1.0 - min(1.0, bracket.progress * 2.5), 3.0)
        let outset: CGFloat = bracket.style == .ax ? (8.0 - 5.0 * ease) : 3.0
        let r = localRect.insetBy(dx: -outset, dy: -outset)
        switch bracket.style {
        case .ax:
            let len = max(6, min(14, min(r.width, r.height) * 0.32))
            ctx.setStrokeColor(NSColor(calibratedRed: 0.10, green: 0.80, blue: 0.98, alpha: 0.95).cgColor)
            ctx.setLineWidth(2.4)
            ctx.setLineCap(.round)
            let corners: [(CGPoint, CGPoint, CGPoint)] = [
                (CGPoint(x: r.minX, y: r.maxY - len), CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.minX + len, y: r.maxY)),
                (CGPoint(x: r.maxX - len, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY - len)),
                (CGPoint(x: r.minX, y: r.minY + len), CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.minX + len, y: r.minY)),
                (CGPoint(x: r.maxX - len, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.minY + len)),
            ]
            for (a, b, c) in corners {
                ctx.beginPath()
                ctx.move(to: a); ctx.addLine(to: b); ctx.addLine(to: c)
                ctx.strokePath()
            }
        case .text, .uncertain, .done:
            let color: NSColor
            switch bracket.style {
            case .text: color = NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 0.88)
            case .uncertain: color = NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.04, alpha: 0.92)
            case .done: color = NSColor(calibratedRed: 0.06, green: 0.73, blue: 0.51, alpha: 0.92)
            case .ax: color = .clear
            }
            let path = CGPath(roundedRect: r, cornerWidth: 6, cornerHeight: 6, transform: nil)
            ctx.setFillColor(color.withAlphaComponent(0.08).cgColor)
            ctx.addPath(path); ctx.fillPath()
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(2.0)
            ctx.addPath(path); ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private func drawBadge(_ badge: StageRenderSnapshot.Badge, at anchor: CGPoint, in ctx: CGContext) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.96),
        ]
        let str = NSAttributedString(string: badge.text, attributes: attrs)
        let textSize = str.size()
        let padX: CGFloat = 12, padY: CGFloat = 6
        let pillW = textSize.width + padX * 2
        let pillH = textSize.height + padY * 2
        let rect = CGRect(x: anchor.x - pillW / 2, y: anchor.y - pillH / 2, width: pillW, height: pillH)

        ctx.saveGState()
        ctx.setAlpha(badge.alpha)
        let path = CGPath(roundedRect: rect, cornerWidth: pillH / 2, cornerHeight: pillH / 2, transform: nil)
        ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 10, color: NSColor.black.withAlphaComponent(0.35).cgColor)
        ctx.setFillColor(NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.16, alpha: 0.88).cgColor)
        ctx.addPath(path); ctx.fillPath()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        ctx.setStrokeColor(NSColor(calibratedRed: 0.12, green: 0.80, blue: 0.98, alpha: 0.55).cgColor)
        ctx.setLineWidth(1.0)
        ctx.addPath(path); ctx.strokePath()
        str.draw(at: CGPoint(x: rect.minX + padX, y: rect.minY + padY))
        ctx.restoreGState()
    }
}
