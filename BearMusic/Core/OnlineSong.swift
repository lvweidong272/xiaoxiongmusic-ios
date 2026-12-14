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

/// Preserve search rank within each group. A catalog with its own resolver must
/// not crowd out every result that needs a matching recording on another line.
enum PlaybackCheckBatch {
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
