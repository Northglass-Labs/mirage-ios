// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SignalKit",
    platforms: [.iOS(.v18)],
    products: [.library(name: "SignalKit", targets: ["SignalKit"])],
    dependencies: [
        .package(url: "https://github.com/signalapp/libsignal", exact: "0.110.0"),
        // Signal's fork, which brings its SQLCipher with it.
        .package(url: "https://github.com/signalapp/GRDB.swift", exact: "5.26.0-signal.3")
    ],
    targets: [
        .target(name: "SignalKit", dependencies: [
            .product(name: "LibSignalClient", package: "libsignal"),
            .product(name: "GRDB", package: "GRDB.swift"),
            "LibSignalFfi"
        ]),
        .binaryTarget(
            name: "LibSignalFfi",
            url: "https://build-artifacts.signal.org/libraries/libsignal-client-ios-build-v0.110.0.xcframework.zip",
            checksum: "95ffe7dade92a6859e82f242765b682f388f40a37785d009bf98f31600ba66c8"
        )
    ]
)
