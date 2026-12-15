import PhotosUI
import SwiftUI

struct SongInfoView: View {
    let track: Track
    @EnvironmentObject private var store: MusicStore
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var artist: String
    @State private var album: String
    @State private var genre: String
    @State private var changingPhoto = false
    @State private var hasLyrics = false

    init(track: Track) {
        self.track = track
        _title = State(initialValue: track.title)
        _artist = State(initialValue: track.artist == "未知歌手" ? "" : track.artist)
        _album = State(initialValue: track.album)
        _genre = State(initialValue: track.genre ?? "")
    }

    private var cleanTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var repairing: Bool { store.repairingID == track.id }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 18) {
                    ArtworkView(track: track)
                        .id(store.artworkRevision)
                        .frame(width: 104, height: 104)
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                    VStack(alignment: .leading, spacing: 5) {
                        Text(track.title).font(.headline).lineLimit(2)
                        Text(track.artist.isEmpty ? "未知歌手" : track.artist)
                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        CoverPicker(track: track, saving: $changingPhoto)
                    }
                }
                if let problem = store.lyricProblem, problem.id == track.id {
                    LyricRecovery(track: track, issue: problem.issue, showCover: false)
                }
                VStack(spacing: 0) {
                    Button { store.path.append(.lyrics(track.id)) } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "text.magnifyingglass").foregroundStyle(Color.polarMint)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("在线找歌词").font(.body.weight(.medium))
                                Text(hasLyrics ? "已匹配 · 可更换版本或粘贴 LRC" : "搜索、预览或粘贴同步歌词")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.secondary)
                        }.frame(minHeight: 70).contentShape(Rectangle())
                    }
                    Divider()
                    Button { store.repairSong(track) } label: {
                        HStack(spacing: 14) {
                            if repairing { ProgressView().controlSize(.small) }
                            else { Image(systemName: "wand.and.stars").foregroundStyle(Color.polarMint) }
                            Text(repairing ? "正在补齐资料…" : "补齐缺少的歌手、封面和歌词")
                                .multilineTextAlignment(.leading)
                            Spacer()
                        }.frame(minHeight: 58).contentShape(Rectangle())
                    }.disabled(repairing)
                    if track.online != nil {
                        Divider()
                        HStack {
                            Text("保存到「我的 · 已下载」")
                            Spacer()
                            DownloadButton(track: track)
                        }.frame(minHeight: 58)
                    }
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16)
                .background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 20))
                Text("编辑歌曲资料").font(.headline)
                VStack(spacing: 0) {
                    entry("歌名", text: $title)
                    Divider()
                    entry("歌手", text: $artist)
                    Divider()
                    entry("专辑", text: $album)
                    Divider()
                    entry("曲风", text: $genre)
                }
                .padding(.horizontal, 16)
                .background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 20))
                Text("封面与选用的歌词立即生效。修改文字后点右上角保存。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(20)
        }
        .background {
            RadialGradient(colors: [.auroraLilac.opacity(0.18), .clear], center: .topLeading,
                           startRadius: 0, endRadius: 440)
                .background(Color.midnight).ignoresSafeArea()
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("歌曲资料")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    store.edit(track, title: cleanTitle,
                               artist: artist.trimmingCharacters(in: .whitespacesAndNewlines),
                               album: album.trimmingCharacters(in: .whitespacesAndNewlines),
                               genre: genre.trimmingCharacters(in: .whitespacesAndNewlines))
                    if store.message == nil { dismiss() }
                }
                .disabled(cleanTitle.isEmpty || changingPhoto)
            }
        }
        .onAppear { updateLyrics() }
        .onChange(of: repairing) { _, _ in updateLyrics() }
        .onChange(of: track) { before, after in
            if title == before.title { title = after.title }
            if artist.isEmpty || artist == before.artist { artist = after.artist == "未知歌手" ? "" : after.artist }
            if album == before.album { album = after.album }
            if genre == (before.genre ?? "") { genre = after.genre ?? "" }
        }
        .alert("歌曲资料", isPresented: Binding(
            get: { store.path.last == .songInfo(track.id) && store.message != nil },
            set: { if !$0 { store.message = nil } }
        )) { Button("好") { store.message = nil } } message: { Text(store.message ?? "") }
    }

    private func entry(_ label: String, text: Binding<String>) -> some View {
        HStack(spacing: 14) {
            Text(label).font(.subheadline).foregroundStyle(.secondary)
            TextField(label, text: text).autocorrectionDisabled()
        }.frame(minHeight: 56)
    }

    private func updateLyrics() {
        hasLyrics = FileManager.default.fileExists(atPath: LibraryFiles.lyricsURL(for: track).path)
    }
}

struct CoverPicker: View {
    let track: Track
    @Binding var saving: Bool
    @EnvironmentObject private var store: MusicStore
    @State private var photo: PhotosPickerItem?
    @State private var failed = false

    var body: some View {
        PhotosPicker(selection: $photo, matching: .images) {
            Label(saving ? "正在设置封面" : "相册选封面", systemImage: "photo")
                .font(.subheadline.weight(.medium)).frame(minHeight: 44)
        }
        .disabled(saving)
        .task(id: photo) {
            guard let photo else { return }
            saving = true
            defer { saving = false }
            do {
                guard let data = try await photo.loadTransferable(type: Data.self) else {
                    throw AudioImporter.Problem.unreadable
                }
                try await store.saveCover(data, for: track)
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .alert("未能设置封面，请选择 15 MB 以内的图片。", isPresented: $failed) {
            Button("好", role: .cancel) {}
        }
    }
}
