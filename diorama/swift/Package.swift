// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Diorama",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Diorama", path: "Sources/Diorama")
    ]
)
