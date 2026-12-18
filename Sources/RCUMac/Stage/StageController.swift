import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import RCUCore

/// In-process 120 Hz `Stage` coordinator living on `RCU.app`'s `@MainActor` run loop.
/// Owns one `StageOverlayPanel` per active display plus a single `StageControlPill`, runs the capture-exclusion
/// handshake before revealing panels, drops late events from retired operation generations, and pauses its
/// `CADisplayLink` whenever idle (0% CPU at rest).
@MainActor
public final class StageController: NSObject, StageSink {
    public var mode: StageMode {
        didSet {
            if mode == .off { hideAll() }
            onModeChanged?(mode)
        }
    }
    public var onPause: (@Sendable () -> Void)?
    public var onStop: (@Sendable () -> Void)?
    public var onModeChanged: (@MainActor (StageMode) -> Void)?

    private var panels: [StageOverlayPanel] = []
    private var pill: StageControlPill?
    private var displayLink: CADisplayLink?
    private var lastTickTime: CFTimeInterval = 0
    private var displayGeneration: UInt64 = 1
    private var panelsSynced = false
    private var pendingPillShow = false
    private var lastOcclusionRefreshAt: CFTimeInterval = 0
    private var screenObserver: (any NSObjectProtocol)?
    private var workspaceObserver: (any NSObjectProtocol)?

    // Operation lifecycle state
    private var activeOpGen: UInt64 = 0
    private var activeApp: String?
    private var activeStep: String = ""
    private var maxRetiredGen: UInt64 = 0
    private var isOperationActive = false

    // Animation state (all coordinates in global AppKit logical points)
    private var spring = StageSpring2D()
    private var hasGhost = false
    private var ghostAlpha: CGFloat = 0
    private var ghostTargetAlpha: CGFloat = 0
    private var ghostPressedUntil: CFTimeInterval = 0
    private var ghostLastActiveAt: CFTimeInterval = 0
    private var ghostWindowId: CGWindowID?
    private var cachedClipRects: [CGRect]?
    private var suppressGhost = false
    private var lastDeliveryWasBackground = true

    private var haloPos: CGPoint?
    private var haloExpiresAt: CFTimeInterval = 0

    private struct ActiveRipple {
        var center: CGPoint
        var startedAt: CFTimeInterval
        var duration: CFTimeInterval
        var style: StageRenderSnapshot.RippleStyle
        var isBackground: Bool
    }
    struct ActiveTrail {
        var points: [CGPoint]
        var pressures: [CGFloat]?
        var startedAt: CFTimeInterval
        var duration: CFTimeInterval
        var isBackground: Bool
        var liveGeneration: UInt64?

        static func update(_ trails: inout [Self], generation: UInt64, phase: StageEvent.StrokePhase,
                           point: CGPoint, pressure: Double?, background: Bool, now: CFTimeInterval) {
            if phase == .down {
                trails.append(Self(points: [], pressures: pressure == nil ? nil : [], startedAt: now,
                                   duration: 0.85, isBackground: background, liveGeneration: generation))
            }
            guard let i = trails.indices.last, trails[i].liveGeneration == generation else { return }
            if phase == .up {
                trails[i].liveGeneration = nil
                trails[i].startedAt = now
            } else if trails[i].points.last != point {
                trails[i].points.append(point)
                trails[i].pressures?.append(CGFloat(pressure ?? 1))
            }
        }

        func snapshot(at now: CFTimeInterval) -> StageRenderSnapshot.Trail {
            let alpha = liveGeneration == nil ? max(0, 1 - (now - startedAt) / duration) : 1
            if points.count <= 96 {
                return .init(points: points, pressures: pressures, alpha: alpha, isBackground: isBackground)
            }
            let indices = (0..<96).map { $0 * (points.count - 1) / 95 }
            return .init(points: indices.map { points[$0] }, pressures: pressures.map { p in indices.map { p[$0] } },
                         alpha: alpha, isBackground: isBackground)
        }
    }
    private struct ActiveBracket {
        var rect: CGRect
        var startedAt: CFTimeInterval
        var duration: CFTimeInterval
        var style: StageRenderSnapshot.BracketStyle
        var isBackground: Bool
    }
    private struct ActiveBadge {
        var text: String
        var anchor: CGPoint
        var startedAt: CFTimeInterval
        var duration: CFTimeInterval
    }

