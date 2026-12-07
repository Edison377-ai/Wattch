// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "BatteryPower",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "Wattch", targets: ["Wattch"]),
        .executable(name: "BatteryProbe", targets: ["BatteryProbe"]),
        .executable(name: "BatteryPreview", targets: ["BatteryPreview"])
    ],
    targets: [
        .target(name: "BatteryCore"),
        .target(name: "BatteryUI", dependencies: ["BatteryCore"]),
        .executableTarget(name: "Wattch", dependencies: ["BatteryCore", "BatteryUI"]),
        .executableTarget(name: "BatteryProbe", dependencies: ["BatteryCore"]),
        .executableTarget(name: "BatteryPreview", dependencies: ["BatteryUI", "BatteryCore"])
    ]
)
