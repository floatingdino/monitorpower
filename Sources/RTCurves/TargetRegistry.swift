import Foundation

/// Errors from ``TargetRegistry``.
public enum TargetRegistryError: Error, Equatable, Sendable, LocalizedError {
    /// The id belongs to a built-in target, which cannot be replaced or removed.
    case builtInConflict(id: String)

    /// Human-readable description.
    public var errorDescription: String? {
        switch self {
        case .builtInConflict(let id): return "\"\(id)\" is a built-in target id and cannot be replaced"
        }
    }
}

/// A list of available targets: the built-ins plus any registered (imported/custom) curves.
///
/// Value type: copy it freely; persistence of registered curves is the caller's job
/// (``TargetCurve`` is `Codable`).
public struct TargetRegistry: Sendable {
    /// All built-in targets (same as ``TargetCurve/builtIns``).
    public static var builtIns: [TargetCurve] { TargetCurve.builtIns }

    private let builtInIDs: Set<String>
    /// All targets: built-ins first (picker order), then registered curves in registration order.
    public private(set) var all: [TargetCurve]

    /// Creates a registry, optionally pre-populated with the built-ins.
    public init(includeBuiltIns: Bool = true) {
        let b = includeBuiltIns ? TargetCurve.builtIns : []
        all = b
        builtInIDs = Set(b.map(\.id))
    }

    /// Looks up a target by id.
    public func curve(id: String) -> TargetCurve? {
        all.first { $0.id == id }
    }

    /// Targets in one category, in registry order.
    public func curves(in category: TargetCategory) -> [TargetCurve] {
        all.filter { $0.category == category }
    }

    /// True if `id` is a built-in target.
    public func isBuiltIn(id: String) -> Bool { builtInIDs.contains(id) }

    /// Registers a curve. A registered curve with the same id is replaced in place.
    /// - Throws: ``TargetRegistryError/builtInConflict(id:)`` if the id is a built-in's.
    public mutating func register(_ curve: TargetCurve) throws {
        guard !builtInIDs.contains(curve.id) else { throw TargetRegistryError.builtInConflict(id: curve.id) }
        if let i = all.firstIndex(where: { $0.id == curve.id }) {
            all[i] = curve
        } else {
            all.append(curve)
        }
    }

    /// Removes a registered curve and returns it; built-ins and unknown ids return nil.
    @discardableResult
    public mutating func remove(id: String) -> TargetCurve? {
        guard !builtInIDs.contains(id), let i = all.firstIndex(where: { $0.id == id }) else { return nil }
        return all.remove(at: i)
    }
}
