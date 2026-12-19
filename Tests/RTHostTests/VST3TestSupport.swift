import CryptoKit
import Foundation
@testable import RTHost
import XCTest

/// Builds the test VST3 plug-in (`Fixtures/RTTestPlugin.mm`) into a real `.vst3` bundle with clang++, once per
/// source revision (cached in the temporary directory and shared by the parallel test processes), so the suite
/// exercises real bundle loading without any third-party plug-in. Tests that need it are skipped when the
/// toolchain has no clang++ (it ships with Xcode and the Command Line Tools, i.e. wherever `swift test` runs).
enum VST3Fixture {
    static let gain = uid(1), split = uid(2), stereoOnly = uid(3), nan = uid(4), throwing = uid(5)
    static let failProcess = uid(6), failInit = uid(7), crash = uid(8), synth = uid(9)
    static let gainParam: UInt64 = 1

    static func uid(_ kind: Int) -> PluginIdentifier {
        PluginIdentifier(vst3ClassID: String(format: "52544F4E5445535450524F00%08X", kind))!
    }

    private static let lock = NSLock()
    private static var built: Result<URL, Error>?

    static var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// The pristine fixture bundle (do not modify; use ``copy(named:into:markers:)``).
    static func bundle() throws -> URL {
        try lock.withLock {
            if built == nil { built = Result { try build() } }
            return try built!.get()
        }
    }

    private static func build() throws -> URL {
        let fm = FileManager.default
        let source = repoRoot.appendingPathComponent("Tests/RTHostTests/Fixtures/RTTestPlugin.mm")
        let sdk = repoRoot.appendingPathComponent("Sources/RTVST3Shim/vst3sdk")
        let extra = ["pluginterfaces/base/funknown.cpp", "pluginterfaces/base/coreiids.cpp",
                     "public.sdk/source/vst/vstinitiids.cpp", "public.sdk/source/common/commoniids.cpp"]
        let flags = ["-std=c++17", "-fobjc-arc", "-O1", "-DRELEASE=1", "-bundle", "-fvisibility=hidden",
                     "-framework", "AppKit", "-framework", "CoreFoundation"]
        var hasher = SHA256()
        hasher.update(data: try Data(contentsOf: source))
        hasher.update(data: Data((flags + extra).joined(separator: " ").utf8))
        let tag = hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
        let home = fm.temporaryDirectory.appendingPathComponent("roomtone-vst3-fixture-\(tag)", isDirectory: true)
        let final = home.appendingPathComponent("RTTest.vst3", isDirectory: true)
        if fm.fileExists(atPath: final.appendingPathComponent("Contents/MacOS/RTTestPlugin").path) { return final }

        guard let clang = try? run("/usr/bin/xcrun", ["--find", "clang++"]).trimmingCharacters(in: .whitespacesAndNewlines),
              !clang.isEmpty, fm.isExecutableFile(atPath: clang) else {
            throw XCTSkip("clang++ not found: the VST3 test plug-in cannot be built")
        }
        let work = fm.temporaryDirectory.appendingPathComponent("roomtone-vst3-fixture-\(tag)-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)", isDirectory: true)
        let staged = work.appendingPathComponent("RTTest.vst3", isDirectory: true)
        try fm.createDirectory(at: staged.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try fm.createDirectory(at: staged.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>CFBundleExecutable</key><string>RTTestPlugin</string>
        <key>CFBundleIdentifier</key><string>com.roomtone.tests.vst3fixture</string>
        <key>CFBundleName</key><string>RTTest</string>
        <key>CFBundlePackageType</key><string>BNDL</string>
        <key>CFBundleVersion</key><string>1</string>
        </dict></plist>
        """
        try Data(plist.utf8).write(to: staged.appendingPathComponent("Contents/Info.plist"))
        _ = try run(clang, flags + ["-I", sdk.path, source.path] + extra.map { sdk.appendingPathComponent($0).path }
            + ["-o", staged.appendingPathComponent("Contents/MacOS/RTTestPlugin").path])
        // Another test process may have finished first; either copy is fine.
        try? fm.createDirectory(at: home, withIntermediateDirectories: true)
        if (try? fm.moveItem(at: staged, to: final)) == nil,
           !fm.fileExists(atPath: final.appendingPathComponent("Contents/MacOS/RTTestPlugin").path) {
            throw NSError(domain: "VST3Fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "could not install the fixture bundle"])
        }
        return final
    }

    @discardableResult
    private static func run(_ tool: String, _ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw NSError(domain: "VST3Fixture", code: Int(p.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "\(tool) failed: \(String(decoding: errData, as: UTF8.self))"])
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// A private copy of the fixture, optionally with marker files (`crash-on-load`, `hang-on-load`) in its Resources.
    @discardableResult
    static func copy(named name: String = "RTTest", into dir: URL, markers: [String] = []) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dst = dir.appendingPathComponent("\(name).vst3", isDirectory: true)
        try fm.copyItem(at: try bundle(), to: dst)
        for m in markers { try Data().write(to: dst.appendingPathComponent("Contents/Resources/\(m)")) }
        return dst
    }

    static func helper() throws -> URL {
        try XCTUnwrap(VST3Catalogue.locateHelper(), "rtvst3scan was not built next to the test bundle")
    }

    /// A fresh sandbox: `plugins/` (search directory), cache and quarantine files, all under a temporary directory.
    final class Sandbox {
        let root: URL
        var plugins: URL { root.appendingPathComponent("plugins", isDirectory: true) }
        var cacheURL: URL { root.appendingPathComponent("cache.json") }
        var quarantineURL: URL { root.appendingPathComponent("quarantine.json") }

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("roomtone-vst3-test-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: plugins, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func catalogue(helper: URL?? = nil, scanTimeout: TimeInterval = 30, probeTimeout: TimeInterval = 30) throws -> VST3Catalogue {
            let h: URL? = try helper ?? VST3Fixture.helper()
            return VST3Catalogue(configuration: .init(searchDirectories: [plugins], cacheURL: cacheURL, quarantineURL: quarantineURL,
                                                      helperURL: h, scanTimeout: scanTimeout, probeTimeout: probeTimeout))
        }

        /// The usual case: the good fixture installed and scanned.
        func scannedCatalogue() throws -> VST3Catalogue {
            try VST3Fixture.copy(into: plugins)
            let c = try catalogue()
            c.scan()
            return c
        }
    }
}
