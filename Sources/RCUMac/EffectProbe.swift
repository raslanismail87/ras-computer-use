import CoreGraphics
import Foundation
import RCUCore
import ScreenCaptureKit

/// Detects whether a background action had any effect on the target app: an accessibility notification or a change in
/// the app's own window pixels (captured off-screen, so it works while the app is covered).
final class EffectProbe: @unchecked Sendable {
    private static let meaningful: Set<UIEventKind> = [.valueChanged, .titleChanged, .windowCreated, .windowDestroyed, .sheetCreated,
                                                       .elementDestroyed, .menuOpened, .layoutChanged, .selectionChanged]
    private let pid: pid_t
    private let window: CGWindowID?
    /// Screen area where the effect must show (around a click); nil = the window without its title bar.
    private let region: ScreenRect?
    private let lock = NSLock()
    private var events = 0
    private var listener: Task<Void, Never>?
    private var baseline: [Float] = []
    /// The window's running view and what it showed before the input, when the window can be watched that way.
    private var pulse: WindowPulse?
    private var mark: WindowPulse.Mark?

    private init(pid: pid_t, window: CGWindowID?, region: ScreenRect?) {
        self.pid = pid
        self.window = window
        self.region = region
    }

    /// Activating a window repaints its title bar and focus rings, so pixel evidence comes from `region` (or the window
    /// below its title bar), never from the chrome.
    static func start(pid: pid_t, window: CGWindowID?, around points: [ScreenPoint] = []) async -> EffectProbe {
        var region: ScreenRect?
        if !points.isEmpty {
            let xs = points.map(\.x), ys = points.map(\.y)
            region = ScreenRect(x: xs.min()! - 80, y: ys.min()! - 80, width: xs.max()! - xs.min()! + 160, height: ys.max()! - ys.min()! + 160)
        }
        let probe = EffectProbe(pid: pid, window: window, region: region)
        let stream = AXEventCenter.shared.stream(pid: pid)
        probe.listener = Task {
            for await e in stream where Self.meaningful.contains(e.kind) {
                probe.lock.withLock { probe.events += 1 }
            }
        }
        if let window, let pulse = await WindowPulses.shared.pulse(pid: pid, window: window) {
            probe.pulse = pulse
            probe.mark = pulse.mark()
        } else {
            probe.baseline = (try? await thumbnail(pid: pid, window: window, region: region)) ?? []
        }
        return probe
    }

    func observed(withinMs timeout: Int) async -> Bool {
        defer { listener?.cancel() }
        let deadline = Date().addingTimeInterval(Double(timeout) / 1000)
        if let pulse, let mark {
            // The next changed frame answers; notifications are looked at between short waits for it.
            while true {
                if lock.withLock({ events > 0 }) { return true }
                let left = Int(deadline.timeIntervalSinceNow * 1000)
                if left <= 0 { return false }
                if await pulse.changed(since: mark, in: region, withinMs: min(left, 20)) { return true }
            }
        }
        while Date() < deadline {
            if lock.withLock({ events > 0 }) { return true }
            try? await Task.sleep(nanoseconds: 60_000_000)
            if lock.withLock({ events > 0 }) { return true }
            if let now = try? await Self.thumbnail(pid: pid, window: window, region: region) {
                if Self.debug {
                    let d = zip(baseline, now).map { abs($0 - $1) }.max() ?? -1
                    Diagnostics.write("probe: cells \(baseline.count)/\(now.count) max diff \(d) events \(lock.withLock { events })\n")
                }
                if Self.differs(baseline, now) { return true }
            }
        }
        return lock.withLock { events > 0 }
    }

    func cancel() { listener?.cancel() }

    private static let debug = ProcessInfo.processInfo.environment["RCU_DEBUG_PROBE"] == "1"

    private static func differs(_ a: [Float], _ b: [Float]) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return false }
        for i in a.indices where abs(a[i] - b[i]) > 1.0 { return true }
        return false
    }

    /// 32×32 grid of mean luma over `region` of the app's main window (default: below the title bar).
    private static func thumbnail(pid: pid_t, window: CGWindowID?, region: ScreenRect?) async throws -> [Float] {
        let image = try await bounded(ms: 1500, "the window capture") { try await Capture.window(pid: pid, windowId: window, maxWidth: region == nil ? 512 : nil) }
        let s = image.scale
        let area = region ?? ScreenRect(x: image.origin.x, y: image.origin.y + 30, width: Double(image.width) / s, height: Double(image.height) / s - 30)
        let x0 = max(0, Int((area.x - image.origin.x) * s)), y0 = max(0, Int((area.y - image.origin.y) * s))
        let x1 = min(image.width, Int((area.x + area.width - image.origin.x) * s)), y1 = min(image.height, Int((area.y + area.height - image.origin.y) * s))
        guard x1 - x0 >= 4, y1 - y0 >= 4 else { return [] }
        let grid = 32
        let step = max(1, min(x1 - x0, y1 - y0) / 256)
        var sums = [Float](repeating: 0, count: grid * grid), counts = [Float](repeating: 0, count: grid * grid)
        image.pixels.withUnsafeBufferPointer { px in
            for y in Swift.stride(from: y0, to: y1, by: step) {
                let gy = min(grid - 1, (y - y0) * grid / (y1 - y0))
                for x in Swift.stride(from: x0, to: x1, by: step) {
                    let i = (y * image.width + x) * 4
                    let l = 0.299 * Float(px[i]) + 0.587 * Float(px[i + 1]) + 0.114 * Float(px[i + 2])
                    let g = gy * grid + min(grid - 1, (x - x0) * grid / (x1 - x0))
                    sums[g] += l
                    counts[g] += 1
                }
            }
        }
        return zip(sums, counts).map { $1 > 0 ? $0 / $1 : 0 }
    }
}
