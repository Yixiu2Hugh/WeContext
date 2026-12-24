// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "AIConversationSync",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "AIConversationSync", targets: ["App"]),
    ],
    dependencies: [
        .package(path: "ImporterKit"),
    ],
    targets: [
        .executableTarget(name: "SelfCheck", dependencies: ["SyncCore", .product(name: "ImporterKit", package: "ImporterKit")]),
        .systemLibrary(name: "CSQLite", path: "Sources/CSQLite"),
        .target(
            name: "SyncCore",
            dependencies: [
                "CSQLite",
                .product(name: "ImporterKit", package: "ImporterKit"),
            ]
        ),
        .executableTarget(
            name: "App",
            dependencies: ["SyncCore"],
            path: "Sources/App"
        ),
    ]
)
