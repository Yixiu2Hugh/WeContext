// swift-tools-version:5.9
import Foundation
import PackageDescription

// Only app bundles that embed and sign Sparkle may link it. Keep standalone
// swift build, direct swiftc checks and the local development app offline.
let updates = ProcessInfo.processInfo.environment["WECONTEXT_ENABLE_SPARKLE"] == "1"
let package = Package(
    name: "AIConversationSync",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "AIConversationSync", targets: ["App"]),
    ],
    dependencies: [
        .package(path: "ImporterKit"),
    ] + (updates ? [
        .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.11.1"),
    ] : []),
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
            dependencies: ["SyncCore"] + (updates ? [.product(name: "Sparkle", package: "Sparkle")] : []),
            path: "Sources/App",
            swiftSettings: updates ? [.define("WECONTEXT_SPARKLE")] : [],
            linkerSettings: updates ? [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])] : []
        ),
    ]
)
