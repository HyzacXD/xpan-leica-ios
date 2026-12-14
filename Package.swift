// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "XPanLeica",
    platforms: [
        .iOS(.v17)
    ],
    products: [
        .library(
            name: "XPanLeica",
            targets: ["XPanLeica"]
        )
    ],
    targets: [
        .target(
            name: "XPanLeica",
            resources: [
                .copy("Resources/luts"),
                .copy("Resources/sfx"),
                .copy("Resources/media"),
                .copy("Resources/leica_engine")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
