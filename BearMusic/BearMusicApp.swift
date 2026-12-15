import SwiftUI
#if canImport(UIKit)
import UIKit

@MainActor
final class DownloadAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == DownloadSession.identifier else { completionHandler(); return }
        MusicStore.shared.downloads.handleEvents(completionHandler)
    }
}
#endif

@main
struct BearMusicApp: App {
    #if canImport(UIKit)
    @UIApplicationDelegateAdaptor(DownloadAppDelegate.self) private var delegate
    #endif
    @StateObject private var store = MusicStore.shared
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            AppNavigation()
                .environmentObject(store)
                .onOpenURL { store.stageSourceFile($0) }
                .preferredColorScheme(.dark)
                .tint(.paper)
        }
        .onChange(of: phase) { _, phase in
            if phase == .background { store.savePosition() }
        }
    }
}
