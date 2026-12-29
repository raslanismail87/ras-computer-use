import Foundation
import RCUCore
import Testing
@testable import RCUServer

private actor Fixture: DesktopIO {
    var count = 0
    var observed = [Turn]()
    var dispatched = [Action]()
    var budget: Double?
    private var life: OperationSignal?
    private var onWait: (@Sendable () async -> Void)?
    var started: Bool { count > 0 }
    func interceptWait(_ hook: @escaping @Sendable () async -> Void) { onWait = hook }
    func begin(_ name: String?, stop: OperationSignal) { count += 1; life = stop }
    func interrupt(_ reason: InputInterruption) { life?.revoke("fixture interrupted", interruption: reason) }
    func inspect(_ turn: Turn) async -> Observation {
        observed.append(turn)
        budget = OperationContext.current?.deadlineUptime.map { $0 - ProcessInfo.processInfo.systemUptime }
        if turn.wait != nil, let hook = onWait {
            onWait = nil
            await hook()
        }
        return Observation("Fixture", image: Data([65]), view: LiveView(bounds: .init(x: 0, y: 0, width: 92, height: 85), width: 92, height: 85))
    }
    func admit(_ actions: [Action]) {}
    func perform(_ action: Action, next: Action?, allow: Set<RiskClass>) -> String {
        dispatched.append(action)
        return "delivered"
    }
    func end() { life = nil }
}

private final class Responses: @unchecked Sendable {
    private let lock = NSLock()
    private var values = [JSONValue]()
    func append(_ item: JSONValue) { lock.withLock { values.append(item) } }
    var last: JSONValue? { lock.withLock { values.last } }
}

