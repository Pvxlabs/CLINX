// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Loop",
    platforms: [.macOS("26.0")],
    products: [.executable(name: "Loop", targets: ["Loop"])],
    dependencies: [
        .package(url: "https://github.com/gonzalezreal/swift-markdown-ui", exact: "2.4.1")
    ],
    targets: [
        .executableTarget(name: "Loop", dependencies: [
            .product(name: "MarkdownUI", package: "swift-markdown-ui")
        ], path: "Sources/Loop"),
        .testTarget(
            name: "LoopTests",
            dependencies: ["Loop"],
            path: "Tests/LoopTests",
            resources: [.process("Fixtures")]
        )
    ]
)
