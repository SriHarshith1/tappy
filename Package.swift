// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ComputahMobile",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "ComputahMobileCore", targets: ["ComputahMobileCore"]),
        .library(name: "ComputahMobileKit", targets: ["ComputahMobileKit"]),
        .executable(name: "computah-sim", targets: ["computah-sim"]),
    ],
    targets: [
        .target(name: "ComputahMobileCore"),
        .target(name: "ComputahMobileKit", dependencies: ["ComputahMobileCore"]),
        .executableTarget(name: "computah-sim", dependencies: ["ComputahMobileCore"]),
        .testTarget(name: "ComputahMobileCoreTests", dependencies: ["ComputahMobileCore"]),
    ]
)
