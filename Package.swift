// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GlideKit",
    platforms: [.macOS(.v15)],
    products: ["GlideHarness", "GlideToolLoop", "GlideOpenAI", "GlideKit"].map {
        .library(name: $0, targets: [$0])
    },
    targets: [
        .target(name: "GlideHarness", path: "Sources/GlideKit/Harness"),
        .target(name: "GlideToolLoop", dependencies: ["GlideHarness"], path: "Sources/GlideKit/ToolLoop"),
        .target(name: "GlideOpenAI", dependencies: ["GlideHarness", "GlideToolLoop"], path: "Sources/GlideKit/OpenAI"),
        .target(name: "GlideKit", dependencies: ["GlideHarness", "GlideToolLoop", "GlideOpenAI"],
                exclude: ["Harness", "ToolLoop", "OpenAI"]),
        .testTarget(name: "GlideHarnessTests", dependencies: ["GlideHarness"]),
        .testTarget(name: "GlideKitTests", dependencies: ["GlideKit", "GlideToolLoop", "GlideOpenAI", "GlideHarness"])
    ],
    swiftLanguageModes: [.v5]
)
