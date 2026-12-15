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
            path: ".",
            exclude: [
                "BearMusic/BearMusicApp.swift", "BearMusic/Assets.xcassets", "BearMusic/Car",
                "BearMusic/Resources", "BearMusic/Views", "BearMusic/LaunchScreen.storyboard",
                "Tests", "Presentation", "scripts", "Config", "BearMusic.xcodeproj", "README.md",
                "Features/Tests", "Features/DownloadSession.swift", "Features/RemoteCatalogView.swift",
                "BearMusic/Services/AudioCache.swift", "BearMusic/Services/AudioImporter.swift",
                "BearMusic/Services/DownloadStore.swift", "BearMusic/Services/LXInvocation.swift",
                "BearMusic/Services/LXJavaScript.swift", "BearMusic/Services/LXSource.swift",
                "BearMusic/Services/LXTransport.swift", "BearMusic/Services/MusicStore.swift",
                "BearMusic/Services/PlaybackResolver.swift", "BearMusic/Playback/PlayerEngine.swift",
                "BearMusic/Playback/NowPlayingController.swift", "BearMusic/Playback/WaveformStore.swift",
                "BearMusic/Playback/StreamPlayer.swift"
            ],
            sources: ["BearMusic/Core", "BearMusic/Playback/WaveformEnvelope.swift", "BearMusic/Playback/StreamPolicy.swift",
                      "BearMusic/Services/LyricsLookup.swift", "BearMusic/Services/MetadataRepair.swift",
                      "Features/RemoteCatalog.swift", "Features/DownloadJournal.swift"]
        ),
        .testTarget(
            name: "FeatureTests", dependencies: ["BearCore"], path: "Features/Tests"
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
