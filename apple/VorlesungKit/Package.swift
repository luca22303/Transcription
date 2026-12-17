// swift-tools-version: 5.9
//
// Platform-independent core of the Vorlesung app: segmentation, text clean-up,
// transcript files, export, the engine (jobs, sessions) and the local HTTP
// server the web UI talks to. Builds on macOS, iOS and Linux (for tests).
//
// The Apple-specific parts (microphone, WhisperKit, AVFoundation, dialogs)
// live in the app target, see ../Vorlesung.

import PackageDescription

let package = Package(
    name: "VorlesungKit",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "VorlesungKit", targets: ["VorlesungKit"]),
    ],
    targets: [
        .target(name: "VorlesungKit"),
        // Development server for Linux/macOS: the full app backend with a fake
        // speech recognizer, used to test the UI without a Mac or a model.
        .executableTarget(name: "vorlesung-dev", dependencies: ["VorlesungKit"]),
        .testTarget(name: "VorlesungKitTests", dependencies: ["VorlesungKit"]),
    ]
)
