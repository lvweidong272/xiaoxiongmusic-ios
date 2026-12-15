import SwiftUI

struct RadioView: View {
    @EnvironmentObject private var store: MusicStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var selection: RadioMode?
    @State private var keyword = ""
    @State private var editingTaste = false
    @FocusState private var editingKeyword: Bool

    private var mode: RadioMode { selection ?? store.radioMode ?? .personal }
    private var term: String { keyword.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var favorites: Int { store.library.stats.values.filter(\.isFavorite).count }
    private var taste: RadioTaste { store.settings.radioTaste ?? RadioTaste() }
    private var canPlay: Bool { mode != .favorites || favorites > 0 }
    private var continuingMood: String? {
        guard mode == store.radioMode, mode == .dj || mode == .discovery,
              let mood = store.radioMood, !mood.isEmpty else { return nil }
        return mood
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 25) {
                VStack(spacing: 16) {
                    station
                    modes
                }
                tasteSummary
                if let track = store.library.current {
                    current(track)
                }
                moodPicker
                customStation
                RadioPicks()
            }
            .padding(.horizontal, MusicStyle.gutter)
            .padding(.vertical, 14)
        }
        .scrollDismissesKeyboard(.interactively)
        .background {
            ZStack(alignment: .top) {
                Color.midnight
                LinearGradient(colors: [mode.tint.opacity(0.13), .clear],
                               startPoint: .topLeading, endPoint: .bottom)
                    .frame(height: 420)
            }
            .ignoresSafeArea()
        }
        .navigationTitle("发现")
        .navigationBarTitleDisplayMode(.inline)
        .preferredColorScheme(.dark)
        .tint(.polarMint)
        .navigationDestination(isPresented: $editingTaste) {
            RadioTasteEditor(initial: taste) { value in
                var settings = store.settings
                settings.radioTaste = value
                store.configure(settings)
            }
        }
        .alert("小熊音乐", isPresented: Binding(
            get: { !editingTaste && store.message != nil }, set: { if !$0 { store.message = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(store.message ?? "")
        }
    }

    private var tasteSummary: some View {
        let styles = taste.choices
        let fresh = Int((taste.ratio * 100).rounded())
        return Button {
            editingKeyword = false
            editingTaste = true
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "slider.horizontal.3")
                    .font(.title3.weight(.medium))
                    .foregroundStyle(Color.polarMint)
                    .frame(width: 42, height: 42)
                    .background(Color.polarMint.opacity(0.09), in: Circle())
                VStack(alignment: .leading, spacing: 6) {
                    Text(styles.isEmpty ? "挑几种喜欢的曲风" : styles.joined(separator: " · "))
                        .font(.subheadline.bold()).lineLimit(1)
                    Text("熟悉 \(100 - fresh)%   ·   新鲜 \(fresh)%")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Text("调口味").font(.caption.bold()).foregroundStyle(Color.polarMint)
                Image(systemName: "chevron.right").font(.caption2.bold()).foregroundStyle(.secondary)
            }
            .padding(14)
            .glassCard(.polarMint)
            .overlay(alignment: .bottomLeading) {
                GeometryReader { geo in
                    Capsule().fill(Color.polarMint.opacity(0.7))
                        .frame(width: geo.size.width * CGFloat(taste.ratio))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .background(Color.berry.opacity(0.6), in: Capsule())
                }
                .frame(height: 3)
                .padding(.horizontal, 18)
                .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PlayerPressStyle(haptic: true))
        .accessibilityHint("选择喜欢的曲风，调整熟悉歌曲和新歌的比例")
    }

    private var station: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(continuingMood ?? "小熊电台", systemImage: "dot.radiowaves.left.and.right")
                .font(.caption.bold()).foregroundStyle(mode.tint)
                .lineLimit(1)
            Text(mode.title)
                .font(.system(.largeTitle, design: .rounded, weight: .bold))
                .lineLimit(1).minimumScaleFactor(0.7)
                .contentTransition(.opacity)
            Text(description)
                .font(.subheadline).foregroundStyle(.white.opacity(0.78))
                .fixedSize(horizontal: false, vertical: true)
            Button {
                if let continuingMood { store.startRadio(mode, mood: continuingMood) }
                else { store.startRadio(mode) }
                store.path.removeAll()
            } label: {
                Label(mode == store.radioMode ? "换一组歌" : "开始收听", systemImage: "play.fill")
                    .font(.subheadline.bold()).foregroundStyle(Color.midnight)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 46)
                    .background(mode.tint, in: Capsule())
            }
            .buttonStyle(PlayerPressStyle(haptic: true))
            .disabled(!canPlay)
            .opacity(canPlay ? 1 : 0.45)
            .padding(.top, 4)
        }
        .padding(.trailing, textSize.isAccessibilitySize ? 0 : 107)
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            ZStack(alignment: .trailing) {
                LinearGradient(colors: [mode.tint.opacity(0.22), .indigo.opacity(0.26), mode.tint.opacity(0.27)],
                               startPoint: .bottomLeading, endPoint: .topTrailing)
                if !textSize.isAccessibilitySize {
                    RadioDisc(track: store.library.current, tint: mode.tint)
                        .frame(width: 174, height: 174)
                        .rotationEffect(.degrees(reduceMotion ? 0 : discAngle))
                        .offset(x: 47)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 26, style: .continuous).strokeBorder(MusicStyle.rim)
        }
    }

    private var discAngle: Double {
        switch mode {
        case .personal: return -8
        case .discovery: return 12
        case .favorites: return -16
        case .dj: return 18
        }
    }

    private var description: String {
        switch mode {
        case .personal:
            if let style = taste.choices.first {
                return "优先找\(style)的歌，再参考你喜欢、听完和跳过的曲目。"
            }
            return "选几种曲风，也可以直接听。喜欢和跳过都会影响下一组。"
        case .discovery:
            return "从熟悉的歌手和曲风出发，优先听没播过的歌。"
        case .favorites:
            return favorites == 0 ? "点亮歌曲旁的爱心，就能从这里开始播放。" : "从你喜欢的 \(favorites) 首歌里，重新排一组。"
        case .dj:
            return "优先动感曲目，按歌手与相近曲风安排播放顺序。"
        }
    }

    private var modes: some View {
        let columns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: 8),
                            count: textSize.isAccessibilitySize ? 2 : 4)
        return LazyVGrid(columns: columns, spacing: 10) {
            ForEach(RadioMode.allCases) { choice in
                let selected = choice == mode
                Button {
                    editingKeyword = false
                    withAnimation(reduceMotion ? nil : MusicStyle.spring) { selection = choice }
                } label: {
                    VStack(spacing: 8) {
                        Image(systemName: choice.symbol)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(selected ? choice.tint : Color.white.opacity(0.63))
                            .scaleEffect(selected && !reduceMotion ? 1.12 : 1)
                            .shadow(color: choice.tint.opacity(selected ? 0.52 : 0), radius: 9)
                            .frame(height: 25)
                        Text(choice.title).font(.caption.weight(.medium))
                            .foregroundStyle(selected ? Color.white : .white.opacity(0.7))
                            .lineLimit(1).minimumScaleFactor(0.75)
                    }
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity)
                    .background(selected ? choice.tint.opacity(0.12) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 15))
                    .overlay {
                        RoundedRectangle(cornerRadius: 15)
                            .stroke(selected ? choice.tint.opacity(0.54) : .white.opacity(0.09))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PlayerPressStyle(haptic: true))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityHint("切换电台模式")
            }
        }
    }

    private func current(_ track: Track) -> some View {
        let liked = store.library.isFavorite(track)
        let muted = store.library.isDisliked(track)
        let source = [store.radioMode?.title, store.radioMood].compactMap { $0 }.joined(separator: " · ")
        let reason = store.radioMode == nil ? nil : store.library.radioReason(for: track, taste: taste,
                                                                              mode: store.radioMode)
        return HStack(spacing: 8) {
            ArtworkView(track: track, thumbnail: true)
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .padding(.trailing, 4)
            VStack(alignment: .leading, spacing: 4) {
                Text(source.isEmpty ? "当前歌曲" : source)
                    .font(.caption).foregroundStyle(Color.polarMint)
                Text(track.title).font(.subheadline.weight(.semibold))
                Text(muted ? "已移出推荐" : track.artist)
                    .font(.caption).foregroundStyle(.secondary)
                if !muted, let reason {
                    Text(reason).font(.caption2).foregroundStyle(Color.auroraLilac).lineLimit(2)
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { store.toggleDislike(track) } label: {
                Image(systemName: muted ? "hand.thumbsdown.fill" : "hand.thumbsdown")
                    .foregroundStyle(muted ? Color.auroraLilac : .white.opacity(0.65))
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel(muted ? "恢复推荐" : "不再推荐这首歌")
            Button { store.toggleFavorite(track) } label: {
                Image(systemName: liked ? "heart.fill" : "heart")
                    .foregroundStyle(liked ? Color.berry : .white.opacity(0.75))
                    .frame(width: 44, height: 44)
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
            }
            .accessibilityLabel(liked ? "取消喜欢" : "喜欢这首歌")
        }
        .buttonStyle(PlayerPressStyle(haptic: true))
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .glassCard(mode.tint, radius: 16)
    }

    private var moodPicker: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("DJ 选曲").font(.title3.bold())
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 134), spacing: 10)], spacing: 10) {
                ForEach(RadioMood.allCases, id: \.self) { mood in
                    let active = store.radioMode == .dj && store.radioMood == mood.rawValue
                    Button {
                        store.startRadio(.dj, mood: mood.rawValue)
                        store.path.removeAll()
                    } label: {
                        moodCard(mood, active: active)
                    }
                    .buttonStyle(PlayerPressStyle(haptic: true))
                    .accessibilityLabel("播放 DJ 电台，\(mood.rawValue)")
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            Text("结合曲风和你的听歌偏好排歌，保留原曲节奏。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func moodCard(_ mood: RadioMood, active: Bool) -> some View {
        HStack(spacing: 9) {
            Image(systemName: mood.symbol)
                .foregroundStyle(mood.tint).font(.title3.weight(.semibold))
                .shadow(color: mood.tint.opacity(0.55), radius: 9)
                .scaleEffect(active && !reduceMotion ? 1.14 : 1)
            Text(mood.rawValue)
                .font(MusicStyle.label).lineLimit(1).minimumScaleFactor(0.8)
            Spacer(minLength: 1)
            Image(systemName: active ? "waveform" : "play.fill")
                .font(.caption2.weight(.semibold)).foregroundStyle(mood.tint)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 63)
        .background {
            RadialGradient(colors: [mood.tint.opacity(active ? 0.48 : 0.23), .clear],
                           center: .leading, startRadius: 0, endRadius: 120)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .glassCard(mood.tint, radius: 16)
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(mood.tint.opacity(active ? 0.65 : 0))
        }
        .animation(reduceMotion ? nil : MusicStyle.spring, value: active)
    }

    private var customStation: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("想听点什么？").font(.title3.bold())
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("输入曲风、歌手或场景", text: $keyword)
                    .focused($editingKeyword)
                    .submitLabel(.go)
                    .onSubmit { startKeyword() }
                if !keyword.isEmpty {
                    Button { keyword = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary).frame(minWidth: 30, minHeight: 44)
                    }
                    .accessibilityLabel("清空关键词")
                }
                Button(action: startKeyword) {
                    Image(systemName: "arrow.right.circle.fill")
                        .font(.title).frame(width: 44, height: 44)
                        .foregroundStyle(term.isEmpty ? Color.white.opacity(0.25) : .polarMint)
                }
                .disabled(term.isEmpty)
                .accessibilityLabel("按关键词探索新歌")
            }
            .buttonStyle(PlayerPressStyle(haptic: true))
            .padding(.leading, 14)
            .padding(.trailing, 5)
            .padding(.vertical, 5)
            .glassCard(mode.tint, radius: 16)
        }
    }

    private func startKeyword() {
        guard !term.isEmpty else { return }
        guard term.utf8.count <= 512 else {
            store.message = "关键词太长，请缩短后再试。"
            return
        }
        editingKeyword = false
        store.startRadio(.discovery, mood: term)
        store.path.removeAll()
    }
}

