// swift-tools-version: 6.0
import PackageDescription

let package = Package(name:"GlideKit", platforms:[.macOS(.v15)],
    products:[.library(name:"GlideKit",targets:["GlideKit"])],
    targets:[.target(name:"GlideKit"), .testTarget(name:"GlideKitTests", dependencies:["GlideKit"])], swiftLanguageModes:[.v5])
