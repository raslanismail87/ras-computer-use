import CoreGraphics
import Foundation
import Testing
@testable import RCUCore
@testable import RCUMac

private func solidImage(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8, scale: Double = 1) -> CapturedImage {
    var pixels = [UInt8](repeating: 255, count: width * height * 4)
    for i in stride(from: 0, to: pixels.count, by: 4) {
        pixels[i] = r
        pixels[i + 1] = g
        pixels[i + 2] = b
        pixels[i + 3] = 255
    }
    return CapturedImage(width: width, height: height, pixels: pixels, origin: ScreenPoint(x: 0, y: 0), scale: scale)
}

private func darkModeButtonImage(width: Int = 200, height: Int = 120, rect: ScreenRect = ScreenRect(x: 50, y: 30, width: 64, height: 28)) -> CapturedImage {
    // Blender/Krita-like dark theme: #303030 button over #1d1d1d background (Δluma = 19).
    var img = solidImage(width: width, height: height, r: 0x1D, g: 0x1D, b: 0x1D)
    let x0 = max(0, Int(rect.minX)), x1 = min(width, Int(rect.maxX))
    let y0 = max(0, Int(rect.minY)), y1 = min(height, Int(rect.maxY))
    for y in y0..<y1 {
        for x in x0..<x1 {
            let idx = (y * width + x) * 4
            img.pixels[idx] = 0x30
            img.pixels[idx + 1] = 0x30
            img.pixels[idx + 2] = 0x30
            img.pixels[idx + 3] = 255
        }
    }
    return img
}

@Suite struct RCU2MacTests {
    // MARK: - VisualMark 16x16 patch & NCC

    @Test func visualMarkPatchAndNCCProperties() {
        let base = darkModeButtonImage()
        let btn = ScreenRect(x: 50, y: 30, width: 64, height: 28)

        // Subtle dark-mode control (#303030 on #1d1d1d) still produces a high-contrast normalized patch.
        let pDark = VisualMark.patch16x16(from: base, rect: btn)
        #expect(pDark.count == 256)
        #expect(Set(pDark).count > 1, "dark-mode #303030 on #1d1d1d border must not collapse to a flat patch")
        #expect(VisualMark.ncc(pDark, pDark) >= 0.999)

        // Uniform brightness shift preserves NCC >= 0.95.
        var shifted = base
        for i in stride(from: 0, to: shifted.pixels.count, by: 4) {
            shifted.pixels[i] = UInt8(min(255, Int(shifted.pixels[i]) + 25))
            shifted.pixels[i + 1] = UInt8(min(255, Int(shifted.pixels[i + 1]) + 25))
            shifted.pixels[i + 2] = UInt8(min(255, Int(shifted.pixels[i + 2]) + 25))
        }
        let pShifted = VisualMark.patch16x16(from: shifted, rect: btn)
        #expect(VisualMark.ncc(pDark, pShifted) >= 0.95)

        // Replacing the dark-mode button with flat background drops NCC to 0 (< 0.85 staleness threshold).
        let flatBg = solidImage(width: 200, height: 120, r: 0x1D, g: 0x1D, b: 0x1D)
        let pFlat = VisualMark.patch16x16(from: flatBg, rect: btn)
        #expect(VisualMark.ncc(pDark, pFlat) == 0.0)

        // Inverting foreground/background flips NCC strongly negative.
        var inverted = solidImage(width: 200, height: 120, r: 0x30, g: 0x30, b: 0x30)
        for y in 30..<58 {
            for x in 50..<114 {
                let idx = (y * 200 + x) * 4
                inverted.pixels[idx] = 0x1D
                inverted.pixels[idx + 1] = 0x1D
                inverted.pixels[idx + 2] = 0x1D
            }
        }
        let pInv = VisualMark.patch16x16(from: inverted, rect: btn)
        #expect(VisualMark.ncc(pDark, pInv) < -0.8)

        // Flat patch matching & length-mismatch edge cases.
        #expect(VisualMark.ncc([UInt8](repeating: 128, count: 256), [UInt8](repeating: 132, count: 256)) == 1.0)
        #expect(VisualMark.ncc([UInt8](repeating: 128, count: 256), [UInt8](repeating: 160, count: 256)) == 0.0)
        #expect(VisualMark.ncc([1, 2, 3], [1, 2]) == 0.0)
    }

    // MARK: - KeyMap & Toolkit pure helpers

