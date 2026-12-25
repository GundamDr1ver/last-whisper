// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VoiceInput",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "VoiceInput", targets: ["VoiceInput"])],
    targets: [
        .executableTarget(
            name: "VoiceInput",
            resources: [.copy("Resources")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "VoiceInputTests",
            dependencies: ["VoiceInput"]
        )
    ]
)
