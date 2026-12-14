import SwiftUI

enum LibraryPage: String, Identifiable {
    case library, queue
    var id: Self { self }
}

struct PlayerScreen: View {
    @EnvironmentObject private var store: MusicStore
    @ObservedObject var player: PlayerEngine
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingLyrics = false
    @State private var artwork: PlayerArtwork?
    @State private var preview: Double?
    @State private var newPlaylist = false
    @State private var playlistName = ""
    @State private var playlistTarget: UUID?
    @State private var previousSelection: UUID?
    @State private var feedback = 0
    @State private var favoritePulse = 0
    @State private var localNote: String?
    @State private var noteID = UUID()
    #if DEBUG && targetEnvironment(simulator)
    @State private var startedPreview = false
    #endif

    private var track: Track? { store.library.current }
    private var busy: Bool { store.resolving || store.tuning || (player.isLoading && player.wantsPlayback) }
    private var active: Bool { track != nil && player.current?.id == track?.id }
    private var elapsed: Double { active ? player.elapsed : store.library.position }
    private var failure: String? { store.playbackError ?? player.errorMessage }

    private var currentArt: PlayerArtwork? { artwork?.trackID == track?.id ? artwork : nil }
    private var palette: ArtworkPalette? {
        currentArt?.palette ?? track.map { ArtworkPalette.fallback(for: $0.id) }
    }

    private var layout: some View {
        GeometryReader { geo in
            let height = geo.size.height
            let width = geo.size.width
            let inset: CGFloat = width < 370 ? 16 : 21
            let compact = height < 730 || showingLyrics
            let wide = width > height && width >= 540
            VStack(spacing: 0) {
                header.frame(height: 48)
                if let track {
                    if wide {
                        let side = min(max(115, height - 112), width * 0.39, width - inset * 2 - 294)
                        HStack(spacing: 22) {
                            VStack(spacing: 6) {
                                stage(track, side: side).frame(width: side, height: side)
                                caption(track).frame(width: side, height: 46, alignment: .leading)
                            }
                            VStack(spacing: 0) {
                                playbackTools(track, compact: true)
                                dock(compact: true).frame(height: 60)
                            }
                        }.frame(maxHeight: .infinity)
                    } else {
                        let side = max(1, min(width - inset * 2, max(100, height - (compact ? 352 : 422))))
                        Spacer(minLength: 4)
                        stage(track, side: side)
                            .frame(maxWidth: .infinity)
                            .frame(height: showingLyrics ? max(110, height - 346) : side)
                        Spacer(minLength: 6)
                        caption(track).frame(height: compact ? 46 : 60, alignment: .leading)
                        playbackTools(track, compact: compact)
                        dock(compact: compact).frame(height: compact ? 60 : 72)
                    }
                } else {
                    emptyLibrary
                    dock(compact: compact).frame(height: compact ? 60 : 72)
                }
            }
            .padding(.horizontal, inset)
            .frame(width: width, height: height)
        }
    }

