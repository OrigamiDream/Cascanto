// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Cascanto",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(name: "Cascanto", resources: [.copy("Resources")]),
        .testTarget(name: "CascantoTests", dependencies: ["Cascanto"])
    ]
)
