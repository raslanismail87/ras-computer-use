import Foundation
import RCUCore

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

    public func criticCapture(roi: ScreenRect) -> CriticCapture {
        let id = baseline?.windowId
        let frame = baseline?.windowFrame
        let before = baseline.map { VisualDiffEngine.cropNormalized($0.image, rect: roi) }
        return CriticCapture(app: app, windowId: id, windowFrame: frame, roi: roi, before: before, fresh: {
            let capture = try await desktop.captureDiffBaseline(app: app, windowId: id)
            return try Self.cleanCrop(capture, roi: roi, windowId: id, frame: frame)
        }, interrupted: {
            UserPresence.tapHardwarePointer(since: started) || UserPresence.foreignKeyPress(since: started)
                || UserPresence.secondsSinceUserInput() < UserPresence.now() - started
        })
    }
}