    var body: some View {
        layout.background { background.ignoresSafeArea() }
        .overlay(alignment: .bottom) { note }
        .foregroundStyle(.white)
        .buttonStyle(PlayerPressStyle())
        .toolbar(.hidden, for: .navigationBar)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .onChange(of: track?.id) { _, id in
            preview = nil
            if id != previousSelection { previousSelection = nil }
        }
        .onDisappear { localNote = nil }
        .sensoryFeedback(.selection, trigger: feedback)
        .sensoryFeedback(.impact(weight: .light), trigger: favoritePulse)
        .task(id: noteID) {
            guard localNote != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            if !Task.isCancelled { localNote = nil }
        }
        .alert("新建歌单", isPresented: $newPlaylist) {
            TextField("歌单名称", text: $playlistName)
            Button("取消", role: .cancel) {}
            Button("创建并加入") {
                let name = playlistName.trimmingCharacters(in: .whitespacesAndNewlines)
                store.createPlaylist(name)
                if store.message == nil, let list = store.library.playlists.first(where: { $0.name == name }),
                   let track = store.library.track(playlistTarget) {
                    store.add(track, to: list.id)
                }
            }
            .disabled(playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("小熊音乐", isPresented: Binding(
            get: { store.path.isEmpty && store.message != nil },
            set: { if !$0 { store.message = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(store.message ?? "")
        }
        #if DEBUG && targetEnvironment(simulator)
        .task {
            guard let view = previewPage, !startedPreview else { return }
            // A cold simulator can still be showing the launch storyboard when
            // simctl returns. Wait for the actual app and the bundled recording.
            for _ in 0..<180 {
                if !player.waveform.isEmpty && !store.lyrics.lines.isEmpty { break }
                try? await Task.sleep(for: .milliseconds(100))
                if Task.isCancelled { return }
            }
            startedPreview = true
            switch view {
            case "library": store.path.append(.library)
            case "queue": store.path.append(.queue)
            case "search": search()
            case "radio": store.path.append(.radio)
            case "sources": store.path.append(.sources)
            case "downloads": store.path.append(.downloads)
            case "songInfo":
                if let track { store.path.append(.songInfo(track.id)) }
            default:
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
        guard ["library", "queue", "search", "radio", "sources", "lyrics", "player",
               "downloads", "songInfo"].contains(view) else { return nil }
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

    @ViewBuilder private var background: some View {
        if let track, let palette {
            let revision = store.artworkRevision
            PlayerAtmosphere(palette: palette, playing: active && player.isPlaying && store.path.isEmpty)
                .overlay(Color.black.opacity(showingLyrics ? 0.29 : 0))
                .allowsHitTesting(false)
                .task(id: "\(track.id)-\(revision)") {
                    let value = await PlayerArtworkCache.shared.artwork(for: track, revision: revision)
                    if !Task.isCancelled { artwork = value }
                }
        } else {
            Color.midnight
        }
    }

    private var note: some View {
        let text = store.statusNote ?? localNote
        return ZStack {
            if let text, !text.isEmpty {
                Text(text)
                    .font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(.horizontal, 17).padding(.vertical, 11)
                    .background(Color.midnight.opacity(0.65), in: RoundedRectangle(cornerRadius: 19))
                    .glassCard(.polarMint, radius: 19)
                    .shadow(color: .black.opacity(0.28), radius: 10, y: 5)
                    .id(text)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 20).padding(.bottom, 78)
        .opacity(preview == nil ? 1 : 0)
        .animation(.easeOut(duration: reduceMotion ? 0.1 : 0.2), value: text)
        .allowsHitTesting(false)
    }

    @ViewBuilder private func playbackTools(_ track: Track, compact: Bool) -> some View {
        Spacer(minLength: 3)
        details(track, compact: compact).frame(height: compact ? 60 : 70)
        actions(track).frame(height: compact ? 44 : 50)
        WaveformView(samples: active ? player.waveform : [],
                     duration: active && player.duration > 0 ? player.duration : track.duration,
                     time: elapsed, preview: $preview, seek: { seek($0, for: track.id) })
            .frame(height: compact ? 66 : 76)
            .disabled(!active)
            .id(track.id)
        Spacer(minLength: 3)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button { store.path.append(.radio) } label: {
                HStack(spacing: 8) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.title3.weight(.medium)).foregroundStyle(Color.polarMint)
                    Text(store.radioMode?.title ?? "私人电台")
                        .font(.system(size: 20, weight: .bold, design: .rounded)).lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Image(systemName: "chevron.down").font(.caption.bold()).opacity(0.68)
                }.frame(minHeight: 44)
            }
            .accessibilityLabel("发现与私人电台")
            Spacer(minLength: 0)
            Button { store.path.append(.sources) } label: {
                Label("音源", systemImage: "slider.horizontal.3")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 13).padding(.vertical, 7)
                    .glassPill().frame(minHeight: 44)
            }
            Button { search() } label: {
                Image(systemName: "magnifyingglass").font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color.midnight)
                    .frame(width: 37, height: 37)
                    .background(Color.polarMint, in: Circle())
                    .frame(width: 44, height: 44)
            }.accessibilityLabel("搜索歌曲")
        }
    }

    private func stage(_ track: Track, side: CGFloat) -> some View {
        ZStack {
            if showingLyrics {
                LyricsView(lyrics: store.lyrics, time: preview ?? elapsed, seek: { seek($0, for: track.id) },
                           addLyrics: { store.path.append(.lyrics(track.id)) }, returnToCover: toggleLyrics)
                    .id(track.id)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(x: 38)))
            } else {
                PlayerCover(track: track, artwork: currentArt,
                            palette: palette ?? .fallback(for: track.id), playing: active && player.isPlaying,
                            side: side, direction: previousSelection == track.id ? .previous : .next,
                            showLyrics: toggleLyrics, changeSong: changeSong)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.94)))
            }
        }
    }

    @ViewBuilder private func caption(_ track: Track) -> some View {
        if showingLyrics {
            HStack(spacing: 14) {
                Button(action: toggleLyrics) {
                    Label("返回封面", systemImage: "chevron.left")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(Color.polarMint)
                        .padding(.horizontal, 13).frame(height: 35)
                        .glassPill(.polarMint)
                        .frame(minHeight: 44)
                }
                Spacer(minLength: 0)
                if failure != nil {
                    Button("重试播放") { store.retryPlayback() }
                        .font(.subheadline).foregroundStyle(Color.polarMint)
                } else {
                    Button {
                        store.path.append(.songInfo(track.id))
                    } label: {
                        Label("歌词与封面", systemImage: "wand.and.stars")
                            .font(.subheadline).foregroundStyle(.white.opacity(0.8))
                            .frame(minHeight: 44)
                    }
                }
            }
        } else if let failure {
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
                    if store.tuning {
                        Label("正在挑选下一组歌…", systemImage: "sparkles").font(.headline)
                    } else if store.lyrics.lines.isEmpty {
                        Text(store.resolving ? "正在寻找可播放的版本…" : "轻点查看歌词 · 上下滑动封面切歌")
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
                Button {
                    store.path.append(.songInfo(track.id))
                } label: {
                    Text(track.title)
                        .font(.system(size: compact ? 23 : 27, weight: .bold))
                        .lineLimit(1).minimumScaleFactor(0.75)
                        .contentTransition(.opacity)
                }
                .accessibilityHint("查看歌曲资料、歌词与封面")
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
                Button("音源与缓存设置") { store.path.append(.sources) }
            } label: {
                HStack(spacing: 5) {
                    if store.cached { Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.polarMint) }
                    Text(track.online == nil ? "本地" : store.settings.quality.name)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
                }
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 10).padding(.vertical, 6)
                .glassPill()
                .frame(minHeight: 44)
            }
            .buttonStyle(PlayerPressStyle(haptic: true))
            .accessibilityLabel("音质设置，\(store.playbackLabel)")
        }
    }

    private func actions(_ track: Track) -> some View {
        let liked = store.library.isFavorite(track)
        return HStack(spacing: 0) {
            Button {
                store.toggleFavorite(track)
                favoritePulse &+= 1
                showNote(store.library.isFavorite(track) ? "已加入我喜欢" : "已取消喜欢")
            } label: {
                Image(systemName: liked ? "heart.fill" : "heart")
                    .foregroundStyle(liked ? Color.berry : .white)
                    .font(.system(size: 24, weight: .medium))
                    .frame(width: 44, height: 44)
                    .symbolEffect(.bounce, value: reduceMotion ? 0 : favoritePulse)
                    .shadow(color: Color.berry.opacity(liked ? 0.36 : 0), radius: 7)
                    .background { FavoriteRing(trigger: favoritePulse, liked: liked) }
            }.accessibilityLabel(liked ? "取消喜欢" : "喜欢")
            Spacer(minLength: 0)
            DownloadButton(track: track)
            Spacer(minLength: 0)
            AudioRouteButton().frame(width: 44, height: 44)
            Spacer(minLength: 0)
            Button {
                store.cycleMode()
                showNote(store.library.queue.mode.label)
            } label: {
                Image(systemName: store.library.queue.mode.symbol).frame(width: 44, height: 44)
            }.accessibilityLabel(store.library.queue.mode.label)
            Spacer(minLength: 0)
            Button { store.path.append(.queue) } label: {
                Image(systemName: "list.bullet").frame(width: 44, height: 44)
            }.accessibilityLabel("播放队列")
            Spacer(minLength: 0)
            more(track)
        }.font(.system(size: 20, weight: .medium))
    }

    private func more(_ track: Track) -> some View {
        let disliked = store.library.isDisliked(track)
        return Menu {
            Button("歌词与封面 · 在线补全", systemImage: "wand.and.stars") {
                store.path.append(.songInfo(track.id))
            }
            Button("搜索其他版本", systemImage: "magnifyingglass") { search(track.title) }
            Menu {
                Button("新建歌单并加入", systemImage: "plus") {
                    playlistName = ""
                    playlistTarget = track.id
                    newPlaylist = true
                }
                ForEach(store.library.playlists) { list in
                    let selected = list.trackIDs.contains(track.id)
                    Button(list.name, systemImage: selected ? "checkmark" : "music.note.list") {
                        if selected { store.remove(track, from: list.id) }
                        else { store.add(track, to: list.id) }
                    }
                }
            } label: {
                Label("加入歌单", systemImage: "text.badge.plus")
            }
            Button(disliked ? "恢复推荐" : "少推荐这首",
                   systemImage: disliked ? "arrow.uturn.backward" : "hand.thumbsdown") {
                store.toggleDislike(track)
                showNote(disliked ? "已恢复推荐" : "将减少推荐这首歌")
            }
            Divider()
            Button("下载管理", systemImage: "arrow.down.circle") { store.path.append(.downloads) }
            Button("音源与缓存", systemImage: "slider.horizontal.3") { store.path.append(.sources) }
            ShareLink(item: "\(track.title) · \(track.artist)", subject: Text("小熊音乐")) {
                Label("分享歌名与歌手", systemImage: "square.and.arrow.up")
            }
        } label: {
            Image(systemName: "ellipsis").frame(width: 44, height: 44)
        }
        .buttonStyle(PlayerPressStyle(haptic: true))
        .accessibilityLabel("更多")
    }

    private func dock(compact: Bool) -> some View {
        HStack(spacing: 0) {
            Button { store.path.append(.radio) } label: {
                VStack(spacing: 4) {
                    Image(systemName: "sparkles").font(.title3).foregroundStyle(Color.polarMint)
                    Text("发现").font(.caption.weight(.medium))
                }.frame(minWidth: 46, minHeight: 48)
            }
            Spacer()
            Button { changeSong(.previous) } label: {
                Image(systemName: "backward.end.fill").frame(width: 46, height: 48)
            }.disabled(track == nil).accessibilityLabel("上一首")
            Spacer()
            Button {
                feedback &+= 1
                if track == nil && !store.tuning { search() } else { store.togglePlayback() }
            } label: {
                ZStack {
                    Circle().fill(Color.white)
                    if busy {
                        ProgressView().tint(.midnight).scaleEffect(1.25)
                        Image(systemName: "stop.fill").font(.system(size: 8)).foregroundStyle(Color.midnight)
                    } else {
                        Image(systemName: track == nil ? "magnifyingglass" : player.wantsPlayback ? "pause.fill" : "play.fill")
                            .font(.system(size: compact ? 24 : 28, weight: .bold))
                            .offset(x: player.wantsPlayback || track == nil ? 0 : 2)
                            .foregroundStyle(Color.midnight)
                            .contentTransition(.opacity)
                    }
                }.frame(width: compact ? 55 : 64, height: compact ? 55 : 64)
                    .shadow(color: Color.polarMint.opacity(player.isPlaying ? 0.34 : 0.1), radius: 14)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.19), value: player.wantsPlayback)
            }.accessibilityLabel(busy ? "停止载入" : track == nil ? "搜索音乐" : player.wantsPlayback ? "暂停" : "播放")
            Spacer()
            Button { changeSong(.next) } label: {
                Image(systemName: "forward.end.fill").frame(width: 46, height: 48)
            }.disabled(track == nil).accessibilityLabel("下一首")
            Spacer()
            Button { store.path.append(.library) } label: {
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
            Button {
                store.path.append(.radio)
            } label: {
                Label("发现音乐与私人电台", systemImage: "sparkles")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.auroraLilac)
                    .frame(minHeight: 44)
            }
            Spacer()
        }
    }

    private func search(_ term: String = "") {
        store.path.append(.search(term))
    }

    private func showNote(_ text: String) {
        localNote = text
        noteID = UUID()
    }

    private func changeSong(_ change: SongDirection) {
        preview = nil
        feedback &+= 1
        switch change {
        case .previous:
            store.previous()
            previousSelection = track?.id
        case .next:
            previousSelection = nil
            store.next()
        }
    }

    private func toggleLyrics() {
        feedback &+= 1
        withAnimation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.9)) {
            showingLyrics.toggle()
        }
    }

    private func seek(_ time: Double, for id: UUID) {
        guard id == track?.id else { return }
        guard active else {
            showNote("开始播放后即可定位")
            return
        }
        player.seek(to: time)
        store.savePosition()
    }
}

private struct FavoriteRing: View {
    let trigger: Int
    let liked: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Circle()
            .strokeBorder(Color.berry, lineWidth: 1.5)
            .phaseAnimator([0.0, 0.01, 1.0], trigger: trigger) { ring, phase in
                ring.scaleEffect(0.55 + CGFloat(phase) * 0.55)
                    .opacity(liked && !reduceMotion && phase > 0 ? 1 - phase : 0)
            } animation: { phase in
                phase == 1 && !reduceMotion ? .easeOut(duration: 0.42) : nil
            }
            .allowsHitTesting(false)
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
