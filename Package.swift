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
                "BearMusicApp.swift", "Assets.xcassets", "Car", "Resources", "Views",
                "Services/AudioCache.swift", "Services/AudioImporter.swift", "Services/DownloadStore.swift",
                "Services/LXInvocation.swift", "Services/LXJavaScript.swift", "Services/LXSource.swift",
                "Services/LXTransport.swift", "Services/MusicStore.swift", "Services/PlaybackResolver.swift",
                "Playback/PlayerEngine.swift", "Playback/NowPlayingController.swift",
                "Playback/WaveformStore.swift", "Playback/StreamPlayer.swift", "LaunchScreen.storyboard"
            ],
            sources: ["Core", "Playback/WaveformEnvelope.swift", "Playback/StreamPolicy.swift",
                      "Services/LyricsLookup.swift", "Services/MetadataRepair.swift"]
        ),
        .testTarget(
            name: "BearCoreTests",
            dependencies: ["BearCore"],
            path: "Tests",
            exclude: [
                "PlaybackIntegrationTests.swift", "ImportIntegrationTests.swift", "DownloadTests.swift",
                "AudioCacheTests.swift", "LXIntegrationTests.swift", "OnlineIntegrationTests.swift"
            ],
            sources: ["Core", "WaveformTests.swift", "StreamTests.swift", "LyricsLookupTests.swift", "MetadataTests.swift"]
        )
    ]
)
