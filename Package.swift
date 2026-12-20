// swift-tools-version: 6.0
import PackageDescription

// One target per module so agents can own disjoint directories.
// Add new targets here (coordinator-owned file; agents: request changes in your report
// unless your task says you own a Package.swift edit).
let package = Package(
    name: "Roomtone",
    platforms: [.macOS("14.4")],
    products: [
        .library(name: "RTCore", targets: ["RTCore"]),
        .library(name: "RTMeasure", targets: ["RTMeasure"]),
        .library(name: "RTCurves", targets: ["RTCurves"]),
        .library(name: "RTAudio", targets: ["RTAudio"]),
        .library(name: "RTFit", targets: ["RTFit"]),
        .library(name: "RTEngine", targets: ["RTEngine"]),
        .library(name: "RTHost", targets: ["RTHost"]),
        .library(name: "RTSim", targets: ["RTSim"]),
        .library(name: "RTProfile", targets: ["RTProfile"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
    ],
    targets: [
        .target(name: "RTCore"),
        .target(name: "RTMeasure", dependencies: ["RTCore"]),
        .target(name: "RTCurves", dependencies: ["RTCore"], resources: [.process("Resources")]),
        .target(name: "RTAudio"),
        .target(name: "RTFit", dependencies: ["RTCore"]),
        .target(name: "RTEngine", dependencies: ["RTCore", "RTAudio", "RTProfile"]),
        .testTarget(name: "RTEngineTests", dependencies: ["RTEngine", "RTCore", "RTProfile"]),
        .target(name: "RTHost", dependencies: ["RTCore", "RTAudio", "RTEngine", "RTProfile"]),
        .testTarget(name: "RTHostTests", dependencies: ["RTHost", "RTEngine", "RTProfile"]),
        .target(name: "RTAppKit", dependencies: ["RTCore", "RTMeasure", "RTCurves", "RTAudio", "RTFit", "RTProfile", "RTEngine", "RTHost"]),
        .testTarget(name: "RTAppKitTests", dependencies: ["RTAppKit", "RTCurves", "RTEngine", "RTFit", "RTHost", "RTMeasure", "RTProfile"]),
        .executableTarget(name: "RoomtoneApp", dependencies: ["RTAppKit"]),
        .target(name: "RTSim", dependencies: ["RTCore", "RTMeasure"]),
        .target(name: "RTProfile", dependencies: ["RTCore"]),
        .executableTarget(name: "rtcal", dependencies: [
            "RTCore", "RTMeasure", "RTCurves", "RTAudio", "RTFit", "RTProfile", "RTSim",
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ]),
        .testTarget(name: "rtcalTests", dependencies: ["rtcal", "RTCurves", "RTFit", "RTMeasure", "RTProfile", "RTSim"]),
        .executableTarget(name: "rtprobe", dependencies: ["RTCore", "RTMeasure", "RTCurves", "RTAudio"]),
        .testTarget(name: "RTCoreTests", dependencies: ["RTCore"]),
        .testTarget(name: "RTMeasureTests", dependencies: ["RTMeasure"]),
        .testTarget(name: "RTCurvesTests", dependencies: ["RTCurves"]),
        .testTarget(name: "RTAudioTests", dependencies: ["RTAudio"]),
        .testTarget(name: "RTFitTests", dependencies: ["RTFit"]),
        .testTarget(name: "RTSimTests", dependencies: ["RTSim", "RTMeasure"]),
        .testTarget(name: "ConformanceTests", dependencies: ["RTCore", "RTMeasure", "RTCurves", "RTFit", "RTSim", "RTProfile"]),
        .testTarget(name: "RTProfileTests", dependencies: ["RTProfile"]),
    ],
    swiftLanguageModes: [.v5]
)
