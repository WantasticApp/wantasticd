// swift-tools-version: 6.0
import PackageDescription

// Wantastic for macOS: shared code, the packet tunnel provider and the
// menu-bar tray. Builds and tests with the Command Line Tools
// (`make -C apple test`); the signed .app/.appex bundles come from the Xcode
// project. See CONTRACT.md.
let package = Package(
    name: "Wantastic",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "WantasticKit", targets: ["WantasticKit"]),
        .library(name: "WantasticTunnel", targets: ["WantasticTunnel"]),
        .library(name: "WantasticControl", targets: ["WantasticControl"]),
        .library(name: "WantasticTray", targets: ["WantasticTray"]),
    ],
    targets: [
        .target(name: "WantasticKit"),
        // Header of the Go core (libwantastic.a, built by `make apple-core`).
        // The archive is linked only by the app/extension bundles and the
        // integration test, so unit tests run without it.
        .target(name: "WantasticCoreC"),
        .target(name: "WantasticTunnel", dependencies: ["WantasticKit", "WantasticCoreC"]),
        .target(name: "WantasticControl", dependencies: ["WantasticKit"]),
        .target(name: "WantasticTray", dependencies: ["WantasticKit", "WantasticControl"]),
        .testTarget(name: "WantasticKitTests", dependencies: ["WantasticKit"]),
        .testTarget(name: "WantasticTunnelTests", dependencies: ["WantasticTunnel"]),
        .testTarget(name: "WantasticControlTests", dependencies: ["WantasticControl"]),
        .testTarget(name: "WantasticTrayTests", dependencies: ["WantasticTray"]),
    ]
)
