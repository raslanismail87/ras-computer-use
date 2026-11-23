import Foundation

public struct AppRef: Codable, Hashable, Sendable {
    public var name: String
    public var bundleId: String?
    public var pid: Int32
    public var version: String?
    /// "appkit", "qt", "electron" or "other" — a hint for planners (value writes are often ignored outside AppKit).
    public var toolkit: String?

    public init(name: String, bundleId: String?, pid: Int32, version: String? = nil, toolkit: String? = nil) {
        self.name = name
        self.bundleId = bundleId
        self.pid = pid
        self.version = version
        self.toolkit = toolkit
    }
}

public struct UIElement: Codable, Hashable, Sendable {
    public var ref: String
    public var role: String
    public var subrole: String?
    public var title: String?
    public var value: String?
    public var description: String?
    public var identifier: String?
    public var placeholder: String?
    public var frame: ScreenRect?
    public var enabled: Bool
    public var focused: Bool
    public var selected: Bool
    public var actions: [String]
    public var depth: Int
    public var parentRef: String?
    public var windowRef: String?
    public var nearbyLabel: String?
    /// The static text immediately left of the element on the same row (catches mislabeled form fields).
    public var rowLabel: String?
    public var childCount: Int
    /// Rows of a large collection left out because they are scrolled out of view.
    public var hiddenRows: Int?
    /// Text drawn inside the control but not exposed to accessibility (read by OCR), e.g. Qt slider captions.
    public var visibleText: String?
    /// The tooltip, kept only for an element that carries no name of its own.
    public var help: String?
    /// Zero-based row and column of a table cell; a row or column element carries its own index. Where the app states
    /// none, a walk fills them in from the rows it read and the cells' places on screen.
    public var row: Int?
    public var column: Int?
    /// No table has this many rows or columns: a larger number an app states (NSNotFound for a row no longer in its
    /// table) is no index.
    public static let indexLimit = 10_000_000
    /// The range of a slider, stepper or scroll bar, and its direction ("horizontal" or "vertical").
    public var minValue: Double?
    public var maxValue: Double?
    public var orientation: String?

    public init(ref: String, role: String, subrole: String? = nil, title: String? = nil, value: String? = nil,
                description: String? = nil, identifier: String? = nil, placeholder: String? = nil, frame: ScreenRect? = nil,
                enabled: Bool = true, focused: Bool = false, selected: Bool = false, actions: [String] = [],
                depth: Int = 0, parentRef: String? = nil, windowRef: String? = nil, nearbyLabel: String? = nil,
                rowLabel: String? = nil, childCount: Int = 0) {
        self.ref = ref
        self.role = role
        self.subrole = subrole
        self.title = title
        self.value = value
        self.description = description
        self.identifier = identifier
        self.placeholder = placeholder
        self.frame = frame
        self.enabled = enabled
        self.focused = focused
        self.selected = selected
        self.actions = actions
        self.depth = depth
        self.parentRef = parentRef
        self.windowRef = windowRef
        self.nearbyLabel = nearbyLabel
        self.rowLabel = rowLabel
        self.childCount = childCount
    }

    /// The most human-meaningful name of the element, in the app's UI language. The tooltip is the last resort.
    public var label: String? {
        for candidate in [title, description, placeholder, nearbyLabel, help] {
            if let c = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty { return c }
        }
        return nil
    }

    /// The name the element states itself (title, description or placeholder), not one found beside it or in its tooltip.
    public var ownName: String? {
        for candidate in [title, description, placeholder] {
            if let c = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty { return c }
        }
        return nil
    }

    /// Every name an element may be referred to by (label, title, description, placeholder, nearby and row labels).
    public var names: [String] {
        [title, description, placeholder, nearbyLabel, rowLabel, identifier, visibleText, help].compactMap { $0 }.filter { !$0.isEmpty }
    }

    public var isInteractive: Bool {
        actions.contains { !UIElement.passiveActions.contains($0) } || UIElement.interactiveRoles.contains(role)
    }

    /// Actions nearly every element offers (its context menu, scrolling it into view): they make no control of it.
    public static let passiveActions: Set<String> = ["AXShowMenu", "AXScrollToVisible"]

    /// This element with the state a single re-read of it returned. What the walk derived from the element's
    /// surroundings stays: its ref, place in the tree, labels found beside it, actions, OCR text, and the row and
    /// column it worked out for a cell whose app states none.
    public func refreshed(from fresh: UIElement) -> UIElement {
        var out = self
        out.role = fresh.role
        out.subrole = fresh.subrole
        out.title = fresh.title
        out.value = fresh.value
        out.description = fresh.description
        out.identifier = fresh.identifier
        out.placeholder = fresh.placeholder
        out.help = fresh.help
        out.frame = fresh.frame
        out.enabled = fresh.enabled
        out.focused = fresh.focused
        out.selected = fresh.selected
        out.row = fresh.row ?? row
        out.column = fresh.column ?? column
        out.minValue = fresh.minValue
        out.maxValue = fresh.maxValue
        out.orientation = fresh.orientation
        return out
    }

    public static let interactiveRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXComboBox", "AXTextField",
        "AXTextArea", "AXSlider", "AXIncrementor", "AXLink", "AXMenuItem", "AXTab", "AXDisclosureTriangle",
        "AXSearchField", "AXSecureTextField", "AXCell", "AXRow", "AXSwitch", "AXColorWell", "AXDateField",
    ]
}

