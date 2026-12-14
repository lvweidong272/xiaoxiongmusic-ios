import SwiftUI

struct RadioView: View {
    @EnvironmentObject private var store: MusicStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var selection: RadioMode?
    @State private var keyword = ""
    @FocusState private var editingKeyword: Bool

    private var mode: RadioMode { selection ?? store.radioMode ?? .personal }
    private var term: String { keyword.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var favorites: Int { store.library.stats.values.filter(\.isFavorite).count }
    private var canPlay: Bool { mode != .favorites || favorites > 0 }
    private var continuingMood: String? {
        guard mode == store.radioMode, mode == .dj || mode == .discovery,
              let mood = store.radioMood, !mood.isEmpty else { return nil }
        return mood
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 25) {
                    VStack(spacing: 16) {
                        station
                        modes
                    }
                    if let track = store.library.current {
                        current(track)
                    }
                    moodPicker
                    customStation
                    RadioPicks { dismiss() }
                }
                .padding(.horizontal, 18)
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
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(.polarMint)
        .alert("小熊音乐", isPresented: Binding(
            get: { store.message != nil }, set: { if !$0 { store.message = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(store.message ?? "")
        }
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
                dismiss()
            } label: {
                Label(mode == store.radioMode ? "换一组歌" : "开始收听", systemImage: "play.fill")
                    .font(.subheadline.bold()).foregroundStyle(Color.midnight)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 46)
                    .background(mode.tint, in: Capsule())
            }
            .buttonStyle(.plain)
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
                        .offset(x: 47)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 26, style: .continuous).stroke(.white.opacity(0.10))
        }
    }

    private var description: String {
        switch mode {
        case .personal:
            return "根据你的喜欢、完整收听和切歌记录选曲。"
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
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) { selection = choice }
                } label: {
                    VStack(spacing: 8) {
                        Image(systemName: choice.symbol)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(selected ? choice.tint : Color.white.opacity(0.63))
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
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityHint("切换电台模式")
            }
        }
    }

    private func current(_ track: Track) -> some View {
        let liked = store.library.isFavorite(track)
        let muted = store.library.isDisliked(track)
        let source = [store.radioMode?.title, store.radioMood].compactMap { $0 }.joined(separator: " · ")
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
                    .contentTransition(.symbolEffect(.replace))
            }
            .accessibilityLabel(liked ? "取消喜欢" : "喜欢这首歌")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var moodPicker: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("DJ 选曲").font(.title3.bold())
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 134), spacing: 10)], spacing: 10) {
                ForEach(RadioMood.allCases, id: \.self) { mood in
                    let active = store.radioMode == .dj && store.radioMood == mood.rawValue
                    Button {
                        store.startRadio(.dj, mood: mood.rawValue)
                        dismiss()
                    } label: {
                        HStack(spacing: 9) {
                            Image(systemName: mood.symbol)
                                .foregroundStyle(mood.tint).font(.title3.weight(.medium))
                            Text(mood.rawValue)
                                .font(.subheadline.bold()).lineLimit(1).minimumScaleFactor(0.8)
                            Spacer(minLength: 1)
                            Image(systemName: active ? "waveform" : "play.fill")
                                .font(.caption2.weight(.semibold)).foregroundStyle(mood.tint)
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 60)
                        .background(
                            LinearGradient(colors: [mood.tint.opacity(0.22), mood.tint.opacity(0.06)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing),
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("播放 DJ 电台，\(mood.rawValue)")
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            Text("结合曲风和你的听歌偏好排歌，保留原曲节奏。")
                .font(.footnote).foregroundStyle(.secondary)
        }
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
            .buttonStyle(.plain)
            .padding(.leading, 14)
            .padding(.trailing, 5)
            .padding(.vertical, 5)
            .background(.white.opacity(0.075), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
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
        dismiss()
    }
}

private struct RadioPicks: View {
    @EnvironmentObject private var store: MusicStore
    let close: () -> Void

    var body: some View {
        let library = store.library
        let ranked = RecommendationEngine.rank(library.collection, stats: library.stats, excluding: library.current?.id)
            .filter { !store.connection.offline || $0.track.online == nil || store.cachedIDs.contains($0.id) }
        let picks = Array(ranked.prefix(6))
        if !picks.isEmpty {
            VStack(alignment: .leading, spacing: 13) {
                Text("从曲库为你选").font(.title3.bold())
                ForEach(picks) { item in
                    Button {
                        store.play(item.track, in: picks.map(\.track))
                        close()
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
                    .buttonStyle(.plain)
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
    case jazz = "松弛爵士"

    var symbol: String {
        switch self {
        case .dance: return "waveform"
        case .disco: return "opticaldisc"
        case .run: return "figure.run"
        case .jazz: return "moon.stars.fill"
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
