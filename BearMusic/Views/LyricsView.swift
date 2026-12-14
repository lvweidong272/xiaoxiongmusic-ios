import SwiftUI

struct LyricsView: View {
    let lyrics: Lyrics
    let time: Double
    let seek: (Double) -> Void
    let addLyrics: () -> Void
    @EnvironmentObject private var store: MusicStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var browsing = false
    @GestureState private var scrolling = false

    private var highlighted: Int? { lyrics.index(at: time) }

    var body: some View {
        if lyrics.lines.isEmpty {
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
                            .background(Color.polarMint.opacity(0.12), in: Capsule())
                    }.buttonStyle(PlayerPressStyle())
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            GeometryReader { geo in
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(lyrics.lines.indices, id: \.self) { index in
                                let line = lyrics.lines[index]
                                let current = index == highlighted
                                Button {
                                    guard !scrolling else { return }
                                    browsing = false
                                    seek(line.time)
                                    center(index, using: proxy)
                                } label: {
                                    HStack(spacing: 10) {
                                        Capsule().fill(Color.polarMint)
                                            .frame(width: 3, height: 21).opacity(current ? 1 : 0)
                                        Text(line.text)
                                            .font(.system(.title3, design: .rounded, weight: .bold))
                                            .multilineTextAlignment(.leading).lineSpacing(4)
                                            .foregroundStyle(current ? Color.polarMint : .white.opacity(0.61))
                                            .scaleEffect(current || reduceMotion ? 1 : 0.94, anchor: .leading)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                                    .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: current)
                                }
                                .buttonStyle(.plain)
                                .accessibilityHint("跳到 \(TimeLabel.text(line.time))")
                                .accessibilityAddTraits(current ? .isSelected : [])
                                .id(index)
                            }
                        }
                        .padding(.vertical, max(0, geo.size.height / 2 - 22))
                    }
                    .mask(LinearGradient(colors: [.clear, .black, .black, .black, .black, .clear],
                                         startPoint: .top, endPoint: .bottom))
                    // This gesture only suspends automatic centering. All
                    // scrolling and cancellation of row taps stay with ScrollView.
                    .simultaneousGesture(DragGesture(minimumDistance: 9)
                        .updating($scrolling) { _, active, _ in active = true }
                        .onChanged { _ in if !browsing { browsing = true } })
                    .onAppear { proxy.scrollTo(highlighted ?? 0, anchor: .center) }
                    .onChange(of: highlighted) { _, index in
                        if !browsing && !scrolling { center(index ?? 0, using: proxy) }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if browsing {
                            Button {
                                browsing = false
                                center(highlighted ?? 0, using: proxy)
                            } label: {
                                Label("跟随当前行", systemImage: "scope")
                                    .font(.caption.bold()).foregroundStyle(Color.polarMint)
                                    .padding(.horizontal, 14).frame(height: 36)
                                    .background(.ultraThinMaterial, in: Capsule())
                                    .frame(minHeight: 44)
                            }
                            .buttonStyle(PlayerPressStyle())
                        }
                    }
                }
            }
        }
    }

    private func center(_ index: Int, using proxy: ScrollViewProxy) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.34)) {
            proxy.scrollTo(index, anchor: .center)
        }
    }
}
