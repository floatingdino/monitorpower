import CoreGraphics
import Foundation
import MPAudio
import MPCurves
import MPProfile
import SwiftUI

/// A device list as large as a real studio Mac's (T57): a 4-output interface, built-in speakers with a headphone data
/// source, a display, Bluetooth earbuds, two console simulators with 48 and 32 outputs, a loopback device, an
/// aggregate, MonitorPower's own output and a private tap aggregate (both must stay hidden).
final class LargePreviewDevices: AudioDeviceProviding, @unchecked Sendable {
    static let interface = DeviceSummary(uid: "preview.scarlett", name: "Scarlett 2i4 USB", transport: "usb",
                                         inputChannels: 2, outputChannels: 4, isDefaultOutput: true, isDefaultInput: true)
    static let all: [DeviceSummary] = [
        DeviceSummary(uid: "preview.display", name: "LG HDR 4K", transport: "displayPort", outputChannels: 2),
        DeviceSummary(uid: "preview.buds:output", name: "Sam's AirPods Pro (2nd generation)", transport: "bluetooth", outputChannels: 2),
        DeviceSummary(uid: "BuiltInSpeakerDevice", name: "MacBook Pro Speakers", transport: "builtIn", outputChannels: 2,
                      outputDataSource: "MacBook Pro Speakers"),
        DeviceSummary(uid: "WingSimulator_Device_UID", name: "Wing Simulator", transport: "virtual", isVirtual: true,
                      inputChannels: 48, outputChannels: 48),
        DeviceSummary(uid: "X32Simulator_Device_UID", name: "X32 Simulator", transport: "virtual", isVirtual: true,
                      inputChannels: 32, outputChannels: 32),
        DeviceSummary(uid: "preview.loopback", name: "Loopback Audio (Rogue Amoeba) — Streaming Mix", transport: "virtual",
                      isVirtual: true, inputChannels: 2, outputChannels: 2),
        DeviceSummary(uid: "preview.aggregate", name: "Studio Aggregate (Scarlett + Wing)", transport: "aggregate",
                      inputChannels: 50, outputChannels: 52),
        DeviceSummary(uid: MonitorPowerVirtualDevice.outputUID, name: "MonitorPower Output", transport: "virtual", isVirtual: true,
                      outputChannels: 2),
        DeviceSummary(uid: "com.monitorpower.private-aggregate.6F1C", name: "MonitorPower Tap Aggregate", transport: "aggregate",
                      inputChannels: 2, outputChannels: 4),
        interface,
    ]
    func devices() -> [DeviceSummary] { Self.all }
    func defaultOutput() -> DeviceSummary? { Self.interface }
    func changes() -> AsyncStream<Void> { AsyncStream { _ in } }
}

/// Offscreen renders of the Devices (T57) and Targets (T58) tabs, called from `PreviewRenderer.renderAll`.
@MainActor
enum DevicesTargetsPreviews {
    static let names = ["T57-devices-min", "T57-devices-min-dark", "T57-devices-expanded", "T58-targets", "T58-targets-dark",
                        "T58-targets-headphones",
                        "T80-target-primer-headphones", "T80-target-primer-speakers-dark"]

