import Foundation
import SwiftUI

enum SongDirection {
    case previous, next

    var sign: CGFloat { self == .next ? -1 : 1 }
    var title: String { self == .next ? "下一首" : "上一首" }
}

/// One gesture makes exactly one decision. A path that travels away from
/// the start and returns to it is still a drag, never a tap.
struct CoverTravel {
    enum Outcome: Equatable {
        case ignore, lyrics, change(SongDirection)
    }

    private(set) var translation = CGSize.zero
    private var moved = false

    mutating func record(_ distance: CGSize) {
        translation = distance
        moved = moved || distance.width * distance.width + distance.height * distance.height > 81
    }

    func outcome(projected: CGSize, side: CGFloat) -> Outcome {
        let dx = translation.width
        let dy = translation.height
        guard moved else { return .lyrics }
        let threshold = min(72, max(42, side * 0.17))
        let flick = abs(dy) >= 24 && abs(projected.height) >= threshold * 1.55 &&
            projected.height.sign == dy.sign && abs(projected.height) > abs(projected.width) * 1.2
        if abs(dy) > abs(dx) * 1.3, abs(dy) >= threshold || flick {
            return .change(dy < 0 ? .next : .previous)
        }
        if dx <= -threshold, abs(dx) > abs(dy) * 1.4 { return .lyrics }
        return .ignore
    }
}

struct PlayerPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.92 : 1)
            .opacity(configuration.isPressed ? 0.72 : 1)
            .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: configuration.isPressed)
    }
}

struct PlayerCover: View {
    let track: Track
    let artworkRevision: Int
    let side: CGFloat
    let direction: SongDirection
    let showLyrics: () -> Void
    let changeSong: (SongDirection) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var touching = false
    @State private var travel = CoverTravel()
    @State private var origin: UUID?

    private var displacement: CGFloat {
        let movement = travel.translation
        guard abs(movement.height) > abs(movement.width) * 1.3 else { return 0 }
        let limit = side * 0.18
        return max(-limit, min(limit, movement.height * 0.44))
    }

    private var changeTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        let distance = max(56, side * 0.55) * direction.sign
        return .asymmetric(
            insertion: .offset(y: -distance).combined(with: .scale(scale: 0.92)).combined(with: .opacity),
            removal: .offset(y: distance).combined(with: .scale(scale: 0.92)).combined(with: .opacity)
        )
    }

    var body: some View {
        ZStack {
            let shape = RoundedRectangle(cornerRadius: min(26, side * 0.075), style: .continuous)
            ArtworkView(track: track)
                .id(artworkRevision)
                .frame(width: side, height: side)
                .clipShape(shape)
                .overlay { shape.strokeBorder(.white.opacity(0.15)) }
                .overlay(alignment: .bottomTrailing) {
                    Label("歌词", systemImage: "quote.bubble")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 11).frame(height: 31)
                        .background(.black.opacity(0.48), in: Capsule())
                        .overlay { Capsule().strokeBorder(.white.opacity(0.14)) }
                        .padding(13)
                }
                .scaleEffect(reduceMotion ? 1 : 1 - min(0.065, abs(displacement) / max(1, side) * 0.36))
                .offset(y: reduceMotion ? 0 : displacement)
                .id(track.id)
                .transition(changeTransition)
            if abs(displacement) >= 12 {
                let intent: SongDirection = displacement < 0 ? .next : .previous
                Label(intent.title, systemImage: intent == .next ? "arrow.up" : "arrow.down")
                    .font(.subheadline.bold())
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.black.opacity(0.65), in: Capsule())
                    .frame(maxHeight: .infinity, alignment: intent == .next ? .bottom : .top)
                    .padding(.vertical, 6)
                    .transition(.opacity)
            }
        }
        .frame(width: side, height: side)
        .animation(reduceMotion ? .easeOut(duration: 0.12) : .smooth(duration: 0.33), value: track.id)
        .clipped()
        .shadow(color: .black.opacity(0.3), radius: 18, y: 10)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .updating($touching) { _, active, _ in active = true }
                .onChanged { value in
                    if origin == nil { origin = track.id }
                    travel.record(value.translation)
                }
                .onEnded { value in
                    var path = travel
                    path.record(value.translation)
                    let sameTrack = origin == nil || origin == track.id
                    reset()
                    guard sameTrack else { return }
                    switch path.outcome(projected: value.predictedEndTranslation, side: side) {
                    case .lyrics: showLyrics()
                    case .change(let value): changeSong(value)
                    case .ignore: break
                    }
                }
        )
        .onChange(of: touching) { _, active in
            if !active && origin != nil { reset() }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(track.title) 封面")
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("点按查看歌词，上下轻扫切歌")
        .accessibilityAction { showLyrics() }
        .accessibilityAction(named: "下一首") { changeSong(.next) }
        .accessibilityAction(named: "上一首") { changeSong(.previous) }
    }

    private func reset() {
        origin = nil
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) {
            travel = CoverTravel()
        }
    }
}
