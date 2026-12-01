// swift-tools-version: 6.0
//
// The chat sample's live transport (plan C3-31, pre-packaging integration):
// a `ChatTransportClient` over the experimental C live link
// (`Sources/CCyrinx/include/cyrinx/cyrinx_link.h`). Apps/Chat/LIVE.md describes
// what is connected and what is not.
//
// CyrinxChatLive is the adapter (`LiveChatTransportClient`) written against a
// small `LinkPort` protocol, plus the bench driver, with nothing from the
// Cyrinx SDK, so its tests run against a scripted fake link. CyrinxChatKit
// (the C3-28 contract package) stays free of any SDK dependency.
import PackageDescription

let package = Package(
    name: "CyrinxChatLive",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(name: "CyrinxChatLive", targets: ["CyrinxChatLive"])
    ],
    dependencies: [
        .package(path: "../../CyrinxChatKit"),
        .package(path: "../CyrinxChatApp"),
    ],
    targets: [
        .target(
            name: "CyrinxChatLive",
            dependencies: [
                .product(name: "CyrinxChatKit", package: "CyrinxChatKit"),
                .product(name: "CyrinxChatApp", package: "CyrinxChatApp"),
            ],
            path: "Sources/CyrinxChatLive"
        ),
        .testTarget(
            name: "CyrinxChatLiveTests",
            dependencies: [
                "CyrinxChatLive",
                .product(name: "CyrinxChatKit", package: "CyrinxChatKit"),
                .product(name: "CyrinxChatApp", package: "CyrinxChatApp"),
            ],
            path: "Tests/CyrinxChatLiveTests"
        ),
    ]
)
