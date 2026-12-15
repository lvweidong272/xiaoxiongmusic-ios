import SwiftUI

struct RadioView: View {
    @EnvironmentObject private var store: MusicStore
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var stationPressed = false
    @State private var keyword = ""
    @State private var editingTaste = false
    @FocusState private var editingKeyword: Bool

    private var term: String { keyword.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var taste: RadioTaste { store.settings.radioTaste ?? RadioTaste() }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                searchButton
                station
                moodPicker
                RadioPicks()
                customStation
            }
            .padding(.horizontal, MusicStyle.gutter)
            .padding(.vertical, 12)
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollBounceBehavior(.always, axes: .vertical)
        .refreshable { await openSearch() }
        .background(Color.black.ignoresSafeArea())
        .navigationTitle("发现")
        .navigationBarTitleDisplayMode(.large)
        .sheet(isPresented: $editingTaste) {
            NavigationStack {
                RadioTasteEditor(initial: taste) { value in
                    var settings = store.settings
                    settings.radioTaste = value
                    store.configure(settings)
                }
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
            .presentationBackground(.black)
        }
        .alert("小熊音乐", isPresented: Binding(
            get: { !editingTaste && store.message != nil }, set: { if !$0 { store.message = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(store.message ?? "")
        }
    }

    @MainActor private func openSearch() {
        guard store.path.last == .radio, !editingTaste else { return }
        editingKeyword = false
        store.path.append(.search(""))
    }

    private var searchButton: some View {
        Button(action: openSearch) {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass")
                Text("搜索歌曲、歌手、专辑").font(.subheadline)
            }
            .foregroundStyle(Color.muted)
            .padding(.horizontal, 13)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .charcoalCard(radius: 12)
        }
        .buttonStyle(PlayerPressStyle(pressedScale: 0.99))
    }

    private var station: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("私人电台").font(.title2.bold()).foregroundStyle(.white)
            Spacer(minLength: 30)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { stationButtons }
                VStack(alignment: .leading, spacing: 4) { stationButtons }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, minHeight: 156, alignment: .leading)
        .background {
            GeometryReader { geo in
                if !textSize.isAccessibilitySize {
                    let size = min(130, geo.size.width * 0.37, max(72, geo.size.width - 210))
                    RadioDisc()
                        .frame(width: size, height: size)
                        .position(x: geo.size.width - size / 2 - 16, y: geo.size.height / 2)
                }
            }
        }
        .charcoalCard(radius: 16)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .scaleEffect(PlayerMotion.scale(pressed: stationPressed, reduced: reduceMotion, target: 0.96))
        .animation(reduceMotion ? nil : MusicStyle.spring, value: stationPressed)
        .simultaneousGesture(DragGesture(minimumDistance: 0).updating($stationPressed) { value, pressed, _ in
            pressed = abs(value.translation.height) < 8 && abs(value.translation.width) < 8
        })
    }

