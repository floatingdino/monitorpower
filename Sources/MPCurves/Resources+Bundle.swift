import Foundation
import MPCore

/// Finds MPCurves' bundled resources (the Harman headphone CSVs + attribution) without trapping.
///
/// SwiftPM's generated `Bundle.module` accessor only looks at `Bundle.main.bundleURL/<name>.bundle` (for an
/// `.app` that is the bundle root, where code signing forbids extra content) and at an absolute build-tree path,
/// and calls `fatalError` when neither exists. This accessor checks, in order:
///
/// 1. `Bundle.main.resourceURL` (`Contents/Resources/` of a signed, relocated `.app` — where `scripts/bundle.sh`
///    puts `MonitorPower_MPCurves.bundle`);
/// 2. `Bundle.main.bundleURL` (SwiftPM's first location: next to a plain executable, `swift run`);
/// 3. the directory of the binary image that contains MPCurves' code (the build products directory for
///    `swift test` / `swift build`, where SwiftPM writes the resource bundle next to the executables and the
///    `.xctest` bundle) and, for an `.xctest` bundle, its parent directory;
/// 4. `Bundle.main.executableURL`'s directory.
///
/// Every lookup returns nil instead of trapping.
public enum MPCurvesResources {
    /// Name of the SwiftPM resource bundle for the MPCurves target.
    public static let bundleName = "MonitorPower_MPCurves.bundle"

    /// Candidate locations of the resource bundle, most specific first (may not exist).
    public static func candidateBundleURLs(main: Bundle = .main) -> [URL] {
        var urls: [URL] = []
        if let r = main.resourceURL { urls.append(r.appendingPathComponent(bundleName)) }
        urls.append(main.bundleURL.appendingPathComponent(bundleName))
        let image = Bundle(for: BundleToken.self).bundleURL
        if image.pathExtension == "xctest" || image.pathExtension == "app" || image.pathExtension == "bundle" {
            urls.append(image.deletingLastPathComponent().appendingPathComponent(bundleName))
            urls.append(image.appendingPathComponent("Contents/Resources").appendingPathComponent(bundleName))
        } else {
            urls.append(image.appendingPathComponent(bundleName))
        }
        if let exe = main.executableURL?.deletingLastPathComponent() {
            urls.append(exe.appendingPathComponent(bundleName))
        }
        var seen = Set<String>()
        return urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    /// The first candidate that holds `harman-over-ear-2018.csv`, or nil.
    public static func bundleURL(main: Bundle = .main) -> URL? {
        let fm = FileManager.default
        return candidateBundleURLs(main: main).first {
            fm.fileExists(atPath: $0.appendingPathComponent("harman-over-ear-2018.csv").path)
                || fm.fileExists(atPath: $0.appendingPathComponent("Contents/Resources/harman-over-ear-2018.csv").path)
        }
    }

    /// URL of a bundled resource (`name.ext`), or nil if the resource bundle cannot be found.
    public static func url(forResource name: String, withExtension ext: String, main: Bundle = .main) -> URL? {
        guard let b = bundleURL(main: main) else { return nil }
        let fm = FileManager.default
        for candidate in [b.appendingPathComponent("\(name).\(ext)"),
                          b.appendingPathComponent("Contents/Resources/\(name).\(ext)")]
        where fm.fileExists(atPath: candidate.path) {
            return candidate
        }
        return nil
    }

    /// Errors loading a bundled table.
    public enum LoadError: Error, Equatable, CustomStringConvertible {
        case missing(String)
        case unreadable(String, String)
        public var description: String {
            switch self {
            case let .missing(n): return "MPCurves resource \(n) not found (looked for \(MPCurvesResources.bundleName))"
            case let .unreadable(n, e): return "MPCurves resource \(n) failed to parse: \(e)"
            }
        }
    }

    /// Loads a bundled CSV table as a response; throws instead of trapping.
    public static func table(_ name: String, main: Bundle = .main) throws -> FrequencyResponse {
        guard let url = url(forResource: name, withExtension: "csv", main: main) else { throw LoadError.missing("\(name).csv") }
        do { return try ResponseFileParser.parse(contentsOf: url).response }
        catch { throw LoadError.unreadable("\(name).csv", "\(error)") }
    }
}

private final class BundleToken {}

extension TargetCurve {
    /// Every built-in target that can be built right now, without trapping, in picker order, plus a description of
    /// anything missing. The parametric targets never fail; the two tabulated headphone targets need the bundled
    /// CSVs (found via ``MPCurvesResources``, which also works inside a signed, relocated `.app`).
    ///
    /// Prefer this over ``builtIns`` in apps: `builtIns` (and `harmanOverEar2018` / `harmanInEar2019`) stop the
    /// process if the resource bundle is missing, which is a packaging bug but should not crash a user's app.
    public static func availableBuiltIns(main: Bundle = .main) -> (targets: [TargetCurve], problems: [String]) {
        var out: [TargetCurve] = [.flat, .harmanInRoom, .bk1974, .xCurve]
        var problems: [String] = []
        for spec in headphoneSpecs {
            do { out.append(spec.make(try MPCurvesResources.table(spec.file, main: main))) }
            catch { problems.append("\(spec.name): \(error)") }
        }
        return (out, problems)
    }

    struct HeadphoneSpec {
        let file: String
        let name: String
        let make: (FrequencyResponse) -> TargetCurve
    }

    static let headphoneSpecs: [HeadphoneSpec] = [
        HeadphoneSpec(file: "harman-over-ear-2018", name: "Harman over-ear 2018") { t in
            TargetCurve(
                id: "headphone.harman-oe-2018",
                displayName: "Harman over-ear 2018",
                category: .headphoneOverEar,
                description: "Harman's 2018 over-ear headphone target, normalised to 0 dB at 1 kHz.",
                attribution: "Harman International (Olive, Welti et al.). Data: AutoEq targets/Harman over-ear 2018.csv, © Jaakko Pasanen, MIT License. See ATTRIBUTION.md.",
                shape: .tabulated(t))
        },
        HeadphoneSpec(file: "harman-in-ear-2019", name: "Harman in-ear 2019") { t in
            TargetCurve(
                id: "headphone.harman-ie-2019",
                displayName: "Harman in-ear 2019",
                category: .headphoneInEar,
                description: "Harman's 2019 in-ear target, normalised to 0 dB at 1 kHz.",
                attribution: "Harman International (Olive, Welti et al.). Data: AutoEq targets/Harman in-ear 2019.csv, © Jaakko Pasanen, MIT License. See ATTRIBUTION.md.",
                shape: .tabulated(t))
        },
    ]
}
