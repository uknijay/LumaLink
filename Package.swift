// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "LumaLink", platforms: [.macOS(.v13)], targets: [
    .target(name: "VirtualKit", linkerSettings: [.linkedFramework("Foundation"), .linkedFramework("CoreGraphics")]),
    .executableTarget(name: "LumaLink", dependencies: ["VirtualKit"]),
    .testTarget(name: "LumaLinkTests", dependencies: ["LumaLink"])
])
