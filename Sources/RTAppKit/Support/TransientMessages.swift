import Foundation

/// Clears an informational notice ("Saved…", "Imported…") a short while after it is shown, so confirmations don't
/// linger after the user has moved on. Each new notice restarts the timer; setting nil cancels it.
@MainActor
final class NoticeTimer {
    /// How long a notice stays: long enough to read it (scaled by length), never more than `maximum`.
    nonisolated static func lifetime(for text: String) -> Duration {
        let seconds = min(maximum, minimum + Double(text.count) * perCharacter)
        return .milliseconds(Int(seconds * 1000))
    }
    nonisolated static let minimum = 4.0
    nonisolated static let perCharacter = 0.05
    nonisolated static let maximum = 12.0

    /// Overrides `lifetime(for:)` (tests).
    static var lifetimeOverride: Duration?

    private var task: Task<Void, Never>?

    /// Call from the notice's `didSet`.
    func shown(_ text: String?, clear: @escaping @MainActor () -> Void) {
        task?.cancel()
        task = nil
        guard let text else { return }
        let lifetime = Self.lifetimeOverride ?? Self.lifetime(for: text)
        task = Task { @MainActor in
            try? await Task.sleep(for: lifetime)
            guard !Task.isCancelled else { return }
            clear()
        }
    }
}

/// Remembers which condition raised the error being shown, so the error can be withdrawn by itself once that
/// condition is gone (the engine runs again, a save succeeds). An error that was replaced since — by another
/// problem, or dismissed — is left alone.
struct ConditionalErrors<Condition: Hashable> {
    private var raised: [Condition: UUID] = [:]

    /// Shows `e` as caused by `condition`.
    mutating func raise(_ e: UserFacingError, for condition: Condition, in error: inout UserFacingError?) {
        raised[condition] = e.id
        error = e
    }

    /// `condition` is over: clears the shown error if it is still the one `condition` raised.
    mutating func resolve(_ condition: Condition, in error: inout UserFacingError?) {
        guard let id = raised.removeValue(forKey: condition) else { return }
        if error?.id == id { error = nil }
    }
}
