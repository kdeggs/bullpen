// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Bullpen",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "BullpenCore", targets: ["BullpenCore"]),
        .library(name: "BullpenProtocol", targets: ["BullpenProtocol"]),
    ],
    targets: [
        .target(name: "BullpenCore"),
        .target(name: "BullpenProtocol", dependencies: ["BullpenCore"]),
        .target(name: "BullpenPrograms", dependencies: ["BullpenCore", "BullpenMac"]),
        .target(name: "BullpenMac"),
        .target(name: "BullpenFrames"),
        .target(
            name: "BullpenService",
            dependencies: [
                "BullpenCore", "BullpenFrames", "BullpenMac", "BullpenPrograms", "BullpenProtocol",
            ]),
        .testTarget(name: "BullpenCoreTests", dependencies: ["BullpenCore"]),
        .testTarget(name: "BullpenProtocolTests", dependencies: ["BullpenProtocol"]),
        .testTarget(name: "BullpenProgramsTests", dependencies: ["BullpenPrograms"]),
        .testTarget(name: "BullpenMacTests", dependencies: ["BullpenMac"]),
        .testTarget(name: "BullpenFramesTests", dependencies: ["BullpenFrames"]),
        .testTarget(name: "BullpenServiceTests", dependencies: ["BullpenService"]),
    ],
    swiftLanguageModes: [.v6]
)
