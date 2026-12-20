import AppKit
import AudioToolbox
import Foundation
import RTVST3Shim

/// VST3 control calls belong on the main thread (VST3's "UI thread"; JUCE-based plug-ins in particular bind their
/// message thread to the first thread that calls them).
enum VST3Main {
    private final class Box<T>: @unchecked Sendable {
        let lock = NSLock()
        var state = 0   // 0 queued, 1 taken by the main thread, 2 taken by the caller
        var value: T?
    }

    /// Run `body` on the main thread and wait for it. Called on the main thread it runs directly. If the main
    /// thread does not get to it within `patience` (it is blocked, possibly waiting for the very lock the caller
    /// holds), the call is withdrawn from the main queue and runs on the calling thread instead: late and off the
    /// preferred thread, but never a deadlock.
    static func run<T>(patience: TimeInterval = 2, _ body: @escaping () -> T) -> T {
        if Thread.isMainThread { return body() }
        let box = Box<T>()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            let mine = box.lock.withLock { () -> Bool in
                guard box.state == 0 else { return false }
                box.state = 1
                return true
            }
            guard mine else { return }
            box.value = body()
            done.signal()
        }
        if done.wait(timeout: .now() + patience) == .success { return box.value! }
        let mine = box.lock.withLock { () -> Bool in
            guard box.state == 0 else { return false }
            box.state = 2
            return true
        }
        if mine { return body() }
        done.wait()
        return box.value!
    }

    static func runThrowing<T>(patience: TimeInterval = 2, _ body: @escaping () throws -> T) throws -> T {
        try run(patience: patience) { Result { try body() } }.get()
    }
}

/// What the chain's audio thread hands to ``vst3RenderInvoke`` as its "block".
struct VST3RenderContext {
    var handle: UnsafeMutableRawPointer
    var inputs: UnsafeMutablePointer<UnsafePointer<Float>>
    var outputs: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
}

/// `RenderInvoke`-shaped entry for VST3 slots: same C signature as an `AURenderBlock`'s invoke function, so
/// ``PluginChain`` renders both formats through one indirect call. The "block" is a ``VST3RenderContext``; the
/// input comes straight from the chain's pull context (the previous slot's output) and the output goes into the
/// chain's buffers. No allocation, no locks, no Swift reference counting.
let vst3RenderInvoke: RenderInvoke = { block, _, _, frames, _, abl, pull in
    guard let pull else { return kAudioUnitErr_NoConnection }
    let ctx = block.assumingMemoryBound(to: VST3RenderContext.self)
    let source = BlockABI.context(of: UnsafeMutableRawPointer(mutating: pull)).assumingMemoryBound(to: PullContext.self)
    let list = UnsafeMutableAudioBufferListPointer(abl)
    let channels = min(list.count, source.pointee.channels)
    guard channels >= 1, channels <= 2 else { return kAudioUnitErr_FormatNotSupported }
    for c in 0..<channels {
        guard let out = list[c].mData else { return kAudioUnitErr_InvalidParameter }
        ctx.pointee.inputs[c] = UnsafePointer(source.pointee.source + c * source.pointee.stride)
        ctx.pointee.outputs[c] = out.assumingMemoryBound(to: Float.self)
    }
    return RTVST3Process(ctx.pointee.handle, ctx.pointee.inputs, ctx.pointee.outputs, Int32(channels), Int32(frames))
}

/// One hosted VST3 effect: the shim object plus the Swift-side glue (thread hopping, parameter observers, the
/// crash markers of ``VST3Catalogue``). Internal: the app talks to ``PluginSlot``.
final class VST3Instance: @unchecked Sendable {
    let plugin: RTVST3Plugin
    let descriptor: PluginDescriptor
    let catalogue: VST3Catalogue
    let context: UnsafeMutablePointer<VST3RenderContext>
    private let inputs: UnsafeMutablePointer<UnsafePointer<Float>>
    private let outputs: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    private let scratch: UnsafeMutablePointer<Float>
    private let lock = NSLock()
    private var observers: [UUID: @Sendable (UInt64, Float) -> Void] = [:]
    private var sampleRate: Double = 0
    private var _latencyFrames = 0
    private var _tailFrames = 0

