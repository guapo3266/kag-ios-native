// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "KAGCore",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(name: "KAGCore", targets: ["KAGCore"]),
    ],
    targets: [
        .target(
            name: "KAGCore",
            path: "Sources/KAGCore",
            linkerSettings: [
                .linkedFramework("JavaScriptCore", .when(platforms: [.iOS, .macOS])),
            ]
        ),
        .testTarget(
            name: "KAGCoreTests",
            dependencies: ["KAGCore"],
            path: "Tests/KAGCoreTests"
        ),
    ]
)
