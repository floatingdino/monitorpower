import CoreGraphics
import Foundation
import MPCurves
import SwiftUI

/// Offscreen renders of the target curve editor (T48), called from `PreviewRenderer.renderAll` after the wizard preview
/// saved a measured profile: the Harman-style target opened from that profile (measurement and predicted refit behind
/// it, a node selected, correction limited to 30 Hz–16 kHz) in light and dark, and a new target from flat.
@MainActor
enum TargetEditorPreviews {
    static let names = ["target-editor-profile", "target-editor-profile-dark", "target-editor-flat-dark"]

    /// Returns problems (empty when every scene reached its expected state).
    static func render(app: AppModel, save: (String, AnyView, CGSize, Bool) -> Void) async -> [String] {
        var problems: [String] = []
        let size = CGSize(width: 820, height: 700)
        let measured = app.profiles.first { $0.measurements.first != nil && $0.refitUnavailableReason == nil }
        if measured == nil { problems.append("target editor: no measured profile to open from") }
        let m = TargetEditorModel(app: app, targetID: TargetCurve.harmanInRoom.id, profileID: measured?.id)
        if let i = m.nodes.indices.dropFirst(2).first {
            m.selection = i
            m.nudgeLevel(up: true, step: .coarse)
        }
        m.setLimit(enabled: true, lowHz: 30, highHz: 16_000)
        await m.updatePrediction()
        if measured != nil, m.prediction == nil { problems.append("target editor: no prediction (\(m.predictionProblem ?? "-"))") }
        save("target-editor-profile", AnyView(TargetEditorView(model: m, onClose: {})), size, false)
        save("target-editor-profile-dark", AnyView(TargetEditorView(model: m, onClose: {})), size, true)
        let flat = TargetEditorModel(app: app, targetID: nil)
        flat.addNode(frequency: 80, levelDB: 4)
        save("target-editor-flat-dark", AnyView(TargetEditorView(model: flat, onClose: {})), size, true)
        return problems
    }
}
