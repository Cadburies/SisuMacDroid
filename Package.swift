// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SisuMacDroid",
    platforms: [.macOS("15.4")],
    products: [
        .library(name: "SisuMacDroidCore", targets: ["SisuMacDroidCore"]),
        .library(name: "SisuMacDroidDaemon", targets: ["SisuMacDroidDaemon"]),
        .executable(name: "sisumacdroid-adbprobe", targets: ["SisuMacDroidADBProbe"]),
        .executable(name: "sisumacdroid", targets: ["SisuMacDroidCLI"]),
    ],
    targets: [
        .target(name: "SisuMacDroidCore"),
        .target(name: "SisuMacDroidDaemon", dependencies: ["SisuMacDroidCore"]),
        .executableTarget(
            name: "SisuMacDroidADBProbe",
            dependencies: ["SisuMacDroidDaemon", "SisuMacDroidCore"]
        ),
        .executableTarget(name: "SisuMacDroidCLI", dependencies: ["SisuMacDroidCore"]),
        .testTarget(name: "SisuMacDroidCoreTests", dependencies: ["SisuMacDroidCore"]),
        .testTarget(
            name: "SisuMacDroidDaemonTests",
            dependencies: ["SisuMacDroidDaemon", "SisuMacDroidCore"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
