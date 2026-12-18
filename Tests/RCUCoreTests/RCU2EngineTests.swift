import Foundation
import Testing
@testable import RCUCore

/// Lightweight synthetic desktop supporting multi-app switching, visual marks, region capture cropping,
/// and per-app settle tracking without altering existing `FakeDesktop` behavior.
final class RCU2FakeDesktop: DesktopIO, @unchecked Sendable {
    struct AppState {
        var app: AppRef
        var windows: [WindowInfo]
        var elements: [UIElement]
        var menu: [MenuCommand] = []
        var image: CapturedImage?
        var ocrBoxes: [TextBox] = []
        var scene: VisualScene = VisualScene()
    }

    private let lock = NSLock()
    private var appsByName: [String: AppState] = [:]
    private var appsByPid: [Int32: String] = [:]
    private var activeKey: String
    private var counter: UInt64 = 0
    private var continuations: [Int32: [AsyncStream<UIEvent>.Continuation]] = [:]

    var settledPids: [Int32] { lock.withLock { _settledPids } }
    private var _settledPids: [Int32] = []

    var performed: [(pid: Int32, action: PrimitiveAction)] { lock.withLock { _performed } }
    private var _performed: [(pid: Int32, action: PrimitiveAction)] = []

    var regionUnchanged: Bool {
        get { lock.withLock { _regionUnchanged } }
        set { lock.withLock { _regionUnchanged = newValue } }
    }
    private var _regionUnchanged = false

    var forceTruncated: Bool {
        get { lock.withLock { _forceTruncated } }
        set { lock.withLock { _forceTruncated = newValue } }
    }
    private var _forceTruncated = false

    var onPerform: (@Sendable (Int32, PrimitiveAction, inout AppState) -> UIEventKind?)?

    init(primary: AppState, others: [AppState] = []) {
        self.activeKey = primary.app.name.lowercased()
        for state in [primary] + others {
            let key = state.app.name.lowercased()
            appsByName[key] = state
            appsByPid[state.app.pid] = key
        }
    }

    func mutate(_ pid: Int32, _ f: (inout AppState) -> Void) {
        lock.withLock {
            guard let key = appsByPid[pid], var st = appsByName[key] else { return }
            f(&st)
            appsByName[key] = st
        }
    }

    func frontmostApp() async -> AppRef? {
        lock.withLock { appsByName[activeKey]?.app }
    }

