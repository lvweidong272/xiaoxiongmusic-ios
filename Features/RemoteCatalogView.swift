import SwiftUI

private extension CatalogEntry {
    var title: String {
        switch self {
        case .playlist(let list): return list.title
        case .album(let album): return album.title
        case .artist(let artist): return artist.name
        }
    }

    var subtitle: String {
        let parts: [String?]
        switch self {
        case .playlist(let list):
            parts = [list.creator, list.trackCount.map { "\($0) 首" },
                     list.playCount.map { "\($0.formatted()) 次播放" }]
        case .album(let album):
            parts = [album.artist, album.released.map { $0.formatted(.dateTime.year().month().day()) },
                     album.trackCount.map { "\($0) 首" }]
        case .artist(let artist):
            parts = [artist.songCount.map { "\($0) 首作品" }, artist.albumCount.map { "\($0) 张专辑" }]
        }
        return parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var cover: String? {
        switch self {
        case .playlist(let list): return list.cover
        case .album(let album): return album.cover
        case .artist(let artist): return artist.avatar
        }
    }

    var scope: SearchScope {
        switch self {
        case .playlist: return .playlists
        case .album: return .albums
        case .artist: return .artists
        }
    }
}

private struct CatalogArtwork: View {
    let entry: CatalogEntry
    let side: CGFloat
    @EnvironmentObject private var store: MusicStore

    var body: some View {
        let remote = entry.cover.flatMap { URL(string: $0) }
        AsyncImage(url: store.connection.constrained ? nil : remote) { phase in
            if case .success(let image) = phase {
                image.resizable().scaledToFill()
            } else {
                Color.charcoal.overlay {
                    Image(systemName: entry.scope == .artists ? "person.fill" : "music.note")
                        .font(.system(size: side * 0.32)).foregroundStyle(Color.muted)
                }
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: entry.scope == .artists ? side / 2 : min(14, side / 6)))
        .accessibilityHidden(true)
    }
}

struct RemoteCatalogRow: View {
    let entry: CatalogEntry
    var body: some View {
        HStack(spacing: 13) {
            CatalogArtwork(entry: entry, side: 58)
            VStack(alignment: .leading, spacing: 6) {
                Text(entry.title).font(.body.weight(.medium)).lineLimit(1)
                if !entry.subtitle.isEmpty {
                    Text(entry.subtitle).font(.footnote).foregroundStyle(Color.muted).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(Color.muted)
        }
        .frame(minHeight: 82).contentShape(Rectangle())
        .rowDivider(inset: 71)
    }
}

struct RemoteCatalogView: View {
    let entry: CatalogEntry
    @EnvironmentObject private var store: MusicStore
    @State private var tracks: [Track] = []
    @State private var albums: [RemoteAlbumSummary] = []
    @State private var albumError: String?
    @State private var error: String?
    @State private var saved = false
    @State private var loading = true
    @State private var retry = 0
    @State private var loaded = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                header
                if loading {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 94)
                } else if let error {
                    retryButton(error)
                } else {
                    controls
                    if entry.scope == .artists { discography }
                    Text(entry.scope == .artists ? "热门单曲" : "全部歌曲 · \(tracks.count)")
                        .font(.headline).padding(.top, 20).padding(.bottom, 8)
                    if tracks.isEmpty {
                        Text("这个来源暂未提供公开曲目").font(.subheadline).foregroundStyle(Color.muted)
                    }
                    ForEach(tracks) { track in trackRow(track) }
                }
            }
            .padding(.horizontal, MusicStyle.gutter)
            .padding(.vertical, 18)
        }
        .background(Color.black.ignoresSafeArea())
        .navigationTitle(entry.scope.rawValue + "详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .buttonStyle(PlayerPressStyle())
        .task(id: retry) { if !loaded { await load() } }
        .alert("小熊音乐", isPresented: Binding(
            get: { store.path.last == .catalog(entry) && store.message != nil },
            set: { if !$0 { store.message = nil } }
        )) { Button("好") { store.message = nil } } message: { Text(store.message ?? "") }
    }

