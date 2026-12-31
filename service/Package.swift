// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "xcsym",
    // Floor: Xcode 27.3 (Swift 6.4) on macOS 27.3, Apple silicon only.
    platforms: [.macOS("27.3")],
    dependencies: [
        // Package.resolved holds the revision, and scripts/ build with only
        // the versions in it.
        .package(url: "https://github.com/swiftlang/indexstore-db.git", branch: "main"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "1.0.0"),
        // The Swift project's own parser, for the toolchain's language version
        // (604 is Swift 6.4): labels at calls, and names in code the index
        // has nothing for (SwiftText.swift).
        .package(url: "https://github.com/swiftlang/swift-syntax.git", from: "604.0.0")
    ],
    targets: [
        .executableTarget(
            name: "xcsym",
            dependencies: [
                .product(name: "IndexStoreDB", package: "indexstore-db"),
                // Reads the raw store: each unit's output file, main file,
                // module and write time, which IndexStoreDB's API does not
                // expose. Used to choose which units answer queries.
                .product(name: "IndexStore", package: "indexstore-db"),
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "SwiftParser", package: "swift-syntax"),
                .product(name: "SwiftSyntax", package: "swift-syntax")
            ],
            path: "Sources/xcsym"
        ),
        .testTarget(
            name: "xcsymTests",
            dependencies: ["xcsym"],
            path: "Tests/xcsymTests"
        )
    ]
)
