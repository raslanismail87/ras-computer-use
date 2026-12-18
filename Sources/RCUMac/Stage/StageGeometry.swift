import CoreGraphics
import Foundation
import RCUCore

/// Coordinate conversions between global Quartz logical points (top-left origin) and AppKit logical points
/// (bottom-left origin), always anchored to the **primary** display height (`CGDisplayBounds(CGMainDisplayID()).height`,
/// never `NSScreen.main`, which changes with the key window).
public enum StageCoords {
    public static func primaryDisplayHeight() -> CGFloat {
        let h = CGDisplayBounds(CGMainDisplayID()).height
        return h > 0 ? h : 1080
    }

    public static func quartzToAppKit(point: ScreenPoint, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: Double(primaryHeight) - point.y)
    }

    public static func quartzToAppKit(rect: ScreenRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: rect.x, y: Double(primaryHeight) - rect.y - rect.height, width: rect.width, height: rect.height)
    }

    public static func toPanelLocal(point: CGPoint, panelFrame: CGRect) -> CGPoint {
        CGPoint(x: point.x - panelFrame.minX, y: point.y - panelFrame.minY)
    }

    public static func toPanelLocal(rect: CGRect, panelFrame: CGRect) -> CGRect {
        CGRect(x: rect.minX - panelFrame.minX, y: rect.minY - panelFrame.minY, width: rect.width, height: rect.height)
    }
}

/// Critically-damped 2D harmonic spring for decorative ghost-cursor glide (zero overshoot).
/// Always call `snap(to:)` on discrete click/down events so the click origin is the exact delivered coordinate.
public struct StageSpring2D: Sendable, Equatable {
    public var position: CGPoint
    public var velocity: CGPoint
    public var target: CGPoint
    /// Natural angular frequency (rad/s). `28` gives crisp ~150 ms settle without overshoot.
    public var omega: CGFloat

    public init(position: CGPoint = .zero, omega: CGFloat = 28.0) {
        self.position = position
        self.velocity = .zero
        self.target = position
        self.omega = omega
    }

    public mutating func snap(to point: CGPoint) {
        position = point
        target = point
        velocity = .zero
    }

    public mutating func setTarget(_ point: CGPoint) {
        target = point
    }

    public var isSettled: Bool {
        let dx = target.x - position.x
        let dy = target.y - position.y
        return (dx * dx + dy * dy) < 0.04 && (velocity.x * velocity.x + velocity.y * velocity.y) < 1.0
    }

    public mutating func step(dt rawDt: CGFloat) {
        let dt = min(max(rawDt, 0.0001), 0.05)
        let f = 1.0 + 2.0 * dt * omega
        let oo = omega * omega
        let hoo = dt * oo
        let hhoo = dt * hoo
        let detInv = 1.0 / (f + hhoo)

        let detX = f * position.x + dt * velocity.x + hhoo * target.x
        let detY = f * position.y + dt * velocity.y + hhoo * target.y
        let detVx = velocity.x + hoo * (target.x - position.x)
        let detVy = velocity.y + hoo * (target.y - position.y)

        position = CGPoint(x: detX * detInv, y: detY * detInv)
        velocity = CGPoint(x: detVx * detInv, y: detVy * detInv)
        if isSettled {
            position = target
            velocity = .zero
        }
    }
}

/// Conservative rectangular visibility subtraction for background ghost-cursor occlusion clipping.
/// Built only when the target window changes or window/Space/display notifications fire — never polled at 120 Hz.
/// If subtracting overlapping occluders fragments into too many rectangles, returns `nil` (uncertain → suppress ghost).
public enum StageOcclusion {
    public static let maxFragments = 24

