// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Foldreach",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "ReachCore", targets: ["ReachCore"]),
        .library(name: "ReachMesh", targets: ["ReachMesh"]),
        .library(name: "ReachStorage", targets: ["ReachStorage"]),
        .library(name: "ReachRTC", targets: ["ReachRTC"]),
        .library(name: "ReachMobileLogin", targets: ["ReachMobileLogin"])
    ],
    dependencies: [
        .package(url: "https://github.com/royalapplications/royalvnc.git",
                 revision: "090b96eddeee183e9fec293c5cd881d302a4349d")
    ],
    targets: [
        .target(name: "ReachCore"),
        .target(name: "ReachMobileLogin", dependencies: [
            .product(name: "RoyalVNCKit", package: "royalvnc")
        ], resources: [.copy("Acknowledgments.txt")]),
        .target(name: "ReachMesh", dependencies: ["ReachCore"]),
        .target(name: "ReachStorage", dependencies: ["ReachCore"],
                linkerSettings: [.linkedLibrary("sqlite3")]),
        .binaryTarget(
            name: "WebRTC",
            url: "https://github.com/stasel/WebRTC/releases/download/159.0.0/WebRTC-M159.xcframework.zip",
            checksum: "34c3be7fbb40818e1f56215d58998811771692c8324d4583a1237ecc6fbaffa7"
        ),
        .target(name: "ReachRTC", dependencies: ["ReachCore", "WebRTC"]),
        .target(name: "ReachWorkspace", dependencies: ["ReachCore", "ReachStorage", "ReachMesh", "ReachRTC"], path: "Apps/Workspace"),
        .testTarget(name: "ReachTests", dependencies: ["ReachCore", "ReachStorage", "ReachMesh", "ReachRTC", "ReachWorkspace", "ReachMobileLogin"])
    ]
)
