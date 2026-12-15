import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

struct DownloadFeedback: ViewModifier {
    let downloads: DownloadStore
    @State private var started = 0
    @State private var completed = 0

    func body(content: Content) -> some View {
        content
            .onReceive(downloads.$jobs) { jobs in
                if let first = jobs.first, first.phase == .resolving, !first.refreshed,
                   !downloads.jobs.contains(where: { $0.token == first.token }) { started &+= 1 }
            }
            .onReceive(downloads.$items) { items in
                if items.count > downloads.items.count { completed &+= 1 }
            }
            .sensoryFeedback(.impact(weight: .medium), trigger: started)
            .sensoryFeedback(.success, trigger: completed)
    }
}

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
                    Image(systemName: "arrow.down.to.line")
                        .foregroundStyle(Color.paper)
                        .frame(width: 44, height: 44)
                }.accessibilityLabel("已保存在本机，查看离线音乐")
            } else if downloads.audio(for: song) != nil {
                Button { store.path.append(.downloads) } label: {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.paper)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("已下载，查看离线音乐")
            } else if let job = downloads.job(for: song) {
                if let error = job.error {
                    Button { showingFailure = true } label: {
                        Image(systemName: "arrow.clockwise.circle")
                            .foregroundStyle(Color.paper)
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
                } else if job.phase == .paused {
                    Button { start(job.track, quality: job.requested) } label: {
                        Image(systemName: "arrow.down.to.line").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("继续下载")
                } else {
                    Button { store.path.append(.downloads) } label: {
                        ZStack {
                            Circle().stroke(.white.opacity(0.2), lineWidth: 2)
                            if let fraction = job.fraction {
                                Circle().trim(from: 0, to: fraction)
                                    .stroke(Color.paper, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                                    .rotationEffect(.degrees(-90))
                                    .animation(reduceMotion ? nil : .linear(duration: 0.2), value: fraction)
                            } else {
                                ProgressView().controlSize(.small)
                            }
                            Image(systemName: "arrow.down").font(.system(size: 10))
                        }
                        .frame(width: 25, height: 25)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel("管理下载")
                    .accessibilityValue(job.fraction.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "正在下载")
                }
            } else {
                Button { choosingQuality = true } label: {
                    Image(systemName: "arrow.down.to.line")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("下载到本机")
            }
        }
        .buttonStyle(PlayerPressStyle(haptic: true))
        .font(.system(size: 21))
        .foregroundStyle(Color.paper)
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
    @State private var query = ""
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
                let filter = MusicSearch.Query(query)
                let matches = filter.ranked(downloads.items) { [$0.title, $0.artist] }
                if !matches.isEmpty {
                    Text("已下载").font(.headline).padding(.top, 10)
                    ForEach(matches) { item in
                        songRow(item).padding(.bottom, 10).rowDivider(inset: 63)
                    }
                } else if downloads.jobs.isEmpty && query.isEmpty {
                    ContentUnavailableView {
                        Label("还没有下载歌曲", systemImage: "arrow.down.circle")
                    } description: {
                        Text("在播放器中点下载按钮，将允许下载的歌曲保存到本机。")
                    }
                    .padding(.top, 8)
                }
                let local = filter.ranked(store.library.collection.filter { $0.online == nil }) { [$0.title, $0.artist, $0.album] }
                if !query.isEmpty && local.isEmpty && matches.isEmpty { ContentUnavailableView.search(text: query) }
                if !local.isEmpty {
                    Text("已在本机 · \(local.count)").font(.headline).padding(.top, 12)
                    ForEach(local) { track in
                        localRow(track, songs: local).padding(.bottom, 10).rowDivider(inset: 63)
                    }
                }
            }
            .padding(.horizontal, MusicStyle.gutter)
            .padding(.vertical, 18)
        }
        .background(Color.settingsBase.ignoresSafeArea())
        .navigationTitle("已下载")
        .searchable(text: $query, prompt: "歌曲、歌手或拼音")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground(.hidden, for: .navigationBar)
        .preferredColorScheme(.dark)
        .tint(.paper)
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
                .font(.subheadline.weight(.medium)).foregroundStyle(Color.paper)
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(downloads.items.count, format: .number)
                    .font(.system(size: 34, weight: .bold).monospacedDigit())
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .animation(reduceMotion ? nil : MusicStyle.spring, value: downloads.items.count)
                Text("首").foregroundStyle(.secondary)
                Spacer()
                Text(size(downloads.bytesUsed)).font(.title3.monospacedDigit().weight(.medium))
            }
            Text("小云直连支持后台下载。需要逐次检查跳转的音源可能在后台暂停。音源支持断点续传时可接着下载。")
                .font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(19)
        .charcoalCard()
    }

    private func taskRow(_ job: DownloadStore.Job) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 12) {
                ArtworkView(track: job.track, thumbnail: true)
                    .frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 5) {
                    Text(job.track.title).font(.subheadline.weight(.medium)).lineLimit(1)
                    Text(jobStatus(job)).font(.caption).foregroundStyle(Color.muted)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                taskControls(job)
            }
            if let error = job.error {
                Text(error).font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if job.bytes > 0 || job.active {
                ProgressView(value: job.fraction).progressViewStyle(.linear)
                    .tint(.paper)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.24), value: job.fraction)
            }
            if job.hasResumeData && !job.active {
                Text("已保存断点，继续时优先续传").font(.caption).foregroundStyle(Color.muted)
            }
        }
        .padding(14)
        .charcoalCard()
        .animation(reduceMotion ? nil : MusicStyle.spring, value: job.phase)
    }

    private func jobStatus(_ job: DownloadStore.Job) -> String {
        let label: String
        switch job.phase {
        case .paused: label = "已暂停"
        case .pausing: label = "正在暂停"
        case .failed: label = job.pendingHost == nil ? "下载未完成" : "等待校验"
        case .checking: label = "正在校验"
        case .transferring, .resolving:
            label = job.resuming ? "正在续传" : job.requested.name
        }
        if job.bytes == 0 && (!job.active || job.phase == .checking) { return label }
        return label + " · " + progressLabel(job)
    }

    private func taskControls(_ job: DownloadStore.Job) -> some View {
        HStack(spacing: 0) {
            if job.phase != .checking && job.phase != .pausing {
                Button {
                    if job.active { downloads.pause(job.id) }
                    else { store.download(job.track, quality: job.requested, forceRefresh: true) }
                } label: {
                    Text(job.active ? "暂停" : job.error == nil ? "继续" : "重试")
                        .font(MusicStyle.label).frame(minWidth: 46, minHeight: 44)
                        .contentShape(Rectangle())
                }.fixedSize()
            }
            Button { downloads.cancel(job.id) } label: {
                Image(systemName: "xmark").font(.subheadline)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("取消下载")
        }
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
                                .background(Color.charcoal)
                        }
                    }
                    .frame(width: 51, height: 51).clipShape(RoundedRectangle(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(track?.title ?? item.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text(track?.artist ?? item.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Text(file == nil ? "文件已丢失" : fileInfo(item))
                            .font(.caption2).foregroundStyle(file == nil ? Color.paper : Color.muted)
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
