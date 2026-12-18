import Foundation
import RCUCore
import Synchronization

public struct ActCapture: Sendable {
    public let baseline: VisualDiffBaseline?
    private let app: AppRef
    private let desktop: MacDesktop
    private let started: Double

    public init?(desktop: MacDesktop, request: GoalRequest, safety: SafetyGate, allowanceMs: Int) async throws {
        guard allowanceMs > 0, let target = try? await desktop.resolveApp(request.app),
              !safety.isDenied(target) else { return nil }
        self.desktop = desktop
        app = target
        started = UserPresence.now()
        do {
            baseline = try await desktop.captureDiffBaseline(app: target, windowId: nil, allowanceMs: allowanceMs)
        } catch let DesktopError.permissionMissing(detail) {
            throw DesktopError.permissionMissing(detail)
        } catch {
            baseline = nil
        }
    }

    static func cleanCrop(_ capture: VisualDiffBaseline, roi: ScreenRect, windowId: UInt32?, frame: ScreenRect?) throws -> CapturedImage {
        guard windowId == nil || (capture.windowId == windowId && capture.windowFrame == frame) else {
            throw DesktopError.destinationChanged("window changed")
        }
        return VisualDiffEngine.cropNormalized(capture.image, rect: roi)
    }

    public final class StrokeMeasurement: Sendable {
        private let points: [ScreenPoint]
        private let multiple: Bool
        private let stored = Mutex<StrokeResidual?>(nil)
        public var residual: StrokeResidual? { stored.withLock { $0 } }

        init(points: [ScreenPoint], multiple: Bool) {
            self.points = points
            self.multiple = multiple
        }

        func record(before: CapturedImage, after: CapturedImage) {
            guard residual == nil else { return }
            var value = StrokeResidualAnalyzer.analyze(before: before, after: after, intendedPoints: points)
            if multiple && value.changedPixels > 0 {
                value.status = .ambiguous
                value.confidence = 0
            }
            stored.withLock { if $0 == nil { $0 = value } }
        }
    }

    public func measurement(for result: GoalResult) -> StrokeMeasurement? {
        guard let baseline, result.executedDrawStrokeCount >= 1, let points = result.lastDrawIntendedPoints,
              result.lastDrawAppPid == app.pid, result.lastDrawWindowId == baseline.windowId else { return nil }
        return StrokeMeasurement(points: points, multiple: result.executedDrawStrokeCount > 1)
    }

    public func criticCapture(roi: ScreenRect, measurement: StrokeMeasurement? = nil) -> CriticCapture {
        let id = baseline?.windowId
        let frame = baseline?.windowFrame
        let before = baseline.map { VisualDiffEngine.cropNormalized($0.image, rect: roi) }
        return CriticCapture(app: app, windowId: id, windowFrame: frame, roi: roi, before: before, fresh: {
            let capture = try await desktop.captureDiffBaseline(app: app, windowId: id)
            let after = try Self.cleanCrop(capture, roi: roi, windowId: id, frame: frame)
            if let before { measurement?.record(before: before, after: after) }
            return after
        }, interrupted: {
            UserPresence.tapHardwarePointer(since: started) || UserPresence.foreignKeyPress(since: started)
                || UserPresence.secondsSinceUserInput() < UserPresence.now() - started
        })
    }
}