    public static func visibleRects(target: CGRect, occluders: [CGRect]) -> [CGRect]? {
        guard !target.isNull, target.width >= 1, target.height >= 1 else { return [] }
        var pieces: [CGRect] = [target]
        for occ in occluders {
            guard !occ.isNull, occ.width >= 1, occ.height >= 1, occ.intersects(target) else { continue }
            var next: [CGRect] = []
            next.reserveCapacity(pieces.count + 3)
            for p in pieces {
                let hit = p.intersection(occ)
                if hit.isNull || hit.width < 0.5 || hit.height < 0.5 {
                    next.append(p)
                    continue
                }
                // Split `p \ hit` into up to 4 disjoint strips (top, bottom, left, right).
                if hit.maxY < p.maxY - 0.5 {
                    next.append(CGRect(x: p.minX, y: hit.maxY, width: p.width, height: p.maxY - hit.maxY))
                }
                if hit.minY > p.minY + 0.5 {
                    next.append(CGRect(x: p.minX, y: p.minY, width: p.width, height: hit.minY - p.minY))
                }
                let midH = hit.height
                if midH >= 0.5 {
                    if hit.minX > p.minX + 0.5 {
                        next.append(CGRect(x: p.minX, y: hit.minY, width: hit.minX - p.minX, height: midH))
                    }
                    if hit.maxX < p.maxX - 0.5 {
                        next.append(CGRect(x: hit.maxX, y: hit.minY, width: p.maxX - hit.maxX, height: midH))
                    }
                }
            }
            if next.count > maxFragments { return nil }
            pieces = next
            if pieces.isEmpty { return [] }
        }
        return pieces
    }

    /// Queries WindowServer once for on-screen windows above `windowId` (excluding `Stage`'s own overlay windows)
    /// and returns conservative visible Quartz rectangles (`nil` when visibility is uncertain).
    public static func liveVisibleQuartzRects(forWindowId windowId: CGWindowID,
                                              excludedIDs: Set<CGWindowID>) -> [CGRect]? {
        guard let targetRec = Background.window(windowId), targetRec.onScreen else { return nil }
        guard let above = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .excludeDesktopElements], windowId) as? [[String: Any]] else {
            return nil
        }
        var occluders: [CGRect] = []
        for info in above {
            guard let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { continue }
            if id == windowId || excludedIDs.contains(id) { continue }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            // Ignore desktop/wallpaper layers and status-bar/cursor overlays above regular windows (e.g. menu bar is
            // already handled; only subtract opaque normal/floating/modal/popover windows).
            guard layer >= 0 && layer <= 101 else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.08 else { continue }
            guard let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict) else { continue }
            if bounds.intersects(targetRec.bounds) {
                occluders.append(bounds)
            }
        }
        return visibleRects(target: targetRec.bounds, occluders: occluders)
    }
}

/// Relocates the Control Pill away from a foreground `.hid` gesture envelope (or temporarily disables hit-testing
/// if every display corner intersects the envelope).
public enum StagePillDodge {
    public enum Action: Equatable, Sendable {
        case keep
        case move(CGRect)
        case disableHitTesting
    }

    public static func plan(currentFrame: CGRect, avoiding envelope: CGRect, inDisplay display: CGRect,
                            margin: CGFloat = 16, topInset: CGFloat = 38) -> Action {
        guard currentFrame.intersects(envelope) else { return .keep }
        let w = currentFrame.width
        let h = currentFrame.height
        let candidates: [CGRect] = [
            // Top-right (AppKit bottom-left origin)
            CGRect(x: display.maxX - w - margin, y: display.maxY - h - topInset, width: w, height: h),
            // Top-left
            CGRect(x: display.minX + margin, y: display.maxY - h - topInset, width: w, height: h),
            // Bottom-right
            CGRect(x: display.maxX - w - margin, y: display.minY + margin, width: w, height: h),
            // Bottom-left
            CGRect(x: display.minX + margin, y: display.minY + margin, width: w, height: h),
        ]
        if let best = candidates.first(where: { !$0.intersects(envelope) }) {
            return .move(best)
        }
        return .disableHitTesting
    }
}
