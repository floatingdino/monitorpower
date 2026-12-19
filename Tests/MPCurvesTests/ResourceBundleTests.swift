import Foundation
import MPCore
import XCTest
@testable import MPCurves

/// T22: MPCurves resources resolve without trapping — in the build tree, inside a relocated `.app` with the resource
/// bundle in `Contents/Resources`, and in the real `dist/MonitorPower.app` when one has been built.
final class ResourceBundleTests: XCTestCase {
    func testAvailableBuiltInsInTheBuildTree() {
        let r = TargetCurve.availableBuiltIns()
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(r.targets.map(\.id), TargetCurve.builtIns.map(\.id))
        XCTAssertEqual(r.targets.last?.response(on: [1_000]).magnitudeDB.first ?? 99, 0, accuracy: 0.5)
        XCTAssertNotNil(MPCurvesResources.bundleURL())
        XCTAssertNotNil(MPCurvesResources.url(forResource: "ATTRIBUTION", withExtension: "md"))
    }

    /// A fake signed-app layout: the bundle only in `Contents/Resources`. The accessor must find it there first.
    func testRelocatedAppLayoutResolvesFromContentsResources() throws {
        let built = try XCTUnwrap(MPCurvesResources.bundleURL())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MPCurvesBundle-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Relocated.app", isDirectory: true)
        let resources = app.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": "test.relocated", "CFBundleExecutable": "Relocated",
                                    "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        try FileManager.default.copyItem(at: built, to: resources.appendingPathComponent(MPCurvesResources.bundleName))
        let fake = try XCTUnwrap(Bundle(url: app))
        let found = try XCTUnwrap(MPCurvesResources.bundleURL(main: fake))
        XCTAssertEqual(found.standardizedFileURL.path,
                       resources.appendingPathComponent(MPCurvesResources.bundleName).standardizedFileURL.path)
        let r = TargetCurve.availableBuiltIns(main: fake)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(r.targets.count, TargetCurve.builtIns.count)
    }

    func testMissingResourceThrowsInsteadOfTrapping() {
        XCTAssertThrowsError(try MPCurvesResources.table("no-such-table")) {
            XCTAssertEqual($0 as? MPCurvesResources.LoadError, .missing("no-such-table.csv"))
        }
    }

    /// The real bundle from `scripts/bundle.sh` (skipped when it hasn't been built).
    func testDistAppBundleResolvesHeadphoneTargets() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app = repo.appendingPathComponent("dist/MonitorPower.app")
        guard FileManager.default.fileExists(atPath: app.appendingPathComponent("Contents/Info.plist").path),
              let bundle = Bundle(url: app) else { throw XCTSkip("dist/MonitorPower.app not built (scripts/bundle.sh)") }
        let found = try XCTUnwrap(MPCurvesResources.bundleURL(main: bundle))
        XCTAssertTrue(found.path.hasPrefix(app.appendingPathComponent("Contents/Resources").path), found.path)
        let r = TargetCurve.availableBuiltIns(main: bundle)
        XCTAssertEqual(r.problems, [])
        XCTAssertTrue(r.targets.contains { $0.id == "headphone.harman-oe-2018" })
        XCTAssertTrue(r.targets.contains { $0.id == "headphone.harman-ie-2019" })
    }
}