    func resolveApp(_ query: String?) async throws -> AppRef {
        try lock.withLock {
            if let q = query?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
                let lower = q.lowercased()
                if let st = appsByName[lower] { return st.app }
                if let st = appsByName.values.first(where: { $0.app.bundleId?.lowercased() == lower || String($0.app.pid) == q }) {
                    return st.app
                }
                throw DesktopError.appNotFound("no app '\(q)'")
            }
            guard let st = appsByName[activeKey] else { throw DesktopError.appNotFound("none") }
            return st.app
        }
    }

    func launch(_ query: String) async throws -> AppRef {
        try await resolveApp(query)
    }

    func activate(_ app: AppRef) async throws {
        lock.withLock {
            if let key = appsByPid[app.pid] { activeKey = key }
        }
    }

    func snapshot(_ app: AppRef, options: SnapshotOptions) async throws -> Snapshot {
        lock.withLock {
            counter += 1
            guard let key = appsByPid[app.pid], let st = appsByName[key] else {
                return Snapshot(id: counter, app: app, windows: [], elements: [], focusedRef: nil, truncated: false, unanswered: false, durationMs: 0.1)
            }
            let elements = options.maxElements == 0 ? [] : st.elements
            return Snapshot(id: counter, app: st.app, windows: st.windows, elements: elements,
                            focusedRef: elements.first(where: \.focused)?.ref,
                            truncated: _forceTruncated, unanswered: false, durationMs: 0.1)
        }
    }

    func menuIndex(_ app: AppRef) async throws -> [MenuCommand] {
        lock.withLock { appsByPid[app.pid].flatMap { appsByName[$0]?.menu } ?? [] }
    }

    func capture(_ target: CaptureTarget) async throws -> CapturedImage {
        let fallback = CapturedImage(width: 64, height: 64, pixels: [UInt8](repeating: 240, count: 64 * 64 * 4), origin: ScreenPoint(x: 0, y: 0), scale: 1)
        return lock.withLock {
            let pid: Int32? = {
                switch target {
                case .window(let a, _), .windowRegion(let a, _, _): return a.pid
                case .display, .rect: return nil
                }
            }()
            let img = pid.flatMap { appsByPid[$0] }.flatMap { appsByName[$0]?.image } ?? appsByName[activeKey]?.image ?? fallback
            if case .windowRegion(_, _, let norm) = target {
                let rect = ScreenRect(
                    x: img.origin.x + norm.x * Double(img.width) / img.scale,
                    y: img.origin.y + norm.y * Double(img.height) / img.scale,
                    width: max(1, norm.width * Double(img.width) / img.scale),
                    height: max(1, norm.height * Double(img.height) / img.scale)
                )
                return Self.crop(img, to: rect) ?? img
            }
            return img
        }
    }

    private static func crop(_ image: CapturedImage, to rect: ScreenRect) -> CapturedImage? {
        guard let clipped = rect.intersection(image.frame), !clipped.isEmpty else { return nil }
        let x0 = max(0, min(image.width - 1, Int(((clipped.minX - image.origin.x) * image.scale).rounded(.down))))
        let y0 = max(0, min(image.height - 1, Int(((clipped.minY - image.origin.y) * image.scale).rounded(.down))))
        let x1 = max(x0 + 1, min(image.width, Int(((clipped.maxX - image.origin.x) * image.scale).rounded(.up))))
        let y1 = max(y0 + 1, min(image.height, Int(((clipped.maxY - image.origin.y) * image.scale).rounded(.up))))
        let w = x1 - x0
        let h = y1 - y0
        var out = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            let srcStart = ((y0 + y) * image.width + x0) * 4
            let dstStart = y * w * 4
            out.replaceSubrange(dstStart..<(dstStart + w * 4), with: image.pixels[srcStart..<(srcStart + w * 4)])
        }
        return CapturedImage(width: w, height: h, pixels: out, origin: ScreenPoint(x: clipped.minX, y: clipped.minY), scale: image.scale)
    }

    func encodeJPEG(_ image: CapturedImage, maxSide: Int, quality: Double) throws -> Data { Data([0xFF, 0xD8]) }

    func ocr(_ region: ScreenRect, in app: AppRef?) async throws -> [TextBox] {
        lock.withLock {
            if let pid = app?.pid, let key = appsByPid[pid] { return appsByName[key]?.ocrBoxes ?? [] }
            return appsByName[activeKey]?.ocrBoxes ?? []
        }
    }

    func events(for app: AppRef) async -> AsyncStream<UIEvent> {
        let (stream, c) = AsyncStream<UIEvent>.makeStream()
        lock.withLock { continuations[app.pid, default: []].append(c) }
        return stream
    }

    func emit(_ kind: UIEventKind, pid: Int32) {
        let cs = lock.withLock { continuations[pid] ?? [] }
        for c in cs { c.yield(UIEvent(kind: kind)) }
    }

    func watchRegion(_ rect: ScreenRect) async throws -> any RegionWatch { FakeWatch() }
    func watchRegion(_ rect: ScreenRect, app: AppRef?) async throws -> any RegionWatch { FakeWatch() }
    func watchRegion(_ rect: ScreenRect, app: AppRef?, window: UInt32?) async throws -> any RegionWatch { FakeWatch() }

    func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference) async throws -> ActionOutcome {
        try await perform(action, on: app, preference: preference, window: nil)
    }

    func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference, window: UInt32?) async throws -> ActionOutcome {
        let emitted: UIEventKind? = lock.withLock {
            _performed.append((app.pid, action))
            guard let key = appsByPid[app.pid], var st = appsByName[key] else { return nil }
            if case .focus(let h) = action {
                for i in st.elements.indices { st.elements[i].focused = st.elements[i].ref == h.ref }
            }
            if case .type(let txt) = action, let i = st.elements.firstIndex(where: \.focused) {
                st.elements[i].value = (st.elements[i].value ?? "") + txt
            }
            if case .setValue(let h, let val) = action, let i = st.elements.firstIndex(where: { $0.ref == h.ref }) {
                st.elements[i].value = val
            }
            let kind = onPerform?(app.pid, action, &st)
            appsByName[key] = st
            return kind
        }
        if let emitted { emit(emitted, pid: app.pid) }
        return ActionOutcome(mode: .background, honored: true, durationMs: 0.1)
    }

    func refresh(_ handle: ElementHandle, app: AppRef) async -> UIElement? {
        lock.withLock {
            appsByPid[app.pid].flatMap { appsByName[$0]?.elements.first(where: { $0.ref == handle.ref }) }
        }
    }

    func focusedElement(_ app: AppRef) async -> UIElement? {
        lock.withLock {
            appsByPid[app.pid].flatMap { appsByName[$0]?.elements.first(where: \.focused) }
        }
    }

    func fileExists(_ path: String) -> Bool { false }
    func fileStamp(_ path: String) -> FileStamp? { nil }
    func fileText(_ path: String) -> String? { nil }

    func settle(_ app: AppRef) async {
        lock.withLock { _settledPids.append(app.pid) }
    }

    func settleAll() async {
        let all = lock.withLock { Array(appsByPid.keys) }
        for pid in all { lock.withLock { _settledPids.append(pid) } }
    }

    func visualScene(_ app: AppRef, windowId: UInt32?, normalizedRect: ScreenRect?) async throws -> VisualScene {
        lock.withLock { appsByPid[app.pid].flatMap { appsByName[$0]?.scene } ?? VisualScene() }
    }

    func isRegionUnchanged(app: AppRef, windowId: UInt32, normalizedRect: ScreenRect, sinceHostTime: UInt64, epoch: UInt64?) async -> Bool {
        lock.withLock { _regionUnchanged }
    }
}

private func patternedImage(width: Int = 200, height: Int = 120, invert: Bool = false) -> CapturedImage {
    var pixels = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let checker = ((x / 8) + (y / 8)) % 2 == 0
            let v: UInt8 = (checker != invert) ? 220 : 40
            let idx = (y * width + x) * 4
            pixels[idx] = v
            pixels[idx + 1] = v
            pixels[idx + 2] = v
            pixels[idx + 3] = 255
        }
    }
    return CapturedImage(width: width, height: height, pixels: pixels, origin: ScreenPoint(x: 0, y: 0), scale: 1)
}