    private var ripples: [ActiveRipple] = []
    private var trails: [ActiveTrail] = []
    private var brackets: [ActiveBracket] = []
    private var badge: ActiveBadge?

    public init(mode: StageMode = StageMode.fromEnvironment()) {
        self.mode = mode
        super.init()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleScreensChanged() }
        }
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshOcclusionCache() }
        }
    }

    public func install() {
        StageHub.shared.setSink(self)
        rebuildSurfacesIfNeeded()
        Task { await syncExclusionAndPublish(reveal: false) }
    }

    public func uninstall() {
        StageHub.shared.setSink(nil)
        stopDisplayLink()
        for p in panels { p.close() }
        panels.removeAll()
        pill?.close()
        pill = nil
        StageExclusionRegistry.shared.setExcludedWindowIDs([])
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver); self.screenObserver = nil }
        if let workspaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver); self.workspaceObserver = nil }
    }

    // MARK: - StageSink (callable from any thread/actor)

    nonisolated public func handle(_ event: StageEvent) {
        DispatchQueue.main.async { [weak self] in
            self?.process(event)
        }
    }

    nonisolated public func prepareForegroundGesture(_ envelope: ScreenRect) async {
        let changed: Bool = await MainActor.run {
            guard self.mode != .off else { return false }
            let h = StageCoords.primaryDisplayHeight()
            let appKitRect = StageCoords.quartzToAppKit(rect: envelope, primaryHeight: h)
            return self.pill?.prepareForGesture(envelopeAppKit: appKitRect) ?? false
        }
        // Only yield a frame (~8 ms) when the pill actually relocated or toggled hit-testing.
        if changed {
            try? await Task.sleep(nanoseconds: 8_000_000)
        }
    }

    nonisolated public func finishForegroundGesture() {
        Task { @MainActor [weak self] in
            self?.pill?.finishGesture()
        }
    }

    // MARK: - Demo preview

    /// Plays a brief (~3 s) non-mutating visual preview of the ghost cursor, ripple, trail, lock-on brackets,
    /// menu badge, verified check pulse, and Control Pill.
    public func runDemo() {
        let prevMode = mode
        if mode == .off { mode = .on }
        let screen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first
        let h = StageCoords.primaryDisplayHeight()
        let cx = Double(screen?.frame.midX ?? 640)
        let cy = Double(h) - Double(screen?.frame.midY ?? 400)
        let gen = StageHub.shared.allocateGeneration()
        let p1 = ScreenPoint(x: cx - 180, y: cy - 60)
        let p2 = ScreenPoint(x: cx, y: cy)
        let p3 = ScreenPoint(x: cx + 170, y: cy - 20)
        let curve = (0...18).map { i -> ScreenPoint in
            let t = Double(i) / 18.0
            let x = p2.x + (p3.x - p2.x) * t
            let y = p2.y - sin(t * .pi) * 70
            return ScreenPoint(x: x, y: y)
        }
        Task { @MainActor in
            self.process(.operationStarted(opId: "demo", opGen: gen, app: "RCU Preview", foreground: false))
            self.process(.operationStep(opGen: gen, step: "Gliding ghost cursor"))
            self.process(.pointerMove(opGen: gen, point: p1, background: true, windowId: nil))
            try? await Task.sleep(nanoseconds: 450_000_000)
            self.process(.operationStep(opGen: gen, step: "Click target"))
            self.process(.pointerClick(opGen: gen, point: p2, button: .left, count: 1, background: true, windowId: nil))
            try? await Task.sleep(nanoseconds: 450_000_000)
            self.process(.operationStep(opGen: gen, step: "Drag stroke"))
            self.process(.pointerDrag(opGen: gen, points: curve, background: true, windowId: nil))
            try? await Task.sleep(nanoseconds: 550_000_000)
            self.process(.operationStep(opGen: gen, step: "AXPress lock-on"))
            self.process(.axPress(opGen: gen, frame: ScreenRect(x: p3.x - 55, y: p3.y - 16, width: 110, height: 32), windowId: nil))
            self.process(.menuAction(opGen: gen, label: "File › Export…", windowId: nil))
            try? await Task.sleep(nanoseconds: 550_000_000)
            self.process(.verifiedDone(opGen: gen, frame: ScreenRect(x: p3.x - 55, y: p3.y - 16, width: 110, height: 32)))
            try? await Task.sleep(nanoseconds: 550_000_000)
            self.process(.operationEnded(opGen: gen))
            try? await Task.sleep(nanoseconds: 400_000_000)
            if prevMode == .off { self.mode = .off }
        }
    }

    // MARK: - Event processing

    private func process(_ event: StageEvent) {
        guard mode != .off else { return }
        let gen = event.opGen
        // Never allow late events from a retired generation to resurrect a finished operation.
        if gen > 0 && gen <= maxRetiredGen { return }

        let now = CACurrentMediaTime()
        let primaryH = StageCoords.primaryDisplayHeight()

        switch event {
        case .operationStarted(_, let opGen, let app, let foreground):
            activeOpGen = max(activeOpGen, opGen)
            activeApp = app
            activeStep = "Starting…"
            isOperationActive = true
            pendingPillShow = true
            lastDeliveryWasBackground = !foreground
            ensureSurfacesVisible()

        case .operationStep(_, let step):
            activeStep = step
            pill?.update(step: step)

        case .operationEnded(let opGen):
            maxRetiredGen = max(maxRetiredGen, opGen)
            for i in trails.indices where trails[i].liveGeneration == opGen {
                trails[i].liveGeneration = nil
                trails[i].startedAt = now
            }
            if opGen >= activeOpGen {
                isOperationActive = false
                pendingPillShow = false
                ghostTargetAlpha = 0
                haloPos = nil
                lastDeliveryWasBackground = true
                pill?.hide()
                ensureDisplayLinkRunning()
            }

        case .pointerMove(_, let pt, let bg, let wid):
            lastDeliveryWasBackground = bg
            let ap = StageCoords.quartzToAppKit(point: pt, primaryHeight: primaryH)
            ensureSurfacesVisible()
            if bg {
                setGhostTargetWindow(wid)
                if !hasGhost { spring.snap(to: ap); hasGhost = true } else { spring.setTarget(ap) }
                ghostTargetAlpha = 1.0
                ghostLastActiveAt = now
            } else {
                haloPos = ap
                haloExpiresAt = now + 0.65
            }
            ensureDisplayLinkRunning()

        case .pointerClick(_, let pt, let button, let count, let bg, let wid):
            lastDeliveryWasBackground = bg
            let ap = StageCoords.quartzToAppKit(point: pt, primaryHeight: primaryH)
            ensureSurfacesVisible()
            let style: StageRenderSnapshot.RippleStyle = (button == .right) ? .right : (count >= 2 ? .double : .left)
            if bg {
                setGhostTargetWindow(wid)
                // Always snap click origin to the exact delivered coordinate.
                spring.snap(to: ap)
                hasGhost = true
                ghostAlpha = 1.0
                ghostTargetAlpha = 1.0
                ghostPressedUntil = now + 0.14
                ghostLastActiveAt = now
            } else {
                haloPos = ap
                haloExpiresAt = now + 0.55
            }
            ripples.append(ActiveRipple(center: ap, startedAt: now, duration: count >= 2 ? 0.50 : 0.36, style: style, isBackground: bg))
            ensureDisplayLinkRunning()

        case .pointerDrag(_, let pts, let bg, let wid):
            lastDeliveryWasBackground = bg
            guard let first = pts.first, let last = pts.last else { return }
            let apPts = pts.map { StageCoords.quartzToAppKit(point: $0, primaryHeight: primaryH) }
            let start = StageCoords.quartzToAppKit(point: first, primaryHeight: primaryH)
            let end = StageCoords.quartzToAppKit(point: last, primaryHeight: primaryH)
            ensureSurfacesVisible()
            trails.append(ActiveTrail(points: apPts, pressures: nil, startedAt: now, duration: 0.70, isBackground: bg))
            if bg {
                setGhostTargetWindow(wid)
                if !hasGhost { spring.snap(to: start); hasGhost = true }
                spring.setTarget(end)
                ghostTargetAlpha = 1.0
                ghostLastActiveAt = now
            } else {
                // Anchor halo at the stroke start; live tip `.pointerMove` callbacks track it forward during delivery.
                haloPos = start
                haloExpiresAt = now + 0.65
            }
            ensureDisplayLinkRunning()

        case .pointerDraw(let generation, let phase, let point, let pressure, let bg, let wid):
            let tip = StageCoords.quartzToAppKit(point: point, primaryHeight: primaryH)
            ActiveTrail.update(&trails, generation: generation, phase: phase, point: tip,
                               pressure: pressure, background: bg, now: now)
            lastDeliveryWasBackground = bg
            ensureSurfacesVisible()
            if bg {
                setGhostTargetWindow(wid)
                spring.snap(to: tip)
                hasGhost = true
                ghostTargetAlpha = 1.0
                ghostLastActiveAt = now
            } else {
                haloPos = tip
                haloExpiresAt = now + 0.65
            }
            ensureDisplayLinkRunning()

        case .pointerScroll(_, let pt, _, _, let bg, let wid):
            lastDeliveryWasBackground = bg
            let ap = StageCoords.quartzToAppKit(point: pt, primaryHeight: primaryH)
            ensureSurfacesVisible()
            if bg {
                setGhostTargetWindow(wid)
                if !hasGhost { spring.snap(to: ap); hasGhost = true } else { spring.setTarget(ap) }
                ghostTargetAlpha = 1.0
                ghostLastActiveAt = now
            } else {
                haloPos = ap
                haloExpiresAt = now + 0.50
            }
            ripples.append(ActiveRipple(center: ap, startedAt: now, duration: 0.28, style: .scroll, isBackground: bg))
            ensureDisplayLinkRunning()

        case .axPress(_, let frame, let wid):
            let apRect = StageCoords.quartzToAppKit(rect: frame, primaryHeight: primaryH)
            let isBg = wid.flatMap { Background.window($0)?.pid }.map { $0 != Apps.frontmostPid() } ?? true
            lastDeliveryWasBackground = isBg
            ensureSurfacesVisible()
            if isBg, let wid { setGhostTargetWindow(wid) }
            brackets.append(ActiveBracket(rect: apRect, startedAt: now, duration: 0.42, style: .ax, isBackground: isBg))
            ensureDisplayLinkRunning()

        case .textEdit(_, let frame, let wid):
            let apRect = StageCoords.quartzToAppKit(rect: frame, primaryHeight: primaryH)
            let isBg = wid.flatMap { Background.window($0)?.pid }.map { $0 != Apps.frontmostPid() } ?? true
            lastDeliveryWasBackground = isBg
            ensureSurfacesVisible()
            if isBg, let wid { setGhostTargetWindow(wid) }
            brackets.append(ActiveBracket(rect: apRect, startedAt: now, duration: 0.55, style: .text, isBackground: isBg))
            ensureDisplayLinkRunning()

        case .menuAction(_, let label, _):
            ensureSurfacesVisible()
            let anchor: CGPoint
            if let pillFrame = pill?.panel.frame {
                anchor = CGPoint(x: pillFrame.midX, y: pillFrame.minY - 22)
            } else {
                anchor = CGPoint(x: 400, y: primaryH - 64)
            }
            badge = ActiveBadge(text: label, anchor: anchor, startedAt: now, duration: 1.1)
            ensureDisplayLinkRunning()

        case .receiptUncertain(_, let frame, let bg, let wid):
            lastDeliveryWasBackground = bg
            ensureSurfacesVisible()
            if bg, let wid { setGhostTargetWindow(wid) }
            if let frame {
                let apRect = StageCoords.quartzToAppKit(rect: frame, primaryHeight: primaryH)
                brackets.append(ActiveBracket(rect: apRect, startedAt: now, duration: 0.75, style: .uncertain, isBackground: bg))
            }
            ensureDisplayLinkRunning()

        case .verifiedDone(_, let frame):
            ensureSurfacesVisible()
            if let frame {
                let apRect = StageCoords.quartzToAppKit(rect: frame, primaryHeight: primaryH)
                brackets.append(ActiveBracket(rect: apRect, startedAt: now, duration: 0.65, style: .done, isBackground: lastDeliveryWasBackground))
                ripples.append(ActiveRipple(center: CGPoint(x: apRect.midX, y: apRect.midY), startedAt: now, duration: 0.55, style: .done, isBackground: lastDeliveryWasBackground))
            } else if hasGhost {
                ripples.append(ActiveRipple(center: spring.position, startedAt: now, duration: 0.55, style: .done, isBackground: true))
            }
            ensureDisplayLinkRunning()

        case .needsAttention(_, let frame):
            ensureSurfacesVisible()
            pill?.setAttentionState("Needs attention")
            if let frame {
                let apRect = StageCoords.quartzToAppKit(rect: frame, primaryHeight: primaryH)
                ripples.append(ActiveRipple(center: CGPoint(x: apRect.midX, y: apRect.midY), startedAt: now, duration: 0.9, style: .attention, isBackground: false))
            }
            ensureDisplayLinkRunning()
        }
    }

    // MARK: - Surface lifecycle & exclusion handshake

    private func rebuildSurfacesIfNeeded() {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        if panels.count == screens.count, zip(panels, screens).allSatisfy({ $0.frame == $1.frame }), pill != nil {
            return
        }
        stopDisplayLink()
        for p in panels { p.close() }
        panels = screens.map { StageOverlayPanel(screen: $0) }
        if pill == nil {
            pill = StageControlPill(
                onPause: { [weak self] in self?.onPause?() },
                onStop: { [weak self] in self?.onStop?() }
            )
        } else {
            pill?.placeDefault()
        }
        panelsSynced = false
        displayGeneration &+= 1
    }

    private func handleScreensChanged() {
        rebuildSurfacesIfNeeded()
        refreshOcclusionCache()
        let shouldReveal = mode != .off && (isOperationActive || ghostAlpha > 0.01)
        Task { await syncExclusionAndPublish(reveal: shouldReveal) }
    }

    private func ensureSurfacesVisible() {
        rebuildSurfacesIfNeeded()
        if panelsSynced {
            for p in panels { p.show() }
            if pendingPillShow, isOperationActive, let app = activeApp {
                pill?.show(app: app, step: activeStep)
                pendingPillShow = false
            }
            return
        }
        Task { await syncExclusionAndPublish(reveal: true) }
    }

    private func syncExclusionAndPublish(reveal: Bool) async {
        // Fail closed if any overlay panel or the control pill lacks a live window ID (never reveal unexcluded — R3-11).
        var ids = Set<CGWindowID>()
        for p in panels {
            guard let wid = p.windowId else { return }
            ids.insert(wid)
        }
        if let pill {
            guard let pid = pill.windowId else { return }
            ids.insert(pid)
        }
        StageExclusionRegistry.shared.setExcludedWindowIDs(ids)
        let synced = await StageExclusionRegistry.shared.syncActiveStreams()
        guard synced else { return }
        panelsSynced = true
        if reveal && mode != .off {
            for p in panels { p.show() }
            if pendingPillShow, isOperationActive, let app = activeApp {
                pill?.show(app: app, step: activeStep)
                pendingPillShow = false
            }
        }
    }

    private func hideAll() {
        stopDisplayLink()
        for p in panels { p.hide() }
        pill?.hide()
        ghostAlpha = 0
        ghostTargetAlpha = 0
        hasGhost = false
        haloPos = nil
        ripples.removeAll()
        trails.removeAll()
        brackets.removeAll()
        badge = nil
    }

    private func setGhostTargetWindow(_ windowId: CGWindowID?) {
        guard windowId != ghostWindowId else { return }
        ghostWindowId = windowId
        refreshOcclusionCache()
    }

    private func refreshOcclusionCache() {
        guard let wid = ghostWindowId else {
            cachedClipRects = nil
            suppressGhost = false
            return
        }
        let excluded = StageExclusionRegistry.shared.excludedWindowIDs
        guard let quartzRects = StageOcclusion.liveVisibleQuartzRects(forWindowId: wid, excludedIDs: excluded) else {
            cachedClipRects = nil
            suppressGhost = true
            return
        }
        suppressGhost = quartzRects.isEmpty
        let h = StageCoords.primaryDisplayHeight()
        cachedClipRects = quartzRects.map { StageCoords.quartzToAppKit(rect: ScreenRect(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height), primaryHeight: h) }
    }

    // MARK: - 120 Hz CADisplayLink

    private func ensureDisplayLinkRunning() {
        if let link = displayLink {
            if link.isPaused {
                lastTickTime = CACurrentMediaTime()
                link.isPaused = false
            }
            return
        }
        guard let hostPanel = panels.first?.panel else { return }
        let link = hostPanel.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        lastTickTime = CACurrentMediaTime()
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.timestamp > 0 ? link.timestamp : CACurrentMediaTime()
        let dt = CGFloat(lastTickTime > 0 ? max(0.001, min(0.05, now - lastTickTime)) : 1.0 / 60.0)
        lastTickTime = now

        if hasGhost {
            spring.step(dt: dt)
            if !isOperationActive || (now - ghostLastActiveAt > 3.5) {
                ghostTargetAlpha = 0
            }
            let rate: CGFloat = ghostTargetAlpha > ghostAlpha ? 14.0 : 5.5
            ghostAlpha += (ghostTargetAlpha - ghostAlpha) * min(1.0, rate * dt)
            if ghostAlpha < 0.01 && ghostTargetAlpha == 0 {
                ghostAlpha = 0
                hasGhost = false
            }
        }

        if ghostWindowId != nil,
           (hasGhost || !brackets.isEmpty || !ripples.isEmpty || !trails.isEmpty),
           (now - lastOcclusionRefreshAt) >= 0.065 {
            lastOcclusionRefreshAt = now
            refreshOcclusionCache()
        }

        var snap = StageRenderSnapshot()
        if ghostWindowId != nil {
            snap.ghostClipRects = cachedClipRects
            snap.suppressGhost = suppressGhost
        }
        if hasGhost {
            snap.ghostPos = spring.position
            snap.ghostAlpha = ghostAlpha
            snap.ghostAngle = -spring.velocity.x * 0.00018
            snap.ghostPressed = now < ghostPressedUntil
        }
        if let halo = haloPos, now < haloExpiresAt {
            snap.haloPos = halo
            snap.haloAlpha = CGFloat(min(1.0, (haloExpiresAt - now) / 0.25))
        } else {
            haloPos = nil
        }

        ripples.removeAll { now - $0.startedAt >= $0.duration }
        snap.ripples = ripples.map {
            StageRenderSnapshot.Ripple(center: $0.center, progress: CGFloat((now - $0.startedAt) / $0.duration), style: $0.style, isBackground: $0.isBackground)
        }

        trails.removeAll { $0.liveGeneration == nil && now - $0.startedAt >= $0.duration }
        snap.trails = trails.map { $0.snapshot(at: now) }

        brackets.removeAll { now - $0.startedAt >= $0.duration }
        snap.brackets = brackets.map {
            let p = CGFloat((now - $0.startedAt) / $0.duration)
            let alpha: CGFloat = p < 0.6 ? 1.0 : max(0, (1.0 - p) / 0.4)
            return StageRenderSnapshot.Bracket(rect: $0.rect, alpha: alpha, progress: p, style: $0.style, isBackground: $0.isBackground)
        }

        if let b = badge {
            let elapsed = now - b.startedAt
            if elapsed >= b.duration {
                badge = nil
            } else {
                let p = CGFloat(elapsed / b.duration)
                let a: CGFloat = p < 0.15 ? (p / 0.15) : (p > 0.75 ? max(0, (1.0 - p) / 0.25) : 1.0)
                snap.badge = StageRenderSnapshot.Badge(text: b.text, alpha: a, anchor: b.anchor)
            }
        }

        for p in panels { p.update(snap) }

        let idle = !hasGhost && haloPos == nil && ripples.isEmpty && trails.isEmpty && brackets.isEmpty && badge == nil
        if idle {
            link.isPaused = true
            if !isOperationActive {
                for p in panels { p.hide() }
            }
        }
    }
}
