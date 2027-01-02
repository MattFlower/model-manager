// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ModelVault",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "ModelVaultCore", targets: ["ModelVaultCore"]),
        .executable(name: "modelvault-cli", targets: ["ModelVaultCLI"]),
        .executable(name: "ModelVault", targets: ["ModelVaultApp"])
    ],
    targets: [
        .target(
            name: "ModelVaultCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("IOKit")
            ]
        ),
        .executableTarget(
            name: "ModelVaultCLI",
            dependencies: ["ModelVaultCore"]
        ),
        .executableTarget(
            name: "ModelVaultApp",
            dependencies: ["ModelVaultCore"],
            resources: [
                .copy("Resources/AppIcon.icns")
            ]
        ),
        .testTarget(
            name: "ModelVaultCoreTests",
            dependencies: ["ModelVaultCore"]
        ),
        .testTarget(
            name: "ModelVaultCLITests",
            dependencies: ["ModelVaultCLI", "ModelVaultCore"]
        ),
        .testTarget(
            name: "ModelVaultAppTests",
            dependencies: ["ModelVaultApp", "ModelVaultCore"]
        )
    ]
)
