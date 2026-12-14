import Combine
import MediaPlayer
import UIKit

@MainActor
final class NowPlayingController {
    private var commands = [AnyCancellable]()
    private var info = [String: Any]()
    private var trackID: UUID?
    private var artworkTask: Task<Void, Never>?

    // Connect only after playback succeeds. Restoring a paused queue on launch
    // must leave the system's current music app in control.
    func connect(to engine: PlayerEngine) {
        guard commands.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        bind(center.playCommand, to: engine) { player, _ in player.resume() }
        bind(center.pauseCommand, to: engine) { player, _ in player.pause() }
        bind(center.togglePlayPauseCommand, to: engine) { player, _ in player.toggle() }
        bind(center.previousTrackCommand, to: engine) { player, _ in player.onPrevious?() }
        bind(center.nextTrackCommand, to: engine) { player, _ in player.onNext?() }
        bind(center.changePlaybackPositionCommand, to: engine) { player, position in
            if let position { player.seek(to: position) }
        }
        if engine.onFeedback != nil {
            bindFeedback(center.likeCommand, like: true, to: engine)
            bindFeedback(center.dislikeCommand, like: false, to: engine)
        }
    }

    private func bindFeedback(_ command: MPFeedbackCommand, like: Bool, to engine: PlayerEngine) {
        let token = command.addTarget { @Sendable [weak engine] event in
            guard let engine, let feedback = event as? MPFeedbackCommandEvent else { return .noSuchContent }
            let selected = !feedback.isNegative
            Task { @MainActor in
                guard let item = engine.current else { return }
                engine.onFeedback?(item, like, selected)
            }
            return .success
        }
        command.localizedTitle = like ? "喜欢" : "少推荐"
        command.isEnabled = true
        commands.append(AnyCancellable { command.removeTarget(token) })
    }

    func updateFeedback(liked: Bool, disliked: Bool) {
        guard !commands.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        if center.likeCommand.isActive != liked { center.likeCommand.isActive = liked }
        if center.dislikeCommand.isActive != disliked { center.dislikeCommand.isActive = disliked }
    }

    private func bind(_ command: MPRemoteCommand, to engine: PlayerEngine,
                      action: @escaping @MainActor @Sendable (PlayerEngine, Double?) -> Void) {
        let token = command.addTarget { @Sendable [weak engine] event in
            guard let engine else { return .noSuchContent }
            let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime
            Task { @MainActor in
                guard engine.current != nil else { return }
                action(engine, position)
            }
            return .success
        }
        commands.append(AnyCancellable { command.removeTarget(token) })
        command.isEnabled = true
    }

    func update(track: Track, elapsed: Double, duration: Double, isPlaying: Bool,
                refreshMetadata: Bool = false) {
        guard !commands.isEmpty else { return }
        if trackID != track.id || refreshMetadata {
            trackID = track.id
            info = [
                MPMediaItemPropertyTitle: track.title,
                MPMediaItemPropertyArtist: track.artist,
                MPMediaItemPropertyAlbumTitle: track.album,
                MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
                MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0
            ]
            loadArtwork(for: track)
        }
        // iOS extrapolates elapsed time from the rate between transport events.
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        } else {
            info.removeValue(forKey: MPMediaItemPropertyPlaybackDuration)
        }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func loadArtwork(for track: Track) {
        artworkTask?.cancel()
        let url = LibraryFiles.artworkURL(for: track)
        artworkTask = Task.detached(priority: .utility) { [weak self] in
            guard let data = try? Data(contentsOf: url), !Task.isCancelled else { return }
            await self?.installArtwork(data, for: track.id)
        }
    }

    private func installArtwork(_ data: Data, for id: UUID) {
        guard !Task.isCancelled, trackID == id, let image = UIImage(data: data) else { return }
        info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { @Sendable size in
            guard size.width > 0, size.height > 0 else { return image }
            return image.preparingThumbnail(of: size) ?? image
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func clear() {
        guard !commands.isEmpty else { return }
        artworkTask?.cancel()
        artworkTask = nil
        updateFeedback(liked: false, disliked: false)
        commands.removeAll()
        trackID = nil
        info.removeAll()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }
}
