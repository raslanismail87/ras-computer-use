import Darwin
import Foundation
import Testing
@testable import RCUCore
@testable import RCUServer

@Suite struct HotReloadTests {
    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: T

        init(_ initial: T) { self.storage = initial }

        var value: T { lock.withLock { storage } }

        func mutate(_ body: (inout T) -> Void) {
            lock.withLock { body(&storage) }
        }
    }

    @Test func slotRotationNeverReturnsExcludedSlot() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-hotreload-slot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let source = dir.appendingPathComponent("source-rcu").path
        try Data("#!/bin/sh\necho v1\n".utf8).write(to: URL(fileURLWithPath: source))
        #expect(chmod(source, 0o755) == 0)

        let slot0 = try #require(PrivateCopy.acquireSlot(source: source, in: dir, slotCount: 3))
        #expect(slot0.index == 0)
        // Even if slot 0 is unlocked, excluding: 0 must rotate to a distinct slot for replayd isolation.
        close(slot0.lockFD)

        let rotated = try #require(PrivateCopy.acquireSlot(source: source, in: dir, slotCount: 3, excluding: 0))
        defer { close(rotated.lockFD) }
        #expect(rotated.index != 0)
        #expect(rotated.index == 1)
        #expect(rotated.binaryPath != slot0.binaryPath)
        #expect(!rotated.sourceStamp.isEmpty)

        // With only 1 slot in the pool, excluding that slot must return nil rather than reusing it.
        #expect(PrivateCopy.acquireSlot(source: source, in: dir, slotCount: 1, excluding: 0) == nil)
    }

    @Test func hotReloadKillSwitchDisablesDetectionAndWatcher() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-hotreload-kill-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let source = dir.appendingPathComponent("rcu").path
        try Data("#!/bin/sh\necho v1\n".utf8).write(to: URL(fileURLWithPath: source))
        #expect(chmod(source, 0o755) == 0)
        let baseline = try #require(PrivateCopy.stamp(forPath: source))

        #expect(PrivateCopy.isHotReloadEnabled(environment: [:]))
        #expect(PrivateCopy.isHotReloadEnabled(environment: [PrivateCopy.hotReloadVariable: "1"]))
        #expect(!PrivateCopy.isHotReloadEnabled(environment: [PrivateCopy.hotReloadVariable: "0"]))
        #expect(!PrivateCopy.sourceChanged(sourcePath: source, baselineStamp: baseline, environment: [:]))

        // Replace binary atomically -> stamp changes.
        let replacement = dir.appendingPathComponent("rcu.new").path
        try Data("#!/bin/sh\necho version-two-updated\n".utf8).write(to: URL(fileURLWithPath: replacement))
        #expect(chmod(replacement, 0o755) == 0)
        #expect(rename(replacement, source) == 0)

        #expect(PrivateCopy.sourceChanged(sourcePath: source, baselineStamp: baseline, environment: [:]))
        #expect(!PrivateCopy.sourceChanged(sourcePath: source, baselineStamp: baseline,
                                           environment: [PrivateCopy.hotReloadVariable: "0"]))

        let disabledEnv = [
            PrivateCopy.hotReloadVariable: "0",
            PrivateCopy.sourceVariable: source,
            PrivateCopy.sourceStampVariable: baseline,
        ]
        #expect(PrivateCopy.startSourceWatcher(environment: disabledEnv) {} == nil)
    }

    @Test func sourceWatcherFiresOnAtomicBinaryRename() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-hotreload-watch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let source = dir.appendingPathComponent("rcu").path
        try Data("#!/bin/sh\necho v1\n".utf8).write(to: URL(fileURLWithPath: source))
        #expect(chmod(source, 0o755) == 0)
        let baseline = try #require(PrivateCopy.stamp(forPath: source))

        let fired = Flag()
        let watcher = try #require(PrivateCopy.SourceWatcher(sourcePath: source, baselineStamp: baseline) {
            fired.set()
        })
        defer { watcher.stop() }
        #expect(!fired.isSet)

        let staged = dir.appendingPathComponent("rcu.new").path
        try Data("#!/bin/sh\necho v2-rebuilt-binary\n".utf8).write(to: URL(fileURLWithPath: staged))
        #expect(chmod(staged, 0o755) == 0)
        #expect(rename(staged, source) == 0)

        let deadline = Date().addingTimeInterval(2.0)
        while !fired.isSet && Date() < deadline {
            await pause(10)
        }
        #expect(fired.isSet)
    }

    @Test func stdioTransportPauseIfEmptyRespectsBufferedDataAndResumesCleanly() async throws {
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let transport = StdioTransport(input: inputPipe.fileHandleForReading, output: outputPipe.fileHandleForWriting)
        defer {
            transport.resume()
            try? inputPipe.fileHandleForWriting.close()
            try? outputPipe.fileHandleForReading.close()
        }

        let received = Box<[String]>([])
        let consumer = Task {
            for await line in transport.messages() {
                received.mutate { $0.append(String(decoding: line, as: UTF8.self)) }
            }
        }
        await pause(30)

        // Empty stdin -> pause succeeds cleanly.
        #expect(transport.pauseIfEmpty() == .paused)
        transport.resume()

        // Partial line sitting in userspace buffer -> pause must abort with .hasBufferedData.
        try inputPipe.fileHandleForWriting.write(contentsOf: Data(#"{"jsonrpc":"2.0""#.utf8))
        await pause(40)
        #expect(transport.pauseIfEmpty() == .hasBufferedData)

        // Complete the line and verify it arrives intact.
        try inputPipe.fileHandleForWriting.write(contentsOf: Data((#","id":1}"# + "\n").utf8))
        let firstDeadline = Date().addingTimeInterval(2.0)
        while received.value.count < 1 && Date() < firstDeadline {
            await pause(10)
        }
        #expect(received.value == [#"{"jsonrpc":"2.0","id":1}"#])

        // Empty again -> pause succeeds; pipelined bytes written while paused remain lossless after resume.
        #expect(transport.pauseIfEmpty() == .paused)
        try inputPipe.fileHandleForWriting.write(contentsOf: Data((#"{"jsonrpc":"2.0","id":2}"# + "\n").utf8))
        // Kernel pipe now has immediate bytes even while parked.
        #expect(transport.pauseIfEmpty() == .hasBufferedData)
        transport.resume()

        let secondDeadline = Date().addingTimeInterval(2.0)
        while received.value.count < 2 && Date() < secondDeadline {
            await pause(10)
        }
        #expect(received.value == [#"{"jsonrpc":"2.0","id":1}"#, #"{"jsonrpc":"2.0","id":2}"#])

        try inputPipe.fileHandleForWriting.close()
        await consumer.value
    }

    @Test func stdioTransportPauseIfEmptyBeforeStreamStartDetectsQueuedKernelBytes() async throws {
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let transport = StdioTransport(input: inputPipe.fileHandleForReading, output: outputPipe.fileHandleForWriting)
        defer {
            transport.resume()
            try? inputPipe.fileHandleForWriting.close()
            try? outputPipe.fileHandleForReading.close()
        }

        #expect(transport.pauseIfEmpty() == .paused)
        transport.resume()

        try inputPipe.fileHandleForWriting.write(contentsOf: Data((#"{"jsonrpc":"2.0","id":9}"# + "\n").utf8))
        #expect(transport.pauseIfEmpty() == .hasBufferedData)

        let received = Box<[String]>([])
        let consumer = Task {
            for await line in transport.messages() {
                received.mutate { $0.append(String(decoding: line, as: UTF8.self)) }
            }
        }
        let deadline = Date().addingTimeInterval(2.0)
        while received.value.count < 1 && Date() < deadline {
            await pause(10)
        }
        #expect(received.value == [#"{"jsonrpc":"2.0","id":9}"#])
        try inputPipe.fileHandleForWriting.close()
        await consumer.value
    }

    @Test func shownStatesAndRefTableCountersRoundTripNeverReusesEarlierIDs() throws {
        let app = AppRef(name: "SketchPad", bundleId: "com.example.sketch", pid: 4242, version: "1.0", toolkit: "appkit")
        let win1 = WindowInfo(ref: "w1", title: "Canvas", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600),
                              isMain: true, isFocused: true, windowId: 777)
        let win2 = WindowInfo(ref: "w2", title: "Inspector", role: "AXWindow", frame: ScreenRect(x: 820, y: 0, width: 240, height: 600),
                              isMain: false, isFocused: false, windowId: 888)
        let elements = [
            UIElement(ref: "e1", role: "AXButton", title: "Brush", frame: ScreenRect(x: 10, y: 10, width: 40, height: 30), windowRef: "w1"),
            UIElement(ref: "e5", role: "AXTextField", title: "Size", value: "12", frame: ScreenRect(x: 10, y: 50, width: 80, height: 24), windowRef: "w2"),
            UIElement(ref: "e12", role: "AXButton", title: "Export", frame: ScreenRect(x: 10, y: 90, width: 80, height: 30), windowRef: "w1"),
        ]
        let snap = Snapshot(id: 9, app: app, windows: [win1, win2], elements: elements, focusedRef: "e5", truncated: false, durationMs: 4.2)
        let mark = VisualMark(ref: "m1", windowId: 777, windowFrame: ScreenRect(x: 0, y: 0, width: 800, height: 600),
                              normalizedRect: ScreenRect(x: 0.1, y: 0.2, width: 0.05, height: 0.05), patchHash: [1, 2, 3, 4],
                              observedHostTime: 12345, observedEpoch: 2, ocrText: "Pen")
        let options = SnapshotOptions(allWindows: false, maxElements: 500, maxDepth: 12, walkAllWindows: true)

        let originalShown = TaskEngine.ShownStates()
        originalShown.recordShown(snap, refs: ["e1", "e5", "e12", "w1", "w2"], marks: [mark], options: options)

        // Simulate higher live RefTable watermarks (elements e13..e25 and window w3 were previously issued and dropped).
        let oldRefStore = TaskEngine.ShownStates.RefCounterStore()
        oldRefStore.record(pid: app.pid, lastElement: 25, lastWindow: 3, windowIds: [777: 1, 888: 2])

        let payload = originalShown.exportHandoff(refCounters: oldRefStore.snapshot(), toolCatalogHash: "deadbeef")
        let encoded = try JSONEncoder().encode(payload)

        // Transfer over an unlinked 0600 FD (exact hot-reload execv transport path).
        let fd = try #require(PrivateCopy.writeHandoffFD(encoded))
        let transferred = try #require(PrivateCopy.readAndCloseHandoffFD(fd))
        let decoded = try JSONDecoder().decode(TaskEngine.ShownStates.HandoffPayload.self, from: transferred)
        #expect(decoded.toolCatalogHash == "deadbeef")

        let restoredShown = TaskEngine.ShownStates()
        let restoredStore = TaskEngine.ShownStates.RefCounterStore()
        restoredShown.restoreHandoff(decoded, into: restoredStore)

        let restoredRecord = try #require(restoredShown.lastRecord(for: app.pid))
        #expect(restoredRecord.snapshot.app == app)
        #expect(restoredRecord.snapshot.elements.map(\.ref) == ["e1", "e5", "e12"])
        #expect(restoredRecord.refs.contains("e12"))
        #expect(restoredRecord.refs.contains("m1"))
        #expect(restoredRecord.marks["m1"] == mark)
        #expect(restoredRecord.options == options)

        let counters = restoredStore.counters(for: app.pid)
        #expect(counters.lastElement == 25)
        #expect(counters.lastWindow == 3)
        #expect(counters.nextElementId == 26)
        #expect(counters.nextWindowId == 4)

        // Reloaded allocations must continue strictly above all prior IDs and never reuse earlier numbers.
        #expect(restoredStore.allocateNextElement(for: app.pid) == "e26")
        #expect(restoredStore.allocateNextElement(for: app.pid) == "e27")
        #expect(restoredStore.allocateWindow(for: app.pid, windowId: 777) == "w1")
        #expect(restoredStore.allocateWindow(for: app.pid, windowId: 999) == "w4")

        // Even without explicit refCounters, exportHandoff derives safe lower bounds directly from ShownStates.
        let derivedPayload = originalShown.exportHandoff()
        let derivedStore = TaskEngine.ShownStates.RefCounterStore()
        TaskEngine.ShownStates().restoreHandoff(derivedPayload, into: derivedStore)
        #expect(derivedStore.allocateNextElement(for: app.pid) == "e13")
        #expect(derivedStore.allocateWindow(for: app.pid, windowId: 1001) == "w3")
    }

    @Test func toolCatalogHashDetectsChangesAndServerAdvertisesListChanged() async throws {
        let hashA = ToolCatalog.catalogHash()
        let hashB = ToolCatalog.catalogHash()
        #expect(hashA == hashB)
        #expect(hashA.count == 64)
        #expect(!ToolCatalog.hasChanged(since: nil))
        #expect(!ToolCatalog.hasChanged(since: hashA))

        var modified = ToolCatalog.all
        modified[0].description += " (updated)"
        let hashModified = ToolCatalog.catalogHash(for: modified)
        #expect(hashModified != hashA)
        #expect(ToolCatalog.hasChanged(since: hashA, current: modified))

        let (_, transport) = start()
        transport.receive(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#)
        let initResult = try #require(await transport.response(1)?["result"])
        #expect(initResult["capabilities"]?["tools"]?["listChanged"] == true)

        transport.receive(#"{"jsonrpc":"2.0","id":2,"method":"server/discover","params":{\#(ModernLifecycleTests.meta)}}"#)
        let discoverResult = try #require(await transport.response(2)?["result"])
        #expect(discoverResult["capabilities"]?["tools"]?["listChanged"] == true)

        MCPServer.sendToolsListChanged(over: transport)
        #expect(transport.all.contains { $0["method"] == "notifications/tools/list_changed" })
    }

    @Test func idleHookWaitsForInflightCallsUndeliveredJobsAndOperations() async throws {
        let idleTriggers = Box(0)
        let transport = MemoryTransport()
        let server = MCPServer(
            backend: OutcomeBackend(delayMs: 140),
            transport: transport,
            policy: HandOffPolicy(ceilingMs: 40),
            onIdle: {
                idleTriggers.mutate { $0 += 1 }
            }
        )
        let serverTask = Task { await server.run() }
        defer {
            transport.close()
            serverTask.cancel()
        }

        // Promote a slow call into a background job.
        let promoted = await call(transport, id: 1, #"{"goal":"fine"}"#)
        let id = try #require(jobId(promoted))

        // While the job is running, the server is not quiescent.
        #expect(await server.isQuiescent() == false)
        await server.checkIdleNow()
        #expect(idleTriggers.value == 0)

        // Wait until the job finishes on the backend, while still UNDELIVERED to the caller.
        await pause(220)
        #expect(await server.isQuiescent() == false)
        await server.checkIdleNow()
        #expect(idleTriggers.value == 0)

        // Once the caller collects the finished job result, the idle hook fires.
        let collected = await call(transport, id: 2, #"{"job_id":"\#(id)","wait_ms":3000}"#, tool: "job")
        #expect(collected != nil)
        let deadline = Date().addingTimeInterval(2.0)
        while idleTriggers.value == 0 && Date() < deadline {
            await pause(10)
        }
        #expect(idleTriggers.value >= 1)

        // An active OperationRegistry entry also blocks quiescence until it returns.
        let op = OperationContext()
        let quiescentDuringOp: Bool = await OperationRegistry.shared.track(op) {
            await server.isQuiescent()
        }
        #expect(quiescentDuringOp == false)
        #expect(await server.isQuiescent() == true)
    }
}