    @Test func keyMapModifierFlagsAndSyntheticStrokeMapping() {
        #expect(KeyMap.modifier(named: "cmd") == .command)
        #expect(KeyMap.modifier(named: "command") == .command)
        #expect(KeyMap.modifier(named: "shift") == .shift)
        #expect(KeyMap.modifier(named: "opt") == .option)
        #expect(KeyMap.modifier(named: "alt") == .option)
        #expect(KeyMap.modifier(named: "ctrl") == .control)
        #expect(KeyMap.modifier(named: "fn") == .function)
        #expect(KeyMap.modifier(named: "space") == nil)

        let flags = KeyMap.flags([.command, .shift, .option])
        #expect(flags.contains(.maskCommand))
        #expect(flags.contains(.maskShift))
        #expect(flags.contains(.maskAlternate))
        #expect(!flags.contains(.maskControl))

        // Synthetic keyboard layout (no live TIS dependency): verify Command shortcut fallback & remapping.
        let chars: [Character: KeyMap.Stroke] = ["y": KeyMap.Stroke(keyCode: 6, modifiers: [])]
        let cuts: [Character: KeyMap.Stroke] = ["s": KeyMap.Stroke(keyCode: 1, modifiers: [])]
        let cmdKeys: [Character: KeyMap.Stroke] = ["z": KeyMap.Stroke(keyCode: 16, modifiers: [])]

        let cmdZ = KeyMap.stroke(for: KeyCombo(key: "z", modifiers: [.command]), characters: chars, shortcuts: cuts, commandKeys: cmdKeys)
        #expect(cmdZ?.keyCode == 16 && cmdZ?.modifiers == [.command])
        let cmdS = KeyMap.stroke(for: KeyCombo(key: "s", modifiers: [.command]), characters: chars, shortcuts: cuts, commandKeys: cmdKeys)
        #expect(cmdS?.keyCode == 1 && cmdS?.modifiers == [.command])
        let plainS = KeyMap.stroke(for: KeyCombo(key: "s", modifiers: []), characters: chars, shortcuts: cuts, commandKeys: cmdKeys)
        #expect(plainS == nil, "shortcut-only key must not be used for plain typing")
    }

    @Test func toolkitClassificationIsStableAndHollowContentDetectsEmptyWebArea() {
        let selfPid = ProcessInfo.processInfo.processIdentifier
        let first = Toolkit.of(pid: selfPid)
        let second = Toolkit.of(pid: selfPid)
        #expect(first == second)

        let app = AppRef(name: "Browser", bundleId: "com.example.browser", pid: selfPid, toolkit: "chromium")
        let win = WindowInfo(ref: "w1", title: "Page", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 1000, height: 700), isMain: true, isFocused: true, windowId: 1)
        let hollowWeb = UIElement(ref: "e1", role: "AXWebArea", frame: ScreenRect(x: 0, y: 80, width: 1000, height: 620), depth: 1, windowRef: "w1")
        let snap = Snapshot(id: 1, app: app, windows: [win], elements: [hollowWeb], focusedRef: nil, truncated: false, unanswered: false, durationMs: 0.1)
        #expect(MacDesktop.hollowContent(snap))
    }

    // MARK: - Overlay geometry & rendering

    @Test func renderOverlayPreservesDimensionsAndDrawsGridAndMarks() {
        let desktop = MacDesktop()
        let base = solidImage(width: 200, height: 120, r: 0x1D, g: 0x1D, b: 0x1D)
        let winFrame = ScreenRect(x: 0, y: 0, width: 200, height: 120)
        let mark = VisualMark(
            ref: "m1",
            windowId: 1,
            windowFrame: winFrame,
            normalizedRect: ScreenRect(x: 0.25, y: 0.25, width: 0.30, height: 0.25),
            patchHash: VisualMark.patch16x16(from: darkModeButtonImage(), rect: ScreenRect(x: 50, y: 30, width: 60, height: 30)),
            ocrText: "Export"
        )

        let none = desktop.renderOverlay(base, overlay: .none, marks: [mark], normalizedRegion: nil)
        #expect(none.width == base.width && none.height == base.height)
        #expect(none.pixels == base.pixels)

        let grid = desktop.renderOverlay(base, overlay: .grid, marks: [], normalizedRegion: nil)
        #expect(grid.width == base.width && grid.height == base.height)
        #expect(grid.pixels.count == base.pixels.count)
        #expect(grid.pixels != base.pixels, "grid overlay must render visible grid lines onto the image copy")

        let marksOnly = desktop.renderOverlay(base, overlay: .marks, marks: [mark], normalizedRegion: nil)
        #expect(marksOnly.width == base.width && marksOnly.height == base.height)
        #expect(marksOnly.pixels != base.pixels, "marks overlay must draw numbered mark boxes")

        let both = desktop.renderOverlay(base, overlay: .gridAndMarks, marks: [mark], normalizedRegion: nil)
        #expect(both.width == base.width && both.height == base.height)
        #expect(both.pixels != base.pixels)
    }
}
