import SwiftUI

enum LyricEntry: Hashable { case search, simplified, paste }

enum AppRoute: Hashable {
    case radio, search(String), library, queue, sources, downloads
    case catalog(CatalogEntry)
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
    static let paper = Color.white.opacity(0.92)
    static let muted = Color.white.opacity(0.52)
    static let charcoal = Color(red: 26 / 255, green: 26 / 255, blue: 27 / 255)
    static let settingsBase = Color(red: 15 / 255, green: 15 / 255, blue: 16 / 255)
    static let raised = Color(red: 22 / 255, green: 22 / 255, blue: 24 / 255)
    static let sodaMint = Color(red: 10 / 255, green: 202 / 255, blue: 133 / 255)
    static let coral = Color(red: 1, green: 82 / 255, blue: 99 / 255)
}

enum MusicStyle {
    static let corner: CGFloat = 12
    static let gutter: CGFloat = 20
    static var divider: some View { Color.white.opacity(0.08).frame(height: 0.5) }
    static let label = Font.system(.subheadline, weight: .semibold)
    static let digits = Font.caption.monospacedDigit()
    static let spring = Animation.spring(response: PlayerMotion.response, dampingFraction: PlayerMotion.damping)
}

extension View {
    func charcoalCard(radius: CGFloat = MusicStyle.corner) -> some View {
        background(Color.charcoal, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    func rowDivider(inset: CGFloat = 0) -> some View {
        overlay(alignment: .bottom) {
            MusicStyle.divider.padding(.leading, inset).allowsHitTesting(false)
        }
    }
}

/// The inset participates in ScrollView/List layout, including above the keyboard.
private struct MiniPlayer: View {
    @EnvironmentObject private var store: MusicStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var player: PlayerEngine
    @GestureState(resetTransaction: Transaction(animation: MusicStyle.spring)) private var offset: CGFloat = 0
    @State private var feedback = 0
    @State private var visible = false

    var body: some View {
        if let track = store.library.current {
            HStack(spacing: 4) {
                title(track)
                transport
                queueButton
            }
            .padding(.leading, 10)
            .padding(.trailing, 6)
            .padding(.vertical, 7)
            .background(Color.raised.opacity(0.80))
            .background(.ultraThinMaterial)
            .overlay(alignment: .bottom) { progress(track).padding(.horizontal, 18) }
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .shadow(color: .black.opacity(0.38), radius: 12, y: 5)
            .padding(.horizontal, 12)
            .padding(.top, 20)
            .padding(.bottom, 6)
            .scaleEffect(reduceMotion || visible ? 1 : 0.94)
            .offset(y: reduceMotion || visible ? 0 : 14)
            .onAppear { withAnimation(reduceMotion ? nil : MusicStyle.spring) { visible = true } }
            .onDisappear { visible = false }
            .sensoryFeedback(.impact(weight: .medium), trigger: feedback)
        }
    }

    private func title(_ track: Track) -> some View {
        HStack(spacing: 12) {
            ArtworkView(track: track, thumbnail: true)
                .id(store.artworkRevision)
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(track.title).font(MusicStyle.label).foregroundStyle(.white)
                Text(track.artist.isEmpty ? "未知歌手" : track.artist)
                    .font(.caption).foregroundStyle(Color.muted)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .id(track.id)
        .transition(reduceMotion ? .opacity : .scale(scale: 0.94).combined(with: .opacity))
        .offset(x: reduceMotion ? 0 : offset)
        .animation(reduceMotion ? nil : MusicStyle.spring, value: track.id)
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
                if busy {
                    ProgressView().tint(.paper)
                    Image(systemName: "stop.fill").font(.system(size: 8))
                } else {
                    Image(systemName: player.wantsPlayback ? "pause.fill" : "play.fill")
                        .font(.system(size: 17, weight: .bold))
                        .contentTransition(.opacity)
                        .symbolEffect(.bounce, value: reduceMotion ? false : player.wantsPlayback)
                }
            }
            .foregroundStyle(Color.paper)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlayerPressStyle())
        .accessibilityLabel(busy ? "停止载入" : player.wantsPlayback ? "暂停" : "播放")
    }

    private var queueButton: some View {
        Button {
            if store.path.last == .queue { store.path.removeLast() }
            else { store.path.append(.queue) }
        } label: {
            Image(systemName: "music.note.list")
                .font(.system(size: 19))
                .foregroundStyle(Color.paper)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlayerPressStyle(haptic: true))
        .accessibilityLabel(store.path.last == .queue ? "收起播放队列" : "播放队列")
    }

    private func progress(_ track: Track) -> some View {
        let active = player.current?.id == track.id
        let duration = active && player.duration > 0 ? player.duration : track.duration
        let time = active ? player.elapsed : store.library.position
        let fraction = duration > 0 && time.isFinite ? min(1, max(0, time / duration)) : 0
        return GeometryReader { geo in
            Capsule().fill(.white.opacity(0.16))
                .overlay(alignment: .leading) {
                    Capsule().fill(Color.white)
                        .frame(width: geo.size.width * CGFloat(fraction))
                        .animation(reduceMotion ? nil : .linear(duration: 0.18), value: fraction)
                }
        }
        .frame(height: 1)
        .accessibilityHidden(true)
    }

    private func change(_ direction: SongDirection) {
        feedback &+= 1
        if direction == .next { store.next() } else { store.previous() }
    }

    private func expand() {
        withAnimation(reduceMotion ? nil : MusicStyle.spring) {
            store.path.removeAll()
        }
    }
}

/// Playback and its lyric scroll position live at the root, even while browsing
/// several pages. A track selection can return to the player in one operation.
struct AppNavigation: View {
    @EnvironmentObject private var store: MusicStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationStack(path: $store.path) {
            PlayerScreen(player: store.player)
                .scaleEffect(reduceMotion || store.path.isEmpty ? 1 : 0.95, anchor: .bottom)
                .animation(reduceMotion ? nil : MusicStyle.spring, value: store.path.isEmpty)
                .navigationTitle("正在播放")
                .navigationBarTitleDisplayMode(.inline)
                .navigationDestination(for: AppRoute.self) { route in
                    destination(route)
                        .background(Color.black.ignoresSafeArea())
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
        .onChange(of: store.pendingSourceFile, initial: true) { _, file in
            guard file != nil, store.path.last != .sources else { return }
            store.path = [.sources]
        }
        .modifier(DownloadFeedback(downloads: store.downloads))
        .alert("未找到可播放的版本", isPresented: Binding(
            get: { store.sourceGuide != nil },
            set: { if !$0 { store.sourceGuide = nil } }
        )) {
            Button("音源与播放") {
                store.sourceGuide = nil
                if store.path.last != .sources { store.path.append(.sources) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(store.sourceGuide ?? "")
        }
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
        case .catalog(let entry): RemoteCatalogView(entry: entry)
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
