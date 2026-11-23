import Foundation
import RCUCore

/// Yes/no questions about an app's window, answered by the judge from a 1024 px capture (spike 1.4 default).
public final class DecisionScreenChecker: ScreenChecker, @unchecked Sendable {
    let desktop: DesktopIO
    let judge: Judge
    let sessionId: String
    public static let remoteImagesDisabled = ProcessInfo.processInfo.environment["RCU_NO_REMOTE_IMAGES"] == "1"

    public init(desktop: DesktopIO, judge: Judge, sessionId: String) {
        self.desktop = desktop
        self.judge = judge
        self.sessionId = sessionId
    }

    public func check(_ question: String, app: AppRef, detail: Bool) async throws -> (pYes: Double, usage: ModelUsage) {
        let r = try await check([question], app: app, detail: detail)
        return (r.pYes[0], r.usage)
    }

    /// Several yes/no questions about the same window: one capture and one request, the answers in question order.
    public func check(_ questions: [String], app: AppRef, detail: Bool) async throws -> (pYes: [Double], usage: ModelUsage) {
        if Self.remoteImagesDisabled { throw ModelError.unavailable("visual checks disabled by RCU_NO_REMOTE_IMAGES") }
        guard !questions.isEmpty else { throw ModelError.invalidResponse("no question to check") }
        let image = try await desktop.capture(.window(app, windowId: nil))
        let jpeg = try desktop.encodeJPEG(image, maxSide: detail ? 1600 : 1024, quality: detail ? 0.9 : 0.8)
        return try await Self.ask(questions, about: jpeg, of: app.name, judge: judge, sessionId: sessionId)
    }

    static func ask(_ questions: [String], about jpeg: Data, of appName: String, judge: Judge, sessionId: String) async throws -> (pYes: [Double], usage: ModelUsage) {
        let asked = questions.enumerated().map { Question.yesNo("q\($0.offset + 1)", $0.element) }
        let v = try await judge.decide(state: [.text("Screenshot of the \(appName) window."), .jpeg(jpeg)], questions: asked, sessionId: sessionId)
        let answers = try asked.map { q -> Double in
            guard case .yesNo(let p) = v.answers[q.name] else { throw ModelError.invalidResponse("no yes/no answer") }
            return p
        }
        return (answers, v.usage)
    }
}

/// Set-of-Mark grounding and ambiguity resolution over an app's window.
public final class MarkGrounder: VisualGrounder, @unchecked Sendable {
    let desktop: DesktopIO
    let judge: Judge
    let sessionId: String
    let remoteImages: Bool

    public init(desktop: DesktopIO, judge: Judge, sessionId: String, remoteImages: Bool = !DecisionScreenChecker.remoteImagesDisabled) {
        self.desktop = desktop
        self.judge = judge
        self.sessionId = sessionId
        self.remoteImages = remoteImages
    }

    public func ground(_ description: String, app: AppRef, region: ScreenRect?, hints: [ScreenRect], covered: [ScreenRect]) async throws -> (rect: ScreenRect, probability: Double, usage: ModelUsage)? {
        if !remoteImages { throw ModelError.unavailable("visual grounding disabled by RCU_NO_REMOTE_IMAGES") }
        let image = try await desktop.capture(.window(app, windowId: nil))
        let candidates = MarkOverlay.candidates(in: image, region: region, axFrames: hints, covered: covered)
        guard let g = try await MarkOverlay.ground(description, image: image, candidates: candidates, crop: region, judge: judge, sessionId: sessionId) else { return nil }
        return (g.rect, g.probability, g.usage)
    }

    /// Asks whether the control at `rect` (shown close up and in context) is the described one.
    public func confirm(_ description: String, app: AppRef, rect: ScreenRect) async throws -> (pYes: Double, usage: ModelUsage)? {
        if !remoteImages { throw ModelError.unavailable("visual grounding disabled by RCU_NO_REMOTE_IMAGES") }
        let image = try await desktop.capture(.window(app, windowId: nil))
        guard let context = MarkOverlay.render(image, marks: [rect], crop: rect.insetBy(-160), maxSide: 768),
              let tile = MarkOverlay.tile(image, rect) else { return nil }
        let v = try await judge.decide(state: [.text("A control marked with a red box, in context and close up."), .jpeg(context), .jpeg(tile)],
                                       questions: [.yesNo("is", "Is the marked control exactly: \(description)?")], sessionId: sessionId)
        guard case .yesNo(let p) = v.answers["is"] else { return nil }
        return (p, v.usage)
    }

    public func choose(_ description: String, app: AppRef, candidates: [ScreenRect]) async throws -> (index: Int, probability: Double, usage: ModelUsage)? {
        if !remoteImages { throw ModelError.unavailable("visual grounding disabled by RCU_NO_REMOTE_IMAGES") }
        let image = try await desktop.capture(.window(app, windowId: nil))
        let region = candidates.dropFirst().reduce(candidates.first ?? image.frame) { $0.union($1) }.insetBy(-60)
        // The candidates are whole controls: only which one is asked, never a part of it.
        guard let g = try await MarkOverlay.ground(description, image: image, candidates: candidates, crop: region, refine: false,
                                                   judge: judge, sessionId: sessionId) else { return nil }
        return (g.mark - 1, g.probability, g.usage)
    }
}
