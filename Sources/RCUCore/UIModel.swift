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

    /// The most human-meaningful name of the element, in the app's UI language.
    public var label: String? {
        for candidate in [title, description, placeholder, nearbyLabel] {
            if let c = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty { return c }
        }
        return nil
    }

    /// Every name an element may be referred to by (label, title, description, placeholder, nearby and row labels).
    public var names: [String] {
        [title, description, placeholder, nearbyLabel, rowLabel, identifier, visibleText].compactMap { $0 }.filter { !$0.isEmpty }
    }

    public var isInteractive: Bool {
        !actions.isEmpty || UIElement.interactiveRoles.contains(role)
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
    public var allWindows: Bool
    public var maxElements: Int
    public var maxDepth: Int

    public init(allWindows: Bool = true, maxElements: Int = 1500, maxDepth: Int = 40) {
        self.allWindows = allWindows
        self.maxElements = maxElements
        self.maxDepth = maxDepth
    }
}

public struct Snapshot: Codable, Sendable {
    public var id: UInt64
    public var app: AppRef
    public var windows: [WindowInfo]
    public var elements: [UIElement]
    public var focusedRef: String?
    public var truncated: Bool
    public var durationMs: Double
    public var capturedAt: Date

    public init(id: UInt64, app: AppRef, windows: [WindowInfo], elements: [UIElement], focusedRef: String?,
                truncated: Bool, durationMs: Double, capturedAt: Date = Date()) {
        self.id = id
        self.app = app
        self.windows = windows
        self.elements = elements
        self.focusedRef = focusedRef
        self.truncated = truncated
        self.durationMs = durationMs
        self.capturedAt = capturedAt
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
