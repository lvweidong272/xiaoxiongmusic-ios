import SwiftUI

struct RecentSearches: View {
    @EnvironmentObject private var store: MusicStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false
    @State private var confirmClear = false
    let select: (String) -> Void

    var body: some View {
        let terms = store.searchHistory.terms
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("最近搜索", systemImage: "clock.arrow.circlepath")
                    .font(.headline).foregroundStyle(.white)
                Spacer()
                if !terms.isEmpty {
                    Button { confirmClear = true } label: {
                        Label("清空", systemImage: "trash")
                            .font(.subheadline).foregroundStyle(.secondary).frame(minHeight: 44)
                    }.buttonStyle(.plain).accessibilityLabel("清空搜索记录")
                }
            }.frame(minHeight: 44)
            if terms.isEmpty {
                Text("还没有搜索记录")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                let visible = expanded ? terms : Array(terms.prefix(8))
                SearchTermLayout(spacing: 8) {
                    ForEach(visible, id: \.self) { term in
                        HStack(spacing: 0) {
                            Button { select(term) } label: {
                                Text(term).font(.subheadline.weight(.medium)).lineLimit(1)
                                    .padding(.leading, 15).padding(.trailing, 3)
                                    .frame(minHeight: 44).contentShape(Rectangle())
                            }
                            .accessibilityHint("再次搜索")
                            Button {
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.17)) {
                                    store.changeHistory { $0.remove(term) }
                                }
                            } label: {
                                Image(systemName: "xmark").font(.caption2.bold())
                                    .foregroundStyle(.white.opacity(0.55))
                                    .frame(width: 36, height: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel("删除搜索记录 \(term)")
                        }
                        .buttonStyle(.plain)
                        .background(.white.opacity(0.075), in: Capsule())
                        .transition(.opacity)
                    }
                }
                if terms.count > 8 {
                    Button {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { expanded.toggle() }
                    } label: {
                        Label(expanded ? "收起" : "查看全部 \(terms.count) 条",
                              systemImage: expanded ? "chevron.up" : "chevron.down")
                            .font(.footnote).frame(minHeight: 44)
                    }
                }
            }
        }
        .alert("清空搜索记录？", isPresented: $confirmClear) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) {
                store.changeHistory { $0.clear() }
                expanded = false
            }
        } message: {
            Text("只删除这台设备上的搜索关键词，播放历史会保留。")
        }
    }
}

private struct SearchTermLayout: Layout {
    let spacing: CGFloat

    private func measure(_ width: CGFloat, views: Subviews) -> (height: CGFloat, cells: [CGRect]) {
        var cells: [CGRect] = []
        var x: CGFloat = 0
        var top: CGFloat = 0
        var bottom: CGFloat = 0
        for view in views {
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
            let length = min(width, size.width)
            if x > 0, x + length > width { top = bottom + spacing; x = 0 }
            cells.append(CGRect(x: x, y: top, width: length, height: size.height))
            bottom = max(bottom, top + size.height)
            x += length + spacing
        }
        return (bottom, cells)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 320
        return CGSize(width: width, height: measure(width, views: subviews).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, measure(bounds.width, views: subviews).cells) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}
