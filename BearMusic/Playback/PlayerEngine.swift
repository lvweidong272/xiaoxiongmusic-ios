import AVFoundation
import Combine
import Foundation

/// Hand the newly opened decoder to the main actor exactly once. All playback
/// operations, including prepareToPlay(), happen there after the handoff.
private struct OpenedAudio: @unchecked Sendable {
    let player: AVAudioPlayer

    init?(url: URL) {
        guard url.isFileURL, let player = try? AVAudioPlayer(contentsOf: url),
              player.duration.isFinite, player.duration > 0 else { return nil }
        self.player = player
    }
}

@MainActor
private final class AudioItem {
    let id: UUID
    let url: URL
    let stream: StreamPlayer?
    var player: AVAudioPlayer?
    var task: Task<Void, Never>?

    init(_ track: Track, url: URL) {
        id = track.id
        self.url = url
        stream = StreamPolicy.accepts(url) ? StreamPlayer(url: url) : nil
    }

    func matches(_ track: Track, _ url: URL) -> Bool {
        id == track.id && self.url == url
    }

    deinit { task?.cancel() }
}

@MainActor
final class PlayerEngine: NSObject, ObservableObject {
    @Published private(set) var current: Track?
    @Published private(set) var isPlaying = false
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var waveform: [Float] = []
    @Published private(set) var wantsPlayback = false
    private(set) var waveformError: String?

    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?
    var onEnded: (() -> Void)?
    var onPlaybackChange: ((Bool) -> Void)?
    var onStreamFailure: ((Track, URL, Double) -> Void)?
    var onFileFailure: ((Track, URL, Double) -> Void)?
    var onFeedback: ((Track, Bool, Bool) -> Void)?
    var feedbackState: ((Track) -> (liked: Bool, disliked: Bool))?

    private let session = AVAudioSession.sharedInstance()
    private let controls = NowPlayingController()
    private let waveforms = WaveformStore()
    private var active: AudioItem?
    private var next: AudioItem?
    private var waveformTask: Task<Void, Never>?
    private var timer: AnyCancellable?
    private var notifications = Set<AnyCancellable>()
    private var sessionActive = false
    private var resumeAfterInterruption = false

    override init() {
        super.init()
        observeSession()
    }

    deinit { waveformTask?.cancel() }

    func play(_ track: Track, url: URL, startAt: Double = 0, autoplay: Bool = true) {
        // Promote even an in-flight preload. Identity checks keep old completions
        // from replacing a newer selection, including rapid A → B → A changes.
        let item: AudioItem
        if let next, next.matches(track, url) {
            item = next
            self.next = nil
        } else {
            cancelPreload()
            item = AudioItem(track, url: url)
        }

        let reuseWaveform = active?.id == track.id && !waveform.isEmpty
        retireCurrent()
        active = item
        current = track
        errorMessage = nil
        wantsPlayback = autoplay
        resumeAfterInterruption = false
        duration = track.duration.isFinite ? max(0, track.duration) : 0
        elapsed = bounded(startAt)
        isLoading = item.stream == nil ? item.player == nil : autoplay
        waveformError = nil
        if !reuseWaveform { waveform = [] }
        if !autoplay { deactivateSession() }
        if let stream = item.stream {
            if autoplay {
                start(stream)
            } else {
                stream.pause()
                updateNowPlaying()
            }
        } else if let player = item.player {
            install(player)
        } else if item.url.isFileURL {
            updateNowPlaying()
            if item.task == nil { open(item) }
        } else {
            fail("仅支持本地音频或 HTTPS 音频直链。")
        }
    }

    func toggle() {
        if wantsPlayback { pause() } else { resume() }
    }

    func resume() {
        guard let active, !isPlaying else { return }
        resumeAfterInterruption = false
        wantsPlayback = true
        errorMessage = nil
        if let stream = active.stream {
            start(stream)
        } else if let player = active.player {
            start(player)
        } else if !active.url.isFileURL {
            fail("仅支持本地音频或 HTTPS 音频直链。")
        } else if active.task == nil {
            // Retry a file that was temporarily unavailable.
            isLoading = true
            open(active)
        }
    }

