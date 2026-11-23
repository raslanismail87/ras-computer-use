import Foundation
@testable import RCUCore

/// A desktop that reads like the native one where the plain fake does not: a window-list read shows only the focused
/// window and says it was cut short, a focused-window read shows that window alone, one element can be read again by
/// itself (in full, where a snapshot shortens a long value), and every read is counted.
final class ProbeDesktop: DesktopIO, @unchecked Sendable {
    let base: FakeDesktop
    init(_ base: FakeDesktop = FakeDesktop()) { self.base = base }
    private let lock = NSLock()
    private var taken: [SnapshotOptions] = []
    private var reread = 0
    /// Whether single elements can be read again (the native desktop can; the plain fake cannot).
    var rereads = true
    /// What a re-read reports for a ref instead of the element's current state: an element object the app has replaced.
    var stale: [String: UIElement] = [:]
    /// Snapshot ids whose elements can still be read; nil keeps every snapshot readable.
    var retained: Int?
    /// Called after each snapshot with the number taken so far (the app changing right after it was observed).
    var afterSnapshot: (@Sendable (Int) -> Void)?
    /// A snapshot shows at most this much of a value, as the native one does; a re-read shows all of it.
    var valueLimit: Int?
    /// No pixel watch can be started (no screen recording permission).
    var watchFails = false
    /// The app does not answer accessibility reads in time: a snapshot lists no window and no element and says it is
    /// incomplete, as the native one does when the window list stalls.
    var unanswered = false
    /// A window-list read fails outright.
    var listFails = false
    /// A read at the default element limit holds only this many elements and says it was cut; a wider read holds all
    /// of them unless `cutsWide`.
    var cut: Int?
    var cutsWide = false
    /// What a file's stamp reads, in place of the plain fake's.
    var stamp: (@Sendable (String) -> FileStamp?)?

    var app: AppRef { base.app }
    var snapshots: [SnapshotOptions] { lock.withLock { taken } }
    /// Walks of every window's elements.
    var walks: Int { snapshots.filter { $0.allWindows && $0.maxElements > 0 }.count }
    var rereadCount: Int { lock.withLock { reread } }
    private var latestId: UInt64 = 0

    func frontmostApp() async -> AppRef? { await base.frontmostApp() }
    func resolveApp(_ query: String?) async throws -> AppRef { try await base.resolveApp(query) }
    func launch(_ query: String) async throws -> AppRef { try await base.launch(query) }
    func activate(_ app: AppRef) async throws { try await base.activate(app) }

    func snapshot(_ app: AppRef, options: SnapshotOptions) async throws -> Snapshot {
        if listFails, options.maxElements == 0 {
            lock.withLock { taken.append(options) }
            throw DesktopError.failed("the window list could not be read")
        }
        var s = try await base.snapshot(app, options: options)
        let count: Int = lock.withLock { taken.append(options); latestId = s.id; return taken.count }
        afterSnapshot?(count)
        if unanswered {
            s.windows = []
            s.elements = []
            s.truncated = true
            return s
        }
        if let cut, options.maxElements > 0, options.maxElements <= SnapshotOptions().maxElements || cutsWide, s.elements.count > cut {
            s.elements = Array(s.elements.prefix(cut))
            s.truncated = true
        }
        if let valueLimit {
            for i in s.elements.indices where (s.elements[i].value?.count ?? 0) > valueLimit {
                s.elements[i].value = String(s.elements[i].value!.prefix(valueLimit)) + "…"
            }
        }
        let front = s.windows.first(where: \.isFocused) ?? s.windows.first
        if options.maxElements == 0, let front {
            s.windows = [front]
            s.truncated = true
        } else if !options.allWindows, let front {
            s.windows = [front]
            s.elements = s.elements.filter { $0.windowRef == front.ref }
        }
        return s
    }

    /// Fails like the native desktop when an action names an element of a snapshot it no longer keeps.
    private func check(_ action: PrimitiveAction) throws {
        guard let retained else { return }
        let handle: ElementHandle? = {
            switch action {
            case .press(let h), .setValue(let h, _), .focus(let h), .raise(let h): return h
            default: return nil
            }
        }()
        let latest = lock.withLock { latestId }
        if let handle, handle.snapshotId + UInt64(retained) <= latest { throw DesktopError.elementGone("snapshot \(handle.snapshotId) is no longer kept") }
    }

    /// Whether a re-read says if the element has keyboard focus (a single attribute read may not).
    var rereadsFocus = true
    /// Whether the focused element can be read by itself.
    var readsFocus = true

    func refresh(_ handle: ElementHandle, app: AppRef) async -> UIElement? {
        guard rereads else { return nil }
        lock.withLock { reread += 1 }
        var el = stale[handle.ref] ?? base.state.elements.first { $0.ref == handle.ref }
        if !rereadsFocus { el?.focused = false }
        return el
    }

    func focusedElement(_ app: AppRef) async -> UIElement? {
        guard rereads, readsFocus else { return nil }
        lock.withLock { reread += 1 }
        return base.state.elements.first(where: \.focused)
    }

    func menuIndex(_ app: AppRef) async throws -> [MenuCommand] { try await base.menuIndex(app) }
    func capture(_ target: CaptureTarget) async throws -> CapturedImage { try await base.capture(target) }
    func encodeJPEG(_ image: CapturedImage, maxSide: Int, quality: Double) throws -> Data { try base.encodeJPEG(image, maxSide: maxSide, quality: quality) }
    func ocr(_ region: ScreenRect, in app: AppRef?) async throws -> [TextBox] { try await base.ocr(region, in: app) }
    func events(for app: AppRef) async -> AsyncStream<UIEvent> { await base.events(for: app) }
    func watchRegion(_ rect: ScreenRect) async throws -> any RegionWatch {
        if watchFails { throw DesktopError.permissionMissing("screen recording") }
        return try await base.watchRegion(rect)
    }

    func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference) async throws -> ActionOutcome {
        try check(action)
        return try await base.perform(action, on: app, preference: preference)
    }

    func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference, window: UInt32?) async throws -> ActionOutcome {
        try check(action)
        return try await base.perform(action, on: app, preference: preference, window: window)
    }

    func fileExists(_ path: String) -> Bool { base.fileExists(path) }
    func fileStamp(_ path: String) -> FileStamp? { stamp.map { $0(path) } ?? base.fileStamp(path) }
    func textStyle(_ app: AppRef, element: ElementHandle?, text: String) async throws -> TextStyle { try await base.textStyle(app, element: element, text: text) }
}

extension WaitHub {
    convenience init(_ desktop: DesktopIO, checker: ScreenChecker? = nil) {
        self.init(desktop: desktop, resolver: Resolver(desktop: desktop, grounder: nil), checker: checker)
    }
}
