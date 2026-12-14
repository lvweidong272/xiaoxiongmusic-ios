import AVFoundation
import Combine

/// One stream per selection. Network callbacks and user actions meet on the
/// main actor. Each replacement creates a fresh item and invalidates all
/// callbacks from the old decoder, including pending seeks.
@MainActor
final class StreamPlayer {
    enum Event {
        case buffering, playing, ended, failed
        case duration(Double)
    }

    private let url: URL
    private var player: AVPlayer?
    private var policy = StreamPolicy(startAt: 0, duration: 0)
    private var observer: ((Event) -> Void)?
    private var subscriptions = Set<AnyCancellable>()
    private var retry: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var seeking: UUID?
    private var didRequestPlay = false
    private var preloading = false
    private var didPreroll = false

    init(url: URL) { self.url = url }

    deinit {
        watchdog?.cancel()
        retry?.cancel()
    }

    func preload() {
        guard player == nil, observer == nil else { return }
        preloading = true
        open()
    }

    func start(at position: Double, duration: Double, onEvent: @escaping (Event) -> Void) {
        guard observer == nil else { return }
        observer = onEvent
        policy = StreamPolicy(startAt: position, duration: duration)
        preloading = false
        if let player, player.status != .failed, player.currentItem?.status != .failed {
            player.cancelPendingPrerolls()
            player.currentItem?.preferredForwardBufferDuration = 0
            // A paused player retains its old head. Moving to zero while
            // paused must rewind it, just like a nonzero seek.
            if policy.position == 0, player.currentTime().seconds > 0 {
                policy.seek(to: 0)
            }
            update(player)
        } else {
            open()
        }
    }

    func seek(to seconds: Double) {
        guard observer != nil, seconds.isFinite else { return }
        policy.seek(to: seconds)
        if let player {
            watchdog?.cancel()
            watchdog = nil
            seeking = nil
            player.currentItem?.cancelPendingSeeks()
            didRequestPlay = false
            player.pause()
            update(player)
        }
    }

    func position() -> Double {
        if let player, didRequestPlay, seeking == nil {
            policy.record(player.currentTime().seconds)
        }
        return policy.position
    }

    func pause() {
        observer = nil
        preloading = false
        retry?.cancel()
        retry = nil
        watchdog?.cancel()
        watchdog = nil
        seeking = nil
        didRequestPlay = false
        player?.pause()
        player?.cancelPendingPrerolls()
        player?.currentItem?.cancelPendingSeeks()
    }

    func cancel() {
        pause()
        discardDecoder()
    }

    private func discardDecoder() {
        subscriptions.removeAll()
        didPreroll = false
        didRequestPlay = false
        seeking = nil
        watchdog?.cancel()
        watchdog = nil
        player?.pause()
        player?.cancelPendingPrerolls()
        player?.currentItem?.cancelPendingSeeks()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }

