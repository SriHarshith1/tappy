// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ComputahMobile",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "ComputahMobileCore", targets: ["ComputahMobileCore"]),
        .library(name: "ComputahMobileKit", targets: ["ComputahMobileKit"]),
        .executable(name: "computah-sim", targets: ["computah-sim"]),
        .executable(name: "TappyMac", targets: ["TappyMac"]),
    ],
    dependencies: [
        // Open-source speech to text (MIT): Whisper on the Neural Engine. Only the WhisperKit product is used.
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift.git", from: "1.1.1"),
    ],
    targets: [
        .target(name: "ComputahMobileCore"),
        .target(name: "ComputahMobileKit", dependencies: ["ComputahMobileCore"]),
        .executableTarget(name: "computah-sim", dependencies: ["ComputahMobileCore"]),
        // Tappy for the Mac: menu-bar app, Whisper voice input, Accessibility "Hands" for real Mac apps.
        .executableTarget(name: "TappyMac", dependencies: [
            "ComputahMobileCore", .product(name: "WhisperKit", package: "argmax-oss-swift"),
        ], path: "Mac"),
        .testTarget(name: "ComputahMobileCoreTests", dependencies: ["ComputahMobileCore"]),
    ]
)
