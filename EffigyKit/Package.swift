// swift-tools-version: 6.0
import PackageDescription

// EffigyKit: everything the Mac app and the camera app share — the wire protocol, pairing,
// skeleton definitions, clock sync, calibration, fusion, cleanup, retargeting and export.
// It has no UI and no ARKit dependency, so its tests run with `swift test` on a Mac.
let package = Package(
    name: "EffigyKit",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "EffigyKit", targets: ["EffigyKit"])
    ],
    targets: [
        .target(name: "EffigyKit"),
        .testTarget(name: "EffigyKitTests", dependencies: ["EffigyKit"])
    ],
    swiftLanguageModes: [.v5]
)
