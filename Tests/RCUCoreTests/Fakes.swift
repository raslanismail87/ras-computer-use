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
    private var reactions: Task<Void, Never>?
    var reactionDelayMs = 30
    var ocrBoxes: [TextBox] = []
    var snapshotCount = 0
    /// Called for every action; mutate the state to simulate the app.
    var react: (@Sendable (PrimitiveAction, inout State) -> UIEventKind?)?
    var failActions: Set<String> = []
    /// Elements that never take keyboard focus (spreadsheet cells).
    var focusRefused: Set<String> = []
    /// Actions that background delivery sends without any visible effect (receipt uncertain).
    var backgroundUncertain: Set<String> = []
    private(set) var preferences: [DeliveryPreference] = []
    var busy = false

    var state: State {
        get { lock.withLock { _state } }
        set { lock.withLock { _state = newValue } }
    }

    func mutate(_ f: (inout State) -> Void) { lock.withLock { f(&_state) } }

    func frontmostApp() async -> AppRef? { app }
    func resolveApp(_ query: String?) async throws -> AppRef { app }
    private(set) var launches: [String] = []
    func launch(_ query: String) async throws -> AppRef {
        lock.withLock { launches.append(query) }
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

    func snapshot(_ app: AppRef, options: SnapshotOptions) async throws -> Snapshot {
        lock.withLock {
            counter += 1
            snapshotCount += 1
            return Snapshot(id: counter, app: app, windows: _state.windows, elements: options.maxElements == 0 ? [] : _state.elements,
                            focusedRef: _state.elements.first(where: \.focused)?.ref, truncated: false, durationMs: 0.1)
        }
    }

    func menuIndex(_ app: AppRef) async throws -> [MenuCommand] { state.menu }
    /// What a window capture returns (white 4×4 pixels by default).
    var captureImage: CapturedImage?
    func capture(_ target: CaptureTarget) async throws -> CapturedImage {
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

    func watchRegion(_ rect: ScreenRect) async throws -> any RegionWatch { FakeWatch() }

    /// Runs synchronously inside `perform`, before the simulated app reacts.
    var onPerform: (@Sendable (PrimitiveAction) -> Void)?

    func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference) async throws -> ActionOutcome {
        lock.withLock { performed.append(action); preferences.append(preference) }
        if preference == .backgroundFirst, backgroundUncertain.contains(Self.name(action)) {
            var o = ActionOutcome(mode: .background, durationMs: 0.1)
            o.receipt = .uncertain
            return o
        }
        onPerform?(action)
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
                _state.elements[i].value = v
                return true
            }
        }
        if case .focus(let h) = action {
            if focusRefused.contains(h.ref) {
                honored = false
            } else {
                lock.withLock { for i in _state.elements.indices { _state.elements[i].focused = _state.elements[i].ref == h.ref } }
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
                let kind = self.lock.withLock { react(action, &self._state) }
                if let kind { self.emit(kind) }
            }
            lock.withLock { reactions = next }
        }
        let mode: DeliveryMode = { if case .press = action { return .accessibility }; if case .menu = action { return .accessibility }; return .foreground }()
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

    static func name(_ a: PrimitiveAction) -> String {
        switch a {
        case .press: return "press"
        case .setValue: return "setValue"
        case .focus: return "focus"
        case .raise: return "raise"
        case .menu: return "menu"
        case .click: return "click"
        case .drag: return "drag"
        case .hover: return "hover"
        case .scroll: return "scroll"
        case .key: return "key"
        case .keyDown: return "keyDown"
        case .keyUp: return "keyUp"
        case .type: return "type"
        case .selectText: return "selectText"
        }
    }
}

final class FakeWatch: RegionWatch, @unchecked Sendable {
    func wait(for signal: RegionSignal, quietMs: Int, timeoutMs: Int) async -> Bool { true }
    func stop() async {}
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
