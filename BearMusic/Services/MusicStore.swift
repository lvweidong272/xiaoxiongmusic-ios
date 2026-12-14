import Combine
import Foundation

@MainActor
final class MusicStore: ObservableObject {
    static let shared = MusicStore()
    let player = PlayerEngine()
    @Published private(set) var library = MusicLibrary()
    @Published private(set) var lyrics = Lyrics()
    @Published private(set) var isImporting = false
    @Published var message: String?

    private let importer = AudioImporter()
    private var canWrite = true
    private var changingTrack = false
    private var lyricsTask: Task<Void, Never>?
    private var lastStart: Date?
    private var listened: TimeInterval = 0
    private var checkpoint: AnyCancellable?

    private init() {
        player.onNext = { [weak self] in self?.next() }
        player.onPrevious = { [weak self] in self?.previous() }
        player.onEnded = { [weak self] in self?.next(automatic: true) }
        player.onPlaybackChange = { [weak self] in self?.playbackChanged($0) }

        do {
            if let saved = try LibraryFiles.load() {
                library = saved
            } else {
                if let sample = try SampleSong.install() { library.add([sample]) }
                try LibraryFiles.save(library)
            }
            activate(autoplay: false)
        } catch {
            // Never replace an unreadable index with an empty one on launch.
            canWrite = false
            message = "无法读取或创建曲库。请检查设备空间，解锁后重新打开应用。原曲库会保留。"
        }

        checkpoint = Timer.publish(every: 30, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self, self.player.isPlaying else { return }
            self.savePosition()
        }
    }

    func play(_ track: Track, in collection: [Track]? = nil) {
        guard library.track(track.id) != nil else { return }
        let same = player.current?.id == track.id
        if !same { recordExit(completed: false) }
        library.select(track, in: collection)
        if same {
            if !player.isPlaying { player.resume() }
            updatePreload()
            savePosition()
        } else {
            activate()
        }
    }

    func previous() {
        recordExit(completed: false)
        library.previous()
        activate()
    }

    func next(automatic: Bool = false) {
        recordExit(completed: automatic)
        library.advance(automatic: automatic)
        activate()
    }

    func cycleMode() {
        switch library.queue.mode {
        case .loop: library.setMode(.shuffle)
        case .shuffle: library.setMode(.single)
        case .single: library.setMode(.loop)
        }
        updatePreload()
        savePosition()
    }

    func toggleFavorite(_ track: Track) {
        library.toggleFavorite(track)
        savePosition()
    }

    private func activate(autoplay: Bool = true) {
        changingTrack = true
        listened = 0
        lastStart = nil
        if let track = library.current {
            player.play(track, url: LibraryFiles.audioURL(for: track),
                        startAt: library.position, autoplay: autoplay)
        } else {
            player.stop()
        }
        changingTrack = false
        updatePreload()
        loadLyrics()
        if autoplay { savePosition() }
    }

    private func updatePreload() {
        guard let track = library.track(library.queue.nextID()), track.id != player.current?.id else {
            player.cancelPreload()
            return
        }
        player.preload(track, url: LibraryFiles.audioURL(for: track))
    }

    private func playbackChanged(_ playing: Bool) {
        guard let id = player.current?.id else { return }
        if playing {
            lastStart = Date()
            library.markPlayed(id)
        } else if !changingTrack {
            accumulateListeningTime()
        }
        if !changingTrack { savePosition() }
    }

    private func accumulateListeningTime() {
        if let lastStart { listened += max(0, Date().timeIntervalSince(lastStart)) }
        lastStart = nil
    }

    private func recordExit(completed: Bool) {
        guard let id = player.current?.id else { return }
        accumulateListeningTime()
        library.recordExit(id, completed: completed, listened: listened)
    }

    func savePosition() {
        guard canWrite else { return }
        if let id = player.current?.id { library.remember(player.elapsed, for: id) }
        do { try LibraryFiles.save(library) }
        catch { message = "无法保存曲库或播放进度，请检查设备剩余空间。" }
    }

