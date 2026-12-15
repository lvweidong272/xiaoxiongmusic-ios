import Foundation

enum PlayerMotion {
    static let response = 0.34
    static let damping = 0.62

    static func scale(pressed: Bool, reduced: Bool, target: CGFloat = 0.94) -> CGFloat {
        guard pressed, !reduced else { return 1 }
        return min(0.96, max(0.93, target))
    }
}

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

extension CoverTravel {
    /// Rubber-band motion follows a finger closely, then eases toward a hard limit.
    func displacement(side: CGFloat) -> CGFloat {
        let y = translation.height
        guard side > 0, abs(y) > abs(translation.width) * 1.3 else { return 0 }
        return y / (1.45 + abs(y) / (side * 0.24))
    }

    static func horizontalSwipe(_ distance: CGSize, projected: CGSize) -> SongDirection? {
        let dx = distance.width
        guard abs(dx) > abs(distance.height) * 1.5, abs(dx) >= 24 else { return nil }
        let flick = projected.width.sign == dx.sign && abs(projected.width) >= 105
            && abs(projected.width) > abs(projected.height) * 1.5
        guard abs(dx) >= 54 || flick else { return nil }
        return dx < 0 ? .next : .previous
    }
}

struct LyricFocus {
    static let fontSize: CGFloat = 22
    static let lineSpacing: CGFloat = 7
    static let duration = 0.36
    static let activeScale: CGFloat = 1.04
    let opacity: Double
    let scale: CGFloat

    init(index: Int, current: Int?, browsing: Bool, reduceMotion: Bool) {
        let distance = abs(index - (current ?? 0))
        let strength = 1 / Double(max(1, distance))
        opacity = current == index ? 1 : browsing ? 0.78 : 0.36 + 0.04 * strength
        scale = !reduceMotion && current == index ? Self.activeScale : 1
    }
}

/// Two hues in turns. The UI supplies saturation and brightness for readable text.
struct ArtworkPalette: Equatable, Sendable {
    let primary: Double
    let secondary: Double

    // Keep both ends of the full-screen gradient on one hue. A little
    // warmth in reds and a lower blue value keep highlights legible.
    var backgroundHue: Double { primary < 0.035 ? primary + 0.025 : primary }
    var saturation: Double { primary < 0.14 || primary > 0.93 ? 0.43 : 0.27 }
    var brightness: Double { primary < 0.14 || primary > 0.93 ? 0.32 : 0.25 }

    static func fallback(for id: UUID) -> Self {
        // Swift's hashValue has a per-process salt. Mix every digit instead.
        let seed = id.uuidString.utf8.reduce(UInt32(2166136261)) { ($0 ^ UInt32($1)) &* 16777619 }
        let hue = Double(seed % 360) / 360
        return Self(primary: hue, secondary: (hue + 0.19).truncatingRemainder(dividingBy: 1))
    }

    /// A small RGBA thumbnail, in sRGB with premultiplied alpha. Weight hue bins
    /// by chroma so neutral borders and shadows don't overwhelm the illustration.
    static func sample(rgba: [UInt8], for id: UUID) -> Self {
        guard rgba.count.isMultiple(of: 4) else { return fallback(for: id) }
        var bins = [Int](repeating: 0, count: 36)
        for i in stride(from: 0, to: rgba.count, by: 4) where rgba[i + 3] >= 128 {
            let r = Int(rgba[i]), g = Int(rgba[i + 1]), b = Int(rgba[i + 2])
            let peak = max(r, g, b)
            let chroma = peak - min(r, g, b)
            guard chroma >= 20, peak >= 42 else { continue }
            let sector: Double
            if peak == r { sector = Double(g - b) / Double(chroma) }
            else if peak == g { sector = 2 + Double(b - r) / Double(chroma) }
            else { sector = 4 + Double(r - g) / Double(chroma) }
            let bin = (Int((sector * 6).rounded()) + 36) % 36
            // Prefer broad fields of midtone colour over small neon highlights.
            bins[bin] += min(145, chroma) + min(peak, 255 - peak) / 3
        }
        guard let first = bins.indices.max(by: { bins[$0] < bins[$1] }), bins[first] > 0 else {
            return fallback(for: id)
        }
        let accents = bins.indices.filter {
            let d = abs($0 - first)
            return min(d, 36 - d) >= 5 && bins[$0] * 16 >= bins[first]
        }
        let second = accents.max(by: { bins[$0] < bins[$1] }) ?? (first + 7) % 36
        return Self(primary: Double(first) / 36, secondary: Double(second) / 36)
    }
}
