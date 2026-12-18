import AppKit
import Carbon.HIToolbox
import Foundation
import RCUCore

/// Controls whether `RCU.app` registers the `Opt+Space` native command HUD hotkey.
public enum HUDMode: String, Codable, Sendable, Equatable, CaseIterable {
    case off
    case auto
    case on

    public static let environmentVariable = "RCU_HUD"

    public static func parse(_ raw: String) -> HUDMode? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "0", "off", "false", "no", "none": return .off
        case "auto": return .auto
        case "1", "on", "true", "yes": return .on
        default: return nil
        }
    }

    public static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment,
                                       default defaultMode: HUDMode = .auto) -> HUDMode {
        if let raw = environment[environmentVariable], let parsed = parse(raw) { return parsed }
        if environment["CI"] != nil || environment["RCU_BENCH"] == "1" { return .off }
        return defaultMode
    }
}

/// Floating frosted-glass command HUD (`Opt+Space`) hosted inside `RCU.app` (master plan §10 V2.4).
/// Excluded from ScreenCaptureKit captures via `StageExclusionRegistry.setAuxiliaryExcluded`, supports `Act` / `Coach`
/// mode switching, and registers its `Opt+Space` Carbon hotkey on the main thread with a distinct signature (`'RCUH'`)
/// so it never collides with `InterruptMonitor`'s `Ctrl+Opt+Esc` stop hotkey (`'RCUS'`).
@MainActor
public final class HUDController: NSObject, NSTextFieldDelegate {
    private static let hotKeySignature: OSType = 0x5243_5548 // 'RCUH'
    private static let hotKeyID: UInt32 = 2

    public var mode: HUDMode
    public private(set) var executionMode: ExecutionMode = .act
    public private(set) var isHotkeyRegistered = false
    public private(set) var hasHotkeyConflict = false

    public var onSubmit: (@MainActor (String, ExecutionMode) -> Void)?
    public var onStop: (@MainActor () -> Void)?

    private var panel: NSPanel?
    private var promptField: NSTextField?
    private var modeControl: NSSegmentedControl?
    private var statusLabel: NSTextField?
    private final class HotKeyBox: @unchecked Sendable {
        weak var owner: HUDController?
        init(_ owner: HUDController) { self.owner = owner }
    }

    private var registeredWindowId: CGWindowID?
    private var showGeneration: UInt64 = 0
    private let exclusion: StageExclusionRegistry

    nonisolated(unsafe) private var eventHandlerRef: EventHandlerRef?
    nonisolated(unsafe) private var hotKeyRef: EventHotKeyRef?
    nonisolated(unsafe) private var hotKeyBox: Unmanaged<HotKeyBox>?

    public init(mode: HUDMode = .auto, exclusion: StageExclusionRegistry = .shared) {
        self.mode = mode
        self.exclusion = exclusion
        super.init()
    }

    deinit {
        let hk = hotKeyRef
        let eh = eventHandlerRef
        let box = hotKeyBox
        if hk != nil || eh != nil || box != nil {
            DispatchQueue.main.async {
                if let hk { UnregisterEventHotKey(hk) }
                if let eh { RemoveEventHandler(eh) }
                box?.release()
            }
        }
    }

    public func install() {
        guard mode != .off else { return }
        registerHotkey()
    }

    public func uninstall() {
        hide()
        unregisterHotkey()
    }

    public var isVisible: Bool { panel?.isVisible == true }

    public func toggle() {
        if isVisible { hide() } else { show() }
    }

