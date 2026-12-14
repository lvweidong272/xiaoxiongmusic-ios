import SwiftUI

extension Color {
    static let polarMint = Color(red: 0.40, green: 1, blue: 0.89)
    static let auroraLilac = Color(red: 0.71, green: 0.59, blue: 1)
    static let berry = Color(red: 1, green: 0.45, blue: 0.66)
    static let midnight = Color(red: 0.034, green: 0.045, blue: 0.096)
}

enum TimeLabel {
    static func text(_ time: Double) -> String {
        let s = time.isFinite ? Int(min(86_400_000, max(0, time))) : 0
        if s >= 3600 {
            return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
        }
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

struct WaveformView: View {
    let samples: [Float]
    let duration: Double
    let time: Double
    @Binding var preview: Double?
    let seek: (Double) -> Void
    @GestureState private var touching = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var canSeek: Bool { duration.isFinite && duration > 0 }

    private var fraction: CGFloat {
        let point = preview ?? time
        guard canSeek, point.isFinite else { return 0 }
        return min(1, max(0, CGFloat(point / duration)))
    }

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { geo in
                let width = geo.size.width
                let progress = width * fraction
                let path = bars(in: geo.size)
                let ink = LinearGradient(colors: [.polarMint, .cyan, .auroraLilac, .berry],
                                         startPoint: .leading, endPoint: .trailing)
                ZStack(alignment: .leading) {
                    path.fill(ink).opacity(0.47)
                    path.fill(ink)
                        .mask(alignment: .leading) {
                            Rectangle().frame(width: progress)
                        }
                        .shadow(color: .polarMint.opacity(0.45), radius: 4)
                    if canSeek {
                        Capsule()
                            .fill(Color.white)
                            .frame(width: touching ? 3 : 2, height: max(2, geo.size.height - 3))
                            .shadow(color: .polarMint.opacity(0.85), radius: touching ? 7 : 3)
                            .overlay(alignment: .top) {
                                Circle().fill(Color.white).frame(width: 7, height: 7)
                                    .opacity(touching ? 1 : 0)
                            }
                            .offset(x: max(0, min(width - 3, progress - 1)))
                    }
                }
                .frame(width: width, height: geo.size.height, alignment: .leading)
                .animation(reduceMotion || touching ? nil : .linear(duration: 0.17), value: fraction)
                .contentShape(Rectangle())
                .allowsHitTesting(canSeek)
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .updating($touching) { _, state, _ in state = true }
                    .onChanged { value in
                        guard canSeek else { return }
                        preview = seconds(at: value.location.x, width: geo.size.width)
                    }
                    .onEnded { value in
                        let time = seconds(at: value.location.x, width: geo.size.width)
                        preview = nil
                        if canSeek { seek(time) }
                    })
            }
            .frame(minHeight: 44)
            HStack {
                Text(TimeLabel.text(preview ?? time))
                    .foregroundStyle(preview == nil ? Color.white.opacity(0.72) : .polarMint)
                Spacer()
                if preview != nil {
                    Label("松开跳转", systemImage: "hand.draw")
                        .foregroundStyle(Color.polarMint)
                }
                Spacer()
                Text(canSeek ? TimeLabel.text(duration) : "–:––").foregroundStyle(.white.opacity(0.64))
            }
            .font(.system(.caption, design: .rounded, weight: .medium).monospacedDigit())
        }
        .onChange(of: touching) { _, active in if !active { preview = nil } }
        .onDisappear { preview = nil }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("播放进度")
        .accessibilityValue("\(TimeLabel.text(time))，共 \(TimeLabel.text(duration))")
        .accessibilityAdjustableAction { direction in
            guard canSeek else { return }
            switch direction {
            case .increment: seek(min(duration, time + 5))
            case .decrement: seek(max(0, time - 5))
            @unknown default: break
            }
        }
    }

    private func seconds(at x: CGFloat, width: CGFloat) -> Double {
        guard width > 0, x.isFinite, canSeek else { return 0 }
        return min(1, max(0, Double(x / width))) * duration
    }

    private func bars(in size: CGSize) -> Path {
        guard !samples.isEmpty else {
            // A straight seek bar remains usable until audio analysis finishes.
            return Path(roundedRect: CGRect(x: 0, y: size.height / 2 - 1, width: size.width, height: 2),
                        cornerRadius: 1)
        }
        let count = min(samples.count, max(1, Int(size.width / 3.6)))
        let step = size.width / CGFloat(count)
        let width = min(3, step * 0.64)
        var path = Path()
        for i in 0..<count {
            let start = i * samples.count / count
            let end = (i + 1) * samples.count / count
            let value = CGFloat(samples[start..<end].max() ?? 0)
            let peak = value.isFinite ? min(1, max(0, value)) : 0
            let height = max(2, (size.height - 6) * peak)
            let bounds = CGRect(x: (CGFloat(i) + 0.5) * step - width / 2,
                                y: (size.height - height) / 2, width: width, height: height)
            path.addRoundedRect(in: bounds, cornerSize: CGSize(width: width / 2, height: width / 2))
        }
        return path
    }
}
