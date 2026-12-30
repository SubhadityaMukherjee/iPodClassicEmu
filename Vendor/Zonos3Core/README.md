# Zonos3Core (vendored)

The `Zonos3Core` target of [xocialize/mlx-zonos3-tts-swift](https://github.com/xocialize/mlx-zonos3-tts-swift)
v0.3.0 (commit `cf02734`), copied unchanged — a Swift-MLX port of Zyphra's
ZONOS3-Mini speech model. MIT; see `LICENSE` and `NOTICE.md` (weights are
Apache-2.0 from `Zyphra/ZONOS3-Mini`).

Why a copy instead of a SwiftPM dependency: the upstream package declares
`platforms: [.macOS(.v26)]` and links its text normalizer as a macOS-only
binary target, neither of which resolves for an iOS app. Only the core is
used here; the app downloads the weights `mlx-community/ZONOS3-Mini-swift-ptq`
at runtime (see `Sources/Features/Reader/ZonosEngine.swift`).

To update: copy `Sources/Zonos3Core` over `Sources/Zonos3Core` here, re-trim
`Package.swift`'s product list to what the sources import, and re-run the
Read Aloud device check (the core is parity-gated upstream against Zyphra's
own MLX implementation on the Mac only).
