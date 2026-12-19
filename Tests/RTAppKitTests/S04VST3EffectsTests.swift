import Foundation
import RTHost
@testable import RTAppKit
import XCTest

/// S04: how VST3 effects appear in the chain editor (pure state edits; no plug-in is loaded).
final class S04VST3EffectsTests: XCTestCase {
    private func descriptor(_ id: PluginIdentifier, _ name: String, _ maker: String) -> PluginDescriptor {
        PluginDescriptor(identifier: id, name: name, manufacturerName: maker, version: 0x0001_0000, componentFlags: 0, isV3: false,
                         isSandboxSafe: false, canLoadInProcess: true, canLoadOutOfProcess: !id.isVST3, hasCustomView: true,
                         tags: [], typeName: id.isVST3 ? "VST3 Effect" : "Effect", bundlePath: id.isVST3 ? "/tmp/\(name).vst3" : nil)
    }

    func testCatalogueGroupsSeparateFormatsAndSayHowTheyRun() throws {
        let vst = try XCTUnwrap(PluginIdentifier(vst3ClassID: "ABCDEF019182FAEB5446544654334B30"))
        let list = [descriptor(vst, "Verb", "Acme"), descriptor(PluginIdentifier(string: "aufx.verb.Acme")!, "Verb", "Acme"),
                    descriptor(.Apple.peakLimiter, "AUPeakLimiter", "Apple")]
        let groups = ChainStateEditing.catalogueGroups(list)
        XCTAssertEqual(groups.map(\.manufacturer), ["Apple", "Acme", "Acme (VST3)"])
        XCTAssertEqual(groups.map { ChainStateEditing.sectionNote($0.plugins.first) }, ["", " — runs isolated", " — runs inside Roomtone"])
        XCTAssertTrue(ChainStateEditing.addedNote(list[0]).contains("VST3"))
        XCTAssertTrue(ChainStateEditing.addedNote(list[1]).contains("isolated"))
        XCTAssertEqual(ChainStateEditing.addedNote(list[2]), "")
    }

    func testVST3RowsAndSavedSettingsKeepTheirEncoding() throws {
        let vst = try XCTUnwrap(PluginIdentifier(vst3ClassID: "ABCDEF019182FAEB5446544654334B30"))
        var state = PluginChainState(role: PluginChainState.Role.outputPostEQ, channelCount: 2, slots: [
            ChainStateEditing.newSlot(for: descriptor(vst, "Verb", "Acme")),
            ChainStateEditing.newSlot(for: descriptor(.Apple.peakLimiter, "AUPeakLimiter", "Apple")),
        ])
        ChainStateEditing.setState(&state, slot: state.slots[0].id, data: Data("RTV3".utf8))
        ChainStateEditing.setState(&state, slot: state.slots[1].id, data: Data("bplist".utf8))
        XCTAssertEqual(state.slots.map(\.stateEncoding), ["vst3-base64", "plist-binary-base64"])
        let rows = ChainStateEditing.rows(state, position: .postEQ, installed: [vst.stringValue])
        XCTAssertTrue(rows[0].isVST3); XCTAssertTrue(rows[0].isInstalled); XCTAssertFalse(rows[0].runsIsolated)
        XCTAssertEqual(rows[0].hostingNote, " · VST3, runs inside Roomtone")
        XCTAssertFalse(rows[1].isVST3); XCTAssertFalse(rows[1].isInstalled); XCTAssertEqual(rows[1].hostingNote, "")
        // The profile entry round-trips with the VST3 slot intact.
        XCTAssertEqual(try PluginChainState(entry: try state.entry()), state)
    }

    func testHostsWithoutVST3HaveNothingToScanOrAllow() async {
        let host = InertEffectsHost()
        let skipped = await host.scanVST3()
        XCTAssertTrue(skipped.isEmpty)
        XCTAssertTrue(host.vst3Quarantined().isEmpty); XCTAssertTrue(host.vst3Skipped().isEmpty)
        host.allowVST3Again("vst3.ABCDEF019182FAEB5446544654334B30")
    }
}
