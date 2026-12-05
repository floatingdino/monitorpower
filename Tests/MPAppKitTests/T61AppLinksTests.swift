import Foundation
import XCTest
@testable import MPAppKit

final class T61AppLinksTests: XCTestCase {
    func testLinksPointAtTheRepository() {
        for url in [AppLinks.repository, AppLinks.releases, AppLinks.newIssue] {
            XCTAssertEqual(url.scheme, "https")
            XCTAssertEqual(url.host, "github.com")
            XCTAssertTrue(url.path.hasPrefix("/floatingdino/monitorpower"), url.absoluteString)
        }
        XCTAssertEqual(AppLinks.repository.path, "/floatingdino/monitorpower")
        XCTAssertEqual(AppLinks.releases.path, "/floatingdino/monitorpower/releases")
        XCTAssertEqual(AppLinks.newIssue.path, "/floatingdino/monitorpower/issues/new")
    }

    func testVersionText() {
        XCTAssertEqual(AppLinks.versionText(info: ["CFBundleShortVersionString": "1.2", "CFBundleVersion": "34"]), "Version 1.2 (34)")
        XCTAssertEqual(AppLinks.versionText(info: ["CFBundleShortVersionString": "1.2", "CFBundleVersion": "1.2"]), "Version 1.2")
        XCTAssertEqual(AppLinks.versionText(info: ["CFBundleVersion": "34"]), "Build 34")
        XCTAssertEqual(AppLinks.versionText(info: [:]), "Development build")
        XCTAssertEqual(AppLinks.versionText(info: nil), "Development build")
    }
}
