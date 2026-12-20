// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MangoLoom",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "MangoLoom",
            path: "Sources/MangoLoom"
        ),
        // Unit + integration tests. Run with `swift test`. The sharing
        // integration test only runs when MANGO_SHARE_TEST_SERVER is set
        // (see share-server/README.md).
        .testTarget(
            name: "MangoLoomTests",
            dependencies: ["MangoLoom"],
            path: "Tests/MangoLoomTests"
        ),
    ],
    swiftLanguageModes: [.v5]
)
