import Foundation
import Testing
@testable import RCUModels
@testable import RCUCore

extension ClientTests {
    static let answered = #"{"answers":{"open":{"type":"noul","noul":0.9}},"usage":{}}"#
    static let tooManyImages = #"{"error":{"code":400,"message":"the provider accepts at most 4 images per request"}}"#
    static let noEndpoint = #"{"error":{"code":404,"message":"No endpoints found for nace-ai/drex-max."}}"#

    func models() throws -> [String] {
        try StubProtocol.lock.withLock { StubProtocol.requests }.map { try requestBody($0)["model"] as? String ?? "" }
    }

    func state(images: Int) -> [JudgeItem] {
        [.text("Screenshot.")] + Array(repeating: JudgeItem.jpeg(Data([0xFF, 0xD8])), count: images)
    }

    func ask(_ judge: DecisionJudge, images: Int) async throws -> Verdict {
        try await judge.decide(state: state(images: images), questions: [.yesNo("open", "A dialog is open.")], sessionId: "s")
    }

    @Test func aRequestThePrimaryTakesGoesToIt() async throws {
        StubProtocol.reset([.http(200, Self.answered)])
        let v = try await ask(DecisionJudge(client: client(), hedge: false, remoteImages: true), images: DecisionJudge.primaryMaxImages)
        #expect(v.answers["open"] == .yesNo(0.9))
        #expect(try models() == [DecisionJudge.primaryModel])
    }

    @Test func aRequestWithMoreImagesThanThePrimaryTakesGoesToTheFallbackAlone() async throws {
        StubProtocol.reset([.http(200, Self.answered)])
        _ = try await ask(DecisionJudge(client: client(), hedge: false, remoteImages: true), images: DecisionJudge.primaryMaxImages + 1)
        #expect(try models() == [DecisionJudge.fallbackModel])
    }

    @Test func aRefusedOrUnreadablePrimaryAnswerIsAskedOfTheFallback() async throws {
        StubProtocol.reset([.http(400, Self.tooManyImages), .http(200, Self.answered)])
        let judge = DecisionJudge(client: client(), hedge: false, remoteImages: true)
        let v = try await ask(judge, images: 1)
        #expect(v.answers["open"] == .yesNo(0.9) && v.usage.model == DecisionJudge.fallbackModel)
        StubProtocol.reset([.http(200, #"{"answers":{"open":{"type":"refusal"}}}"#), .http(200, Self.answered)])
        _ = try await ask(judge, images: 1)
        #expect(try models() == [DecisionJudge.primaryModel, DecisionJudge.fallbackModel])
    }

    @Test func aPrimaryWithoutAnEndpointIsLeftAloneWhileHeld() async throws {
        let judge = DecisionJudge(client: client(), hedge: false, remoteImages: true)
        StubProtocol.reset([.http(404, Self.noEndpoint), .http(200, Self.answered)])
        _ = try await ask(judge, images: 1)
        StubProtocol.reset([.http(200, Self.answered)])
        _ = try await ask(judge, images: 1)
        #expect(try models() == [DecisionJudge.fallbackModel], "the held primary is not asked")
    }

    @Test func aStalledPrimaryLeavesTheFallbackItsShareOfTheDeadline() async throws {
        StubProtocol.reset([.pending, .http(200, Self.answered)])
        let started = Date()
        let v = try await ask(DecisionJudge(client: client(), deadline: 2.2, hedge: false, remoteImages: true), images: 1)
        let elapsed = Date().timeIntervalSince(started)
        #expect(v.usage.model == DecisionJudge.fallbackModel)
        #expect(elapsed >= 1.1 && elapsed < 2.2, "\(elapsed) s")
        #expect(try models() == [DecisionJudge.primaryModel, DecisionJudge.fallbackModel])
    }

    @Test func aRefusedKeyIsNotTriedOnTheFallback() async throws {
        StubProtocol.reset([.http(401, #"{"error":{"code":401,"message":"User not found."}}"#), .http(200, Self.answered)])
        await #expect(throws: ModelError.self) { _ = try await ask(DecisionJudge(client: client(), hedge: false, remoteImages: true), images: 1) }
        #expect(StubProtocol.count == 1)
    }
}
