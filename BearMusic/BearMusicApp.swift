import SwiftUI

@main
struct BearMusicApp: App {
    @StateObject private var store = MusicStore.shared
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            PlayerScreen(player: store.player)
                .environmentObject(store)
                .preferredColorScheme(.dark)
                .tint(.polarMint)
        }
        .onChange(of: phase) { _, phase in
            if phase == .background { store.savePosition() }
        }
    }
}
