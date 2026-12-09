// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "with-intent",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "GuardCore", targets: ["GuardCore"]),
        .executable(name: "with-intent", targets: ["with-intent"]),
        .executable(name: "WithIntentApp", targets: ["WithIntentApp"])
    ],
    targets: [
        .target(
            name: "GuardCore",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Foundation")
            ]
        ),
        .executableTarget(
            name: "with-intent",
            dependencies: ["GuardCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Foundation")
            ]
        ),
        .executableTarget(
            name: "WithIntentApp",
            dependencies: ["GuardCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ServiceManagement")
            ]
        )
    ]
)
