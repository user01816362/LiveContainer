// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "SideSign",
    platforms: [
        .iOS(.v15),
        .macOS(.v12),
        .tvOS(.v15),
        .watchOS(.v8),
        .visionOS(.v1)
    ],

    products: [
        .library(
            name: "SideSign",
            type: .static,
            targets: ["SideSign"]
        ),
        .library(
            name: "SideSign-Dynamic",
            type: .dynamic,
            targets: ["SideSign"]
        ),
    ],

    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git",    exact: "4.3.1"),

        .package(path: "../CodeSignKit"),
        .package(path: "../GSACryptoKit"),
        .package(path: "../AnisetteKit"),

//        .package(name: "CodeSignKit",  path: "../../local/CodeSignKit"),
//        .package(name: "GSACryptoKit", path: "../../local/GSACryptoKit"),
//        .package(name: "libdeflate",   path: "../../local/libdeflate"),
//        .package(name: "AnisetteKit",   path: "../../local/AnisetteKit")
    ],

    targets: [
        .target(
            name: "CLibArchive",
            path: "Sources/CLibArchive",
            linkerSettings: [
                .linkedLibrary("archive")
            ]
        ),
        .target(
            name: "SideSign",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto"),
                "AnisetteKit",
                "CodeSignKit",
                "GSACryptoKit",
                "CLibArchive"
            ],
            path: "Sources",
            exclude: ["CLibArchive"]
        ),
    ],

    swiftLanguageModes: [.v6],
    cLanguageStandard: .gnu11
)
