// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "TVCore",
    defaultLocalization: "en",
    platforms: [.iOS("16.1")],
    products: [.library(name: "TVCore", targets: ["TVCore"])],
    dependencies: [
        .package(url: "https://github.com/pointfreeco/swift-perception", exact: "2.0.10"),
        // Keep macro tooling compatible with the Swift 6.0 compiler in Xcode 16.1.
        .package(url: "https://github.com/swiftlang/swift-syntax", exact: "600.0.1"),
        .package(url: "https://github.com/pointfreeco/xctest-dynamic-overlay", exact: "1.6.0")
    ],
    targets: [.target(name: "TVCore", dependencies: ["QuickJS", "TVMedia", "TVDisc", .product(name: "Perception", package: "swift-perception")], resources: [.process("Resources"), .copy("ScriptAssets")]),
        .target(name: "QuickJS", path: "Vendor/QuickJS", exclude: ["LICENSE", "UPSTREAM.md"], sources: ["quickjs.c", "libregexp.c", "libunicode.c", "dtoa.c", "TVScript.c"], publicHeadersPath: "include", cSettings: [.define("_GNU_SOURCE"), .define("QUICKJS_NG_BUILD"), .define("NDEBUG"), .unsafeFlags(["-w"], .when(configuration: .release))]),
        // Scripts/build-apple-ffmpeg.sh makes the library Vendor/FFmpeg links to.
        .binaryTarget(name: "DiscNative", path: "Vendor/DiscNative/DiscNative.xcframework"),
        .target(name: "TVDisc", dependencies: ["DiscNative"], publicHeadersPath: "include", linkerSettings: [.linkedLibrary("iconv"), .linkedFramework("CoreFoundation")]),
        .binaryTarget(name: "FFmpeg", path: "Vendor/FFmpeg/FFmpeg.xcframework"),
        .target(name: "TVMedia", dependencies: ["FFmpeg"], publicHeadersPath: "include", cSettings: [.define("NDEBUG")], linkerSettings: [.linkedLibrary("z"), .linkedLibrary("bz2"), .linkedLibrary("xml2"), .linkedLibrary("iconv"), .linkedFramework("Security"), .linkedFramework("AudioToolbox"), .linkedFramework("VideoToolbox"), .linkedFramework("CoreMedia"), .linkedFramework("CoreVideo"), .linkedFramework("CoreFoundation")]) ]
)
