// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Bullpen",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "BullpenCore", targets: ["BullpenCore"]),
        .library(name: "BullpenProtocol", targets: ["BullpenProtocol"]),
        .library(name: "BullpenScreens", targets: ["BullpenScreens"]),
        .executable(name: "bullpen", targets: ["bullpen"]),
        .executable(name: "bullpend", targets: ["bullpend"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", exact: "1.8.2")
    ],
    targets: [
        .target(name: "BullpenCore"),
        .target(name: "BullpenProtocol", dependencies: ["BullpenCore"]),
        .target(name: "BullpenPrograms", dependencies: ["BullpenCore", "BullpenMac"]),
        .target(name: "BullpenMac", dependencies: ["BullpenProtocol"]),
        .target(name: "BullpenPictures"),
        .target(name: "BullpenVideo", dependencies: ["BullpenFrames", "BullpenPictures"]),
        .target(name: "BullpenFrames", dependencies: ["BullpenCore"]),
        .target(
            name: "BullpenService",
            dependencies: [
                "BullpenCore", "BullpenFrames", "BullpenMac", "BullpenPrograms", "BullpenProtocol",
                "BullpenSetup",
            ],
            // The driver lives with the other render programs. The service carries it in itself.
            resources: [.embedInCode("Resources/driver.py")]),
        .target(
            name: "BullpenSetup", dependencies: ["BullpenCore", "BullpenProtocol"],
            // The skill for agents and the guide are the same text.
            resources: [.embedInCode("Resources/SKILL.md")]),
        .target(
            name: "BullpenScreens",
            dependencies: [
                "BullpenCore", "BullpenFrames", "BullpenMac", "BullpenPictures", "BullpenProtocol",
                "BullpenSetup", "BullpenVideo",
            ],
            resources: [.copy("Fonts")]),
        .target(
            name: "BullpenCommand",
            dependencies: [
                "BullpenCore", "BullpenFrames", "BullpenMac", "BullpenPictures", "BullpenProtocol",
                "BullpenSetup",
                "BullpenVideo",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]),
        .executableTarget(name: "bullpen", dependencies: ["BullpenCommand"]),
        .executableTarget(
            name: "bullpend",
            dependencies: ["BullpenService", "BullpenProtocol", "BullpenMac", "BullpenSetup"]),
        .testTarget(name: "BullpenCoreTests", dependencies: ["BullpenCore"]),
        .testTarget(name: "BullpenProtocolTests", dependencies: ["BullpenProtocol"]),
        .testTarget(name: "BullpenProgramsTests", dependencies: ["BullpenPrograms"]),
        .testTarget(name: "BullpenMacTests", dependencies: ["BullpenMac", "BullpenProtocol"]),
        .testTarget(name: "BullpenPicturesTests", dependencies: ["BullpenPictures"]),
        .testTarget(name: "BullpenVideoTests", dependencies: ["BullpenVideo"]),
        .testTarget(name: "BullpenFramesTests", dependencies: ["BullpenCore", "BullpenFrames"]),
        .testTarget(
            name: "BullpenCommandTests",
            dependencies: ["BullpenCommand", "BullpenMac", "BullpenScreens", "BullpenService"]),
        .testTarget(name: "BullpenScreensTests", dependencies: ["BullpenScreens"]),
        .testTarget(name: "BullpenSetupTests", dependencies: ["BullpenSetup", "BullpenMac"]),
        .testTarget(name: "BullpenServiceTests", dependencies: ["BullpenService"]),
    ],
    swiftLanguageModes: [.v6]
)
