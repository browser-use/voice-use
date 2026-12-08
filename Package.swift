// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "VoiceUse",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "VoiceUse", path: "Sources/VoiceUse"),
        .testTarget(name: "VoiceUseTests", dependencies: ["VoiceUse"], path: "Tests/VoiceUseTests", resources: [.copy("vectors")]),
    ]
)
