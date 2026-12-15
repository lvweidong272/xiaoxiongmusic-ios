import SwiftUI

/// Presented by the player's navigation route. Never opens the system file picker.
struct LyricSearchView: View {
    let track: Track
    @EnvironmentObject private var store: MusicStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var title: String
    @State private var artist: String
    @State private var mode: Mode
    @State private var startSimplified: Bool
    @State private var savingCover = false
    @State private var pasted = ""
    @State private var choices: [LyricCandidate] = []
    @State private var preview: LyricCandidate?
    @State private var status: String?
    @State private var error: String?
    @State private var lookup: Task<Void, Never>?
    @FocusState private var focus: Field?

    private enum Mode: Hashable { case online, paste }
    private enum Field: Hashable { case title, artist, text }

    init(track: Track, entry: LyricEntry = .search) {
        self.track = track
        _mode = State(initialValue: entry == .paste ? .paste : .online)
        _startSimplified = State(initialValue: entry == .simplified)
        _title = State(initialValue: entry == .simplified ? LyricsLookup.simplifiedTitle(track.title) : track.title)
        _artist = State(initialValue: RecommendationEngine.artistKey(track.artist) == nil ? "" : track.artist)
    }

    var body: some View {
        Group {
            if let preview {
                lyricPreview(preview)
                    .transition(reduceMotion ? .identity : .opacity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        songHeader
                        Picker("获取歌词", selection: $mode) {
                            Text("在线选词").tag(Mode.online)
                            Text("粘贴 LRC").tag(Mode.paste)
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: mode) { _, _ in
                            focus = nil
                            cancelLookup()
                        }
                        if mode == .online { searchPanel } else { pastePanel }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            LinearGradient(colors: [.auroraLilac.opacity(0.14), .clear, .polarMint.opacity(0.05)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .background(Color.midnight).ignoresSafeArea()
        }
        .preferredColorScheme(.dark)
        .tint(.polarMint)
        .navigationTitle(preview == nil ? "选择歌词" : "歌词预览")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(preview != nil)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            if preview != nil {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { preview = nil }
                    } label: { Label("返回选词", systemImage: "chevron.left") }
                }
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { focus = nil }
            }
        }
        .alert("歌词", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) { Button("好", role: .cancel) {} } message: { Text(error ?? "") }
        .onAppear {
            if startSimplified {
                startSimplified = false
                search()
            }
        }
        .onDisappear { cancelLookup() }
    }

    private var songHeader: some View {
        HStack(spacing: 14) {
            ArtworkView(track: track, thumbnail: true)
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            VStack(alignment: .leading, spacing: 5) {
                Text(track.title).font(.headline).lineLimit(2)
                Text(track.artist.isEmpty ? "未知歌手" : track.artist)
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if track.duration > 0 {
                Text(TimeLabel.text(track.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var searchPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 0) {
                field("歌名", binding: $title, id: .title)
                Divider()
                field("歌手", binding: $artist, id: .artist)
            }
            .padding(.horizontal, 15)
            .background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 17, style: .continuous))
            Text("可修改搜索词，不会改动歌曲信息。联网搜索会将必要的曲目信息发送给可用来源和 LRCLIB。")
                .font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if store.connection.offline {
                Button { mode = .paste } label: {
                    Label("当前离线，改用粘贴歌词", systemImage: "doc.on.clipboard")
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.bordered)
            } else if lookup != nil {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("正在查找同步歌词…").font(.subheadline)
                    Spacer()
                    Button("停止") { cancelLookup() }.frame(minHeight: 44)
                }
            } else {
                Button(action: search) {
                    Label(choices.isEmpty ? "搜索同步歌词" : "重新搜索", systemImage: "magnifyingglass")
                }
                .buttonStyle(LyricsPrimaryButton())
                .disabled(cleanTitle.isEmpty)
            }
        }
        if let status, lookup == nil {
            VStack(alignment: .leading, spacing: 8) {
                Text(status).font(.subheadline).foregroundStyle(.secondary)
                Button("简化歌名重搜") {
                    title = LyricsLookup.simplifiedTitle(cleanTitle)
                    search()
                }.disabled(store.connection.offline)
                HStack {
                    Button("手动改词搜") { focus = .title }
                    Spacer()
                    Button("粘贴 LRC") { mode = .paste }
                }.frame(minHeight: 44)
                CoverPicker(track: track, saving: $savingCover)
            }
            .font(.subheadline.weight(.medium)).foregroundStyle(Color.polarMint)
        }
        if !choices.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("可预览 \(choices.count) 版").font(.headline)
                ForEach(choices) { item in
                    Button { open(item) } label: {
                        VStack(alignment: .leading, spacing: 10) {
                            candidateHeader(item)
                            Text(item.timeline.lines.prefix(2).map(\.text).joined(separator: "\n"))
                                .font(.subheadline).foregroundStyle(.white.opacity(0.75))
                                .lineLimit(2).multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(15)
                        .background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 17, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("预览全部歌词")
                }
            }
        }
    }

    private func field(_ label: String, binding: Binding<String>, id: Field) -> some View {
        HStack(spacing: 14) {
            Text(label).font(.subheadline).foregroundStyle(.secondary)
            TextField(id == .title ? "必填" : "可选", text: Binding(
                get: { binding.wrappedValue },
                set: { binding.wrappedValue = $0; resetSearch() }
            ))
                .accessibilityLabel(label)
                .focused($focus, equals: id)
                .submitLabel(id == .title ? .next : .search)
                .onSubmit {
                    if id == .title { focus = .artist }
                    else { search() }
                }
            if !binding.wrappedValue.isEmpty {
                Button { binding.wrappedValue = ""; resetSearch() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary).frame(width: 32, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空\(label)")
            }
        }
        .frame(minHeight: 54)
    }

    private var pastePanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("粘贴带时间标记的歌词，每行以 [00:12.50] 这样的时间开头。内容仅在本机处理。")
                .font(.subheadline).foregroundStyle(.secondary)
            TextEditor(text: $pasted)
                .font(.body.monospacedDigit())
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .scrollContentBackground(.hidden)
                .focused($focus, equals: .text)
                .padding(10)
                .frame(minHeight: 240, maxHeight: 360)
                .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .accessibilityLabel("带时间标记的 LRC 歌词")
            HStack {
                PasteButton(payloadType: String.self) { values in
                    guard let value = values.first else { return }
                    guard value.utf8.count <= 2_000_000 else { error = "歌词不能超过 2 MB。"; return }
                    pasted = value
                }
                Spacer()
                Button("清空") { pasted = "" }.disabled(pasted.isEmpty).frame(minHeight: 44)
            }
            Button(action: previewPaste) {
                Label("预览歌词", systemImage: "text.alignleft")
            }
            .buttonStyle(LyricsPrimaryButton())
            .disabled(pasted.isEmpty)
        }
    }

