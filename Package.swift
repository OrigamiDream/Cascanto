// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Cascanto",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
        .package(url: "https://github.com/alexeichhorn/YouTubeKit", exact: "0.4.12"),
        .package(url: "https://github.com/weichsel/ZIPFoundation", exact: "0.9.21")
    ],
    targets: [
        .binaryTarget(name: "CPolyphone", path: "Vendor/CPolyphone.xcframework"),
        .binaryTarget(name: "CSfizz", path: "Vendor/CSfizz.xcframework"),
        .executableTarget(
            name: "Cascanto",
            dependencies: ["CPolyphone", "CSfizz", "Sparkle", "YouTubeKit", "ZIPFoundation"],
            resources: [.copy("Resources")]),
        .testTarget(
            name: "CascantoTests", dependencies: ["Cascanto", "ZIPFoundation"],
            resources: [.copy("Fixtures/Loop.sf3")])
    ]
)
