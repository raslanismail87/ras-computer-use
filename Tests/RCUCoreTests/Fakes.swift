import Foundation
@testable import RCUCore

/// An in-memory desktop: a UI model that reacts to actions after a simulated app delay and emits notifications.
final class FakeDesktop: DesktopIO, @unchecked Sendable {
    struct State {
        var windows: [WindowInfo] = [WindowInfo(ref: "w1", title: "Main", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), isMain: true, isFocused: true)]
        var elements: [UIElement] = []
        var files: Set<String> = []
        /// How often each file was written (a write after a run starts is what a save check needs).
        var writes: [String: Int] = [:]
        var writtenAt: [String: Date] = [:]
        var menu: [MenuCommand] = []
        /// What window captures show; actions may repaint it.
        var image: CapturedImage?

        mutating func write(_ path: String) {
            files.insert(path)
            writes[path, default: 0] += 1
            writtenAt[path] = Date()
        }
    }

    /// "qt" models item views that report no selection (confirmed by their highlight).
    var toolkit = "appkit"
    var app: AppRef { AppRef(name: "Fake", bundleId: "com.example.fake", pid: 4242, version: "1.0", toolkit: toolkit) }
    private let lock = NSLock()
    private var _state = State()
    private var counter: UInt64 = 0
    private var continuations: [AsyncStream<UIEvent>.Continuation] = []
    private(set) var performed: [PrimitiveAction] = []
    /// How often a run handed the app back (`settle`).
    private(set) var settled = 0
    func settle(_ app: AppRef) async { lock.withLock { settled += 1 } }
    private var reactions: Task<Void, Never>?
    var reactionDelayMs = 30
    var ocrBoxes: [TextBox] = []
    var snapshotCount = 0
    /// Called for every action; mutate the state to simulate the app.
    var react: (@Sendable (PrimitiveAction, inout State) -> UIEventKind?)?
    var failActions: Set<String> = []
    var strictMenus = false
    /// Elements that never take keyboard focus (spreadsheet cells).
    var focusRefused: Set<String> = []
    /// The element the keyboard stays in although a focus write elsewhere is accepted (a field in a window that is not key).
    var keyboardStaysIn: String?
    /// Actions that background delivery sends without any visible effect (receipt uncertain).
    var backgroundUncertain: Set<String> = []
    /// Actions that background delivery reports as not delivered (a readable field that still reads as before).
    var notDeliveredInBackground: Set<String> = []
    /// The receipt of a `type` that goes through (typed text read back, or nothing known).
    var typeReceipt: DeliveryReceipt?
    enum Cut { case truncated, unanswered }
    /// Once any input was sent, snapshots are cut like this (the same elements, but no longer proof of what is absent).
    var cutAfterInput: Cut?
    /// Forces every snapshot (even before any input) to be marked truncated or unanswered.
    var alwaysCut: Cut?
    /// Element refs whose `setValue` is accepted as honored without mutating `value` (simulates stuck controls).
    var frozenValueRefs: Set<String> = []
    private var inputSeen = false
    private(set) var preferences: [DeliveryPreference] = []
    var busy = false

    var state: State {
        get { lock.withLock { _state } }
        set { lock.withLock { _state = newValue } }
    }

    func mutate(_ f: (inout State) -> Void) { lock.withLock { f(&_state) } }

    /// Another app is in front: this one's windows may be covered.
    var inBackground = false
    func frontmostApp() async -> AppRef? { inBackground ? AppRef(name: "Other", bundleId: "com.example.other", pid: app.pid + 1) : app }
    /// The app is not running until it is launched; the launch takes `launchDelayMs`.
    var running = true
    var launchDelayMs = 0
    func resolveApp(_ query: String?) async throws -> AppRef {
        guard running else { throw DesktopError.failed("not running") }
        return app
    }
    private(set) var launches: [String] = []
    func launch(_ query: String) async throws -> AppRef {
        lock.withLock { launches.append(query) }
        if launchDelayMs > 0 { try? await Task.sleep(nanoseconds: UInt64(launchDelayMs) * 1_000_000) }
        running = true
        return app
    }
    /// Window ids passed with each action (nil for untargeted input).
    private(set) var windows: [UInt32?] = []
    /// Window ids accessibility still lists but the window server does not show: input aimed at them is withheld.
    var offscreenWindows: Set<UInt32> = []

    func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference, window: UInt32?) async throws -> ActionOutcome {
        lock.withLock { windows.append(window) }
        if let window, offscreenWindows.contains(window) { throw DesktopError.destinationChanged("the observed window is no longer on screen") }
        return try await perform(action, on: app, preference: preference)
    }
    func activate(_ app: AppRef) async throws {}

    /// Windows a snapshot lists without reading their elements unless it walks every window (other documents).
    var lazyWindows: Set<String> = []
    private(set) var snapshotOptions: [SnapshotOptions] = []

    func snapshot(_ app: AppRef, options: SnapshotOptions) async throws -> Snapshot {
        lock.withLock {
            counter += 1
            snapshotCount += 1
            snapshotOptions.append(options)
            var windows = _state.windows
            var elements = options.maxElements == 0 ? [] : _state.elements
            if !options.allWindows {
                windows = windows.filter(\.isFocused)
                let listed = Set(windows.map(\.ref))
                elements.removeAll { $0.windowRef.map { !listed.contains($0) } == true }
            }
            if !options.walkAllWindows, !lazyWindows.isEmpty {
                for i in windows.indices where lazyWindows.contains(windows[i].ref) { windows[i].walked = false }
                elements.removeAll { $0.windowRef.map(lazyWindows.contains) == true }
            }
            let cut = alwaysCut ?? (inputSeen ? cutAfterInput : nil)
            return Snapshot(id: counter, app: app, windows: windows, elements: elements,
                            focusedRef: elements.first(where: \.focused)?.ref, truncated: cut != nil && options.maxElements != 0,
                            unanswered: cut == .unanswered, durationMs: 0.1)
        }
    }

    func menuIndex(_ app: AppRef) async throws -> [MenuCommand] { state.menu }
    /// What a window capture returns (white 4×4 pixels by default).
    var captureImage: CapturedImage?
    private(set) var captures = 0
    func capture(_ target: CaptureTarget) async throws -> CapturedImage {
        lock.withLock { captures += 1 }
        return shownImage
    }
    var shownImage: CapturedImage {
        state.image ?? captureImage ?? CapturedImage(width: 4, height: 4, pixels: [UInt8](repeating: 255, count: 64), origin: ScreenPoint(x: 0, y: 0), scale: 1)
    }
    func encodeJPEG(_ image: CapturedImage, maxSide: Int, quality: Double) throws -> Data { Data([0xFF, 0xD8]) }
    func ocr(_ region: ScreenRect, in app: AppRef?) async throws -> [TextBox] { ocrBoxes }

    func events(for app: AppRef) async -> AsyncStream<UIEvent> {
        let (stream, c) = AsyncStream<UIEvent>.makeStream()
        lock.withLock { continuations.append(c) }
        return stream
    }

    func emit(_ kind: UIEventKind) {
        let cs = lock.withLock { continuations }
        for c in cs { c.yield(UIEvent(kind: kind)) }
    }

    /// Region watches compare what captures show (a change is seen once the shown image differs from the one at the
    /// watch's start); otherwise every watch reports a change at once.
    var pixelWatch = false
    private(set) var watchesStarted = 0
    /// How long a region watch takes to start (a capture stream waiting for its first frame).
    var watchStartMs = 0
    private(set) var watchesStopped = 0
    func watchRegion(_ rect: ScreenRect) async throws -> any RegionWatch {
        lock.withLock { watchesStarted += 1 }
        if watchStartMs > 0 { try? await Task.sleep(nanoseconds: UInt64(watchStartMs) * 1_000_000) }
        return pixelWatch ? FakePixelWatch(self) : FakeWatch()
    }
    func watchStopped() { lock.withLock { watchesStopped += 1 } }

    /// Optional hook run synchronously inside `focusedElement` before reading live focus.
    var onFocusedElement: (@Sendable (inout State) -> Void)?
    /// Mirrors `MacDesktop.focusedElement`, whose single-element read leaves `parentRef` as `nil`.
    var stripFocusedParentRef = false

    func focusedElement(_ app: AppRef) async -> UIElement? {
        lock.withLock {
            onFocusedElement?(&_state)
            guard var el = _state.elements.first(where: \.focused) else { return nil }
            if stripFocusedParentRef { el.parentRef = nil }
            return el
        }
    }

    /// Runs synchronously inside `perform`, before the simulated app reacts.
    var onPerform: (@Sendable (PrimitiveAction) -> Void)?

    func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference) async throws -> ActionOutcome {
        lock.withLock { inputSeen = true; performed.append(action); preferences.append(preference) }
        if preference == .backgroundFirst, backgroundUncertain.contains(Self.name(action)) {
            var o = ActionOutcome(mode: .background, durationMs: 0.1)
            o.receipt = .uncertain
            return o
        }
        if preference == .backgroundFirst, notDeliveredInBackground.contains(Self.name(action)) {
            throw DesktopError.notDelivered("simulated: the field still reads as before")
        }
        onPerform?(action)
        if strictMenus, case .menu(let path) = action, !state.menu.contains(where: { $0.path == path }) {
            throw DesktopError.failed("menu command not found: \(path.joined(separator: " › "))")
        }
        if case .menu(let path) = action, let i = state.menu.firstIndex(where: { $0.path == path }) {
            // Like the native layer: a command that is still disabled gets a short wait to become enabled.
            for _ in 0..<50 where !state.menu[i].enabled { try? await Task.sleep(nanoseconds: 30_000_000) }
            if !state.menu[i].enabled { throw DesktopError.failed("menu command is disabled: \(path.joined(separator: " › "))") }
        }
        if failActions.contains(Self.name(action)) { throw DesktopError.failed("simulated failure") }
        if busy, case .key = action { throw DesktopError.userBusy("simulated user input") }
        var honored: Bool?
        if case .setValue(let h, let v) = action {
            honored = lock.withLock {
                guard let i = _state.elements.firstIndex(where: { $0.ref == h.ref }) else { return false }
                if ["AXIncrementor", "AXCell"].contains(_state.elements[i].role) { return false }
                if frozenValueRefs.contains(h.ref) { return true }
                _state.elements[i].value = v
                return true
            }
        }
        if case .focus(let h) = action {
            if focusRefused.contains(h.ref) {
                honored = false
            } else {
                let holder = keyboardStaysIn ?? h.ref
                lock.withLock { for i in _state.elements.indices { _state.elements[i].focused = _state.elements[i].ref == holder } }
                honored = true
            }
        }
        if let react {
            // Like a real app's event queue, reactions happen in the order the input arrived.
            let delay = reactionDelayMs
            let previous = lock.withLock { reactions }
            let next = Task {
                await previous?.value
                if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000) }
                // A plain click on a button presses it, as in a real app: a reaction written for the press answers it.
                let kind = self.lock.withLock { () -> UIEventKind? in
                    if let kind = react(action, &self._state) { return kind }
                    guard let press = Self.press(for: action, in: self._state, snapshot: self.counter) else { return nil }
                    return react(press, &self._state)
                }
                if let kind { self.emit(kind) }
            }
            lock.withLock { reactions = next }
        }
        let mode: DeliveryMode = { if case .press = action { return .accessibility }; if case .menu = action { return .accessibility }; return .foreground }()
        if case .type = action { return ActionOutcome(mode: mode, honored: honored, durationMs: 0.1, receipt: typeReceipt) }
        return ActionOutcome(mode: mode, honored: honored, durationMs: 0.1)
    }

    func fileExists(_ path: String) -> Bool { state.files.contains(path) }
    func fileStamp(_ path: String) -> FileStamp? {
        let s = state
        return s.files.contains(path) ? FileStamp(modified: s.writtenAt[path], size: s.writes[path] ?? 0) : nil
    }

    var styles: [String: TextStyle] = [:]
    func textStyle(_ app: AppRef, element: ElementHandle?, text: String) async throws -> TextStyle {
        guard let s = lock.withLock({ styles[text] }) else { throw DesktopError.failed("\"\(text)\" is not in the element's text") }
        return s
    }

    static func press(for action: PrimitiveAction, in state: State, snapshot: UInt64) -> PrimitiveAction? {
        guard case .click(let p, .left, 1, let modifiers) = action, modifiers.isEmpty else { return nil }
        let buttons = state.elements.filter { ["AXButton", "AXCheckBox", "AXRadioButton", "AXTab", "AXSwitch", "AXLink"].contains($0.role) && $0.frame?.contains(p) == true }
        return buttons.first.map { .press(ElementHandle(snapshotId: snapshot, ref: $0.ref)) }
    }

    static func name(_ a: PrimitiveAction) -> String {
        switch a {
        case .press: return "press"
        case .setValue: return "setValue"
        case .focus: return "focus"
        case .raise: return "raise"
        case .menu: return "menu"
        case .click: return "click"
        case .drag: return "drag"
        case .draw: return "draw"
        case .paste: return "paste"
        case .hover: return "hover"
        case .scroll: return "scroll"
        case .key: return "key"
        case .keyDown: return "keyDown"
        case .keyUp: return "keyUp"
        case .type: return "type"
        case .selectText: return "selectText"
        case .scrollToVisible: return "scrollToVisible"
        }
    }
}

