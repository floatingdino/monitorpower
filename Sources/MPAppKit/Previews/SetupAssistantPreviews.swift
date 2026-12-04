import CoreGraphics
import Foundation
import SwiftUI

/// Pretends one device is hogged (previews of the checklist's hog-mode problem).
struct PreviewHogConditions: DeviceConditionProviding {
    var hogged: [String: HogModeOwner] = [:]
    func hogModeOwner(uid: String) -> HogModeOwner? { hogged[uid] }
}

/// Offscreen renders of the first-run setup assistant (T33), called from `PreviewRenderer.renderAll`.
@MainActor
enum SetupAssistantPreviews {
    /// Names of the files written (without extension).
    static let names = ["setup-1-subject", "setup-2-microphone", "setup-3-output", "setup-4-measure",
                        "setup-4-nomic-speakers", "setup-4-headphones-dark", "menu-empty", "menu-empty-dark"]

    /// Returns problems (empty when every scene reached its expected state).
    static func render(app: AppModel, save: (String, AnyView, CGSize, Bool) -> Void) -> [String] {
        var problems: [String] = []
        let size = CGSize(width: 620, height: 640)
        // Speakers + calibrated mic on the interface (the wizard preview assigned a cal file to its input).
        let m = app.makeSetupAssistant(conditions: NoDeviceConditions())
        m.subject = .speakers
        save("setup-1-subject", AnyView(SetupAssistantView(model: m)), size, false)
        m.next()
        m.micAnswer = .micWithCalibration
        m.inputUID = PreviewDevices.interface.uid
        save("setup-2-microphone", AnyView(SetupAssistantView(model: m)), size, false)
        m.next()
        save("setup-3-output", AnyView(SetupAssistantView(model: m)), size, false)
        m.next()
        save("setup-4-measure", AnyView(SetupAssistantView(model: m)), CGSize(width: 620, height: 820), false)
        if m.destination != .measure || m.step != .summary { problems.append("setup assistant: measure route not reached") }

        // Speakers, no mic yet, and another app holding the interface exclusively.
        let hog = app.makeSetupAssistant(conditions: PreviewHogConditions(
            hogged: [PreviewDevices.interface.uid: HogModeOwner(pid: 4242, appName: "Example DAW")]))
        hog.subject = .speakers
        hog.micAnswer = .noMic
        hog.goTo(.summary)
        save("setup-4-nomic-speakers", AnyView(SetupAssistantView(model: hog)), CGSize(width: 620, height: 820), false)
        if !hog.readiness.contains(where: { $0.kind == .output && $0.state == .problem }) {
            problems.append("setup assistant: hog-mode problem not shown")
        }

        // Headphones on the laptop's headphone jack, no mic (AutoEq path), dark mode.
        let hp = app.makeSetupAssistant(conditions: NoDeviceConditions())
        hp.subject = .headphones
        hp.micAnswer = .noMic
        hp.outputUID = PreviewDevices.laptop.uid
        hp.goTo(.summary)
        save("setup-4-headphones-dark", AnyView(SetupAssistantView(model: hp)), CGSize(width: 620, height: 760), true)
        if hp.destination != .noMicHeadphones { problems.append("setup assistant: headphone route not reached") }

        // The menu's empty state (T54): the current output without a profile. The assignments are put back afterwards.
        let savedAssignments = app.assignments
        app.dismissIntro()   // only shows before the first-run explanation was acknowledged (tests)
        app.error = nil
        app.updateAssignments { t in
            t.defaultProfileID = nil
            if let out = app.currentOutput { t.assign(nil, to: out.match(dataSourceOnly: out.dataSource != nil)) }
        }
        if !app.showsEmptyState { problems.append("menu: empty state not shown for an output without a profile") }
        save("menu-empty", AnyView(MenuBarView(model: app)), CGSize(width: 340, height: 420), false)
        save("menu-empty-dark", AnyView(MenuBarView(model: app)), CGSize(width: 340, height: 420), true)
        app.updateAssignments { $0 = savedAssignments }
        return problems
    }
}
