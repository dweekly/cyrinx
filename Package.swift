// swift-tools-version: 6.0
import PackageDescription

// The tests that need Apple frameworks or the Cyrinx Swift library, which does.
let appleOnlyTests = [
    "AppleAudioCallbackTests.swift",
    "AudioSessionPolicyTests.swift",
    "BatchPHYConcurrencyTests.swift",
    "BatchPHYScrambledTests.swift",
    "BatchPHYTests.swift",
    "CyrinxAcousticCalibrationTests.swift",
    "CyrinxAcousticPHYTests.swift",
    "CyrinxAudioResamplerTests.swift",
    "CyrinxAudioStubTests.swift",
    "CyrinxBulkPHYProfileTests.swift",
    "CyrinxBulkPHYTests.swift",
    "CyrinxBulkReceiverContractTests.swift",
    "CyrinxBulkTXTests.swift",
    "CyrinxControlChannelTests.swift",
    "CyrinxDeskDeadTonesTests.swift",
    "CyrinxDeskProfileTests.swift",
    "CyrinxGoldenVectorTests.swift",
    "CyrinxPHYSequentialTests.swift",
    "CyrinxRepositioningTests.swift",
    "CyrinxSounderTests.swift",
    "CyrinxTests.swift",
    "CyrinxVDSPPHYTests.swift",
    "LiveLinkTextTests.swift",
    "ReleasedWaveformTests.swift",
    "SessionAudioDeviceTests.swift",
    "StreamAudioAdapterTests.swift",
    "StreamAudioLinkTests.swift",
    "StreamAudioTestSupport.swift",
    "StreamAudioTimingTests.swift",
    "ToneCodecRoundTripTests.swift"
]

// The tests that scripts/test-accelerate.sh runs again with Apple's FFT.
let transformTests = [
    "CyrinxBulkPHYTests.swift",
    "CyrinxBulkTXTests.swift",
    "CyrinxDeskDeadTonesTests.swift",
    "CyrinxDeskProfileTests.swift",
    "CyrinxGoldenVectorTests.swift",
    "CyrinxScrambledBatchTests.swift",
    "CyrinxScrambledGoldenTests.swift",
    "CyrinxScramblerPeakTests.swift",
    "CyrinxStreamTXWaveformTests.swift",
    "ReleasedWaveformTests.swift"
]

// Tests of the C core that a pull request also runs on a Mac (scripts/test-package.sh --mac-only).
// The rest it runs only on Linux. These depend most on the platform: Apple's CryptoKit as an
// independent reference, number formatting and locales, the allocator, threads, and arithmetic
// close to a threshold or to zero.
let macCoreTests = [
    "CyrinxABIBaseTests.swift",
    "CyrinxControlEncodeTests.swift",
    "CyrinxControlRxTests.swift",
    "CyrinxDiagFuzzTests.swift",
    "CyrinxDiagJSONTests.swift",
    "CyrinxDiagKindsTests.swift",
    "CyrinxDiagRecorderTests.swift",
    "CyrinxMeasureDecayEdgeTests.swift",
    "CyrinxStreamTXRealtimeTests.swift",
    "CyrinxStreamTXThreadTests.swift"
]

// Helpers that group uses besides the shared ones.
let macCoreSupport = [
    "DiagBundleSupport.swift",
    "DiagFixture.swift",
    "DiagTestSupport.swift",
    "MeasureTestSupport.swift",
    "ReleaseCheck.swift",
    "SessionEngineSupport.swift"
]

// Helpers more than one group uses.
let sharedTestSupport = [
    "C3ContractTestSupport.swift",
    "C3V2Support.swift",
    "ControlRxSupport.swift",
    "ControlTestSupport.swift",
    "DeskChannel.swift",
    "GoldenVectors.swift",
    "SanitizerRunSupport.swift",
    "StreamRXSupport.swift",
    "StreamTXTestSupport.swift"
]

// Compiling every test file takes minutes, so a script that runs one group compiles only that:
// it sets CYRINX_TEST_FILES to "apple-only", "transform" or "mac". A plain `swift test` compiles them
// all (nil). A helper missing from the lists above is a compile error, not a skipped test.
let compiledTests: [String]? =
    switch Context.environment["CYRINX_TEST_FILES"] {
    case "apple-only": appleOnlyTests + sharedTestSupport
    case "transform": transformTests + sharedTestSupport
    case "mac": appleOnlyTests + macCoreTests + macCoreSupport + sharedTestSupport
    default: nil
    }

