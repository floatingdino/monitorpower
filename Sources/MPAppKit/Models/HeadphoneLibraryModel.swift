import Foundation
import MPCore
import MPCurves
import MPFit
import MPProfile
import Observation

/// "Refit to my target" (T23): `PEQFitter`'s headphone preset on AutoEq's raw measurement curve against a
/// MonitorPower target, instead of AutoEq's own filters. Attribution and the raw snapshot are kept.
public enum HeadphoneRefit {
    /// Fits `curves.raw` to `target` (nil when there is no raw curve).
    public static func fit(_ curves: AutoEqMeasurementCurves?, to target: TargetCurve, config: FitConfig = .headphone) -> FitResult? {
        guard let raw = curves?.raw, raw.count >= 2 else { return nil }
        return PEQFitter.fit(measurement: raw, target: target.response(on: raw.frequencies), config: config)
    }

    /// `profile` (an AutoEq import) with the refit's filters, preamp, target and predicted curve; notes say so.
    public static func apply(_ fit: FitResult, target: TargetCurve, to profile: Profile) -> Profile {
        var p = profile
        p.stashActiveFit()   // T28: AutoEq's own filters stay one switch away (Target picker)
        p.filters = fit.filters
        p.preampDB = fit.preampDB
        p.channelOverrides = nil
        p.targetID = target.id
        if let raw = p.measurements.first?.raw {
            p.targetCurve = target.response(on: raw.frequencies)
            p.measurements[0].predictedCorrected = fit.predicted
        } else {
            p.targetCurve = fit.alignedTarget
        }
        p.notes += "\nRefitted by MonitorPower to \(target.displayName) [\(target.id)] from AutoEq's raw measurement "
            + "(\(fit.filters.count) filters, RMS error \(String(format: "%.2f", fit.before.rmsDB)) → \(String(format: "%.2f", fit.after.rmsDB)) dB); AutoEq's own filters are not used."
        p.stashActiveFit(name: target.displayName)
        return p
    }
}

/// Search AutoEq's headphone results, preview one, import it as a profile and assign it.
///
/// The index is loaded through `AutoEqCatalog` (an actor: parsing and search-index building run off
/// the main thread). Offline, the most recent cached index is used and the UI says so.
@MainActor
@Observable
public final class HeadphoneLibraryModel {
    public enum IndexState: Equatable, Sendable {
        case idle
        case loading
        /// `note` explains where the list came from ("Up to date", "Cached …", "Offline — …").
        case ready(note: String, stale: Bool)
        case failed(String)
    }

    @ObservationIgnored public let app: AppModel
    @ObservationIgnored private var index: AutoEqIndex?
    @ObservationIgnored private var searchTask: Task<Void, Never>?

    public private(set) var indexState: IndexState = .idle
    public private(set) var entryCount = 0
    public var query = ""
    public var formFactor: AutoEqFormFactor?
    public private(set) var results: [AutoEqSearchResult] = []
    public private(set) var selectedModel: AutoEqModel?
    public private(set) var selectedEntry: AutoEqEntry?
    public private(set) var preview: AutoEqResult?
    /// The profile + import warnings for the preview (`AutoEqCatalog.fetchProfileWithWarnings`).
    public private(set) var previewFetch: AutoEqProfileFetch?
    public private(set) var previewPlot: PlotModel?
    public private(set) var fetching = false
    public var error: UserFacingError?

    // Refit (T23)
    /// MonitorPower target to refit AutoEq's raw measurement to (nil = use AutoEq's own filters).
    public var refitTargetID: String? { didSet { if refitTargetID != oldValue { updateRefit() } } }
    /// The refit for the current preview (nil when not refitting or no raw curve).
    public private(set) var refitResult: FitResult?

    /// Headphone targets offered for the refit.
    public var refitTargets: [TargetCurve] {
        app.targets.all.filter { $0.category == .headphoneOverEar || $0.category == .headphoneInEar }
    }

    // Import options
    public var profileName = ""
    public var assignOutputUID: String?
    public var assignDataSourceOnly = true
    public private(set) var importedProfile: Profile?

    public init(app: AppModel) {
        self.app = app
        assignOutputUID = app.currentOutput?.uid
    }

    /// Loads the index (cache first; network when needed).
    public func loadIndex(forceReload: Bool = false) async {
        indexState = .loading
        do {
            let idx = try await app.catalog.loadIndex(forceReload: forceReload)
            index = idx
            entryCount = idx.entries.count
            let day = DateFormatter.localizedString(from: idx.fetchedAt, dateStyle: .medium, timeStyle: .none)
            switch idx.origin {
            case .network: indexState = .ready(note: "\(idx.entries.count) results · downloaded \(day)", stale: false)
            case .cache: indexState = .ready(note: "\(idx.entries.count) results · cached \(day)", stale: false)
            case .staleCache(let reason):
                indexState = .ready(note: "Offline — showing the list cached on \(day) (\(reason))", stale: true)
            }
            await search()
        } catch {
            let mapped = ErrorMapper.map(error, context: "Headphone library")
            indexState = .failed(mapped.message)
            self.error = mapped
        }
    }

