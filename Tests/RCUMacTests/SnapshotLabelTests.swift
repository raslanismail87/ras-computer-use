import Testing
@testable import RCUMac
@testable import RCUCore

@Test func rowLabelsFixMislabeledFormFields() {
    var elements = [
        UIElement(ref: "e1", role: "AXStaticText", value: "Breite:", frame: ScreenRect(x: 761, y: 382, width: 39, height: 25), windowRef: "w1"),
        UIElement(ref: "e2", role: "AXIncrementor", title: "Breite:", value: "1500", frame: ScreenRect(x: 841, y: 382, width: 148, height: 25),
                  actions: ["AXIncrement"], windowRef: "w1"),
        UIElement(ref: "e3", role: "AXStaticText", value: "Höhe:", frame: ScreenRect(x: 761, y: 413, width: 36, height: 25), windowRef: "w1"),
        UIElement(ref: "e4", role: "AXIncrementor", title: "Auflösung:", value: "2000", frame: ScreenRect(x: 841, y: 413, width: 148, height: 25),
                  actions: ["AXIncrement"], windowRef: "w1"),
        UIElement(ref: "e5", role: "AXButton", frame: ScreenRect(x: 1200, y: 413, width: 40, height: 25), actions: ["AXPress"], windowRef: "w1"),
    ]
    AXSnapshotter.assignRowLabels(&elements)
    #expect(elements[1].rowLabel == nil)
    #expect(elements[3].rowLabel == "Höhe:")
    #expect(elements[3].names.contains("Höhe:") && elements[3].names.contains("Auflösung:"))
    #expect(elements[4].rowLabel == nil)
}

@Test func aTextInAnotherListLabelsNoRowBesideIt() {
    var elements = [
        UIElement(ref: "e1", role: "AXOutline", frame: ScreenRect(x: 400, y: 80, width: 200, height: 400), windowRef: "w1"),
        UIElement(ref: "e2", role: "AXRow", frame: ScreenRect(x: 400, y: 140, width: 200, height: 22), parentRef: "e1", windowRef: "w1"),
        UIElement(ref: "e3", role: "AXStaticText", value: "Shared", frame: ScreenRect(x: 430, y: 143, width: 60, height: 16), parentRef: "e2", windowRef: "w1"),
        UIElement(ref: "e4", role: "AXOutline", frame: ScreenRect(x: 620, y: 80, width: 600, height: 400), windowRef: "w1"),
        UIElement(ref: "e5", role: "AXRow", frame: ScreenRect(x: 620, y: 140, width: 600, height: 22), parentRef: "e4", windowRef: "w1"),
        UIElement(ref: "e6", role: "AXTextField", value: "draft.txt", frame: ScreenRect(x: 650, y: 141, width: 80, height: 20), actions: ["AXConfirm"],
                  parentRef: "e5", windowRef: "w1"),
        UIElement(ref: "e7", role: "AXStaticText", value: "Size:", frame: ScreenRect(x: 760, y: 143, width: 30, height: 16), parentRef: "e5", windowRef: "w1"),
        UIElement(ref: "e8", role: "AXButton", frame: ScreenRect(x: 800, y: 141, width: 40, height: 20), actions: ["AXPress"], parentRef: "e5", windowRef: "w1"),
    ]
    AXSnapshotter.assignRowLabels(&elements)
    #expect(elements[4].rowLabel == nil && elements[5].rowLabel == nil, "the sidebar's row names nothing in the file list")
    #expect(elements[7].rowLabel == "Size:", "a text still labels the control beside it in its own row")
}

@Test func rowLabelNamesOnlyTheControlRightOfIt() {
    var elements = [
        UIElement(ref: "e1", role: "AXStaticText", value: "Breite:", frame: ScreenRect(x: 761, y: 382, width: 39, height: 25), windowRef: "w1"),
        UIElement(ref: "e2", role: "AXIncrementor", value: "1500", frame: ScreenRect(x: 810, y: 382, width: 100, height: 25),
                  actions: ["AXIncrement"], windowRef: "w1"),
        UIElement(ref: "e3", role: "AXComboBox", value: "Pixel (px)", frame: ScreenRect(x: 920, y: 382, width: 90, height: 25),
                  actions: ["AXPress"], windowRef: "w1"),
    ]
    AXSnapshotter.assignRowLabels(&elements)
    #expect(elements[1].rowLabel == "Breite:")
    #expect(elements[2].rowLabel == nil)
}

@Test func rendererShowsUnlabeledElementsWithGeometry() {
    let snap = Snapshot(id: 1, app: AppRef(name: "Editor", bundleId: "com.example.editor", pid: 1),
                        windows: [WindowInfo(ref: "w1", title: "Doc", role: "AXWindow", frame: ScreenRect(x: 0, y: 33, width: 800, height: 600), isMain: true, isFocused: true)],
                        elements: [
                            UIElement(ref: "e1", role: "AXGroup", frame: ScreenRect(x: 244, y: 63, width: 14, height: 14), actions: ["AXPress"], depth: 1, windowRef: "w1"),
                            UIElement(ref: "e2", role: "AXTextField", value: "#5a2442", frame: ScreenRect(x: 300, y: 400, width: 120, height: 24), depth: 1,
                                      windowRef: "w1", nearbyLabel: "Farbname:"),
                        ], focusedRef: nil, truncated: false, durationMs: 1)
    let text = ObservationRenderer().render(snap)
    #expect(text.contains("e1 AXGroup @244,63 14×14 [press]"))
    #expect(text.contains("e2 AXTextField \"Farbname:\"(label) value=\"#5a2442\""))
    #expect(text.contains("window w1 \"Doc\" focused main"))
}
