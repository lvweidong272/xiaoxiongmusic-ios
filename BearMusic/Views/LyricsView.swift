import CoreText
import SwiftUI
import UIKit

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
    @State private var adjusting = false
    @State private var feedback = 0
    @GestureState private var scrolling = false

    private var offset: Double { store.library.lyricOffsetSeconds(for: track) }
    private var highlighted: Int? { lyrics.index(at: Lyrics.adjustedTime(time, offset: offset)) }
    private var followedLine: Int? { browsing ? nil : highlighted ?? 0 }
    private var lyricAnimation: Animation? { reduceMotion ? nil : .easeInOut(duration: LyricFocus.duration) }

    var body: some View {
        VStack(spacing: 0) {
            content
            controls
        }
        .sensoryFeedback(.impact(weight: .light), trigger: feedback)
        .confirmationDialog("歌词与封面", isPresented: $showingActions, titleVisibility: .visible) {
            Button("补齐资料与歌词") { store.repairSong(track) }
            if !lyrics.lines.isEmpty {
                Button("调整歌词时间") { browsing = false; adjusting = true }
                Button(browsing ? "跟随当前行" : "自由阅读") { browsing.toggle(); adjusting = false }
            }
            Button("手动搜词或粘贴 LRC") { store.path.append(.lyrics(track.id)) }
            Button("修改歌曲资料与封面") { store.path.append(.songInfo(track.id)) }
            Button("取消", role: .cancel) {}
        }
        .onChange(of: lyrics) { _, _ in browsing = false; adjusting = false }
        .accessibilityAction(named: "歌词与封面") { showMenu() }
        .accessibilityAction(named: "返回封面") { returnToCover() }
    }

    private var content: some View {
        Group {
            if !lyrics.plainLines.isEmpty { plain }
            else if lyrics.lines.isEmpty { empty }
            else { lines }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
    }

    @ViewBuilder private var controls: some View {
        if adjusting && !lyrics.lines.isEmpty {
            HStack(spacing: 4) {
                Button("−0.5s") { adjust(offset - 0.5) }.disabled(offset <= -30)
                Spacer(minLength: 0)
                Button { adjust(0) } label: {
                    Text(String(format: "当前偏移 %+.1fs", offset)).lineLimit(1).minimumScaleFactor(0.78)
                }.accessibilityHint("点按归零")
                Spacer(minLength: 0)
                Button("+0.5s") { adjust(offset + 0.5) }.disabled(offset >= 30)
                Button { adjusting = false } label: {
                    Image(systemName: "checkmark").frame(width: 36, height: 44)
                }.accessibilityLabel("完成微调")
            }
            .font(.system(size: 14, weight: .medium).monospacedDigit())
            .padding(.leading, 14).padding(.trailing, 5)
            .background(.black.opacity(0.18), in: Capsule())
        } else {
            HStack(spacing: 6) {
                if !lyrics.lines.isEmpty {
                    Button {
                        if browsing { browsing = false }
                        else { adjusting = true }
                        feedback &+= 1
                    } label: {
                        Text(browsing ? "跟随当前行" : "时间微调")
                            .font(.system(size: 13, weight: .medium))
                            .padding(.horizontal, 11).padding(.vertical, 6)
                            .background(.white.opacity(0.09), in: Capsule())
                            .frame(minHeight: 44)
                    }
                } else if !lyrics.plainLines.isEmpty {
                    Text("自由阅读").font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                let liked = store.library.isFavorite(track)
                Button {
                    store.toggleFavorite(track)
                    feedback &+= 1
                } label: {
                    Image(systemName: liked ? "heart.fill" : "heart")
                        .foregroundStyle(liked ? Color.coral : Color.paper)
                        .frame(width: 44, height: 44)
                }.accessibilityLabel(liked ? "取消喜欢" : "喜欢")
                Button(action: showMenu) {
                    Image(systemName: "mic.fill").frame(width: 44, height: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                }.accessibilityLabel("补词与更多")
            }.font(.system(size: 21))
        }
    }

    private func adjust(_ value: Double) {
        browsing = false
        feedback &+= 1
        store.adjustLyrics(value, for: track)
    }

    private var fade: LinearGradient {
        LinearGradient(stops: [
            .init(color: .clear, location: 0), .init(color: .black, location: 0.10),
            .init(color: .black, location: 0.83), .init(color: .clear, location: 1)
        ], startPoint: .top, endPoint: .bottom)
    }

    private var plain: some View {
        GeometryReader { geometry in
            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 24) {
                    ForEach(lyrics.plainLines.indices, id: \.self) { index in
                        Text(lyrics.plainLines[index]).font(.system(size: LyricFocus.fontSize, weight: .medium))
                            .foregroundStyle(.white.opacity(0.84)).lineSpacing(LyricFocus.lineSpacing)
                            .simultaneousGesture(interaction(tap: {}))
                    }
                }
                .padding(.vertical, geometry.size.height * 0.16)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .topLeading)
                .background { blank }
            }.mask(fade)
        }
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
                        Image(systemName: "quote.bubble").font(.largeTitle).foregroundStyle(Color.paper)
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
                            .font(.subheadline.weight(.semibold)).foregroundStyle(Color.paper)
                            .padding(.horizontal, 18).frame(minHeight: 44).background(Color.raised, in: Capsule())
                    }.buttonStyle(PlayerPressStyle())
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background { blank }
            }
        }
    }

    private var readingAnchor: UnitPoint { UnitPoint(x: 0.5, y: 0.28) }

    private var lines: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 19) {
                        ForEach(lyrics.lines.indices, id: \.self) { index in
                            row(index, width: geo.size.width).id(index)
                        }
                    }
                    .padding(.top, max(0, geo.size.height * readingAnchor.y - 12))
                    .padding(.bottom, geo.size.height * (1 - readingAnchor.y))
                    .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .leading)
                    .background { blank }
                }
                .mask(fade)
                .onAppear {
                    if !browsing { proxy.scrollTo(highlighted ?? 0, anchor: readingAnchor) }
                }
                .onChange(of: followedLine) { _, index in
                    if let index, !scrolling { center(index, using: proxy) }
                }
            }
        }
    }

    private func row(_ index: Int, width: CGFloat) -> some View {
        let line = lyrics.lines[index]
        let current = !browsing && index == highlighted
        let focus = LyricFocus(index: index, current: browsing ? nil : highlighted, browsing: browsing, reduceMotion: reduceMotion)
        let jump = {
            browsing = false
            feedback &+= 1
            seek(max(0, line.time - offset))
        }
        return LyricText(text: line.text, width: width, current: current)
            .equatable()
            .foregroundStyle(.white)
            .opacity(focus.opacity)
            .scaleEffect(focus.scale, anchor: .leading)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .animation(lyricAnimation, value: current)
            .simultaneousGesture(interaction(tap: jump))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { jump() }
            .accessibilityAction(named: "歌词与封面") { showMenu() }
            .accessibilityHint("跳到 \(TimeLabel.text(max(0, line.time - offset)))")
            .accessibilityAddTraits(current ? .isSelected : [])
    }

    private func center(_ index: Int, using proxy: ScrollViewProxy) {
        withAnimation(lyricAnimation) {
            proxy.scrollTo(index, anchor: readingAnchor)
        }
    }
}