    func remove(_ track: Track) {
        guard canWrite, !isImporting, library.track(track.id) != nil else { return }
        let wasCurrent = player.current?.id == track.id
        let wasPlaying = player.isPlaying
        var updated = library
        updated.remove(track)
        do {
            try LibraryFiles.save(updated)
            library = updated
            if wasCurrent {
                activate(autoplay: wasPlaying)
            } else {
                updatePreload()
            }
            player.removeWaveformCache(for: track)
            let directory = LibraryFiles.folder(for: track.id)
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
        } catch {
            message = "移除歌曲时遇到问题。\(error.localizedDescription)"
        }
    }

    func importFiles(_ urls: [URL], lyricsFor track: Track? = nil) async {
        guard !urls.isEmpty, !isImporting else { return }
        guard canWrite else {
            message = "曲库暂时不可写，请重新打开应用。"
            return
        }
        isImporting = true
        defer { isImporting = false }
        let result = await importer.read(urls, existing: library.tracks, lyricsFor: track)
        if !result.imported.isEmpty {
            var updated = library
            updated.add(result.imported)
            do {
                try LibraryFiles.save(updated)
                library = updated
                if player.current == nil { activate(autoplay: false) }
                else { updatePreload() }
            } catch {
                for item in result.imported {
                    try? FileManager.default.removeItem(at: LibraryFiles.folder(for: item.id))
                }
                message = "无法保存导入的歌曲，请检查可用空间。"
                return
            }
        }
        if let id = player.current?.id, result.lyrics.contains(id) { loadLyrics() }
        if !result.issues.isEmpty {
            let summary = "已导入 \(result.imported.count) 首歌、\(result.lyrics.count) 份歌词"
            message = ([summary] + result.issues.prefix(4)).joined(separator: "\n")
        } else if track == nil {
            message = "已导入 \(result.imported.count) 首歌、\(result.lyrics.count) 份歌词"
        }
    }

    private func loadLyrics() {
        lyricsTask?.cancel()
        lyrics = Lyrics()
        guard let track = library.current else { return }
        let file = LibraryFiles.lyricsURL(for: track)
        lyricsTask = Task { [weak self] in
            let parsed = await Task.detached(priority: .userInitiated) {
                Lyrics((try? String(contentsOf: file, encoding: .utf8)) ?? "")
            }.value
            guard !Task.isCancelled, self?.library.current?.id == track.id else { return }
            self?.lyrics = parsed
        }
    }
}

enum SampleSong {
    static let title = "星海来信"

    static func install(bundle: Bundle = .main, root: URL = LibraryFiles.root) throws -> Track? {
        guard let audio = bundle.url(forResource: "Starlight", withExtension: "m4a") else { return nil }
        let track = Track(title: title, artist: "小熊音乐", album: "器乐试听 · 示例歌词",
                          filename: "\(title).m4a", duration: 48)
        let manager = FileManager.default
        let directory = LibraryFiles.folder(for: track.id, at: root)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try manager.copyItem(at: audio, to: LibraryFiles.audioURL(for: track, at: root))
            if let cover = bundle.url(forResource: "Starlight", withExtension: "jpg") {
                try manager.copyItem(at: cover, to: LibraryFiles.artworkURL(for: track, at: root))
            }
            let lines = """
            [00:00.00]我把夜色折成一封信
            [00:04.00]寄给山那边的你
            [00:08.00]星光在水面留下回音
            [00:12.00]是风路过的声音
            [00:16.00]走到银河转弯的地方
            [00:20.00]灯火一盏一盏亮
            [00:24.00]你听，远方的海浪
            [00:28.00]轻轻拍着旧时光
            [00:32.00]等到清晨落在你肩上
            [00:36.00]请替我看一眼天亮
            [00:40.00]把这封信留在窗旁
            [00:44.00]让星星找到回家的方向
            """
            try lines.write(to: LibraryFiles.lyricsURL(for: track, at: root), atomically: true, encoding: .utf8)
            return track
        } catch {
            try? manager.removeItem(at: directory)
            throw error
        }
    }
}
