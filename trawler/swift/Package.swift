// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Trawler",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Trawler", path: "Sources/Trawler")
    ]
)