    private var header: some View {
        HStack(spacing: 18) {
            CatalogArtwork(entry: entry, side: 112)
            VStack(alignment: .leading, spacing: 10) {
                Text(entry.title).font(.title3.bold()).fixedSize(horizontal: false, vertical: true)
                if !entry.subtitle.isEmpty {
                    Text(entry.subtitle).font(.subheadline).foregroundStyle(Color.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }.padding(.bottom, 22)
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Button {
                if let first = tracks.first { store.playCatalog(first, in: tracks) }
            } label: {
                Label(entry.scope == .artists ? "播放热门" : "播放全部", systemImage: "play.fill")
                    .foregroundStyle(Color.black)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(Color.sodaMint, in: Capsule())
            }
            .buttonStyle(PlayerPressStyle(haptic: true, medium: true))
            if case .playlist(let list) = entry {
                Button {
                    saved = store.saveCatalogPlaylist(list.title, tracks: tracks)
                } label: {
                    Text(saved ? "已收藏" : "收藏为我的歌单")
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color.charcoal, in: Capsule())
                }
                .disabled(saved)
                .sensoryFeedback(.success, trigger: saved)
            }
        }
        .lineLimit(1).minimumScaleFactor(0.8).font(MusicStyle.label)
        .disabled(tracks.isEmpty).opacity(tracks.isEmpty ? 0.48 : 1)
    }

    @ViewBuilder private var discography: some View {
        if let albumError {
            retryButton(albumError)
        } else if !albums.isEmpty {
            Text("专辑").font(.headline).padding(.top, 24).padding(.bottom, 12)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(albums) { album in
                        Button { store.path.append(.catalog(.album(album))) } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                CatalogArtwork(entry: .album(album), side: 110)
                                Text(album.title).lineLimit(2).font(.subheadline)
                            }.frame(width: 110, alignment: .leading)
                        }
                    }
                }
            }
        }
    }

    private func trackRow(_ track: Track) -> some View {
        HStack(spacing: 6) {
            Button { store.playCatalog(track, in: tracks) } label: {
                HStack(spacing: 12) {
                    SearchCover(track: track, remote: store.connection.constrained ? nil : track.online?.cover)
                        .frame(width: 46, height: 46)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(track.title).lineLimit(1).font(.body.weight(.medium))
                        Text(track.artist).lineLimit(1).font(.footnote).foregroundStyle(Color.muted)
                    }
                    Spacer(minLength: 0)
                    if track.duration > 0 {
                        Text(TimeLabel.text(track.duration)).font(MusicStyle.digits).foregroundStyle(Color.muted)
                    }
                }.frame(minHeight: 68).contentShape(Rectangle())
            }
            .buttonStyle(PlayerPressStyle(haptic: true, pressedScale: 0.96, medium: true))
            DownloadButton(track: track, matches: tracks)
        }
        .rowDivider(inset: 58)
    }

    private func retryButton(_ message: String) -> some View {
        HStack {
            Text(message).font(.subheadline).foregroundStyle(Color.muted)
            Spacer()
            Button("重试") { loaded = false; retry += 1 }.frame(minHeight: 44)
        }.padding(.vertical, 12)
    }

    private func load() async {
        error = nil
        loading = true
        do {
            switch entry {
            case .playlist(let playlist):
                let result = try await CatalogSearch.fetchPlaylistTracks(playlist)
                try Task.checkCancellation()
                tracks = result.tracks
            case .album(let album):
                let result = try await CatalogSearch.fetchAlbumTracks(album)
                try Task.checkCancellation()
                tracks = result.tracks
            case .artist(let artist):
                let result = try await CatalogSearch.fetchArtistDetail(artist)
                try Task.checkCancellation()
                tracks = result.tracks
                albums = result.albums
                albumError = result.albumError
            }
            loaded = true
        } catch {
            guard !Task.isCancelled else { return }
            self.error = (error as? CatalogSearch.Failure)?.localizedDescription ?? "无法连接音源，请检查网络后重试。"
        }
        loading = false
    }
}