final class FakeWatch: RegionWatch, @unchecked Sendable {
    func wait(for signal: RegionSignal, quietMs: Int, timeoutMs: Int) async -> Bool { true }
    func stop() async {}
}

final class FakePixelWatch: RegionWatch, @unchecked Sendable {
    let desktop: FakeDesktop
    let baseline: [UInt8]
    init(_ desktop: FakeDesktop) {
        self.desktop = desktop
        baseline = desktop.shownImage.pixels
    }

    func wait(for signal: RegionSignal, quietMs: Int, timeoutMs: Int) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeoutMs)) * 1_000_000
        repeat {
            if signal == .stable || desktop.shownImage.pixels != baseline { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        } while DispatchTime.now().uptimeNanoseconds < deadline
        return false
    }

    func stop() async { desktop.watchStopped() }
}

final class FakePlanner: Planner, @unchecked Sendable {
    private let lock = NSLock()
    var programs: [Result<Program, Error>]
    private(set) var requests: [PlanRequest] = []

    init(_ programs: [Result<Program, Error>]) { self.programs = programs }

    var calls: Int { lock.withLock { requests.count } }

    func plan(_ request: PlanRequest) async throws -> PlanResponse {
        let next: Result<Program, Error> = lock.withLock {
            requests.append(request)
            return programs.isEmpty ? .failure(ModelError.unavailable("no more plans")) : programs.removeFirst()
        }
        let p = try next.get()
        return PlanResponse(program: p, raw: "", usage: [ModelUsage(model: "fake-planner", latencyMs: 1)])
    }

