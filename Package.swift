// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "swift-radial-controller",
  platforms: [.macOS(.v13)],
  products: [
    .library(name: "RadialController", targets: ["RadialController"]),
    .executable(name: "dial-demo", targets: ["dial-demo"]),
    .executable(name: "gesture-demo", targets: ["gesture-demo"]),
  ],
  targets: [
    .target(
      name: "RadialController",
      linkerSettings: [.linkedFramework("IOKit")]
    ),
    .executableTarget(
      name: "dial-demo",
      dependencies: ["RadialController"]
    ),
    .executableTarget(
      name: "gesture-demo",
      dependencies: ["RadialController"]
    ),
    .testTarget(
      name: "RadialControllerTests",
      dependencies: ["RadialController"]
    ),
  ]
)
