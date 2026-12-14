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

    private var fraction: CGFloat {
        guard duration > 0 else { return 0 }
        return min(1, max(0, CGFloat((preview ?? time) / duration)))
    }

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { geo in
                Canvas { context, size in
                    guard size.width > 0, size.height > 0 else { return }
                    let path = bars(in: size)
                    let progress = size.width * fraction
                    let colors = Gradient(colors: [.polarMint, .cyan, .auroraLilac, .berry])
                    let ink = GraphicsContext.Shading.linearGradient(
                        colors, startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)
                    )
                    context.fill(path, with: ink, style: FillStyle())
                    if fraction < 1 {
                        var future = context
                        future.clip(to: Path(CGRect(x: progress, y: 0, width: size.width - progress, height: size.height)))
                        future.fill(path, with: .color(.midnight.opacity(0.54)))
                    }
                    var glow = context
                    glow.clip(to: Path(CGRect(x: 0, y: 0, width: progress, height: size.height)))
                    glow.addFilter(.blur(radius: 5))
                    glow.opacity = 0.55
                    glow.fill(path, with: ink)
                    let pointer = CGRect(x: max(0, min(size.width - 2, progress - 1)), y: 1,
                                         width: 2, height: size.height - 2)
                    context.fill(Path(roundedRect: pointer, cornerRadius: 1), with: .color(.white))
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .updating($touching) { _, state, _ in state = true }
                    .onChanged { value in
                        preview = seconds(at: value.location.x, width: geo.size.width)
                    }
                    .onEnded { value in
                        let time = seconds(at: value.location.x, width: geo.size.width)
                        preview = nil
                        seek(time)
                    })
            }
            .frame(minHeight: 44)
            HStack {
                Text(TimeLabel.text(preview ?? time))
                    .foregroundStyle(preview == nil ? Color.white.opacity(0.72) : .polarMint)
                Spacer()
                if preview != nil {
                    Text("松开跳转").foregroundStyle(Color.polarMint)
                }
                Spacer()
                Text(TimeLabel.text(duration)).foregroundStyle(.white.opacity(0.64))
            }
            .font(.system(.caption, design: .rounded, weight: .medium).monospacedDigit())
        }
        .onChange(of: touching) { _, active in if !active { preview = nil } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("播放进度")
        .accessibilityValue("\(TimeLabel.text(time))，共 \(TimeLabel.text(duration))")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: seek(min(duration, time + 5))
            case .decrement: seek(max(0, time - 5))
            @unknown default: break
            }
        }
    }

    private func seconds(at x: CGFloat, width: CGFloat) -> Double {
        guard width > 0 else { return 0 }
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
            let peak = CGFloat(samples[start..<end].max() ?? 0)
            let height = max(2, (size.height - 6) * peak)
            let bounds = CGRect(x: (CGFloat(i) + 0.5) * step - width / 2,
                                y: (size.height - height) / 2, width: width, height: height)
            path.addRoundedRect(in: bounds, cornerSize: CGSize(width: width / 2, height: width / 2))
        }
        return path
    }
}
