// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AppleAuth",
    platforms: [.iOS("27.0")],
    products: [.library(name: "AppleAuth", targets: ["AppleAuth"])],
    targets: [
        .binaryTarget(name: "apple_auth", path: "Artifacts/apple_auth.xcframework"),
        .target(name: "AppleAuth", dependencies: ["apple_auth"], resources: [
            .copy("Resources")
        ], linkerSettings: [
            .linkedLibrary("c++"), .linkedLibrary("z"),
            .linkedFramework("CoreFoundation"), .linkedFramework("Foundation")
        ])
    ]
)
