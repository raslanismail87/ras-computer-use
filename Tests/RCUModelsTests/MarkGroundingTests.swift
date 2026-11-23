import Foundation
import Synchronization
import Testing
@testable import RCUModels
@testable import RCUCore

/// A judge that answers each question by name and can fail the questions it is told to.
final class ScriptedJudge: Judge, Sendable {
    let asked = Mutex<[[String]]>([])
    let answers: [String: Answer]
    let failing: Set<String>

    init(_ answers: [String: Answer], failing: Set<String> = []) {
        self.answers = answers
        self.failing = failing
    }

    var questionsAsked: [[String]] { asked.withLock { $0 } }

    func decide(state: [JudgeItem], questions: [Question], sessionId: String) async throws -> Verdict {
        let names = questions.map(\.name)
        asked.withLock { $0.append(names) }
        if names.contains(where: failing.contains) { throw ModelError.timeout("judge") }
        return Verdict(answers: answers, usage: ModelUsage(model: "judge", latencyMs: 1))
    }
}

@Suite struct MarkGroundingTests {
    /// A plain 400×300 point window at scale 1.
    let image = CapturedImage(width: 400, height: 300, pixels: [UInt8](repeating: 200, count: 400 * 300 * 4),
                              origin: ScreenPoint(x: 0, y: 0), scale: 1)
    let toolbox = ScreenRect(x: 40, y: 40, width: 80, height: 80)
    let other = ScreenRect(x: 200, y: 40, width: 80, height: 22)

    func picks(_ mark: String, part: String) -> [String: Answer] {
        ["mark": .choice(mark, probabilities: [mark: 0.9], confidence: 0.9), "part": .choice(part, probabilities: [part: 0.9], confidence: 0.9)]
    }

    @Test func positionWordsInADescriptionAreLeftToTheJudgeNotAppliedAsAQuarter() async throws {
        let judge = ScriptedJudge(picks("1", part: "whole"))
        let g = try #require(try await MarkOverlay.ground("the brush tool at the bottom left of the window", image: image,
                                                          candidates: [toolbox, other], judge: judge, sessionId: "s"))
        #expect(g.rect == toolbox, "the judge said the whole box is the control")
        #expect(judge.questionsAsked == [["mark"], ["part"]], "the quarter question went to the judge")
    }

    @Test func choosingBetweenTiedCandidatesAsksOneQuestion() async throws {
        let judge = ScriptedJudge(picks("2", part: "1"))
        let grounder = MarkGrounder(desktop: FixedImageDesktop(image: image), judge: judge, sessionId: "s", remoteImages: true)
        let pick = try #require(try await grounder.choose("@AXButton \"Save\"", app: FixedImageDesktop.app, candidates: [toolbox, other]))
        #expect(pick.index == 1 && pick.probability == 0.9)
        #expect(judge.questionsAsked == [["mark"]], "a choice among whole candidates is not refined into quarters")
    }

    @Test func aRefinementThatFailsKeepsTheChosenBox() async throws {
        let judge = ScriptedJudge(picks("1", part: "2"), failing: ["part"])
        let g = try #require(try await MarkOverlay.ground("the brush tool", image: image, candidates: [toolbox, other], judge: judge, sessionId: "s"))
        #expect(g.rect == toolbox && g.probability == 0.9, "the choice that was answered stands")
        #expect(judge.questionsAsked == [["mark"], ["part"]])
    }

    @Test func groundingWithRemoteImagesDisabledSaysVisualGroundingIsUnavailable() async throws {
        let desktop = FixedImageDesktop(image: image)
        let judge = ScriptedJudge(picks("1", part: "whole"))
        let grounder = MarkGrounder(desktop: desktop, judge: judge, sessionId: "s", remoteImages: false)
        func unavailable(_ work: () async throws -> Void) async {
            do {
                try await work()
                Issue.record("expected the grounder to refuse")
            } catch ModelError.unavailable(let why) {
                #expect(why.contains("RCU_NO_REMOTE_IMAGES"))
            } catch {
                Issue.record("unexpected error \(error)")
            }
        }
        await unavailable { _ = try await grounder.ground("the brush tool", app: FixedImageDesktop.app, region: nil, hints: [], covered: []) }
        await unavailable { _ = try await grounder.choose("the brush tool", app: FixedImageDesktop.app, candidates: [toolbox, other]) }
        await unavailable { _ = try await grounder.confirm("the brush tool", app: FixedImageDesktop.app, rect: toolbox) }
        #expect(desktop.captures.withLock { $0 } == 0, "nothing was captured")
        #expect(judge.questionsAsked.isEmpty)
        // The failure reads as a visual one to the engine, so a replan is told to plan without marks.
        #expect("\(ModelError.unavailable("visual grounding disabled by RCU_NO_REMOTE_IMAGES"))".contains("model unavailable:"))
    }
}

/// A desktop whose every window capture is the same image.
final class FixedImageDesktop: DesktopIO, Sendable {
    static let app = AppRef(name: "Editor", bundleId: "com.example.editor", pid: 4242)
    let image: CapturedImage
    let captures = Mutex(0)

    init(image: CapturedImage) { self.image = image }

    func capture(_ target: CaptureTarget) async throws -> CapturedImage {
        captures.withLock { $0 += 1 }
        return image
    }

    func encodeJPEG(_ image: CapturedImage, maxSide: Int, quality: Double) throws -> Data { Data([0xFF, 0xD8]) }
    func frontmostApp() async -> AppRef? { Self.app }
    func resolveApp(_ query: String?) async throws -> AppRef { Self.app }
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
