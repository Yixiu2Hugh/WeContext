// swift-tools-version:5.9
import PackageDescription

// ImporterKit: read-only parsers for local WorkBuddy / Codex session archives.
// No third-party runtime dependency: zstd decoding is vendored C (BSD, Meta).
// Consumed by the app as a local package dependency; the root Package.swift is
// maintained separately by the lead developer.

let package = Package(
    name: "ImporterKit",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "ImporterKit", targets: ["ImporterKit"])
    ],
    targets: [
        .target(
            name: "CZstd",
            path: "Sources/CZstd",
            exclude: ["LICENSE.zstd", "zstd.h", "zstd_errors.h"],
            sources: ["common", "decompress"],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("common"),
                .headerSearchPath("decompress"),
                .headerSearchPath("include"),
                .define("ZSTD_LEGACY_SUPPORT", to: "0"),
                .define("ZSTD_DISABLE_ASM", to: "1"),
                .define("NDEBUG", to: "1")
            ]
        ),
        .target(
            name: "ImporterKit",
            dependencies: ["CZstd"],
            path: "Sources/ImporterKit",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .executableTarget(name: "importerkit-selfcheck", dependencies: ["ImporterKit", "ImporterChecks"]),
        .target(name: "ImporterChecks", dependencies: ["ImporterKit"], path: "Tests/Checks"),
        .testTarget(
            name: "ImporterKitTests",
            dependencies: ["ImporterKit", "ImporterChecks"],
            path: "Tests/ImporterKitTests"
        ),
    ]
)
