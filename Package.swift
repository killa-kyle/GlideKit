// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GlideKit",
    platforms: [.macOS(.v15)],
    products: ["GlideHarness", "GlideMCP", "GlideToolLoop", "GlideOpenAI", "GlideKit"].map {
        .library(name: $0, targets: [$0])
    },
    targets: [
        .target(name: "GlideHarness", path: "Sources/GlideKit/Harness"),
        .target(name: "GlideMCP", dependencies: ["GlideHarness"], path: "Sources/GlideKit/MCP"),
        .target(name: "GlideToolLoop", dependencies: ["GlideHarness"], path: "Sources/GlideKit/ToolLoop"),
        .target(name: "GlideOpenAI", dependencies: ["GlideHarness", "GlideToolLoop"], path: "Sources/GlideKit/OpenAI"),
        .target(name: "GlideKit", dependencies: ["GlideHarness", "GlideMCP", "GlideToolLoop", "GlideOpenAI"],
                exclude: ["Harness", "MCP", "ToolLoop", "OpenAI"]),
        .testTarget(name: "GlideHarnessTests", dependencies: ["GlideHarness"]),
        .testTarget(name: "GlideKitTests", dependencies: ["GlideKit", "GlideMCP", "GlideToolLoop", "GlideOpenAI", "GlideHarness"])
    ],
    swiftLanguageModes: [.v5]
)
