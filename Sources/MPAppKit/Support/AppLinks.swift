import Foundation

/// Links shown in Options → Settings → About (T61). Plain links opened in the default browser: the app makes no
/// network request for them and nothing updates by itself.
public enum AppLinks {
    public static let repository = URL(string: "https://github.com/floatingdino/monitorpower")!
    public static let releases = URL(string: "https://github.com/floatingdino/monitorpower/releases")!
    public static let newIssue = URL(string: "https://github.com/floatingdino/monitorpower/issues/new")!

    /// "1.2 (34)" from the bundle's `CFBundleShortVersionString` / `CFBundleVersion`; "development build" when run
    /// unbundled (e.g. `swift run`), where neither key exists.
    public static func versionText(info: [String: Any]? = Bundle.main.infoDictionary) -> String {
        let short = (info?["CFBundleShortVersionString"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let build = (info?["CFBundleVersion"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        switch (short, build) {
        case let (s?, b?) where s != b: return "Version \(s) (\(b))"
        case let (s?, _): return "Version \(s)"
        case let (nil, b?): return "Build \(b)"
        case (nil, nil): return "Development build"
        }
    }
}