// On Linux the test target leaves out the Apple-only files and tests the C core alone:
// `swift build --product cyrinxPackageTests`, then `swift test --skip-build`.
// scripts/test-sanitizers.sh does this.
#if os(Linux)
    let testedLibraries: [Target.Dependency] = ["CCyrinx"]
    let excludedTests = appleOnlyTests
#else
    let testedLibraries: [Target.Dependency] = ["Cyrinx", "CCyrinx", "CCyrinxAudioBridge"]
    let excludedTests: [String] = []
#endif

let package = Package(
    name: "cyrinx",
    platforms: [
        .macOS(.v13),
        .iOS(.v17)
    ],
    products: [
        .library(name: "CCyrinx", targets: ["CCyrinx"]),
        .library(name: "Cyrinx", targets: ["Cyrinx"]),
        // Experimental: messages by sound for an app (docs/MESSAGING.md).
        .library(name: "CyrinxMessaging", targets: ["CyrinxMessaging"]),
        .executable(name: "cyrinx-example-loopback", targets: ["ExampleLoopback"]),
        .executable(name: "cyrinx-example-multiplex", targets: ["ExampleMultiplex"]),
        .executable(name: "cyrinx-example-large-payload", targets: ["ExampleLargePayload"]),
        .executable(name: "cyrinx-example-android-hil", targets: ["ExampleAndroidHIL"]),
        .executable(name: "cyrinx-example-adaptive-bulk", targets: ["ExampleAdaptiveBulk"]),
        .executable(name: "cyrinx-example-add-to-your-app", targets: ["ExampleAddToYourApp"]),
        .executable(name: "cyrinx-sim-bench", targets: ["SimulationBench"]),
        .executable(name: "cyrinx-stream-rx-bench", targets: ["StreamRxBench"]),
        .executable(name: "cyrinx-stream-tx-bench", targets: ["StreamTxBench"]),
        .executable(name: "cyrinx-air-send", targets: ["AirSend"]),
        .executable(name: "cyrinx-air-receive", targets: ["AirReceive"]),
        .executable(name: "cyrinx-air-link", targets: ["AirLink"]),
        .executable(name: "cyrinx-diag-json", targets: ["DiagJSON"])
    ],
    targets: [
        .target(
            name: "CCyrinx",
            path: "Sources/CCyrinx",
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("."),
                // vendored KISS FFT (BSD-3) for the portable bulk-PHY OFDM core,
                // compiled in double precision to match the numpy oracle.
                .headerSearchPath("kissfft"),
                .define("kiss_fft_scalar", to: "double")
            ],
            // A Swift program gets the maths library with Foundation; one written in C needs this.
            linkerSettings: [.linkedLibrary("m", .when(platforms: [.linux, .android]))]
        ),
        // Real-time PCM bridge of the Apple audio adapter (C3-14): the code an audio callback
        // runs, in C so it runs no Swift runtime code. Internal to the package, not a product.
        .target(
            name: "CCyrinxAudioBridge",
            dependencies: ["CCyrinx"],
            path: "Sources/CCyrinxAudioBridge",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("AudioToolbox", .when(platforms: [.macOS, .iOS])),
                .linkedFramework("CoreAudio", .when(platforms: [.macOS]))
            ]
        ),
        .target(
            name: "Cyrinx",
            dependencies: ["CCyrinx", "CCyrinxAudioBridge"],
            path: "Sources/Cyrinx"
        ),
        .target(
            name: "CyrinxMessaging",
            dependencies: ["CCyrinx", .target(name: "Cyrinx", condition: .when(platforms: [.macOS]))],
            path: "Sources/CyrinxMessaging"
        ),
        .executableTarget(
            name: "ExampleLoopback",
            dependencies: ["Cyrinx"],
            path: "Examples/Loopback"
        ),
        .executableTarget(
            name: "ExampleMultiplex",
            dependencies: ["Cyrinx"],
            path: "Examples/Multiplex"
        ),
        .executableTarget(
            name: "ExampleLargePayload",
            dependencies: ["Cyrinx"],
            path: "Examples/LargePayload"
        ),
        .executableTarget(
            name: "ExampleAndroidHIL",
            dependencies: ["Cyrinx"],
            path: "Examples/AndroidHIL"
        ),
        .executableTarget(
            name: "ExampleAdaptiveBulk",
            dependencies: ["Cyrinx"],
            path: "Examples/AdaptiveBulk"
        ),
        .executableTarget(
            name: "ExampleAddToYourApp",
            dependencies: ["CyrinxMessaging"],
            path: "Examples/AddToYourApp"
        ),
        .executableTarget(
            name: "SimulationBench",
            dependencies: ["Cyrinx"],
            path: "Examples/SimulationBench"
        ),
        .executableTarget(
            name: "StreamRxBench",
            dependencies: ["CCyrinx", "CRealtimeProbe"],
            path: "Examples/StreamRxBench"
        ),
        .executableTarget(
            name: "StreamTxBench",
            dependencies: ["CCyrinx", "CRealtimeProbe"],
            path: "Examples/StreamTxBench"
        ),
        .executableTarget(
            name: "AirSend",
            dependencies: ["Cyrinx"],
            path: "Examples/AirSend"
        ),
        .executableTarget(
            name: "AirReceive",
            dependencies: ["Cyrinx"],
            path: "Examples/AirReceive"
        ),
        .executableTarget(
            name: "AirLink",
            dependencies: ["Cyrinx"],
            path: "Examples/AirLink"
        ),
        // Prints a diagnostic support bundle as JSON (docs/DIAGNOSTICS.md).
        .executableTarget(
            name: "DiagJSON",
            dependencies: ["CCyrinx"],
            path: "Examples/DiagJSON"
        ),
        // Test-support C target: a minimal loader for the bulk-PHY golden
        // vectors (PR 1.1). Not a product — used only by CyrinxTests to prove
        // the portable-C side can read/size the golden artifacts.
        .target(
            name: "CGoldenVectors",
            path: "Tests/CGoldenVectors",
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath(".")
            ]
        ),
        // Test-support C target: a consumer compiled against a snapshot of the
        // profile header from before the v2 profile type, linked against the
        // present library. Not a product.
        .target(
            name: "CV1HeaderConsumer",
            dependencies: ["CCyrinx"],
            path: "Tests/CV1HeaderConsumer",
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath(".")
            ]
        ),
        // Test-support C target: measures a transmitted frame before the clip, by
        // calling the library's internal modulator. Not a product.
        .target(
            name: "CScramblerDiagnostics",
            dependencies: ["CCyrinx"],
            path: "Tests/CScramblerDiagnostics",
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath(".")
            ]
        ),
        // Test-support C target: the simulated air between two live links. Not a product.
        .target(
            name: "CLinkChannel",
            path: "Tests/CLinkChannel",
            publicHeadersPath: "include"
        ),
        // Test-support C target: counts allocator calls made by one thread inside a marked
        // window, to prove the streaming transmitter's render path does not allocate. Not a
        // product.
        .target(
            name: "CRealtimeProbe",
            path: "Tests/CRealtimeProbe",
            publicHeadersPath: "include"
        ),
        // Test-support C target: fault injection for the streaming receiver's
        // real-time-path negative controls, through its internal header. Not a
        // product.
        .target(
            name: "CStreamRxDiagnostics",
            dependencies: ["CCyrinx"],
            path: "Tests/CStreamRxDiagnostics",
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath(".")
            ]
        ),
        .testTarget(
            name: "CyrinxTests",
            dependencies: testedLibraries + [
                "CGoldenVectors", "CV1HeaderConsumer", "CScramblerDiagnostics", "CRealtimeProbe",
                "CStreamRxDiagnostics", "CLinkChannel"
            ],
            path: "Tests/CyrinxTests",
            exclude: excludedTests,
            sources: compiledTests
        ),
        .testTarget(
            name: "CyrinxMessagingTests",
            dependencies: ["CyrinxMessaging", "CCyrinx"],
            path: "Tests/CyrinxMessagingTests"
        )
    ]
)
