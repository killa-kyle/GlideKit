// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GlideKit",
    platforms: [.macOS(.v15)],
    products: ["GlideAssistant", "GlideMac", "GlideUI", "GlideVoice", "GlideHarness", "GlideMCP", "GlideToolLoop", "GlideOpenAI", "GlideKit"].map {
        .library(name: $0, targets: [$0])
    },
    targets: [
        .target(name: "GlideHarness", path: "Sources/GlideKit/Harness"),
        .target(name: "GlideMCP", dependencies: ["GlideHarness"], path: "Sources/GlideKit/MCP"),
        .target(name: "GlideToolLoop", dependencies: ["GlideHarness"], path: "Sources/GlideKit/ToolLoop"),
        .target(name: "GlideOpenAI", dependencies: ["GlideHarness", "GlideToolLoop"], path: "Sources/GlideKit/OpenAI"),
        .target(name: "GlideUI", dependencies: ["GlideVoice"], path: "Sources/GlideKit/UI"),
        .target(name: "GlideAssistant", dependencies: ["GlideCore", "GlideMac"], path: "Sources/GlideKit/Assistant"),
        .target(name: "GlideMac", dependencies: ["GlideCore", "GlideUI"], path: "Sources/GlideKit/Mac"),
        .target(name: "GlideVoice", dependencies: ["GlideHarness"], path: "Sources/GlideKit/Voice"),
        .target(name: "GlideKit", dependencies: ["GlideCore", "GlideMac", "GlideAssistant", "GlideUI"],
                path: "Sources/GlideKit/Umbrella"),
        .target(name: "GlideCore", dependencies: ["GlideVoice", "GlideHarness", "GlideMCP", "GlideToolLoop", "GlideOpenAI"],
                path: "Sources/GlideKit", exclude: ["Umbrella", "Assistant", "Mac", "UI", "Voice", "Harness", "MCP", "ToolLoop", "OpenAI"]),
        .testTarget(name: "GlideHarnessTests", dependencies: ["GlideHarness"]),
        .testTarget(name: "GlideKitTests", dependencies: ["GlideCore", "GlideAssistant", "GlideMac", "GlideUI", "GlideVoice", "GlideKit", "GlideMCP", "GlideToolLoop", "GlideOpenAI", "GlideHarness"])
    ],
    swiftLanguageModes: [.v5]
)