private struct RadioTasteEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draft: RadioTaste
    let save: (RadioTaste) -> Void

    init(initial: RadioTaste, save: @escaping (RadioTaste) -> Void) {
        _draft = State(initialValue: initial)
        self.save = save
    }

    private var fresh: Int { Int((draft.ratio * 100).rounded()) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 7) {
                    Text("你爱听哪几种？").font(.title2.bold())
                    Text("可以多选，也可以留空，让听歌记录慢慢决定。")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 94), spacing: 9)], spacing: 10) {
                    ForEach(RadioTaste.options, id: \.self) { genre in
                        styleButton(genre)
                    }
                }
                VStack(alignment: .leading, spacing: 13) {
                    Text("私人电台选曲比例").font(.headline)
                    HStack {
                        Label("熟悉 \(100 - fresh)%", systemImage: "heart.fill")
                            .foregroundStyle(Color.berry)
                        Spacer()
                        Label("新鲜 \(fresh)%", systemImage: "sparkles")
                            .foregroundStyle(Color.polarMint)
                    }
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    Slider(value: Binding(get: { draft.ratio }, set: { draft.freshness = $0 }),
                           in: 0...1, step: 0.1)
                        .tint(.berry)
                        .accessibilityLabel("未听过的歌曲比例")
                        .accessibilityValue("\(fresh)%")
                    HStack(spacing: 5) {
                        ForEach(0..<10, id: \.self) { index in
                            Capsule().fill(index < (100 - fresh) / 10 ? Color.berry : .polarMint)
                                .frame(height: 7)
                        }
                    }
                    .accessibilityHidden(true)
                    Text("熟悉的歌包括你喜欢或听过的歌曲。新鲜的歌是你还没在这里听过的。候选不足时会用另一类补齐。")
                        .font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
                .glassCard(.berry)
                .sensoryFeedback(.selection, trigger: fresh)
                Button("恢复默认口味") {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        draft = RadioTaste()
                    }
                }
                .font(.subheadline.weight(.medium)).frame(minHeight: 44)
                .disabled(draft == RadioTaste())
                Text("设置保存在本机，下次选曲生效。联网选曲时会用曲风或歌手名搜索。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(20)
        }
        .background(Color.midnight.ignoresSafeArea())
        .navigationTitle("我的口味")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    save(draft)
                    dismiss()
                }
            }
        }
        .tint(.polarMint)
    }

    private func styleButton(_ genre: String) -> some View {
        let selected = draft.genres.contains(genre)
        return Button {
            withAnimation(reduceMotion ? nil : .spring(duration: 0.24, bounce: 0.20)) {
                if selected { draft.genres.removeAll { $0 == genre } }
                else { draft.genres.append(genre) }
            }
        } label: {
            HStack(spacing: 4) {
                if selected { Image(systemName: "checkmark").font(.caption.bold()) }
                Text(genre).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.78)
            }
            .foregroundStyle(selected ? Color.midnight : .white)
            .frame(maxWidth: .infinity, minHeight: 46)
            .background {
                let tint: Color = selected ? .polarMint : .auroraLilac
                Capsule().fill(LinearGradient(colors: [tint.opacity(selected ? 1 : 0.21),
                                                       tint.opacity(selected ? 0.8 : 0.05)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing))
            }
            .overlay { Capsule().strokeBorder(MusicStyle.rim) }
            .scaleEffect(!reduceMotion && selected ? 1.025 : 1)
            .contentShape(Capsule())
        }
        .buttonStyle(PlayerPressStyle(haptic: true))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct RadioPicks: View {
    @EnvironmentObject private var store: MusicStore
    @EnvironmentObject private var downloads: DownloadStore

    var body: some View {
        let library = store.library
        let ranked = RecommendationEngine.rank(library.collection, stats: library.stats,
                                               excluding: library.current?.id,
                                               taste: store.settings.radioTaste ?? RadioTaste())
            .filter { !store.connection.offline || $0.track.online == nil ||
                downloads.trackIDs.contains($0.id) || store.cachedIDs.contains($0.id) }
        let picks = Array(ranked.prefix(6))
        if !picks.isEmpty {
            VStack(alignment: .leading, spacing: 13) {
                Text("从曲库为你选").font(.title3.bold())
                ForEach(picks) { item in
                    Button {
                        store.play(item.track, in: picks.map(\.track))
                        store.path.removeAll()
                    } label: {
                        HStack(spacing: 12) {
                            ArtworkView(track: item.track, thumbnail: true)
                                .frame(width: 50, height: 50)
                                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.track.title).font(.body.weight(.medium))
                                Text(item.track.artist).font(.caption).foregroundStyle(.secondary)
                            }
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Text(item.reason).font(.caption2)
                                .foregroundStyle(Color.auroraLilac)
                                .lineLimit(2).multilineTextAlignment(.trailing)
                                .frame(maxWidth: 84, alignment: .trailing)
                            Image(systemName: "play.fill").font(.caption)
                                .foregroundStyle(.white.opacity(0.45))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PlayerPressStyle(haptic: true))
                }
            }
        }
    }
}