    private func candidateHeader(_ item: LyricCandidate) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(item.title).font(.headline).lineLimit(1)
                Spacer(minLength: 0)
                Text(item.source == "paste" ? "本机粘贴" : item.match.label)
                    .font(.caption.bold())
                    .foregroundStyle(item.match == .alternative ? Color.orange : .polarMint)
            }
            Text([item.artist, item.album].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            HStack(spacing: 8) {
                Text(sourceName(item.source))
                Text("\(item.timeline.lines.count) 行")
                if item.duration > 0 { Text(TimeLabel.text(item.duration)) }
                if item.duration > 0 && track.duration > 0 && abs(item.duration - track.duration) >= 1 {
                    Text("时长差 \(Int(abs(item.duration - track.duration).rounded())) 秒")
                }
            }
            .font(.caption.monospacedDigit()).foregroundStyle(Color.auroraLilac)
        }
    }

    private func lyricPreview(_ item: LyricCandidate) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            candidateHeader(item).padding(20)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 17) {
                    ForEach(item.timeline.lines) { line in
                        HStack(alignment: .firstTextBaseline, spacing: 14) {
                            Text(TimeLabel.text(line.time))
                                .font(.caption.monospacedDigit()).foregroundStyle(Color.polarMint)
                                .frame(minWidth: 40, alignment: .trailing)
                            Text(line.text).font(.body).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(20)
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 9) {
                    Text(item.match == .alternative ? "版本或时长不同，请核对后再替换原歌词。" : "应用后将替换这首歌在本机的歌词。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button {
                        do {
                            try store.saveLyrics(item.text, for: track)
                            dismiss()
                        } catch {
                            self.error = error.localizedDescription
                        }
                    } label: {
                        Label("应用到《\(track.title)》", systemImage: "checkmark")
                            .lineLimit(1)
                    }
                    .buttonStyle(LyricsPrimaryButton())
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
                .background(.ultraThinMaterial)
            }
        }
    }

    private var cleanTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func search() {
        guard !cleanTitle.isEmpty, !store.connection.offline, lookup == nil else { return }
        guard cleanTitle.utf8.count + artist.utf8.count <= 510 else {
            error = "搜索词过长，请简化歌名或歌手。"
            return
        }
        focus = nil
        status = nil
        choices = []
        let requestTitle = cleanTitle
        let requestArtist = artist
        let sources = store.settings.active.map(\.id)
        lookup = Task {
            let results = await LyricsLookup.outcome(track, title: requestTitle, artist: requestArtist,
                                                     activeSources: sources, manual: true, update: { partial in
                guard !Task.isCancelled else { return }
                choices = partial
            })
            guard !Task.isCancelled else { return }
            choices = results.choices
            lookup = nil
            status = results.issue?.message
        }
    }

    private func previewPaste() {
        guard let candidate = LyricCandidate(title: track.title, artist: track.artist, album: track.album,
                                             duration: track.duration, source: "paste", text: pasted,
                                             match: .original) else {
            error = "没有读到有效的时间标记，请粘贴 2 MB 以内的同步 LRC 歌词。"
            return
        }
        open(candidate)
    }

    private func open(_ item: LyricCandidate) {
        cancelLookup()
        focus = nil
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { preview = item }
    }

    private func resetSearch() {
        cancelLookup()
        choices = []
        status = nil
    }

    private func cancelLookup() {
        lookup?.cancel()
        lookup = nil
    }

    private func sourceName(_ id: String) -> String {
        if id == "lrclib" { return "LRCLIB" }
        if id == "paste" { return "LRC" }
        return store.settings.active.first(where: { $0.id == id })?.name ?? id.uppercased()
    }
}

struct LyricRecovery: View {
    let track: Track
    let issue: LyricsLookup.Issue
    var showCover = true
    @EnvironmentObject private var store: MusicStore
    @State private var savingCover = false

    var body: some View {
        VStack(spacing: 6) {
            Text(issue.message)
                .font(.subheadline).foregroundStyle(.white.opacity(0.86))
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            Button("简化歌名重搜") { store.path.append(.lyrics(track.id, .simplified)) }
                .frame(minHeight: 44).disabled(store.connection.offline)
            HStack(spacing: 20) {
                Button("手动改词搜") { store.path.append(.lyrics(track.id)) }
                Button("粘贴 LRC") { store.path.append(.lyrics(track.id, .paste)) }
            }.frame(minHeight: 44)
            if showCover { CoverPicker(track: track, saving: $savingCover) }
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(Color.polarMint)
        .padding(16)
        .glassCard(.polarMint, radius: 16)
    }
}

private struct LyricsPrimaryButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(Color.midnight)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(Color.polarMint.opacity(enabled ? (configuration.isPressed ? 0.74 : 1) : 0.32),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(Rectangle())
    }
}
