import Combine
import Foundation

@MainActor
final class MusicStore: ObservableObject {
    static let shared = MusicStore()
    let player = PlayerEngine()
    let lx = LXSource()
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
    private var recovered = false
    private var waitingForConnection = false
    private var slowUntil = Date.distantPast
    private var conserveData: Bool { connection.constrained || Date() < slowUntil }
    private var catalogMatches: [Track] = []
    private var deferredQualitySwitch = false
    private var cachedQueue = false
    private var observers = Set<AnyCancellable>()
    private let configFile = LibraryFiles.root.appendingPathComponent("preferences.json")

    private init() {
        player.onNext = { [weak self] in self?.next() }
        player.onPrevious = { [weak self] in self?.previous() }
        player.onEnded = { [weak self] in self?.next(automatic: true) }
        player.onPlaybackChange = { [weak self] in self?.playbackChanged($0) }
        player.onStreamFailure = { [weak self] in self?.recover($0, failedURL: $1, position: $2) }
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
            activate(autoplay: false)
        } catch {
            canWrite = false
            message = "无法读取或创建曲库。请检查设备空间，解锁后重新打开应用。原曲库会保留。"
        }
        Task { [weak self] in await self?.refreshCache() }
        Timer.publish(every: 30, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self, self.player.isPlaying else { return }
            self.savePosition()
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

    func playOnline(_ track: Track, in tracks: [Track], verifiedKeys: Set<String> = []) {
        catalogMatches = Array(tracks.prefix(120))
        // Keep search browsing out of the library. Queue a short sequence of
        // distinct recordings starting at the chosen item, favoring direct routes.
        let start = tracks.firstIndex { $0.id == track.id } ?? 0
        let ordered = Array(tracks.dropFirst(start)) + Array(tracks.prefix(start))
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
            if !player.wantsPlayback { player.resume() }
            updatePreload()
            savePosition()
        } else {
            activate()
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
            activate()
        } else {
            player.toggle()
        }
    }

    func previous() {
        cancelStation()
        recordExit(completed: false)
        library.previous()
        activate()
    }

    func retryPlayback() {
        savePosition()
        activate()
    }

