import Foundation
import RCUCore
import RCUPaint

/// What a painting session needs from the painting app: state operations that verify their effect (and cache only
/// what they verified) and view commands. `CanvasOps` implements it through the app's GUI; tests use an in-memory app.
public protocol CanvasCapabilities: AnyObject, Sendable {
    var app: AppRef { get }
    var color: SRGB8? { get }
    var size: Double? { get }
    var layer: String? { get }
    func isSelected(_ name: String) -> Bool
    func invalidate()
    func forgetVisualTargets()
    func selectLayer(_ name: String) async throws
    func setColor(_ c: SRGB8) async throws
    func setBrushSize(_ px: Double) async throws
    func selectBrushTool() async throws
    func setSmoothingOff() async throws
    func deselect() async throws
    func fitToView() async throws
    func zoomTo100() async throws
    func zoomIn() async throws
    func pan(by delta: Point, viewport: ScreenRect) async throws
    func undo() async throws
    func layerNames() async throws -> [String]
    func allLayerNames() async throws -> [String]
    func renameLayer(_ old: String, to new: String) async throws
    func addLayer(named name: String) async throws
    func hideLayer(_ name: String) async throws
    func save(to path: String, document: CanvasOps.ExpectedDocument?) async throws
    func saveAgain(_ path: String, document: CanvasOps.ExpectedDocument?) async throws
}

extension CanvasOps: CanvasCapabilities {}