    /// Main thread.
    init(plugin: RTVST3Plugin, descriptor: PluginDescriptor, catalogue: VST3Catalogue) {
        self.plugin = plugin
        self.descriptor = descriptor
        self.catalogue = catalogue
        scratch = .allocate(capacity: 1); scratch.initialize(to: 0)
        inputs = .allocate(capacity: 2); inputs.initialize(repeating: UnsafePointer(scratch), count: 2)
        outputs = .allocate(capacity: 2); outputs.initialize(repeating: scratch, count: 2)
        context = .allocate(capacity: 1)
        context.initialize(to: VST3RenderContext(handle: plugin.renderHandle, inputs: inputs, outputs: outputs))
        plugin.parameterChangedHandler = { [weak self] id, _ in self?.parameterChanged(id) }
        plugin.restartHandler = { [weak self] _ in self?.lock.withLock { self?.infoCache = nil } }
    }

    deinit {
        // The chain only frees a slot once the audio thread has moved on, so nothing renders through `context` now.
        context.deallocate(); inputs.deallocate(); outputs.deallocate(); scratch.deallocate()
        let p = plugin
        p.parameterChangedHandler = nil
        p.restartHandler = nil
        // Tear the plug-in down on the main thread: the closure holds the last reference.
        if !Thread.isMainThread { DispatchQueue.main.async { _ = p } }
    }

    static func describe(_ error: Error) -> String {
        (error as NSError).domain == RTVST3ErrorDomain ? (error as NSError).localizedDescription : "\(error)"
    }

    // MARK: Processing

    func prepare(format: InsertFormat, maxFrames: Int) throws {
        let token = catalogue.beginRisky(descriptor.identifier, name: descriptor.name, activity: "preparing")
        defer { catalogue.endRisky(token) }
        let p = plugin
        try VST3Main.runThrowing {
            try p.prepare(withSampleRate: format.sampleRate, channelCount: Int32(format.channelCount), maxFrames: Int32(maxFrames))
        }
        lock.withLock {
            sampleRate = format.sampleRate
            _latencyFrames = Int(p.latencySamples)
            _tailFrames = Int(p.tailSamples)
        }
    }

    var latencyFrames: Int { lock.withLock { _latencyFrames } }
    var latencySeconds: Double { lock.withLock { sampleRate > 0 ? Double(_latencyFrames) / sampleRate : 0 } }
    var tailSeconds: Double { lock.withLock { sampleRate > 0 ? Double(_tailFrames) / sampleRate : 0 } }

    /// Flushes the plug-in's DSP state at the start of the next render cycle.
    func reset() { plugin.resetProcessing() }

    // MARK: State

    func stateData() throws -> Data? {
        let p = plugin
        do { return try VST3Main.runThrowing { try p.stateData() } }
        catch { throw PluginHostError.invalidState(Self.describe(error)) }
    }

    func restore(_ data: Data) throws {
        let p = plugin
        do { try VST3Main.runThrowing { try p.restoreStateData(data) } }
        catch { throw PluginHostError.invalidState(Self.describe(error)) }
    }

    // MARK: Parameters (plain values, like Audio Unit parameters; the address is the VST3 ParamID)

    /// Titles, ranges and step names are read once (some plug-ins have thousands of parameters); values are
    /// always read fresh. The plug-in's restart request drops the cache.
    private var infoCache: [PluginParameterInfo]?

