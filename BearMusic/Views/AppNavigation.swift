import SwiftUI

enum LyricEntry: Hashable { case search, simplified, paste }

enum AppRoute: Hashable {
    case radio, search(String), library, queue, sources, downloads
    case section(LibrarySection), songInfo(UUID), lyrics(UUID, LyricEntry = .search)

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

extension Color {
    static let polarMint = Color(red: 0.40, green: 1, blue: 0.89)
    static let auroraLilac = Color(red: 0.71, green: 0.59, blue: 1)
    static let berry = Color(red: 1, green: 0.45, blue: 0.66)
    static let midnight = Color(red: 0.034, green: 0.045, blue: 0.096)
}

enum MusicStyle {
    static let corner: CGFloat = 20
    static let gutter: CGFloat = 18
    static let label = Font.system(.subheadline, design: .rounded, weight: .semibold)
    static let digits = Font.system(.caption, design: .rounded, weight: .medium).monospacedDigit()
    static let spring = Animation.interpolatingSpring(mass: 1, stiffness: 245, damping: 24)
    static let rim = LinearGradient(colors: [.white.opacity(0.22), .white.opacity(0.05),
                                             .white.opacity(0.1)],
                                    startPoint: .topLeading, endPoint: .bottomTrailing)
}

extension View {
    func glassCard(_ tint: Color = .white, radius: CGFloat = MusicStyle.corner) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return self
            .background {
                LinearGradient(colors: [tint.opacity(0.13), tint.opacity(0.025), .clear],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .background(.ultraThinMaterial)
                    .clipShape(shape)
            }
            .overlay { shape.strokeBorder(MusicStyle.rim).allowsHitTesting(false) }
    }

    func glassPill(_ tint: Color = .white) -> some View {
        background(tint.opacity(0.09), in: Capsule())
            .background(.ultraThinMaterial, in: Capsule())
            .overlay { Capsule().strokeBorder(MusicStyle.rim).allowsHitTesting(false) }
    }
}

/// The inset participates in ScrollView/List layout, including above the keyboard.
private struct MiniPlayer: View {
    @EnvironmentObject private var store: MusicStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var player: PlayerEngine
    @GestureState(resetTransaction: Transaction(animation: MusicStyle.spring)) private var offset: CGFloat = 0
    @State private var feedback = 0

    var body: some View {
        if let track = store.library.current {
            HStack(spacing: 4) {
                title(track)
                transport
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .background(Color.midnight.opacity(0.42), in: RoundedRectangle(cornerRadius: MusicStyle.corner))
            .glassCard(.polarMint)
            .overlay(alignment: .bottom) { progress(track).padding(.horizontal, 17) }
            .shadow(color: .black.opacity(0.35), radius: 13, y: 7)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .sensoryFeedback(.selection, trigger: feedback)
        }
    }

    private func title(_ track: Track) -> some View {
        HStack(spacing: 12) {
            ArtworkView(track: track, thumbnail: true)
                .id(store.artworkRevision)
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(track.title).font(MusicStyle.label).foregroundStyle(.white)
                Text(track.artist.isEmpty ? "未知歌手" : track.artist)
                    .font(.caption).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.up").font(.caption.bold()).foregroundStyle(.secondary)
        }
        .id(track.id)
        .transition(.opacity)
        .offset(x: reduceMotion ? 0 : offset)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: track.id)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 10)
                .updating($offset) { drag, value, _ in
                    let dx = drag.translation.width
                    value = dx / (2 + abs(dx) / 18)
                }
                .onEnded { drag in
                    guard track.id == store.library.current?.id,
                          let direction = CoverTravel.horizontalSwipe(drag.translation,
                              projected: drag.predictedEndTranslation) else { return }
                    change(direction)
                }
                .exclusively(before: TapGesture().onEnded { expand() })
        )
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("展开播放器，左右轻扫切歌")
        .accessibilityAction { expand() }
        .accessibilityAction(named: "下一首") { change(.next) }
        .accessibilityAction(named: "上一首") { change(.previous) }
    }

    private var transport: some View {
        let busy = store.resolving || store.tuning || (player.isLoading && player.wantsPlayback)
        return Button {
            feedback &+= 1
            store.togglePlayback()
        } label: {
            ZStack {
                Circle().fill(Color.polarMint).padding(3)
                if busy {
                    ProgressView().tint(.midnight)
                    Image(systemName: "stop.fill").font(.system(size: 8))
                } else {
                    Image(systemName: player.wantsPlayback ? "pause.fill" : "play.fill")
                        .font(.system(size: 17, weight: .bold))
                        .contentTransition(.opacity)
                        .symbolEffect(.bounce, value: reduceMotion ? false : player.wantsPlayback)
                }
            }
            .foregroundStyle(Color.midnight)
            .frame(width: 46, height: 46)
        }
        .buttonStyle(PlayerPressStyle())
        .accessibilityLabel(busy ? "停止载入" : player.wantsPlayback ? "暂停" : "播放")
    }

    private func progress(_ track: Track) -> some View {
        let active = player.current?.id == track.id
        let duration = active && player.duration > 0 ? player.duration : track.duration
        let time = active ? player.elapsed : store.library.position
        let fraction = duration > 0 && time.isFinite ? min(1, max(0, time / duration)) : 0
        return GeometryReader { geo in
            Capsule().fill(.white.opacity(0.16))
                .overlay(alignment: .leading) {
                    Capsule().fill(Color.polarMint)
                        .frame(width: geo.size.width * CGFloat(fraction))
                        .animation(reduceMotion ? nil : .linear(duration: 0.18), value: fraction)
                }
        }
        .frame(height: 2)
        .accessibilityHidden(true)
    }

    private func change(_ direction: SongDirection) {
        feedback &+= 1
        if direction == .next { store.next() } else { store.previous() }
    }

    private func expand() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
            store.path.removeAll()
        }
    }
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
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            MiniPlayer(player: store.player)
                        }
                        .toolbar(.visible, for: .navigationBar)
                        #if DEBUG && targetEnvironment(simulator)
                        .task { await reportPreview(route) }
                        #endif
                }
        }
        .environmentObject(store.downloads)
        .toolbarBackground(.hidden, for: .navigationBar)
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
        case .songInfo(let id), .lyrics(let id, _):
            if let track = store.library.track(id) {
                if case .lyrics(_, let entry) = route { LyricSearchView(track: track, entry: entry) }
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
