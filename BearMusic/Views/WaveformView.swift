import SwiftUI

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
    let waveform: Bool
    let duration: Double
    let time: Double
    @Binding var preview: Double?
    let seek: (Double) -> Void
    @GestureState private var touching = false
    @State private var committed = 0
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
                ZStack(alignment: .leading) {
                    if waveform {
                        path.fill(Color.white.opacity(0.22))
                        path.fill(Color.white)
                            .mask(alignment: .leading) {
                                Rectangle().frame(width: progress)
                            }
                        if canSeek {
                            Capsule()
                                .fill(Color.white)
                                .frame(width: touching ? 2.5 : 1.5, height: min(34, geo.size.height))
                                .overlay(alignment: .top) {
                                    Circle().fill(Color.white).frame(width: 10, height: 10)
                                        .opacity(touching ? 1 : 0)
                                }
                                .offset(x: max(0, min(width - 3, progress - 1)))
                        }
                    } else {
                        Capsule().fill(.white.opacity(0.28)).frame(height: 2)
                        Capsule().fill(.white).frame(width: progress, height: 2)
                        if canSeek {
                            let diameter: CGFloat = touching ? 13 : 9
                            Circle().fill(.white).frame(width: diameter, height: diameter)
                                .offset(x: max(0, min(width - diameter, progress - diameter / 2)))
                                .animation(reduceMotion ? nil : MusicStyle.spring, value: touching)
                        }
                    }
                }
                .frame(width: width, height: geo.size.height, alignment: .leading)
                .scaleEffect(x: 1, y: touching && !reduceMotion ? 1.06 : 1)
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
                        if canSeek { committed &+= 1; seek(time) }
                    })
            }
            .frame(minHeight: 44)
            .overlay(alignment: .top) {
                if !waveform, let preview {
                    Text(TimeLabel.text(preview) + " / " + TimeLabel.text(duration))
                        .font(MusicStyle.digits).offset(y: -4)
                }
            }
            if waveform { timestamps }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: committed)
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

    private var timestamps: some View {
        HStack {
            Text(TimeLabel.text(preview ?? time))
                .foregroundStyle(preview == nil ? Color.muted : .white)
            Spacer()
            if preview != nil {
                Label("松开跳转", systemImage: "hand.draw")
                    .foregroundStyle(Color.paper)
            }
            Spacer()
            Text(canSeek ? TimeLabel.text(duration) : "–:––").foregroundStyle(Color.muted)
        }
        .font(MusicStyle.digits)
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
        let count = min(samples.count, max(1, Int(size.width / 3)))
        let step = size.width / CGFloat(count)
        let width = min(1.45, step * 0.45)
        var path = Path()
        for i in 0..<count {
            let start = i * samples.count / count
            let end = (i + 1) * samples.count / count
            let value = CGFloat(samples[start..<end].max() ?? 0)
            let peak = value.isFinite ? min(1, max(0, value)) : 0
            let height = max(2, min(26, size.height - 6) * peak)
            let bounds = CGRect(x: (CGFloat(i) + 0.5) * step - width / 2,
                                y: (size.height - height) / 2, width: width, height: height)
            path.addRoundedRect(in: bounds, cornerSize: CGSize(width: width / 2, height: width / 2))
        }
        return path
    }
}
