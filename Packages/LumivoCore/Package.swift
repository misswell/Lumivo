// swift-tools-version: 6.0
import PackageDescription

let modules = ["CameraCore", "PanasonicDriver", "TransferCore", "TransferStore", "CameraSimulator"]
let package = Package(
  name: "LumivoCore", platforms: [.iOS(.v18), .macOS(.v14)],
  products: modules.map { .library(name: $0, targets: [$0]) } + [
    .executable(name: "LumivoProbe", targets: ["LumivoProbe"])
  ],
  targets: [
    .systemLibrary(name: "CSQLite"), .systemLibrary(name: "COpenSSL"),
    .target(
      name: "CameraCore",
      dependencies: [.target(name: "COpenSSL", condition: .when(platforms: [.linux]))]),
    .target(name: "PanasonicDriver", dependencies: ["CameraCore"]),
    .target(
      name: "CameraSimulator", dependencies: ["CameraCore"], resources: [.process("Samples")]),
    .target(name: "TransferCore", dependencies: ["CameraCore"]),
    .target(name: "TransferStore", dependencies: ["CameraCore", "CSQLite"]),
    .executableTarget(
      name: "LumivoProbe", dependencies: ["PanasonicDriver", "TransferCore", "TransferStore"]),
  ]
    + modules.prefix(4).map {
      .testTarget(name: $0 + "Tests", dependencies: modules.map { .byName(name: $0) })
    })
