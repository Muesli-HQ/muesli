// swift-tools-version: 5.9
import PackageDescription

// Native on-device INT4 speech recognition engine from dkaraush/tinyasr
// (Apache 2.0), packaged as a symbol-isolated static XCFramework + Swift wrapper.
// Rebuild with scripts/build_tinyasr_xcframework.sh.
let package = Package(
    name: "TinyASR",
    platforms: [
        .macOS("14.2"),
    ],
    products: [
        .library(name: "TinyASR", targets: ["TinyASR"]),
    ],
    targets: [
        .binaryTarget(
            name: "CTinyASR",
            path: "TinyASR.xcframework"
        ),
        .target(
            name: "TinyASR",
            dependencies: ["CTinyASR"],
            path: "Sources/TinyASR",
            linkerSettings: [
                .linkedLibrary("z"),
            ]
        ),
    ]
)