    func pause() {
        wantsPlayback = false
        resumeAfterInterruption = false
        capturePositionAndStop()
        deactivateSession()
        updateNowPlaying()
    }

    func seek(to seconds: Double) {
        guard active != nil, seconds.isFinite else { return }
        // During an asynchronous open, install() applies the latest position.
        elapsed = bounded(seconds)
        if let stream = active?.stream {
            if wantsPlayback, duration > 0, elapsed >= duration {
                stream.cancel()
                completePlayback()
                return
            }
            if wantsPlayback { stream.seek(to: elapsed) }
        } else if let player = active?.player {
            if isPlaying && elapsed >= duration {
                player.stop()
                finish(player, successfully: true)
                return
            }
            player.currentTime = elapsed
            // The user can scrub back while an EOF callback is already queued.
            if isPlaying && !player.isPlaying && !player.play() {
                failFile("无法继续播放这首歌曲，请重试。")
                return
            }
        }
        updateNowPlaying()
    }

    func stop() {
        wantsPlayback = false
        resumeAfterInterruption = false
        cancelPreload()
        retireCurrent()
        controls.clear()
        deactivateSession()
        current = nil
        isLoading = false
        duration = 0
        elapsed = 0
        waveform = []
        waveformError = nil
        errorMessage = nil
    }

    func clearError() { errorMessage = nil }

    /// Artwork and tags may finish loading after the audio has started.
    func refreshMetadata(_ track: Track) {
        guard current?.id == track.id else { return }
        current = track
        if duration == 0, let known = StreamPolicy.validDuration(track.duration) {
            duration = known
            elapsed = bounded(elapsed)
        }
        updateNowPlaying(refreshMetadata: true)
    }

    /// Decode the completed local copy without replacing an in-flight stream.
    func supplyWaveform(for track: Track, url: URL) {
        guard url.isFileURL, let active, active.id == track.id else { return }
        loadWaveform(for: active, url: url)
    }

    func preload(_ track: Track, url: URL) {
        guard next?.matches(track, url) != true else { return }
        cancelPreload()
        guard url.isFileURL || StreamPolicy.accepts(url), active?.id != track.id else { return }
        let item = AudioItem(track, url: url)
        next = item
        // A manual skip may promote this decoder immediately, before it opens.
        if item.stream != nil { warmNextIfPlaying() } else { open(item) }
    }

    func cancelPreload() {
        next?.task?.cancel()
        next?.player?.stop()
        next?.stream?.cancel()
        next = nil
    }

    func removeWaveformCache(for track: Track) {
        if current?.id == track.id {
            waveformTask?.cancel()
            waveform = []
        }
        Task { [waveforms] in await waveforms.remove(track.id) }
    }

    private func loadWaveform(for item: AudioItem, url: URL) {
        waveformTask?.cancel()
        waveformError = nil
        waveformTask = Task(priority: .userInitiated) { [weak self, waveforms] in
            do {
                let samples = try await waveforms.samples(for: item.id, at: url)
                guard !Task.isCancelled, let self, self.active === item else { return }
                self.waveform = samples
                if samples.isEmpty { self.waveformError = "No PCM frames" }
            } catch {
                guard !Task.isCancelled, let self, self.active === item else { return }
                self.waveformError = error.localizedDescription
            }
        }
    }

    private func open(_ item: AudioItem) {
        let url = item.url
        item.task = Task.detached(priority: .userInitiated) { [weak self, weak item] in
            guard !Task.isCancelled else { return }
            let audio = OpenedAudio(url: url)
            guard !Task.isCancelled, let item else { return }
            await self?.didOpen(audio, for: item)
        }
    }

