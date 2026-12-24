// swift-tools-version: 6.0
//
// The chat sample's live transport (plan C3-31, pre-packaging integration):
// a `ChatTransportClient` over the experimental C live link
// (`Sources/CCyrinx/include/cyrinx/cyrinx_link.h`). Apps/Chat/LIVE.md describes
// what is connected and what is not.
//
// Two library targets keep the C dependency at the edge:
//   - CyrinxChatLive: the adapter (`LiveChatTransportClient`) written against a
//     small `LinkPort` protocol, the bench driver, and nothing from the Cyrinx
//     SDK, so its tests run against a scripted fake link.
//   - CyrinxChatLiveLink: the `LinkPort` backed by a real `cyrinx_link_t`, the
//     Mac's audio devices (`LiveLinkAudioIO`), and two links joined in process
//     for tests without sound. This is the only target that imports the
//     repository's root package: there is no packaged SDK yet (C3-27).
//
// CyrinxChatKit (the C3-28 contract package) stays free of any SDK dependency.
import PackageDescription

let package = Package(
    name: "CyrinxChatLive",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(name: "CyrinxChatLive", targets: ["CyrinxChatLive"]),
        .library(name: "CyrinxChatLiveLink", targets: ["CyrinxChatLiveLink"]),
        .executable(name: "chat-live-peer", targets: ["ChatLivePeer"]),
    ],
    dependencies: [
        .package(path: "../../CyrinxChatKit"),
        .package(path: "../CyrinxChatApp"),
        .package(path: "../../../.."),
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
        .target(
            name: "CyrinxChatLiveLink",
            dependencies: [
                "CyrinxChatLive",
                .product(name: "Cyrinx", package: RootPackage.identity),
                .product(name: "CCyrinx", package: RootPackage.identity),
            ],
            path: "Sources/CyrinxChatLiveLink"
        ),
        .executableTarget(
            name: "ChatLivePeer",
            dependencies: [
                "CyrinxChatLive",
                "CyrinxChatLiveLink",
                .product(name: "CyrinxChatKit", package: "CyrinxChatKit"),
                .product(name: "CyrinxChatApp", package: "CyrinxChatApp"),
            ],
            path: "Sources/ChatLivePeer"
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
        .testTarget(
            name: "CyrinxChatLiveLinkTests",
            dependencies: [
                "CyrinxChatLive",
                "CyrinxChatLiveLink",
                .product(name: "CyrinxChatKit", package: "CyrinxChatKit"),
                .product(name: "CyrinxChatApp", package: "CyrinxChatApp"),
                .product(name: "CCyrinx", package: RootPackage.identity),
            ],
            path: "Tests/CyrinxChatLiveLinkTests"
        ),
    ]
)

/// SwiftPM names a path dependency after its directory, so the repository root's identity is the
/// name of the checkout's directory (`cyrinx` in a plain clone, something else in a worktree).
enum RootPackage {
    static let identity: String = {
        let manifest = URL(fileURLWithPath: #filePath)
        let root = manifest.deletingLastPathComponent()  // CyrinxChatLive
            .deletingLastPathComponent()  // apple
            .deletingLastPathComponent()  // Chat
            .deletingLastPathComponent()  // Apps
            .deletingLastPathComponent()  // repository root
        return root.lastPathComponent.lowercased()
    }()
}

import Foundation
