// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AetherEngine",
    platforms: [.iOS("16.1")],
    products: [.library(name: "AetherEngine", targets: ["AetherEngine"])],
    dependencies: [
        .package(url: "https://github.com/superuser404notfound/FFmpegBuild", exact: "3.19.3"),
        .package(url: "https://github.com/superuser404notfound/LibDovi", exact: "2.1.0")
    ],
    targets: [
        .target(name: "AetherEngine", dependencies: [
            .product(name: "AetherFFmpegBuild", package: "FFmpegBuild"),
            .product(name: "Dovi", package: "LibDovi")
        ], linkerSettings: [
            .linkedFramework("AVFoundation"), .linkedFramework("AVKit"), .linkedFramework("CoreMedia"),
            .linkedFramework("CoreVideo"), .linkedFramework("VideoToolbox"), .linkedFramework("AudioToolbox")
        ])
    ]
)