    private func didOpen(_ audio: OpenedAudio?, for item: AudioItem) {
        item.task = nil
        guard item === active || item === next else { return }
        item.player = audio?.player
        if item === active {
            guard let player = item.player else {
                failFile("无法打开这首歌的本地文件，可能已移除或损坏。")
                return
            }
            install(player)
        } else if item.player == nil {
            cancelPreload()
        } else {
            warmNextIfPlaying()
        }
    }

    private func warmNextIfPlaying() {
        // prepareToPlay activates an audio session even without play().
        guard isPlaying, sessionActive else { return }
        if let player = next?.player, !player.prepareToPlay() { cancelPreload() }
        next?.stream?.preload()
    }

    private func install(_ player: AVAudioPlayer) {
        player.delegate = self
        duration = player.duration
        elapsed = bounded(elapsed)
        isLoading = false
        // Only analyze a file after the active decoder has opened it. A retry
        // uses this same path and never races an earlier failed analysis.
        if waveform.isEmpty, let active { loadWaveform(for: active, url: active.url) }
        if wantsPlayback {
            start(player)
        } else {
            player.currentTime = elapsed
            updateNowPlaying()
        }
    }

    private func activateSession() -> Bool {
        do {
            if !sessionActive {
                try session.setCategory(.playback, mode: .default, policy: .longFormAudio, options: [])
                try session.setActive(true)
                sessionActive = true
            }
            return true
        } catch {
            fail("暂时无法启用音频输出，请稍后重试。")
            return false
        }
    }

    private func start(_ stream: StreamPlayer) {
        guard activateSession() else { return }
        if duration > 0, elapsed >= duration { elapsed = 0 }
        isLoading = true
        controls.connect(to: self)
        updateNowPlaying()
        stream.start(at: elapsed, duration: duration) { [weak self, weak stream] event in
            guard let self, let stream, self.active?.stream === stream, self.wantsPlayback else { return }
            switch event {
            case .buffering:
                self.elapsed = self.bounded(stream.position())
                self.isLoading = true
                self.setPlaying(false)
            case .playing:
                self.elapsed = self.bounded(stream.position())
                self.isLoading = false
                let started = !self.isPlaying
                self.setPlaying(true)
                if started { self.warmNextIfPlaying() }
            case .duration(let seconds):
                self.duration = seconds
                self.elapsed = self.bounded(self.elapsed)
            case .ended:
                if self.duration == 0 { self.duration = stream.position() }
                self.completePlayback()
                return
            case .failed:
                guard let track = self.current, let url = self.active?.url else { return }
                self.elapsed = self.bounded(stream.position())
                self.fail("播放连接已中断，请检查网络或刷新歌曲地址。")
                self.onStreamFailure?(track, url, self.elapsed)
                return
            }
            self.updateNowPlaying()
        }
    }

    private func start(_ player: AVAudioPlayer) {
        guard activateSession() else { return }

        if elapsed >= duration { elapsed = 0 }
        player.currentTime = elapsed
        guard player.play() else {
            failFile("无法播放这首歌曲，请重试。")
            return
        }
        controls.connect(to: self)
        setPlaying(true)
        updateNowPlaying()
        warmNextIfPlaying()
    }

    private func finish(_ player: AVAudioPlayer, successfully: Bool) {
        guard player === active?.player, wantsPlayback, isPlaying, !player.isPlaying else { return }
        guard successfully else {
            failFile("音频播放意外中止，请检查文件。")
            return
        }
        completePlayback()
    }

    private func completePlayback() {
        wantsPlayback = false
        isLoading = false
        elapsed = duration
        setPlaying(false)
        updateNowPlaying()
        onEnded?()
        // A synchronous queue advance can reuse the active audio session.
        if !wantsPlayback { deactivateSession() }
    }

