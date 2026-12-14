import AVKit
import SwiftUI

struct ArtworkView: View {
    let track: Track
    var thumbnail = false
    @State private var image: UIImage?

    var body: some View {
        CoverImage(image: image, palette: .fallback(for: track.id))
            .task(id: track.id) {
                image = nil
                let url = LibraryFiles.artworkURL(for: track)
                let side: CGFloat = thumbnail ? 150 : 1024
                let result = await Task.detached(priority: thumbnail ? .medium : .userInitiated) { () -> UIImage? in
                    guard let data = try? Data(contentsOf: url), let image = UIImage(data: data) else { return nil }
                    return image.preparingThumbnail(of: CGSize(width: side, height: side)) ?? image
                }.value
                if !Task.isCancelled { image = result }
            }
    }
}

extension ArtworkPalette {
    var glow: Color { Color(hue: primary, saturation: 0.69, brightness: 0.96) }
    var accent: Color { Color(hue: secondary, saturation: 0.60, brightness: 0.88) }
}

struct CoverImage: View {
    let image: UIImage?
    let palette: ArtworkPalette

    var body: some View {
        ZStack {
            if let image {
                Color.clear.overlay { Image(uiImage: image).resizable().scaledToFill() }
            } else {
                LinearGradient(colors: [palette.glow, palette.accent, .midnight],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .overlay {
                        GeometryReader { geo in
                            Image(systemName: "music.note")
                                .resizable().scaledToFit().foregroundStyle(.white.opacity(0.85))
                                .padding(min(geo.size.width, geo.size.height) * 0.27)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
            }
        }
        .clipped()
        .accessibilityHidden(true)
    }
}

/// Decode and sample once, off the main actor. Keep the prepared image through
/// lyric switches. An artwork repair changes the revision without changing IDs.
final class PlayerArtwork {
    let trackID: UUID
    let image: UIImage?
    let palette: ArtworkPalette

    init(track: Track) {
        trackID = track.id
        let url = LibraryFiles.artworkURL(for: track)
        let original = (try? Data(contentsOf: url)).flatMap { UIImage(data: $0) }
        image = original?.preparingThumbnail(of: CGSize(width: 1024, height: 1024)) ?? original
        if let cgImage = image?.cgImage {
            palette = Self.sample(cgImage, id: track.id)
        } else {
            palette = .fallback(for: track.id)
        }
    }

    private static func sample(_ image: CGImage, id: UUID) -> ArtworkPalette {
        let side = 24
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: bytes.baseAddress, width: side, height: side,
                                          bitsPerComponent: 8, bytesPerRow: side * 4,
                                          space: space, bitmapInfo: info) else { return }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(side), height: CGFloat(side)))
        }
        return .sample(rgba: pixels, for: id)
    }
}

actor PlayerArtworkCache {
    static let shared = PlayerArtworkCache()
    private let entries = NSCache<NSString, PlayerArtwork>()

    private init() { entries.countLimit = 5 }

    func artwork(for track: Track, revision: Int) -> PlayerArtwork {
        let key = "\(track.id)-\(revision)" as NSString
        if let entry = entries.object(forKey: key) { return entry }
        let entry = PlayerArtwork(track: track)
        entries.setObject(entry, forKey: key)
        return entry
    }
}

struct PlayerAtmosphere: View {
    let palette: ArtworkPalette
    let playing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @State private var expanded = false

    private var breathing: Bool { playing && phase == .active && !reduceMotion }

    var body: some View {
        GeometryReader { geo in
            let span = max(geo.size.width, geo.size.height * 0.64)
            ZStack {
                Color.midnight
                RadialGradient(colors: [palette.glow.opacity(0.72), .clear],
                               center: UnitPoint(x: expanded ? 0.44 : 0.16, y: 0.22),
                               startRadius: 0, endRadius: span * (expanded ? 1.14 : 0.96))
                RadialGradient(colors: [palette.accent.opacity(0.58), .clear],
                               center: UnitPoint(x: 0.92, y: expanded ? 0.55 : 0.36),
                               startRadius: 0, endRadius: span * 0.9)
                LinearGradient(colors: [.black.opacity(0.32), .clear, .midnight.opacity(0.55),
                                        .black.opacity(0.66)], startPoint: .top, endPoint: .bottom)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.48), value: palette)
        }
        .allowsHitTesting(false)
        .task(id: breathing) {
            guard breathing else {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.7)) { expanded = false }
                return
            }
            while !Task.isCancelled {
                withAnimation(.easeInOut(duration: 6)) { expanded.toggle() }
                do { try await Task.sleep(for: .seconds(6)) } catch { return }
            }
        }
    }
}

struct AudioRouteButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .white.withAlphaComponent(0.75)
        picker.activeTintColor = UIColor(Color.polarMint)
        picker.prioritizesVideoDevices = false
        picker.accessibilityLabel = "选择音频输出"
        return picker
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}