    /// Runs the search for `query` off the main thread.
    public func search() async {
        guard let index else { results = []; return }
        let q = query, ff = formFactor
        let r = await Task.detached(priority: .userInitiated) { index.search(q, formFactor: ff, limit: 60) }.value
        if q == query && ff == formFactor { results = r }
    }

    /// Debounced search for typing.
    public func queryChanged() {
        searchTask?.cancel()
        searchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            await self?.search()
        }
    }

    public func select(_ model: AutoEqModel) async {
        selectedModel = model
        await select(entry: model.preferred)
    }

    /// Fetches (or reads from cache) the result for one measurement source and builds the preview.
    public func select(entry: AutoEqEntry) async {
        guard let index else { return }
        selectedEntry = entry
        preview = nil; previewFetch = nil; previewPlot = nil; importedProfile = nil
        fetching = true
        defer { fetching = false }
        do {
            let fetched = try await app.catalog.fetchProfileWithWarnings(for: entry, in: index, includeMeasurement: true)
            guard selectedEntry == entry else { return }
            let r = fetched.result
            previewFetch = fetched
            preview = r
            profileName = r.suggestedProfileName
            previewPlot = Self.plot(for: r)
            updateRefit()
            error = nil
        } catch {
            self.error = ErrorMapper.map(error, context: "Couldn't load \(entry.name)")
        }
    }

    static func plot(for r: AutoEqResult) -> PlotModel {
        let grid = r.curves?.raw.frequencies ?? FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 24)
        let eq = r.imported.eq.left.response(on: grid)
        if let c = r.curves {
            let predicted = c.parametricCorrected
                ?? FrequencyResponse(frequencies: grid, magnitudeDB: zip(c.raw.magnitudeDB, eq.magnitudeDB).map { $0 + $1 - r.imported.eq.left.preampDB })
            return .response(raw: c.raw, target: c.target, predicted: predicted)
        }
        return .correctionOnly(eq)
    }

    /// Recomputes the refit and the preview plot for the current target choice.
    func updateRefit() {
        refitResult = nil
        guard let r = preview else { return }
        guard let id = refitTargetID, let target = app.targets.curve(id: id) else {
            previewPlot = Self.plot(for: r)
            return
        }
        guard let f = HeadphoneRefit.fit(r.curves, to: target) else {
            previewPlot = Self.plot(for: r)
            error = UserFacingError(title: "Can't refit", message: "AutoEq has no raw measurement for this result, so only its own filters can be used.")
            return
        }
        refitResult = f
        previewPlot = .response(raw: r.curves?.raw, target: f.alignedTarget, predicted: f.predicted)
    }

    /// "Enter" in the search field: picks the model whose name matches the query exactly (or the only hit),
    /// via `AutoEqIndex.resolve`. Returns false when the query is ambiguous or unknown.
    @discardableResult
    public func selectBestMatch() async -> Bool {
        guard let index, !query.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        let q = query, ff = formFactor
        let resolution = await Task.detached(priority: .userInitiated) { index.resolve(modelName: q, formFactor: ff) }.value
        switch resolution {
        case let .exact(entry, model), let .unique(entry, model):
            selectedModel = model
            await select(entry: entry)
            return true
        default:
            return false
        }
    }

    /// The attribution text that must be shown with an AutoEq profile.
    public var attributionText: String? {
        guard let a = preview?.attribution else { return nil }
        return "Measured by \(a.source)\(a.rig.map { " (\($0))" } ?? ""), via AutoEq (\(a.repository) @ \(a.commit.prefix(7))).\n\(AutoEqAttribution.notice)"
    }

    /// Imports the previewed result as a headphone profile and optionally assigns it.
    @discardableResult
    public func importSelected() -> Profile? {
        guard let r = preview else { return nil }
        var p = previewFetch?.profile ?? r.makeProfile(now: app.environment.now())
        if let f = refitResult, let id = refitTargetID, let target = app.targets.curve(id: id) {
            p = HeadphoneRefit.apply(f, target: target, to: p)
        }
        if !profileName.isEmpty { p.name = profileName }
        let warnings = previewFetch?.warnings ?? r.warnings
        if !warnings.isEmpty { p.notes += "\nImport notes: " + warnings.joined(separator: "; ") }
        let target = assignOutputUID.flatMap { uid in app.outputs.first { $0.uid == uid }?.outputIdentity
            ?? (app.currentOutput?.uid == uid ? app.currentOutput : nil) }
        do {
            let saved = try app.save(p, assignTo: target, dataSourceOnly: assignDataSourceOnly)
            importedProfile = saved
            error = nil
            return saved
        } catch {
            self.error = ErrorMapper.map(error, context: "Couldn't import the profile")
            return nil
        }
    }
}
