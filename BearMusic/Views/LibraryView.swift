import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    let page: LibraryPage
    @ObservedObject var player: PlayerEngine
    @Environment(\.dismiss) private var dismiss
    @State private var path: [LibrarySection] = []

    var body: some View {
        NavigationStack(path: $path) {
            screen(page == .library ? .home : .queue)
                .navigationDestination(for: LibrarySection.self) { section in
                    screen(section)
                }
        }
        .preferredColorScheme(.dark)
        .tint(.polarMint)
    }

    private func screen(_ section: LibrarySection) -> some View {
        LibraryScreen(section: section, currentID: player.current?.id, playing: player.isPlaying, close: dismiss,
                      open: { path.append($0) })
    }
}

private enum LibrarySection: Hashable {
    case home, queue, all, favorites, history, picks, disliked, downloaded, playlist(UUID)

    var title: String {
        switch self {
        case .home: return "我的"
        case .queue: return "播放队列"
        case .all: return "全部歌曲"
        case .favorites: return "我喜欢"
        case .history: return "最近听过"
        case .downloaded: return "已缓存"
        case .picks: return "为你推荐"
        case .disliked: return "不再推荐"
        case .playlist: return "歌单"
        }
    }

    func content(_ library: MusicLibrary, cachedIDs: Set<UUID>) -> (songs: [Track], reasons: [UUID: String]) {
        switch self {
        case .downloaded: return (library.tracks.reversed().filter { cachedIDs.contains($0.id) }, [:])
        case .home, .all: return (Array(library.collection.reversed()), [:])
        case .queue:
            let tracks = Dictionary(uniqueKeysWithValues: library.tracks.map { ($0.id, $0) })
            return (library.queue.ids.compactMap { tracks[$0] }, [:])
        case .favorites: return (library.tracks.reversed().filter(library.isFavorite), [:])
        case .disliked: return (library.tracks.reversed().filter(library.isDisliked), [:])
        case .history: return (library.history, [:])
        case .picks:
            let ranked = RecommendationEngine.rank(library.collection, stats: library.stats)
            return (ranked.map(\.track), Dictionary(uniqueKeysWithValues: ranked.map { ($0.id, $0.reason) }))
        case .playlist(let id):
            guard let list = library.playlists.first(where: { $0.id == id }) else { return ([], [:]) }
            return (library.tracks(in: list), [:])
        }
    }
}

private extension Array where Element == Track {
    func matching(_ text: String) -> [Track] {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return self }
        return filter { track in
            [track.title, track.artist, track.album, track.genre ?? ""].contains {
                $0.localizedCaseInsensitiveContains(term)
            }
        }
    }
}

private struct LibraryScreen: View {
    let section: LibrarySection
    let currentID: UUID?
    let playing: Bool
    let close: DismissAction
    let open: (LibrarySection) -> Void
    @EnvironmentObject private var store: MusicStore
    @Environment(\.dismiss) private var back
    @State private var search = ""
    @State private var removing: Track?
    @State private var deleting: UserPlaylist?
    @State private var editor: Track?
    @State private var adding: UserPlaylist?
    @State private var pickingFiles = false
    @State private var lyricsTarget: Track?
    @State private var creating = false
    @State private var playlistName = ""
    @State private var firstSong: Track?

    private var playlist: UserPlaylist? {
        guard case .playlist(let id) = section else { return nil }
        return store.library.playlists.first { $0.id == id }
    }

