// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Swirl",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "swirl", targets: ["swirl"]),
        .library(name: "SwirlServer", targets: ["SwirlServer"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.27.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"4.0.0"),
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.5.0"),
    ],
    targets: [
        .target(
            name: "SwirlServer",
            dependencies: [
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "_CryptoExtras", package: "swift-crypto"),
                .product(name: "X509", package: "swift-certificates"),
            ]
        ),
        .executableTarget(
            name: "swirl",
            dependencies: ["SwirlServer"]
        ),
        .testTarget(
            name: "SwirlServerTests",
            dependencies: ["SwirlServer"]
        ),
    ]
)
