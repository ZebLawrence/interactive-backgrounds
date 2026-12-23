// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Hangar",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Hangar", path: "Sources/Hangar")
    ]
)