    private func infos() -> [PluginParameterInfo] {
        if let c = lock.withLock({ infoCache }) { return c }
        let p = plugin
        let list: [PluginParameterInfo] = VST3Main.run {
            p.parameters.filter { !$0.isHidden }.map { info in
                var names: [String]?
                if info.stepCount >= 1, info.stepCount <= 63, info.isList || info.stepCount > 1 {
                    names = (0...Int(info.stepCount)).map {
                        p.displayString(forNormalizedValue: Double($0) / Double(info.stepCount), parameter: info.paramID)
                    }
                    if names?.contains(where: \.isEmpty) == true { names = nil }
                }
                // Discrete parameters are exposed as step indices so `valueStrings` lines up the AU way.
                let discrete = names != nil
                return PluginParameterInfo(
                    address: UInt64(info.paramID), identifier: String(info.paramID), displayName: info.title,
                    keyPath: String(info.paramID),
                    minValue: discrete ? 0 : Float(info.plainMin), maxValue: discrete ? Float(info.stepCount) : Float(info.plainMax),
                    value: discrete ? Float((info.normalized * Double(info.stepCount)).rounded()) : Float(info.plain),
                    unit: info.stepCount == 1 ? AudioUnitParameterUnit.boolean.rawValue : AudioUnitParameterUnit.generic.rawValue,
                    unitName: info.units.isEmpty ? nil : info.units, valueStrings: names,
                    isWritable: !info.isReadOnly, isReadable: true)
            }
        }
        lock.withLock { infoCache = list }
        return list
    }

    /// Main thread.
    private static func current(_ i: PluginParameterInfo, _ p: RTVST3Plugin) -> Float {
        let id = UInt32(truncatingIfNeeded: i.address)
        if i.valueStrings != nil {
            let n = p.normalizedValue(forParameter: id)
            return n.isFinite ? Float((n * Double(i.maxValue)).rounded()) : i.value
        }
        let v = p.plainValue(forParameter: id)
        return v.isFinite ? Float(v) : i.value
    }

    func parameters() -> [PluginParameterInfo] {
        let base = infos()
        let p = plugin
        return VST3Main.run { base.map { var i = $0; i.value = Self.current(i, p); return i } }
    }

    private func info(_ address: UInt64) throws -> PluginParameterInfo {
        guard let i = infos().first(where: { $0.address == address }) else { throw PluginHostError.unknownParameter(address) }
        return i
    }

    func value(of address: UInt64) throws -> Float {
        let i = try info(address)
        let p = plugin
        return VST3Main.run { Self.current(i, p) }
    }

    func setValue(_ value: Float, for address: UInt64) throws {
        let i = try info(address)
        let v = min(i.maxValue, max(i.minValue, value))
        let p = plugin
        let id = UInt32(truncatingIfNeeded: address)
        let ok: Bool = VST3Main.run {
            if i.valueStrings != nil, i.maxValue > 0 { return p.setNormalizedValue(Double(v / i.maxValue), forParameter: id) }
            return p.setPlainValue(Double(v), forParameter: id)
        }
        guard ok else { throw PluginHostError.unknownParameter(address) }
        notify(address, v)
    }

    func addObserver(_ handler: @escaping @Sendable (UInt64, Float) -> Void) -> UUID {
        let id = UUID()
        lock.withLock { observers[id] = handler }
        return id
    }

    func removeObserver(_ id: UUID) { lock.withLock { observers[id] = nil } }

    private func notify(_ address: UInt64, _ value: Float) {
        for h in lock.withLock({ Array(observers.values) }) { h(address, value) }
    }

    /// Main thread: the editor or the processor changed a parameter.
    private func parameterChanged(_ id: UInt32) {
        guard lock.withLock({ !observers.isEmpty }) else { return }
        if let v = try? value(of: UInt64(id)) { notify(UInt64(id), v) }
    }

    // MARK: Editor (main thread)

    @MainActor
    func openEditor() throws -> NSView {
        let token = catalogue.beginRisky(descriptor.identifier, name: descriptor.name, activity: "opening the editor of")
        defer { catalogue.endRisky(token) }
        return try plugin.openEditor()
    }
}

