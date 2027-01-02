// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "FileRay",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "FileRay", targets: ["FileRay"]),
        .library(name: "FileRayCore", targets: ["FileRayCore"])
    ],
    targets: [
        .target(
            name: "FileRayCore",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreServices"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .executableTarget(
            name: "FileRay",
            dependencies: ["FileRayCore"],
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
            name: "FileRayTestRunner",
            dependencies: ["FileRayCore"],
            path: "Tests/FileRayTestRunner"
        )
    ]
)
