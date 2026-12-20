// swift-tools-version: 6.0
import PackageDescription

/// iOS finds these symbols by name at run time. Nothing in the code refers to them, so the linker would drop them.
func keep(_ symbols: String...) -> LinkerSetting {
    .unsafeFlags(symbols.flatMap { ["-Xlinker", "-u", "-Xlinker", $0] })
}

let package = Package(
    name: "XPanLeica",
    platforms: [
        .iOS(.v17)
    ],
    products: [
        .library(
            name: "XPanLeica",
            targets: ["XPanLeica"]
        ),
        .library(
            name: "LockCapture",
            targets: ["LockCapture"]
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
            ],
            linkerSettings: [keep("_$s9XPanLeica16OpenCameraIntentVMn")]
        ),
        .target(
            name: "LockCapture",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [keep("_main", "_$s11LockCapture16OpenCameraIntentVMn")]
        )
    ]
)
