// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "WoodruffKit",
    platforms: [.iOS(.v17), .macOS(.v14), .macCatalyst(.v17), .tvOS(.v17)],
    products: [.library(name: "WoodruffKit", targets: ["WoodruffKit"])],
    // The alert rules GitHub's quick check can test (Foundation only): WoodruffKit hands them on to the apps.
    dependencies: [.package(path: "../AlertRules")],
    targets: [
        .target(name: "WoodruffKit", dependencies: [.product(name: "AlertRules", package: "AlertRules")]),
        // Fixtures: a few seconds of film in each layout the app's own player has to read (the Mac tests play them).
        .testTarget(name: "WoodruffKitTests", dependencies: ["WoodruffKit"], resources: [.copy("Fixtures")]),
        // The rules that frame a camera alert's picture, on the apps' own file: App/Shared/SubjectCrop.swift is linked
        // into this folder (the notification step compiles that file directly and can't use the kit, so the file
        // can't move here; this way its numbers are tested as they ship).
        .testTarget(name: "AlertPictureTests", dependencies: ["WoodruffKit"]),
    ]
)
