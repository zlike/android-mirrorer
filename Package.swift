// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AndroidMirrorer",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "AndroidMirrorerApp", targets: ["AndroidMirrorerApp"])
    ],
    targets: [
        .executableTarget(name: "AndroidMirrorerApp"),
        .testTarget(name: "AndroidMirrorerAppTests", dependencies: ["AndroidMirrorerApp"])
    ]
)
