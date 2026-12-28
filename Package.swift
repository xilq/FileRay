// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Anything",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "Anything", targets: ["Anything"]),
        .library(name: "AnythingCore", targets: ["AnythingCore"])
    ],
    targets: [
        .target(
            name: "AnythingCore",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreServices"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .executableTarget(
            name: "Anything",
            dependencies: ["AnythingCore"],
            resources: [
                .copy("Resources/AppIcon.png")
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreServices"),
                .linkedFramework("QuickLookUI"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .executableTarget(
            name: "AnythingTestRunner",
            dependencies: ["AnythingCore"],
            path: "Tests/AnythingTestRunner"
        )
    ]
)
