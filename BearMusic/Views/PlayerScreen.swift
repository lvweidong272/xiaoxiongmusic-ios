import SwiftUI
import UniformTypeIdentifiers

enum LibraryPage: String, Identifiable {
    case library, queue
    var id: Self { self }
}

private enum PlayerPanel: String, Identifiable {
    case search, sources, radio, library, queue
    var id: Self { self }
}

struct PlayerScreen: View {
    @EnvironmentObject private var store: MusicStore
    @ObservedObject var player: PlayerEngine
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var page: PlayerPanel?
    @State private var searchText = ""
    @State private var showingLyrics = false
    @State private var preview: Double?
    @State private var choosingFile = false
    @State private var lyricsTarget: Track?
    @State private var coverTarget: Track?
    @State private var newPlaylist = false
    @State private var playlistName = ""
    @GestureState private var drag: CGFloat = 0

    private var track: Track? { store.library.current }
    private var busy: Bool { store.resolving || store.tuning || (player.isLoading && player.wantsPlayback) }
    private var elapsed: Double { player.current == nil ? store.library.position : player.elapsed }
    private var failure: String? { store.playbackError ?? player.errorMessage }

    var body: some View {
        GeometryReader { geo in
            let height = geo.size.height
            let width = geo.size.width
            let inset: CGFloat = width < 370 ? 16 : 21
            let compact = height < 720
            VStack(spacing: 0) {
                header.frame(height: 48)
                if let track {
                    let fixed: CGFloat = compact ? 342 : 398
                    let side = min(width - inset * 2, max(110, height - fixed))
                    Spacer(minLength: 4)
                    stage(track, side: side)
                        .frame(maxWidth: .infinity)
                        .frame(height: side)
                    Spacer(minLength: 6)
                    caption(track)
                        .frame(height: compact ? 44 : 62, alignment: .leading)
                    Spacer(minLength: 3)
                    details(track, compact: compact)
                        .frame(height: compact ? 60 : 70)
                    actions(track)
                        .frame(height: compact ? 44 : 50)
                    WaveformView(samples: player.waveform, duration: player.duration > 0 ? player.duration : track.duration,
                                 time: elapsed, preview: $preview, seek: seek)
                        .frame(height: compact ? 66 : 76)
                        .disabled(player.current == nil)
                        .id(track.id)
                    Spacer(minLength: 3)
                } else { emptyLibrary }
                dock(compact: compact).frame(height: compact ? 60 : 72)
            }
            .padding(.horizontal, inset)
            .frame(width: width, height: height)
        }
        .background { background.ignoresSafeArea() }
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .onChange(of: track?.id) { _, _ in preview = nil }
        .sheet(item: $page) { selection in
            Group {
                switch selection {
                case .library: LibraryView(page: .library, player: player)
                case .queue: LibraryView(page: .queue, player: player)
                case .radio: RadioView()
                case .search: SearchView(initial: searchText)
                case .sources: SourceSettingsView()
                }
            }
            .environmentObject(store)
            .presentationDragIndicator(.visible)
            .preferredColorScheme(.dark)
            #if DEBUG && targetEnvironment(simulator)
            .task { await reportPreview(selection.rawValue) }
            #endif
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: coverTarget == nil ? [.data] : [.image],
                      allowsMultipleSelection: lyricsTarget == nil && coverTarget == nil) { result in
            let target = lyricsTarget
            switch result {
            case .success(let urls):
                if let item = coverTarget, let url = urls.first {
                    Task { await store.importCover(url, for: item) }
                } else {
                    Task { await store.importFiles(urls, lyricsFor: target) }
                }
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { store.message = "无法打开所选文件。" }
            }
        }
        .alert("新建歌单", isPresented: $newPlaylist) {
            TextField("歌单名称", text: $playlistName)
            Button("取消", role: .cancel) {}
            Button("创建并加入") {
                let name = playlistName.trimmingCharacters(in: .whitespacesAndNewlines)
                store.createPlaylist(name)
                if store.message == nil, let list = store.library.playlists.first(where: { $0.name == name }), let track {
                    store.add(track, to: list.id)
                }
            }
            .disabled(playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("小熊音乐", isPresented: Binding(
            get: { page == nil && store.message != nil },
            set: { if !$0 { store.message = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(store.message ?? "")
        }
        #if DEBUG && targetEnvironment(simulator)
        .task {
            guard let view = previewPage else { return }
            // A cold simulator can still be showing the launch storyboard when
            // simctl returns. Wait for the actual app and the bundled recording.
            for _ in 0..<180 {
                if !player.waveform.isEmpty && !store.lyrics.lines.isEmpty { break }
                try? await Task.sleep(for: .milliseconds(100))
                if Task.isCancelled { return }
            }
            if let panel = PlayerPanel(rawValue: view) {
                page = panel
            } else {
                showingLyrics = view == "lyrics"
                await reportPreview(view)
            }
        }
        #endif
    }

    #if DEBUG && targetEnvironment(simulator)
    private var previewPage: String? {
        let args = ProcessInfo.processInfo.arguments
        guard let flag = args.firstIndex(of: "-preview"), args.indices.contains(flag + 1) else { return nil }
        let view = args[flag + 1]
        guard PlayerPanel(rawValue: view) != nil || ["lyrics", "player"].contains(view) else { return nil }
        return view
    }

    private func reportPreview(_ name: String) async {
        guard name == previewPage else { return }
        try? await Task.sleep(for: .milliseconds(1200))
        guard !Task.isCancelled else { return }
        let marker = URL.cachesDirectory.appending(path: "BearMusicPreview." + name)
        try? Data(name.utf8).write(to: marker, options: .atomic)
    }
    #endif

    private var background: some View {
        ZStack {
            Color.midnight
            if let track {
                ArtworkView(track: track, thumbnail: true)
                    .scaleEffect(1.5)
                    .blur(radius: 60)
                    .opacity(0.8)
                    .id("\(track.id)\(store.artworkRevision)")
            }
            LinearGradient(colors: [.black.opacity(0.32), .black.opacity(0.10),
                                    .midnight.opacity(0.55), .black.opacity(0.72)],
                           startPoint: .top, endPoint: .bottom)
        }
        .clipped()
        .allowsHitTesting(false)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button { page = .radio } label: {
                HStack(spacing: 8) {
                    Image(systemName: "pawprint.fill").font(.title3).foregroundStyle(Color.polarMint)
                    Text(store.radioMode?.title ?? "小熊音乐")
                        .font(.system(size: 20, weight: .bold, design: .rounded)).lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption.bold()).opacity(0.68)
                }.frame(minHeight: 44)
            }
            .accessibilityLabel("选择收听模式")
            Spacer(minLength: 0)
            Button { page = .sources } label: {
                Label("音源", systemImage: "slider.horizontal.3")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 13).padding(.vertical, 7)
                    .background(.white.opacity(0.13), in: Capsule()).frame(minHeight: 44)
            }
            Button { search() } label: {
                Image(systemName: "magnifyingglass").font(.system(size: 23, weight: .medium))
                    .frame(width: 44, height: 44)
            }.accessibilityLabel("搜索歌曲")
        }
    }

    @ViewBuilder private func stage(_ track: Track, side: CGFloat) -> some View {
        if showingLyrics {
            LyricsView(lyrics: store.lyrics, time: preview ?? elapsed, seek: seek,
                       addLyrics: { chooseFiles(lyricsFor: track) })
                .id(track.id)
                .transition(.opacity)
        } else {
            Button { toggleLyrics() } label: {
                ArtworkView(track: track)
                    .id("\(track.id)\(store.artworkRevision)")
                    .frame(width: side, height: side)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay { RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.13)) }
                    .shadow(color: .black.opacity(0.25), radius: 22, y: 12)
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "quote.bubble")
                            .font(.system(size: 15, weight: .medium))
                            .frame(width: 34, height: 34)
                            .background(.ultraThinMaterial, in: Circle())
                            .padding(12)
                    }
            }
            .accessibilityLabel("\(track.title) 封面，点按查看歌词")
            .offset(y: reduceMotion ? 0 : drag * 0.16)
            .animation(reduceMotion ? nil : .snappy, value: drag)
            .simultaneousGesture(DragGesture(minimumDistance: 22)
                .updating($drag) { value, state, _ in state = value.translation.height }
                .onEnded { value in
                    let dy = value.translation.height
                    guard abs(dy) >= 55, abs(dy) > abs(value.translation.width) else { return }
                    if dy < 0 { store.next() } else { store.previous() }
                })
            .transition(.opacity)
        }
    }

    @ViewBuilder private func caption(_ track: Track) -> some View {
        if let failure {
            HStack(spacing: 8) {
                Text(failure).font(.footnote).foregroundStyle(.white.opacity(0.86))
                    .lineLimit(2).minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("重试") { store.retryPlayback() }.foregroundStyle(Color.polarMint)
                Button("换版本") { search(track.title) }.foregroundStyle(Color.polarMint)
            }.font(.subheadline.weight(.semibold))
        } else {
            Button { toggleLyrics() } label: {
                VStack(alignment: .leading, spacing: 4) {
                    if showingLyrics {
                        Label("返回封面", systemImage: "photo").font(.subheadline.weight(.medium))
                    } else if store.tuning {
                        Label("正在挑选下一组歌…", systemImage: "sparkles").font(.headline)
                    } else if store.lyrics.lines.isEmpty {
                        Text(store.resolving ? "正在寻找可播放的版本…" : "点此查看或导入同步歌词")
                            .font(.subheadline).foregroundStyle(.white.opacity(0.76))
                    } else {
                        let index = store.lyrics.index(at: preview ?? elapsed) ?? 0
                        Text(store.lyrics.lines[index].text)
                            .font(.system(size: 20, weight: .bold))
                            .lineLimit(1).minimumScaleFactor(0.75)
                            .foregroundStyle(Color.polarMint)
                            .contentTransition(.interpolate)
                        if store.lyrics.lines.indices.contains(index + 1) {
                            Text(store.lyrics.lines[index + 1].text)
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(.white.opacity(0.58)).lineLimit(1)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
        }
    }

    private func details(_ track: Track, compact: Bool) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                Text(track.title)
                    .font(.system(size: compact ? 23 : 27, weight: .bold))
                    .lineLimit(1).minimumScaleFactor(0.75)
                Button { search(track.artist) } label: {
                    HStack(spacing: 5) {
                        Text(track.artist.isEmpty ? "未知歌手" : track.artist).lineLimit(1)
                        Image(systemName: "chevron.right").font(.caption2.weight(.bold))
                        if track.online != nil && !store.playbackLabel.isEmpty {
                            Text(store.switchingQuality ? "正在切换音质…" : store.playbackLabel).font(.caption).lineLimit(1)
                                .foregroundStyle(Color.polarMint).minimumScaleFactor(0.8)
                        }
                    }.font(.subheadline.weight(.medium)).foregroundStyle(.white.opacity(0.78))
                }
            }
            Spacer(minLength: 0)
            Menu {
                Picker("播放音质", selection: Binding(
                    get: { store.settings.quality },
                    set: { value in var config = store.settings; config.quality = value; store.configure(config) }
                )) {
                    ForEach(SoundQuality.allCases) { quality in Text(quality.name).tag(quality) }
                }
                if !store.playbackLabel.isEmpty { Text("当前 · \(store.playbackLabel)") }
                Button("音源与缓存设置") { page = .sources }
            } label: {
                HStack(spacing: 5) {
                    if store.cached { Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.polarMint) }
                    Text(track.online == nil ? "本地" : store.settings.quality.name)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
                }
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(.white.opacity(0.10), in: Capsule())
                .frame(minHeight: 44)
            }.accessibilityLabel("音质设置，\(store.playbackLabel)")
        }
    }

    private func actions(_ track: Track) -> some View {
        let liked = store.library.isFavorite(track)
        let disliked = store.library.isDisliked(track)
        return HStack(spacing: 0) {
            Button { store.toggleFavorite(track) } label: {
                Image(systemName: liked ? "heart.fill" : "heart")
                    .foregroundStyle(liked ? Color.berry : .white)
                    .font(.system(size: 24, weight: .medium))
                    .frame(width: 44, height: 44)
            }.accessibilityLabel(liked ? "取消喜欢" : "喜欢")
            Spacer()
            Button { store.toggleDislike(track) } label: {
                Image(systemName: disliked ? "hand.thumbsdown.fill" : "hand.thumbsdown")
                    .foregroundStyle(disliked ? Color.auroraLilac : .white).frame(width: 44, height: 44)
            }.accessibilityLabel(disliked ? "恢复推荐" : "少推荐这首")
            Spacer()
            Menu {
                Button("新建歌单并加入", systemImage: "plus") { playlistName = ""; newPlaylist = true }
                ForEach(store.library.playlists) { list in
                    let selected = list.trackIDs.contains(track.id)
                    Button(list.name, systemImage: selected ? "checkmark" : "music.note.list") {
                        if selected { store.remove(track, from: list.id) }
                        else { store.add(track, to: list.id) }
                    }
                }
            } label: {
                Image(systemName: "text.badge.plus").frame(width: 44, height: 44)
            }.accessibilityLabel("加入歌单")
            Spacer()
            AudioRouteButton().frame(width: 44, height: 44)
            Spacer()
            Button { store.cycleMode() } label: {
                Image(systemName: store.library.queue.mode.symbol).frame(width: 44, height: 44)
            }.accessibilityLabel(store.library.queue.mode.label)
            Spacer()
            Button { page = .queue } label: {
                Image(systemName: "list.bullet").frame(width: 44, height: 44)
            }.accessibilityLabel("播放队列")
            Spacer()
            Menu {
                if !store.playbackLabel.isEmpty { Text(store.playbackLabel) }
                Button("搜索其他版本", systemImage: "magnifyingglass") { search(track.title) }
                Button("补齐歌曲资料", systemImage: "wand.and.stars") { store.repairCurrent() }
                Button("从文件更换封面", systemImage: "photo") {
                    coverTarget = track
                    lyricsTarget = nil
                    choosingFile = true
                }
                Button("导入 LRC 歌词", systemImage: "quote.bubble") { chooseFiles(lyricsFor: track) }
                Button("导入本地音乐", systemImage: "folder") { chooseFiles() }
                Button("音源与缓存", systemImage: "slider.horizontal.3") { page = .sources }
                ShareLink(item: "\(track.title) · \(track.artist)", subject: Text("小熊音乐")) {
                    Label("分享歌名与歌手", systemImage: "square.and.arrow.up")
                }
            } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44) }
            .accessibilityLabel("更多")
        }.font(.system(size: 20, weight: .medium))
    }

    private func dock(compact: Bool) -> some View {
        HStack(spacing: 0) {
            Button { page = .radio } label: {
                VStack(spacing: 4) {
                    Image(systemName: "sparkles").font(.title3)
                    Text("发现").font(.caption.weight(.medium))
                }.frame(minWidth: 46, minHeight: 48)
            }
            Spacer()
            Button { store.previous() } label: {
                Image(systemName: "backward.end.fill").frame(width: 46, height: 48)
            }.disabled(track == nil).accessibilityLabel("上一首")
            Spacer()
            Button {
                if track == nil && !store.tuning { search() } else { store.togglePlayback() }
            } label: {
                ZStack {
                    Circle().fill(Color.white)
                    if busy {
                        ProgressView().tint(.midnight).scaleEffect(1.25)
                        Image(systemName: "stop.fill").font(.system(size: 8)).foregroundStyle(Color.midnight)
                    } else {
                        Image(systemName: player.wantsPlayback ? "pause.fill" : "play.fill")
                            .font(.system(size: compact ? 24 : 28, weight: .bold))
                            .offset(x: player.wantsPlayback ? 0 : 2)
                            .foregroundStyle(Color.midnight)
                    }
                }.frame(width: compact ? 55 : 64, height: compact ? 55 : 64)
            }.accessibilityLabel(busy ? "停止载入" : player.wantsPlayback ? "暂停" : "播放")
            Spacer()
            Button { store.next() } label: {
                Image(systemName: "forward.end.fill").frame(width: 46, height: 48)
            }.disabled(track == nil).accessibilityLabel("下一首")
            Spacer()
            Button { page = .library } label: {
                VStack(spacing: 4) {
                    Image(systemName: "person.crop.circle").font(.title3)
                    Text("我的").font(.caption.weight(.medium))
                }.frame(minWidth: 46, minHeight: 48)
            }
        }.font(.system(size: 22, weight: .semibold))
    }

    private var emptyLibrary: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "pawprint.fill").font(.system(size: 64)).foregroundStyle(Color.polarMint)
            Text("今天想听什么？").font(.title.bold())
            Button { search() } label: {
                Label("搜索音乐", systemImage: "magnifyingglass").font(.headline)
                    .foregroundStyle(Color.midnight).padding().background(Color.polarMint, in: Capsule())
            }
            Button("导入本地音乐") { chooseFiles() }
            Spacer()
        }
    }

    private func search(_ term: String = "") {
        searchText = term
        page = .search
    }

    private func chooseFiles(lyricsFor track: Track? = nil) {
        coverTarget = nil
        lyricsTarget = track
        choosingFile = true
    }

    private func toggleLyrics() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) { showingLyrics.toggle() }
    }

    private func seek(_ time: Double) {
        player.seek(to: time)
        store.savePosition()
    }
}

extension PlayMode {
    var label: String {
        switch self {
        case .loop: return "列表循环"
        case .shuffle: return "随机播放"
        case .single: return "单曲循环"
        }
    }

    var symbol: String {
        switch self {
        case .loop: return "repeat"
        case .shuffle: return "shuffle"
        case .single: return "repeat.1"
        }
    }
}