    func answer(question: String, observation: String, sessionId: String) async throws -> (String, ModelUsage) {
        ("answer", ModelUsage(model: "fake-planner", latencyMs: 1))
    }
}

final class FakeChecker: ScreenChecker, @unchecked Sendable {
    var answers: [Double]
    var error: Error?
    private(set) var calls = 0
    init(_ answers: [Double], error: Error? = nil) {
        self.answers = answers
        self.error = error
    }

    func check(_ question: String, app: AppRef, detail: Bool) async throws -> (pYes: Double, usage: ModelUsage) {
        calls += 1
        if let error { throw error }
        let p = answers.isEmpty ? 0 : answers.removeFirst()
        return (p, ModelUsage(model: "fake-judge", latencyMs: 1))
    }
}

final class FakeGrounder: VisualGrounder, @unchecked Sendable {
    var groundRect: ScreenRect?
    var chooseIndex: Int?
    var probability = 0.9
    /// The confirming question's answer; nil = the grounder cannot confirm.
    var confirmAnswer: Double?
    private(set) var groundCalls = 0
    private(set) var chooseCalls = 0
    private(set) var confirmCalls = 0

    func ground(_ description: String, app: AppRef, region: ScreenRect?, hints: [ScreenRect], covered: [ScreenRect]) async throws -> (rect: ScreenRect, probability: Double, usage: ModelUsage)? {
        groundCalls += 1
        return groundRect.map { ($0, probability, ModelUsage(model: "fake-judge", latencyMs: 1)) }
    }

