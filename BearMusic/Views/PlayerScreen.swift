import SwiftUI
import UniformTypeIdentifiers

enum LibraryPage: String, Identifiable {
    case library, queue
    var id: Self { self }
}

struct PlayerScreen: View {
    @EnvironmentObject private var store: MusicStore
    @ObservedObject var player: PlayerEngine
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var page: LibraryPage?
    @State private var showingLyrics = false
    @State private var preview: Double?
    @State private var choosingFile = false
    @State private var lyricsTarget: Track?

    var body: some View {
        ZStack {
            background.ignoresSafeArea()
            GeometryReader { geo in
                let side: CGFloat = geo.size.width < 370 ? 21 : 28
                let compact = geo.size.height < 710
                VStack(spacing: 0) {
                    header
                    if let track = player.current {
                        Spacer(minLength: 5)
                        let size = min(geo.size.width - 2 * side, max(120, geo.size.height - (compact ? 374 : 430)))
                        stage(track, size: size)
                            .frame(height: size)
                        Spacer(minLength: 8)
                        details(track, compact: compact)
                        Spacer(minLength: 4)
                        WaveformView(samples: player.waveform, duration: player.duration,
                                     time: player.elapsed, preview: $preview, seek: seek)
                            .frame(height: compact ? 68 : 86)
                            .id(track.id)
                        Spacer(minLength: 6)
                        controls(compact: compact)
                        Spacer(minLength: 4)
                        bottomBar(track)
                    } else {
                        emptyLibrary
                    }
                }
                .padding(.horizontal, side)
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .onChange(of: player.current?.id) { _, _ in preview = nil }
        .sheet(item: $page) { page in
            LibraryView(page: page, player: player)
                .presentationDragIndicator(.visible)
                .presentationBackground(.thinMaterial)
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.data],
                      allowsMultipleSelection: lyricsTarget == nil) { result in
            let target = lyricsTarget
            switch result {
            case .success(let urls): Task { await store.importFiles(urls, lyricsFor: target) }
            case .failure(let error): store.message = error.localizedDescription
            }
        }
        .alert("小熊音乐", isPresented: Binding(
            get: { page == nil && (store.message != nil || player.errorMessage != nil) },
            set: { if !$0 { clearMessage() } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(store.message ?? player.errorMessage ?? "")
        }
    }

    private func clearMessage() {
        if store.message != nil { store.message = nil }
        else { player.clearError() }
    }

    private var background: some View {
        ZStack {
            Color.midnight
            if let track = player.current {
                ArtworkView(track: track, thumbnail: true)
                    .scaleEffect(1.4)
                    .blur(radius: 68)
                    .opacity(0.42)
                    .id(track.id)
            }
            LinearGradient(colors: [.midnight.opacity(0.26), .midnight.opacity(0.06), .midnight.opacity(0.94)],
                           startPoint: .top, endPoint: .bottom)
        }
    }

    private var header: some View {
        HStack {
            Button { page = .library } label: {
                Label("曲库", systemImage: "square.stack.fill")
                    .font(.system(size: 15, weight: .medium))
                    .frame(minHeight: 44)
            }
            Spacer()
            Button { chooseFiles() } label: {
                Group {
                    if store.isImporting { ProgressView().tint(.polarMint) }
                    else { Image(systemName: "plus.circle").font(.system(size: 23, weight: .medium)) }
                }
                .frame(width: 44, height: 44, alignment: .trailing)
            }
            .disabled(store.isImporting)
            .accessibilityLabel("导入音乐和同名歌词")
        }
        .foregroundStyle(.white.opacity(0.87))
        .frame(height: 52)
        .overlay {
            Text("小熊音乐").font(.system(size: 16, weight: .semibold, design: .rounded)).tracking(2)
        }
    }

    private func stage(_ track: Track, size: CGFloat) -> some View {
        ZStack {
            if showingLyrics {
                LyricsView(lyrics: store.lyrics, time: preview ?? player.elapsed,
                           seek: seek, addLyrics: { chooseFiles(lyricsFor: track) })
                    .id(track.id)
                    .transition(.opacity)
            } else {
                Button(action: toggleLyrics) {
                    ArtworkView(track: track)
                        .frame(width: size, height: size)
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 24, style: .continuous)
                                .stroke(.white.opacity(0.14), lineWidth: 1)
                        }
                        .shadow(color: .black.opacity(0.45), radius: 20, y: 14)
                }
                .accessibilityLabel("显示歌词")
                .id(track.id)
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func details(_ track: Track, compact: Bool) -> some View {
        VStack(spacing: compact ? 7 : 12) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(track.title)
                        .font(.system(size: compact ? 23 : 28, weight: .bold, design: .rounded))
                        .minimumScaleFactor(0.76)
                    Text(track.album.isEmpty ? track.artist : "\(track.artist) · \(track.album)")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.white.opacity(0.64))
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                let favorite = store.library.isFavorite(track)
                Button { store.toggleFavorite(track) } label: {
                    Image(systemName: favorite ? "heart.fill" : "heart")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(favorite ? Color.berry : .white.opacity(0.88))
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(favorite ? "取消喜欢" : "喜欢")
            }
            Button {
                if store.lyrics.lines.isEmpty { chooseFiles(lyricsFor: track) }
                else { toggleLyrics() }
            } label: {
                Text(lyricCaption)
                    .lineLimit(1)
                    .font(.system(size: compact ? 15 : 17, weight: .medium))
                    .foregroundStyle(store.lyrics.lines.isEmpty ? Color.white.opacity(0.55) : .polarMint)
                    .frame(maxWidth: .infinity, minHeight: 30, alignment: .center)
                    .contentShape(Rectangle())
            }
            .disabled(store.isImporting && store.lyrics.lines.isEmpty)
        }
    }

    private var lyricCaption: String {
        if store.lyrics.lines.isEmpty { return "添加同步歌词" }
        if showingLyrics { return "轻点歌词跳转播放" }
        let index = store.lyrics.index(at: preview ?? player.elapsed)
        return index.map { store.lyrics.lines[$0].text } ?? "♪"
    }

    private func controls(compact: Bool) -> some View {
        HStack(spacing: 0) {
            let mode = store.library.queue.mode
            Button { store.cycleMode() } label: {
                Image(systemName: mode.symbol)
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(mode == .loop ? .white.opacity(0.8) : Color.polarMint)
                    .frame(width: 44, height: 48)
            }
            .accessibilityLabel("播放模式，\(mode.label)")
            .accessibilityHint("轻点切换播放模式")
            Spacer()
            Button(action: store.previous) {
                Image(systemName: "backward.end.fill").font(.system(size: 25))
                    .frame(width: 44, height: 48)
            }
            .accessibilityLabel("上一首")
            Spacer()
            Button(action: player.toggle) {
                ZStack {
                    Circle().fill(Color.white)
                        .shadow(color: Color.polarMint.opacity(player.isPlaying ? 0.34 : 0.12), radius: 16)
                    if player.isLoading { ProgressView().tint(.midnight) }
                    else {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: compact ? 25 : 30, weight: .bold))
                            .foregroundStyle(Color.midnight)
                            .offset(x: player.isPlaying ? 0 : 2)
                    }
                }
                .frame(width: compact ? 62 : 74, height: compact ? 62 : 74)
            }
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")
            Spacer()
            Button { store.next() } label: {
                Image(systemName: "forward.end.fill").font(.system(size: 25))
                    .frame(width: 44, height: 48)
            }
            .accessibilityLabel("下一首")
            Spacer()
            Button { page = .queue } label: {
                Image(systemName: "list.bullet").font(.system(size: 21, weight: .medium))
                    .frame(width: 44, height: 48)
            }
            .accessibilityLabel("播放队列")
        }
    }

