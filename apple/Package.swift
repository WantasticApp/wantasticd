// swift-tools-version: 6.0
import PackageDescription

// Wantastic for macOS and iOS: shared code, the packet tunnel provider, the
// menu-bar tray (macOS) and the iOS app's view state. Builds and tests with
// the Command Line Tools (`make -C apple test`); the signed .app/.appex
// bundles come from the Xcode project. See CONTRACT.md and ios/APP_PLAN.md.
let package = Package(
    name: "Wantastic",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "WantasticKit", targets: ["WantasticKit"]),
        .library(name: "WantasticTunnel", targets: ["WantasticTunnel"]),
        .library(name: "WantasticControl", targets: ["WantasticControl"]),
        .library(name: "WantasticTray", targets: ["WantasticTray"]),
        .library(name: "WantasticConsoleAPI", targets: ["WantasticConsoleAPI"]),
        .library(name: "WantasticConsole", targets: ["WantasticConsole"]),
        .library(name: "WantasticAppModel", targets: ["WantasticAppModel"]),
        // The Mac app's direct (Developer ID) flavour only
        // (docs/macos-native-migration.md); the App Store targets never link it.
        .library(name: "WantasticDirectKit", targets: ["WantasticDirectKit"]),
        // Device pages and tools (MAC_MAIN_WINDOW.md section 9): the
        // platform-neutral models, the native SSH terminal, and the Mac's
        // main window.
        .library(name: "WantasticDevicePages", targets: ["WantasticDevicePages"]),
        .library(name: "WantasticTerminal", targets: ["WantasticTerminal"]),
        .library(name: "WantasticMacUI", targets: ["WantasticMacUI"]),
    ],
    dependencies: [
        // The terminal (MAC_MAIN_WINDOW.md section 7.1). SwiftTerm: 1.11.2,
        // the newest release without Metal shaders (1.12+ needs Xcode's
        // separately downloaded Metal Toolchain to build; 1.99.x is the 2.0
        // preview line). swift-nio-ssh brings swift-nio and swift-crypto,
        // recorded in Package.resolved.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.11.2"),
        .package(url: "https://github.com/apple/swift-nio-ssh", exact: "0.15.3"),
        .package(url: "https://github.com/apple/swift-nio", from: "2.81.0"),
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
        // The native console (docs/native-console-plan.md): the typed RPCs,
        // session and cache, then the SwiftUI screens and their stores.
        .target(name: "WantasticConsoleAPI", dependencies: ["WantasticKit"]),
        // On iOS it also carries the device pages and the terminal
        // (MAC_MAIN_WINDOW.md section 9: WantasticConsole/iOS/DevicePages*).
        .target(name: "WantasticConsole",
                dependencies: ["WantasticConsoleAPI", "WantasticKit", "WantasticDevicePages", "WantasticTerminal"]),
        // The iPhone/iPad app's pure view state and iOS strings
        // (ios/APP_PLAN.md section 7.3). Foundation only, so `swift test`
        // on the Mac runs its tests.
        .target(name: "WantasticAppModel",
                dependencies: ["WantasticControl", "WantasticTray", "WantasticKit", "WantasticConsoleAPI"]),
        // Device pages: WUSP snapshot parsing, the tab catalog, remote-access
        // detection and the tools' pure logic. Foundation and Network only.
        .target(name: "WantasticDevicePages",
                dependencies: ["WantasticKit", "WantasticConsoleAPI", "WantasticControl"]),
        // The native SSH terminal: swift-nio-ssh, SwiftTerm, the Keychain and
        // the known-hosts store.
        .target(name: "WantasticTerminal",
                dependencies: [
                    "WantasticDevicePages",
                    .product(name: "NIOSSH", package: "swift-nio-ssh"),
                    .product(name: "NIOCore", package: "swift-nio"),
                    .product(name: "NIOPosix", package: "swift-nio"),
                    .product(name: "SwiftTerm", package: "SwiftTerm"),
                ],
                // NIO channel handlers predate strict concurrency checking.
                swiftSettings: [.swiftLanguageMode(.v5)]),
        // The Mac's main window (MAC_MAIN_WINDOW.md): Home, Peers, Devices,
        // device pages, tools, Settings, terminal windows. macOS only.
        .target(name: "WantasticMacUI",
                dependencies: ["WantasticAppModel", "WantasticConsole", "WantasticConsoleAPI", "WantasticControl",
                               "WantasticKit", "WantasticTray", "WantasticDevicePages", "WantasticTerminal"]),
        .testTarget(name: "WantasticDevicePagesTests", dependencies: ["WantasticDevicePages"]),
        .testTarget(name: "WantasticTerminalTests", dependencies: ["WantasticTerminal", "WantasticDevicePages"]),
        .testTarget(name: "WantasticMacUITests", dependencies: ["WantasticMacUI", "WantasticAppModel", "WantasticConsoleAPI"]),
        .testTarget(name: "WantasticKitTests", dependencies: ["WantasticKit"]),
        .testTarget(name: "WantasticTunnelTests", dependencies: ["WantasticTunnel"]),
        .testTarget(name: "WantasticControlTests", dependencies: ["WantasticControl"]),
        .testTarget(name: "WantasticTrayTests", dependencies: ["WantasticTray"]),
        .testTarget(name: "WantasticConsoleAPITests", dependencies: ["WantasticConsoleAPI"]),
        .testTarget(name: "WantasticConsoleTests", dependencies: ["WantasticConsole", "WantasticConsoleAPI"]),
        .testTarget(name: "WantasticAppModelTests", dependencies: ["WantasticAppModel"]),
        // The direct flavour's handover, identity import, update and XPC
        // policies: Foundation only, so `swift test` covers them.
        .target(name: "WantasticDirectKit"),
        .testTarget(name: "WantasticDirectKitTests", dependencies: ["WantasticDirectKit"]),
    ]
)

// The integration test runs the real Go core (core/libwantastic.a, from
// `make apple-core`) through GoCoreEngine. It is part of the package only
// with WANTASTIC_CORE_TESTS=1 in the environment, so the other test targets
// build and link without the archive:
//
//   make apple-core
//   WANTASTIC_CORE_TESTS=1 swift test --filter WantasticIntegrationTests
//
// An environment switch rather than a check for the file: SwiftPM caches
// the evaluated manifest (keyed on its text and environment, not on other
// files), so a file check would keep its first answer.
let coreDirectory = Context.packageDirectory + "/core"
if Context.environment["WANTASTIC_CORE_TESTS"] == "1" {
    package.targets.append(
        .testTarget(
            name: "WantasticIntegrationTests",
            dependencies: ["WantasticTunnel", "WantasticControl"],
            linkerSettings: [
                .unsafeFlags(["-L" + coreDirectory, "-lwantastic"]),
                // What the Go runtime and its net/crypto packages need.
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
                .linkedLibrary("resolv"),
            ]
        )
    )
}
