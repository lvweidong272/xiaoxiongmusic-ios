import Foundation
import SwiftUI

struct PlayerPressStyle: ButtonStyle {
    var haptic = false
    var pressedScale: CGFloat = 0.94
    var medium = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(PlayerMotion.scale(pressed: configuration.isPressed, reduced: reduceMotion, target: pressedScale))
            .opacity(configuration.isPressed ? 0.72 : 1)
            .animation(reduceMotion ? nil : MusicStyle.spring,
                       value: configuration.isPressed)
            .sensoryFeedback(.impact(weight: medium ? .medium : .light), trigger: configuration.isPressed) { _, pressed in
                haptic && pressed
            }
    }
}

struct PlayerCover: View {
    let track: Track
    let artwork: PlayerArtwork?
    let palette: ArtworkPalette
    let playing: Bool
    let side: CGFloat
    let direction: SongDirection
    let showLyrics: () -> Void
    let changeSong: (SongDirection) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var touching = false
    @State private var travel = CoverTravel()
    @State private var origin: UUID?

    private var displacement: CGFloat { travel.displacement(side: side) }

    private var scale: CGFloat {
        guard !reduceMotion else { return 1 }
        let resting: CGFloat = playing ? 1 : 0.974
        return resting - min(0.035, abs(displacement) / max(1, side) * 0.18)
    }

    private var changeTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        let distance = max(42, side * 0.32) * direction.sign
        return .asymmetric(
            insertion: .offset(y: -distance).combined(with: .scale(scale: 0.93)).combined(with: .opacity),
            removal: .offset(y: distance).combined(with: .scale(scale: 0.97)).combined(with: .opacity)
        )
    }

    var body: some View {
        ZStack {
            let shape = RoundedRectangle(cornerRadius: min(17, side * 0.1), style: .continuous)
            CoverImage(image: artwork?.image, palette: palette)
                .animation(reduceMotion ? nil : .easeIn(duration: 0.17), value: artwork?.trackID)
                .frame(width: side, height: side)
                .clipShape(shape)
                .scaleEffect(scale)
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
        .animation(reduceMotion ? nil : MusicStyle.spring, value: track.id)
        .clipped()
        .shadow(color: .black.opacity(0.38), radius: 18, y: 10)
        .animation(reduceMotion ? nil : MusicStyle.spring, value: playing)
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
        withAnimation(reduceMotion ? nil : MusicStyle.spring) {
            travel = CoverTravel()
        }
    }
}
