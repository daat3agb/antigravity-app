// swift-tools-version: 5.7
import PackageDescription

let package = Package(
    name: "Antigravity",
    platforms: [
        .macOS(.v12)
    ],
    products: [
        .executable(name: "Antigravity", targets: ["Antigravity"])
    ],
    targets: [
        .executableTarget(
            name: "Antigravity",
            path: "Sources/Antigravity"
        )
    ]
)
