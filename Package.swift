// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "squawk",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "squawk", targets: ["SquawkServer"])
    ],
    dependencies: [
        .package(url: "https://github.com/vapor/vapor.git", from: "4.122.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "4.0.0"),
        // Only the tests use these. The server has its own SCIM and SSF code on
        // purpose, so that a misreading of a spec in these libraries can't hide
        // behind the same misreading here.
        .package(url: "https://github.com/samcat116/swift-scim.git", branch: "main"),
        .package(url: "https://github.com/samcat116/swift-ssf.git", branch: "main"),
    ],
    targets: [
        .executableTarget(
            name: "SquawkServer",
            dependencies: ["SquawkCore"]
        ),
        .target(
            name: "SquawkCore",
            dependencies: [
                .product(name: "Vapor", package: "vapor"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "CryptoExtras", package: "swift-crypto"),
            ],
            resources: [.copy("Web")]
        ),
        .testTarget(
            name: "SquawkCoreTests",
            dependencies: [
                "SquawkCore",
                .product(name: "Vapor", package: "vapor"),
                .product(name: "SwiftSCIM", package: "swift-scim"),
                .product(name: "SwiftSSF", package: "swift-ssf"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
