// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Bullpen",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "BullpenCore", targets: ["BullpenCore"]),
        .library(name: "BullpenProtocol", targets: ["BullpenProtocol"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", exact: "7.12.1")
    ],
    targets: [
        .target(name: "BullpenCore"),
        .target(name: "BullpenProtocol", dependencies: ["BullpenCore"]),
        .target(name: "BullpenPrograms", dependencies: ["BullpenCore"]),
        .target(
            name: "BullpenService",
            dependencies: [
                "BullpenCore", "BullpenPrograms", "BullpenProtocol",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]),
        .testTarget(name: "BullpenCoreTests", dependencies: ["BullpenCore"]),
        .testTarget(name: "BullpenProtocolTests", dependencies: ["BullpenProtocol"]),
        .testTarget(name: "BullpenProgramsTests", dependencies: ["BullpenPrograms"]),
        .testTarget(name: "BullpenServiceTests", dependencies: ["BullpenService"]),
    ],
    swiftLanguageModes: [.v6]
)
