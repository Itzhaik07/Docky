// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Docky",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Docky",
            path: "Sources/Docky",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(name: "DockyTests", dependencies: ["Docky"])
    ]
)
