import Foundation

struct UserPlaylist: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var name: String
    var trackIDs: [UUID]
}

/// The queue may be a subset of the library, for instance when playing favorites.
struct MusicLibrary: Codable, Equatable, Sendable {
    private(set) var tracks: [Track] = []
    private(set) var stats: [UUID: ListeningStats] = [:]
    private(set) var queue = PlaybackQueue()
    private(set) var position: Double = 0
    private(set) var playlists: [UserPlaylist] = []
    private(set) var totalListeningSeconds: Double = 0

    private struct Adjustment: Equatable, Codable, Sendable {
        let id: UUID
        let recording: SongMatch.RecordingKey?
        let duration: Double
        let lyricOffsetSeconds: Double

        func matches(_ track: Track, key: SongMatch.RecordingKey?) -> Bool {
            id == track.id || (key != nil && recording == key && SongMatch.compatibleDuration(duration, track.duration))
        }
    }
    private var adjustments: [Adjustment] = []

    func lyricOffsetSeconds(for track: Track) -> Double {
        guard !adjustments.isEmpty else { return 0 }
        if let exact = adjustments.last(where: { $0.id == track.id }) { return exact.lyricOffsetSeconds }
        let key = SongMatch.recordingKey(title: track.title, artist: track.artist)
        return adjustments.last(where: { $0.matches(track, key: key) })?.lyricOffsetSeconds ?? 0
    }

    mutating func setLyricOffset(_ seconds: Double, for track: Track) {
        guard seconds.isFinite else { return }
        let key = SongMatch.recordingKey(title: track.title, artist: track.artist)
        adjustments.removeAll { $0.matches(track, key: key) }
        let value = (min(30, max(-30, seconds)) * 2).rounded() / 2
        guard value != 0 else { return }
        adjustments.append(Adjustment(id: track.id, recording: key, duration: track.duration, lyricOffsetSeconds: value))
    }

    var current: Track? { track(queue.currentID) }
    var collection: [Track] { tracks.filter { $0.queueOnly != true } }

    private mutating func retainSong(_ id: UUID?) {
        if let id, let index = tracks.firstIndex(where: { $0.id == id }), tracks[index].queueOnly == true {
            tracks[index].queueOnly = nil
        }
    }

    var history: [Track] {
        tracks.compactMap { track in
            stats[track.id]?.lastPlayedAt.map { (track, $0) }
        }.sorted { $0.1 > $1.1 }.map(\.0)
    }

    func track(_ id: UUID?) -> Track? {
        guard let id else { return nil }
        return tracks.first { $0.id == id }
    }

    func isFavorite(_ track: Track) -> Bool { stats[track.id]?.isFavorite == true }
    func isDisliked(_ track: Track) -> Bool { stats[track.id]?.isDisliked == true }

