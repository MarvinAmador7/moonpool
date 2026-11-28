// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "Moonpool",
  platforms: [.macOS(.v14)],
  products: [
    .library(name: "Moonpool", targets: ["Moonpool"]),
    .library(name: "MoonpoolWire", targets: ["MoonpoolWire"]),
    .library(name: "MoonpoolClient", targets: ["MoonpoolClient"]),
    .executable(name: "moonpoold", targets: ["moonpoold"]),
    .executable(name: "mp", targets: ["mp"]),
  ],
  targets: [
    // Framing and message types for the socket protocol (SPEC §3.2) and the guest protocol (§3.5).
    .target(name: "MoonpoolWire"),
    // The in-process library: store, VM lifecycle, guest client.
    .target(
      name: "Moonpool",
      dependencies: ["MoonpoolWire"],
      linkerSettings: [.linkedFramework("Virtualization")]
    ),
    // The helper's socket server, as a library so it can be tested without the entitlement.
    .target(name: "MoonpoolHelper", dependencies: ["Moonpool", "MoonpoolWire"]),
    .executableTarget(
      name: "moonpoold",
      dependencies: ["MoonpoolHelper"],
      exclude: ["moonpoold.entitlements"]
    ),
    .target(name: "MoonpoolClient", dependencies: ["MoonpoolWire"]),
    .executableTarget(name: "mp", dependencies: ["MoonpoolClient"]),
    // Test fixtures: a fake agent that speaks SPEC §3.5 and a fake hypervisor.
    .target(name: "MoonpoolTestSupport", dependencies: ["Moonpool", "MoonpoolWire"], path: "Tests/MoonpoolTestSupport"),
    .testTarget(name: "MoonpoolWireTests", dependencies: ["MoonpoolWire"]),
    .testTarget(name: "MoonpoolTests", dependencies: ["Moonpool", "MoonpoolWire", "MoonpoolTestSupport"]),
    .testTarget(
      name: "MoonpoolHelperTests",
      dependencies: ["MoonpoolHelper", "MoonpoolClient", "Moonpool", "MoonpoolWire", "MoonpoolTestSupport"]
    ),
  ],
  swiftLanguageModes: [.v6]
)