public struct WindowInfo: Codable, Hashable, Sendable {
    public var ref: String
    public var title: String
    public var role: String
    public var subrole: String?
    public var frame: ScreenRect?
    public var isMain: Bool
    public var isFocused: Bool
    public var windowId: UInt32?
    /// False when the snapshot lists the window without its elements (another document behind the focused one).
    public var walked: Bool = true
    /// Where the window server has the window when it is not plainly on screen; nil when it is (or nothing is known).
    public var placement: Placement?

    public enum Placement: String, Codable, Hashable, Sendable {
        /// On a Space the person is not on: input needs the app brought to the front.
        case otherSpace
        /// On screen, but the app lists no windows to accessibility (the snapshot took it from the window server).
        case unlisted
        /// Listed by accessibility but not shown: a panel hidden while its app is inactive, or a minimized window.
        case hidden
    }

    public init(ref: String, title: String, role: String, subrole: String? = nil, frame: ScreenRect? = nil,
                isMain: Bool = false, isFocused: Bool = false, windowId: UInt32? = nil) {
        self.ref = ref
        self.title = title
        self.role = role
        self.subrole = subrole
        self.frame = frame
        self.isMain = isMain
        self.isFocused = isFocused
        self.windowId = windowId
    }
}

public struct MenuCommand: Codable, Hashable, Sendable {
    public var path: [String]
    public var enabled: Bool
    public var shortcut: String?
    public var checked: Bool
    /// An Option-key alternate (hidden until a modifier is held); pressing it through accessibility usually does nothing.
    public var alternate: Bool
    /// The enabled state and check mark were read before the app was last used and may have changed since.
    public var stale: Bool = false

    public init(path: [String], enabled: Bool = true, shortcut: String? = nil, checked: Bool = false, alternate: Bool = false) {
        self.path = path
        self.enabled = enabled
        self.shortcut = shortcut
        self.checked = checked
        self.alternate = alternate
    }

    public var displayPath: String { path.joined(separator: " › ") }
}

public struct SnapshotOptions: Sendable, Hashable {
    /// List every window of the app (false: the focused one alone).
    public var allWindows: Bool
    /// How many elements to read; 0 lists the windows without reading any element.
    public var maxElements: Int
    public var maxDepth: Int
    /// Read the elements of every listed window. Otherwise the focused window, the main window, dialogs and panels are
    /// read, and the app's other document windows are listed by their header (`WindowInfo.walked` is false).
    public var walkAllWindows: Bool

    public init(allWindows: Bool = true, maxElements: Int = 1500, maxDepth: Int = 40, walkAllWindows: Bool = false) {
        self.allWindows = allWindows
        self.maxElements = maxElements
        self.maxDepth = maxDepth
        self.walkAllWindows = walkAllWindows
    }
}

public struct Snapshot: Codable, Sendable {
    public var id: UInt64
    public var app: AppRef
    public var windows: [WindowInfo]
    public var elements: [UIElement]
    public var focusedRef: String?
    /// The snapshot does not hold everything the app shows: the walk stopped at the element limit, or part of the app
    /// did not answer in time. What is missing from it is then no proof of absence.
    public var truncated: Bool
    /// Part of the app did not answer in time (it was busy): `truncated` is set too, and an empty window list or a
    /// missing element says nothing about what the app shows. The walk asks such an app nothing more.
    public var unanswered: Bool
    public var durationMs: Double
    public var capturedAt: Date

    public init(id: UInt64, app: AppRef, windows: [WindowInfo], elements: [UIElement], focusedRef: String?,
                truncated: Bool, unanswered: Bool = false, durationMs: Double, capturedAt: Date = Date()) {
        self.id = id
        self.app = app
        self.windows = windows
        self.elements = elements
        self.focusedRef = focusedRef
        self.truncated = truncated || unanswered
        self.unanswered = unanswered
        self.durationMs = durationMs
        self.capturedAt = capturedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, app, windows, elements, focusedRef, truncated, unanswered, durationMs, capturedAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let unanswered = try c.decodeIfPresent(Bool.self, forKey: .unanswered) ?? false
        self.init(id: try c.decode(UInt64.self, forKey: .id), app: try c.decode(AppRef.self, forKey: .app),
                  windows: try c.decode([WindowInfo].self, forKey: .windows), elements: try c.decode([UIElement].self, forKey: .elements),
                  focusedRef: try c.decodeIfPresent(String.self, forKey: .focusedRef), truncated: try c.decode(Bool.self, forKey: .truncated),
                  unanswered: unanswered, durationMs: try c.decode(Double.self, forKey: .durationMs),
                  capturedAt: try c.decode(Date.self, forKey: .capturedAt))
    }

    public func element(_ ref: String) -> UIElement? { elements.first { $0.ref == ref } }
    public func window(_ ref: String) -> WindowInfo? { windows.first { $0.ref == ref } }
}

public struct TextBox: Codable, Hashable, Sendable {
    public var text: String
    public var frame: ScreenRect
    public var confidence: Double

    public init(text: String, frame: ScreenRect, confidence: Double) {
        self.text = text
        self.frame = frame
        self.confidence = confidence
    }
}
