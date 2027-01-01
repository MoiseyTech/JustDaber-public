// swift-tools-version: 5.10
import PackageDescription
import Foundation

let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let whisperLibDir = "\(packageRoot)/Vendor/whisper/lib"
let sherpaLibDir = "\(packageRoot)/Vendor/sherpa-onnx/lib"

let engineLinkerSettings: [LinkerSetting] = [
    .unsafeFlags([
        "-L\(whisperLibDir)",
        "-L\(sherpaLibDir)",
        "-lwhisper",
        "-lggml",
        "-lggml-cpu",
        "-lggml-metal",
        "-lggml-blas",
        "-lggml-base",
        "-lsherpa-onnx-c-api",
        "-lsherpa-onnx-core",
        "-lkaldi-decoder-core",
        "-lkaldi-hmm-gmm-core",
        "-lkaldi-native-io-core",
        "-lsherpa-onnx-kaldifst-core",
        "-lsherpa-onnx-fstfar",
        "-lsherpa-onnx-fst",
        "-lsherpa-onnx-fstlookahead",
        "-lsherpa-onnx-fstngram",
        "-lkaldi-native-fbank-core",
        "-lkissfft-float",
        "-lonnxruntime",
        "-lssentencepiece_core",
        "-lutf8proc"
    ]),
    .linkedLibrary("c++"),
    .linkedFramework("Accelerate"),
    .linkedFramework("Metal"),
    .linkedFramework("MetalKit"),
    .linkedFramework("CoreML"),
    .linkedFramework("Foundation")
]

let package = Package(
    name: "JustDaber",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "JustDaber", targets: ["JustDaberApp"]),
        .executable(name: "JustDaberBench", targets: ["JustDaberBench"]),
        .library(name: "JustDaberCore", targets: ["JustDaberCore"])
    ],
    targets: [
        .target(
            name: "CWhisper",
            path: "Sources/CWhisper",
            publicHeadersPath: "include"
        ),
        .target(
            name: "CSherpaOnnx",
            path: "Sources/CSherpaOnnx",
            publicHeadersPath: "include"
        ),
        .target(
            name: "CRNNoise",
            path: "Sources/CRNNoise",
            publicHeadersPath: "include"
        ),
        .target(
            name: "JustDaberCore",
            path: "Sources/JustDaberCore"
        ),
        .target(
            name: "JustDaberAudio",
            dependencies: ["JustDaberCore", "CRNNoise"],
            path: "Sources/JustDaberAudio",
            linkerSettings: [
                .unsafeFlags(["-L\(packageRoot)/Vendor/rnnoise/lib", "-lrnnoise"]),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox")
            ]
        ),
        .target(
            name: "JustDaberProcessing",
            dependencies: ["JustDaberCore"],
            path: "Sources/JustDaberProcessing"
        ),
        .target(
            name: "JustDaberEngines",
            dependencies: ["JustDaberCore", "JustDaberAudio", "JustDaberProcessing", "CWhisper", "CSherpaOnnx"],
            path: "Sources/JustDaberEngines",
            linkerSettings: engineLinkerSettings
        ),
        .target(
            name: "JustDaberDelivery",
            dependencies: ["JustDaberCore"],
            path: "Sources/JustDaberDelivery",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("Security")
            ]
        ),
        .executableTarget(
            name: "JustDaberApp",
            dependencies: [
                "JustDaberCore",
                "JustDaberAudio",
                "JustDaberProcessing",
                "JustDaberEngines",
                "JustDaberDelivery"
            ],
            path: "Sources/JustDaberApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Carbon"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AVFoundation")
            ]
        ),
        .executableTarget(
            name: "JustDaberBench",
            dependencies: [
                "JustDaberCore",
                "JustDaberAudio",
                "JustDaberProcessing",
                "JustDaberEngines",
                "JustDaberDelivery"
            ],
            path: "Sources/JustDaberBench",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation")
            ]
        ),
        .testTarget(
            name: "JustDaberTests",
            dependencies: [
                "JustDaberApp",
                "JustDaberBench",
                "JustDaberCore",
                "JustDaberAudio",
                "JustDaberProcessing",
                "JustDaberEngines",
                "JustDaberDelivery"
            ],
            path: "Tests/JustDaberTests"
        )
    ]
)
