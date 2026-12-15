import Combine
import Foundation

struct SourceFileQueue {
    // Keep the original URL for security-scoped access, including while the sheet is open.
    private var files: [URL] = []
    private(set) var active: URL?
    var next: URL? { active == nil ? files.first : nil }

    /// False only on overflow. Duplicate notifications need no user feedback.
    mutating func enqueue(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        if files.contains(where: { $0.standardizedFileURL.path == path }) { return true }
        guard files.count < 8 else { return false }
        files.append(url)
        return true
    }

    mutating func begin(_ url: URL) -> Bool {
        guard next == url else { return false }
        active = url
        return true
    }

    mutating func finish() {
        guard active != nil else { return }
        files.removeFirst()
        active = nil
    }
}

@MainActor
final class MusicStore: ObservableObject {
    static let shared = MusicStore()
    let player = PlayerEngine()
    let lx = LXSource()
    let downloads = DownloadStore()
    @Published var path: [AppRoute] = []
    @Published var sourceFiles = SourceFileQueue()
    var pendingSourceFile: URL? { sourceFiles.next }

    func stageSourceFile(_ url: URL) {
        guard url.isFileURL, (url.host ?? "").isEmpty, url.user == nil, url.password == nil,
              url.port == nil, url.path.hasPrefix("/"), !url.hasDirectoryPath,
              ["js", "json"].contains(url.pathExtension.lowercased()) else { return }
        if !sourceFiles.enqueue(url) {
            message = message ?? "音源文件队列已满，请稍后重新打开该文件。"
        }
    }

    @Published private(set) var searchHistory = SearchHistory.load()
    @Published private(set) var statusNote: String?
    @Published private(set) var repairingID: UUID?
    @Published private(set) var lyricProblem: (id: UUID, issue: LyricsLookup.Issue)?
    private var noteTask: Task<Void, Never>?
    private var repairID = UUID()
    private var availableIDs: Set<UUID> {
        guard !downloads.items.isEmpty else { return cachedIDs }
        var ids = cachedIDs
        for track in library.tracks where track.online != nil && !ids.contains(track.id) {
            if downloads.audio(for: track) != nil { ids.insert(track.id) }
        }
        return ids
    }
    var qualityBadge: String {
        guard let track = library.current, track.online != nil else { return "本地" }
        guard player.current?.id == track.id, playbackError == nil, player.errorMessage == nil,
              let currentAudio else { return settings.quality.name }
        return currentAudio.badge(preference: settings.quality)
    }
    let connection = Connection()
    @Published private(set) var library = MusicLibrary()
    @Published private(set) var lyrics = Lyrics()
    @Published private(set) var settings = SourceConfig()
    @Published private(set) var lineStatus: [String: String] = [:]
    @Published private(set) var isImporting = false
    @Published private(set) var resolving = false
    @Published private(set) var playbackLabel = ""
    @Published private(set) var switchingQuality = false
    @Published private(set) var playbackError: String?
    @Published var sourceGuide: String?
    @Published private(set) var artworkRevision = 0
    @Published private(set) var radioMode: RadioMode?
    @Published private(set) var radioMood: String?
    @Published private(set) var tuning = false
    @Published private(set) var cached = false
    @Published private(set) var cachedIDs: Set<UUID> = []
    @Published var message: String?

    private let importer = AudioImporter()
    private var canWrite = true
    private var changingTrack = false
    private var lyricsTask: Task<Void, Never>?
    private var repairTask: Task<Void, Never>?
    private var resolveTask: Task<Void, Never>?
    private var preloadTask: Task<Void, Never>?
    private var cachingTask: Task<Void, Never>?
    private var stationTask: Task<Void, Never>?
    private var prefetched: (id: UUID, audio: ResolvedAudio, expires: Date)?
    private var currentAudio: ResolvedAudio?
    private var lastStart: TimeInterval?
    private var listened: TimeInterval = 0
    private var recovery = PlaybackRecovery()
    private var waitingForConnection = false
    private var slowUntil = Date.distantPast
    private var conserveData: Bool { connection.constrained || Date() < slowUntil }
    private var catalogMatches: [Track] = []
    private var deferredQualitySwitch = false
    private var cachedQueue = false
    private var observers = Set<AnyCancellable>()
    private let configFile = LibraryFiles.root.appendingPathComponent("preferences.json")

