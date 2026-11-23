import Foundation
import Synchronization
import Testing
@testable import RCUModels
@testable import RCUCore

final class RecordingJudge: Judge, Sendable {
    let asked = Mutex<[(state: [JudgeItem], questions: [Question])]>([])
    let answers: [String: Answer]

    init(_ answers: [String: Answer]) { self.answers = answers }

    func decide(state: [JudgeItem], questions: [Question], sessionId: String) async throws -> Verdict {
        asked.withLock { $0.append((state, questions)) }
        return Verdict(answers: answers, usage: ModelUsage(model: "judge", latencyMs: 1))
    }
}

/// A desktop that can only be looked at: it counts what is captured and encoded, and refuses everything else.
final class CaptureOnlyDesktop: DesktopIO, Sendable {
    let app = AppRef(name: "Editor", bundleId: "com.example.editor", pid: 4242)
    let captures = Mutex<[CaptureTarget]>([])
    let encodings = Mutex<[Int]>([])

    func capture(_ target: CaptureTarget) async throws -> CapturedImage {
        let count = captures.withLock { $0.append(target); return $0.count }
        // Every capture differs, so a second one could not pass for the first.
        return CapturedImage(width: 1, height: 1, pixels: [UInt8(count), 0, 0, 255], origin: ScreenPoint(x: 0, y: 0), scale: 1)
    }

    func encodeJPEG(_ image: CapturedImage, maxSide: Int, quality: Double) throws -> Data {
        encodings.withLock { $0.append(maxSide) }
        return Data([0xFF, 0xD8] + image.pixels)
    }

    func frontmostApp() async -> AppRef? { app }
    func resolveApp(_ query: String?) async throws -> AppRef { app }
    func launch(_ query: String) async throws -> AppRef { throw DesktopError.unsupported("launch") }
    func activate(_ app: AppRef) async throws { throw DesktopError.unsupported("activate") }
    func snapshot(_ app: AppRef, options: SnapshotOptions) async throws -> Snapshot { throw DesktopError.unsupported("snapshot") }
    func menuIndex(_ app: AppRef) async throws -> [MenuCommand] { [] }
    func ocr(_ region: ScreenRect, in app: AppRef?) async throws -> [TextBox] { [] }
    func events(for app: AppRef) async -> AsyncStream<UIEvent> { AsyncStream { $0.finish() } }
    func watchRegion(_ rect: ScreenRect) async throws -> any RegionWatch { throw DesktopError.unsupported("watchRegion") }
    func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference) async throws -> ActionOutcome {
        throw DesktopError.refused("this desktop takes no input")
    }
    func fileExists(_ path: String) -> Bool { false }
}

@Test(.enabled(if: !DecisionScreenChecker.remoteImagesDisabled))
func severalCheckQuestionsShareOneCaptureAndOneRequest() async throws {
    let judge = RecordingJudge(["q1": .yesNo(0.9), "q2": .yesNo(0.2), "q3": .yesNo(0.6)])
    let desktop = CaptureOnlyDesktop()
    let checker = DecisionScreenChecker(desktop: desktop, judge: judge, sessionId: "s")
    let questions = ["Is the title bold?", "Is the sidebar hidden?", "Is a chart shown?"]
    let r = try await checker.check(questions, app: desktop.app, detail: false)
    #expect(r.pYes == [0.9, 0.2, 0.6], "answers come back in question order")
    #expect(desktop.captures.withLock { $0 } == [.window(desktop.app, windowId: nil)], "one capture of the app's window for all three")
    #expect(desktop.encodings.withLock { $0 } == [1024])
    let asked = judge.asked.withLock { $0 }
    #expect(asked.count == 1 && asked[0].questions.map(\.instructions) == questions, "one request carries every question")
    #expect(asked[0].state.count == 2, "and the one image")

    // A single question takes the same path, in detail when asked for it.
    let one = try await checker.check(questions[0], app: desktop.app, detail: true)
    #expect(one.pYes == 0.9)
    #expect(desktop.captures.withLock { $0.count } == 2 && desktop.encodings.withLock { $0 } == [1024, 1600])
    #expect(judge.asked.withLock { $0.count } == 2)

    // An answer the judge left out is an error, never a guess; and nothing is captured for no question.
    let partial = DecisionScreenChecker(desktop: desktop, judge: RecordingJudge(["q1": .yesNo(0.9)]), sessionId: "s")
    await #expect(throws: ModelError.self) { try await partial.check(questions, app: desktop.app, detail: false) }
    let before = desktop.captures.withLock { $0.count }
    await #expect(throws: ModelError.self) { try await checker.check([], app: desktop.app, detail: false) }
    #expect(desktop.captures.withLock { $0.count } == before)
}