    private var overview: Bool {
        section == .home && search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                if overview {
                    dashboard
                } else {
                    collection
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.immediately)
            .background {
                LinearGradient(colors: [.auroraLilac.opacity(0.11), .clear, .polarMint.opacity(0.04)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .background(Color.midnight)
                    .ignoresSafeArea()
            }
            .navigationTitle(playlist?.name ?? section.title)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "歌曲、歌手、专辑或曲风")
            .toolbar { controls(proxy) }
            .onAppear {
                if section == .queue, let currentID { proxy.scrollTo(currentID, anchor: .center) }
            }
        }
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.data],
                      allowsMultipleSelection: lyricsTarget == nil) { result in
            let target = lyricsTarget
            switch result {
            case .success(let urls): Task { await store.importFiles(urls, lyricsFor: target) }
            case .failure(let error): store.message = error.localizedDescription
            }
        }
        .sheet(item: $editor) { LibraryTagEditor(track: $0) }
        .sheet(item: $adding) { LibraryPlaylistPicker(playlistID: $0.id) }
        .alert("新建歌单", isPresented: $creating) {
            TextField("歌单名称", text: $playlistName)
            Button("取消", role: .cancel) {}
            Button("创建", action: createPlaylist).disabled(!validName)
        } message: {
            if let firstSong { Text("创建后将加入《\(firstSong.title)》。") }
            else { Text("请使用未重复的歌单名称。") }
        }
        .confirmationDialog("从曲库移除歌曲？", isPresented: presented($removing),
                            titleVisibility: .visible, presenting: removing) { track in
            Button("移除《\(track.title)》", role: .destructive) { store.remove(track) }
            Button("取消", role: .cancel) {}
        } message: { track in
            Text(track.online == nil
                 ? "同时移除应用内的音频、歌词、收听记录和歌单条目。“文件”中的原件会保留。"
                 : "同时移除这首歌的歌词、收听记录和歌单条目。")
        }
        .confirmationDialog("删除歌单？", isPresented: presented($deleting),
                            titleVisibility: .visible, presenting: deleting) { list in
            Button("删除《\(list.name)》", role: .destructive) {
                store.deletePlaylist(list.id)
                if case .playlist = section { back() }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("歌单里的歌曲会保留在曲库中。")
        }
        .task { await store.refreshCache() }
        .libraryMessage(store, active: adding == nil && editor == nil)
    }

    @ToolbarContentBuilder
    private func controls(_ proxy: ScrollViewProxy) -> some ToolbarContent {
        if section == .home || section == .queue {
            ToolbarItem(placement: .cancellationAction) { Button("完成") { close() } }
        }
        ToolbarItem(placement: .primaryAction) {
            if store.isImporting {
                ProgressView().accessibilityLabel("正在导入")
            } else if section == .queue {
                HStack(spacing: 16) {
                    Button {
                        guard let currentID else { return }
                        search = ""
                        Task { @MainActor in
                            await Task.yield()
                            withAnimation { proxy.scrollTo(currentID, anchor: .center) }
                        }
                    } label: { Label("定位当前歌曲", systemImage: "scope") }
                    .disabled(currentID == nil)
                    Button(action: store.cycleMode) {
                        Label(store.library.queue.mode.label, systemImage: store.library.queue.mode.symbol)
                    }
                }
            } else if let playlist {
                Menu {
                    Button { adding = playlist } label: { Label("添加歌曲", systemImage: "plus") }
                    Button(role: .destructive) { deleting = playlist } label: {
                        Label("删除歌单", systemImage: "trash")
                    }
                } label: { Label("管理歌单", systemImage: "ellipsis.circle") }
            } else {
                Button { chooseFiles() } label: { Label("导入音乐和同名歌词", systemImage: "square.and.arrow.down") }
            }
        }
    }

    @ViewBuilder private var dashboard: some View {
        let library = store.library
        VStack(spacing: 16) {
            ListeningCard(library: library, importing: store.isImporting, importMusic: { chooseFiles() }) {
                store.startRadio(.personal)
                close()
            }
            HStack(spacing: 10) {
                shortcut(.favorites, icon: "heart.fill", accent: .berry,
                         count: library.stats.values.filter(\.isFavorite).count)
                shortcut(.history, icon: "clock.arrow.circlepath", accent: .auroraLilac,
                         count: library.stats.values.filter { $0.lastPlayedAt != nil }.count)
            }
            HStack(spacing: 0) {
                link(.all, icon: "music.note.list", count: library.collection.count)
                Divider().frame(height: 20).padding(.horizontal, 14)
                link(.picks, icon: "sparkles", count: nil)
            }
            link(.downloaded, icon: "arrow.down.circle", count: store.cachedIDs.count)
            if library.stats.values.contains(where: \.isDisliked) {
                link(.disliked, icon: "hand.thumbsdown", count: library.stats.values.filter(\.isDisliked).count)
            }
        }
        .padding(.vertical, 8)
        .libraryRow()

        HStack {
            Text("我的歌单").font(.title3.bold())
            Text("\(library.playlists.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Spacer()
            Button { beginPlaylist() } label: {
                Label("新建", systemImage: "plus").font(.subheadline.bold()).frame(minHeight: 44)
            }
            .buttonStyle(.borderless)
        }
        .libraryRow()
        if library.playlists.isEmpty {
            Button { beginPlaylist() } label: {
                Label("创建第一张歌单", systemImage: "music.note.list")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 68)
                    .overlay {
                        RoundedRectangle(cornerRadius: 16)
                            .stroke(.white.opacity(0.23), style: StrokeStyle(lineWidth: 1, dash: [5, 5]))
                    }
            }
            .buttonStyle(.plain)
            .libraryRow()
        } else {
            ForEach(library.playlists) { list in
                NavigationLink(value: LibrarySection.playlist(list.id)) {
                    playlistLabel(list)
                }
                .contextMenu {
                    Button { adding = list } label: { Label("添加歌曲", systemImage: "plus") }
                    Button(role: .destructive) { deleting = list } label: { Label("删除歌单", systemImage: "trash") }
                }
                .swipeActions(allowsFullSwipe: false) {
                    Button(role: .destructive) { deleting = list } label: { Label("删除歌单", systemImage: "trash") }
                }
                .libraryRow()
            }
        }
        Button { chooseFiles() } label: {
            Label("导入本地音乐和同名 LRC 歌词", systemImage: "folder.badge.plus")
                .font(.subheadline.weight(.medium)).frame(maxWidth: .infinity, minHeight: 52)
        }
        .disabled(store.isImporting)
        .buttonStyle(.borderless)
        .libraryRow()
    }

    private func shortcut(_ target: LibrarySection, icon: String, accent: Color, count: Int) -> some View {
        Button { open(target) } label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Image(systemName: icon).font(.title2.bold()).foregroundStyle(accent)
                    Spacer()
                    Image(systemName: "arrow.up.right").font(.caption.bold()).foregroundStyle(.secondary)
                }
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(target.title).font(.headline).lineLimit(1).minimumScaleFactor(0.8)
                    Spacer(minLength: 0)
                    Text("\(count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .padding(15)
            .background(
                LinearGradient(colors: [accent.opacity(0.21), accent.opacity(0.06)],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }

    private func link(_ target: LibrarySection, icon: String, count: Int?) -> some View {
        Button { open(target) } label: {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(Color.polarMint).frame(width: 20)
                Text(target.title).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                if let count { Text("\(count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                Image(systemName: "chevron.right").font(.caption2.bold()).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func playlistLabel(_ list: UserPlaylist) -> some View {
        HStack(spacing: 14) {
            Group {
                if let track = store.library.track(list.trackIDs.first) {
                    ArtworkView(track: track, thumbnail: true)
                } else {
                    Color.auroraLilac.opacity(0.14).overlay {
                        Image(systemName: "music.note.list").font(.title3).foregroundStyle(Color.auroraLilac)
                    }
                }
            }
            .frame(width: 54, height: 54)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(list.name).font(.headline).lineLimit(1)
                Text("\(list.trackIDs.count) 首").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 5)
    }

    @ViewBuilder private var collection: some View {
        let contents = section.content(store.library, cachedIDs: store.cachedIDs)
        let songs = contents.songs.matching(search)
        HStack {
            if section == .queue {
                Label(store.library.queue.mode.label, systemImage: store.library.queue.mode.symbol)
            } else if section == .disliked {
                Text("这些歌不会进入推荐和电台").font(.footnote)
            } else if let first = songs.first {
                Button {
                    play(first, in: songs)
                } label: {
                    Label("播放全部", systemImage: "play.circle.fill")
                        .foregroundStyle(Color.polarMint).frame(minHeight: 44)
                }
                .buttonStyle(.borderless)
            }
            Spacer()
            Text("\(songs.count) 首").foregroundStyle(.secondary).font(.caption.monospacedDigit())
            if let playlist, !contents.songs.isEmpty {
                Button { adding = playlist } label: {
                    Label("添加歌曲", systemImage: "plus.circle").labelStyle(.iconOnly)
                        .font(.title3).frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
            }
        }
        .font(.subheadline.bold())
        .frame(minHeight: 44)
        .libraryRow()
        if songs.isEmpty {
            emptyCollection.libraryRow()
        } else {
            ForEach(songs) { song in
                songRow(song, reason: contents.reasons[song.id]) { play(song, in: songs) }
                    .id(song.id)
                    .contextMenu { actions(song) }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if let playlist {
                            Button { store.remove(song, from: playlist.id) } label: {
                                Label("移出歌单", systemImage: "minus.circle")
                            }
                            .tint(.orange)
                        } else if section == .disliked {
                            Button { store.toggleDislike(song) } label: {
                                Label("恢复推荐", systemImage: "arrow.uturn.backward")
                            }
                            .tint(.indigo)
                        } else if section != .queue {
                            Button(role: .destructive) { removing = song } label: {
                                Label("从曲库移除", systemImage: "trash")
                            }
                            .disabled(store.isImporting)
                        }
                    }
                    .libraryRow()
            }
        }
    }

    private func songRow(_ track: Track, reason: String?, playSong: @escaping () -> Void) -> some View {
        let active = currentID == track.id
        let liked = store.library.isFavorite(track)
        return HStack(spacing: 0) {
            Button(action: playSong) {
                SongSummary(track: track, selected: active, playing: playing, reason: reason)
            }
            .buttonStyle(.plain)
            .accessibilityHint("播放并返回播放器")
            if section == .disliked {
                Button { store.toggleDislike(track) } label: {
                    Image(systemName: "arrow.uturn.backward.circle").frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("恢复推荐")
            } else {
                Button { store.toggleFavorite(track) } label: {
                    Image(systemName: liked ? "heart.fill" : "heart")
                        .foregroundStyle(liked ? Color.berry : .white.opacity(0.55))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(liked ? "取消喜欢" : "喜欢")
            }
            Menu { actions(track) } label: {
                Image(systemName: "ellipsis").font(.body.bold())
                    .foregroundStyle(.secondary).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("《\(track.title)》的操作")
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private func actions(_ track: Track) -> some View {
        let disliked = store.library.isDisliked(track)
        Menu {
            Button { beginPlaylist(with: track) } label: { Label("新建歌单", systemImage: "plus") }
            ForEach(store.library.playlists) { list in
                let contains = list.trackIDs.contains(track.id)
                Button { store.add(track, to: list.id) } label: {
                    Label(list.name, systemImage: contains ? "checkmark" : "music.note.list")
                }
                .disabled(contains)
            }
        } label: { Label("添加到歌单", systemImage: "text.badge.plus") }
        if let playlist {
            Button { store.remove(track, from: playlist.id) } label: {
                Label("移出当前歌单", systemImage: "minus.circle")
            }
        }
        Button { editor = track } label: { Label("编辑歌曲信息", systemImage: "pencil") }
        Button { chooseFiles(for: track) } label: { Label("为这首歌导入 LRC", systemImage: "text.bubble") }
            .disabled(store.isImporting)
        Button { store.toggleDislike(track) } label: {
            Label(disliked ? "恢复推荐" : "不再推荐", systemImage: disliked ? "arrow.uturn.backward" : "hand.thumbsdown")
        }
        if section != .queue {
            Divider()
            Button(role: .destructive) { removing = track } label: {
                Label("从曲库移除", systemImage: "trash")
            }
            .disabled(store.isImporting)
        }
    }

    @ViewBuilder private var emptyCollection: some View {
        if !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ContentUnavailableView.search(text: search)
        } else if let playlist, !store.library.tracks.isEmpty {
            ContentUnavailableView {
                Label("歌单还没有歌曲", systemImage: "music.note.list")
            } actions: {
                Button("从曲库添加") { adding = playlist }.buttonStyle(.bordered)
            }
        } else if store.library.tracks.isEmpty {
            ContentUnavailableView {
                Label("从第一首歌开始", systemImage: "music.note")
            } description: {
                Text("可以同时选择音频和同名 LRC 歌词。")
            } actions: {
                Button("导入音乐") { chooseFiles() }.buttonStyle(.bordered).disabled(store.isImporting)
            }
        } else {
            switch section {
            case .history: ContentUnavailableView("播放过的歌会出现在这里", systemImage: "clock")
            case .downloaded:
                ContentUnavailableView("还没有缓存的歌曲", systemImage: "arrow.down.circle",
                                       description: Text("在非计费网络正常收听时自动缓存。iOS 可能在空间不足时清理缓存。"))
            case .favorites: ContentUnavailableView("轻点爱心收藏喜欢的歌", systemImage: "heart")
            case .disliked: ContentUnavailableView("没有设为不再推荐的歌曲", systemImage: "hand.thumbsdown")
            default: ContentUnavailableView("还没有歌曲", systemImage: "music.note.list")
            }
        }
    }

    private func play(_ track: Track, in songs: [Track]) {
        store.play(track, in: section == .queue ? nil : songs, cachedOnly: section == .downloaded)
        close()
    }

    private func chooseFiles(for track: Track? = nil) {
        lyricsTarget = track
        pickingFiles = true
    }

    private func beginPlaylist(with track: Track? = nil) {
        firstSong = track
        playlistName = ""
        creating = true
    }

    private var cleanName: String { playlistName.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var validName: Bool {
        !cleanName.isEmpty && !store.library.playlists.contains {
            $0.name.caseInsensitiveCompare(cleanName) == .orderedSame
        }
    }

    private func createPlaylist() {
        guard validName else { return }
        let name = cleanName
        store.createPlaylist(name)
        if let firstSong, let list = store.library.playlists.first(where: { $0.name == name }) {
            store.add(firstSong, to: list.id)
        }
    }

    private func presented<Value>(_ item: Binding<Value?>) -> Binding<Bool> {
        Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }
}

private struct ListeningCard: View {
    let library: MusicLibrary
    let importing: Bool
    let importMusic: () -> Void
    let start: () -> Void
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let covers = artwork
        let taste = topArtist
        let canPlay = library.tracks.contains { !library.isDisliked($0) }
        VStack(alignment: .leading, spacing: 12) {
            Label("累计收听", systemImage: "waveform")
                .font(.subheadline.weight(.semibold)).foregroundStyle(Color.polarMint)
            HStack(spacing: 3) {
                Text(timeText)
                    .font(.system(.title, design: .rounded, weight: .bold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.68)
                Spacer(minLength: 0)
            }
            if let taste {
                Text("常听  \(taste)").font(.subheadline).lineLimit(1)
                    .foregroundStyle(.white.opacity(0.72))
            }
            Button(action: canPlay ? start : importMusic) {
                Label(canPlay ? "私人电台" : "导入音乐", systemImage: canPlay ? "play.fill" : "plus")
                    .font(.subheadline.bold())
                    .foregroundStyle(Color.midnight)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .background(Color.polarMint, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(!canPlay && importing)
        }
        .padding(.trailing, textSize.isAccessibilitySize || covers.isEmpty ? 0 : 92)
        .padding(20)
        .background {
            ZStack(alignment: .trailing) {
                LinearGradient(colors: [.polarMint.opacity(0.17), .indigo.opacity(0.22), .auroraLilac.opacity(0.24)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                if covers.isEmpty {
                    Image(systemName: "waveform")
                        .font(.system(size: 112, weight: .light))
                        .foregroundStyle(Color.polarMint.opacity(0.13))
                        .rotationEffect(.degrees(-14))
                        .offset(x: 20)
                        .accessibilityHidden(true)
                } else if !textSize.isAccessibilitySize {
                    ZStack {
                        ForEach(covers.indices.reversed(), id: \.self) { index in
                            let angle = Double(index) * 13 - 8
                            ArtworkView(track: covers[index], thumbnail: true)
                                .frame(width: 98, height: 98)
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay { RoundedRectangle(cornerRadius: 14).stroke(.white.opacity(0.23)) }
                                .shadow(color: .black.opacity(0.4), radius: 10, y: 7)
                                .rotationEffect(.degrees(angle))
                                .offset(x: CGFloat(index) * 11, y: -CGFloat(index) * 9)
                        }
                    }
                    .offset(x: -10, y: 10)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(.white.opacity(0.09))
        }
    }

    private var artwork: [Track] {
        var covers = Array(library.history.prefix(3))
        guard covers.count < 3 else { return covers }
        for track in library.collection.reversed() where !covers.contains(where: { $0.id == track.id }) {
            covers.append(track)
            if covers.count == 3 { break }
        }
        return covers
    }

    private var timeText: String {
        let seconds = Int(min(999_999_999, max(0, library.totalListeningSeconds)))
        if seconds < 60 { return "\(seconds) 秒" }
        if seconds < 3_600 { return "\(seconds / 60) 分钟" }
        return "\(seconds / 3_600) 时 \(seconds / 60 % 60) 分"
    }

    private var topArtist: String? {
        var seconds: [String: Double] = [:]
        for track in library.tracks {
            guard let time = library.stats[track.id]?.listeningSeconds, time > 0,
                  RecommendationEngine.artistKey(track.artist) != nil else { continue }
            seconds[track.artist, default: 0] += time
        }
        return seconds.max {
            $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value
        }?.key
    }
}

private struct SongSummary: View {
    let track: Track
    var selected = false
    var playing = false
    var reason: String?

    var body: some View {
        HStack(spacing: 11) {
            ArtworkView(track: track, thumbnail: true)
                .frame(width: 50, height: 50)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay {
                    if selected {
                        RoundedRectangle(cornerRadius: 11)
                            .fill(.black.opacity(0.52))
                            .overlay {
                                Image(systemName: playing ? "waveform" : "pause.fill")
                                    .foregroundStyle(Color.polarMint)
                            }
                    }
                }
            VStack(alignment: .leading, spacing: 4) {
                Text(track.title).font(.body.weight(.medium))
                    .foregroundStyle(selected ? Color.polarMint : .white)
                Text(track.artist.isEmpty ? "未知歌手" : track.artist)
                    .font(.subheadline).foregroundStyle(.secondary)
                if let reason {
                    Text(reason).font(.caption).foregroundStyle(Color.auroraLilac)
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(TimeLabel.text(track.duration)).font(.caption.monospacedDigit())
                .foregroundStyle(.secondary).lineLimit(1).fixedSize()
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct LibraryPlaylistPicker: View {
    let playlistID: UUID
    @EnvironmentObject private var store: MusicStore
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        let list = store.library.playlists.first { $0.id == playlistID }
        let members = Set(list?.trackIDs ?? [])
        let songs = store.library.tracks.matching(search)
        NavigationStack {
            List {
                Text("已选 \(members.count) 首 · 轻点即可加入或移出歌单")
                    .font(.footnote).foregroundStyle(.secondary)
                    .libraryRow()
                ForEach(songs) { track in
                    let selected = members.contains(track.id)
                    Button {
                        if selected { store.remove(track, from: playlistID) }
                        else { store.add(track, to: playlistID) }
                    } label: {
                        HStack(spacing: 14) {
                            SongSummary(track: track)
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .font(.title2)
                                .foregroundStyle(selected ? Color.polarMint : .white.opacity(0.38))
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .libraryRow()
                }
                if songs.isEmpty {
                    if store.library.tracks.isEmpty {
                        ContentUnavailableView("请先导入音乐", systemImage: "music.note").libraryRow()
                    } else {
                        ContentUnavailableView.search(text: search).libraryRow()
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Color.midnight.ignoresSafeArea())
            .navigationTitle(list?.name ?? "添加歌曲")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, prompt: "搜索曲库")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        .libraryMessage(store)
    }
}

private struct LibraryTagEditor: View {
    let track: Track
    @EnvironmentObject private var store: MusicStore
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var artist: String
    @State private var album: String
    @State private var genre: String

    init(track: Track) {
        self.track = track
        _title = State(initialValue: track.title)
        _artist = State(initialValue: track.artist)
        _album = State(initialValue: track.album)
        _genre = State(initialValue: track.genre ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    field("歌名", value: $title)
                    field("歌手", value: $artist)
                    field("专辑", value: $album)
                    field("曲风", value: $genre)
                } footer: {
                    Text("只更新曲库里的信息，保留原文件和收听记录。")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.midnight.ignoresSafeArea())
            .navigationTitle("编辑歌曲信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        store.edit(track, title: trimmed(title), artist: trimmed(artist),
                                   album: trimmed(album), genre: trimmed(genre))
                        if store.message == nil { dismiss() }
                    }
                    .disabled(trimmed(title).isEmpty)
                }
            }
        }
        .libraryMessage(store)
    }

    private func field(_ label: String, value: Binding<String>) -> some View {
        LabeledContent(label) {
            TextField(label, text: value).multilineTextAlignment(.trailing)
        }
    }

    private func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}

private extension View {
    func libraryRow() -> some View {
        listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 16))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    @MainActor
    func libraryMessage(_ store: MusicStore, active: Bool = true) -> some View {
        alert("小熊音乐", isPresented: Binding(
            get: { active && store.message != nil }, set: { if !$0 { store.message = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(store.message ?? "")
        }
    }
}
