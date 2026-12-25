// swift-tools-version: 6.0
//
// What the chat packages use of Apple's CryptoKit, under the same name, so that their tests also run
// on Linux. Only the Linux part of their manifests names this package; no app contains it.
import PackageDescription

let package = Package(
    name: "LinuxStandIns",
    products: [
        .library(name: "CryptoKit", targets: ["CryptoKit"])
    ],
    targets: [
        .target(name: "CryptoKit", path: "Sources/CryptoKit")
    ]
)
