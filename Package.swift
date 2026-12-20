// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Neosei",
    platforms: [
        .macOS(.v15),
        .iOS(.v18)
    ],
    products: [
        .library(name: "SharedCore", targets: ["SharedCore"]),
        .library(name: "TransportKit", targets: ["TransportKit"]),
        .library(name: "CVirtualDisplayBridge", targets: ["CVirtualDisplayBridge"]),
        .executable(name: "display-probe", targets: ["DisplayProbe"])
    ],
    dependencies: [
        .package(url: "https://github.com/n0-computer/iroh-ffi", exact: "1.2.0")
    ],
    targets: [
        .binaryTarget(
            name: "NeoseiTailscale",
            path: "Vendor/NeoseiTailscale.xcframework"
        ),
        .target(
            name: "CVirtualDisplayBridge",
            path: "Sources/CVirtualDisplayBridge",
            publicHeadersPath: "include"
        ),
        .target(
            name: "SharedCore",
            path: "Sources/SharedCore"
        ),
        .target(
            name: "TransportKit",
            dependencies: ["SharedCore", "NeoseiTailscale", .product(name: "IrohLib", package: "iroh-ffi")],
            path: "Sources/TransportKit",
            linkerSettings: [
                .linkedLibrary("resolv")
            ]
        ),
        .executableTarget(
            name: "DisplayProbe",
            dependencies: ["CVirtualDisplayBridge", "SharedCore"],
            path: "Sources/DisplayProbe",
            linkerSettings: [
                .linkedFramework("CoreGraphics", .when(platforms: [.macOS])),
                .linkedFramework("ScreenCaptureKit", .when(platforms: [.macOS])),
                .linkedFramework("VideoToolbox", .when(platforms: [.macOS])),
                .linkedFramework("CoreMedia", .when(platforms: [.macOS])),
                .linkedFramework("CoreVideo", .when(platforms: [.macOS]))
            ]
        ),
        .testTarget(
            name: "SharedCoreTests",
            dependencies: ["SharedCore", "TransportKit"],
            path: "Tests/SharedCoreTests"
        )
    ]
)
