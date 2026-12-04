// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "DeviceAIPhonemizers",
    platforms: [.iOS("18.0"), .macOS("15.0")],
    products: [.library(name: "DeviceAIPhonemizers", targets: ["DeviceAIPhonemizers"])],
    targets: [
        .target(name: "DeviceAIPhonemizers", resources: [.process("Resources")], swiftSettings: [.define("TTS")]),
        .executableTarget(name: "tts-phonemes", dependencies: ["DeviceAIPhonemizers"], path: "Tools")
    ]
)
