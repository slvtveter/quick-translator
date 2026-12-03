// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "QuickTranslate",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "TranslatorCore",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .executableTarget(
            name: "QuickTranslate",
            dependencies: ["TranslatorCore"]
        ),
        .executableTarget(
            name: "qt-check",
            dependencies: ["TranslatorCore"]
        ),
    ]
)
