// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "DeviceAIStableDiffusion",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "StableDiffusion", targets: ["StableDiffusion"])],
    targets: [.target(name: "StableDiffusion")]
)
