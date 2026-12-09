// swift-tools-version:5.9
import PackageDescription

// The alert rules every Apple device runs, on Foundation alone: GitHub's quick check (Linux) tests them before a
// release ships, which it can't do for WoodruffKit (that needs a Mac). WoodruffKit hands them on to the apps.
let package = Package(
    name: "AlertRules",
    platforms: [.iOS(.v17), .macOS(.v14), .macCatalyst(.v17), .tvOS(.v17)],
    products: [.library(name: "AlertRules", targets: ["AlertRules"])],
    targets: [
        .target(name: "AlertRules"),
        // Fixtures: the Mac's picture message as the TVs' own tests read it (the tests open the file by its place).
        .testTarget(name: "AlertRulesTests", dependencies: ["AlertRules"], exclude: ["Fixtures"]),
    ]
)
