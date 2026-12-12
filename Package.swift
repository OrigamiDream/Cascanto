// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Cascanto",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
        .package(url: "https://github.com/weichsel/ZIPFoundation", exact: "0.9.21"),
        .package(url: "https://github.com/sbooth/ogg-binary-xcframework", exact: "0.1.3"),
        .package(url: "https://github.com/sbooth/vorbis-binary-xcframework", exact: "0.1.2")
    ],
    targets: [
        .executableTarget(
            name: "Cascanto",
            dependencies: [
                "Sparkle", "ZIPFoundation",
                .product(name: "ogg", package: "ogg-binary-xcframework"),
                .product(name: "vorbis", package: "vorbis-binary-xcframework")
            ], resources: [.copy("Resources")]),
        .testTarget(
            name: "CascantoTests", dependencies: ["Cascanto", "ZIPFoundation"],
            resources: [.copy("Fixtures/Loop.sf3")])
    ]
)
