import SwiftUI

struct LyricsView: View {
    let track: Track
    let lyrics: Lyrics
    let time: Double
    let seek: (Double) -> Void
    let returnToCover: () -> Void
    @EnvironmentObject private var store: MusicStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var browsing = false
    @State private var showingActions = false
    @State private var feedback = 0
    @GestureState private var scrolling = false

    private var highlighted: Int? { lyrics.index(at: time) }

    var body: some View {
        Group {
            if lyrics.lines.isEmpty { empty }
            else { lines }
        }
        .contentShape(Rectangle())
        .simultaneousGesture(
            DragGesture(minimumDistance: 7)
                .updating($scrolling) { _, active, _ in active = true }
                .onChanged { drag in
                    let d = drag.translation
                    if !lyrics.lines.isEmpty, abs(d.height) > abs(d.width), !browsing { browsing = true }
                }
                .onEnded { drag in
                    if CoverTravel.horizontalSwipe(drag.translation,
                                                  projected: drag.predictedEndTranslation) == .previous {
                        returnToCover()
                    }
                }
        )
        .sensoryFeedback(.impact(weight: .light), trigger: feedback)
        .confirmationDialog("歌词与封面", isPresented: $showingActions, titleVisibility: .visible) {
            Button("在线补齐歌词与封面") { store.repairSong(track) }
            Button("手动搜索或粘贴歌词") { store.path.append(.lyrics(track.id)) }
            Button("修改歌曲资料与封面") { store.path.append(.songInfo(track.id)) }
            Button("取消", role: .cancel) {}
        }
        .accessibilityAction(named: "歌词与封面") { showMenu() }
        .accessibilityAction(named: "返回封面") { returnToCover() }
    }

    private func showMenu() {
        feedback &+= 1
        showingActions = true
    }

    private func interaction(tap: @escaping () -> Void) -> some Gesture {
        LongPressGesture(minimumDuration: 0.45, maximumDistance: 8)
            .exclusively(before: TapGesture())
            .onEnded { gesture in
                guard !scrolling else { return }
                switch gesture {
                case .first: showMenu()
                case .second: tap()
                }
            }
    }

    // A separate hit target behind the rows keeps taps on controls and text out of this gesture.
    private var blank: some View {
        Color.clear.contentShape(Rectangle())
            .simultaneousGesture(interaction(tap: returnToCover))
            .accessibilityHidden(true)
    }

    private var empty: some View {
        GeometryReader { geometry in
            if let problem = store.lyricProblem, problem.id == track.id {
                ScrollView(showsIndicators: false) {
                    LyricRecovery(track: track, issue: problem.issue)
                        .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                        .background { blank }
                }
            } else {
                VStack(spacing: 10) {
                    if geometry.size.height >= 175 {
                        Image(systemName: "quote.bubble").font(.largeTitle).foregroundStyle(Color.polarMint)
                    }
                    if store.repairingID == track.id {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("正在匹配同步歌词").font(.headline)
                        }
                    } else { Text("还没有同步歌词").font(.headline) }
                    if geometry.size.height >= 220 {
                        Text("长按补齐资料，轻点空白回到封面")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Button { store.path.append(.lyrics(track.id)) } label: {
                        Label("在线找歌词或粘贴 LRC", systemImage: "text.magnifyingglass")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(Color.polarMint)
                            .padding(.horizontal, 18).frame(minHeight: 44).glassPill(.polarMint)
                    }.buttonStyle(PlayerPressStyle())
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background { blank }
            }
        }
    }

    private var lines: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        ForEach(lyrics.lines.indices, id: \.self) { index in
                            row(index, using: proxy).id(index)
                        }
                    }
                    .padding(.vertical, max(0, geo.size.height / 2 - 24))
                    .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .leading)
                    .background { blank }
                }
                .mask(LinearGradient(colors: [.clear, .black, .black, .black, .black, .clear],
                                     startPoint: .top, endPoint: .bottom))
                .onAppear {
                    if !browsing { proxy.scrollTo(highlighted ?? 0, anchor: .center) }
                }
                .onChange(of: highlighted) { _, index in
                    if !browsing && !scrolling { center(index ?? 0, using: proxy) }
                }
                .overlay(alignment: .bottomTrailing) {
                    if browsing { follow(using: proxy) }
                }
                .animation(reduceMotion ? nil : MusicStyle.spring, value: browsing)
            }
        }
    }

    private func row(_ index: Int, using proxy: ScrollViewProxy) -> some View {
        let line = lyrics.lines[index]
        let current = index == highlighted
        let focus = LyricFocus(index: index, current: highlighted, browsing: browsing, reduceMotion: reduceMotion)
        let jump = {
            browsing = false
            feedback &+= 1
            seek(line.time)
            center(index, using: proxy)
        }
        return HStack(spacing: 11) {
            Capsule().fill(Color.polarMint)
                .frame(width: 3, height: 24).opacity(current ? 1 : 0)
            Text(line.text)
                .font(.system(.title2, design: .rounded, weight: .bold))
                .multilineTextAlignment(.leading).lineSpacing(5)
                .foregroundStyle(current ? Color.polarMint : .white)
                .opacity(focus.opacity)
                .scaleEffect(focus.scale, anchor: .leading)
        }
        .frame(minHeight: 48)
        .contentShape(Rectangle())
        .animation(reduceMotion ? nil : .easeOut(duration: 0.28), value: highlighted)
        .simultaneousGesture(interaction(tap: jump))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { jump() }
        .accessibilityAction(named: "歌词与封面") { showMenu() }
        .accessibilityHint("跳到 \(TimeLabel.text(line.time))")
        .accessibilityAddTraits(current ? .isSelected : [])
    }

    private func follow(using proxy: ScrollViewProxy) -> some View {
        Button {
            browsing = false
            feedback &+= 1
            center(highlighted ?? 0, using: proxy)
        } label: {
            Label("跟随当前行", systemImage: "scope")
                .font(MusicStyle.label).foregroundStyle(Color.polarMint)
                .padding(.horizontal, 15).frame(height: 37)
                .background(Color.midnight.opacity(0.6), in: Capsule())
                .glassPill(.polarMint)
                .shadow(color: .black.opacity(0.3), radius: 8, y: 4)
                .frame(minHeight: 44)
        }
        .buttonStyle(PlayerPressStyle())
        .transition(reduceMotion ? .opacity : .scale(scale: 0.9).combined(with: .opacity))
    }

    private func center(_ index: Int, using proxy: ScrollViewProxy) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.34)) {
            proxy.scrollTo(index, anchor: .center)
        }
    }
}
