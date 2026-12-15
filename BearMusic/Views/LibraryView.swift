import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    let section: LibrarySection
    @ObservedObject var player: PlayerEngine

    init(page: LibraryPage, player: PlayerEngine) {
        self.init(section: page == .library ? .home : .queue, player: player)
    }

    init(section: LibrarySection, player: PlayerEngine) {
        self.section = section
        self.player = player
    }

    var body: some View {
        LibraryScreen(section: section, currentID: player.current?.id, playing: player.isPlaying)
            .preferredColorScheme(.dark)
            .tint(.paper)
    }
}

enum LibrarySection: Hashable {
    case home, queue, all, favorites, history, picks, disliked, cached, playlist(UUID)

    var title: String {
        switch self {
        case .home: return "我的"
        case .queue: return "播放队列"
        case .all: return "全部歌曲"
        case .favorites: return "我喜欢"
        case .history: return "最近听过"
        case .cached: return "临时缓存"
        case .picks: return "为你推荐"
        case .disliked: return "不再推荐"
        case .playlist: return "歌单"
        }
    }

    func content(_ library: MusicLibrary, cachedIDs: Set<UUID>) -> (songs: [Track], reasons: [UUID: String]) {
        switch self {
        case .cached: return (library.tracks.reversed().filter { cachedIDs.contains($0.id) }, [:])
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
    @EnvironmentObject private var store: MusicStore
    @EnvironmentObject private var downloads: DownloadStore
    @Environment(\.dismiss) private var back
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var search = ""
    @State private var removing: Track?
    @State private var deleting: UserPlaylist?
    @State private var adding: UUID?
    @State private var pickingFiles = false
    @State private var creating = false
    @State private var firstSong: Track?
    @State private var visible = false

    private var playlist: UserPlaylist? {
        guard case .playlist(let id) = section else { return nil }
        return store.library.playlists.first { $0.id == id }
    }

    var body: some View {
        ScrollViewReader { proxy in
            Group {
                if section == .home {
                    List { dashboard }
                        .scrollBounceBehavior(.always, axes: .vertical)
                        .refreshable { await openSearch() }
                } else {
                    List { collection }
                        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always),
                                    prompt: "歌曲、歌手、专辑或曲风")
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.immediately)
            .background(Color.black.ignoresSafeArea())
            .navigationTitle(playlist?.name ?? section.title)
            .navigationBarTitleDisplayMode(section == .home ? .large : .inline)
            .toolbar { controls(proxy) }
            .onAppear {
                visible = true
                if section == .queue, let currentID { proxy.scrollTo(currentID, anchor: .center) }
            }
            .onDisappear { visible = false }
        }
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.audio, .data],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): Task { await store.importFiles(urls) }
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { store.message = "无法打开所选音乐文件。" }
            }
        }
        .navigationDestination(item: $adding) { id in
            LibraryPlaylistPicker(playlistID: id)
        }
        .sheet(isPresented: $creating) {
            NavigationStack { LibraryPlaylistCreator(firstSong: firstSong) }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(.black)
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
        .task {
            if section == .home || section == .cached { await store.refreshCache() }
        }
        .libraryMessage(store, active: visible && adding == nil && !creating)
    }

    @MainActor private func openSearch() {
        guard store.path.last == .library, visible, !creating else { return }
        store.path.append(.search(""))
    }

    @ToolbarContentBuilder
    private func controls(_ proxy: ScrollViewProxy) -> some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            if store.isImporting {
                ProgressView().accessibilityLabel("正在导入")
            } else if section == .home {
                Menu {
                    Button("在线找歌", systemImage: "magnifyingglass", action: openSearch)
                    Button("导入本地音乐和同名 LRC 歌词", systemImage: "folder.badge.plus") { pickingFiles = true }
                    Button("私人电台", systemImage: "play") {
                        store.startRadio(.personal)
                        store.path.removeAll()
                    }
                    Button("为你推荐", systemImage: "music.note.list") { store.path.append(.section(.picks)) }
                    Button("不再推荐", systemImage: "hand.thumbsdown") { store.path.append(.section(.disliked)) }
                } label: { Label("更多曲库操作", systemImage: "ellipsis") }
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
                    Button { adding = playlist.id } label: { Label("添加歌曲", systemImage: "plus") }
                    Button(role: .destructive) { deleting = playlist } label: {
                        Label("删除歌单", systemImage: "trash")
                    }
                } label: { Label("管理歌单", systemImage: "ellipsis.circle") }
            } else {
                Button { store.path.append(.search(search)) } label: {
                    Label("在线找歌", systemImage: "magnifyingglass")
                }
            }
        }
    }

    @ViewBuilder private var dashboard: some View {
        let library = store.library
        VStack(spacing: 12) {
            ListeningCard(library: library)
                .padding(.bottom, 6)
            HStack(spacing: 12) {
                shortcut(.section(.favorites), title: "我喜欢", icon: "heart",
                         count: library.stats.values.filter(\.isFavorite).count)
                shortcut(.downloads, title: "已下载", icon: "arrow.down.to.line",
                         count: downloads.trackIDs.count)
            }
            HStack(spacing: 12) {
                shortcut(.section(.history), title: "最近听过", icon: "clock",
                         count: library.stats.values.filter { $0.lastPlayedAt != nil }.count)
                shortcut(.section(.all), title: "全部歌曲", icon: "music.note.list",
                         count: library.collection.count)
            }
        }
        .padding(.vertical, 8)
        .libraryRow()

        HStack {
            Text("我的歌单").font(.title3.bold())
            Spacer()
            Button { beginPlaylist() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "plus")
                    Text("新建")
                }
                .font(.subheadline)
                .foregroundStyle(Color.muted)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
        }
        .libraryRow()
        if library.playlists.isEmpty {
            Button { beginPlaylist() } label: {
                Text("创建第一张歌单").font(.subheadline).foregroundStyle(Color.muted)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .libraryRow()
        } else {
            ForEach(library.playlists) { list in
                HStack(spacing: 8) {
                    Button { store.path.append(.section(.playlist(list.id))) } label: {
                        playlistLabel(list)
                    }
                    .buttonStyle(PlayerPressStyle(pressedScale: 0.98))
                    Menu { playlistActions(list) } label: {
                        Image(systemName: "ellipsis").foregroundStyle(Color.muted)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("管理歌单，\(list.name)")
                }
                .contextMenu { playlistActions(list) }
                .swipeActions(allowsFullSwipe: false) {
                    Button(role: .destructive) { deleting = list } label: { Label("删除歌单", systemImage: "trash") }
                }
                .libraryRow()
            }
        }
        VStack(spacing: 0) {
            MusicStyle.divider
            settingsRow("音源与播放", route: .sources)
            settingsRow("临时缓存", route: .section(.cached))
        }
        .padding(.top, 15)
        .padding(.bottom, 14)
        .libraryRow()
    }

    @ViewBuilder private func playlistActions(_ list: UserPlaylist) -> some View {
        Button { adding = list.id } label: { Label("添加歌曲", systemImage: "plus") }
        Button(role: .destructive) { deleting = list } label: { Label("删除歌单", systemImage: "trash") }
    }

    private func shortcut(_ target: AppRoute, title: String, icon: String, count: Int) -> some View {
        Button { store.path.append(target) } label: {
            VStack(alignment: .leading, spacing: 5) {
                Image(systemName: icon).font(.system(size: 21)).foregroundStyle(Color.paper)
                    .frame(height: 24).padding(.bottom, 4)
                Text(title).font(.headline).lineLimit(1).minimumScaleFactor(0.75)
                Text("\(count)").font(.caption.monospacedDigit()).foregroundStyle(Color.muted)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .charcoalCard()
        }
        .buttonStyle(PlayerPressStyle(haptic: true, pressedScale: 0.96))
    }

    private func settingsRow(_ title: String, route: AppRoute) -> some View {
        Button { store.path.append(route) } label: {
            HStack {
                Text(title).font(.body).foregroundStyle(Color.paper)
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(Color.muted)
            }
            .frame(minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlayerPressStyle(pressedScale: 0.99))
        .rowDivider()
    }

    private func playlistLabel(_ list: UserPlaylist) -> some View {
        HStack(spacing: 12) {
            Group {
                if let track = store.library.track(list.trackIDs.first) {
                    ArtworkView(track: track, thumbnail: true).id(store.artworkRevision)
                } else {
                    Color.charcoal.overlay {
                        Image(systemName: "music.note.list").font(.title3).foregroundStyle(Color.muted)
                    }
                }
            }
            .frame(width: 48, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            Text(list.name).font(.body.weight(.medium)).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityValue("\(list.trackIDs.count) 首")
    }

    @ViewBuilder private var collection: some View {
        let contents = section.content(store.library, cachedIDs: store.cachedIDs)
        let songs = contents.songs.matching(search)
        if section == .cached {
            HStack(spacing: 12) {
                Text("临时缓存会自动清理。要离线保留，请下载歌曲。")
                    .font(.footnote).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("已下载") { store.path.append(.downloads) }
                    .font(.subheadline.weight(.medium)).fixedSize()
                    .buttonStyle(.borderless)
            }
            .padding(.vertical, 8)
            .libraryRow()
        }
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
                        .foregroundStyle(Color.paper).frame(minHeight: 44)
                }
                .buttonStyle(.borderless)
            }
            Spacer()
            Text("\(songs.count) 首").foregroundStyle(.secondary).font(.caption.monospacedDigit())
            if let playlist, !contents.songs.isEmpty {
                Button { adding = playlist.id } label: {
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
            emptyCollection
                .padding(.top, 10)
                .libraryRow()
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
                            .tint(.raised)
                        } else if section == .disliked {
                            Button { store.toggleDislike(song) } label: {
                                Label("恢复推荐", systemImage: "arrow.uturn.backward")
                            }
                            .tint(.raised)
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
            .buttonStyle(PlayerPressStyle(haptic: true, pressedScale: 0.97))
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
                        .foregroundStyle(liked ? Color.coral : .white.opacity(0.55))
                        .symbolEffect(.bounce, value: !reduceMotion && liked)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(PlayerPressStyle(haptic: true))
                .accessibilityLabel(liked ? "取消喜欢" : "喜欢")
            }
            Menu { actions(track) } label: {
                Image(systemName: "ellipsis").font(.body.bold())
                    .foregroundStyle(.secondary).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("《\(track.title)》的操作")
        }
        .padding(.vertical, 6)
        .rowDivider(inset: 61)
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
        DownloadButton(track: track)
        Button { store.path.append(.songInfo(track.id)) } label: {
            Label("编辑资料", systemImage: "pencil")
        }
        Button { store.path.append(.lyrics(track.id)) } label: {
            Label("在线找歌词", systemImage: "text.bubble")
        }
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
            ContentUnavailableView {
                Label("曲库暂无匹配歌曲", systemImage: "magnifyingglass")
            } actions: {
                Button("在线搜索「\(search)」") { store.path.append(.search(search)) }
                    .lineLimit(1).buttonStyle(.borderless)
            }
        } else if let playlist, !store.library.tracks.isEmpty {
            ContentUnavailableView {
                Label("歌单还没有歌曲", systemImage: "music.note.list")
            } actions: {
                Button("从曲库添加") { adding = playlist.id }.buttonStyle(.borderless)
            }
        } else if store.library.tracks.isEmpty {
            ContentUnavailableView {
                Label("从第一首歌开始", systemImage: "music.note")
            } description: {
                Text("搜索喜欢的歌手，或到私人电台发现新歌。")
            } actions: {
                Button("在线找歌") { store.path.append(.search("")) }
                    .buttonStyle(.borderedProminent).foregroundStyle(Color.black)
                Button("发现音乐") { store.path.append(.radio) }.buttonStyle(.borderless)
            }
        } else {
            switch section {
            case .history: ContentUnavailableView("播放过的歌会出现在这里", systemImage: "clock")
            case .cached:
                ContentUnavailableView("还没有临时缓存", systemImage: "externaldrive",
                                       description: Text("可在音源与播放设置中调整缓存上限。"))
            case .favorites: ContentUnavailableView("轻点爱心收藏喜欢的歌", systemImage: "heart")
            case .disliked: ContentUnavailableView("没有设为不再推荐的歌曲", systemImage: "hand.thumbsdown")
            default: ContentUnavailableView("还没有歌曲", systemImage: "music.note.list")
            }
        }
    }

    private func play(_ track: Track, in songs: [Track]) {
        store.play(track, in: section == .queue ? nil : songs, cachedOnly: section == .cached)
        store.path.removeAll()
    }

    private func beginPlaylist(with track: Track? = nil) {
        firstSong = track
        creating = true
    }

    private func presented<Value>(_ item: Binding<Value?>) -> Binding<Bool> {
        Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }
}

private struct LibraryPlaylistCreator: View {
    let firstSong: Track?
    @EnvironmentObject private var store: MusicStore
    @Environment(\.dismiss) private var dismiss
    @State private var playlistName = ""
    @FocusState private var editing: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Label("歌单名称", systemImage: "music.note.list")
                    .font(.headline).foregroundStyle(Color.paper)
                TextField("给歌单起个名字", text: $playlistName)
                    .focused($editing)
                    .submitLabel(.done)
                    .onSubmit(createPlaylist)
                    .padding(16)
                    .charcoalCard()
                if !cleanName.isEmpty && !validName {
                    Text("已有同名歌单，请换个名字。").font(.footnote).foregroundStyle(Color.muted)
                }
                if let firstSong {
                    Text("创建后加入").font(.subheadline).foregroundStyle(.secondary)
                    SongSummary(track: firstSong)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color.black.ignoresSafeArea())
        .navigationTitle("新建歌单")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("创建", action: createPlaylist).disabled(!validName)
            }
        }
        .onAppear { editing = true }
        .libraryMessage(store)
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
        guard store.message == nil, let list = store.library.playlists.first(where: { $0.name == name }) else { return }
        if let firstSong {
            store.add(firstSong, to: list.id)
        }
        dismiss()
    }
}

