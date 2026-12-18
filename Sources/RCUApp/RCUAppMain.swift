import AppKit
import Foundation
import RCUCore
import RCUMac
import RCUModels
import RCUServer

@main
@MainActor
final class RCUAppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let statusMenu = NSMenu()
    private let stateItem = NSMenuItem(title: "Status: Idle", action: nil, keyEquivalent: "")
    private let sessionsItem = NSMenuItem(title: "Sessions: 0 connected", action: nil, keyEquivalent: "")
    private let stopAllItem = NSMenuItem(title: "Stop All Operations", action: #selector(handleStopAll), keyEquivalent: "")
    private let cursorAutoItem = NSMenuItem(title: "Auto", action: #selector(setCursorAuto), keyEquivalent: "")
    private let cursorOnItem = NSMenuItem(title: "Always On", action: #selector(setCursorOn), keyEquivalent: "")
    private let cursorOffItem = NSMenuItem(title: "Off", action: #selector(setCursorOff), keyEquivalent: "")

    private var stage: StageController!
    private var hud: HUDController!
    private var interruptMonitor: InterruptMonitor!
    private var sessions: SessionManager!
    private var executor: KernelToolExecutor!
    private var xpcServer: KernelXPCServer!
    private let voiceGate = VoiceSessionGate()
    private let failureRecorder = FailureRecordingController()
    private var activeApp: String?

    static func main() {
        let app = NSApplication.shared
        let delegate = RCUAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let env = ProcessInfo.processInfo.environment
        var merged = Secrets.loadConfig(environment: env)
        for (k, v) in env { merged[k] = v }

        let privacyCeiling = PrivacyPolicy.fromEnvironment(merged)
        let attentionCeiling = AttentionPolicy.fromEnvironment(merged)
        StageHub.shared.setDisclosure(privacyCeiling.disclosure)

        sessions = SessionManager(registry: .shared, ceilingPrivacy: privacyCeiling, ceilingAttention: attentionCeiling)
        interruptMonitor = InterruptMonitor()
        interruptMonitor.onStop = { [weak self] reason in
            Task { @MainActor [weak self] in
                self?.sessions.stopAllSessions(reason: reason)
                self?.refreshMenu()
            }
        }

        stage = StageController(mode: StageMode.fromEnvironment(merged))
        stage.onStop = { [weak self] in
            Task { @MainActor [weak self] in
                self?.sessions.stopAllSessions(reason: "stopped from Control Pill")
                self?.refreshMenu()
            }
        }
        stage.onPause = nil
        stage.onModeChanged = { [weak self] _ in self?.refreshMenu() }
        stage.install()

        executor = KernelToolExecutor(
            sessions: sessions,
            interruptMonitor: interruptMonitor,
            privacyCeiling: privacyCeiling,
            onActivityChanged: { [weak self] appName in
                Task { @MainActor [weak self] in
                    self?.activeApp = appName
                    self?.refreshMenu()
                }
            }
        )

        xpcServer = KernelXPCServer(
            executor: executor,
            onSessionsChanged: { [weak self] in
                Task { @MainActor [weak self] in self?.refreshMenu() }
            }
        )
        xpcServer.start()

        hud = HUDController(mode: HUDMode.fromEnvironment(merged))
        hud.onStop = { [weak self] in
            guard let self else { return }
            self.voiceGate.teardown()
            self.failureRecorder.teardown()
            self.sessions.stopAllSessions(reason: "stopped from Command HUD")
            self.refreshMenu()
        }
        hud.onSubmit = { [weak self] goal, mode in
            guard let self else { return }
            let hudSession = self.sessions.session(clientId: "rcu-app-hud", sessionId: "main", label: "RCU HUD")
            self.refreshMenu()
            if mode == .coach {
                self.hud.setStatus("Coach mode is not yet wired in the HUD")
                return
            }
            let exec = self.executor!
            let hudRef = self.hud!
            let callId = "hud-\(UUID().uuidString.prefix(8).lowercased())"
            let op = OperationContext(id: callId, attention: AttentionGate(policy: hudSession.attention))
            if let denied = OperationRegistry.shared.reserve(op, scope: hudSession.scope, callId: callId) {
                self.hud.setStatus(denied)
                return
            }
            Task.detached(priority: .userInitiated) {
                defer { OperationRegistry.shared.release(id: op.id) }
                let result = await exec.call(session: hudSession, operation: op, tool: "do", arguments: ["goal": .string(goal)]) { msg in
                    Task { @MainActor in hudRef.setStatus(msg) }
                }
                let summary = result.content.compactMap { block -> String? in
                    if case .text(let t) = block { return t }
                    return nil
                }.first ?? (result.isError ? "failed" : "done")
                let firstLine = summary.split(whereSeparator: \.isNewline).first.map(String.init) ?? summary
                Task { @MainActor in hudRef.setStatus(firstLine) }
            }
        }
        hud.install()

        buildMenuBar()
        refreshMenu()
        let recordCfg = FailureRecordingConfig.fromEnvironment(merged)
        Diagnostics.write("RCU.app ready (pid \(getpid()), service \(RCUKernelConstants.machServiceName), privacy \(privacyCeiling.inference.rawValue)/\(privacyCeiling.disclosure.rawValue), cursor \(stage.mode.rawValue), hud \(hud.mode.rawValue), recordFailures \(recordCfg.enabled ? "opt-in" : "off"))\n")

        if CommandLine.arguments.contains("--demo") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.stage.runDemo()
            }
        }
        if CommandLine.arguments.contains("--hud") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.hud.show()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        hud?.uninstall()
        voiceGate.teardown()
        failureRecorder.teardown()
        xpcServer?.stop()
        interruptMonitor?.stopAll()
        sessions?.stopAllSessions(reason: "RCU.app quitting")
        stage?.uninstall()
        let sem = DispatchSemaphore(value: 0)
        let desktop = executor?.desktop
        Task.detached(priority: .userInitiated) {
            _ = await OperationRegistry.shared.stop(reason: "RCU.app quitting", timeoutMs: 1_500)
            await desktop?.settleAll()
            await desktop?.cleanupAssistiveClients()
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 2.0)
    }

    private func buildMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let btn = statusItem.button {
            let img = NSImage(systemSymbolName: "cursorarrow.motionlines", accessibilityDescription: "RCU")
            img?.isTemplate = true
            btn.image = img
            btn.toolTip = "RCU Desktop Kernel"
        }

        stateItem.isEnabled = false
        sessionsItem.isEnabled = false
        stopAllItem.target = self
        stopAllItem.isEnabled = false

        let hudItem = NSMenuItem(title: "Show Command HUD (⌥Space)", action: #selector(handleToggleHUD), keyEquivalent: "")
        hudItem.target = self

        let demoItem = NSMenuItem(title: "Demo Visible Cursor", action: #selector(handleDemo), keyEquivalent: "")
        demoItem.target = self

        let cursorMenu = NSMenu()
        for item in [cursorAutoItem, cursorOnItem, cursorOffItem] {
            item.target = self
            cursorMenu.addItem(item)
        }
        let cursorRoot = NSMenuItem(title: "Visible Cursor", action: nil, keyEquivalent: "")
        cursorRoot.submenu = cursorMenu

        let permsItem = NSMenuItem(title: "Check Permissions…", action: #selector(handlePermissions), keyEquivalent: "")
        permsItem.target = self

        let quitItem = NSMenuItem(title: "Quit RCU", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self

        statusMenu.addItem(stateItem)
        statusMenu.addItem(sessionsItem)
        statusMenu.addItem(.separator())
        statusMenu.addItem(hudItem)
        statusMenu.addItem(demoItem)
        statusMenu.addItem(cursorRoot)
        statusMenu.addItem(stopAllItem)
        statusMenu.addItem(.separator())
        statusMenu.addItem(permsItem)
        statusMenu.addItem(quitItem)
        statusItem.menu = statusMenu
    }

    private func refreshMenu() {
        if let app = activeApp {
            stateItem.title = "Status: Running — \(app)"
            stopAllItem.isEnabled = true
        } else {
            stateItem.title = "Status: Idle"
            stopAllItem.isEnabled = OperationRegistry.shared.count > 0
        }
        let sCount = sessions?.sessionCount ?? 0
        let cCount = sessions?.clientCount ?? 0
        sessionsItem.title = "Sessions: \(sCount) (\(cCount) client\(cCount == 1 ? "" : "s"))"
        cursorAutoItem.state = stage.mode == .auto ? .on : .off
        cursorOnItem.state = stage.mode == .on ? .on : .off
        cursorOffItem.state = stage.mode == .off ? .on : .off
    }

    @objc private func handleToggleHUD() { hud.toggle() }
    @objc private func handleDemo() { stage.runDemo() }
    @objc private func setCursorAuto() { stage.mode = .auto }
    @objc private func setCursorOn() { stage.mode = .on }
    @objc private func setCursorOff() { stage.mode = .off }

    @objc private func handleStopAll() {
        sessions.stopAllSessions(reason: "stopped from menu bar")
        refreshMenu()
    }

    @objc private func handlePermissions() {
        let report = Permissions.report()
        let alert = NSAlert()
        alert.messageText = "RCU Permissions"
        alert.informativeText = """
        Host: \(report.host)
        Accessibility: \(report.accessibility ? "Granted" : "Missing")
        Screen Recording: \(report.screenRecording ? "Granted" : "Missing")
        Input Monitoring (optional, for foreground ⎋⎋): \(CGPreflightListenEventAccess() ? "Granted" : "Not granted")
        Background Delivery: \(report.backgroundDelivery ? "Available" : "Unavailable")
        """
        if !report.accessibility || !report.screenRecording {
            alert.addButton(withTitle: "Open System Settings")
            alert.addButton(withTitle: "OK")
        } else {
            alert.addButton(withTitle: "OK")
        }
        let resp = alert.runModal()
        if (!report.accessibility || !report.screenRecording) && resp == .alertFirstButtonReturn {
            _ = Permissions.promptAndOpenSettings(missingAccessibility: !report.accessibility,
                                                  missingScreenRecording: !report.screenRecording, force: true)
        }
    }

    @objc private func handleQuit() {
        NSApplication.shared.terminate(nil)
    }
}