    /// Thrown by `choose` (a judge that is unavailable).
    var chooseError: Error?

    func choose(_ description: String, app: AppRef, candidates: [ScreenRect]) async throws -> (index: Int, probability: Double, usage: ModelUsage)? {
        chooseCalls += 1
        if let chooseError { throw chooseError }
        return chooseIndex.map { ($0, probability, ModelUsage(model: "fake-judge", latencyMs: 1)) }
    }

    func confirm(_ description: String, app: AppRef, rect: ScreenRect) async throws -> (pYes: Double, usage: ModelUsage)? {
        confirmCalls += 1
        return confirmAnswer.map { ($0, ModelUsage(model: "fake-judge", latencyMs: 1)) }
    }
}

func el(_ ref: String, _ role: String, _ title: String? = nil, value: String? = nil, id: String? = nil, frame: ScreenRect? = nil,
        window: String = "w1", actions: [String] = []) -> UIElement {
    UIElement(ref: ref, role: role, title: title, value: value, identifier: id,
              frame: frame ?? ScreenRect(x: 10, y: (Double(ref.dropFirst()) ?? 0) * 30, width: 80, height: 24),
              actions: actions.isEmpty && UIElement.interactiveRoles.contains(role) ? ["AXPress"] : actions, depth: 1, windowRef: window)
}

extension TaskEngine {
    /// Records `snap` as a `look` does: with the refs its text shows.
    func noteLooked(_ snap: Snapshot, options: SnapshotOptions = SnapshotOptions()) {
        noteShown(snap, refs: ObservationRenderer(tokenBudget: 20_000).rendered(snap).refs, options: options)
    }
}
