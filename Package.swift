// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "SoundMixer",
    platforms: [.macOS("14.4")],
    targets: [
        .executableTarget(
            name: "SoundMixer",
            path: "Sources/SoundMixer",
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("Accelerate"),
            ]
        ),
    ]
)