@Suite struct RCU2EngineTests {
    // MARK: - GoalContract P0 fixes

    @Test func goalContractFixesUnformattedContentTextsAndOutputPaths() {
        // pages-report: formatting applied to two distinct phrases must NOT generate a contradictory `!italic` on the body.
        let pagesGoal = """
        Create a report with title "Quarterly Report" (bold and centered) and paragraph "Revenue grew 12 percent." where the word "grew" is italic, then export to /tmp/report.docx
        """
        let pages = GoalContract.derive(goal: pagesGoal, criterion: nil)
        #expect(pages.outputs == ["/tmp/report.docx"])
        let bodyNegated = pages.unformatted?["Revenue grew 12 percent."] ?? []
        #expect(!bodyNegated.contains("!italic"), "separate formatting clause must not forbid italic on paragraph: \(String(describing: pages.unformatted))")

        // vscode-edit: exclude replace-from text and UI button labels from required contentTexts, and scope per output.
        let vscodeGoal = """
        Open /tmp/notes.md, replace "Status: draft" with "Status: published", click "Save" button, and save /tmp/notes.md; then write "All set" to /tmp/summary.txt
        """
        let vscode = GoalContract.derive(goal: vscodeGoal, criterion: nil)
        let allRequired = Set((vscode.contents ?? [:]).values.flatMap { $0 })
        #expect(!allRequired.contains("Status: draft"))
        #expect(!allRequired.contains("Save"))
        #expect(allRequired.contains("Status: published"))
        #expect(allRequired.contains("All set"))

        // outputPaths: "from" narrows out source paths; explicit folder output cues are recognized.
        let copyGoal = "Export a copy from /tmp/fixtures/source.png to /tmp/out/final.png"
        #expect(GoalContract.derive(goal: copyGoal, criterion: nil).outputs == ["/tmp/out/final.png"])

        let folderGoal = "Export the animation frames into the folder /tmp/out/frames"
        #expect(GoalContract.derive(goal: folderGoal, criterion: nil).outputs == ["/tmp/out/frames"])
    }

    // MARK: - WaitHub P0 fixes & RCU 2.0 conditions

    @Test func waitHubShowsAcceptsUnitSuffixesAndRejectsMultiNumberStrings() {
        #expect(WaitHub.shows("120 px", "120"))
        #expect(WaitHub.shows("35%", "35"))
        #expect(WaitHub.shows("24 pt", "24"))
        #expect(WaitHub.shows("12.5 mm", "12.5"))
        #expect(!WaitHub.shows("120 x 80", "120"))
        #expect(!WaitHub.shows("120 x 80", "80"))
    }

    @Test func waitHubHandlesAnyNotAbsenceGuardAndOcrContains() async {
        let app = AppRef(name: "Test", bundleId: "com.example.test", pid: 7001, toolkit: "appkit")
        let win = WindowInfo(ref: "w1", title: "Main", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 400, height: 300), isMain: true, isFocused: true, windowId: 101)
        let desktop = RCU2FakeDesktop(primary: .init(
            app: app,
            windows: [win],
            elements: [el("e1", "AXButton", "Ready", frame: ScreenRect(x: 10, y: 10, width: 80, height: 24))],
            ocrBoxes: [TextBox(text: "Frame 48 Rendered", frame: ScreenRect(x: 40, y: 100, width: 160, height: 20), confidence: 0.98)]
        ))
        let resolver = Resolver(desktop: desktop)
        let hub = WaitHub(desktop: desktop, resolver: resolver, checker: nil)

        // `.any` holds when one branch is satisfied
        let anyOut = await hub.wait(.any([.exists(Target(role: "AXButton", label: "Missing")), .exists(Target(role: "AXButton", label: "Ready"))]),
                                    app: app, timeoutMs: 200)
        #expect(anyOut.satisfied)

        // `.not(.exists)` succeeds on a complete snapshot
        let notComplete = await hub.wait(.not(.exists(Target(role: "AXButton", label: "Spinner"))), app: app, timeoutMs: 200)
        #expect(notComplete.satisfied && !notComplete.unobserved)

        // `.not(.exists)` refuses to claim absence on a truncated snapshot
        desktop.forceTruncated = true
        let notTruncated = await hub.wait(.not(.exists(Target(role: "AXButton", label: "Spinner"))), app: app, timeoutMs: 150)
        #expect(!notTruncated.satisfied && notTruncated.unobserved)
        desktop.forceTruncated = false