    public func show() {
        let p = ensurePanel()
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let vf = screen.visibleFrame
            let size = p.frame.size
            let origin = NSPoint(x: vf.midX - size.width / 2, y: vf.maxY - size.height - 140)
            p.setFrameOrigin(origin)
        }
        showGeneration &+= 1
        let myGen = showGeneration
        let wid = p.windowNumber > 0 ? CGWindowID(p.windowNumber) : 0
        guard wid != 0 else {
            // Fail closed: never order the HUD visible without a valid CGWindowID registered for capture exclusion (R2-15).
            return
        }
        registeredWindowId = wid
        _ = exclusion.setAuxiliaryExcluded(wid, excluded: true)
        let excl = exclusion
        Task { @MainActor [weak self, weak p] in
            let synced = await excl.syncActiveStreams()
            guard let self, let p, self.showGeneration == myGen, synced else { return }
            p.makeKeyAndOrderFront(nil)
            if let field = self.promptField {
                p.makeFirstResponder(field)
                field.selectText(nil)
            }
        }
    }

    public func hide() {
        showGeneration &+= 1
        panel?.orderOut(nil)
        if let wid = registeredWindowId {
            registeredWindowId = nil
            _ = exclusion.setAuxiliaryExcluded(wid, excluded: false)
            Task { _ = await exclusion.syncActiveStreams() }
        }
    }

    public func setStatus(_ text: String) {
        statusLabel?.stringValue = text
    }

    // MARK: - Panel construction

    private func ensurePanel() -> NSPanel {
        if let existing = panel { return existing }
        let frame = NSRect(x: 0, y: 0, width: 620, height: 92)
        let p = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .floating
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.isMovableByWindowBackground = true

        let visual = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        visual.material = .hudWindow
        visual.blendingMode = .behindWindow
        visual.state = .active
        visual.wantsLayer = true
        visual.layer?.cornerRadius = 14
        visual.layer?.borderWidth = 1
        visual.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        // Coach mode stays hidden until `CoachRunner` is wired into the HUD execution loop (P2-17).
        let seg = NSSegmentedControl(labels: ["Act"], trackingMode: .selectOne, target: self, action: #selector(modeChanged))
        seg.selectedSegment = 0
        seg.frame = NSRect(x: 16, y: 46, width: 64, height: 26)
        seg.segmentStyle = .rounded

        let field = NSTextField(frame: NSRect(x: 92, y: 46, width: 392, height: 26))
        field.placeholderString = "Ask RCU or type a goal… (⌥Space to toggle)"
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 15, weight: .regular)
        field.textColor = .labelColor
        field.delegate = self

        let runBtn = NSButton(title: "Run", target: self, action: #selector(handleRun))
        runBtn.bezelStyle = .rounded
        runBtn.keyEquivalent = "\r"
        runBtn.frame = NSRect(x: 492, y: 44, width: 54, height: 28)

        let stopBtn = NSButton(title: "Stop", target: self, action: #selector(handleStop))
        stopBtn.bezelStyle = .rounded
        stopBtn.frame = NSRect(x: 550, y: 44, width: 56, height: 28)

        let status = NSTextField(labelWithString: "Ready · ⌃⌥⎋ stops active operations · mic off unless toggled")
        status.frame = NSRect(x: 18, y: 14, width: 584, height: 18)
        status.font = .systemFont(ofSize: 11, weight: .regular)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail

        visual.addSubview(seg)
        visual.addSubview(field)
        visual.addSubview(runBtn)
        visual.addSubview(stopBtn)
        visual.addSubview(status)
        p.contentView = visual

        self.panel = p
        self.promptField = field
        self.modeControl = seg
        self.statusLabel = status
        return p
    }

    // MARK: - Actions & delegate

    @objc private func modeChanged() {
        executionMode = (modeControl?.selectedSegment == 1) ? .coach : .act
        setStatus(executionMode == .coach ? "Coach mode: RCU spotlights targets and waits for verified proof" : "Act mode: RCU executes bounded admitted steps")
    }

    @objc private func handleRun() {
        let text = promptField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else { return }
        setStatus("Submitted (\(executionMode.rawValue)): \(text)")
        onSubmit?(text, executionMode)
    }

    @objc private func handleStop() {
        setStatus("Stopped")
        onStop?()
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            hide()
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            handleRun()
            return true
        }
        return false
    }

    // MARK: - Carbon Opt+Space hotkey (main thread)

    private func registerHotkey() {
        guard hotKeyRef == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        if eventHandlerRef == nil {
            let box = Unmanaged.passRetained(HotKeyBox(self))
            let status = InstallEventHandler(
                GetApplicationEventTarget(),
                { _, event, userData in
                    guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                    var hk = EventHotKeyID()
                    let err = GetEventParameter(
                        event,
                        EventParamName(kEventParamDirectObject),
                        EventParamType(typeEventHotKeyID),
                        nil,
                        MemoryLayout<EventHotKeyID>.size,
                        nil,
                        &hk
                    )
                    guard err == noErr,
                          hk.signature == HUDController.hotKeySignature,
                          hk.id == HUDController.hotKeyID else {
                        return OSStatus(eventNotHandledErr)
                    }
                    let holder = Unmanaged<HotKeyBox>.fromOpaque(userData).takeUnretainedValue()
                    guard let controller = holder.owner else { return OSStatus(eventNotHandledErr) }
                    Task { @MainActor in controller.toggle() }
                    return noErr
                },
                1,
                &eventType,
                box.toOpaque(),
                &eventHandlerRef
            )
            if status != noErr {
                box.release()
                isHotkeyRegistered = false
                hasHotkeyConflict = true
                return
            }
            hotKeyBox = box
        }
        let hkID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.hotKeyID)
        let status = RegisterEventHotKey(UInt32(kVK_Space), UInt32(optionKey), hkID, GetApplicationEventTarget(), 0, &hotKeyRef)
        isHotkeyRegistered = (status == noErr && hotKeyRef != nil)
        hasHotkeyConflict = (status != noErr)
        if status != noErr {
            Diagnostics.write("rcu: could not register Opt+Space HUD hotkey (OSStatus \(status)); another app may hold it\n")
        }
    }

    private func unregisterHotkey() {
        if let hk = hotKeyRef {
            UnregisterEventHotKey(hk)
            hotKeyRef = nil
        }
        if let eh = eventHandlerRef {
            RemoveEventHandler(eh)
            eventHandlerRef = nil
        }
        if let box = hotKeyBox {
            box.release()
            hotKeyBox = nil
        }
        isHotkeyRegistered = false
    }
}
