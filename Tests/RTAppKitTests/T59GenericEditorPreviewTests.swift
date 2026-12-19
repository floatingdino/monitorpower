import Foundation
import RTHost
import SwiftUI
import XCTest
@testable import RTAppKit

/// T59: offscreen PNGs of the generated plug-in editor (AUDelay forced generic; an Airwindows unit when installed).
/// `RT_T59_PREVIEW_DIR` keeps them.
@MainActor
final class T59GenericEditorPreviewTests: XCTestCase {
    func testGenericEditorRenders() throws {
        let keep = ProcessInfo.processInfo.environment["RT_T59_PREVIEW_DIR"]
        let dir = keep.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("RTPreviews-T59-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { if keep == nil { try? FileManager.default.removeItem(at: dir) } }
        var units: [(String, PluginIdentifier)] = [("generic-editor-audelay", .Apple.delay), ("generic-editor-nbandeq", .Apple.nBandEQ)]
        if let aw = PluginCatalogue.scan().first(where: { $0.manufacturerName.localizedCaseInsensitiveContains("airwindows") }) {
            units.append(("generic-editor-airwindows", aw.identifier))
        }
        for (name, id) in units {
            let slot = try PluginSlot.loadSync(id, policy: .inProcess)
            let m = GenericPluginEditorModel(slot: slot)
            defer { m.close() }
            let h = min(640, CGFloat(110 + 34 * m.parameterCount))
            let url = try PreviewRenderer.render(GenericPluginEditorView(model: m), size: CGSize(width: 520, height: h), dark: false,
                                                 to: dir.appendingPathComponent(name + ".png"))
            XCTAssertGreaterThan((try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0, 5_000)
        }
    }
}