    private func bottomBar(_ track: Track) -> some View {
        HStack {
            AudioRouteButton().frame(width: 44, height: 44)
            Spacer()
            Button(action: toggleLyrics) {
                Label(showingLyrics ? "封面" : "歌词", systemImage: showingLyrics ? "photo" : "quote.bubble")
                    .font(.system(size: 15, weight: .medium))
                    .frame(minHeight: 44)
                    .foregroundStyle(showingLyrics ? Color.polarMint : .white.opacity(0.8))
            }
            Spacer()
            Menu {
                Button { chooseFiles(lyricsFor: track) } label: {
                    Label("为当前歌曲导入 LRC", systemImage: "text.bubble")
                }
                .disabled(store.isImporting)
                Button { chooseFiles() } label: {
                    Label("导入音乐和同名歌词", systemImage: "plus")
                }
                .disabled(store.isImporting)
                Button { page = .library } label: {
                    Label("管理曲库", systemImage: "square.stack")
                }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 20, weight: .bold))
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("更多操作")
        }
        .foregroundStyle(.white.opacity(0.75))
    }

    private var emptyLibrary: some View {
        ContentUnavailableView {
            Label("把喜欢的歌带进来", systemImage: "music.note.house.fill")
        } description: {
            Text("从“文件”多选音频和同名 LRC 歌词。\n歌曲会复制到小熊音乐，离线也能听。")
        } actions: {
            Button("导入音乐") { chooseFiles() }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(Color.midnight)
                .disabled(store.isImporting)
        }
    }

    private func chooseFiles(lyricsFor track: Track? = nil) {
        lyricsTarget = track
        choosingFile = true
    }

    private func toggleLyrics() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { showingLyrics.toggle() }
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
