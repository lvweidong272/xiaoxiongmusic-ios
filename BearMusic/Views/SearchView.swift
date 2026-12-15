import SwiftUI

@MainActor
struct SearchView: View {
    @EnvironmentObject private var store: MusicStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var editing: Bool
    @State private var input: String
    @State private var selection = CatalogSelection()
    @State private var entries: [CatalogEntry] = []
    @State private var catalogError: String?
    private var scope: SearchLine { selection.line }
    @State private var action = SearchAction.typing
    @State private var pages = [String: SearchPage]()
    @State private var loading = Set<String>()
    @State private var lxSources = Set<String>()
    private var supported: Set<String> { lxSources.union(["wy"]).union(store.settings.endpointSources) }
    @State private var restricted = Set<String>()
    @State private var checked = Set<String>()
    @State private var playable: [String: String] = [:]
    @State private var filtering = false
    @State private var checking: Task<Void, Never>?
    @State private var appeared = false
    @State private var completions: [MusicSearch.Suggestion] = []
    @State private var approximate = false

    private let initialTerm: String

    init(initial: String = "") {
        initialTerm = initial
        _input = State(initialValue: initial)
    }

    private var term: String { input.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var lines: [SourceLine] {
        let active = store.settings.active
        return active.filter { $0.id == "wy" } + active.filter { $0.id != "wy" }
    }

    private var request: SearchRequest {
        SearchRequest(term: term, scope: scope, category: selection.scope, enabled: lines.map(\.id), action: action)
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
        guard selection.scope == .songs, store.settings.repair, request.targets.contains("wy"), !store.connection.constrained,
              !store.connection.offline else { return [] }
        return (pages["wy"]?.tracks.suffix(20) ?? []).compactMap { $0.online?.songID }
    }

    var body: some View {
        let search = request
        Group {
            VStack(spacing: 0) {
                searchField.padding(.horizontal, MusicStyle.gutter)
                if !term.isEmpty && action != .typing { sourcePicker }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if term.isEmpty {
                            welcome
                        } else if action == .typing {
                            suggestions
                        } else if selection.scope != .songs {
                            catalogResults
                        } else {
                            results
                        }
                    }
                    .padding(.horizontal, MusicStyle.gutter)
                    .padding(.bottom, 40)
                }
                .id(SearchLocation(term: term, scope: scope, category: selection.scope))
                .overlay(alignment: .topTrailing) { sourceMenu }
                .scrollDismissesKeyboard(.interactively)
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("搜索音乐")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: settings) {
                        Image(systemName: "slider.horizontal.3").foregroundStyle(Color.paper)
                    }.accessibilityLabel("音源设置")
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(.paper)
        .onAppear {
            guard !appeared else { return }
            appeared = true
            #if DEBUG && targetEnvironment(simulator)
            // Avoid the simulator's first-run keyboard tutorial in previews.
            if ProcessInfo.processInfo.arguments.contains("-preview") { return }
            #endif
            if term.isEmpty { editing = true }
            // Artist and alternate-version shortcuts already have a query.
            // Record it only if the listener commits it or selects a result.
            else if action == .typing && input == initialTerm { action = .submit(UUID()) }
        }
        .onDisappear { checking?.cancel(); checking = nil }
        .onReceive(store.lx.$manifest) { manifest in
            let sources = Set(manifest.sources.keys)
            if lxSources != sources { resetChecks(); lxSources = sources }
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
        .onChange(of: store.settings.audioEndpoint) { _, _ in resetChecks() }
        .alert("小熊音乐", isPresented: Binding(
            get: { store.path.last == .search(initialTerm) && store.message != nil },
            set: { if !$0 { store.message = nil } }
        )) {
            Button("好") { store.message = nil }
        } message: {
            Text(store.message ?? "")
        }
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(editing ? Color.paper : .white.opacity(0.64))
                .scaleEffect(editing && !reduceMotion ? 1.04 : 1)
            TextField("单曲、歌单、专辑或歌手", text: Binding(get: { input }, set: enter))
                .focused($editing)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onSubmit { submit() }
                .frame(minHeight: 46)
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
        .charcoalCard(radius: 12)
        .buttonStyle(PlayerPressStyle())
        .animation(reduceMotion ? nil : MusicStyle.spring, value: editing)
    }

    private var sourceName: String {
        if case .line(let id) = scope { return lines.first { $0.id == id }?.name ?? "全部" }
        return "全部"
    }

    private var sourcePicker: some View {
        HStack(spacing: 0) {
            ForEach(SearchScope.allCases, id: \.self) { category in
                let active = selection.scope == category
                Button {
                    collapse()
                    guard !active else { return }
                    resetChecks()
                    selection.scope = category
                    entries = []
                    catalogError = nil
                    action = .submit(UUID())
                } label: {
                    Text(category.rawValue)
                        .font(.system(size: 16, weight: active ? .bold : .regular))
                        .foregroundStyle(active ? Color.white : .muted)
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .frame(minWidth: 40, maxWidth: 56, minHeight: 44)
                        .overlay(alignment: .bottom) {
                            Capsule().fill(Color.sodaMint).frame(width: 21, height: 2)
                                .opacity(active ? 1 : 0)
                        }
                        .contentShape(Rectangle())
                }
                .accessibilityAddTraits(active ? .isSelected : [])
            }
            Spacer(minLength: 5)
            Button {
                editing = false
                withAnimation(reduceMotion ? nil : MusicStyle.spring) { selection.expanded.toggle() }
            } label: {
                HStack(spacing: 5) {
                    Text(sourceName).lineLimit(1).minimumScaleFactor(0.82)
                    Image(systemName: "chevron.down").font(.caption2.bold())
                        .rotationEffect(.degrees(selection.expanded && !reduceMotion ? 180 : 0))
                }
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 12).frame(height: 32)
                .background(Color.charcoal, in: Capsule())
                .frame(maxWidth: 104, minHeight: 44, alignment: .trailing)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("音源，\(sourceName)")
            .accessibilityValue(selection.expanded ? "已展开" : "已收起")
        }
        .buttonStyle(PlayerPressStyle(haptic: true))
        .padding(.horizontal, MusicStyle.gutter)
        .padding(.vertical, 6)
        .animation(reduceMotion ? nil : MusicStyle.spring, value: selection.scope)
    }

    @ViewBuilder private var sourceMenu: some View {
        if selection.expanded {
            ZStack(alignment: .topTrailing) {
                Color.clear.contentShape(Rectangle()).onTapGesture { collapse() }
                ScrollView {
                    VStack(spacing: 0) {
                        option(.all, name: "全部")
                        ForEach(lines) { line in
                            MusicStyle.divider
                            option(.line(line.id), name: line.name)
                        }
                    }
                    .padding(.horizontal, 14)
                }
                .frame(width: 154)
                .frame(maxHeight: CGFloat(lines.count + 1) * 45)
                .background(Color.raised, in: RoundedRectangle(cornerRadius: MusicStyle.corner))
                .shadow(color: .black.opacity(0.42), radius: 12, y: 8)
                .padding(.trailing, MusicStyle.gutter)
                .transition(reduceMotion ? .opacity : .scale(scale: 0.64, anchor: .topTrailing).combined(with: .opacity))
            }
            .transition(.opacity)
            .accessibilityAction(.escape) { collapse() }
        }
    }

    private func option(_ value: SearchLine, name: String) -> some View {
        Button { select(value) } label: {
            HStack {
                Text(name).font(MusicStyle.label).lineLimit(1)
                Spacer()
                if scope == value { Image(systemName: "checkmark").font(.footnote.bold()) }
            }
            .frame(height: 44).contentShape(Rectangle())
        }
        .buttonStyle(PlayerPressStyle(haptic: true))
        .accessibilityAddTraits(scope == value ? .isSelected : [])
    }

    private func collapse() {
        withAnimation(reduceMotion ? nil : MusicStyle.spring) { selection.expanded = false }
    }

    @ViewBuilder private var catalogResults: some View {
        if term.utf8.count > 512 {
            empty("搜索词太长", hint: "缩短关键词后再试。")
        } else if request.targets.isEmpty {
            let available = lines.first { selection.scope.supports($0.id) }
            VStack(spacing: 12) {
                Text(available == nil ? "请启用小云源搜索\(selection.scope.rawValue)" :
                        "\(sourceName)暂不支持搜索\(selection.scope.rawValue)")
                    .font(.subheadline).foregroundStyle(Color.muted)
                Button {
                    if let available { select(.line(available.id)) } else { settings() }
                } label: {
                    Text(available.map { "切换到\($0.name)" } ?? "前往音源设置")
                        .font(MusicStyle.label).padding(.horizontal, 18).frame(height: 44)
                        .background(Color.charcoal, in: Capsule())
                }
            }
            .frame(maxWidth: .infinity).padding(.top, 60)
            .buttonStyle(PlayerPressStyle(haptic: true))
        } else if !loading.isEmpty {
            ProgressView().frame(maxWidth: .infinity, minHeight: 120)
        } else if let catalogError {
            VStack(spacing: 10) {
                Text(catalogError).font(.subheadline).foregroundStyle(Color.muted)
                Button("重试", action: submit).frame(minHeight: 44)
            }.frame(maxWidth: .infinity).padding(.top, 54)
        } else if entries.isEmpty {
            empty("没有匹配的\(selection.scope.rawValue)", hint: "换个关键词试试。")
        } else {
            ForEach(entries) { entry in
                Button {
                    store.changeHistory { $0.record(term) }
                    store.path.append(.catalog(entry))
                } label: { RemoteCatalogRow(entry: entry) }
                .buttonStyle(PlayerPressStyle(pressedScale: 0.96))
            }
        }
    }

    private func loadCatalog(_ search: SearchRequest) async {
        guard let source = search.targets.first else { return }
        loading = [source]
        catalogError = nil
        do {
            let results: [CatalogEntry]
            switch search.category {
            case .playlists:
                results = try await CatalogSearch.searchPlaylists(search.term, source: source).map(CatalogEntry.playlist)
            case .albums:
                results = try await CatalogSearch.searchAlbums(search.term, source: source).map(CatalogEntry.album)
            case .artists:
                results = try await CatalogSearch.searchArtists(search.term, source: source).map(CatalogEntry.artist)
            case .songs: return
            }
            guard !Task.isCancelled, request == search else { return }
            entries = results
        } catch {
            guard !Task.isCancelled, request == search else { return }
            catalogError = (error as? CatalogSearch.Failure)?.localizedDescription ?? "暂时无法连接音源，请稍后再试。"
        }
        loading = []
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 25) {
            RecentSearches { keyword in
                enter(keyword)
                submit()
            }
            if lines.isEmpty {
                Button(action: settings) {
                    Label("选择要搜索的音源", systemImage: "slider.horizontal.3").frame(minHeight: 44)
                }
            } else if store.searchHistory.terms.isEmpty {
                quickSearch
            }
        }.padding(.top, 4)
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
                            .background(Color.charcoal, in: Capsule())
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PlayerPressStyle())
                    .accessibilityHint("搜索相关音乐")
                }
            }
        }
    }

    private var suggestions: some View {
        VStack(spacing: 0) {
            Button(action: submit) {
                HStack(spacing: 12) {
                    Image(systemName: "magnifyingglass")
                    Text("搜索「\(term)」").lineLimit(1)
                    Spacer()
                    Image(systemName: "arrow.right")
                }.frame(minHeight: 54).contentShape(Rectangle())
            }.foregroundStyle(Color.paper)
            ForEach(completions) { suggestion in
                Button { enter(suggestion.text); submit() } label: {
                    HStack(spacing: 12) {
                        Image(systemName: suggestion.origin == .history ? "clock" :
                              suggestion.origin == .library ? "music.note" : "magnifyingglass")
                            .frame(width: 18).foregroundStyle(.secondary)
                        Text(suggestion.text).lineLimit(1)
                        Spacer()
                        Text(suggestion.origin == .history ? "最近搜索" : suggestion.origin == .library ? "本机曲库" : "在线")
                            .font(.caption).foregroundStyle(.secondary)
                    }.frame(minHeight: 50).contentShape(Rectangle())
                }
            }
        }.buttonStyle(PlayerPressStyle())
    }

    @ViewBuilder
    private var results: some View {
        let songs = online
        if lines.isEmpty {
            Button(action: settings) {
                Label("音源已关闭，前往选择线路", systemImage: "slider.horizontal.3")
                    .frame(minHeight: 56)
            }
        } else if term.utf8.count > 512 {
            empty("搜索词太长", hint: "缩短关键词后再试。")
        } else {
            if approximate {
                Text("已为你展示相近结果").font(.footnote).foregroundStyle(.secondary).padding(.top, 10)
            }
            if !lines.isEmpty { searchStatus(count: songs.count) }
            if !songs.isEmpty, lines.contains(where: { supported.contains($0.id) }) {
                verificationBar(songs)
            }
            let ready = songs.filter { playable[$0.online?.key ?? ""] != nil }
            let other = songs.filter { playable[$0.online?.key ?? ""] == nil }
            let visible = filtering ? ready : (checking == nil ? ready + other : songs)
            ForEach(visible) { track in row(track, in: visible, matches: songs) }
            if !songs.isEmpty && (!loading.isEmpty || action.stopped) {
                HStack(spacing: 10) {
                    if action.stopped {
                        Button("继续搜索") { submit() }
                    } else {
                        ProgressView().controlSize(.small).tint(.paper)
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
                }.foregroundStyle(Color.paper)
                Spacer()
                if !checked.isEmpty {
                    Button(filtering ? "显示全部" : "仅看已验证 \(playable.count)") { filtering.toggle() }
                        .disabled(!filtering && playable.isEmpty)
                }
            }.font(.subheadline.weight(.medium)).frame(minHeight: 44)
            if !checked.isEmpty {
                Text("已检查 \(checked.count) 个版本 · \(playable.count) 个已验证可播")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.bottom, 5)
    }

    private func resetChecks() {
        checking?.cancel()
        checking = nil
        restricted.removeAll()
        checked.removeAll()
        playable.removeAll()
        filtering = false
    }

    private func verify(_ songs: [Track], automatic: Bool = false) {
        if !automatic { editing = false }
        let limited = store.connection.constrained || store.connection.mobile
        if checked.count >= songs.count { resetChecks() }
        let preferences = store.settings
        checking = Task { @MainActor in
            var info: [String: CloudAudio] = [:]
            if !store.connection.offline, preferences.active.contains(where: { $0.id == "wy" }) {
                let ids = songs.compactMap { $0.online?.source == "wy" ? $0.online?.songID : nil }
                let low = preferences.quality == .standard || (preferences.quality == .auto && store.connection.constrained)
                info = await CloudAudioLookup.shared.batch(ids, standard: low)
                guard !Task.isCancelled else { return }
                if !lxSources.contains("wy") && !preferences.endpointSources.contains("wy") {
                    for (id, status) in info where status == .restricted { restricted.insert("wy:" + id) }
                }
            }
            let batch = PlaybackCheckBatch.suggested(in: songs, offers: info, direct: supported,
                                                      checked: checked, limited: limited)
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
                if !automatic && !playable.isEmpty { filtering = true }
            }
        }
    }

    private func check(_ track: Track?, pool: [Track]) async -> ResolvedAudio? {
        guard let track else { return nil }
        let item = store.saved(track) ?? track
        if let audio = store.downloads.audio(for: item) { return audio }
        return await PlaybackResolver.check(item, pool: pool, config: store.settings,
                                            lx: store.lx, constrained: store.connection.constrained,
                                            offline: store.connection.offline)
    }

    private func recordCheck(_ track: Track, result: ResolvedAudio?) {
        guard let key = track.online?.key else { return }
        checked.insert(key)
        if let result {
            let source = lines.first { $0.id == result.source }?.name ?? result.source
            playable[key] = result.downloaded || result.source == track.online?.source ? result.label : source + " · " + result.label
        }
    }

    private func searchStatus(count: Int) -> some View {
        HStack(spacing: 8) {
            Text("在线音乐").font(.headline)
            if count > 0 {
                Text("\(count)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
            if let blocked = lines.first(where: { request.targets.contains($0.id) && pages[$0.id]?.limited == true }) {
                Text(blocked.name + "搜索限流").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !loading.isEmpty {
                ProgressView().controlSize(.small).tint(.paper)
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

    @ViewBuilder
    private func footer(hasResults: Bool) -> some View {
        let failed = lines.filter { request.targets.contains($0.id) && pages[$0.id]?.failed == true }
        if !failed.isEmpty {
            HStack(spacing: 12) {
                Text(failed.map(\.name).joined(separator: "、") +
                     (failed.contains(where: { pages[$0.id]?.limited == true }) ? " 搜索过于频繁，请稍后再试" : " 暂未返回结果"))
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
            Image(systemName: "magnifyingglass").font(.title2).foregroundStyle(Color.muted)
            Text(title).font(.headline)
            Text(hint).font(.subheadline).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity).padding(.vertical, 36)
    }

    private func sourceBadge(_ source: String, key: String?) -> some View {
        let quality = key.flatMap { playable[$0] }
        return HStack(spacing: 5) {
            Text(lines.first { $0.id == source }?.name ?? source)
                .foregroundStyle(Color.muted)
            if let quality {
                Text("已验证 · " + quality)
                    .foregroundStyle(Color.paper)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.charcoal, in: Capsule())
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.85)))
            } else if let key, restricted.contains(key) {
                Text("此线路受限").foregroundStyle(.secondary)
            } else if let key, checked.contains(key) {
                Text("暂未匹配到可播版本").foregroundStyle(.secondary)
            } else if !supported.contains(source) {
                Text(lines.contains { supported.contains($0.id) } ? "可匹配其他线路" : "仅搜索")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption2.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
        .animation(reduceMotion ? nil : MusicStyle.spring, value: quality)
    }

    private func row(_ track: Track, in collection: [Track], matches: [Track]) -> some View {
        let saved = track.online == nil ? track : store.saved(track)
        let favorite = saved.map { store.library.isFavorite($0) } ?? false
        let source = track.online?.source
        return HStack(spacing: 5) {
            Button {
                store.changeHistory { $0.record(term) }
                store.playOnline(track, in: collection, verifiedKeys: Set(playable.keys), matches: matches)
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
                        if let source { sourceBadge(source, key: track.online?.key) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    if track.duration.isFinite && track.duration > 0 {
                        Text(TimeLabel.text(track.duration))
                            .font(MusicStyle.digits).foregroundStyle(.secondary)
                    }
                }
                .frame(minHeight: 72)
                .contentShape(Rectangle())
            }
            .buttonStyle(PlayerPressStyle(haptic: true, pressedScale: 0.96, medium: true))
            .accessibilityHint("播放这首歌")
            DownloadButton(track: track, matches: matches)
            Button {
                store.toggleFavorite(track)
            } label: {
                Image(systemName: favorite ? "heart.fill" : "heart")
                    .foregroundStyle(favorite ? Color.coral : .white.opacity(0.58))
                    .symbolEffect(.bounce, value: !reduceMotion && favorite)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PlayerPressStyle(haptic: true, medium: true))
            .accessibilityLabel((favorite ? "取消收藏 " : "收藏 ") + track.title)
        }
        .padding(.vertical, 4)
        .rowDivider(inset: 66)
    }

    private func enter(_ value: String) {
        let previous = term
        input = value
        guard previous != term else { return }
        selection.expanded = false
        entries = []
        catalogError = nil
        resetChecks()
        completions = []
        approximate = false
        pages.removeAll()
        loading.removeAll()
        action = .typing
    }

    private func submit() {
        guard !term.isEmpty else { return }
        editing = false
        store.changeHistory { $0.record(term) }
        if case .stop(let number?) = action {
            action = .next(number, UUID())
        } else {
            action = .submit(UUID())
        }
    }

    private func select(_ value: SearchLine) {
        withAnimation(reduceMotion ? nil : MusicStyle.spring) { selection.select(value) }
        resetChecks()
        entries = []
        catalogError = nil
        completions = []
        approximate = false
        pages.removeAll()
        loading.removeAll()
        // Changing the filter while composing a term is not a submission.
        if !term.isEmpty && action != .typing { action = .submit(UUID()) }
    }

    private func settings() {
        collapse()
        resetChecks()
        editing = false
        store.path.append(.sources)
    }

    private func close() {
        resetChecks()
        action = .stop(nil)
        editing = false
        store.path.removeAll()
    }

    private func suggest(_ search: SearchRequest) async {
        guard !search.term.isEmpty, search.term.utf8.count <= 512 else { return }
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        guard request == search, !Task.isCancelled else { return }
        let history = store.searchHistory.terms
        let library = store.library.collection
        let local = await MusicSearch.localSuggestions(search.term, history: history, library: library)
        guard request == search, !Task.isCancelled else { return }
        completions = local
        guard !store.connection.offline, search.enabled.contains("wy"),
              let remote = try? await CatalogSearch.suggestions(search.term),
              request == search, !Task.isCancelled else { return }
        let keys = Set(local.map(\.id))
        let online = MusicSearch.suggestions(search.term, history: [], library: [], remote: remote)
        completions = local + online.filter { !keys.contains($0.id) }
    }

    private func run(_ search: SearchRequest) async {
        guard !Task.isCancelled, request == search else { return }
        loading.removeAll()
        if search.action == .typing {
            await suggest(search)
            return
        }
        guard !search.action.stopped, !search.term.isEmpty,
              search.term.utf8.count <= 512 else { return }
        if search.category != .songs { await loadCatalog(search); return }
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
        guard !work.isEmpty else { verifyFirstPage(search); return }
        loading = Set(work.keys)
        await withTaskGroup(of: SearchResponse.self) { group in
            for id in search.targets {
                guard let page = work[id] else { continue }
                group.addTask {
                    do {
                        let tracks = try await CatalogSearch.search(search.term, source: id, page: page)
                        return SearchResponse(id: id, page: page, tracks: tracks)
                    } catch {
                        return SearchResponse(id: id, page: page, tracks: nil,
                                              limited: await CatalogSearch.isLimited(id))
                    }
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
        if case .submit = search.action, !Task.isCancelled, request == search, online.count < 2,
           let softer = MusicSearch.alternative(search.term),
           let id = search.targets.first(where: { work[$0] == 1 && pages[$0]?.failed == false }) {
            // Exactly one retry, never retry an error or a rate-limited catalog.
            loading.insert(id)
            let similar = try? await CatalogSearch.search(softer, source: id)
            guard request == search, !Task.isCancelled else { return }
            loading.remove(id)
            if let similar, var page = pages[id] {
                let oldCount = page.tracks.count
                page.merge(SearchResponse(id: id, page: 1, tracks: similar))
                if page.tracks.count > oldCount {
                    page.canContinue = false
                    pages[id] = page
                    approximate = true
                }
            }
        }
        verifyFirstPage(search)
    }

    private func verifyFirstPage(_ search: SearchRequest) {
        guard !Task.isCancelled, request == search, !online.isEmpty, !search.action.stopped,
              checking == nil, checked.isEmpty, !store.connection.offline,
              lines.contains(where: { supported.contains($0.id) }) else { return }
        // Allow a small audio check only after a committed query.
        guard search.action != .typing else { return }
        verify(online, automatic: true)
    }
}

private enum SearchAction: Equatable, Sendable {
    case typing, submit(UUID), next(Int, UUID), stop(Int?)
    var stopped: Bool {
        if case .stop = self { return true }
        return false
    }
}

private struct SearchLocation: Hashable {
    let term: String
    let scope: SearchLine
    let category: SearchScope
}

private struct SearchRequest: Equatable, Sendable {
    let term: String
    let scope: SearchLine
    let category: SearchScope
    let enabled: [String]
    let action: SearchAction

    var targets: [String] {
        var selection = CatalogSelection(scope: category)
        selection.select(scope)
        return selection.targets(in: enabled)
    }
}

private struct SearchResponse: Sendable {
    let id: String
    let page: Int
    let tracks: [Track]?
    var limited = false
}

private struct SearchPage {
    var tracks = [Track]()
    var number = 0
    var failed = false
    var limited = false
    var canContinue = false

    mutating func merge(_ response: SearchResponse) {
        limited = response.limited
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

struct SearchCover: View {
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
        Color.charcoal
            .overlay { Image(systemName: "music.note").foregroundStyle(.white.opacity(0.76)) }
    }
}
