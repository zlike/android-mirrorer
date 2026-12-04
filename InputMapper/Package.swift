// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "InputMapper",
    platforms: [.macOS(.v12)],
    products: [.library(name: "InputMapper", targets: ["InputMapper"])],
    targets: [
        .target(name: "InputMapper"),
        .testTarget(name: "InputMapperTests", dependencies: ["InputMapper"])
    ]
)
