import CoreGraphics
import Foundation
import MPProfile
import SwiftUI

/// Offscreen renders of the hearing UI (HL3): the Options → Settings row (not set up / set up), the setup sheet (both
/// ears, same for both ears, notch on; one dark) and the popover with the "+ hearing" legend tag. Needs a profile on
/// the current output for the popover scene. Leaves `app.hearing.settings` as it found them.
@MainActor
enum HearingPreviews {
    static let names = ["hearing-settings-off", "hearing-settings-on", "hearing-sheet-both-ears", "hearing-sheet-same",
                        "hearing-sheet-notch", "hearing-sheet-notch-dark", "menu-hearing"]

    /// A typical age-related sloping loss, right ear a little worse, 3 kHz not tested on the right.
    static let sample: HearingSettings = {
        let l: [Double: Double] = [250: 10, 500: 15, 1_000: 20, 2_000: 35, 3_000: 45, 4_000: 55, 6_000: 60, 8_000: 65]
        let r: [Double: Double] = [250: 15, 500: 15, 1_000: 25, 2_000: 40, 4_000: 60, 6_000: 65, 8_000: 70]
        return HearingSettings(enabled: true, left: Audiogram(thresholds: l), right: Audiogram(thresholds: r))
    }()

    /// Returns problems (empty when every scene reached its expected state).
    static func render(app: AppModel, save: (String, AnyView, CGSize, Bool) -> Void) -> [String] {
        var problems: [String] = []
        let hearing = app.hearing
        let original = hearing.settings
        defer { hearing.settings = original }
        let rowSize = CGSize(width: 660, height: 130)
        let sheetSize = CGSize(width: 620, height: 640)
        func row() -> AnyView {
            AnyView(Form { HearingSettingsSection(hearing: hearing) }.formStyle(.grouped).frame(width: 640))
        }
        func sheet() -> AnyView { AnyView(HearingSetupSheet(hearing: hearing, close: {})) }

        hearing.settings = .off
        if hearing.isSetUp { problems.append("hearing preview: set up with nothing entered") }
        save(names[0], row(), rowSize, false)

        var s = sample
        s.notch = TinnitusNotch(enabled: true, frequencyHz: 6_000)
        hearing.settings = s
        if hearing.summary != "Left/right audiogram · notch 6 kHz" { problems.append("hearing preview: summary \(hearing.summary)") }
        save(names[1], row(), rowSize, false)

        hearing.settings = sample
        save(names[2], sheet(), sheetSize, false)

        var same = sample
        same.sameForBothEars = true
        same.applyToSpeakers = true
        hearing.settings = same
        save(names[3], sheet(), sheetSize, false)

        hearing.settings = s
        save(names[4], sheet(), sheetSize, false)
        save(names[5], sheet(), sheetSize, true)

        // The popover: on for speakers too, so the tag shows whatever kind the current output's profile is.
        var on = sample
        on.applyToSpeakers = true
        hearing.settings = on
        if !hearing.isActive(for: app.activeProfile?.profile) { problems.append("hearing preview: layer not active on the current output") }
        save(names[6], AnyView(MenuBarView(model: app)), CGSize(width: 340, height: 600), false)
        return problems
    }
}
