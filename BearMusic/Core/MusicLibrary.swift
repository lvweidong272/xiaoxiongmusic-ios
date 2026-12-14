import Foundation

/// The queue may be a subset of the library, for instance when playing favorites.
struct MusicLibrary: Codable, Equatable, Sendable {
    private(set) var tracks: [Track] = []
    private(set) var stats: [UUID: ListeningStats] = [:]
    private(set) var queue = PlaybackQueue()
    private(set) var position: Double = 0

    var current: Track? { track(queue.currentID) }

    func track(_ id: UUID?) -> Track? {
        guard let id else { return nil }
        return tracks.first { $0.id == id }
    }

    func isFavorite(_ track: Track) -> Bool { stats[track.id]?.isFavorite == true }

    mutating func add(_ incoming: [Track]) {
        var known = Set(tracks.map(\.id))
        let wholeLibrary = known == Set(queue.ids)
        let newTracks = incoming.filter { known.insert($0.id).inserted }
        tracks += newTracks
        if wholeLibrary || queue.ids.isEmpty { queue.append(newTracks.map(\.id)) }
    }

    mutating func select(_ track: Track, in collection: [Track]? = nil) {
        guard self.track(track.id) != nil else { return }
        if let collection {
            let available = Set(tracks.map(\.id))
            let ids = collection.map(\.id).filter(available.contains)
            guard ids.contains(track.id) else { return }
            queue = PlaybackQueue(ids: ids, startingAt: track.id, mode: queue.mode)
        } else if queue.ids.contains(track.id) {
            queue.select(track.id)
        } else {
            queue = PlaybackQueue(ids: tracks.map(\.id), startingAt: track.id, mode: queue.mode)
        }
        position = 0
    }

    mutating func setMode(_ mode: PlayMode) { queue.setMode(mode) }

    mutating func advance(automatic: Bool = false) {
        queue.advance(automatic: automatic)
        position = 0
    }

    mutating func previous() {
        queue.previous()
        position = 0
    }

    mutating func remove(_ track: Track) {
        let isCurrent = queue.currentID == track.id
        tracks.removeAll { $0.id == track.id }
        stats[track.id] = nil
        queue.remove(track.id)
        if queue.ids.isEmpty { queue.append(tracks.map(\.id)) }
        if isCurrent { position = 0 }
    }

    mutating func toggleFavorite(_ track: Track) {
        guard self.track(track.id) != nil else { return }
        stats[track.id, default: ListeningStats()].isFavorite.toggle()
    }

    mutating func markPlayed(_ id: UUID, now: Date = Date()) {
        guard track(id) != nil else { return }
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
        let oldID = queue.currentID
        for id in queue.ids where !known.contains(id) { queue.remove(id) }
        if queue.ids.isEmpty { queue.append(tracks.map(\.id)) }
        if queue.currentID != oldID || current == nil { position = 0 }
        if let current { remember(position, for: current.id) }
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