    private func open() {
        discardDecoder()
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = preloading ? 4 : 0
        let player = AVPlayer(playerItem: item)
        self.player = player
        player.automaticallyWaitsToMinimizeStalling = true
        let refresh: () -> Void = { [weak self, weak player] in
            guard let self, let player, player === self.player else { return }
            self.update(player)
        }
        item.publisher(for: \.status).receive(on: DispatchQueue.main)
            .sink { _ in refresh() }.store(in: &subscriptions)
        item.publisher(for: \.duration).receive(on: DispatchQueue.main)
            .sink { _ in refresh() }.store(in: &subscriptions)
        player.publisher(for: \.status).receive(on: DispatchQueue.main)
            .sink { _ in refresh() }.store(in: &subscriptions)
        player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main)
            .sink { _ in refresh() }.store(in: &subscriptions)
        observe(AVPlayerItem.didPlayToEndTimeNotification, item: item) { stream in stream.finishIfCurrent() }
        observe(AVPlayerItem.failedToPlayToEndTimeNotification, item: item) { stream in stream.recover() }
        observe(AVPlayerItem.playbackStalledNotification, item: item) { stream in
            if stream.player?.timeControlStatus != .playing { stream.buffering() }
        }
        update(player)
    }

    private func observe(_ name: Notification.Name, item: AVPlayerItem,
                         perform: @escaping (StreamPlayer) -> Void) {
        NotificationCenter.default.publisher(for: name, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] _ in
                guard let self, let item, item === self.player?.currentItem else { return }
                perform(self)
            }
            .store(in: &subscriptions)
    }

    private func update(_ player: AVPlayer) {
        guard let item = player.currentItem else { return }
        if item.status == .failed || player.status == .failed {
            recover()
            return
        }
        let ready = player.status == .readyToPlay && item.status == .readyToPlay
        if preloading {
            // AVPlayer requires a ready decoder at rate zero for preroll.
            if ready && !didPreroll && player.rate == 0 {
                didPreroll = true
                player.preroll(atRate: 1, completionHandler: nil)
            }
            return
        }
        guard let observer else { return }
        if let duration = StreamPolicy.validDuration(item.duration.seconds), duration != policy.duration {
            policy.updateDuration(duration)
            observer(.duration(duration))
        }
        guard ready, seeking == nil else {
            buffering()
            return
        }
        if let target = policy.pendingSeek {
            let request = UUID()
            seeking = request
            buffering()
            let time = CMTime(seconds: target, preferredTimescale: 600)
            let tolerance = CMTime(seconds: 0.1, preferredTimescale: 600)
            player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance) {
                [weak self, weak player] finished in
                Task { @MainActor in
                    guard let self, let player, self.player === player,
                          self.seeking == request, self.observer != nil else { return }
                    self.seeking = nil
                    guard finished else {
                        self.recover()
                        return
                    }
                    self.policy.didSeek()
                    self.update(player)
                }
            }
            return
        }
        if !didRequestPlay {
            didRequestPlay = true
            player.play()
        }
        if player.timeControlStatus == .playing {
            watchdog?.cancel()
            watchdog = nil
            observer(.playing)
        } else {
            buffering()
        }
    }

    private func buffering() {
        guard let observer, watchdog == nil else { return }
        observer(.buffering)
        // AVPlayer normally resumes automatically. Rebuild only if it has
        // stopped making progress, including when a seek never completes.
        watchdog = Task { [weak self] in
            do { try await Task.sleep(for: StreamPolicy.timeout) } catch { return }
            guard let self, !Task.isCancelled else { return }
            if let player = self.player, player.timeControlStatus == .playing, self.seeking == nil {
                self.update(player)
            } else {
                self.recover(timedOut: true)
            }
        }
    }

    private func recover(timedOut: Bool = false) {
        guard let observer else {
            discardDecoder()
            return
        }
        let status = player?.currentItem?.errorLog()?.events.last?.errorStatusCode
        let invalidLink = status.map { [400, 401, 403, 404, 410, 415].contains($0) } ?? false
        let invalidMedia = (player?.currentItem?.error as? AVError).map {
            [.fileFormatNotRecognized, .fileFailedToParse, .decoderNotFound].contains($0.code)
        } ?? false
        // A failed AVPlayerItem can already report an invalid or reset
        // playback head. Preserve the last clock sample in that case.
        if let player, player.currentTime().seconds > 0 { _ = position() }
        discardDecoder()
        guard !timedOut, !invalidMedia, !invalidLink, let delay = policy.retryDelay() else {
            self.observer = nil
            observer(.failed)
            return
        }
        observer(.buffering)
        retry = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled, self.observer != nil else { return }
            self.retry = nil
            self.open()
        }
    }

    private func finishIfCurrent() {
        guard let observer, let player, didRequestPlay, seeking == nil,
              player.timeControlStatus != .playing else { return }
        let current = position()
        if let end = StreamPolicy.validDuration(player.currentItem?.duration.seconds ?? 0),
           end - current > 0.5 { return }
        cancel()
        observer(.ended)
    }
}
