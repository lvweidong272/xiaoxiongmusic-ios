import CarPlay
import Combine
import UIKit

/// Only registered by the optional CarPlay build. Both screens share the same player.
@MainActor
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private let store = MusicStore.shared
    private var controller: CPInterfaceController?
    private var changes: AnyCancellable?
    private let picks = CPListTemplate(title: "为你推荐", sections: [])
    private let favorites = CPListTemplate(title: "我喜欢", sections: [])
    private let all = CPListTemplate(title: "曲库", sections: [])

    private struct Catalog: Equatable {
        let tracks: [Track]
        let stats: [UUID: ListeningStats]
        let current: UUID?
    }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didConnect interfaceController: CPInterfaceController) {
        controller = interfaceController
        configure(picks, title: "推荐", icon: "sparkles")
        configure(favorites, title: "喜欢", icon: "heart.fill")
        configure(all, title: "曲库", icon: "music.note.list")
        favorites.emptyViewTitleVariants = ["还没有喜欢的歌"]
        favorites.emptyViewSubtitleVariants = ["在 iPhone 上点爱心添加喜欢的歌"]
        refresh()
        let tabs = CPTabBarTemplate(templates: [picks, favorites, all])
        interfaceController.setRootTemplate(tabs, animated: false, completion: nil)

        changes = store.$library
            .map { Catalog(tracks: $0.collection, stats: $0.stats, current: $0.queue.currentID) }
            .removeDuplicates()
            .combineLatest(store.player.$isPlaying.removeDuplicates())
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
    }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        changes = nil
        controller = nil
    }

    private func configure(_ list: CPListTemplate, title: String, icon: String) {
        list.tabTitle = title
        list.tabImage = UIImage(systemName: icon)
        list.emptyViewTitleVariants = ["曲库是空的"]
        list.emptyViewSubtitleVariants = ["请先在 iPhone 上导入歌曲"]
    }

    private func refresh() {
        let library = store.library
        let songs = library.collection
        let ranked = RecommendationEngine.rank(songs, stats: library.stats)
        display(ranked.map(\.track), in: picks)
        display(songs.reversed().filter(library.isFavorite), in: favorites)
        display(Array(songs.reversed()), in: all)
    }

    private func display(_ tracks: [Track], in list: CPListTemplate) {
        let rows = tracks.prefix(CPListTemplate.maximumItemCount).map { track in
            let item = CPListItem(text: track.title, detailText: track.artist)
            item.isPlaying = store.player.current?.id == track.id && store.player.isPlaying
            item.handler = { [weak self] _, done in
                defer { done() }
                guard let self, let controller = self.controller,
                      self.store.library.track(track.id) != nil else { return }
                self.store.play(track, in: tracks)
                let nowPlaying = CPNowPlayingTemplate.shared
                if controller.topTemplate !== nowPlaying {
                    controller.pushTemplate(nowPlaying, animated: true, completion: nil)
                }
            }
            return item
        }
        list.updateSections(rows.isEmpty ? [] : [CPListSection(items: rows)])
    }
}
