// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WeDB",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "WeDB", targets: ["WeDB"]),
        .library(name: "WeDBCore", targets: ["WeDBCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/vapor/postgres-nio.git", from: "1.21.0"),
        .package(url: "https://github.com/vapor/mysql-nio.git", from: "1.7.0"),
        .package(url: "https://github.com/orlandos-nl/MongoKitten.git", from: "7.9.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.27.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.5.0"),
    ],
    targets: [
        .target(
            name: "WeDBCore",
            dependencies: [
                .product(name: "PostgresNIO", package: "postgres-nio"),
                .product(name: "MySQLNIO", package: "mysql-nio"),
                .product(name: "MongoKitten", package: "MongoKitten"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/WeDBCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "WeDB",
            dependencies: ["WeDBCore"],
            path: "Sources/WeDB",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "wedb-smoke",
            dependencies: ["WeDBCore"],
            path: "Sources/wedb-smoke",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "WeDBCoreTests",
            dependencies: ["WeDBCore"],
            path: "Tests/WeDBCoreTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
