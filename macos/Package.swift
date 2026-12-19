// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "JarvisM5",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "JarvisM5", targets: ["JarvisM5"]),
        .executable(name: "jarvisctl", targets: ["jarvisctl"]),
        .library(name: "JarvisCore", targets: ["JarvisCore"]),
    ],
    targets: [
        .target(
            name: "JarvisCore",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .executableTarget(name: "JarvisM5", dependencies: ["JarvisCore"]),
        .executableTarget(name: "jarvisctl", dependencies: ["JarvisCore"]),
        .testTarget(name: "JarvisCoreTests", dependencies: ["JarvisCore"]),
    ],
    swiftLanguageModes: [.v5]
)
