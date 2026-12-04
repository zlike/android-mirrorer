// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MediaPipeline",
    platforms: [.macOS(.v13)],
    products: [.library(name: "MediaPipeline", targets: ["MediaPipeline"])],
    targets: [
        .target(name: "MediaPipeline", resources: [.copy("Shaders.metal")]),
        .testTarget(name: "MediaPipelineTests", dependencies: ["MediaPipeline"])
    ]
)