    static func render(root: URL, save: (String, AnyView, CGSize, Bool) -> Void) async -> [String] {
        var problems: [String] = []
        var (env, _) = AppEnvironment.preview(root: root.appendingPathComponent("T57", isDirectory: true))
        env.devices = LargePreviewDevices()
        env.engine = PreviewEngine(output: LargePreviewDevices.interface.outputIdentity)
        let app = AppModel(environment: env)
        app.settings.update { $0.introAcknowledged = true; $0.engineEnabled = true; $0.setupAssistantSeen = true }
        await app.launch()
        defer { app.shutdown() }
        let monitors: Profile, phones: Profile, laptop: Profile
        do {
            monitors = try app.save(Profile(name: "Studio monitors (measured)"))
            phones = try app.save(Profile(name: "HD 650 (AutoEq)", kind: .headphones))
            laptop = try app.save(Profile(name: "Laptop speakers"))
        } catch {
            return ["devices preview: \(error)"]
        }
        let m = app.makeProfileManager()
        let scarlett = LargePreviewDevices.interface
        m.setDefaultProfile(laptop.id)
        m.setProfile(monitors.id, for: scarlett.outputIdentity.match(dataSourceOnly: false))
        m.setPairProfile(phones.id, pair: ChannelPair(2, 3), of: scarlett)
        let wing = LargePreviewDevices.all.first { $0.uid == "WingSimulator_Device_UID" }!
        m.setPairProfile(monitors.id, pair: ChannelPair(6, 7), of: wing)
        let builtIn = LargePreviewDevices.all.first { $0.uid == "BuiltInSpeakerDevice" }!
        m.addAssignment(for: builtIn.outputIdentity, dataSourceOnly: true)
        m.setProfile(laptop.id, for: builtIn.outputIdentity.match(dataSourceOnly: true))
        m.setProfile(phones.id, for: DeviceMatch(deviceUID: "preview.unplugged", deviceName: "Focusrite Clarett 8Pre"))

        let list = DeviceList(devices: app.outputs, assignments: app.assignments, currentOutputUID: app.currentOutput?.uid)
        if list.hiddenCount != 2 { problems.append("devices preview: \(list.hiddenCount) hidden devices, expected 2") }
        if list.main.first?.device.uid != scarlett.uid { problems.append("devices preview: current output not first") }
        if list.unattached.count != 1 { problems.append("devices preview: \(list.unattached.count) unattached rules, expected 1") }

        let minSize = CGSize(width: 804, height: 500)   // the window's minimum (820 × 560) less the tab view's chrome
        save(names[0], AnyView(DevicesTabView(manager: m)), minSize, false)
        save(names[1], AnyView(DevicesTabView(manager: m)), minSize, true)
        save(names[2], AnyView(DevicesPreviewExpanded(manager: m)), CGSize(width: 804, height: 1500), false)

        // A custom target (warmer, limited to 30 Hz–16 kHz) so the "Custom" tag, the limit shading and remove show.
        let custom = EditableTarget(nodes: [TargetNode(frequency: 20, levelDB: 7), TargetNode(frequency: 120, levelDB: 5),
                                            TargetNode(frequency: 400, levelDB: 0.5), TargetNode(frequency: 3_000, levelDB: -1),
                                            TargetNode(frequency: 20_000, levelDB: -6)],
                                    correctionLimit: TargetCorrectionLimit(lowHz: 30, highHz: 16_000))
        var customID: String?
        do { customID = try app.targets.saveUserTarget(custom, name: "My room (warmer)").id; app.reloadStoreState() }
        catch { problems.append("targets preview: \(error)") }
        let targetsSize = CGSize(width: 804, height: 500)
        save(names[3], AnyView(TargetsTabView(manager: m, selection: customID)), targetsSize, false)
        save(names[4], AnyView(TargetsTabView(manager: m, selection: "room.harman-style")), targetsSize, true)
        save(names[5], AnyView(TargetsTabView(manager: m, selection: app.targets.all.first { $0.category == .headphoneOverEar }?.id)),
             targetsSize, false)
        // T80: the explainer behind the ⓘ button (popovers don't render offscreen, so its content is rendered directly).
        let primerSize = CGSize(width: 440, height: 1_300)
        save(names[6], AnyView(TargetPrimerView(topic: .headphones).padding(16)), primerSize, false)
        save(names[7], AnyView(TargetPrimerView(topic: .speakers).padding(16)), primerSize, true)
        if app.targets.all.count < 6 { problems.append("targets preview: only \(app.targets.all.count) targets") }
        return problems
    }
}

/// The Devices tab with "Other devices" open and every pair of the Wing shown (state set on appear).
private struct DevicesPreviewExpanded: View {
    let manager: ProfileManagerModel
    var body: some View { DevicesTabView(manager: manager, showOther: true, showAllPairsOf: ["WingSimulator_Device_UID"]) }
}
