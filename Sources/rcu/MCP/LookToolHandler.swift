import Foundation
import RCUCore
import RCUMac
import RCUModels
import RCUServer

extension RCUBackend {
    static func clampNormalizedRect(_ r: ScreenRect) -> ScreenRect {
        SharedPictureCapture.clampNormalizedRect(r)
    }

    static func canvasExclusionFrames(in snap: Snapshot, focusedWindow: WindowInfo?) -> [ScreenRect] {
        SharedLookExecutor.canvasExclusionFrames(in: snap, focusedWindow: focusedWindow)
    }

    func look(_ a: [String: JSONValue]) async throws -> ToolResult {
        let options = SharedLookExecutor.Options(
            allowCompare: true,
            keyFiles: { Models.keyFiles() },
            disclosure: Models.currentCeiling.disclosure,
            answerQuery: { query, buildObservation in
                do {
                    let client = try Models.client()
                    Models.keepWarm()
                    let full = try await buildObservation()
                    let (answer, _) = try await ModelPlanner(client: client).answer(
                        question: query, observation: full, sessionId: client.sessionId
                    )
                    return answer
                } catch ModelError.keyMissing {
                    return nil
                }
            },
            captureRegionZoom: { app, windowId, normalizedRect, zoom, maxSide in
                try await desktop.captureRegionZoom(
                    app: app, windowId: windowId, normalizedRect: normalizedRect, zoom: zoom, maxSide: maxSide
                )
            },
            permissionMissing: { [self] detail, appQuery in
                await self.permissionMissingResult(detail: detail, appQuery: appQuery)
            }
        )
        return try await SharedLookExecutor.run(desktop: desktop, engine: engine, arguments: a, options: options)
    }
}
