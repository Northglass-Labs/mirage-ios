// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SignalKit",
    platforms: [.iOS(.v18)],
    products: [.library(name: "SignalKit", targets: ["SignalKit"])],
    dependencies: [
        .package(url: "https://github.com/signalapp/libsignal", exact: "0.110.0")
    ],
    targets: [
        .target(name: "SignalKit", dependencies: [
            .product(name: "LibSignalClient", package: "libsignal"),
            "LibSignalFfi"
        ]),
        .binaryTarget(
            name: "LibSignalFfi",
            url: "https://build-artifacts.signal.org/libraries/libsignal-client-ios-build-v0.110.0.xcframework.zip",
            checksum: "95ffe7dade92a6859e82f242765b682f388f40a37785d009bf98f31600ba66c8"
        )
    ]
)
