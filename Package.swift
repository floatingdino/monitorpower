// swift-tools-version: 6.0
import PackageDescription

// One target per module so agents can own disjoint directories.
// Add new targets here (coordinator-owned file; agents: request changes in your report
// unless your task says you own a Package.swift edit).
let package = Package(
    name: "MonitorPower",
    platforms: [.macOS("14.4")],
    products: [
        .library(name: "MPCore", targets: ["MPCore"]),
        .library(name: "MPMeasure", targets: ["MPMeasure"]),
        .library(name: "MPCurves", targets: ["MPCurves"]),
        .library(name: "MPAudio", targets: ["MPAudio"]),
        .library(name: "MPFit", targets: ["MPFit"]),
        .library(name: "MPEngine", targets: ["MPEngine"]),
        .library(name: "MPHost", targets: ["MPHost"]),
        .library(name: "MPSim", targets: ["MPSim"]),
        .library(name: "MPProfile", targets: ["MPProfile"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
    ],
    targets: [
        .target(name: "MPCore"),
        .target(name: "MPMeasure", dependencies: ["MPCore"]),
        .target(name: "MPCurves", dependencies: ["MPCore"], resources: [.process("Resources")]),
        .target(name: "MPAudio"),
        .target(name: "MPFit", dependencies: ["MPCore"]),
        .target(name: "MPEngine", dependencies: ["MPCore", "MPAudio", "MPProfile"]),
        .testTarget(name: "MPEngineTests", dependencies: ["MPEngine", "MPCore", "MPProfile"]),
        .target(name: "MPHost", dependencies: ["MPCore", "MPAudio", "MPEngine", "MPProfile"]),
        .testTarget(name: "MPHostTests", dependencies: ["MPHost", "MPEngine", "MPProfile"]),
        .target(name: "MPAppKit", dependencies: ["MPCore", "MPMeasure", "MPCurves", "MPAudio", "MPFit", "MPProfile", "MPEngine", "MPHost"]),
        .testTarget(name: "MPAppKitTests", dependencies: ["MPAppKit", "MPCurves", "MPEngine", "MPFit", "MPHost", "MPMeasure", "MPProfile"]),
        .executableTarget(name: "MonitorPowerApp", dependencies: ["MPAppKit"]),
        .target(name: "MPSim", dependencies: ["MPCore", "MPMeasure"]),
        .target(name: "MPProfile", dependencies: ["MPCore"]),
        .executableTarget(name: "mpcal", dependencies: [
            "MPCore", "MPMeasure", "MPCurves", "MPAudio", "MPFit", "MPProfile", "MPSim",
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ]),
        .testTarget(name: "mpcalTests", dependencies: ["mpcal", "MPCurves", "MPFit", "MPMeasure", "MPProfile", "MPSim"]),
        .executableTarget(name: "mpprobe", dependencies: ["MPCore", "MPMeasure", "MPCurves", "MPAudio"]),
        .testTarget(name: "MPCoreTests", dependencies: ["MPCore"]),
        .testTarget(name: "MPMeasureTests", dependencies: ["MPMeasure"]),
        .testTarget(name: "MPCurvesTests", dependencies: ["MPCurves"]),
        .testTarget(name: "MPAudioTests", dependencies: ["MPAudio"]),
        .testTarget(name: "MPFitTests", dependencies: ["MPFit"]),
        .testTarget(name: "MPSimTests", dependencies: ["MPSim", "MPMeasure"]),
        .testTarget(name: "ConformanceTests", dependencies: ["MPCore", "MPMeasure", "MPCurves", "MPFit", "MPSim", "MPProfile"]),
        .testTarget(name: "MPProfileTests", dependencies: ["MPProfile"]),
    ],
    swiftLanguageModes: [.v5]
)