private struct LyricText: View, Equatable {
    let text: String
    let width: CGFloat
    let current: Bool

    // Take the same break points for both weights, reserving room for the leading-edge zoom.
    private var wrapped: String {
        guard width.isFinite && width > 1 else { return text }
        let source = text as NSString
        let typesetters = [UIFont.Weight.bold, .semibold].map { weight in
            let font = UIFont.systemFont(ofSize: LyricFocus.fontSize, weight: weight)
            let value = NSAttributedString(string: text, attributes: [.font: font])
            return CTTypesetterCreateWithAttributedString(value as CFAttributedString)
        }
        let available = Double(width / LyricFocus.activeScale)
        var offset = 0, rows = [String]()
        while offset < source.length {
            guard let length = typesetters.map({ CTTypesetterSuggestLineBreak($0, offset, available) }).min(),
                  length > 0 else { return text }
            let row = source.substring(with: NSRange(location: offset, length: length))
            rows.append(row.trimmingCharacters(in: .newlines))
            offset += length
        }
        return rows.joined(separator: "\n")
    }

    var body: some View {
        Text(wrapped)
            .font(.system(size: LyricFocus.fontSize, weight: current ? .bold : .semibold))
            .multilineTextAlignment(.leading)
            .lineSpacing(LyricFocus.lineSpacing)
            .fixedSize()
            .accessibilityLabel(text)
    }
}