    private func upcoming(automatic: Bool = true) -> Track? {
        let available = connection.offline || cachedQueue ? cachedIDs : nil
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
        let skipUnavailable = (automatic || radioMode != nil) && library.queue.mode != .single
        activate(automaticSkips: skipUnavailable ? min(3, max(0, library.queue.ids.count - 1)) : 0)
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

    private func activate(autoplay: Bool = true, ignoring badURL: URL? = nil, automaticSkips: Int = 0) {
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
        recovered = badURL != nil
        changingTrack = true
        listened = 0
        lastStart = nil
        loadLyrics()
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
        } else if let ready = prefetched, ready.id == track.id, ready.expires > Date(),
                  ready.audio.url != badURL, autoplay,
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
            playbackLabel = badURL == nil ? "正在连接" : "正在重新连接"
            resolveTask = Task { [weak self] in
                guard let self else { return }
                do {
                    let started = ProcessInfo.processInfo.systemUptime
                    let audio = try await PlaybackResolver.find(track, config: self.settings, lx: self.lx,
                        constrained: self.conserveData || badURL != nil, offline: self.connection.offline || self.cachedQueue,
                        ignoring: badURL, pool: self.catalogMatches)
                    try Task.checkCancellation()
                    guard let selected = self.library.current, selected.id == track.id else { return }
                    if ProcessInfo.processInfo.systemUptime - started > 5 {
                        self.slowUntil = Date().addingTimeInterval(90)
                    }
                    self.begin(selected, audio: audio)
                } catch {
                    guard !Task.isCancelled, self.library.current?.id == track.id else { return }
                    self.resolving = false
                    self.playbackLabel = ""
                    if automaticSkips > 0, self.library.queue.mode != .single,
                       let next = self.upcoming(automatic: false), next.id != track.id {
                        self.library.select(next)
                        self.activate(automaticSkips: automaticSkips - 1)
                        return
                    }
                    self.waitingForConnection = self.connection.offline && !self.cachedQueue
                    self.playbackError = self.cachedQueue ? "缓存已被清理，请从曲库重新在线播放。" : error.localizedDescription
                    if self.cachedQueue { await self.refreshCache() }
                }
            }
        }
        if autoplay { savePosition() }
    }

    private func begin(_ track: Track, audio: ResolvedAudio) {
        resolving = false
        currentAudio = audio
        cached = audio.cached
        let source = settings.lines.first(where: { $0.id == audio.source })?.name ?? audio.source
        playbackLabel = audio.cached ? audio.label : "\(source) · \(audio.label)"
        player.play(track, url: audio.url, startAt: library.position)
        updatePreload()
        cacheIfNeeded()
    }

    private func recover(_ track: Track, failedURL: URL, position: Double) {
        guard library.current?.id == track.id else { return }
        slowUntil = Date().addingTimeInterval(120)
        library.remember(position, for: track.id)
        if !recovered {
            activate(ignoring: failedURL)
        } else {
            waitingForConnection = connection.offline
            playbackError = "播放中断，轻点重试或换个版本。"
        }
    }

    private func cacheIfNeeded() {
        guard let audio = currentAudio, let track = library.current, !cached, settings.cacheMB > 0,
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
        cached = false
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
        if filesOnly && !cachedIDs.contains(track.id) { return }
        preloadTask = Task { [weak self] in
            // Current-track buffering always wins. Give it a head start.
            try? await Task.sleep(for: .seconds(3))
            guard let self, !Task.isCancelled, self.player.isPlaying,
                  let audio = try? await PlaybackResolver.find(track, config: self.settings, lx: self.lx,
                        constrained: self.conserveData, offline: filesOnly || self.connection.offline || self.cachedQueue || self.conserveData,
                        pool: self.catalogMatches),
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
            let activeSource = currentAudio?.source ?? library.current?.online?.source
            let disabled = !config.active.contains(where: { $0.id == activeSource })
            if old.quality != config.quality, old.lines == config.lines, old.audioEndpoint == config.audioEndpoint,
               let current = library.current, let song = current.online, let audio = currentAudio, !resolving {
                // A preference must not turn "已缓存" into a network queue or
                // interrupt a fixed-quality stream just to request the same URL.
                let canChoose = config.endpointSources.contains(song.source) ||
                    lx.sources[song.source] != nil || lx.sources[audio.source] != nil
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
                constrained: self.conserveData, offline: self.connection.offline, pool: self.catalogMatches)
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
        if library.current?.online != nil, resolving || player.wantsPlayback || playbackError != nil {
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
        let local = library.radio(mode, offlineCache: connection.offline ? cachedIDs : nil).filter { item in
            guard !library.isDisliked(item) else { return false }
            if item.online == nil, item.title == SampleSong.title, item.artist == "小熊音乐",
               !library.isFavorite(item) { return false }
            return query.isEmpty || [item.title, item.artist, item.genre ?? ""].joined(separator: " ").localizedCaseInsensitiveContains(query)
        }
        let network = settings.active.filter {
            $0.id == "wy" || lx.sources[$0.id] != nil || settings.endpointSources.contains($0.id)
        }
        guard mode != .favorites, !connection.offline, let source = network.first(where: { $0.id == "wy" }) ?? network.first else {
            tune(local, mode: mode, mood: mood)
            return
        }
        let seed = query.isEmpty ? radioSeed(mode) : query
        tuning = true
        stationTask = Task { [weak self] in
            guard let self else { return }
            let result: [Track]
            do {
                result = try await CatalogSearch.search(seed, source: source.id)
            } catch {
                guard !Task.isCancelled else { return }
                self.tuning = false
                if !local.isEmpty {
                    self.tune(local, mode: mode, mood: mood)
                } else {
                    self.message = "暂时无法从\(source.name)获取歌曲，已保留当前队列。请稍后重试，或去「我的」听本地和已缓存的歌。"
                }
                return
            }
            guard !Task.isCancelled else { return }
            let rejected = self.library.collection.filter(self.library.isDisliked)
            var fresh = result.filter { song in
                if rejected.contains(where: { SongMatch.sameRecording(song, $0) }) { return false }
                guard let item = self.saved(song) else { return true }
                return !self.library.isDisliked(item) && self.library.stats[item.id]?.lastPlayedAt == nil
            }
            fresh.shuffle()
            var queue = [Track]()
            var known = Set<String>()
            func append(_ item: Track) {
                let identity = "\(item.title)\n\(item.artist)".lowercased()
                if known.insert(identity).inserted { queue.append(item) }
            }
            // Keep favorites familiar while leaving space for discovery.
            let favorNew = mode == .discovery || !query.isEmpty
            for index in 0..<max(local.count, fresh.count) {
                if favorNew, index < fresh.count { append(fresh[index]) }
                if index < local.count { append(local[index]) }
                if !favorNew, index < fresh.count { append(fresh[index]) }
            }
            self.tuning = false
            self.tune(Array(queue.prefix(24)), mode: mode, mood: mood)
        }
    }

    private func radioSeed(_ mode: RadioMode) -> String {
        let defaults = mode == .dj ? ["DJ 舞曲", "电子音乐", "夜跑音乐"] : ["轻音乐", "华语民谣", "爵士", "钢琴曲"]
        let scored = RecommendationEngine.rank(library.collection, stats: library.stats)
        let picks = scored.filter { entry in
            let history = library.stats[entry.id] ?? ListeningStats()
            return !history.isDisliked && (history.isFavorite || history.listeningSeconds > 30 || history.completions > 0)
                && entry.track.artist != "小熊音乐"
        }
        guard let preferred = picks.prefix(5).randomElement()?.track else { return defaults.randomElement() ?? "轻音乐" }
        let genre = preferred.genre?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let seed = !genre.isEmpty && (mode == .discovery || Bool.random()) ? genre : preferred.artist
        guard !seed.isEmpty && seed != "未知歌手" else { return defaults.randomElement() ?? "民谣" }
        return mode == .dj ? "\(seed) DJ" : seed
    }

    private func tune(_ tracks: [Track], mode: RadioMode, mood: String?) {
        catalogMatches = tracks
        let queue = collect(tracks)
        guard let first = queue.first else {
            if connection.offline {
                message = "当前离线，没有匹配的本地或已缓存歌曲。可前往「我的」查看已缓存的音乐。"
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
        activate(automaticSkips: min(4, queue.count - 1))
    }

    // MARK: - Metadata

    func repairCurrent() {
        guard let track = library.current else { return }
        repair(track, manual: true)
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
        repairTask = Task { [weak self] in
            var result = await MetadataRepair.repair(track, needsLyrics: needsLyrics, needsCover: needsCover, allowLookup: lookup)
            guard !Task.isCancelled, let self, self.library.current == track else { return }
            if lookup, needsLyrics, result.lyrics == nil, let origin = track.online?.source, self.lx.sources[origin] != nil,
               let text = try? await self.lx.lyrics(track), !Lyrics(text).lines.isEmpty {
                result.lyrics = text
            }
            guard !Task.isCancelled, self.library.current == track else { return }
            var modified = false
            do {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                if let image = result.artwork, !fileManager.fileExists(atPath: cover.path) {
                    try image.write(to: cover, options: .atomic)
                    self.artworkRevision += 1
                    modified = true
                }
                if let text = result.lyrics, !fileManager.fileExists(atPath: lrc.path) {
                    try text.write(to: lrc, atomically: true, encoding: .utf8)
                    self.loadLyrics()
                    modified = true
                }
                if track != result.track {
                    self.library.update(result.track)
                    self.savePosition()
                    modified = true
                }
                if modified { self.player.refreshMetadata(result.track) }
                if manual { self.message = modified ? "已补齐找到的歌曲资料。" : "没有找到可补充的匹配资料，已保留原内容。" }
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
