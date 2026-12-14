import AVKit
import SwiftUI

struct ArtworkView: View {
    let track: Track
    var thumbnail = false
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Color.clear.overlay { Image(uiImage: image).resizable().scaledToFill() }
            } else {
                let variants: [[Color]] = [
                    [.indigo, .purple, .berry], [.cyan, .indigo, .midnight],
                    [.orange, .pink, .purple], [.polarMint, .blue, .indigo]
                ]
                let colors = variants[Int(track.id.uuid.0) % variants.count]
                LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
                    .overlay {
                        Image(systemName: "music.note")
                            .resizable().scaledToFit()
                            .foregroundStyle(.white.opacity(0.86))
                            .padding(thumbnail ? 13 : 96)
                    }
            }
        }
        .clipped()
        .accessibilityHidden(true)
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
