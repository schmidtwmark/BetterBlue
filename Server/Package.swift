// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BetterBlueServer",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "BetterBlueServerShared",
            targets: ["BetterBlueServerShared"]
        ),
        .library(
            name: "BetterBluePushRelayCore",
            targets: ["BetterBluePushRelayCore"]
        ),
        .executable(
            name: "BetterBluePushRelay",
            targets: ["BetterBluePushRelay"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.9.0"),
        .package(url: "https://github.com/swift-server-community/APNSwift.git", from: "6.0.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.10.0"),
        .package(url: "https://github.com/swift-server/swift-service-lifecycle.git", from: "2.6.0")
    ],
    targets: [
        .systemLibrary(
            name: "CSQLite",
            path: "Sources/CSQLite",
            pkgConfig: "sqlite3",
            providers: [
                .apt(["libsqlite3-dev"]),
                .brew(["sqlite3"])
            ]
        ),
        .target(
            name: "BetterBlueServerShared",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto")
            ]
        ),
        .target(
            name: "BetterBluePushRelayCore",
            dependencies: [
                "BetterBlueServerShared",
                .target(name: "CSQLite", condition: .when(platforms: [.linux])),
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "APNSCore", package: "APNSwift"),
                .product(name: "APNS", package: "APNSwift"),
                .product(name: "ServiceLifecycle", package: "swift-service-lifecycle")
            ]
        ),
        .executableTarget(
            name: "BetterBluePushRelay",
            dependencies: [
                "BetterBluePushRelayCore",
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "ServiceLifecycle", package: "swift-service-lifecycle")
            ]
        ),
        .testTarget(
            name: "BetterBluePushRelayTests",
            dependencies: [
                "BetterBlueServerShared",
                "BetterBluePushRelayCore",
                .product(name: "HummingbirdTesting", package: "hummingbird")
            ]
        )
    ]
)
