// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Signage",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Signage", targets: ["Signage"])],
    targets: [
        .executableTarget(name: "Signage"),
        .testTarget(name: "SignageTests", dependencies: ["Signage"])
    ]
)