    @ViewBuilder private var stationButtons: some View {
        Button { play(.personal) } label: {
            HStack(spacing: 6) {
                Image(systemName: "play.fill").font(.caption)
                Text("开始收听").font(MusicStyle.label)
            }
            .foregroundStyle(.black)
            .padding(.horizontal, 15).frame(minHeight: 36)
            .background(Color.sodaMint, in: Capsule())
            .frame(minHeight: 44)
        }
        .buttonStyle(PlayerPressStyle(haptic: true, medium: true))
        .fixedSize(horizontal: true, vertical: false)
        Button {
            editingKeyword = false
            editingTaste = true
        } label: {
            Text("调口味").font(.subheadline.weight(.medium))
                .foregroundStyle(Color.paper)
                .frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(PlayerPressStyle())
        .fixedSize(horizontal: true, vertical: false)
    }

    private func play(_ mode: RadioMode, mood: String? = nil) {
        editingKeyword = false
        if mode == .favorites && !store.library.stats.values.contains(where: \.isFavorite) {
            store.message = "还没有喜欢的歌，点亮歌曲旁的爱心后再来听吧。"
            return
        }
        store.startRadio(mode, mood: mood)
        store.path.removeAll()
    }

    private var moodPicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("心情与电台").font(.title3.bold())
                Spacer()
                Menu {
                    if let mode = store.radioMode {
                        Button("换一组 · \(store.radioMood ?? mode.title)") {
                            play(mode, mood: store.radioMood)
                        }
                    }
                    ForEach(RadioMode.allCases) { mode in
                        Button(mode.title) { play(mode) }
                    }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 44)
                        .foregroundStyle(Color.muted)
                }
                .accessibilityLabel("更多电台")
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(RadioMood.allCases, id: \.self) { mood in
                        Button {
                            play(mood.mode, mood: mood.mode == .dj ? mood.rawValue : nil)
                        } label: {
                            MoodCover(mood: mood)
                        }
                        .buttonStyle(PlayerPressStyle(haptic: true, medium: true))
                        .accessibilityLabel("播放\(mood.rawValue)")
                    }
                }
            }
            .scrollClipDisabled()
        }
    }

    private var customStation: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("关键词电台").font(.title3.bold())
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
                        .foregroundStyle(term.isEmpty ? Color.white.opacity(0.25) : .paper)
                }
                .disabled(term.isEmpty)
                .accessibilityLabel("按关键词探索新歌")
            }
            .buttonStyle(PlayerPressStyle(haptic: true))
            .padding(.leading, 14)
            .padding(.trailing, 5)
            .padding(.vertical, 5)
            .charcoalCard()
        }
    }

    private func startKeyword() {
        guard !term.isEmpty else { return }
        guard term.utf8.count <= 512 else {
            store.message = "关键词太长，请缩短后再试。"
            return
        }
        play(.discovery, mood: term)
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
                            .foregroundStyle(Color.paper)
                        Spacer()
                        Label("新鲜 \(fresh)%", systemImage: "music.note")
                            .foregroundStyle(Color.paper)
                    }
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    Slider(value: Binding(get: { draft.ratio }, set: { draft.freshness = $0 }),
                           in: 0...1, step: 0.1)
                        .tint(.paper)
                        .accessibilityLabel("未听过的歌曲比例")
                        .accessibilityValue("\(fresh)%")
                    Text("熟悉的歌包括你喜欢或听过的歌曲。新鲜的歌是你还没在这里听过的。候选不足时会用另一类补齐。")
                        .font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
                .charcoalCard()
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
        .background(Color.black.ignoresSafeArea())
        .navigationTitle("我的口味")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
            ToolbarItem(placement: .bottomBar) {
                Button("保存") {
                    save(draft)
                    dismiss()
                }
            }
        }
        .tint(.paper)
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
            .foregroundStyle(selected ? Color.black : .white)
            .frame(maxWidth: .infinity, minHeight: 46)
            .background {
                Capsule().fill(selected ? Color.paper : Color.charcoal)
            }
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
        let collection = library.collection
        let ranked = RecommendationEngine.rank(collection, stats: library.stats,
                                               excluding: collection.count > 1 ? library.current?.id : nil,
                                               taste: store.settings.radioTaste ?? RadioTaste())
            .filter { !store.connection.offline || $0.track.online == nil ||
                downloads.trackIDs.contains($0.id) || store.cachedIDs.contains($0.id) }
        let picks = Array(ranked.prefix(6))
        VStack(alignment: .leading, spacing: 0) {
            Text("为你推荐").font(.title3.bold()).padding(.bottom, 9)
            ForEach(picks) { item in
                song(item.track, reason: item.reason) {
                    store.play(item.track, in: picks.map(\.track))
                    store.path.removeAll()
                }
            }
            if picks.isEmpty {
                Button("搜索音乐") { store.path.append(.search("")) }
                    .frame(minHeight: 44)
            }
            if let current = library.current, !picks.contains(where: { $0.id == current.id }) {
                let source = [store.radioMode?.title, store.radioMood].compactMap { $0 }.joined(separator: " · ")
                Text(source.isEmpty ? "当前播放" : source)
                    .font(.subheadline).foregroundStyle(Color.muted).padding(.top, 18)
                song(current, reason: library.radioReason(for: current,
                    taste: store.settings.radioTaste ?? RadioTaste(), mode: store.radioMode)) {
                    store.path.removeAll()
                }
            }
        }
    }

    private func song(_ track: Track, reason: String?, play: @escaping () -> Void) -> some View {
        let liked = store.library.isFavorite(track)
        let muted = store.library.isDisliked(track)
        return HStack(spacing: 8) {
            Button(action: play) {
                HStack(spacing: 12) {
                    ArtworkView(track: track, thumbnail: true)
                        .id(store.artworkRevision)
                        .frame(width: 48, height: 48)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(track.title).font(.body.weight(.medium)).foregroundStyle(.white)
                        Text(track.artist.isEmpty ? "未知歌手" : track.artist)
                            .font(.subheadline).foregroundStyle(Color.muted)
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PlayerPressStyle(haptic: true, pressedScale: 0.98))
            Menu {
                if !muted, let reason { Text(reason) }
                Button(liked ? "取消喜欢" : "喜欢", systemImage: liked ? "heart.fill" : "heart") {
                    store.toggleFavorite(track)
                }
                Button(muted ? "恢复推荐" : "少推荐这首", systemImage: "hand.thumbsdown") {
                    store.toggleDislike(track)
                }
                Button("歌曲资料", systemImage: "info.circle") { store.path.append(.songInfo(track.id)) }
            } label: {
                Image(systemName: "ellipsis").foregroundStyle(Color.muted)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("《\(track.title)》的操作")
        }
        .padding(.vertical, 8)
        .rowDivider(inset: 60)
    }
}

private struct RadioDisc: View {
    var body: some View {
        GeometryReader { geo in
            let side = geo.size.width
            let vinyl = Color(white: 0.035)
            let sheen = Color(white: 0.24)
            ZStack {
                Circle()
                    .fill(AngularGradient(colors: [vinyl, vinyl, sheen, vinyl, .black, vinyl, sheen,
                                                    vinyl, .black, vinyl], center: .center))
                    .rotationEffect(.degrees(-4))
                Canvas { context, size in
                    let bounds = CGRect(origin: .zero, size: size)
                    for i in 1...28 {
                        let inset = CGFloat(i) * size.width / 96
                        let groove = Path(ellipseIn: bounds.insetBy(dx: inset, dy: inset))
                        context.stroke(groove, with: .color(.black.opacity(i % 7 == 0 ? 0.65 : 0.32)),
                                       lineWidth: i % 7 == 0 ? 1 : 0.5)
                    }
                }
                Circle().fill(.black).padding(side * 0.30)
                Circle().fill(Color(white: 0.15)).padding(side * 0.334)
                Circle().fill(Color.muted).frame(width: 3, height: 3)
                arm(side: side)
            }
            .background(Circle().fill(Color.white.opacity(0.025)).scaleEffect(1.26))
            .shadow(color: .black.opacity(0.65), radius: 7, y: 5)
        }
        .accessibilityHidden(true)
    }

    private func arm(side: CGFloat) -> some View {
        ZStack {
            Path { path in
                path.move(to: CGPoint(x: side, y: 3))
                path.addLine(to: CGPoint(x: side * 0.93, y: side * 0.55))
                path.addLine(to: CGPoint(x: side * 0.77, y: side * 0.74))
            }
            .stroke(LinearGradient(colors: [.gray, .charcoal, .gray],
                                   startPoint: .top, endPoint: .bottom), lineWidth: 3)
            Circle().fill(Color(white: 0.22)).frame(width: 13, height: 13).position(x: side, y: 5)
            RoundedRectangle(cornerRadius: 1).fill(Color(white: 0.25))
                .frame(width: 7, height: 15).rotationEffect(.degrees(41))
                .position(x: side * 0.77, y: side * 0.74)
        }
        .shadow(color: .black, radius: 2, x: 2, y: 2)
    }
}

private enum RadioMood: String, CaseIterable {
    case dance = "电子舞曲"
    case disco = "复古迪斯科"
    case run = "夜跑"
    case jazz = "律动爵士"
    case discover = "探索新歌"
    case favorites = "喜欢的歌"

    var mode: RadioMode {
        switch self {
        case .discover: return .discovery
        case .favorites: return .favorites
        default: return .dj
        }
    }

    var light: Color {
        switch self {
        case .dance: return Color(red: 0.62, green: 0.38, blue: 0.76)
        case .disco: return Color(red: 0.93, green: 0.46, blue: 0.26)
        case .run: return Color(red: 0.44, green: 0.67, blue: 0.69)
        case .jazz: return Color(red: 0.78, green: 0.56, blue: 0.33)
        case .discover: return Color(red: 0.39, green: 0.57, blue: 0.86)
        case .favorites: return Color(red: 0.76, green: 0.32, blue: 0.37)
        }
    }
}

/// Draw the station sleeves in a fixed coordinate space so they stay crisp at any display scale.
private struct MoodCover: View {
    let mood: RadioMood
    @ScaledMetric(relativeTo: .subheadline) private var side: CGFloat = 96

    init(mood: RadioMood) { self.mood = mood }

    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 100, y: size.height / 100)
            let bounds = CGRect(x: 0, y: 0, width: 100, height: 100)
            context.fill(Path(bounds), with: .radialGradient(
                Gradient(colors: [mood.light, mood.light.opacity(0.34), .black]),
                center: CGPoint(x: 68, y: 32), startRadius: 4, endRadius: 83))
            switch mood {
            case .dance: mood.stage(in: &context)
            case .disco, .favorites: mood.record(in: &context)
            case .run, .discover: mood.skyline(in: &context)
            case .jazz: mood.keyboard(in: &context)
            }
        }
        .frame(width: side, height: side)
        .background(.black)
        .overlay(LinearGradient(colors: [.clear, .clear, .black.opacity(0.94)],
                                startPoint: .top, endPoint: .bottom))
        .overlay(alignment: .bottomLeading) {
            Text(mood.rawValue).font(MusicStyle.label).lineLimit(1).minimumScaleFactor(0.75)
                .foregroundStyle(.white).padding(9)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private extension RadioMood {
    func stage(in context: inout GraphicsContext) {
        for x in stride(from: -50, to: 155, by: 15) {
            var beam = Path()
            beam.move(to: CGPoint(x: 47, y: 65))
            beam.addLine(to: CGPoint(x: CGFloat(x), y: 0))
            beam.addLine(to: CGPoint(x: CGFloat(x + 5), y: 0))
            beam.closeSubpath()
            context.fill(beam, with: .color(.white.opacity(0.21)))
        }
        for i in 0..<23 {
            let y = CGFloat(51 + (i * 13) % 19)
            context.fill(Path(ellipseIn: CGRect(x: CGFloat(i * 5 - 5), y: y,
                                                width: 11, height: 38)), with: .color(.black.opacity(0.8)))
        }
    }

    func record(in context: inout GraphicsContext) {
        let disc = CGRect(x: 26, y: 9, width: 66, height: 66)
        context.clip(to: Path(ellipseIn: disc))
        context.fill(Path(disc), with: .color(.black.opacity(0.46)))
        if self == .disco {
            for i in 0..<169 {
                let tile = CGRect(x: CGFloat(26 + (i % 13) * 5), y: CGFloat(10 + (i / 13) * 5),
                                  width: 4, height: 4)
                let reflection = Double((i * 53) % 37) / 66
                context.fill(Path(tile), with: .color(.white.opacity(reflection)))
            }
        } else {
            for i in 1...13 {
                let inset = CGFloat(i) * 1.6
                context.stroke(Path(ellipseIn: disc.insetBy(dx: inset, dy: inset)),
                               with: .color(.black.opacity(0.5)), lineWidth: 0.8)
            }
            context.fill(Path(ellipseIn: disc.insetBy(dx: 21, dy: 21)), with: .color(light))
        }
    }

    func skyline(in context: inout GraphicsContext) {
        context.fill(Path(ellipseIn: CGRect(x: 55, y: 19, width: 20, height: 20)),
                     with: .color(.white.opacity(0.62)))
        if self == .run {
            for i in 0..<16 {
                let y = 24 + (i * 23) % 36
                let tower = CGRect(x: CGFloat(i * 7), y: CGFloat(y), width: 8, height: 80)
                context.fill(Path(tower), with: .color(.black.opacity(0.76)))
                for floor in 0..<10 where (floor + i) % 3 != 0 {
                    let window = CGRect(x: tower.minX + 2, y: tower.minY + CGFloat(4 * floor + 2),
                                        width: 1.5, height: 1)
                    context.fill(Path(window), with: .color(.white.opacity(0.33)))
                }
            }
        } else {
            for i in 0...2 {
                var ridge = Path()
                ridge.move(to: CGPoint(x: -20, y: 100))
                ridge.addLine(to: CGPoint(x: CGFloat(i * 46), y: CGFloat(25 + i * 8)))
                ridge.addLine(to: CGPoint(x: 125, y: 96))
                ridge.closeSubpath()
                context.fill(ridge, with: .color(.black.opacity(0.45)))
            }
        }
    }

    func keyboard(in context: inout GraphicsContext) {
        context.translateBy(x: -20, y: 53)
        context.rotate(by: .degrees(-29))
        for i in 0...15 {
            context.fill(Path(CGRect(x: CGFloat(i * 10), y: 0, width: 9, height: 46)),
                         with: .color(.white.opacity(0.55)))
        }
        for i in 0...15 where i % 7 != 2 && i % 7 != 6 {
            context.fill(Path(CGRect(x: CGFloat(i * 10 + 6), y: 0, width: 6, height: 28)),
                         with: .color(.black))
        }
    }
}
