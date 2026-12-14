import SwiftUI

@MainActor
struct SearchView: View {
    @EnvironmentObject private var store: MusicStore
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editing: Bool
    @State private var input: String
    @State private var scope = SearchScope.all
    @State private var action = SearchAction.typing
    @State private var pages = [String: SearchPage]()
    @State private var matches = [Track]()
    @State private var matchedTerm = ""
    @State private var loading = Set<String>()
    @State private var lxSources = Set<String>()
    private var supported: Set<String> { lxSources.union(["wy"]).union(store.settings.endpointSources) }
    @State private var showingSettings = false
    @State private var checked = Set<String>()
    @State private var playable: [String: String] = [:]
    @State private var filtering = false
    @State private var checking: Task<Void, Never>?

    init(initial: String = "") {
        _input = State(initialValue: initial)
    }

    private var term: String { input.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var lines: [SourceLine] {
        let active = store.settings.active
        return active.filter { $0.id == "wy" } + active.filter { $0.id != "wy" }
    }

    private var request: SearchRequest {
        SearchRequest(term: term, scope: scope, enabled: lines.map(\.id), action: action)
    }

    private var online: [Track] {
        // Interleave by rank. An early response from one catalog should not
        // bury the first matches from the others under a full page of songs.
        let groups = request.targets.compactMap { pages[$0]?.tracks }
        if groups.count == 1 { return groups[0] }
        var tracks = [Track]()
        for index in 0..<(groups.map(\.count).max() ?? 0) {
            for group in groups where index < group.count { tracks.append(group[index]) }
        }
        return tracks
    }

    private var coverIDs: [String] {
        guard store.settings.repair, request.targets.contains("wy"), !store.connection.constrained,
              !store.connection.offline else { return [] }
        return (pages["wy"]?.tracks.suffix(20) ?? []).compactMap { $0.online?.songID }
    }

    var body: some View {
        let search = request
        let local = LibrarySearch(term: scope == .local || scope == .all ? term : "",
                                  tracks: store.library.tracks)
        NavigationStack {
            VStack(spacing: 0) {
                searchField.padding(.horizontal, 18)
                sourcePicker
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if term.isEmpty {
                            welcome
                        } else {
                            results
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 40)
                }
                .id(SearchLocation(term: term, scope: scope))
                .scrollDismissesKeyboard(.interactively)
            }
            .background {
                ZStack {
                    Color.midnight
                    RadialGradient(colors: [.auroraLilac.opacity(0.17), .clear],
                                   center: .topTrailing, startRadius: 0, endRadius: 355)
                    RadialGradient(colors: [.polarMint.opacity(0.09), .clear],
                                   center: .bottomLeading, startRadius: 0, endRadius: 360)
                }.ignoresSafeArea()
            }
            .navigationTitle("搜索音乐")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { close() }.foregroundStyle(.white.opacity(0.85))
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: settings) {
                        Image(systemName: "slider.horizontal.3").foregroundStyle(Color.polarMint)
                    }.accessibilityLabel("音源设置")
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(.polarMint)
        .onAppear {
            #if DEBUG && targetEnvironment(simulator)
            // Avoid covering the search shortcuts with the simulator's
            // first-run system keyboard tutorial in release screenshots.
            if ProcessInfo.processInfo.arguments.contains("-preview") { return }
            #endif
            if term.isEmpty { editing = true }
        }
        .onDisappear { resetChecks() }
        .onReceive(store.lx.$sources) { sources in
            lxSources = Set(sources.keys)
        }
        .onChange(of: search.enabled) { _, enabled in
            resetChecks()
            pages = pages.filter { enabled.contains($0.key) }
            if case .line(let id) = scope, !enabled.contains(id) { select(.all) }
        }
        .task(id: search) { await run(search) }
        .task(id: coverIDs) {
            let ids = coverIDs
            guard !ids.isEmpty else { return }
            let covers = await CatalogSearch.cloudCovers(for: ids)
            guard !Task.isCancelled, !covers.isEmpty, var page = pages["wy"] else { return }
            for i in page.tracks.indices {
                if let song = page.tracks[i].online, song.cover == nil, let url = covers[song.songID] {
                    page.tracks[i].online?.cover = url
                }
            }
            pages["wy"] = page
        }
        .onChange(of: store.settings.quality) { _, _ in resetChecks() }
        .task(id: local) {
            let found = await local.find()
            guard !Task.isCancelled else { return }
            matches = found
            matchedTerm = local.term
        }
        .sheet(isPresented: $showingSettings) {
            SourceSettingsView().environmentObject(store)
        }
        .alert("小熊音乐", isPresented: Binding(
            get: { !showingSettings && store.message != nil },
            set: { if !$0 { store.message = nil } }
        )) {
            Button("好") { store.message = nil }
        } message: {
            Text(store.message ?? "")
        }
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(Color.polarMint)
            TextField("歌曲、歌手或专辑", text: Binding(get: { input }, set: enter))
                .focused($editing)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onSubmit { submit() }
                .frame(minHeight: 50)
            if !input.isEmpty {
                Button {
                    enter("")
                    editing = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.white.opacity(0.5))
                        .frame(width: 38, height: 44)
                }.accessibilityLabel("清空搜索词")
            }
        }
        .padding(.leading, 17)
        .padding(.trailing, 5)
        .background(.white.opacity(0.075), in: RoundedRectangle(cornerRadius: 18))
        .overlay {
            RoundedRectangle(cornerRadius: 18)
                .stroke(editing ? Color.polarMint.opacity(0.55) : .white.opacity(0.1), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .animation(.easeOut(duration: 0.18), value: editing)
    }

    private var sourcePicker: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    chip(.all, title: "全部")
                    chip(.local, title: "本地")
                    ForEach(lines) { line in
                        chip(.line(line.id), title: line.name)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
            }
            .onChange(of: scope) { _, value in
                withAnimation(.easeOut(duration: 0.2)) { reader.scrollTo(value, anchor: .center) }
            }
        }
    }

    private func chip(_ value: SearchScope, title: String) -> some View {
        let selected = scope == value
        return Button { select(value) } label: {
            Text(title).font(.subheadline.weight(selected ? .semibold : .regular))
            .foregroundStyle(selected ? Color.midnight : .white.opacity(0.8))
            .padding(.horizontal, 15)
            .frame(minHeight: 34)
            .background(selected ? Color.polarMint : .white.opacity(0.065), in: Capsule())
            .overlay(alignment: .trailing) {
                if case .line(let id) = value, loading.contains(id) {
                    Circle().fill(selected ? Color.midnight : .polarMint)
                        .frame(width: 4, height: 4).padding(.trailing, 6)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .id(value)
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 16) {
                ZStack {
                    Circle().fill(Color.auroraLilac.opacity(0.12))
                    Circle().stroke(Color.auroraLilac.opacity(0.3)).padding(6)
                    Image(systemName: "waveform")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(LinearGradient(colors: [.polarMint, .auroraLilac],
                                                        startPoint: .leading, endPoint: .trailing))
                }.frame(width: 68, height: 68).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text("今天想听什么？").font(.title3.bold())
                    Text(scope == .local ? "只搜索设备上导入的音乐" : "输入歌名或歌手，试试不同版本")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }.padding(.vertical, 10)
            if scope != .local { sourceHint }
            if scope != .local && !lines.isEmpty {
                quickSearch
            }
            let artists = suggestions
            if !artists.isEmpty {
                Text("来自你的音乐库").font(.headline)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(artists) { track in
                            Button {
                                enter(track.artist)
                                submit()
                            } label: {
                                HStack(spacing: 9) {
                                    ArtworkView(track: track, thumbnail: true)
                                        .frame(width: 38, height: 38).clipShape(Circle())
                                    Text(track.artist).font(.subheadline).lineLimit(1)
                                }
                                .padding(5).padding(.trailing, 10)
                                .background(.white.opacity(0.06), in: Capsule())
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
        }.padding(.top, 8)
    }

    private var quickSearch: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("试试这些曲风").font(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 108), spacing: 9)], spacing: 9) {
                ForEach(["华语民谣", "电子舞曲", "夜跑", "钢琴曲", "松弛爵士", "复古迪斯科"], id: \.self) { keyword in
                    Button {
                        enter(keyword)
                        submit()
                    } label: {
                        Text(keyword)
                            .font(.subheadline.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity, minHeight: 45)
                            .background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 12))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("搜索相关音乐")
                }
            }
        }
    }

    private var suggestions: [Track] {
        var artists = Set<String>()
        var tracks = [Track]()
        let library = store.library
        let collection = library.collection.reversed()
        var candidates = Array(library.history.prefix(16))
        candidates.append(contentsOf: collection.filter(library.isFavorite))
        candidates.append(contentsOf: collection)
        for track in candidates where (scope != .local || track.online == nil) && !library.isDisliked(track) {
            let name = track.artist.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, name != "未知歌手", artists.insert(name).inserted {
                tracks.append(track)
                if tracks.count == 8 { break }
            }
        }
        return tracks
    }

    @ViewBuilder
    private var results: some View {
        let files = matchedTerm == term && (scope == .all || scope == .local) ? matches : []
        let songs = online
        if !files.isEmpty {
            HStack {
                Text("本地音乐").font(.headline)
                Spacer()
                if scope == .all && files.count > 3 {
                    Button("查看全部 \(files.count) 首") { select(.local) }
                        .font(.subheadline).foregroundStyle(Color.polarMint)
                }
            }.frame(minHeight: 42)
            let visible = scope == .all ? Array(files.prefix(3)) : files
            ForEach(visible) { track in row(track, in: files) }
        }
        if scope == .local {
            if files.isEmpty && matchedTerm == term {
                empty("本地没有匹配的音乐", hint: "试试其他歌名、专辑或歌手。")
            }
        } else if term.utf8.count > 512 {
            empty("搜索词太长", hint: "缩短关键词后再试。")
        } else {
            if !lines.isEmpty { searchStatus(count: songs.count) }
            sourceHint
            if !songs.isEmpty, lines.contains(where: { supported.contains($0.id) }) {
                verificationBar(songs)
            }
            let visible = filtering ? songs.filter { playable[$0.online?.key ?? ""] != nil } : songs
            ForEach(visible) { track in row(track, in: visible) }
            if !songs.isEmpty && (!loading.isEmpty || action.stopped) {
                HStack(spacing: 10) {
                    if action.stopped {
                        Button("继续搜索") { submit() }
                    } else {
                        ProgressView().controlSize(.small).tint(.polarMint)
                        Text("正在获取更多结果").foregroundStyle(.secondary)
                    }
                }
                .font(.subheadline)
                .frame(maxWidth: .infinity, minHeight: 54)
            } else if !lines.isEmpty && loading.isEmpty && !action.stopped {
                footer(hasResults: !songs.isEmpty)
            }
        }
    }

    private func verificationBar(_ songs: [Track]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 14) {
                Button {
                    if checking == nil { verify(songs) }
                    else { checking?.cancel(); checking = nil }
                } label: {
                    HStack(spacing: 6) {
                        if checking != nil { ProgressView().controlSize(.small) }
                        else { Image(systemName: "checkmark.circle") }
                        Text(checking != nil ? "停止检测" : checked.isEmpty ? "查找可播" :
                            checked.count >= songs.count ? "重新检测" : "再查一组")
                    }
                }.foregroundStyle(Color.polarMint)
                Spacer()
                if !checked.isEmpty {
                    Button(filtering ? "显示全部" : "仅看已验证 \(playable.count)") { filtering.toggle() }
                        .disabled(!filtering && playable.isEmpty)
                }
            }.font(.subheadline.weight(.medium)).frame(minHeight: 44)
            if !checked.isEmpty {
                Text("已检查 \(checked.count) 个版本，\(playable.count) 个返回音频。可用性会随时间变化。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.bottom, 5)
    }

    private func resetChecks() {
        checking?.cancel()
        checking = nil
        checked.removeAll()
        playable.removeAll()
        filtering = false
    }

    private func verify(_ songs: [Track]) {
        editing = false
        let limited = store.connection.constrained || store.connection.mobile
        var next = PlaybackCheckBatch.next(in: songs, direct: supported, checked: checked, limited: limited)
        if next.isEmpty {
            resetChecks()
            next = PlaybackCheckBatch.next(in: songs, direct: supported, checked: [], limited: limited)
        }
        // Explicit action only. Check a small batch, at most two requests in parallel,
        // and reuse a validated address when the listener taps the result.
        let batch = next
        checking = Task { @MainActor in
            for start in stride(from: 0, to: batch.count, by: 2) {
                if Task.isCancelled { return }
                let first = batch[start]
                let second = batch.indices.contains(start + 1) ? batch[start + 1] : nil
                async let a = check(first, pool: songs)
                async let b = check(second, pool: songs)
                let pair = await (a,b)
                guard !Task.isCancelled else { return }
                recordCheck(first, result: pair.0)
                if let second { recordCheck(second, result: pair.1) }
            }
            if !Task.isCancelled {
                checking = nil
                if !playable.isEmpty { filtering = true }
            }
        }
    }

    private func check(_ track: Track?, pool: [Track]) async -> ResolvedAudio? {
        guard let track else { return nil }
        return await PlaybackResolver.check(store.saved(track) ?? track, pool: pool, config: store.settings,
                                            lx: store.lx, constrained: store.connection.constrained,
                                            offline: store.connection.offline)
    }

    private func recordCheck(_ track: Track, result: ResolvedAudio?) {
        guard let key = track.online?.key else { return }
        checked.insert(key)
        if let result {
            let source = lines.first { $0.id == result.source }?.name ?? result.source
            playable[key] = result.source == track.online?.source ? result.label : source + " · " + result.label
        }
    }

    private func searchStatus(count: Int) -> some View {
        HStack(spacing: 8) {
            Text("在线音乐").font(.headline)
            if count > 0 {
                Text("\(count)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
            Spacer()
            if !loading.isEmpty {
                ProgressView().controlSize(.small).tint(.polarMint)
                Button("停止") {
                    if case .next(let number, _) = action {
                        action = .stop(number)
                    } else {
                        action = .stop(nil)
                    }
                    loading.removeAll()
                }.accessibilityLabel("停止在线搜索")
            } else if action.stopped {
                Button("继续搜索") { submit() }
            }
        }
        .font(.subheadline)
        .frame(minHeight: 44)
        .padding(.top, 6)
    }

    private var sourceHint: some View {
        let ids = request.targets
        let canPlay = ids.filter { supported.contains($0) }
        let text: String
        if lines.isEmpty {
            text = "尚未启用在线音源，点这里选择线路。"
        } else if canPlay.isEmpty && lines.contains(where: { supported.contains($0.id) }) {
            text = "当前线路仅提供搜索。播放时会尝试匹配其他线路的同一录音。"
        } else if canPlay.isEmpty {
            text = "已选线路仅提供搜索。请启用小云源，或在音源设置中添加可播放的线路。"
        } else if canPlay.count < ids.count {
            text = "点「查找可播」可检查音频。跨线路播放时，会核对歌名、歌手和时长。"
        } else {
            text = "搜索结果来自已启用的线路，能否播放取决于音源。"
        }
        return Button(action: settings) {
            HStack(spacing: 9) {
                Image(systemName: "info.circle").foregroundStyle(Color.auroraLilac)
                Text(text).font(.footnote).multilineTextAlignment(.leading)
                    .foregroundStyle(.white.opacity(0.72)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 2)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            .frame(minHeight: 44)
            .background(Color.auroraLilac.opacity(0.075), in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityHint("打开音源设置")
        .padding(.bottom, 9)
    }

    @ViewBuilder
    private func footer(hasResults: Bool) -> some View {
        let failed = lines.filter { request.targets.contains($0.id) && pages[$0.id]?.failed == true }
        if !failed.isEmpty {
            HStack(spacing: 12) {
                Text(failed.map(\.name).joined(separator: "、") + " 暂未返回结果")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("重试") { submit() }.fixedSize()
            }.font(.subheadline).padding(.vertical, 17)
        }
        if !hasResults && failed.isEmpty && request.targets.allSatisfy({ pages[$0] != nil }) {
            empty("没有匹配的在线歌曲", hint: "换个关键词或试试其他线路。")
        }
        if case .line(let id) = scope, let page = pages[id], hasResults, !page.failed {
            if page.canContinue {
                Button {
                    action = .next(page.number + 1, UUID())
                } label: {
                    Label("加载更多", systemImage: "arrow.down")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 50)
                }
            } else {
                Text("已显示全部结果").font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).padding(.vertical, 18)
            }
        } else if scope == .all && hasResults {
            Text("选择上方单条线路可查看更多结果")
                .font(.footnote).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity).padding(.vertical, 18)
        }
    }

    private func empty(_ title: String, hint: String) -> some View {
        VStack(spacing: 9) {
            Image(systemName: "magnifyingglass").font(.title2).foregroundStyle(Color.auroraLilac)
            Text(title).font(.headline)
            Text(hint).font(.subheadline).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity).padding(.vertical, 36)
    }

    private func row(_ track: Track, in collection: [Track]) -> some View {
        let saved = track.online == nil ? track : store.saved(track)
        let favorite = saved.map { store.library.isFavorite($0) } ?? false
        let source = track.online?.source
        return HStack(spacing: 5) {
            Button {
                if source == nil { store.play(track, in: collection) }
                else { store.playOnline(track, in: collection, verifiedKeys: Set(playable.keys)) }
                close()
            } label: {
                HStack(spacing: 12) {
                    SearchCover(track: saved ?? track, remote: store.connection.constrained ? nil : track.online?.cover)
                        .frame(width: 54, height: 54)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(track.title).font(.body.weight(.medium)).lineLimit(1)
                        Text(track.artist.isEmpty ? "未知歌手" : track.artist)
                            .foregroundStyle(.secondary).font(.subheadline).lineLimit(1)
                        if let source {
                            HStack(spacing: 6) {
                                Text(lines.first { $0.id == source }?.name ?? source)
                                    .foregroundStyle(Color.auroraLilac)
                                if let key = track.online?.key, let quality = playable[key] {
                                    Text("已验证 · " + quality).foregroundStyle(Color.polarMint).lineLimit(1)
                                } else if let key = track.online?.key, checked.contains(key) {
                                    Text("未取得音频").foregroundStyle(.secondary)
                                } else if !supported.contains(source) {
                                    Text(lines.contains { supported.contains($0.id) } ? "可匹配其他线路" : "仅搜索")
                                        .foregroundStyle(.secondary).lineLimit(1)
                                }
                            }.font(.caption2.weight(.medium))
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    if track.duration.isFinite && track.duration > 0 {
                        Text(TimeLabel.text(track.duration))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                .frame(minHeight: 72)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("播放这首歌")
            Button {
                store.toggleFavorite(track)
            } label: {
                Image(systemName: favorite ? "heart.fill" : "heart")
                    .foregroundStyle(favorite ? Color.berry : .white.opacity(0.58))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel((favorite ? "取消收藏 " : "收藏 ") + track.title)
        }.padding(.vertical, 4)
    }

    private func enter(_ value: String) {
        let previous = term
        input = value
        guard previous != term else { return }
        resetChecks()
        pages.removeAll()
        loading.removeAll()
        action = .typing
    }

    private func submit() {
        editing = false
        if case .stop(let number?) = action {
            action = .next(number, UUID())
        } else {
            action = .submit(UUID())
        }
    }

    private func select(_ value: SearchScope) {
        guard scope != value else { return }
        resetChecks()
        scope = value
        loading.removeAll()
        action = .submit(UUID())
    }

    private func settings() {
        resetChecks()
        editing = false
        showingSettings = true
    }

    private func close() {
        resetChecks()
        action = .stop(nil)
        editing = false
        dismiss()
    }

    private func run(_ search: SearchRequest) async {
        guard !Task.isCancelled, request == search else { return }
        loading.removeAll()
        guard !search.action.stopped, !search.term.isEmpty, search.term.utf8.count <= 512 else { return }
        var work = [String: Int]()
        for id in search.targets {
            if case .next(let page, _) = search.action, search.scope == .line(id) {
                if pages[id]?.number == page - 1 { work[id] = page }
            } else if let failed = pages[id], failed.failed {
                work[id] = failed.number + 1
            } else if pages[id] == nil {
                work[id] = 1
            }
        }
        guard !work.isEmpty else { return }
        loading = Set(work.keys)
        if search.action == .typing {
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
        }
        await withTaskGroup(of: SearchResponse.self) { group in
            for id in search.targets {
                guard let page = work[id] else { continue }
                group.addTask {
                    let tracks = try? await CatalogSearch.search(search.term, source: id, page: page)
                    return SearchResponse(id: id, page: page, tracks: tracks)
                }
            }
            for await response in group {
                guard !Task.isCancelled, request == search else {
                    group.cancelAll()
                    return
                }
                var page = pages[response.id] ?? SearchPage()
                page.merge(response)
                pages[response.id] = page
                loading.remove(response.id)
            }
        }
    }
}

private enum SearchScope: Hashable, Sendable {
    case all, local, line(String)
}

private enum SearchAction: Equatable, Sendable {
    case typing, submit(UUID), next(Int, UUID), stop(Int?)
    var stopped: Bool {
        if case .stop = self { return true }
        return false
    }
}

private struct LibrarySearch: Equatable, Sendable {
    let term: String
    let tracks: [Track]

    // A large imported library should not block the keyboard or cause the
    // local filter to run again each time another catalog returns results.
    func find() async -> [Track] {
        guard !term.isEmpty else { return [] }
        let words = term.split(whereSeparator: \.isWhitespace).map(String.init)
        var matches = [Track]()
        for track in tracks where track.online == nil {
            if Task.isCancelled { return [] }
            let fields = [track.title, track.artist, track.album]
            if words.allSatisfy({ word in fields.contains { $0.localizedStandardContains(word) } }) {
                matches.append(track)
            }
        }
        return matches
    }
}

private struct SearchLocation: Hashable {
    let term: String
    let scope: SearchScope
}

private struct SearchRequest: Equatable, Sendable {
    let term: String
    let scope: SearchScope
    let enabled: [String]
    let action: SearchAction

    var targets: [String] {
        switch scope {
        case .all: return enabled
        case .local: return []
        case .line(let id): return enabled.contains(id) ? [id] : []
        }
    }
}

private struct SearchResponse: Sendable {
    let id: String
    let page: Int
    let tracks: [Track]?
}

private struct SearchPage {
    var tracks = [Track]()
    var number = 0
    var failed = false
    var canContinue = false

    mutating func merge(_ response: SearchResponse) {
        guard let incoming = response.tracks else {
            failed = true
            return
        }
        var keys = Set(tracks.compactMap { $0.online?.key })
        let additions = incoming.filter { track in
            guard let key = track.online?.key else { return false }
            return keys.insert(key).inserted
        }
        tracks.append(contentsOf: additions)
        number = response.page
        failed = false
        canContinue = number < 1_000 && !additions.isEmpty
    }
}

private struct SearchCover: View {
    let track: Track
    let remote: String?

    var body: some View {
        if let remote, let url = URL(string: remote), url.scheme?.lowercased() == "https" {
            AsyncImage(url: thumbnail(url)) { phase in
                if case .success(let image) = phase {
                    image.resizable().scaledToFill()
                } else {
                    fallback
                }
            }.accessibilityHidden(true)
        } else {
            ArtworkView(track: track, thumbnail: true)
        }
    }

    private func thumbnail(_ url: URL) -> URL {
        guard url.host?.hasSuffix(".music.126.net") == true, url.query == nil else { return url }
        return url.appending(queryItems: [URLQueryItem(name: "param", value: "200y200")])
    }

    private var fallback: some View {
        LinearGradient(colors: [.indigo.opacity(0.68), .auroraLilac.opacity(0.3)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay { Image(systemName: "music.note").foregroundStyle(.white.opacity(0.76)) }
    }
}