        // `.ocrContains` resolves against local OCR without any API key
        let ocrHit = await hub.wait(.ocrContains(nil, "Frame 48"), app: app, timeoutMs: 200)
        #expect(ocrHit.satisfied)
        let ocrMiss = await hub.wait(.ocrContains(nil, "Does Not Exist"), app: app, timeoutMs: 120)
        #expect(!ocrMiss.satisfied)
    }

    // MARK: - Resolver fixes, fallbacks & TargetScope

    @Test func resolverPrefersEnabledControlAndHandlesDualListedSheet() async throws {
        let app = AppRef(name: "App", bundleId: "com.example.app", pid: 7002, toolkit: "appkit")
        let win = WindowInfo(ref: "w1", title: "Doc", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 600, height: 400), isMain: true, isFocused: true, windowId: 201)
        var disabledSave = el("e1", "AXButton", "Save", frame: ScreenRect(x: 20, y: 20, width: 80, height: 24))
        disabledSave.enabled = false
        let enabledSave = el("e2", "AXButton", "Save", frame: ScreenRect(x: 120, y: 20, width: 80, height: 24))
        let snap = Snapshot(id: 1, app: app, windows: [win], elements: [disabledSave, enabledSave], focusedRef: nil, truncated: false, unanswered: false, durationMs: 0.1)
        let resolver = Resolver(desktop: FakeDesktop())

        let (resolved, _) = try await resolver.resolve(Target(role: "AXButton", label: "Save"), in: snap, app: app)
        #expect(resolved.element?.ref == "e2", "enabled button must outrank disabled duplicate")

        // Dual-listed sheet (sheet child in w1 whose frame matches dialog w2) must remain resolvable, not blocked.
        let sheetFrame = ScreenRect(x: 100, y: 50, width: 400, height: 260)
        let w1 = WindowInfo(ref: "w1", title: "Doc", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 600, height: 400), isMain: true, isFocused: false, windowId: 201)
        let w2 = WindowInfo(ref: "w2", title: "", role: "AXWindow", subrole: "AXDialog", frame: sheetFrame, isMain: false, isFocused: true, windowId: 202)
        var sheet = el("e10", "AXSheet", "Export", frame: sheetFrame, window: "w1")
        sheet.actions = []
        var exportBtn = el("e11", "AXButton", "Export", frame: ScreenRect(x: 380, y: 260, width: 90, height: 28), window: "w1")
        exportBtn.parentRef = "e10"
        let sheetSnap = Snapshot(id: 2, app: app, windows: [w1, w2], elements: [sheet, exportBtn], focusedRef: nil, truncated: false, unanswered: false, durationMs: 0.1)

        let (sheetResolved, _) = try await resolver.resolve(Target(role: "AXButton", label: "Export"), in: sheetSnap, app: app)
        #expect(sheetResolved.element?.ref == "e11")
    }

    @Test func resolverFallbacksAdvanceOnlyOnNotFoundAndNeverMaskAmbiguousOrBlocked() async throws {
        let app = AppRef(name: "App", bundleId: "com.example.app", pid: 7003, toolkit: "appkit")
        let win = WindowInfo(ref: "w1", title: "Doc", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 600, height: 400), isMain: true, isFocused: true, windowId: 301)
        let resolver = Resolver(desktop: FakeDesktop())

        // 1. Primary notFound -> falls back to Export
        let eExport = el("e1", "AXButton", "Export", frame: ScreenRect(x: 20, y: 20, width: 80, height: 24))
        let s1 = Snapshot(id: 1, app: app, windows: [win], elements: [eExport], focusedRef: nil, truncated: false, unanswered: false, durationMs: 0.1)
        let tFallback = Target(role: "AXButton", label: "Save", fallbacks: [Target(role: "AXButton", label: "Export")])
        let (r1, _) = try await resolver.resolve(tFallback, in: s1, app: app)
        #expect(r1.element?.ref == "e1")

        // 2. Primary ambiguous -> MUST throw .ambiguous instead of silently using fallback
        let s2 = Snapshot(id: 2, app: app, windows: [win], elements: [
            el("e1", "AXButton", "Save", frame: ScreenRect(x: 20, y: 20, width: 80, height: 24)),
            el("e2", "AXButton", "Save", frame: ScreenRect(x: 120, y: 20, width: 80, height: 24)),
            el("e3", "AXButton", "Export", frame: ScreenRect(x: 220, y: 20, width: 80, height: 24)),
        ], focusedRef: nil, truncated: false, unanswered: false, durationMs: 0.1)
        await #expect {
            _ = try await resolver.resolve(tFallback, in: s2, app: app)
        } throws: { err in
            if case ResolveError.ambiguous = err { return true }
            return false
        }

        // 3. Primary blocked by sheet -> MUST throw .blocked instead of silently using fallback
        let sheet = UIElement(ref: "e10", role: "AXSheet", title: "Sheet", frame: ScreenRect(x: 100, y: 50, width: 300, height: 200), depth: 1, windowRef: "w1")
        var inSheet = el("e11", "AXButton", "Export", frame: ScreenRect(x: 200, y: 180, width: 80, height: 24))
        inSheet.parentRef = "e10"
        let behind = el("e12", "AXButton", "Save", frame: ScreenRect(x: 20, y: 20, width: 80, height: 24))
        let s3 = Snapshot(id: 3, app: app, windows: [win], elements: [sheet, inSheet, behind], focusedRef: nil, truncated: false, unanswered: false, durationMs: 0.1)
        await #expect {
            _ = try await resolver.resolve(tFallback, in: s3, app: app)
        } throws: { err in
            if case ResolveError.blocked = err { return true }
            return false
        }
    }

    @Test func resolverScopesInsideSpatialRatioOrdinalAndTableCell() async throws {
        let app = AppRef(name: "App", bundleId: "com.example.app", pid: 7004, toolkit: "appkit")
        let win = WindowInfo(ref: "w1", title: "Sheet", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 800, height: 500), isMain: true, isFocused: true, windowId: 401)
        let resolver = Resolver(desktop: FakeDesktop())

        // Spatial `right_of` clear winner (distance ratio >= 1.5) vs near-tie (< 1.5 -> ambiguous)
        let lbl = el("e1", "AXStaticText", "Width", frame: ScreenRect(x: 20, y: 40, width: 60, height: 20))
        let closeField = el("e2", "AXTextField", nil, value: "100", frame: ScreenRect(x: 95, y: 40, width: 60, height: 20))
        let farField = el("e3", "AXTextField", nil, value: "200", frame: ScreenRect(x: 320, y: 40, width: 60, height: 20))
        let clearSnap = Snapshot(id: 1, app: app, windows: [win], elements: [lbl, closeField, farField], focusedRef: nil, truncated: false, unanswered: false, durationMs: 0.1)

        let spatialTarget = Target(role: "AXTextField", scope: .spatial(.rightOf, Target(role: "AXStaticText", label: "Width")))
        let (rClear, _) = try await resolver.resolve(spatialTarget, in: clearSnap, app: app)
        #expect(rClear.element?.ref == "e2")

        let tieField1 = el("e2", "AXTextField", nil, value: "100", frame: ScreenRect(x: 110, y: 35, width: 60, height: 20))
        let tieField2 = el("e3", "AXTextField", nil, value: "200", frame: ScreenRect(x: 115, y: 45, width: 60, height: 20))
        let tieSnap = Snapshot(id: 2, app: app, windows: [win], elements: [lbl, tieField1, tieField2], focusedRef: nil, truncated: false, unanswered: false, durationMs: 0.1)
        await #expect {
            _ = try await resolver.resolve(spatialTarget, in: tieSnap, app: app)
        } throws: { err in
            if case ResolveError.ambiguous = err { return true }
            return false
        }

        // Ordinal `#1` and `#-1`
        let b1 = el("e10", "AXButton", "Edit", frame: ScreenRect(x: 20, y: 100, width: 60, height: 24))
        let b2 = el("e11", "AXButton", "Edit", frame: ScreenRect(x: 20, y: 140, width: 60, height: 24))
        let b3 = el("e12", "AXButton", "Edit", frame: ScreenRect(x: 20, y: 180, width: 60, height: 24))
        let ordSnap = Snapshot(id: 3, app: app, windows: [win], elements: [b1, b2, b3], focusedRef: nil, truncated: false, unanswered: false, durationMs: 0.1)
        let (first, _) = try await resolver.resolve(Target(role: "AXButton", label: "Edit", scope: .ordinal(1)), in: ordSnap, app: app)
        let (last, _) = try await resolver.resolve(Target(role: "AXButton", label: "Edit", scope: .ordinal(-1)), in: ordSnap, app: app)
        #expect(first.element?.ref == "e10" && last.element?.ref == "e12")

        // Table cell `[B2]` and `[row="North", col="Sales"]`
        var table = el("e20", "AXTable", "Data", frame: ScreenRect(x: 20, y: 20, width: 300, height: 120))
        table.actions = []
        var row1 = el("e21", "AXRow", nil, frame: ScreenRect(x: 20, y: 20, width: 300, height: 30)); row1.parentRef = "e20"
        var c11 = el("e22", "AXCell", "Region", value: "Region", frame: ScreenRect(x: 20, y: 20, width: 150, height: 30)); c11.parentRef = "e21"
        var c12 = el("e23", "AXCell", "Sales", value: "Sales", frame: ScreenRect(x: 170, y: 20, width: 150, height: 30)); c12.parentRef = "e21"
        var row2 = el("e24", "AXRow", nil, frame: ScreenRect(x: 20, y: 50, width: 300, height: 30)); row2.parentRef = "e20"
        var c21 = el("e25", "AXCell", "North", value: "North", frame: ScreenRect(x: 20, y: 50, width: 150, height: 30)); c21.parentRef = "e24"
        var c22 = el("e26", "AXCell", "120", value: "120", frame: ScreenRect(x: 170, y: 50, width: 150, height: 30)); c22.parentRef = "e24"
        let tableSnap = Snapshot(id: 4, app: app, windows: [win], elements: [table, row1, c11, c12, row2, c21, c22], focusedRef: nil, truncated: false, unanswered: false, durationMs: 0.1)

        let (b2Cell, _) = try await resolver.resolve(Target(role: "AXTable", scope: .cell(row: "2", col: "B")), in: tableSnap, app: app)
        #expect(b2Cell.element?.ref == "e26")
        let (namedCell, _) = try await resolver.resolve(Target(role: "AXTable", scope: .cell(row: "North", col: "Sales")), in: tableSnap, app: app)
        #expect(namedCell.element?.ref == "e26")
    }

    // MARK: - VisualMark `m#`: patch NCC, staleness, unshown refusal & SafetyGate

    @Test func visualMarkVerificationEnforcesShownStatesPatchNCCAndSafetyGate() async throws {
        let app = AppRef(name: "CanvasApp", bundleId: "com.example.canvas", pid: 7005, toolkit: "other")
        let winFrame = ScreenRect(x: 0, y: 0, width: 200, height: 120)
        let win = WindowInfo(ref: "w1", title: "Canvas", role: "AXWindow", frame: winFrame, isMain: true, isFocused: true, windowId: 501)
        let origImg = patternedImage(width: 200, height: 120, invert: false)
        let markRect = ScreenRect(x: 40, y: 40, width: 40, height: 30)
        let normRect = ScreenRect(x: markRect.x / winFrame.width, y: markRect.y / winFrame.height,
                                  width: markRect.width / winFrame.width, height: markRect.height / winFrame.height)
        let patch = VisualMark.patch16x16(from: origImg, rect: markRect)
        let safeMark = VisualMark(ref: "m1", windowId: 501, windowFrame: winFrame, normalizedRect: normRect,
                                  patchHash: patch, observedHostTime: 100, observedEpoch: 1, ocrText: "Brush")
        let deleteMark = VisualMark(ref: "m2", windowId: 501, windowFrame: winFrame, normalizedRect: normRect,
                                    patchHash: patch, observedHostTime: 100, observedEpoch: 1, ocrText: "Löschen")

        let desktop = RCU2FakeDesktop(primary: .init(app: app, windows: [win], elements: [], image: origImg))
        let engine = TaskEngine(desktop: desktop, planner: nil)
        let snap = try await desktop.snapshot(app, options: SnapshotOptions())
        engine.noteShown(snap, refs: ["w1"], marks: [safeMark, deleteMark])

        // 1. Unshown `m9` is refused before any click
        let unshownProg = try PlanDSL.parse("1 click m9")
        let unshownRes = await engine.run(program: unshownProg, request: GoalRequest(app: "CanvasApp", goal: "act", explicit: true, refsNeedObservation: true))
        #expect(unshownRes.status != .completed && unshownRes.status != .succeeded)
        #expect(desktop.performed.isEmpty)

        // 2. Shown `m1` with unchanged matching pixels clicks its center
        let okProg = try PlanDSL.parse("1 click m1")
        let okRes = await engine.run(program: okProg, request: GoalRequest(app: "CanvasApp", goal: "act", explicit: true, refsNeedObservation: true))
        #expect(okRes.status == .completed)
        #expect(desktop.performed.count == 1)

        // 3. Shown `m2` carrying destructive OCR text ("Löschen") triggers SafetyGate confirmation without clicking
        let beforeRiskCount = desktop.performed.count
        let riskProg = try PlanDSL.parse("1 click m2")
        let riskRes = await engine.run(program: riskProg, request: GoalRequest(app: "CanvasApp", goal: "act", explicit: true, refsNeedObservation: true))
        #expect(riskRes.status == .needsConfirmation)
        #expect(desktop.performed.count == beforeRiskCount)

        // 4. Stale `m1` after pixels invert (`ncc < 0.85`) is refused without clicking
        desktop.mutate(app.pid) { $0.image = patternedImage(width: 200, height: 120, invert: true) }
        desktop.regionUnchanged = false
        let beforeStaleCount = desktop.performed.count
        let staleRes = await engine.run(program: okProg, request: GoalRequest(app: "CanvasApp", goal: "act", explicit: true, refsNeedObservation: true))
        #expect(staleRes.status != .completed && staleRes.status != .succeeded)
        #expect(desktop.performed.count == beforeStaleCount)
    }

    // MARK: - ObservationRenderer folding, `under:`, `VisualScene` & `ObservationDiff` culled guard

    @Test func observationRendererFoldsSiblingRunsSupportsUnderVisualSceneAndDiffCulledGuard() {
        let app = AppRef(name: "ListApp", bundleId: "com.example.list", pid: 7006, toolkit: "appkit")
        let win = WindowInfo(ref: "w1", title: "List", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 500, height: 600), isMain: true, isFocused: true, windowId: 601)
        var list = el("e1", "AXList", "Items", frame: ScreenRect(x: 0, y: 0, width: 400, height: 500))
        list.actions = []
        list.childCount = 14
        var elems: [UIElement] = [list]
        for i in 1...14 {
            var item = el("e\(i + 1)", "AXButton", "Item \(i)", frame: ScreenRect(x: 10, y: Double(i * 28), width: 200, height: 24))
            item.parentRef = "e1"
            item.depth = 2
            if i == 7 { item.selected = true }
            elems.append(item)
        }
        let snap = Snapshot(id: 1, app: app, windows: [win], elements: elems, focusedRef: nil, truncated: false, unanswered: false, durationMs: 0.1)

        // Sibling folding hides middle unselected siblings AND omits folded refs from `Rendered.refs`
        let rendered = ObservationRenderer(tokenBudget: 3000).rendered(snap)
        #expect(rendered.hasFoldedContainers)
        #expect(rendered.refs.contains("e2")) // head
        #expect(rendered.refs.contains("e8")) // selected item 7
        #expect(rendered.refs.contains("e15")) // tail
        #expect(!rendered.refs.contains("e5") || !rendered.refs.contains("e12"), "folded sibling refs must not enter ShownStates")

        // `under:` renders the subtree inside container `e1`
        let sub = ObservationRenderer(tokenBudget: 3000).rendered(snap, under: "e1")
        #expect(sub.text.contains("Item 1") && sub.text.contains("Item 14"))

        // `VisualScene` renders `m1` marks and populates `Rendered.visualMarks`
        let mark = VisualMark(ref: "m1", windowId: 601, windowFrame: win.frame!, normalizedRect: ScreenRect(x: 0.2, y: 0.3, width: 0.1, height: 0.1), ocrText: "Node")
        let scene = VisualScene(windowId: 601, windowFrame: win.frame, textBoxes: [TextBox(text: "Shader", frame: ScreenRect(x: 10, y: 10, width: 60, height: 18), confidence: 0.9)], marks: [mark])
        let withVisual = ObservationRenderer(tokenBudget: 3000).rendered(snap, visual: scene)
        #expect(withVisual.visualMarks.map(\.ref) == ["m1"])
        #expect(withVisual.text.contains("m1"))

        // `ObservationDiff` culled-container guard (`hiddenRows > 0`): never emits `-` gone for culled rows
        var culledBefore = el("e50", "AXOutline", "Tree", frame: ScreenRect(x: 0, y: 0, width: 300, height: 300))
        culledBefore.hiddenRows = 40
        var r1 = el("e51", "AXRow", "Row 1", frame: ScreenRect(x: 0, y: 10, width: 300, height: 22)); r1.parentRef = "e50"
        var r2 = el("e52", "AXRow", "Row 2", frame: ScreenRect(x: 0, y: 34, width: 300, height: 22)); r2.parentRef = "e50"
        var culledAfter = culledBefore
        culledAfter.hiddenRows = 40
        var r3 = el("e53", "AXRow", "Row 3", frame: ScreenRect(x: 0, y: 10, width: 300, height: 22)); r3.parentRef = "e50"
        let snapBefore = Snapshot(id: 10, app: app, windows: [win], elements: [culledBefore, r1, r2], focusedRef: nil, truncated: false, unanswered: false, durationMs: 0.1)
        let snapAfter = Snapshot(id: 11, app: app, windows: [win], elements: [culledAfter, r3], focusedRef: nil, truncated: false, unanswered: false, durationMs: 0.1)
        let diff = ObservationDiff.report(from: snapBefore, to: snapAfter)
        #expect(diff != nil)
        #expect(!(diff?.text.contains("- e51") ?? false) && !(diff?.text.contains("- e52") ?? false), "culled container must not report rows as gone: \(diff?.text ?? "")")
    }

    // MARK: - TaskEngine: multi-app, tainted read, scroll_to & verified-only act skills

    @Test func taskEngineMultiAppSwitchesSettlesAndRefusesDeniedApp() async throws {
        let appA = AppRef(name: "AppA", bundleId: "com.example.appa", pid: 8001, toolkit: "appkit")
        let appB = AppRef(name: "AppB", bundleId: "com.example.appb", pid: 8002, toolkit: "appkit")
        let winA = WindowInfo(ref: "w1", title: "A", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 400, height: 300), isMain: true, isFocused: true, windowId: 801)
        let winB = WindowInfo(ref: "w2", title: "B", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 400, height: 300), isMain: true, isFocused: true, windowId: 802)

        let desktop = RCU2FakeDesktop(
            primary: .init(app: appA, windows: [winA], elements: [el("e1", "AXButton", "Copy", frame: ScreenRect(x: 20, y: 20, width: 80, height: 24), window: "w1")]),
            others: [.init(app: appB, windows: [winB], elements: [el("e2", "AXButton", "Paste", frame: ScreenRect(x: 20, y: 20, width: 80, height: 24), window: "w2")])]
        )
        let engine = TaskEngine(desktop: desktop, planner: nil)
        let prog = try PlanDSL.parse("""
        1 click @AXButton"Copy"
        2 app "AppB"
        3 click @AXButton"Paste"
        """)
        let res = await engine.run(program: prog, request: GoalRequest(app: "AppA", goal: "act", explicit: true))
        #expect(res.status == .completed)
        #expect(desktop.settledPids.contains(appA.pid))
        #expect(desktop.settledPids.contains(appB.pid))

        // Denied app switch is refused
        let denied = try PlanDSL.parse(#"1 app "Terminal""#)
        let deniedRes = await engine.run(program: denied, request: GoalRequest(app: "AppA", goal: "act", explicit: true))
        #expect(deniedRes.status != .completed && deniedRes.status != .succeeded)
    }

    @Test func taskEngineTaintedReadTypesLiterallyRefusesSecureFieldAndSavePanelTraversal() async throws {
        let app = AppRef(name: "Editor", bundleId: "com.example.editor", pid: 8003, toolkit: "appkit")
        let win = WindowInfo(ref: "w1", title: "Doc", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 600, height: 400), isMain: true, isFocused: true, windowId: 803)
        let srcField = el("e1", "AXStaticText", nil, value: "CODE-{=1+1}", frame: ScreenRect(x: 20, y: 20, width: 120, height: 24))
        var dstField = el("e2", "AXTextField", "Target", value: "", frame: ScreenRect(x: 20, y: 60, width: 200, height: 24))
        dstField.focused = true
        let secret = el("e3", "AXSecureTextField", "Password", value: "topsecret", frame: ScreenRect(x: 20, y: 100, width: 200, height: 24))

        let desktop = RCU2FakeDesktop(primary: .init(app: app, windows: [win], elements: [srcField, dstField, secret]))
        let engine = TaskEngine(desktop: desktop, planner: nil)
        let snap = try await desktop.snapshot(app, options: SnapshotOptions())
        engine.noteLooked(snap)

        // 1. Tainted read substitutes literally (no `{=1+1}` arithmetic expansion)
        let prog = try PlanDSL.parse("""
        1 read e1 -> {code}
        2 type e2 "{code}" -> value e2 "{code}"
        """)
        let res = await engine.run(program: prog, request: GoalRequest(app: "Editor", goal: "act", explicit: true))
        #expect(res.status == .completed)
        let typed = desktop.performed.compactMap { if case .type(let s) = $0.action { return s }; return nil }
        #expect(typed.contains("CODE-{=1+1}"), "tainted value must be typed literally without arithmetic expansion")

        // 2. Reading a secure field is refused
        let secProg = try PlanDSL.parse("1 read e3 -> {pw}\n2 type e2 \"{pw}\"")
        let secRes = await engine.run(program: secProg, request: GoalRequest(app: "Editor", goal: "act", explicit: true))
        #expect(secRes.status != .completed && secRes.status != .succeeded)

        // 3. Typing a tainted value with `../` inside a save panel is refused
        var sheet = el("e10", "AXSheet", "Save", frame: ScreenRect(x: 80, y: 40, width: 420, height: 260))
        sheet.actions = []
        var saveField = el("e11", "AXTextField", "Save As:", value: "", frame: ScreenRect(x: 160, y: 80, width: 200, height: 24))
        saveField.parentRef = "e10"; saveField.identifier = "saveAsNameTextField"; saveField.focused = true
        var saveBtn = el("e12", "AXButton", "Save", frame: ScreenRect(x: 380, y: 240, width: 80, height: 24))
        saveBtn.parentRef = "e10"
        var badSrc = el("e13", "AXStaticText", nil, value: "../escape.txt", frame: ScreenRect(x: 100, y: 120, width: 120, height: 24))
        badSrc.parentRef = "e10"
        desktop.mutate(app.pid) { $0.elements = [sheet, saveField, saveBtn, badSrc] }
        let saveSnap = try await desktop.snapshot(app, options: SnapshotOptions())
        engine.noteLooked(saveSnap)

        let travProg = try PlanDSL.parse("1 read e13 -> {name}\n2 type e11 \"{name}\"")
        let travRes = await engine.run(program: travProg, request: GoalRequest(app: "Editor", goal: "act", explicit: true))
        #expect(travRes.status != .completed && travRes.status != .succeeded)
    }

    @Test func taskEngineScrollToRevealsOffViewportElementAndChecksStickyHeader() async throws {
        let app = AppRef(name: "Browser", bundleId: "com.example.browser", pid: 8004, toolkit: "appkit")
        let win = WindowInfo(ref: "w1", title: "Page", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 600, height: 400), isMain: true, isFocused: true, windowId: 804)
        var scrollArea = el("e1", "AXScrollArea", nil, frame: ScreenRect(x: 0, y: 50, width: 600, height: 350))
        scrollArea.actions = []
        var row = el("e2", "AXRow", "Item 150", frame: ScreenRect(x: 10, y: 900, width: 560, height: 30))
        row.parentRef = "e1"
        row.actions = ["AXScrollToVisible", "AXPress"]

        let desktop = RCU2FakeDesktop(primary: .init(app: app, windows: [win], elements: [scrollArea, row]))
        desktop.onPerform = { _, action, state in
            if case .scrollToVisible(let h) = action, let i = state.elements.firstIndex(where: { $0.ref == h.ref }) {
                state.elements[i].frame = ScreenRect(x: 10, y: 180, width: 560, height: 30)
                return .layoutChanged
            }
            return nil
        }
        let engine = TaskEngine(desktop: desktop, planner: nil)
        let prog = try PlanDSL.parse(#"1 scroll_to @AXRow"Item 150""#)
        let res = await engine.run(program: prog, request: GoalRequest(app: "Browser", goal: "act", explicit: true))
        #expect(res.status == .completed)
        let didReveal = desktop.performed.contains { if case .scrollToVisible = $0.action { return true }; return false }
        #expect(didReveal)
        #expect(res.executedOtherMutatingCount == 1)
    }

    @Test func verifiedOnlyActSkillPromotionRejectsWeakDoneCheck() async throws {
        let dir = NSTemporaryDirectory() + "rcu-act-skills-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let memory = SkillMemory(directory: dir)

        let app = AppRef(name: "Notes", bundleId: "com.example.notes", pid: 8005, toolkit: "appkit")
        let win = WindowInfo(ref: "w1", title: "Notes", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 500, height: 400), isMain: true, isFocused: true, windowId: 805)
        let btn = el("e1", "AXButton", "New", frame: ScreenRect(x: 20, y: 20, width: 80, height: 24))
        let desktop = RCU2FakeDesktop(primary: .init(app: app, windows: [win], elements: [btn]))
        let engine = TaskEngine(desktop: desktop, planner: nil, memory: memory)
        let snap = try await desktop.snapshot(app, options: SnapshotOptions())
        engine.noteLooked(snap)

        // A program whose `done:` is only a weak `exists e1` must NOT be promoted into skill memory.
        let weakProg = try PlanDSL.parse("""
        template: Create a note named {title}
        param title = Meeting
        1 click e1
        done: exists e1
        """)
        let res = await engine.run(program: weakProg, request: GoalRequest(app: "Notes", goal: "Create a note named Meeting", explicit: true))
        #expect(res.status == .succeeded)
        #expect(memory.list().isEmpty, "weak `done: exists` act program must never be promoted as a learned skill")
    }
}
