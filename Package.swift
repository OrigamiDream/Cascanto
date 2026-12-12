// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Cascanto",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1")
    ],
    targets: [
        .executableTarget(name: "Cascanto", dependencies: ["Sparkle"], resources: [.copy("Resources")]),
        .testTarget(name: "CascantoTests", dependencies: ["Cascanto"])
    ]
)
