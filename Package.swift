// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CDManipulatorKaiMac",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "CDMulatorKai", targets: ["CDMulatorKai"])
    ],
    targets: [
        .target(
            name: "ScsiCore",
            path: "Sources/ScsiCore",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("DiskArbitration"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Foundation")
            ]
        ),
        .executableTarget(
            name: "CDMulatorKai",
            dependencies: ["ScsiCore"],
            path: "Sources/CDMulatorKai",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI")
            ]
        )
    ],
    cxxLanguageStandard: .cxx17
)
