import AppIntents
import Foundation
import MPProfile

// App Intents for Shortcuts (T36). Each intent's `perform()` waits for the running app's model
// (`IntentAppBridge`) and calls the same control surface as the global hotkeys (`AppControlActions.swift`).
// Metadata (what makes them show up in Shortcuts) is produced by `scripts/bundle.sh` running Xcode's
// `appintentsmetadataprocessor`; see docs/app.md "Shortcuts".

extension AppControlError: CustomLocalizedStringResourceConvertible {
    public var localizedStringResource: LocalizedStringResource { LocalizedStringResource(stringLiteral: message) }
}

// MARK: - Profile entity

/// A stored profile, as Shortcuts sees it.
public struct ProfileEntity: AppEntity, Identifiable, Hashable, Sendable {
    public static let typeDisplayRepresentation: TypeDisplayRepresentation = "MonitorPower Profile"
    public static let defaultQuery = ProfileEntityQuery()

    public var id: UUID
    @Property(title: "Name")
    public var name: String

    public init(id: UUID, name: String) {
        self.id = id
        self.name = name
    }

    public init(profile: Profile) { self.init(id: profile.id, name: profile.name) }

    public var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }

    public static func == (a: ProfileEntity, b: ProfileEntity) -> Bool { a.id == b.id && a.name == b.name }
    public func hash(into h: inout Hasher) { h.combine(id); h.combine(name) }
}

/// Looks profiles up in the running app's profile list (the store on disk, as loaded by `AppModel`).
public struct ProfileEntityQuery: EntityStringQuery {
    public init() {}

    public func entities(for identifiers: [UUID]) async throws -> [ProfileEntity] {
        Self.entities(for: identifiers, in: await IntentAppBridge.profilesIfAvailable() ?? [])
    }

    public func entities(matching string: String) async throws -> [ProfileEntity] {
        Self.entities(matching: string, in: await IntentAppBridge.profilesIfAvailable() ?? [])
    }

    public func suggestedEntities() async throws -> [ProfileEntity] {
        await IntentAppBridge.profilesIfAvailable() ?? []
    }

    /// Pure lookup: keeps the order of `identifiers`, drops unknown ones.
    public static func entities(for identifiers: [UUID], in all: [ProfileEntity]) -> [ProfileEntity] {
        identifiers.compactMap { id in all.first { $0.id == id } }
    }

    /// Case- and diacritic-insensitive substring match on the name; an empty string matches everything.
    public static func entities(matching string: String, in all: [ProfileEntity]) -> [ProfileEntity] {
        let q = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return all }
        return all.filter { $0.name.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
}

// MARK: - Intents

public struct ToggleCorrectionIntent: AppIntent {
    public static let title: LocalizedStringResource = "Toggle Correction"
    public static let description = IntentDescription("Switches MonitorPower between the corrected and the uncorrected (bypassed) sound. Turning it on also restarts the correction if it stopped.")

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult & ReturnsValue<Bool> & ProvidesDialog {
        let app = try await IntentAppBridge.app()
        let on = try await app.toggleCorrection()
        return .result(value: on, dialog: IntentDialog(stringLiteral: on ? "Correction is on." : "Correction is off (bypassed)."))
    }
}

public struct SetCorrectionIntent: AppIntent {
    public static let title: LocalizedStringResource = "Set Correction"
    public static let description = IntentDescription("Turns MonitorPower's correction on (corrected sound) or off (bypassed: the uncorrected sound). MonitorPower keeps running either way; quit it to stop it completely.")

    @Parameter(title: "On", default: true)
    public var enabled: Bool

    public static var parameterSummary: some ParameterSummary {
        Summary("Set correction to \(\.$enabled)")
    }

    public init() {}

    public init(enabled: Bool) { self.enabled = enabled }

    @MainActor
    public func perform() async throws -> some IntentResult & ReturnsValue<Bool> & ProvidesDialog {
        let app = try await IntentAppBridge.app()
        let on = try await app.setCorrection(enabled)
        return .result(value: on, dialog: IntentDialog(stringLiteral: on ? "Correction is on." : "Correction is off (bypassed)."))
    }
}

public struct ToggleBypassIntent: AppIntent {
    public static let title: LocalizedStringResource = "Toggle Bypass"
    public static let description = IntentDescription("Switches between the corrected and the uncorrected sound (A/B) while correction is running.")

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult & ReturnsValue<Bool> & ProvidesDialog {
        let app = try await IntentAppBridge.app()
        let bypassed = try app.toggleBypassFromControl()
        return .result(value: bypassed, dialog: IntentDialog(stringLiteral: bypassed ? "Bypassed: you hear the uncorrected sound." : "Correction is audible again."))
    }
}

public struct SetProfileIntent: AppIntent {
    public static let title: LocalizedStringResource = "Set Profile"
    public static let description = IntentDescription("Uses a profile for the current output (the same as picking it in the menu).")

    @Parameter(title: "Profile")
    public var profile: ProfileEntity

    public static var parameterSummary: some ParameterSummary {
        Summary("Use \(\.$profile) for the current output")
    }

    public init() {}

    public init(profile: ProfileEntity) { self.profile = profile }

    @MainActor
    public func perform() async throws -> some IntentResult & ReturnsValue<ProfileEntity> & ProvidesDialog {
        let app = try await IntentAppBridge.app()
        let p = try app.selectProfileForCurrentOutput(id: profile.id)
        return .result(value: ProfileEntity(profile: p), dialog: IntentDialog(stringLiteral: "Using “\(p.name)”."))
    }
}

public struct GetCurrentProfileIntent: AppIntent {
    public static let title: LocalizedStringResource = "Get Current Profile"
    public static let description = IntentDescription("Returns the profile used for the current output. Nothing is returned when none is.")

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult & ReturnsValue<ProfileEntity?> & ProvidesDialog {
        let app = try await IntentAppBridge.app()
        guard let p = app.activeProfile?.profile else {
            return .result(value: nil, dialog: "No profile is used for the current output.")
        }
        return .result(value: ProfileEntity(profile: p), dialog: IntentDialog(stringLiteral: "“\(p.name)”"))
    }
}

public struct ToggleHearingAdjustmentIntent: AppIntent {
    public static let title: LocalizedStringResource = "Toggle Hearing Adjustment"
    public static let description = IntentDescription("Switches the “My hearing” adjustment (set up in MonitorPower’s Settings → Hearing) on or off. It applies on headphones, and on speakers too if you chose that.")

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult & ReturnsValue<Bool> & ProvidesDialog {
        let app = try await IntentAppBridge.app()
        let on = app.toggleHearingAdjustment()
        return .result(value: on, dialog: IntentDialog(stringLiteral: Self.dialog(on: on, setUp: app.hearing.isSetUp)))
    }

    /// What Shortcuts says after the toggle.
    static func dialog(on: Bool, setUp: Bool) -> String {
        guard on else { return "Hearing adjustment is off." }
        return setUp ? "Hearing adjustment is on."
            : "Hearing adjustment is on, but nothing is set up yet: open MonitorPower’s Settings → Hearing → Set up…"
    }
}

/// The App Intents package of this module. The app target lists it in its own `AppIntentsPackage` so the
/// metadata of a statically linked module is picked up.
public struct MPAppKitIntentsPackage: AppIntentsPackage {}