@Suite struct ProtocolTests {
    @Test(arguments: [InputInterruption.externalInput, .monitorLost])
    func hostCanReobserveAfterAnInterruptedTurn(reason: InputInterruption) async throws {
        let fixture = Fixture(), replies = Responses()
        let server = MCPServer(driver: fixture, policy: [:], session: true, lease: DesktopLease(), write: replies.append)
        await server.handle(Data("{}".utf8))
        let old = try #require(replies.last?["text"]?.string?.split(separator: " ").dropFirst().first)
        await fixture.interceptWait { await fixture.interrupt(reason) }
        await server.handle(Data(#"{"frame":"\#(old)","actions":[{"click":[8,11]}],"wait_for":"menu"}"#.utf8))
        #expect(replies.last?["stopped"] == true)
        #expect(replies.last?["interruption"]?.string == reason.rawValue)
        #expect(replies.last?["text"]?.string?.contains("1/1") == true)
        #expect(replies.last?["jpeg"] == nil)
        await server.handle(Data(#"{"frame":"\#(old)","actions":[{"click":[8,11]}]}"#.utf8))
        #expect(replies.last?["stopped"] == true)
        #expect(replies.last?["interruption"] == nil)
        await server.handle(Data(#"{"app":"Fixture"}"#.utf8))
        let fresh = try #require(replies.last?["text"]?.string?.split(separator: " ").dropFirst().first)
        #expect(fresh != old)
        #expect(replies.last?["interruption"] == nil)
        #expect(replies.last?["stopped"] == false)
        #expect(await fixture.dispatched.count == 1)
        await server.handle(Data(#"{"frame":"\#(fresh)","actions":[{"move":[12,20]}]}"#.utf8))
        #expect(replies.last?["stopped"] == false)
        #expect(await fixture.dispatched == [.click(.point(.init(x: 8, y: 11)), .left, 1, []), .move(.point(.init(x: 12, y: 20)))])
        await server.shutdown()
    }

    @Test func mcpReportsExternalInputBetweenFramesAndAcceptsFreshObservation() async throws {
        let fixture = Fixture()
        let (responses, sink) = AsyncStream<JSONValue>.makeStream()
        defer { sink.finish() }
        let server = MCPServer(driver: fixture, policy: [:], lease: DesktopLease()) { sink.yield($0) }
        func call(_ id: Int, _ args: JSONValue) async throws -> JSONValue {
            let request: JSONValue = ["jsonrpc":"2.0", "id":.number(Double(id)), "method":"tools/call",
                                      "params":["name":"use","arguments":args]]
            await server.handle(try JSONEncoder().encode(request))
            let reply = await Deadline.race(ms: 2000, { await responses.first { _ in true } }, fallback: { nil })
            return try #require(reply?["result"])
        }
        let initial = try await call(1, [:])
        let text = try #require(initial["content"]?.array?.first?["text"]?.string)
        let frame = try #require(text.split(separator: " ").dropFirst().first)
        await fixture.interrupt(.externalInput)
        let stopped = try await call(2, ["frame":.string(String(frame)), "actions":[["click":[8,11]]]])
        #expect(stopped["isError"] == true)
        #expect(stopped["structuredContent"]?["interruption"] == "external_input")
        #expect(await fixture.dispatched.isEmpty)
        let fresh = try await call(3, [:])
        #expect(fresh["isError"] == false)
        #expect(fresh["structuredContent"] == nil)
        #expect(await fixture.count == 2)
        #expect(await fixture.dispatched.isEmpty)
        await server.shutdown()
    }

    @Test func oneToolWithoutLaunchingAnApp() async throws {
        let fixture = Fixture(), replies = Responses()
        let server = MCPServer(driver: fixture, policy: [:], lease: DesktopLease(), write: replies.append)
        await server.handle(Data(#"{"jsonrpc":"2.0","method":"tools/list","id":9}"#.utf8))
        let tools = try #require(replies.last?["result"]?["tools"]?.array)
        #expect(tools.count == 1 && tools[0]["name"] == "use")
        let fields = try #require(tools.first?["inputSchema"]?["properties"])
        let conditions = try #require(fields["wait_for"]?["enum"]?.array)
        #expect(Set(conditions.compactMap(\.string)) == ["dialog", "menu", "window", "text_focus", "region_change"])
        #expect(fields["timeout_ms"]?["minimum"] == 1)
        #expect(fields["timeout_ms"]?["maximum"] == 5000)
        #expect(fields["keep_zoom"]?["type"] == "boolean")
        #expect(await !fixture.started)
    }

    @Test func sessionRepliesBeforeEOFAndConsumesFrames() async throws {
        let fixture = Fixture(), replies = Responses()
        let server = MCPServer(driver: fixture, policy: [:], session: true, lease: DesktopLease(), write: replies.append)
        await server.handle(Data("{}".utf8))
        #expect(replies.last?["jpeg"] == "QQ==")
        let tokens = try #require(replies.last?["text"]?.string?.split(separator: " "))
        let action = Data(#"{"frame":"\#(tokens[1])","actions":[{"click":[8,11]}]}"#.utf8)
        await server.handle(action)
        #expect(replies.last?["stopped"] == false)
        let oldTurn = try #require(await fixture.observed.last)
        #expect(oldTurn.wait == nil && !oldTurn.keepZoom)
        await server.handle(action)
        #expect(replies.last?["stopped"] == true)
        #expect(await fixture.dispatched.count == 1)
        await server.shutdown()
    }

    @Test func invalidWaitDoesNotConsumeTheFrameOrSendItsAction() async throws {
        let fixture = Fixture(), replies = Responses()
        let server = MCPServer(driver: fixture, policy: [:], session: true, lease: DesktopLease(), write: replies.append)
        await server.handle(Data("{}".utf8))
        let tokens = try #require(replies.last?["text"]?.string?.split(separator: " "))
        let frame = tokens[1]
        await server.handle(Data(#"{"frame":"\#(frame)","actions":[{"click":[8,11]}],"wait_for":"dialog","timeout_ms":5001}"#.utf8))
        #expect(replies.last?["stopped"] == true)
        #expect(await fixture.dispatched.isEmpty)
        #expect(await fixture.observed.count == 1)
        await server.handle(Data(#"{"frame":"\#(frame)","actions":[{"click":[8,11]}],"wait_for":"dialog","timeout_ms":5000,"keep_zoom":true}"#.utf8))
        #expect(replies.last?["stopped"] == false)
        #expect(replies.last?["jpeg"] == "QQ==")
        #expect(await fixture.dispatched.count == 1)
        let turn = try #require(await fixture.observed.last)
        #expect(turn.wait == ObservationWait(.dialog, timeoutMs: 5000))
        #expect(turn.keepZoom)
        let remaining = try #require(await fixture.budget)
        #expect(remaining > 0 && remaining <= 20)
        await server.shutdown()
    }

    @Test func hostCancellationRevokesAnInFlightWait() async throws {
        let fixture = Fixture(), replies = Responses(), lease = DesktopLease()
        let (events, signal) = AsyncStream<String>.makeStream()
        defer { signal.finish() }
        let server = MCPServer(driver: fixture, policy: [:], lease: lease) { reply in
            replies.append(reply)
            signal.yield("reply")
        }
        func nextEvent() async -> String? {
            await Deadline.race(ms: 2000, { await events.first { _ in true } }, fallback: { nil })
        }
        await server.handle(Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"use"}}"#.utf8))
        try #require(await nextEvent() == "reply")
        let content = try #require(replies.last?["result"]?["content"]?.array)
        let tokens = try #require(content.first?["text"]?.string?.split(separator: " "))
        await fixture.interceptWait {
            await server.handle(Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":2}}"#.utf8))
            #expect(OperationContext.current?.signal.isRevoked == true)
            #expect(Task.isCancelled)
            signal.yield("cancelled")
        }
        let request = #"""
        {"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"use",
          "arguments":{"frame":"\#(tokens[1])","wait_for":"dialog","actions":[{"click":[8,11]}]}}}
        """#
        await server.handle(Data(request.utf8))
        #expect(await nextEvent() == "cancelled")
        await server.shutdown()
        #expect(replies.last?["id"] == 1)
        #expect(await fixture.dispatched.count == 1)
        #expect(await lease.currentHolder == nil)
    }

    @Test func waitsOnRefreshNeedNoInputAndZoomRetentionIsOptIn() throws {
        for condition in WaitCondition.allCases where condition != .regionChange {
            let refresh = try LiveTool.parse(["frame":"f", "wait_for":.string(condition.rawValue)])
            #expect(refresh.actions.isEmpty)
            #expect(refresh.wait == ObservationWait(condition, timeoutMs: 1600))
            #expect(!refresh.keepZoom)
        }
        let minimum = try LiveTool.parse(["frame":"f", "wait_for":"window", "timeout_ms":1, "keep_zoom":true])
        #expect(minimum.wait == ObservationWait(.window, timeoutMs: 1))
        #expect(minimum.keepZoom)
        let search = try LiveTool.parse(["frame":"f", "find":"Export", "keep_zoom":true])
        #expect(search.find == "Export" && search.keepZoom && search.wait == nil)
    }

    @Test func rejectsInvalidConditionsTimeoutsAndZoomCombinations() {
        let invalid: [[String: JSONValue]] = [
            ["wait_for":"dialog"], ["app":"A","wait_for":"menu"], ["frame":"f","wait_for":"ready"],
            ["frame":"f","wait_for":.null], ["frame":"f","wait_for":true], ["frame":"f","timeout_ms":10],
            ["frame":"f","wait_for":"menu","timeout_ms":0], ["frame":"f","wait_for":"dialog","timeout_ms":5001],
            ["frame":"f","wait_for":"window","timeout_ms":.number(1.5)], ["frame":"f","wait_for":"window","timeout_ms":"5"],
            ["frame":"f","wait_for":"dialog","find":"q"], ["frame":"f","wait_for":"dialog","zoom":[0,1]],
            ["frame":"f","wait_for":"window","window":3], ["frame":"f","wait_for":"menu","menu":2],
            ["keep_zoom":true], ["frame":"f","keep_zoom":1], ["frame":"f","keep_zoom":"true"],
            ["frame":"f","keep_zoom":true,"zoom":[5,8]], ["frame":"f","keep_zoom":true,"window":2],
            ["frame":"f","keep_zoom":true,"menu":1]
        ]
        for request in invalid {
            #expect(throws: DesktopError.self) { try LiveTool.parse(request) }
        }
    }

    @Test func restrictedPoliciesDoNotTouchTheDesktop() async {
        for policy in [["RCU_PRIVACY_CEILING": "structural"], ["RCU_PRIVACY_CEILING":"unknown"], ["RCU_ATTENTION":"background"]] {
            let fixture = Fixture(), replies = Responses()
            let server = MCPServer(driver: fixture, policy: policy, session: true, lease: DesktopLease(), write: replies.append)
            await server.handle(Data("{}".utf8))
            #expect(replies.last?["stopped"] == true && replies.last?["jpeg"] == nil)
            #expect(await !fixture.started)
        }
    }

    @Test func rejectsInvalidAndAmbiguousActions() throws {
        let actions: [JSONValue] = [
            ["click": [0,1], "key": "return"], ["scroll": [0,1]], ["drag": [[1,1]]],
            ["drag": [[1,1],[2,2]], "duration_ms": 12], ["type": "x\ty"], ["key": "cmd++a"],
            ["key":"command+cmd+s"], ["click": [1,2], "count": -1], ["move":[1,2,3]], ["choose":0],
            ["fill":"@1"], ["click":"OK","modifiers":["shift","shift"]]
        ]
        for action in actions {
            #expect(throws: DesktopError.self) { try LiveTool.parse(["frame":"f","actions":[action]]) }
        }
        let mixed: [[String: JSONValue]] = [
            ["app":"A","frame":"f"], ["actions":[["type":"abc"]]], ["frame":"f","menu":1,"zoom":[4,5]],
            ["app":"A","find":"q"], ["frame":"f","allow":["all"]], ["frame":"f","program":"tap"]
        ]
        for args in mixed { #expect(throws: DesktopError.self) { try LiveTool.parse(args) } }
    }
}

@Suite struct AdaptiveProtocolTests {
    @Test func parsesTrackingAndRegionWait() throws {
        let search: JSONValue = ["text":"Folder", "within":[10,20,60,55]]
        let values: [JSONValue] = [
            ["drag":["@1","@2"]],
            ["drag":[[1,2],[34,56]], "track_visual":true],
            ["move":[40,60], "via":[30,45]],
            ["drag":["@1",[48,65]], "drop_on":search]
        ]
        let turn = try LiveTool.parse(["frame":"f","actions":.array(values)])
        #expect(turn.actions[0] == .drag([.name("@1"),.name("@2")],.left,[],nil))
        #expect(turn.actions[1] == .drag([.point(.init(x: 1,y: 2)),.point(.init(x: 34,y: 56))],.left,[],nil,tracking: .visual))
        #expect(turn.actions[2] == .move(.point(.init(x: 40,y: 60)),via: .init(x: 30,y: 45)))
        #expect(turn.actions[3].search?.text == "Folder")
        let scroll = try LiveTool.parse(["frame":"f","actions":[["scroll":[30,40],"dx":-340,"until_visible":search]]])
        #expect(scroll.actions[0].search == turn.actions[3].search)
        let wait = try LiveTool.parse(["frame":"f","wait_for":"region_change","region":[1,2,60,61]])
        #expect(wait.wait == .init(.regionChange, region: .init(x: 1, y: 2, width: 60, height: 61)))
    }

    @Test func noAmbiguousGestureForms() {
        let path: JSONValue = [[1,2],[30,40]]
        let query: JSONValue = ["text":"Folder","within":[0,0,40,50]]
        let invalid: [JSONValue] = [
            ["drag":path,"track_visual":1],["drag":[[1,2],"@2"],"track_visual":true],
            ["drag":path,"track_visual":true,"drop_on":query],["drag":path,"drop_on":["text":" ", "within":[1,2,3,4]]],
            ["drag":path,"drop_on":["text":"@5","within":[0,0,100,100]]],
            ["drag":path,"drop_on":["text":"Label","within":[10,10,20,30]]],
            ["scroll":[2,1],"dx":1,"until_visible":["text":"x","within":[1,0,0,2]]],
            ["move":[2,4],"via":[1,2,3]], ["move":[1,2],"via":"A"]
        ]
        for item in invalid {
            #expect(throws: DesktopError.self) { try LiveTool.parse(["frame":"f","actions":[item]]) }
        }
        let requests: [[String:JSONValue]] = [
            ["frame":"f","region":[0,0,1,1]],["frame":"f","region":[0,0,1,1],"wait_for":"menu"],
            ["frame":"f","wait_for":"region_change"],
            ["frame":"f","actions":[["scroll":[3,4],"dy":40,"until_visible":query],["click":[4,5]]]]
        ]
        for args in requests { #expect(throws: DesktopError.self) { try LiveTool.parse(args) } }
    }

    @Test func rejectOutOfBoundsBeforeBatch() async throws {
        let fixture = Fixture(), replies = Responses()
        let server = MCPServer(driver: fixture, policy: [:], session: true, lease: DesktopLease(), write: replies.append)
        await server.handle(Data("{}".utf8))
        let tokens = try #require(replies.last?["text"]?.string?.split(separator:" "))
        let invalid = [
            #""actions":[{"click":[8,8]},{"move":[2,2],"via":[92,8]}]"#,
            #""actions":[{"scroll":[2,2],"dy":42,"until_visible":{"text":"A","within":[3,3,10,10]}}]"#,
            #""actions":[{"click":[1,1]}],"wait_for":"region_change","region":[0,0,93,85]"#
        ]
        for fields in invalid {
            await server.handle(Data(#"{"frame":"\#(tokens[1])",\#(fields)}"#.utf8))
            #expect(replies.last?["stopped"] == true)
        }
        #expect(await fixture.dispatched.isEmpty)
        await server.shutdown()
    }
}
