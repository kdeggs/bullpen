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
        .testTarget(name: "BullpenCoreTests", dependencies: ["BullpenCore"]),
        .testTarget(name: "BullpenProtocolTests", dependencies: ["BullpenProtocol"]),
    ],
    swiftLanguageModes: [.v6]
)
