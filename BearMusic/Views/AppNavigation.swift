import SwiftUI

enum AppRoute: Hashable {
    case radio, search(String), library, queue, sources, downloads
    case section(LibrarySection), songInfo(UUID), lyrics(UUID)

    #if DEBUG && targetEnvironment(simulator)
    var previewName: String? {
        switch self {
        case .radio: "radio"
        case .library: "library"
        case .queue: "queue"
        case .search: "search"
        case .sources: "sources"
        case .songInfo: "songInfo"
        case .downloads: "downloads"
        default: nil
        }
    }
    #endif
}

/// Playback and its lyric scroll position live at the root, even while browsing
/// several pages. A track selection can return to the player in one operation.
struct AppNavigation: View {
    @EnvironmentObject private var store: MusicStore

    var body: some View {
        NavigationStack(path: $store.path) {
            PlayerScreen(player: store.player)
                .navigationTitle("正在播放")
                .navigationBarTitleDisplayMode(.inline)
                .navigationDestination(for: AppRoute.self) { route in
                    destination(route)
                        .toolbar(.visible, for: .navigationBar)
                        #if DEBUG && targetEnvironment(simulator)
                        .task { await reportPreview(route) }
                        #endif
                }
        }
        .environmentObject(store.downloads)
    }

    @ViewBuilder private func destination(_ route: AppRoute) -> some View {
        switch route {
        case .search(let query): SearchView(initial: query)
        case .radio: RadioView()
        case .sources: SourceSettingsView()
        case .library: LibraryView(page: .library, player: store.player)
        case .queue: LibraryView(page: .queue, player: store.player)
        case .section(let section): LibraryView(section: section, player: store.player)
        case .downloads: DownloadsView()
        case .songInfo(let id), .lyrics(let id):
            if let track = store.library.track(id) {
                if case .lyrics = route { LyricSearchView(track: track) }
                else { SongInfoView(track: track) }
            } else {
                ContentUnavailableView("这首歌已移出曲库", systemImage: "music.note")
            }
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    private func reportPreview(_ route: AppRoute) async {
        let args = ProcessInfo.processInfo.arguments
        guard let name = route.previewName, let index = args.firstIndex(of: "-preview"),
              args.indices.contains(index + 1), args[index + 1] == name else { return }
        do { try await Task.sleep(for: .milliseconds(1200)) } catch { return }
        guard !Task.isCancelled, store.path.last == route else { return }
        let marker = URL.cachesDirectory.appending(path: "BearMusicPreview." + name)
        try? Data(name.utf8).write(to: marker, options: .atomic)
    }
    #endif
}
