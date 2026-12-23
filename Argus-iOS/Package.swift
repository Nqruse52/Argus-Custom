// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ArgusRemote",
    platforms: [
        .iOS(.v16)
    ],
    products: [
        .library(
            name: "ArgusRemote",
            targets: ["ArgusRemote"]
        )
    ],
    targets: [
        .target(
            name: "ArgusRemote",
            path: "Sources",
            exclude: [
                "Info.plist",
                "Assets.xcassets"
            ]
        )
    ]
)
