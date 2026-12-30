// swift-tools-version: 6.0
// Zonos3Core — the model core of xocialize/mlx-zonos3-tts-swift, vendored for
// iOS. The upstream package also ships Zyphra's text normalizer as a
// macOS-only binary, so this copy keeps just the core, which only needs MLX.
import PackageDescription

let package = Package(
    name: "Zonos3Core",
    platforms: [.iOS(.v18)],
    products: [.library(name: "Zonos3Core", targets: ["Zonos3Core"])],
    dependencies: [
        // The fork upstream uses (same package identity as its engine dependency).
        .package(url: "https://github.com/xocialize/mlx-swift", from: "0.32.4"),
    ],
    targets: [
        .target(
            name: "Zonos3Core",
            dependencies: [
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXFast", package: "mlx-swift"),
                .product(name: "MLXRandom", package: "mlx-swift"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
