import Foundation

struct OnlineSong: Codable, Hashable, Sendable {
    var source: String
    var songID: String
    var cover: String?
    var lyric: String?
    var url: String?
    var extra: [String: String] = [:]

    var key: String { source + ":" + songID }
}

/// Apply a verified snapshot only at the resting top, where no scrolled row loses its position.
struct SearchRanking {
    private(set) var applied: [String: String] = [:]
    private var pending: [String: String]?

    mutating func submit(_ verified: [String: String]) {
        pending = verified
    }

    mutating func applyIfIdle(dragging: Bool, atTop: Bool, settled: Bool) {
        guard !dragging, settled, atTop, let pending else { return }
        applied = pending
        self.pending = nil
    }
}

/// Preserve search rank within each group. A catalog with its own resolver must
/// not crowd out every result that needs a matching recording on another line.
enum PlaybackCheckBatch {
    static func automatic(in songs: [Track], limited: Bool) -> [Track] {
        var seen = Set<String>()
        var batch = [Track]()
        for track in songs {
            guard let key = track.online?.key, seen.insert(key).inserted else { continue }
            batch.append(track)
            if batch.count == (limited ? 8 : 16) { break }
        }
        return batch
    }

    static func isVerified(_ track: Track, playable: [String: String]) -> Bool {
        guard let key = track.online?.key else { return false }
        return playable[key] != nil
    }

    static func ranked(_ songs: [Track], playable: [String: String]) -> [Track] {
        guard !playable.isEmpty else { return songs }
        var ready = [Track](), other = [Track]()
        for song in songs {
            if isVerified(song, playable: playable) { ready.append(song) }
            else { other.append(song) }
        }
        return ready + other
    }

    /// Prefer full-stream offers over unknown or explicitly restricted songs.
    /// Verify each recording only once before spending bandwidth on duplicates.
    static func suggested(in songs: [Track], offers: [String: CloudAudio], direct: Set<String>,
                          checked: Set<String>, limited: Bool) -> [Track] {
        let offered = songs.filter {
            guard let song = $0.online, song.source == "wy",
                  case .available = offers[song.songID] else { return false }
            return true
        }
        guard !offered.isEmpty else { return next(in: songs, direct: direct, checked: checked, limited: limited) }
        var unique = [Track]()
        var alternate = [Track]()
        for track in songs {
            guard let song = track.online, !checked.contains(song.key) else { continue }
            if unique.contains(where: { SongMatch.sameRecording($0, track) }) { continue }
            if song.source == "wy" {
                if case .available = offers[song.songID] { unique.append(track) }
            } else if direct.contains(song.source) || offered.contains(where: { SongMatch.sameRecording($0, track) }) {
                unique.append(track)
            } else { alternate.append(track) }
            if unique.count == (limited ? 4 : 8) { break }
        }
        if unique.isEmpty { return next(in: songs, direct: direct, checked: checked, limited: limited) }
        let count = (limited ? 4 : 8) - unique.count
        return unique + alternate.prefix(min(count, limited ? 2 : 4))
    }

    static func next(in songs: [Track], direct: Set<String>, checked: Set<String>, limited: Bool) -> [Track] {
        var seen = checked
        var primary = [Track]()
        var matches = [Track]()
        let limit = limited ? 4 : 8
        for track in songs {
            guard let song = track.online, seen.insert(song.key).inserted else { continue }
            if direct.contains(song.source) { primary.append(track) }
            else { matches.append(track) }
            if primary.count >= limit, matches.count >= limit / 2 { break }
        }
        // Looking up another edition can require a second search. Cap this
        // work, including when a single catalog is selected.
        let fallback = matches.prefix(limit / 2)
        let preferred = primary.prefix(limit - fallback.count)
        let selected = Set((Array(preferred) + Array(fallback)).map(\.id))
        var emitted = Set<String>()
        return songs.filter {
            guard selected.contains($0.id), let key = $0.online?.key else { return false }
            return emitted.insert(key).inserted
        }
    }
}