private struct RadioDisc: View {
    let track: Track?
    let tint: Color

    var body: some View {
        ZStack {
            Circle().fill(
                AngularGradient(colors: [.black, .midnight, .indigo.opacity(0.6), .black,
                                         .midnight, tint.opacity(0.38), .black],
                                center: .center)
            )
            ForEach(0..<9, id: \.self) { ring in
                Circle()
                    .stroke(.white.opacity(ring.isMultiple(of: 3) ? 0.17 : 0.075), lineWidth: 0.7)
                    .padding(CGFloat(4 + ring * 4))
            }
            Group {
                if let track {
                    ArtworkView(track: track, thumbnail: true)
                } else {
                    LinearGradient(colors: [tint, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing)
                        .overlay { Image(systemName: "music.note").font(.title2.bold()) }
                }
            }
            .clipShape(Circle())
            .padding(46)
            Circle().fill(Color.midnight).frame(width: 12, height: 12)
        }
        .shadow(color: .black.opacity(0.4), radius: 14, y: 9)
        .accessibilityHidden(true)
    }
}

private enum RadioMood: String, CaseIterable {
    case dance = "电子舞曲"
    case disco = "复古迪斯科"
    case run = "夜跑"
    case jazz = "律动爵士"

    var symbol: String {
        switch self {
        case .dance: return "waveform"
        case .disco: return "opticaldisc"
        case .run: return "figure.run"
        case .jazz: return "music.quarternote.3"
        }
    }

    var tint: Color {
        switch self {
        case .dance: return .auroraLilac
        case .disco: return .berry
        case .run: return .polarMint
        case .jazz: return .orange
        }
    }
}

private extension RadioMode {
    var symbol: String {
        switch self {
        case .personal: return "dot.radiowaves.left.and.right"
        case .discovery: return "sparkles"
        case .favorites: return "heart.fill"
        case .dj: return "hifispeaker.2.fill"
        }
    }

    var tint: Color {
        switch self {
        case .personal: return .polarMint
        case .discovery: return .auroraLilac
        case .favorites: return .berry
        case .dj: return .orange
        }
    }
}
