// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MulianSender",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "MulianSender",
            path: "Sources/MulianSender"
        )
    ]
)
