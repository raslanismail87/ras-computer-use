import Darwin
import Foundation
import RCUCore

package actor MCPServer {
    private static let info: JSONValue = ["name":"ras-computer-use","title":"Ras Computer Use","version":"1.0.0"]
    private static let modern = "2026-07-28"
    private static let versions = ["2025-11-25","2025-06-18","2025-03-26","2024-11-05"]
    private let desktop: DesktopLease
    private let engine: TaskEngine
    private let blocked: Bool
    private let write: @Sendable (JSONValue) -> Void
    private let session: Bool
    private var active: (id: JSONValue, op: OperationContext, task: Task<Void,Never>)?
    private var stopping = false
    private var cancelled = false

    package init(driver: any DesktopIO, policy: [String:String], session: Bool = false,
                 lease: DesktopLease = DesktopLease(systemLock: CrossProcessDesktopLock.shared),
                 write: @escaping @Sendable (JSONValue) -> Void) {
        engine = TaskEngine(desktop: driver)
        desktop = lease
        self.session = session
        self.write = write
        let privacy = policy["RCU_PRIVACY_CEILING"]?.lowercased().trimmingCharacters(in: .whitespaces) ?? "full"
        let attention = policy["RCU_ATTENTION"]?.lowercased().trimmingCharacters(in: .whitespaces) ?? "foreground"
        blocked = !["full","local_full","local-full","configured:full","local_only:full"].contains(privacy) ||
            !["foreground","fg","background_first","background-first","auto"].contains(attention)
    }

    private func result(_ id: JSONValue, _ value: JSONValue, modern: Bool = false) {
        if session { write(value); return }
        var body = value.object ?? [:]
        if modern {
            body["resultType"] = "complete"
            body["_meta"] = ["io.modelcontextprotocol/serverInfo": Self.info]
        }
        write(["jsonrpc":"2.0","id":id,"result":.object(body)])
    }

    private func error(_ id: JSONValue, _ code: Int, _ message: String) {
        if session { write(["error":.string(message)]); return }
        write(["jsonrpc":"2.0","id":id,"error":["code":.number(Double(code)),"message":.string(message)]])
    }

    package func handle(_ data: Data) async {
        guard !stopping else { return }
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            error(.null,-32700,"invalid JSON")
            return
        }
        if session {
            guard let arguments = message.object else { error(.null,-32602,"object required"); return }
            start(.null, arguments, modern:false)
            await active?.task.value
            return
        }
        let id = message["id"] ?? .null
        guard let method = message["method"]?.string else { error(id,-32600,"invalid request"); return }
        let params = message["params"] ?? [:]
        if id == .null {
            if method == "notifications/cancelled", let running = active, params["requestId"] == running.id {
                cancelled = true
                running.op.signal.revoke("cancelled by host")
                running.task.cancel()
            }
            return
        }
        let meta = params["_meta"]
        let version = meta?["io.modelcontextprotocol/protocolVersion"]?.string
        if let version, version != Self.modern { error(id,-32022,"unsupported protocol version"); return }
        let modern = version != nil
        if modern && meta?["io.modelcontextprotocol/clientCapabilities"]?.object == nil {
            error(id,-32602,"missing client capabilities")
            return
        }
        switch method {
        case "initialize":
            let requested = params["protocolVersion"]?.string ?? ""
            let agreed = Self.versions.contains(requested) ? requested : Self.versions[0]
            result(id, ["protocolVersion":.string(agreed),"serverInfo":Self.info,"capabilities":["tools":[:]],
                        "instructions":.string(LiveTool.instructions)])
        case "server/discover":
            guard modern else { error(id,-32602,"missing protocol version"); return }
            result(id, ["supportedVersions":[.string(Self.modern)],"capabilities":["tools":[:]],
                        "instructions":.string(LiveTool.instructions),"cacheScope":"public","ttlMs":3600000], modern:true)
        case "ping": result(id, [:],modern:modern)
        case "tools/list": result(id, ["tools":[LiveTool.definition]], modern:modern)
        case "tools/call":
            guard params["name"]?.string == "use", let args = (params["arguments"] ?? [:]).object else {
                error(id,-32602,"expected use with an object")
                return
            }
            start(id, args, modern:modern)
        default: error(id,-32601,"method not found")
        }
    }

    private func start(_ id: JSONValue, _ args: [String:JSONValue], modern: Bool) {
        guard active == nil else { error(id,-32001,"desktop busy, wait for the current turn"); return }
        guard !blocked else {
            send(id, "Policy prevents foreground input or image disclosure", failed:true, modern:modern)
            return
        }
        let request: Turn
        do { request = try LiveTool.parse(args) }
        catch { send(id, String(describing:error), failed:true, modern:modern); return }
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        let op = OperationContext(deadlineUptime: deadline)
        cancelled = false
        let task = Task { [desktop, engine] in
            let timer = DispatchWorkItem { op.signal.revoke("turn deadline") }
            DispatchQueue.global().asyncAfter(deadline: .now() + max(0, deadline - ProcessInfo.processInfo.systemUptime), execute: timer)
            defer { timer.cancel() }
            let answer: Reply
            do {
                answer = try await desktop.run(op) { try await engine.run(request) }
            } catch {
                answer = Reply(text: String(describing: error), image: nil, stopped: true)
            }
            if !stopping && !cancelled {
                send(id, answer.text, image: answer.image, failed: answer.stopped, modern: modern,
                     interruption: op.signal.interruption)
            }
            active = nil
        }
        active = (id, op, task)
    }

    private func send(_ id: JSONValue, _ text: String, image: Data? = nil, failed: Bool, modern: Bool,
                      interruption: InputInterruption? = nil) {
        if session {
            var value: [String:JSONValue] = ["text":.string(text),"stopped":.bool(failed)]
            if let image { value["jpeg"] = .string(image.base64EncodedString()) }
            if let interruption { value["interruption"] = .string(interruption.rawValue) }
            write(.object(value))
            return
        }
        var blocks: [JSONValue] = [["type":"text","text":.string(text)]]
        if let image { blocks.append(["type":"image","mimeType":"image/jpeg","data":.string(image.base64EncodedString())]) }
        var body: [String: JSONValue] = ["content":.array(blocks),"isError":.bool(failed)]
        if let interruption { body["structuredContent"] = ["interruption": .string(interruption.rawValue)] }
        result(id, .object(body), modern:modern)
    }

    package func shutdown() async {
        stopping = true
        if let running = active {
            running.op.signal.revoke("connection closed")
            running.task.cancel()
            await running.task.value
        }
        await engine.close()
    }
}
