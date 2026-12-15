import Foundation

/// Scoped to one play command, including its automatic retries. A bad URL must
/// not bounce between providers; a failed queue must not restart from the top.
struct PlaybackRecovery: Sendable {
    private(set) var failedTracks = Set<UUID>()
    private(set) var failedURLs = Set<URL>()
    private(set) var failedSources = Set<String>()
    private(set) var firstFailedTitle: String?
    private(set) var lastFailure: String?
    static let maxTracks = 5
    static let maxURLs = 4

    mutating func reject(url: URL, source: String?) -> Bool {
        guard failedURLs.insert(url).inserted else { return false }
        if !url.isFileURL, let source { failedSources.insert(source) }
        return failedURLs.count < Self.maxURLs
    }

    mutating func next(after track: Track, error: String, in library: MusicLibrary,
                       station: RadioMode?, available: Set<UUID>?) -> Track? {
        firstFailedTitle = firstFailedTitle ?? track.title
        lastFailure = error
        guard library.current?.id == track.id, failedTracks.insert(track.id).inserted,
              failedTracks.count < Self.maxTracks else { return nil }
        var queue = library.queue
        for _ in 0..<max(0, queue.ids.count - 1) {
            guard let next = library.track(queue.advance(automatic: false)) else { return nil }
            if failedTracks.contains(next.id) { continue }
            if let available, next.online != nil, !available.contains(next.id) { continue }
            if station != nil && library.isDisliked(next) { continue }
            if station == .dj && !DJSelection.accepts(next) { continue }
            if station == .favorites && !library.isFavorite(next) { continue }
            failedURLs.removeAll()
            failedSources.removeAll()
            return next
        }
        return nil
    }
}
