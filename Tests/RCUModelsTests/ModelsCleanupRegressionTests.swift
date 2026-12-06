import Foundation
import Testing
@testable import RCUCore
@testable import RCUModels

@Suite struct ModelsCleanupRegressionTests {
    @Test func plannerPromptFeaturesActivateOnCompactObsV3Observations() {
        // Finder compact header
        let finderSnap = Snapshot(
            id: 1,
            app: AppRef(name: "Finder", bundleId: "com.apple.finder", pid: 100),
            windows: [WindowInfo(ref: "w1", title: "Desktop", role: "AXWindow", subrole: "AXStandardWindow", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), isMain: true, isFocused: true, windowId: 1)],
            elements: [],
            focusedRef: nil,
            truncated: false,
            durationMs: 1
        )
        let finderObs = ObservationRenderer.compact().render(finderSnap)
        let finderFeatures = PlannerPrompt.Features(PlanRequest(goal: "Open Downloads", observation: finderObs, sessionId: "test"))
        #expect(finderFeatures.finder == true)

        // Compact table + cell + text area + color well + sheet
        let app = AppRef(name: "Pages", bundleId: "com.apple.iWork.Pages", pid: 200)
        let win = WindowInfo(ref: "w1", title: "Report", role: "AXWindow", subrole: "AXStandardWindow", frame: ScreenRect(x: 0, y: 0, width: 900, height: 700), isMain: true, isFocused: true, windowId: 2)
        let snap = Snapshot(
            id: 2,
            app: app,
            windows: [win],
            elements: [
                UIElement(ref: "e1", role: "AXTable", title: "Summary", frame: ScreenRect(x: 10, y: 50, width: 400, height: 200), depth: 1, windowRef: "w1"),
                UIElement(ref: "e2", role: "AXRow", frame: ScreenRect(x: 10, y: 50, width: 400, height: 24), depth: 2, parentRef: "e1", windowRef: "w1"),
                UIElement(ref: "e3", role: "AXCell", value: "Q1", frame: ScreenRect(x: 10, y: 50, width: 120, height: 24), depth: 3, parentRef: "e2", windowRef: "w1"),
                UIElement(ref: "e4", role: "AXTextArea", value: "Notes", frame: ScreenRect(x: 10, y: 270, width: 400, height: 150), depth: 1, windowRef: "w1"),
                UIElement(ref: "e5", role: "AXColorWell", title: "Fill", frame: ScreenRect(x: 450, y: 50, width: 40, height: 24), depth: 1, windowRef: "w1"),
                UIElement(ref: "e6", role: "AXSheet", title: "Export", frame: ScreenRect(x: 100, y: 80, width: 500, height: 350), depth: 1, windowRef: "w1"),
            ],
            focusedRef: nil,
            truncated: false,
            durationMs: 1
        )
        let compact = ObservationRenderer.compact().render(snap)
        let features = PlannerPrompt.Features(PlanRequest(goal: "Check the layout", observation: compact, sessionId: "test"))
        #expect(features.table == true)
        #expect(features.cells == true)
        #expect(features.text == true)
        #expect(features.colour == true)
        #expect(features.files == true)
    }

    @Test func secretsInstallUserEnvIsAtomicAndPreservesExistingFileOnBadSource() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-secrets-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let env = ["XDG_CONFIG_HOME": dir.path]
        let goodSource = dir.appendingPathComponent("good.env")
        try "OPENROUTER_API_KEY=sk-test-valid-123456\n".write(to: goodSource, atomically: true, encoding: .utf8)

        let installedPath = try Secrets.installUserEnv(from: goodSource.path, environment: env, home: dir.path)
        let attrs = try FileManager.default.attributesOfItem(atPath: installedPath)
        let perms = (attrs[.posixPermissions] as? Int) ?? 0
        #expect((perms & 0o777) == 0o600)
        #expect(try String(contentsOfFile: installedPath, encoding: .utf8).contains("sk-test-valid-123456"))

        // Attempting to install from a file missing OPENROUTER_API_KEY must throw and leave existing .env intact.
        let badSource = dir.appendingPathComponent("bad.env")
        try "OTHER_VAR=nope\n".write(to: badSource, atomically: true, encoding: .utf8)
        #expect(throws: ModelSetupError.self) {
            _ = try Secrets.installUserEnv(from: badSource.path, environment: env, home: dir.path)
        }
        #expect(try String(contentsOfFile: installedPath, encoding: .utf8).contains("sk-test-valid-123456"))
    }

    @Test func telemetryCapsInMemoryRecordsToRingLimit() {
        let telemetry = Telemetry(logDirectory: nil)
        let total = Telemetry.maxInMemoryRecords + 75
        for i in 0..<total {
            telemetry.record(Telemetry.Record(
                ts: Date(),
                model: "test-model",
                purpose: "p\(i)",
                latencyMs: 1.0,
                inputTokens: 10,
                outputTokens: 5,
                cost: nil,
                outcome: "ok",
                status: 200,
                reusedConnection: true,
                attempt: 1
            ))
        }
        let snap = telemetry.snapshot()
        #expect(snap.count == Telemetry.maxInMemoryRecords)
        #expect(snap.first?.purpose == "p75")
        #expect(snap.last?.purpose == "p\(total - 1)")
    }
}