/// Hosts a VST3 plug-in's own editor view. Closing the window (or dropping the controller) detaches the view.
@MainActor
public final class VST3EditorViewController: NSViewController {
    private let instance: VST3Instance
    private let editor: NSView
    private var timer: Timer?

    init(instance: VST3Instance, editor: NSView, title: String) {
        self.instance = instance
        self.editor = editor
        super.init(nibName: nil, bundle: nil)
        self.title = title
        preferredContentSize = editor.frame.size
        instance.plugin.editorResizedHandler = { [weak self] size in
            MainActor.assumeIsolated { self?.editorResized(size) }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override func loadView() {
        let container = NSView(frame: NSRect(origin: .zero, size: editor.frame.size))
        editor.setFrameOrigin(.zero)
        container.addSubview(editor)
        view = container
    }

    public override func viewDidAppear() {
        super.viewDidAppear()
        // Values the processor reports (meters, linked parameters) reach the controller ~20 times a second.
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.instance.plugin.pumpOutputParameters() }
        }
    }

    public override func viewDidDisappear() {
        super.viewDidDisappear()
        close()
    }

    /// Detach the plug-in's view (idempotent).
    public func close() {
        timer?.invalidate(); timer = nil
        instance.plugin.editorResizedHandler = nil
        instance.plugin.closeEditor()
    }

    private func editorResized(_ size: CGSize) {
        preferredContentSize = size
        guard isViewLoaded else { return }
        view.setFrameSize(size)
        if let window = view.window { window.setContentSize(size) }
    }
}

extension PluginSlot {
    /// Load a VST3 effect: descriptor from `catalogue`, quarantine check, crash-isolated probe in the helper, then
    /// module load and instantiation on the main thread, bracketed by an in-flight marker (see ``VST3Catalogue``).
    static func loadVST3(_ identifier: PluginIdentifier, catalogue: VST3Catalogue, slotID: UUID = UUID()) async throws -> PluginSlot {
        guard let d = catalogue.descriptor(for: identifier), let path = d.bundlePath, let uid = identifier.vst3ClassID else {
            throw PluginHostError.pluginNotInstalled(identifier)
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do { try catalogue.probe(d); cont.resume() } catch { cont.resume(throwing: error) }
            }
        }
        let token = catalogue.beginRisky(identifier, name: d.name, activity: "loading")
        defer { catalogue.endRisky(token) }
        // Not `MainActor.run`: a caller that blocks the main thread while it waits (PluginSlot.loadSync from the
        // main thread) must not deadlock; after a few seconds the load proceeds on this thread instead.
        let instance: VST3Instance = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<VST3Instance, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(with: Result {
                    try VST3Main.runThrowing(patience: 5) {
                        do {
                            let module = try RTVST3Module(atPath: path)
                            let plugin = try RTVST3Plugin(module: module, classUID: uid)
                            return VST3Instance(plugin: plugin, descriptor: d, catalogue: catalogue)
                        } catch {
                            throw PluginHostError.instantiationFailed(identifier, VST3Instance.describe(error))
                        }
                    }
                })
            }
        }
        return PluginSlot(id: slotID, identifier: identifier, name: d.name, manufacturerName: d.manufacturerName,
                          audioUnit: nil, vst3: instance, availability: .available(outOfProcess: false))
    }

    /// Load a VST3 effect from a specific catalogue (tests, tools). The app goes through ``load(_:policy:timeout:slotID:)``,
    /// which uses ``VST3Catalogue/shared``.
    public static func load(vst3 identifier: PluginIdentifier, catalogue: VST3Catalogue, slotID: UUID = UUID()) async throws -> PluginSlot {
        guard identifier.isVST3 else { throw PluginHostError.pluginNotInstalled(identifier) }
        return try await loadVST3(identifier, catalogue: catalogue, slotID: slotID)
    }
}
