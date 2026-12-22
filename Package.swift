// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Speechless",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Speechless"),
        .testTarget(name: "SpeechlessTests", dependencies: ["Speechless"])
    ]
)
