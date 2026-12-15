import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

struct DownloadButton: View {
    let track: Track
    var matches: [Track] = []
    @EnvironmentObject private var store: MusicStore
    @EnvironmentObject private var downloads: DownloadStore
    @State private var showingFailure = false
    @State private var choosingQuality = false
    @AppStorage("lastDownloadQuality") private var preferred = SoundQuality.exhigh.rawValue
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let song = store.saved(track) ?? track
        Group {
            if song.online == nil {
                Button { store.path.append(.downloads) } label: {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(Color.polarMint)
                        .frame(width: 44, height: 44)
                }.accessibilityLabel("已保存在本机，查看离线音乐")
            } else if downloads.audio(for: song) != nil {
                Button { store.path.append(.downloads) } label: {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(Color.polarMint)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("已下载，查看离线音乐")
            } else if let job = downloads.job(for: song) {
                if let error = job.error {
                    Button { showingFailure = true } label: {
                        Image(systemName: "arrow.clockwise.circle")
                            .foregroundStyle(Color.berry)
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("下载失败，查看原因")
                    .accessibilityHint(error)
                    .alert("下载未完成", isPresented: $showingFailure) {
                        Button("重试") { start(song, quality: job.requested) }
                        Button("更换音质") { choosingQuality = true }
                        Button("查看下载") { store.path.append(.downloads) }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text(error)
                    }
                } else {
                    Button { downloads.cancel(job.id) } label: {
                        ZStack {
                            Circle().stroke(.white.opacity(0.2), lineWidth: 2)
                            if let fraction = job.fraction {
                                Circle().trim(from: 0, to: fraction)
                                    .stroke(Color.polarMint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                                    .rotationEffect(.degrees(-90))
                                    .animation(reduceMotion ? nil : .linear(duration: 0.2), value: fraction)
                            } else {
                                ProgressView().controlSize(.small)
                            }
                            Image(systemName: "stop.fill").font(.system(size: 8))
                        }
                        .frame(width: 25, height: 25)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel("取消下载")
                    .accessibilityValue(job.fraction.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "正在下载")
                }
            } else {
                Button { choosingQuality = true } label: {
                    Image(systemName: "arrow.down.circle")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("下载到本机")
            }
        }
        .buttonStyle(PlayerPressStyle(haptic: true))
        .font(.system(size: 24, weight: .medium))
        .confirmationDialog("选择下载音质", isPresented: $choosingQuality, titleVisibility: .visible) {
            ForEach(SoundQuality.allCases.filter { $0 != .auto }) { quality in
                Button(quality.name + (preferred == quality.rawValue ? " ✓" : "")) {
                    preferred = quality.rawValue
                    start(song, quality: quality)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("音源不支持时会降低音质，实际音质可在「已下载」查看。")
        }
    }

    private func start(_ song: Track, quality: SoundQuality) {
        // Both Retry and choosing another tier can restart a failed transfer.
        let retry = downloads.job(for: song)?.error != nil
        store.download(song, quality: quality, matches: matches, forceRefresh: retry)
        if let message = downloads.message {
            downloads.message = nil
            store.message = message
        }
    }
}

struct DownloadsView: View {
    @EnvironmentObject private var downloads: DownloadStore
    @EnvironmentObject private var store: MusicStore
    @State private var deleting: DownloadStore.Item?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 15) {
                summary
                if !downloads.jobs.isEmpty {
                    Text("下载任务").font(.headline).padding(.top, 10)
                    ForEach(downloads.jobs) { job in
                        taskRow(job)
                    }
                }
                if !downloads.items.isEmpty {
                    Text("已下载").font(.headline).padding(.top, 10)
                    ForEach(downloads.items) { item in
                        songRow(item)
                    }
                } else if downloads.jobs.isEmpty {
                    ContentUnavailableView {
                        Label("还没有下载歌曲", systemImage: "arrow.down.circle")
                    } description: {
                        Text("在播放器中点下载按钮，将允许下载的歌曲保存到本机。")
                    }
                    .glassCard(.auroraLilac)
                    .padding(.top, 8)
                }
                let local = store.library.collection.filter { $0.online == nil }
                if !local.isEmpty {
                    Text("已在本机 · \(local.count)").font(.headline).padding(.top, 12)
                    ForEach(local) { track in
                        localRow(track, songs: local)
                    }
                }
            }
            .padding(.horizontal, MusicStyle.gutter)
            .padding(.vertical, 18)
        }
        .background {
            ZStack(alignment: .topLeading) {
                Color.midnight
                RadialGradient(colors: [.polarMint.opacity(0.12), .clear],
                               center: .topLeading, startRadius: 0, endRadius: 420)
            }.ignoresSafeArea()
        }
        .navigationTitle("我的下载")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground(.hidden, for: .navigationBar)
        .preferredColorScheme(.dark)
        .tint(.polarMint)
        .confirmationDialog("移除本机下载？", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible, presenting: deleting) { item in
            Button("移除下载", role: .destructive) { downloads.remove(item.id) }
            Button("取消", role: .cancel) {}
        } message: { item in
            Text("将删除《\(item.title)》的离线文件，保留音乐库和歌单记录。")
        }
        .alert("我的下载", isPresented: Binding(
            get: { downloads.message != nil },
            set: { if !$0 { downloads.message = nil } }
        )) {
            Button("好") { downloads.message = nil }
        } message: {
            Text(downloads.message ?? "")
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("本机离线音乐", systemImage: "internaldrive.fill")
                .font(.subheadline.weight(.medium)).foregroundStyle(Color.polarMint)
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(downloads.items.count, format: .number)
                    .font(.system(size: 38, weight: .semibold, design: .rounded).monospacedDigit())
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .animation(reduceMotion ? nil : MusicStyle.spring, value: downloads.items.count)
                Text("首").foregroundStyle(.secondary)
                Spacer()
                Text(size(downloads.bytesUsed)).font(.title3.monospacedDigit().weight(.medium))
            }
            Text("清理播放缓存会保留这些歌曲。下载时请保持应用在前台，完成后可从歌曲右侧分享或存入文件。")
                .font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(19)
        .background {
            RoundedRectangle(cornerRadius: 24)
                .fill(LinearGradient(colors: [.polarMint.opacity(0.13), .auroraLilac.opacity(0.15)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay { RoundedRectangle(cornerRadius: 24).strokeBorder(MusicStyle.rim) }
        }
    }

    private func taskRow(_ job: DownloadStore.Job) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 12) {
                ArtworkView(track: job.track, thumbnail: true)
                    .frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 5) {
                    Text(job.track.title).font(.subheadline.weight(.medium)).lineLimit(1)
                    if job.error == nil {
                        Text("\(job.requested.name) · \(progressLabel(job))").font(MusicStyle.digits).foregroundStyle(.secondary)
                    } else {
                        Text("下载未完成").font(.caption).foregroundStyle(Color.berry)
                    }
                }
                Spacer(minLength: 0)
                if job.error != nil {
                    Button("重试") {
                        store.download(job.track, quality: job.requested, forceRefresh: true)
                    }.font(.subheadline.weight(.medium))
                }
                Button { downloads.cancel(job.id) } label: {
                    Image(systemName: "xmark.circle.fill").font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 44)
                }
                .accessibilityLabel(job.error == nil ? "取消下载" : "移除任务")
            }
            if let error = job.error {
                Text(error).font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ProgressView(value: job.fraction).progressViewStyle(.linear)
                    .tint(.polarMint)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.24), value: job.fraction)
            }
        }
        .padding(14)
        .glassCard(job.error == nil ? .polarMint : .berry, radius: 17)
        .buttonStyle(PlayerPressStyle(haptic: true))
    }

    private func songRow(_ item: DownloadStore.Item) -> some View {
        let track = store.library.track(item.id)
        let file = downloads.url(for: item.id)
        return HStack(spacing: 7) {
            Button {
                guard let track, file != nil else {
                    downloads.message = "找不到这首歌的本地记录，请移除下载后重新保存。"
                    return
                }
                let songs = downloads.items.compactMap { store.library.track($0.id) }
                store.play(track, in: songs, cachedOnly: true)
                store.path.removeAll()
            } label: {
                HStack(spacing: 12) {
                    Group {
                        if let track {
                            ArtworkView(track: track, thumbnail: true)
                        } else {
                            Image(systemName: "music.note").frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(Color.auroraLilac.opacity(0.2))
                        }
                    }
                    .frame(width: 51, height: 51).clipShape(RoundedRectangle(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(track?.title ?? item.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text(track?.artist ?? item.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Text(file == nil ? "文件已丢失" : fileInfo(item))
                            .font(.caption2).foregroundStyle(file == nil ? Color.berry : Color.polarMint)
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            .buttonStyle(PlayerPressStyle(pressedScale: 0.97))
            if let file {
                ShareLink(item: ExportedSong(url: file, title: track?.title ?? item.title,
                                             artist: track?.artist ?? item.artist),
                          preview: SharePreview(Text(track?.title ?? item.title))) {
                    Image(systemName: "square.and.arrow.up").frame(width: 39, height: 44)
                }
                .accessibilityLabel("分享或导出歌曲")
            }
            Button { deleting = item } label: {
                Image(systemName: "trash").frame(width: 38, height: 44).foregroundStyle(.secondary)
            }
            .accessibilityLabel("移除下载")
        }
    }

    private func localRow(_ track: Track, songs: [Track]) -> some View {
        HStack(spacing: 12) {
            Button {
                store.play(track, in: songs)
                store.path.removeAll()
            } label: {
                HStack(spacing: 12) {
                    ArtworkView(track: track, thumbnail: true)
                        .frame(width: 51, height: 51).clipShape(RoundedRectangle(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(track.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text(track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                }.contentShape(Rectangle())
            }.buttonStyle(PlayerPressStyle(pressedScale: 0.97))
            ShareLink(item: ExportedSong(url: LibraryFiles.audioURL(for: track), title: track.title, artist: track.artist),
                      preview: SharePreview(Text(track.title))) {
                Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
            }.accessibilityLabel("分享或导出本机歌曲")
        }
    }

    private func progressLabel(_ job: DownloadStore.Job) -> String {
        if let fraction = job.fraction {
            if fraction >= 1 { return "正在校验音频" }
            return "\(Int(fraction * 100))% · \(size(job.bytes))"
        }
        return job.bytes > 0 ? "已下载 \(size(job.bytes))" : "正在获取音频"
    }

    private func size(_ bytes: Int) -> String {
        if bytes == 0 { return "0 MB" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private func fileInfo(_ item: DownloadStore.Item) -> String {
        let quality = SoundQuality(rawValue: item.quality)?.name ?? "源端音质"
        return [quality, item.format.uppercased(), size(item.bytes)].joined(separator: " · ")
    }
}

/// Only invoked by the system share action. No extra audio copy is held in memory.
private struct ExportedSong: Transferable {
    let url: URL
    let title: String
    let artist: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation<ExportedSong>(exportedContentType: .audio) { song in
            SentTransferredFile(song.url)
        }
        .suggestedFileName { song in
            let reserved = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
            let label = [song.artist, song.title].filter { !$0.isEmpty }.joined(separator: " - ")
            let clean = label.components(separatedBy: reserved).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (clean.isEmpty ? "Audio" : String(clean.prefix(55))) + "." + song.url.pathExtension
        }
    }
}