    @discardableResult
    mutating func createPlaylist(_ name: String) -> UserPlaylist? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !playlists.contains(where: {
            $0.name.caseInsensitiveCompare(name) == .orderedSame
        }) else { return nil }
        let playlist = UserPlaylist(id: UUID(), name: name, trackIDs: [])
        playlists.append(playlist)
        return playlist
    }

    // Bulk import retains queue-only songs in linear time and preserves remote order.
    mutating func savePlaylist(_ name: String, tracks ordered: [Track]) -> Bool {
        let available = Set(tracks.map(\.id))
        var kept = Set<UUID>()
        let ids = ordered.map(\.id).filter { available.contains($0) && kept.insert($0).inserted }
        guard !ids.isEmpty, createPlaylist(name) != nil else { return false }
        playlists[playlists.count - 1].trackIDs = ids
        for i in tracks.indices where kept.contains(tracks[i].id) { tracks[i].queueOnly = nil }
        return true
    }

    mutating func deletePlaylist(_ id: UUID) {
        playlists.removeAll { $0.id == id }
    }

    mutating func add(_ track: Track, to playlistID: UUID) {
        guard self.track(track.id) != nil,
              let index = playlists.firstIndex(where: { $0.id == playlistID }),
              !playlists[index].trackIDs.contains(track.id) else { return }
        playlists[index].trackIDs.append(track.id)
        retainSong(track.id)
    }

    mutating func remove(_ track: Track, from playlistID: UUID) {
        guard let index = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        playlists[index].trackIDs.removeAll { $0 == track.id }
    }

    func tracks(in playlist: UserPlaylist) -> [Track] {
        guard let saved = playlists.first(where: { $0.id == playlist.id }) else { return [] }
        let byID = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return saved.trackIDs.compactMap { byID[$0] }
    }

    mutating func add(_ incoming: [Track]) {
        var known = Set(tracks.map(\.id))
        let wholeLibrary = known == Set(queue.ids)
        let newTracks = incoming.filter { known.insert($0.id).inserted }
        tracks += newTracks
        if wholeLibrary || queue.ids.isEmpty { queue.append(newTracks.map(\.id)) }
    }

    mutating func update(_ track: Track) {
        guard let index = tracks.firstIndex(where: { $0.id == track.id }) else { return }
        var updated = track
        updated.queueOnly = nil
        if !updated.duration.isFinite || updated.duration < 0 { updated.duration = tracks[index].duration }
        tracks[index] = updated
        if queue.currentID == updated.id { remember(position, for: updated.id) }
    }

    mutating func select(_ track: Track, in collection: [Track]? = nil) {
        guard self.track(track.id) != nil else { return }
        if let collection {
            let available = Set(tracks.map(\.id))
            let ids = collection.map(\.id).filter(available.contains)
            guard ids.contains(track.id) else { return }
            queue = PlaybackQueue(ids: ids, startingAt: track.id, mode: queue.mode)
            let retained = Set(ids)
            tracks.removeAll { $0.queueOnly == true && !retained.contains($0.id) }
        } else if queue.ids.contains(track.id) {
            queue.select(track.id)
        } else {
            queue = PlaybackQueue(ids: tracks.map(\.id), startingAt: track.id, mode: queue.mode)
        }
        retainSong(queue.currentID)
        position = 0
    }

    mutating func setMode(_ mode: PlayMode) { queue.setMode(mode) }

    mutating func advance(automatic: Bool = false) {
        queue.advance(automatic: automatic)
        retainSong(queue.currentID)
        position = 0
    }

    mutating func previous() {
        queue.previous()
        retainSong(queue.currentID)
        position = 0
    }

    mutating func remove(_ track: Track) {
        let isCurrent = queue.currentID == track.id
        tracks.removeAll { $0.id == track.id }
        stats[track.id] = nil
        for index in playlists.indices { playlists[index].trackIDs.removeAll { $0 == track.id } }
        queue.remove(track.id)
        if queue.ids.isEmpty { queue.append(tracks.map(\.id)) }
        retainSong(queue.currentID)
        if isCurrent { position = 0 }
    }

    mutating func toggleFavorite(_ track: Track) {
        guard self.track(track.id) != nil else { return }
        retainSong(track.id)
        stats[track.id, default: ListeningStats()].isFavorite.toggle()
        if isFavorite(track) { stats[track.id]?.isDisliked = false }
    }

    mutating func toggleDislike(_ track: Track) {
        guard self.track(track.id) != nil else { return }
        retainSong(track.id)
        stats[track.id, default: ListeningStats()].isDisliked.toggle()
        if isDisliked(track) { stats[track.id]?.isFavorite = false }
    }

    /// Accept elapsed listening intervals only. Playhead position may change because of a seek.
    mutating func recordListening(_ seconds: Double, for id: UUID) {
        guard seconds.isFinite, seconds > 0, queue.currentID == id || track(id) != nil else { return }
        let total = totalListeningSeconds + seconds
        let perTrack = (stats[id]?.listeningSeconds ?? 0) + seconds
        guard total.isFinite, perTrack.isFinite else { return }
        totalListeningSeconds = total
        stats[id, default: ListeningStats()].listeningSeconds = perTrack
    }

    mutating func markPlayed(_ id: UUID, now: Date = Date()) {
        guard track(id) != nil else { return }
        retainSong(id)
        stats[id, default: ListeningStats()].lastPlayedAt = now
    }

    mutating func recordExit(_ id: UUID, completed: Bool, listened: Double) {
        guard let track = track(id) else { return }
        if completed {
            stats[id, default: ListeningStats()].completions += 1
        } else if listened >= 1 && listened < min(30, track.duration / 2) {
            stats[id, default: ListeningStats()].skips += 1
        }
    }

    mutating func remember(_ seconds: Double, for id: UUID) {
        guard let current, current.id == id, seconds.isFinite else { return }
        position = max(0, min(seconds, current.duration))
    }

    mutating func reconcile() {
        var known = Set<UUID>()
        tracks = tracks.filter { known.insert($0.id).inserted }
        stats = stats.filter { known.contains($0.key) }
        var playlistIDs = Set<UUID>()
        playlists = playlists.filter { playlistIDs.insert($0.id).inserted }
        for index in playlists.indices {
            var seen = Set<UUID>()
            playlists[index].trackIDs = playlists[index].trackIDs.filter {
                known.contains($0) && seen.insert($0).inserted
            }
        }
        let oldID = queue.currentID
        for id in queue.ids where !known.contains(id) { queue.remove(id) }
        if queue.ids.isEmpty { queue.append(tracks.map(\.id)) }
        if queue.currentID != oldID || current == nil { position = 0 }
        if let current { remember(position, for: current.id) }
    }
}

