// swift-tools-version: 5.10
import PackageDescription

// Portable tests use the same sources that the iOS application compiles in Xcode.
let package = Package(
    name: "BearCore",
    platforms: [.macOS(.v13), .iOS(.v17)],
    targets: [
        .target(name: "PlayerPresentation", path: "Presentation", exclude: ["Tests"]),
        .testTarget(name: "PlayerPresentationTests", dependencies: ["PlayerPresentation"], path: "Presentation/Tests"),
        .target(
            name: "BearCore",
            path: "BearMusic",
            exclude: [
                "BearMusicApp.swift", "Assets.xcassets", "Car", "Resources", "Services", "Views",
                "Playback/PlayerEngine.swift", "Playback/NowPlayingController.swift",
                "Playback/WaveformStore.swift", "Playback/StreamPlayer.swift", "LaunchScreen.storyboard"
            ],
            sources: ["Core", "Playback/WaveformEnvelope.swift", "Playback/StreamPolicy.swift"]
        ),
        .testTarget(
            name: "BearCoreTests",
            dependencies: ["BearCore"],
            path: "Tests",
            exclude: [
                "PlaybackIntegrationTests.swift", "ImportIntegrationTests.swift", "DownloadTests.swift", "LyricsLookupTests.swift",
                "AudioCacheTests.swift", "MetadataTests.swift", "LXIntegrationTests.swift", "OnlineIntegrationTests.swift"
            ],
            sources: ["Core", "WaveformTests.swift", "StreamTests.swift"]
        )
    ]
)