    // Only a failed file/decoder may advance the queue. Pausing, a rejected
    // audio session and a cold launch in the paused state must leave it alone.
    private func failFile(_ message: String) {
        let requested = wantsPlayback
        let item = active
        fail(message)
        guard requested, let item, let track = current, item.url.isFileURL else { return }
        let position = elapsed
        Task { @MainActor [weak self] in
            guard let self, self.active === item, self.errorMessage != nil else { return }
            self.onFileFailure?(track, item.url, position)
        }
    }

    private func fail(_ message: String) {
        wantsPlayback = false
        resumeAfterInterruption = false
        isLoading = false
        errorMessage = message
        capturePositionAndStop()
        active?.player?.delegate = nil
        active?.player = nil
        deactivateSession()
        updateNowPlaying()
    }

    private func bounded(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return 0 }
        return duration > 0 ? min(value, duration) : value
    }

    private func capturePositionAndStop() {
        if let stream = active?.stream {
            if isPlaying || isLoading { elapsed = bounded(stream.position()) }
            stream.pause()
            isLoading = false
        }
        if let player = active?.player {
            if isPlaying { elapsed = bounded(player.currentTime) }
            // stop releases the hardware. start() restores the captured position.
            player.stop()
        }
        setPlaying(false)
    }

    private func retireCurrent() {
        waveformTask?.cancel()
        waveformTask = nil
        active?.task?.cancel()
        active?.player?.delegate = nil
        capturePositionAndStop()
        active?.stream?.cancel()
        active = nil
    }

    private func setPlaying(_ playing: Bool) {
        guard playing != isPlaying else { return }
        isPlaying = playing
        if playing {
            timer = Timer.publish(every: 0.2, on: .main, in: .common)
                .autoconnect()
                .sink { [weak self] _ in
                    guard let self else { return }
                    if let player = self.active?.player, player.isPlaying {
                        self.elapsed = self.bounded(player.currentTime)
                    } else if let stream = self.active?.stream {
                        self.elapsed = self.bounded(stream.position())
                    }
                }
        } else {
            timer = nil
        }
        onPlaybackChange?(playing)
    }

    private func updateNowPlaying(refreshMetadata: Bool = false) {
        guard let current else { return }
        refreshFeedback()
        controls.update(track: current, elapsed: elapsed, duration: duration, isPlaying: isPlaying,
                        refreshMetadata: refreshMetadata)
    }

    func refreshFeedback() {
        guard let current, let state = feedbackState?(current) else { return }
        controls.updateFeedback(liked: state.liked, disliked: state.disliked)
    }

    private func deactivateSession() {
        next?.player?.stop()
        next?.stream?.cancel()
        guard sessionActive else { return }
        sessionActive = false
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func observeSession() {
        let center = NotificationCenter.default
        center.publisher(for: AVAudioSession.interruptionNotification, object: session)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.interruption($0) }
            .store(in: &notifications)
        center.publisher(for: AVAudioSession.routeChangeNotification, object: session)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] event in
                let raw = event.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                if raw == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                    self?.pause()
                }
            }
            .store(in: &notifications)
        center.publisher(for: AVAudioSession.mediaServicesWereResetNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.sessionActive = false
                self.cancelPreload()
                if let track = self.current, let url = self.active?.url {
                    self.play(track, url: url, startAt: self.elapsed, autoplay: false)
                }
            }
            .store(in: &notifications)
    }

    private func interruption(_ event: Notification) {
        guard let raw = event.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            let wasPlaying = wantsPlayback
            sessionActive = false
            pause()
            resumeAfterInterruption = wasPlaying
        case .ended:
            guard resumeAfterInterruption else { return }
            resumeAfterInterruption = false
            let options = event.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            if AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
                resume()
            }
        @unknown default:
            break
        }
    }
}

extension PlayerEngine: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self, weak player] in
            guard let player else { return }
            self?.finish(player, successfully: flag)
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor [weak self, weak player] in
            guard let self, let player, player === self.active?.player else { return }
            self.failFile("音频解码失败，请检查文件。")
        }
    }
}
