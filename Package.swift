// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ReflexValidationCore",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [.library(name: "ReflexValidationCore", targets: ["ReflexValidationCore"])],
    targets: [
        .target(name: "ReflexValidationCore"),
        .testTarget(name: "ReflexValidationCoreTests", dependencies: ["ReflexValidationCore"],
                    resources: [.copy("Golden")])
    ]
)
