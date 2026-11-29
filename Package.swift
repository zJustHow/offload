// swift-tools-version: 6.0
import PackageDescription

// Offload: your own files, mail, chats and calendar indexed on this Mac as they are (no model
// reads them), a hybrid retrieval layer over them (BM25 + trigram + vector, fused with weighted
// RRF), and assistants that use it together with the profile the user writes.
let package = Package(
    name: "Offload",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "OffloadCore", targets: ["OffloadCore"]),
        .library(name: "OffloadUI", targets: ["OffloadUI"]),
        .executable(name: "offload-previews", targets: ["OffloadPreviews"]),
        .executable(name: "offload", targets: ["offload"]),
        .executable(name: "OffloadApp", targets: ["OffloadApp"]),
        // A full-screen window, drawn or a mock web page, that records every real mouse and keyboard event it
        // receives: the safe thing to point the computer-control tools at (never part of the app bundle).
        .executable(name: "offload-target", targets: ["OffloadComputerTarget"]),
    ],
    targets: [
        .target(
            name: "OffloadCore",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .executableTarget(
            name: "offload",
            dependencies: ["OffloadCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // SwiftUI/AppKit components (the notch assistant, Apple-Intelligence-style glow). It does not
        // depend on OffloadCore, so every view can be rendered to an image and inspected on its own.
        .target(
            name: "OffloadUI",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "OffloadPreviews",
            dependencies: ["OffloadUI"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "OffloadComputerTarget",
            resources: [.copy("Pages")],      // the mock web pages shown with `--page`
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "OffloadApp",
            dependencies: ["OffloadCore", "OffloadUI"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "OffloadUITests",
            dependencies: ["OffloadUI"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "OffloadCoreTests",
            dependencies: ["OffloadCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
