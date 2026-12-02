// swift-tools-version: 5.8
import PackageDescription

let package = Package(
    name: "AwesomeTouchBar",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "AwesomeTouchBar", targets: ["AwesomeTouchBar"])
    ],
    targets: [
        .target(
            name: "ObjCBridge",
            path: "Sources/ObjCBridge",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("IOKit"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox")
            ]
        ),
        .executableTarget(
            name: "AwesomeTouchBar",
            dependencies: ["ObjCBridge"],
            path: "Sources/AwesomeTouchBar",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("IOKit"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox")
            ]
        )
    ]
)