    private init() {
        #if DEBUG && targetEnvironment(simulator)
        // Only for the screenshot runner, in memory. A clean installation
        // always starts empty, as do regular simulator and device tests.
        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "-preview"), args.indices.contains(index + 1),
           args[index + 1] == "search", searchHistory.terms.isEmpty {
            for term in ["夜跑", "钢琴曲", "海阔天空", "轻音乐", "华语民谣", "爵士", "卡农", "周杰伦", "夜曲"] {
                searchHistory.record(term)
            }
        }
        #endif
        player.onNext = { [weak self] in self?.next() }
        player.onPrevious = { [weak self] in self?.previous() }
        player.onEnded = { [weak self] in self?.next(automatic: true) }
        player.onPlaybackChange = { [weak self] in self?.playbackChanged($0) }
        player.onStreamFailure = { [weak self] in self?.recover($0, failedURL: $1, position: $2) }
        player.onFileFailure = { [weak self] in self?.recover($0, failedURL: $1, position: $2) }
        player.feedbackState = { [weak self] item in
            (self?.library.isFavorite(item) == true, self?.library.isDisliked(item) == true)
        }
        player.onFeedback = { [weak self] item, like, selected in
            guard let self, self.library.current?.id == item.id else { return }
            if like {
                if self.library.isFavorite(item) != selected { self.toggleFavorite(item) }
            } else if self.library.isDisliked(item) != selected {
                self.toggleDislike(item)
            }
        }
        if let data = try? Data(contentsOf: configFile),
           let existing = try? JSONDecoder().decode(SourceConfig.self, from: data) {
            settings = existing
        }
        do {
            if let saved = try LibraryFiles.load() {
                library = saved
            } else {
                if let sample = try SampleSong.install() { library.add([sample]) }
                try LibraryFiles.save(library)
            }
            downloads.restoreDurations(from: library)
            activate(autoplay: settings.resumeOnLaunch(arguments: ProcessInfo.processInfo.arguments))
        } catch {
            canWrite = false
            message = "无法读取或创建曲库。请检查设备空间，解锁后重新打开应用。原曲库会保留。"
        }
        Task { [weak self] in await self?.refreshCache() }
        Timer.publish(every: 30, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self, self.player.isPlaying else { return }
            self.savePosition()
        }.store(in: &observers)
        downloads.freshAudio = { [weak self] track, quality, failedURL in
            guard let self else { throw CancellationError() }
            return try await self.audioForDownload(track, quality: quality, forceRefresh: true, ignoring: failedURL)
        }
        downloads.$items.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self else { return }
            self.invalidatePreload()
            if !self.adoptDownload() { self.updatePreload() }
        }.store(in: &observers)
        connection.$offline.combineLatest(connection.$constrained, connection.$mobile)
            .dropFirst().receive(on: DispatchQueue.main).sink { [weak self] offline, limited, mobile in
                guard let self else { return }
                if offline || limited || mobile { self.cachingTask?.cancel() }
                if offline || limited, self.prefetched?.audio.cached != true { self.invalidatePreload() }
                if !offline && self.waitingForConnection {
                    self.waitingForConnection = false
                    self.activate()
                } else if self.player.isPlaying {
                    self.updatePreload()
                    if !offline && !limited && !mobile { self.cacheIfNeeded() }
                }
            }.store(in: &observers)
    }

    private func notify(_ text: String) {
        noteTask?.cancel()
        statusNote = text
        noteTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            self?.statusNote = nil
        }
    }

    func changeHistory(_ edit: (inout SearchHistory) -> Void) {
        var updated = searchHistory
        edit(&updated)
        guard updated != searchHistory else { return }
        do {
            try updated.save()
            searchHistory = updated
            if updated.terms.isEmpty { Task { await CatalogSearch.clearCache() } }
        } catch { message = "搜索记录没能保存，请检查设备空间。" }
    }

    func download(_ track: Track, quality: SoundQuality, matches: [Track] = [], forceRefresh: Bool = false) {
        let song = saved(track) ?? track
        if let current = library.current, sameSong(song, current) { cachingTask?.cancel() }
        let refresh = forceRefresh || downloads.job(for: song) != nil
        downloads.start(song, quality: quality) { [weak self] track in
            guard let self else { throw CancellationError() }
            return try await self.audioForDownload(track, quality: quality, matches: matches, forceRefresh: refresh)
        }
    }

    private func sameSong(_ a: Track, _ b: Track) -> Bool {
        a.id == b.id || (a.online != nil && (a.online?.key == b.online?.key || SongMatch.sameRecording(a, b)))
    }

    func audioForDownload(_ track: Track, quality: SoundQuality, matches: [Track] = [],
                          forceRefresh: Bool = false, ignoring failedURL: URL? = nil) async throws -> ResolvedAudio {
        guard canWrite, track.online != nil, let item = collect([track]).first,
              item.id == track.id else { throw PlaybackResolver.Failure.unavailable }
        if item.queueOnly == true { library.update(item) }
        try LibraryFiles.save(library)
        let playing = library.current.flatMap { sameSong(item, $0) ? currentAudio : nil }
        let audio = try await PlaybackResolver.find(item, config: settings, lx: lx,
            constrained: conserveData, offline: connection.offline, ignoring: failedURL,
            pool: matches.isEmpty ? catalogMatches : matches,
            downloadQuality: quality, playing: playing, forceRefresh: forceRefresh)
        try Task.checkCancellation()
        guard library.track(item.id) != nil else { throw CancellationError() }
        return audio
    }

    func saved(_ track: Track) -> Track? {
        if let key = track.online?.key { return library.tracks.first { $0.online?.key == key } }
        return library.track(track.id)
    }

    // Only catalog identifiers and display metadata enter the library.
    // Resolved playback URLs expire and stay in memory.
    private func collect(_ tracks: [Track]) -> [Track] {
        guard canWrite else { return [] }
        var byKey: [String: Track] = [:]
        for track in library.tracks {
            if let key = track.online?.key { byKey[key] = track }
        }
        var added: [Track] = [], ordered: [Track] = []
        var seen = Set<UUID>()
        for var entry in tracks {
            let item: Track
            if let key = entry.online?.key {
                if let existing = byKey[key] {
                    item = existing
                } else {
                    if !ordered.isEmpty { entry.queueOnly = true }
                    item = entry
                    byKey[key] = entry
                    added.append(entry)
                }
            } else if let local = library.track(entry.id) {
                item = local
            } else { continue }
            if seen.insert(item.id).inserted { ordered.append(item) }
        }
        if !added.isEmpty { library.add(added) }
        return ordered
    }

    func playCatalog(_ track: Track, in tracks: [Track]) {
        let queue = collect(tracks)
        guard let item = saved(track), !queue.isEmpty else { message = "无法加入播放队列。"; return }
        catalogMatches = Array(tracks.prefix(120))
        play(item, in: queue)
    }

    func saveCatalogPlaylist(_ name: String, tracks: [Track]) -> Bool {
        guard canWrite else { message = "曲库暂时不可写。"; return false }
        let original = library
        let ordered = collect(tracks)
        guard library.savePlaylist(name, tracks: ordered) else {
            library = original
            message = "已有同名歌单，或没有可收藏的歌曲。"
            return false
        }
        do {
            try LibraryFiles.save(library)
            return true
        } catch {
            library = original
            message = "未能保存歌单，请检查可用存储空间。"
            return false
        }
    }

    func playOnline(_ track: Track, in tracks: [Track], verifiedKeys: Set<String> = [], matches: [Track] = []) {
        // A "verified only" queue can hide the other provider's identifier.
        // Keep the matching catalog for a later quality change, retry or preload.
        catalogMatches = Array((matches.isEmpty ? tracks : matches).prefix(120))
        // Keep search browsing out of the library. Queue a short sequence of
        // distinct recordings starting at the chosen item, favoring direct routes.
        let start = tracks.firstIndex { $0.id == track.id } ?? 0
        let rotated = Array(tracks.dropFirst(start)) + Array(tracks.prefix(start))
        let ordered = rotated.filter { verifiedKeys.contains($0.online?.key ?? "") } +
            rotated.filter { !verifiedKeys.contains($0.online?.key ?? "") }
        var candidates = [track]
        for candidate in ordered {
            guard let song = candidate.online, verifiedKeys.contains(song.key) ||
                  song.source == "wy" || lx.sources[song.source] != nil ||
                  settings.endpointSources.contains(song.source) ||
                  song.source == track.online?.source else { continue }
            if candidates.contains(where: { $0.online?.key == song.key || SongMatch.sameRecording($0, candidate) }) { continue }
            candidates.append(candidate)
            if candidates.count >= 12 { break }
        }
        let queue = collect(candidates)
        guard let item = saved(track) else { return }
        play(item, in: queue)
    }

    func play(_ track: Track, in collection: [Track]? = nil, cachedOnly: Bool = false) {
        guard library.track(track.id) != nil else { return }
        cancelStation()
        if collection != nil { radioMode = nil; radioMood = nil; cachedQueue = cachedOnly }
        select(track, in: collection)
    }

    private func select(_ track: Track, in collection: [Track]?) {
        let same = !deferredQualitySwitch && (!cachedQueue || currentAudio?.cached == true) &&
            player.current?.id == track.id && playbackError == nil && player.errorMessage == nil
        if !same { recordExit(completed: false) }
        library.select(track, in: collection)
        if same {
            if adoptDownload(autoplay: true) { return }
            if !player.wantsPlayback { player.resume() }
            updatePreload()
            savePosition()
        } else {
            activate(userSelected: true)
        }
    }

    func togglePlayback() {
        if tuning { cancelStation(); return }
        if resolving || waitingForConnection {
            resolveTask?.cancel()
            resolving = false
            waitingForConnection = false
            playbackError = nil
            playbackLabel = ""
        } else if player.current == nil || playbackError != nil || deferredQualitySwitch {
            activate(userSelected: true)
        } else {
            if !player.wantsPlayback && adoptDownload(autoplay: true) { return }
            player.toggle()
        }
    }

    func previous() {
        cancelStation()
        recordExit(completed: false)
        library.previous()
        activate(userSelected: true)
    }

    func retryPlayback() {
        savePosition()
        activate(userSelected: true)
    }

    private func upcoming(automatic: Bool = true) -> Track? {
        let available = connection.offline || cachedQueue ? availableIDs : nil
        return library.nextPlayable(in: radioMode, automatic: automatic, offlineCache: available)
    }

    func next(automatic: Bool = false) {
        if !automatic { cancelStation() }
        recordExit(completed: automatic)
        if let mode = radioMode, library.queue.mode == .loop,
           library.queue.currentID == library.queue.ids.last, !tuning {
            startRadio(mode, mood: radioMood)
            return
        }
        if let item = upcoming(automatic: automatic) {
            library.select(item)
        } else if let mode = radioMode {
            startRadio(mode, mood: radioMood)
            return
        } else {
            library.advance(automatic: automatic)
        }
        activate(userSelected: !automatic)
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
        guard let item = saved(track) ?? collect([track]).first else { return }
        library.toggleFavorite(item)
        player.refreshFeedback()
        if radioMode == .favorites { updatePreload() }
        savePosition()
    }

    func toggleDislike(_ track: Track) {
        guard let item = saved(track) ?? collect([track]).first else { return }
        library.toggleDislike(item)
        player.refreshFeedback()
        savePosition()
        if library.isDisliked(item), library.current?.id == item.id, radioMode != nil {
            if player.wantsPlayback { player.pause() }
            next()
        } else if radioMode != nil {
            updatePreload()
        }
    }

    func createPlaylist(_ name: String) {
        guard library.createPlaylist(name) != nil else { message = "请使用未重复的歌单名。"; return }
        savePosition()
    }

    func deletePlaylist(_ id: UUID) { library.deletePlaylist(id); savePosition() }
    func add(_ track: Track, to playlist: UUID) { library.add(track, to: playlist); savePosition() }
    func remove(_ track: Track, from playlist: UUID) { library.remove(track, from: playlist); savePosition() }

    func edit(_ track: Track, title: String, artist: String, album: String, genre: String) {
        guard !title.isEmpty, var item = library.track(track.id) else { message = "请填写歌名。"; return }
        item.title = title
        item.artist = artist
        item.album = album
        item.genre = genre.isEmpty ? nil : genre
        library.update(item)
        player.refreshMetadata(item)
        savePosition()
        if library.current?.id == item.id { repair(item) }
    }

    private func activate(autoplay: Bool = true, recovering: Bool = false, userSelected: Bool = false) {
        if !recovering { sourceGuide = nil }
        resolveTask?.cancel()
        switchingQuality = false
        cachingTask?.cancel()
        preloadTask?.cancel()
        repairTask?.cancel()
        resolving = false
        waitingForConnection = false
        currentAudio = nil
        deferredQualitySwitch = false
        playbackError = nil
        playbackLabel = ""
        cached = false
        if !recovering {
            recovery = PlaybackRecovery()
            noteTask?.cancel()
            statusNote = nil
        }
        let replacingStream = recovering && !recovery.failedURLs.isEmpty
        changingTrack = true
        if !replacingStream { listened = 0 }
        lastStart = nil
        if !replacingStream { loadLyrics() }
        defer { changingTrack = false }
        guard let track = library.current else {
            player.stop()
            prefetched = nil
            return
        }
        if !cachedQueue && (autoplay || track.online == nil) { repair(track) }
        if track.online == nil {
            prefetched = nil
            player.play(track, url: LibraryFiles.audioURL(for: track),
                        startAt: library.position, autoplay: autoplay)
            playbackLabel = "本地"
            updatePreload()
        } else if let download = localAudio(track) {
            prefetched = nil
            begin(track, audio: download, autoplay: autoplay)
        } else if let ready = prefetched, ready.id == track.id, ready.expires > Date(),
                  !recovery.failedURLs.contains(ready.audio.url), autoplay,
                  StreamPolicy.permitsPreload(cached: ready.audio.cached, offline: connection.offline,
                                              limited: conserveData, cachedOnly: cachedQueue),
                  !ready.audio.cached || FileManager.default.fileExists(atPath: ready.audio.url.path) {
            prefetched = nil
            begin(track, audio: ready.audio)
        } else {
            prefetched = nil
            player.stop()
            guard autoplay else { return }
            resolving = true
            playbackLabel = replacingStream ? "正在切换线路" : "正在连接"
            resolveTask = Task { [weak self] in
                guard let self else { return }
                do {
                    let started = ProcessInfo.processInfo.systemUptime
                    let audio = try await PlaybackResolver.find(track, config: self.settings, lx: self.lx,
                        constrained: self.conserveData || replacingStream, offline: self.connection.offline || self.cachedQueue,
                        pool: self.catalogMatches, failures: self.recovery)
                    try Task.checkCancellation()
                    guard let selected = self.library.current, selected.id == track.id else { return }
                    if ProcessInfo.processInfo.systemUptime - started > 5 {
                        self.slowUntil = Date().addingTimeInterval(90)
                    }
                    self.begin(selected, audio: audio)
                } catch {
                    guard !Task.isCancelled, self.library.current?.id == track.id else { return }
                    if userSelected, case PlaybackResolver.Failure.access = error, let song = track.online {
                        self.sourceGuide = self.settings.catalogGuidance(for: song, scripts: Set(self.lx.sources.keys))
                    }
                    self.unavailable(track, reason: error.localizedDescription)
                }
            }
        }
        if autoplay { savePosition() }
    }

    private func localAudio(_ track: Track) -> ResolvedAudio? {
        guard track.online != nil, let local = downloads.audio(for: track),
              !recovery.failedURLs.contains(local.url) else { return nil }
        return local
    }

    /// The receipt can arrive while paused, resolving, or switching providers.
    /// Transfer the live position and intent, and cancel any stale network result.
    private func adoptDownload(autoplay: Bool? = nil) -> Bool {
        guard let track = library.current, let local = localAudio(track),
              currentAudio?.url != local.url else { return false }
        let play = autoplay ?? (player.wantsPlayback || resolving || waitingForConnection)
        resolveTask?.cancel()
        cachingTask?.cancel()
        switchingQuality = false
        deferredQualitySwitch = false
        waitingForConnection = false
        playbackError = nil
        savePosition()
        begin(track, audio: local, autoplay: play)
        return true
    }

    private func begin(_ track: Track, audio: ResolvedAudio, autoplay: Bool = true) {
        let audio = localAudio(track) ?? audio
        resolving = false
        currentAudio = audio
        cached = audio.cached
        if let id = audio.cloudID, var item = library.track(track.id),
           item.online?.source != "wy", item.alternateCloudID != id {
            item.alternateCloudID = id
            library.update(item)
        }
        let source = settings.lines.first(where: { $0.id == audio.source })?.name ?? audio.source
        playbackLabel = audio.cached ? audio.label : "\(source) · \(audio.label)"
        if autoplay && !audio.cached && (!recovery.failedURLs.isEmpty || track.online?.source != audio.source) {
            notify("已切换到\(source) · \(audio.label)")
        }
        player.play(track, url: audio.url, startAt: library.position, autoplay: autoplay)
        updatePreload()
        if autoplay { cacheIfNeeded() }
    }

    private func recover(_ track: Track, failedURL: URL, position: Double) {
        guard library.current?.id == track.id, player.current?.id == track.id else { return }
        library.remember(position, for: track.id)
        if !failedURL.isFileURL { slowUntil = Date().addingTimeInterval(120) }
        if track.online != nil, recovery.reject(url: failedURL, source: currentAudio?.source) {
            if failedURL.isFileURL, failedURL != downloads.audio(for: track)?.url {
                Task { await AudioCache.shared.remove(track.id); await refreshCache() }
            }
            notify(failedURL.isFileURL ? "本机副本无法读取，正在找其他版本" : "连接已中断，正在查找同一录音")
            activate(recovering: true)
        } else {
            unavailable(track, reason: player.errorMessage ?? "这首歌暂时无法播放。")
        }
    }

    private func unavailable(_ track: Track, reason: String) {
        resolving = false
        playbackLabel = ""
        let available = connection.offline || cachedQueue ? availableIDs : nil
        if let next = recovery.next(after: track, error: reason, in: library,
                                    station: radioMode, available: available) {
            let title = String(track.title.prefix(16))
            let cause = connection.offline ? "当前离线" : (track.online == nil ? "本地文件不能播放" : "暂无可播版本")
            notify("《\(title)》\(cause)，已跳到下一首")
            library.select(next)
            activate(recovering: true)
            return
        }
        waitingForConnection = connection.offline && !cachedQueue && track.online != nil
        if cachedQueue {
            playbackError = "没有可用的本机副本，请从曲库重试。"
            Task { await refreshCache() }
        } else if recovery.failedTracks.count > 1 {
            playbackError = "连续 \(recovery.failedTracks.count) 首无法播放。\(reason)"
        } else { playbackError = reason }
        savePosition()
    }

    private func cacheIfNeeded() {
        guard let audio = currentAudio, let track = library.current, !cached, settings.cacheMB > 0,
              downloads.audio(for: track) == nil, downloads.job(for: track) == nil,
              !connection.offline, !conserveData, !connection.mobile else { return }
        cachingTask?.cancel()
        let limit = settings.cacheMB
        cachingTask = Task { [weak self] in
            // Avoid downloading an entire track when the user is quickly browsing.
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, self?.player.isPlaying == true else { return }
            guard let file = try? await AudioCache.shared.fetch(audio.url, id: track.id, level: audio.quality,
                                                                limitMB: limit),
                  !Task.isCancelled, self?.library.current?.id == track.id else { return }
            self?.cached = true
            self?.player.supplyWaveform(for: track, url: file)
            await self?.refreshCache()
        }
    }

    func refreshCache() async {
        let stored = await AudioCache.shared.trackIDs()
        if cachedIDs != stored { cachedIDs = stored }
    }

    func clearAudioCache() async {
        cachingTask?.cancel()
        prefetched = nil
        preloadTask?.cancel()
        player.cancelPreload()
        await AudioCache.shared.clear()
        cachedQueue = false
        cached = library.current.flatMap { downloads.audio(for: $0) } != nil
        await refreshCache()
        updatePreload()
    }

    private func updatePreload() {
        guard settings.preload, let track = upcoming(),
              track.id != player.current?.id, player.current?.id == library.current?.id else {
            invalidatePreload()
            return
        }
        if let prefetched, prefetched.id == track.id, prefetched.expires > Date(),
           StreamPolicy.permitsPreload(cached: prefetched.audio.cached, offline: connection.offline,
                                       limited: conserveData, cachedOnly: cachedQueue) { return }
        preloadTask?.cancel()
        prefetched = nil
        if track.online == nil {
            player.preload(track, url: LibraryFiles.audioURL(for: track))
            return
        }
        player.cancelPreload()
        guard player.wantsPlayback else { return }
        let filesOnly = connection.offline || cachedQueue || conserveData
        if filesOnly && !cachedIDs.contains(track.id) && downloads.audio(for: track) == nil { return }
        preloadTask = Task { [weak self] in
            // Current-track buffering always wins. Give it a head start.
            try? await Task.sleep(for: .seconds(3))
            guard let self, !Task.isCancelled, self.player.isPlaying,
                  let audio = try? await PlaybackResolver.find(track, config: self.settings, lx: self.lx,
                        constrained: self.conserveData, offline: filesOnly || self.connection.offline || self.cachedQueue || self.conserveData,
                        pool: self.catalogMatches, downloaded: self.downloads.audio(for: track)),
                  !Task.isCancelled, self.upcoming()?.id == track.id,
                  StreamPolicy.permitsPreload(cached: audio.cached, offline: self.connection.offline,
                                              limited: self.conserveData, cachedOnly: self.cachedQueue) else { return }
            self.prefetched = (track.id, audio, Date().addingTimeInterval(300))
            self.player.preload(track, url: audio.url)
        }
    }

    private func invalidatePreload() {
        preloadTask?.cancel()
        prefetched = nil
        player.cancelPreload()
    }

    private func playbackChanged(_ playing: Bool) {
        guard let id = player.current?.id else { return }
        if playing {
            lastStart = ProcessInfo.processInfo.systemUptime
            library.markPlayed(id)
            updatePreload()
            cacheIfNeeded()
        } else if !changingTrack {
            accumulateListeningTime()
        }
        if !changingTrack { savePosition() }
    }

    private func accumulateListeningTime() {
        if let lastStart, let id = player.current?.id {
            let interval = max(0, ProcessInfo.processInfo.systemUptime - lastStart)
            listened += interval
            library.recordListening(interval, for: id)
        }
        lastStart = nil
    }

    private func recordExit(completed: Bool) {
        guard let id = player.current?.id else { return }
        accumulateListeningTime()
        library.recordExit(id, completed: completed, listened: listened)
        listened = 0
    }

    func savePosition() {
        guard canWrite else { return }
        if player.isPlaying, lastStart != nil {
            accumulateListeningTime()
            lastStart = ProcessInfo.processInfo.systemUptime
        }
        if let id = player.current?.id { library.remember(player.elapsed, for: id) }
        do { try LibraryFiles.save(library) }
        catch { message = "无法保存曲库或播放进度，请检查设备剩余空间。" }
    }

    // MARK: - Sources

    func configure(_ config: SourceConfig) {
        let old = settings
        do {
            try FileManager.default.createDirectory(at: LibraryFiles.root, withIntermediateDirectories: true)
            try JSONEncoder().encode(config).write(to: configFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            message = "音源设置没有保存，请检查可用空间。"
            return
        }
        settings = config
        if old.cacheMB != config.cacheMB {
            cachingTask?.cancel()
            Task {
                do { try await AudioCache.shared.adjustLimit(config.cacheMB) }
                catch { message = "暂时无法调整缓存，请稍后重试。" }
                await refreshCache()
            }
            cacheIfNeeded()
        }
        if old.repair != config.repair, let current = library.current { repair(current) }
        if old.quality != config.quality || old.lines != config.lines || old.audioEndpoint != config.audioEndpoint {
            PlaybackResolver.invalidateChecks()
            invalidatePreload()
            if switchingQuality { resolveTask?.cancel(); switchingQuality = false }
            if let track = library.current, localAudio(track) != nil {
                deferredQualitySwitch = false
                if !adoptDownload() { updatePreload() }
                return
            }
            let activeSource = currentAudio?.source ?? library.current?.online?.source
            let disabled = !config.active.contains(where: { $0.id == activeSource })
            if old.quality != config.quality, old.lines == config.lines, old.audioEndpoint == config.audioEndpoint,
               let current = library.current, let song = current.online, let audio = currentAudio, !resolving {
                // A preference must not turn "已缓存" into a network queue or
                // interrupt a fixed-quality stream just to request the same URL.
                let canChoose = config.endpointSources.contains(song.source) ||
                    audio.source == "wy" || lx.sources[song.source] != nil || lx.sources[audio.source] != nil
                if cachedQueue || (!audio.cached && audio.quality == "native" && !canChoose) {
                    updatePreload()
                    return
                }
                if player.wantsPlayback && !disabled {
                    switchQuality(for: current, from: audio)
                    return
                }
            }
            let needsSwitch = old.quality != config.quality || old.audioEndpoint != config.audioEndpoint || disabled || resolving
            if needsSwitch, library.current?.online != nil, player.wantsPlayback || resolving {
                savePosition()
                activate()
                return
            }
            deferredQualitySwitch = needsSwitch && library.current?.online != nil
        }
        updatePreload()
    }

    private func switchQuality(for track: Track, from playing: ResolvedAudio) {
        resolveTask?.cancel()
        switchingQuality = true
        resolveTask = Task { [weak self] in
            guard let self else { return }
            // Keep the old recording audible until the replacement returns
            // recognizable audio. Taking the position here would rewind on slow links.
            let replacement = try? await PlaybackResolver.find(track, config: self.settings, lx: self.lx,
                constrained: self.conserveData, offline: self.connection.offline, pool: self.catalogMatches,
                downloaded: self.localAudio(track))
            guard !Task.isCancelled else { return }
            self.switchingQuality = false
            guard let current = self.library.current, current.id == track.id, self.player.current?.id == track.id else { return }
            guard self.player.wantsPlayback else { self.deferredQualitySwitch = true; return }
            guard let replacement else {
                self.message = "暂时无法取得新音质，继续播放当前版本。"
                self.updatePreload()
                return
            }
            guard replacement.url != playing.url || replacement.quality != playing.quality else {
                self.updatePreload()
                return
            }
            self.cachingTask?.cancel()
            self.savePosition()
            self.begin(current, audio: replacement)
        }
    }

    func sourceChanged() {
        if switchingQuality { resolveTask?.cancel(); switchingQuality = false }
        PlaybackResolver.invalidateChecks()
        invalidatePreload()
        if let track = library.current, localAudio(track) != nil {
            if !adoptDownload() { updatePreload() }
        } else if library.current?.online != nil, resolving || player.wantsPlayback || playbackError != nil {
            savePosition()
            activate()
        } else {
            deferredQualitySwitch = library.current?.online != nil
            updatePreload()
        }
    }

    func installConfig(_ text: String, from url: String?) throws {
        let value = try settings.importing(text, from: url, keepSwitches: false)
        configure(value)
        lineStatus.removeAll()
    }

    func checkUpdates() async throws -> String {
        guard let link = settings.subscription else {
            return "当前使用本地配置。通过「链接导入」添加 JSON 订阅后，便可检测更新。LX 脚本更新需重新导入并确认。"
        }
        let response = try await LXTransport.live.perform(LXRequest(url: link, method: "GET", headers: [:],
                                                                   body: nil, timeout: 10_000))
        try Task.checkCancellation()
        guard (200...299).contains(response.statusCode), settings.subscription == link else { throw URLError(.badServerResponse) }
        let value = try settings.importing(response.body, from: link, keepSwitches: true)
        let changed = value.lines != settings.lines || value.title != settings.title || value.version != settings.version
        configure(value)
        if changed { lineStatus.removeAll() }
        return changed ? "已更新至 \(value.version)，保留了原有线路开关。" : "已检查，当前配置没有变化。"
    }

    func checkLines() async {
        let lines = settings.active
        lineStatus = Dictionary(uniqueKeysWithValues: lines.map { ($0.id, "正在测试搜索…") })
        defer {
            lineStatus = lineStatus.filter { $0.value != "正在测试搜索…" }
        }
        await withTaskGroup(of: (String, String).self) { group in
            for line in lines {
                group.addTask {
                    let start = ProcessInfo.processInfo.systemUptime
                    do {
                        let songs = try await CatalogSearch.search("晴天", source: line.id)
                        let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
                        return (line.id, songs.isEmpty ? "搜索无结果" : "搜索可用 · \(ms) ms")
                    } catch { return (line.id, "搜索失败") }
                }
            }
            for await (key, value) in group {
                if Task.isCancelled { return }
                lineStatus[key] = value
            }
        }
    }

    // MARK: - Radio

    private func cancelStation() {
        stationTask?.cancel()
        tuning = false
    }

    func startRadio(_ mode: RadioMode, mood: String? = nil) {
        cancelStation()
        let query = mood?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let taste = settings.radioTaste ?? RadioTaste()
        let local = library.radio(mode, offlineCache: connection.offline ? availableIDs : nil, taste: taste).filter { item in
            guard !library.isDisliked(item) else { return false }
            if item.online == nil, item.title == SampleSong.title, item.artist == "小熊音乐",
               !library.isFavorite(item) { return false }
            let tags = [item.title, item.artist, item.genre ?? "", item.album].joined(separator: " ")
            return query.isEmpty || tags.localizedCaseInsensitiveContains(query) ||
                RadioTaste.matches(query, labels: tags.lowercased())
        }
        let lines = settings.active.map(\.id)
        let custom = lines.filter { lx.sources[$0] != nil || settings.endpointSources.contains($0) }
        let cloud = lines.contains("wy")
        guard mode != .favorites, !connection.offline, let primary = custom.first ?? (cloud ? "wy" : nil) else {
            tune(local, mode: mode, mood: mood)
            return
        }
        let limited = conserveData || connection.mobile
        let seeds = library.radioSeeds(mode, mood: mood, taste: taste, limit: 3)
        guard var first = seeds.first else { tune(local, mode: mode, mood: mood); return }
        if mode == radioMode, let replacement = seeds.dropFirst().randomElement() { first = replacement }
        // One request per directory. Alternate seeds are only needed if the first one fails.
        var requests: [(term: String, line: String)] = [(first, primary)]
        if !limited {
            if cloud && primary != "wy" { requests.append((first, "wy")) }
            else if custom.count > 1 { requests.append((seeds.dropFirst().first ?? first, custom[1])) }
        }
        tuning = true
        stationTask = Task { [weak self] in
            var hits = await withTaskGroup(of: [Track].self, returning: [Track].self) { group in
                for (keyword, source) in requests {
                    group.addTask { (try? await CatalogSearch.search(keyword, source: source)) ?? [] }
                }
                var songs = [Track]()
                for await result in group { songs.append(contentsOf: result) }
                return songs
            }
            guard let self, !Task.isCancelled else { return }
            let limitedSearch = await CatalogSearch.isLimited(primary)
            if mode == .dj { hits = hits.filter(DJSelection.accepts) }
            if mode != .dj, hits.isEmpty, !limitedSearch, !limited, !self.connection.offline,
               let short = seeds.first(where: { $0 != first }) {
                hits = (try? await CatalogSearch.search(short, source: primary)) ?? []
            }
            guard !Task.isCancelled else { return }
            let low = self.settings.quality == .standard || (self.settings.quality == .auto && self.conserveData)
            func available(_ hits: [Track]) async -> [Track] {
                let ids = hits.compactMap { $0.online?.source == "wy" ? $0.online?.songID : nil }
                let availability = await CloudAudioLookup.shared.batch(ids, standard: low)
                return hits.filter { item in
                    guard let song = item.online else { return false }
                    if custom.contains(song.source) { return true }
                    guard song.source == "wy" else { return false }
                    if let state = availability[song.songID] { return state != .restricted }
                    return availability.isEmpty
                }
            }
            var accessible = await available(hits)
            guard !Task.isCancelled else { return }
            var queue = self.library.radioMix(mode, local: local, online: accessible, taste: taste, count: 24)
            // Expand once after filtering and checking actual offers, even if the first page was full.
            if mode == .dj, queue.count < 4, !limitedSearch, !limited, !self.connection.offline,
               let alternate = DJSelection.alternatives.filter({ term in !requests.contains { $0.term == term } }).randomElement() {
                let extra = (try? await CatalogSearch.search(alternate, source: primary)) ?? []
                guard !Task.isCancelled else { return }
                let dance = extra.filter(DJSelection.accepts)
                hits += dance
                accessible += await available(dance)
                guard !Task.isCancelled else { return }
                queue = self.library.radioMix(mode, local: local, online: accessible, taste: taste, count: 24)
            }
            self.tuning = false
            if queue.isEmpty {
                if limitedSearch {
                    self.message = "音源暂时限制搜索频率，已保留当前播放队列。稍后再试，或先听已下载的歌曲。"
                    return
                }
                self.message = hits.isEmpty ? "暂时没搜到歌曲，已保留当前播放队列。可换个关键词再试。" :
                    "这组歌曲暂未找到可播版本，已保留当前播放队列。试试另一个风格。"
                return
            }
            self.tune(queue, mode: mode, mood: mood, pool: hits)
        }
    }

    private func tune(_ tracks: [Track], mode: RadioMode, mood: String?, pool: [Track] = []) {
        catalogMatches = pool.isEmpty ? tracks : pool
        let queue = collect(tracks).filter { mode != .dj || DJSelection.accepts($0) }
        guard let first = queue.first else {
            if connection.offline {
                message = "当前离线，没有匹配的本机歌曲。可前往「我的」查看已下载和临时缓存。"
                return
            }
            message = mode == .favorites ? "点爱心收藏几首歌，就可以听喜欢的歌了。" : "没有匹配的歌曲。换个关键词，或先搜索、导入一些音乐。"
            return
        }
        radioMode = mode
        radioMood = mood
        cachedQueue = false
        recordExit(completed: false)
        library.setMode(.loop)
        library.select(first, in: queue)
        activate()
    }

    // MARK: - Metadata

    func adjustLyrics(_ offset: Double, for track: Track) {
        guard canWrite, track.id == library.current?.id else { return }
        library.setLyricOffset(offset, for: track)
        savePosition()
    }

    func saveLyrics(_ text: String, for track: Track, allowPlain: Bool = false) throws {
        guard canWrite, library.track(track.id) != nil else { throw CocoaError(.fileWriteNoPermission) }
        guard let parsed = LyricsLookup.timeline(text, allowPlain: allowPlain) else { throw AudioImporter.Problem.lyrics }
        let folder = LibraryFiles.folder(for: track.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try text.write(to: LibraryFiles.lyricsURL(for: track), atomically: true, encoding: .utf8)
        if lyricProblem?.id == track.id { lyricProblem = nil }
        if library.current?.id == track.id {
            lyricsTask?.cancel()
            lyrics = parsed
        }
    }

    func saveCover(_ data: Data, for track: Track) async throws {
        guard data.count <= 15_000_000, let image = await Task.detached(operation: {
            MetadataRepair.thumbnail(data)
        }).value else { throw AudioImporter.Problem.unreadable }
        try Task.checkCancellation()
        guard canWrite, let saved = library.track(track.id) else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.createDirectory(at: LibraryFiles.folder(for: saved.id), withIntermediateDirectories: true)
        try image.write(to: LibraryFiles.artworkURL(for: saved), options: .atomic)
        artworkRevision += 1
        player.refreshMetadata(saved)
    }

    func repairCurrent() {
        if let track = library.current { repair(track, manual: true) }
    }

    func repairSong(_ track: Track) {
        if let item = library.track(track.id) { repair(item, manual: true) }
    }

    private func repair(_ track: Track, manual: Bool = false) {
        repairTask?.cancel()
        guard canWrite else { return }
        let directory = LibraryFiles.folder(for: track.id)
        let cover = LibraryFiles.artworkURL(for: track)
        let lrc = LibraryFiles.lyricsURL(for: track)
        let fileManager = FileManager.default
        let needsLyrics = !fileManager.fileExists(atPath: lrc.path)
        let needsCover = !fileManager.fileExists(atPath: cover.path)
        if !needsLyrics && !needsCover && !manual && track.artist != "未知歌手" && !track.artist.isEmpty { return }
        let lookup = (settings.repair || manual) && !connection.offline
        let sources = settings.active.map(\.id)
        let token = UUID()
        repairID = token
        repairingID = track.id
        if lyricProblem?.id == track.id { lyricProblem = nil }
        repairTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.repairID == token { self.repairingID = nil } }
            var result = await MetadataRepair.repair(track, needsLyrics: needsLyrics, needsCover: needsCover,
                allowLookup: lookup, activeSources: sources, onLyrics: { [weak self] text in
                    guard let self, !Task.isCancelled, self.repairID == token,
                          let current = self.library.track(track.id), current.title == track.title,
                          current.artist == track.artist, !fileManager.fileExists(atPath: lrc.path) else { return }
                    try? self.saveLyrics(text, for: track)
                })
            guard !Task.isCancelled, self.repairID == token, self.library.track(track.id) != nil else { return }
            if lookup, needsLyrics, result.lyrics == nil, let origin = track.online?.source, sources.contains(origin),
               self.lx.sources[origin] != nil {
                do {
                    result.lyrics = LyricsLookup.validLyrics(try await self.lx.lyrics(track))
                } catch LXError.unavailableLyrics {
                    // The source answered successfully but has no lyric for this recording.
                } catch {
                    result.lyricIssue = .unavailable
                }
            }
            guard !Task.isCancelled, self.repairID == token, let current = self.library.track(track.id),
                  current.title == track.title, current.artist == track.artist else { return }
            var modified = false
            do {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                if let image = result.artwork, !fileManager.fileExists(atPath: cover.path) {
                    try image.write(to: cover, options: .atomic)
                    self.artworkRevision += 1
                    modified = true
                }
                if let text = result.lyrics, needsLyrics {
                    if !fileManager.fileExists(atPath: lrc.path) { try self.saveLyrics(text, for: track) }
                    modified = true
                }
                if track != result.track, current.album == track.album, current.genre == track.genre {
                    result.track.alternateCloudID = current.alternateCloudID
                    self.library.update(result.track)
                    self.savePosition()
                    modified = true
                }
                if modified, let saved = self.library.track(track.id) { self.player.refreshMetadata(saved) }
                if needsLyrics && !fileManager.fileExists(atPath: lrc.path), manual || lookup {
                    let issue = result.lyricIssue ?? (lookup ? .noMatch : .unavailable)
                    self.lyricProblem = (track.id, issue)
                } else if manual {
                    if needsCover && !fileManager.fileExists(atPath: cover.path) {
                        self.message = result.metadataUnavailable || !lookup ?
                            "封面服务暂时不可用，已保留原有资料。可在歌曲资料中从相册选封面。" :
                            "没有找到匹配的封面，已保留原有资料。可在歌曲资料中从相册选封面。"
                    } else {
                        self.message = modified ? "已补齐找到的歌曲资料。" : "已有歌词和封面，已保留现有资料。"
                    }
                }
            } catch {
                if manual { self.message = "无法保存歌曲资料，请检查设备空间。" }
            }
        }
    }

    func remove(_ track: Track) {
        guard canWrite, !isImporting, library.track(track.id) != nil else { return }
        let wasCurrent = library.current?.id == track.id
        let wasPlaying = player.wantsPlayback || resolving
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
            downloads.remove(track.id)
            player.removeWaveformCache(for: track)
            if track.online != nil {
                Task {
                    await AudioCache.shared.remove(track.id)
                    await refreshCache()
                }
            }
            let directory = LibraryFiles.folder(for: track.id)
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
        } catch {
            message = "移除歌曲时遇到问题。\(error.localizedDescription)"
        }
    }

    func importCover(_ url: URL, for track: Track) async {
        guard !isImporting, canWrite, library.track(track.id) != nil else { return }
        isImporting = true
        defer { isImporting = false }
        do {
            try await importer.importCover(url, for: track)
            artworkRevision += 1
            if let saved = library.track(track.id) { player.refreshMetadata(saved) }
        } catch {
            message = "封面没有更改。请选择可读取且不超过 15 MB 的图片。"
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
                if player.current == nil && !resolving && playbackError == nil { activate(autoplay: false) }
                else { updatePreload() }
            } catch {
                for item in result.imported {
                    try? FileManager.default.removeItem(at: LibraryFiles.folder(for: item.id))
                }
                message = "无法保存导入的歌曲，请检查可用空间。"
                return
            }
        }
        if let id = library.current?.id, result.lyrics.contains(id) { loadLyrics() }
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
