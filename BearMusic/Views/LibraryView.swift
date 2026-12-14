import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    enum Filter: String, CaseIterable {
        case all = "全部歌曲"
        case favorites = "我喜欢"
        case picks = "为你推荐"
    }

    let page: LibraryPage
    let player: PlayerEngine
    @EnvironmentObject private var store: MusicStore
    @Environment(\.dismiss) private var dismiss
    @State private var filter = Filter.all
    @State private var search = ""
    @State private var removing: Track?
    @State private var choosingFiles = false

    var body: some View {
        NavigationStack {
            let list = tracks()
            VStack(spacing: 12) {
                if page == .library {
                    Picker("曲库", selection: $filter) {
                        ForEach(Filter.allCases, id: \.self) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                }
                if list.items.isEmpty {
                    unavailable
                } else {
                    songList(list.items, reasons: list.reasons)
                }
            }
            .padding(.top, 6)
            .navigationTitle(page == .queue ? "播放队列" : "我的曲库")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "歌曲、歌手或专辑")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    if store.isImporting { ProgressView() }
                    else if page == .library {
                        Button { choosingFiles = true } label: { Label("导入音乐", systemImage: "plus") }
                    } else {
                        Button(action: store.cycleMode) {
                            Label(store.library.queue.mode.label, systemImage: store.library.queue.mode.symbol)
                        }
                    }
                }
            }
        }
        .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.data],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): Task { await store.importFiles(urls) }
            case .failure(let error): store.message = error.localizedDescription
            }
        }
        .confirmationDialog("从曲库移除这首歌曲？", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { track in
            Button("移除《\(track.title)》", role: .destructive) { store.remove(track) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("应用内的音频、歌词和收听记录会一起删除。“文件”中的原件会保留。")
        }
        .alert("小熊音乐", isPresented: Binding(
            get: { store.message != nil }, set: { if !$0 { store.message = nil } }
        )) { Button("好", role: .cancel) {} } message: { Text(store.message ?? "") }
    }

    private func tracks() -> (items: [Track], reasons: [UUID: String]) {
        let library = store.library
        var items: [Track]
        var reasons: [UUID: String] = [:]
        if page == .queue {
            let lookup = Dictionary(uniqueKeysWithValues: library.tracks.map { ($0.id, $0) })
            items = library.queue.ids.compactMap { lookup[$0] }
        } else {
            switch filter {
            case .all: items = Array(library.tracks.reversed())
            case .favorites: items = library.tracks.reversed().filter(library.isFavorite)
            case .picks:
                let ranked = RecommendationEngine.rank(library.tracks, stats: library.stats)
                items = ranked.map(\.track)
                reasons = Dictionary(uniqueKeysWithValues: ranked.map { ($0.id, $0.reason) })
            }
        }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            items = items.filter { track in
                [track.title, track.artist, track.album].contains { $0.localizedCaseInsensitiveContains(query) }
            }
        }
        return (items, reasons)
    }

    private func songList(_ tracks: [Track], reasons: [UUID: String]) -> some View {
        List {
            Section {
                ForEach(tracks) { track in
                    songRow(track, reason: reasons[track.id]) {
                        store.play(track, in: page == .queue ? nil : tracks)
                        dismiss()
                    }
                    .listRowBackground(Color.clear)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if page == .library {
                            Button(role: .destructive) { removing = track } label: {
                                Label("移除", systemImage: "trash")
                            }
                            .disabled(store.isImporting)
                        }
                    }
                }
            } header: {
                HStack {
                    if page == .library, let first = tracks.first {
                        Button {
                            store.play(first, in: tracks)
                            dismiss()
                        } label: {
                            Label("播放全部", systemImage: "play.fill").font(.subheadline.bold())
                        }
                    } else {
                        Label(store.library.queue.mode.label, systemImage: store.library.queue.mode.symbol)
                    }
                    Spacer()
                    Text("\(tracks.count) 首")
                }
                .padding(.vertical, 6)
                .textCase(nil)
            } footer: {
                if page == .library {
                    Text(filter == .picks
                         ? "根据喜欢、听完、快速切歌和常听歌手在设备上排序。"
                         : "可同时选择音频和同名 LRC 文件。左滑可移除应用内副本。")
                        .font(.footnote)
                        .padding(.top, 8)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private func songRow(_ track: Track, reason: String?, action: @escaping () -> Void) -> some View {
        let selected = track.id == player.current?.id
        let favorite = store.library.isFavorite(track)
        return HStack(spacing: 10) {
            Button(action: action) {
                HStack(spacing: 13) {
                    ArtworkView(track: track, thumbnail: true)
                        .frame(width: 54, height: 54)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            if selected { Image(systemName: "waveform").font(.caption) }
                            Text(track.title).font(.body.weight(.medium))
                        }
                        .foregroundStyle(selected ? Color.polarMint : .white)
                        Text(track.artist).font(.subheadline).foregroundStyle(.secondary)
                        if let reason { Text(reason).font(.caption).foregroundStyle(Color.auroraLilac) }
                    }
                    .lineLimit(1)
                    Spacer(minLength: 0)
                    Text(TimeLabel.text(track.duration))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button { store.toggleFavorite(track) } label: {
                Image(systemName: favorite ? "heart.fill" : "heart")
                    .foregroundStyle(favorite ? Color.berry : .white.opacity(0.48))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(favorite ? "取消喜欢" : "喜欢")
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var unavailable: some View {
        if !search.isEmpty {
            ContentUnavailableView.search(text: search)
        } else if filter == .favorites {
            ContentUnavailableView("还没有喜欢的歌", systemImage: "heart",
                                   description: Text("点击歌曲旁边的爱心收藏。"))
        } else {
            ContentUnavailableView("曲库是空的", systemImage: "music.note.list",
                                   description: Text("在曲库右上角选择音频和同名 LRC 歌词。"))
        }
    }
}