private struct ListeningCard: View {
    let library: MusicLibrary

    var body: some View {
        let seconds = min(999_999_999, max(0, library.totalListeningSeconds))
        let time = seconds >= 3600 ? String(format: "%.1f", seconds / 3600) :
            String(Int(seconds >= 60 ? seconds / 60 : seconds))
        let unit = seconds >= 3600 ? "小时" : seconds >= 60 ? "分钟" : "秒"
        VStack(alignment: .leading, spacing: 6) {
            Text("累计收听").font(.subheadline).foregroundStyle(Color.muted)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(time).font(.largeTitle.bold()).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.68)
                Text(unit).font(MusicStyle.label)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 17)
        .padding(.vertical, 14)
        .charcoalCard()
        .accessibilityElement(children: .combine)
        .contextMenu {
            if let topArtist { Text("常听  \(topArtist)") }
            Text("累计收听 \(Int(seconds)) 秒")
        }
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
                                    .foregroundStyle(Color.paper)
                            }
                    }
                }
            VStack(alignment: .leading, spacing: 4) {
                Text(track.title).font(.body.weight(.medium))
                    .foregroundStyle(Color.white)
                Text(track.artist.isEmpty ? "未知歌手" : track.artist)
                    .font(.subheadline).foregroundStyle(.secondary)
                if let reason {
                    Text(reason).font(.caption).foregroundStyle(Color.muted)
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
    @State private var search = ""

    var body: some View {
        let list = store.library.playlists.first { $0.id == playlistID }
        let members = Set(list?.trackIDs ?? [])
        let songs = store.library.tracks.matching(search)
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
                            .foregroundStyle(selected ? Color.paper : .white.opacity(0.38))
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PlayerPressStyle(haptic: true, pressedScale: 0.96))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .libraryRow()
            }
            if songs.isEmpty {
                if store.library.tracks.isEmpty {
                    ContentUnavailableView("先到搜索或电台收藏歌曲", systemImage: "music.note").libraryRow()
                } else {
                    ContentUnavailableView.search(text: search).libraryRow()
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Color.black.ignoresSafeArea())
        .navigationTitle(list?.name ?? "添加歌曲")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "搜索曲库")
        .libraryMessage(store)
    }
}

private extension View {
    func libraryRow() -> some View {
        listRowInsets(EdgeInsets(top: 4, leading: MusicStyle.gutter, bottom: 4, trailing: MusicStyle.gutter))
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
