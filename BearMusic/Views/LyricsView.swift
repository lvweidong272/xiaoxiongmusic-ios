import SwiftUI

struct LyricsView: View {
    let lyrics: Lyrics
    let time: Double
    let seek: (Double) -> Void
    let addLyrics: () -> Void
    let returnToCover: () -> Void
    @EnvironmentObject private var store: MusicStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var browsing = false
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
    }

    private var empty: some View {
        GeometryReader { geometry in
            VStack(spacing: 12) {
                if geometry.size.height >= 175 {
                    Image(systemName: "quote.bubble")
                        .font(.largeTitle).foregroundStyle(Color.polarMint)
                }
                if store.repairingID == store.library.current?.id && store.settings.repair {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("正在匹配同步歌词").font(.headline)
                    }
                } else { Text("还没有同步歌词").font(.headline) }
                if geometry.size.height >= 220 {
                    Text("核对歌曲版本，也可以直接粘贴 LRC。")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                Button(action: addLyrics) {
                    Label("在线找歌词", systemImage: "text.magnifyingglass")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.polarMint)
                        .padding(.horizontal, 18).frame(minHeight: 44)
                        .glassPill(.polarMint)
                }.buttonStyle(PlayerPressStyle())
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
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
        return Button {
            guard !scrolling else { return }
            browsing = false
            feedback &+= 1
            seek(line.time)
            center(index, using: proxy)
        } label: {
            HStack(spacing: 11) {
                Capsule().fill(Color.polarMint)
                    .frame(width: 3, height: 24).opacity(current ? 1 : 0)
                Text(line.text)
                    .font(.system(.title2, design: .rounded, weight: .bold))
                    .multilineTextAlignment(.leading).lineSpacing(5)
                    .foregroundStyle(current ? Color.polarMint : .white)
                    .opacity(focus.opacity)
                    .scaleEffect(focus.scale, anchor: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 48)
            .contentShape(Rectangle())
            .animation(reduceMotion ? nil : .easeOut(duration: 0.28), value: highlighted)
        }
        .buttonStyle(PlayerPressStyle(pressedScale: 0.98))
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