extension MusicLibrary {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        adjustments = try values.decodeIfPresent([Adjustment].self, forKey: .adjustments) ?? []
        adjustments.removeAll { !(-30...30).contains($0.lyricOffsetSeconds) }
        tracks = try values.decode([Track].self, forKey: .tracks)
        stats = try values.decode([UUID: ListeningStats].self, forKey: .stats)
        queue = try values.decode(PlaybackQueue.self, forKey: .queue)
        position = try values.decode(Double.self, forKey: .position)
        // The original index has no playlist or duration fields. Do not infer time from seeks.
        playlists = try values.decodeIfPresent([UserPlaylist].self, forKey: .playlists) ?? []
        totalListeningSeconds = max(0, try values.decodeIfPresent(Double.self, forKey: .totalListeningSeconds) ?? 0)
    }
}

enum LibraryFiles {
    static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BearMusic", isDirectory: true)
    }

    static func folder(for id: UUID, at root: URL = root) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    static func audioURL(for track: Track, at root: URL = root) -> URL {
        // Only the UUID and a validated extension participate in a filesystem path.
        let suffix = (track.filename as NSString).pathExtension.lowercased()
        let valid = !suffix.isEmpty && suffix.count <= 8 &&
            suffix.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return folder(for: track.id, at: root).appendingPathComponent("audio." + (valid ? suffix : "dat"))
    }

    static func artworkURL(for track: Track, at root: URL = root) -> URL {
        folder(for: track.id, at: root).appendingPathComponent("cover.jpg")
    }

    static func lyricsURL(for track: Track, at root: URL = root) -> URL {
        folder(for: track.id, at: root).appendingPathComponent("lyrics.lrc")
    }

    static func load(at root: URL = root) throws -> MusicLibrary? {
        let url = root.appendingPathComponent("library.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        var result = try JSONDecoder().decode(MusicLibrary.self, from: Data(contentsOf: url))
        result.reconcile()
        return result
    }

    static func save(_ library: MusicLibrary, at root: URL = root) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(library).write(
            to: root.appendingPathComponent("library.json"), options: .atomic
        )
    }

    static func matchLyrics(named filename: String, in tracks: [Track]) -> Track? {
        func stem(_ name: String) -> String {
            (name as NSString).deletingPathExtension.lowercased()
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let matches = tracks.filter { stem($0.filename) == stem(filename) }
        return matches.count == 1 ? matches.first : nil
    }
}
