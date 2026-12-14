import SwiftUI

struct LyricsView: View {
    let lyrics: Lyrics
    let time: Double
    let seek: (Double) -> Void
    let addLyrics: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var browsing = false

    private var highlighted: Int? { lyrics.index(at: time) }

    var body: some View {
        if lyrics.lines.isEmpty {
            VStack(spacing: 15) {
                Image(systemName: "quote.bubble").font(.largeTitle)
                    .foregroundStyle(Color.polarMint)
                Text("还没有同步歌词").font(.headline)
                Button("选择 LRC 歌词文件", action: addLyrics)
                    .buttonStyle(.bordered).tint(.polarMint)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            GeometryReader { geo in
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 20) {
                            ForEach(lyrics.lines.indices, id: \.self) { index in
                                let line = lyrics.lines[index]
                                Button {
                                    browsing = false
                                    seek(line.time)
                                    center(index, using: proxy)
                                } label: {
                                    Text(line.text)
                                        .font(.title3.bold())
                                        .multilineTextAlignment(.leading)
                                        .lineSpacing(4)
                                        .foregroundStyle(index == highlighted ? Color.polarMint : .white.opacity(0.58))
                                        .frame(maxWidth: .infinity, minHeight: 35, alignment: .leading)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityHint("跳到 \(TimeLabel.text(line.time))")
                                .id(index)
                            }
                        }
                        .padding(.vertical, max(0, geo.size.height / 2 - 20))
                    }
                    .mask(LinearGradient(colors: [.clear, .black, .black, .black, .black, .clear],
                                         startPoint: .top, endPoint: .bottom))
                    .simultaneousGesture(DragGesture(minimumDistance: 12)
                        .onChanged { _ in browsing = true })
                    .onAppear { proxy.scrollTo(highlighted ?? 0, anchor: .center) }
                    .onChange(of: highlighted) { _, index in
                        if !browsing { center(index ?? 0, using: proxy) }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if browsing {
                            Button {
                                browsing = false
                                center(highlighted ?? 0, using: proxy)
                            } label: {
                                Label("回到当前行", systemImage: "scope").font(.caption.bold())
                            }
                            .tint(.polarMint)
                            .buttonStyle(.bordered)
                            .background(.ultraThinMaterial, in: Capsule())
                            .buttonBorderShape(.capsule)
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
