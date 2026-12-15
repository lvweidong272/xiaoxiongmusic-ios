import Foundation

/// Search, same-recording matching and lyric matching share a short in-memory
/// cache and the provider's cooldown. No media addresses are persisted here.
actor CatalogRequests {
    struct Page: Sendable {
        let data: Data
        let tracks: [Track]
        let cursor: String
        var cacheMetadata = false
    }
    private struct Entry {
        let page: Page
        let expires: ContinuousClock.Instant
    }
    private struct Pending {
        let task: Task<Page, Error>
        var waiters: Set<UUID>
    }
    private var cache: [URL: Entry] = [:]
    private var pending: [URL: Pending] = [:]
    private var nextStart: [String: ContinuousClock.Instant] = [:]
    private var cooldown: [String: ContinuousClock.Instant] = [:]

    func limited(_ source: String) -> Bool {
        guard let until = cooldown[source] else { return false }
        return until > .now
    }

    func clear() { cache.removeAll() }

    func load(_ url: URL, source: String, loader: @escaping @Sendable () async throws -> Page) async throws -> Page {
        try Task.checkCancellation()
        let now = ContinuousClock.now
        if let entry = cache[url], entry.expires > now { return entry.page }
        if limited(source) { throw CatalogSearch.Failure.rateLimited }
        let waiter = UUID()
        let task: Task<Page, Error>
        if var existing = pending[url] {
            existing.waiters.insert(waiter)
            pending[url] = existing
            task = existing.task
        } else {
            let slot = max(nextStart[source] ?? now, now)
            guard slot <= now.advanced(by: .seconds(3)) else { throw CatalogSearch.Failure.rateLimited }
            nextStart[source] = slot.advanced(by: .milliseconds(source == "wy" ? 950 : 300))
            task = Task {
                do {
                    if slot > now { try await Task.sleep(until: slot, clock: .continuous) }
                    try Task.checkCancellation()
                    guard !limited(source) else { throw CatalogSearch.Failure.rateLimited }
                    let page = try await loader()
                    try Task.checkCancellation()
                    if (page.cacheMetadata || !page.tracks.isEmpty) && page.data.count <= 1_048_576 {
                        cache = cache.filter { $0.value.expires > .now }
                        if cache.count >= 24, let oldest = cache.min(by: { $0.value.expires < $1.value.expires }) {
                            cache[oldest.key] = nil
                        }
                        cache[url] = Entry(page: page, expires: ContinuousClock.now.advanced(by: .seconds(600)))
                    }
                    return page
                } catch CatalogSearch.Failure.rateLimited {
                    cooldown[source] = ContinuousClock.now.advanced(by: .seconds(120))
                    throw CatalogSearch.Failure.rateLimited
                }
            }
            pending[url] = Pending(task: task, waiters: [waiter])
        }
        defer { release(url, waiter) }
        return try await withTaskCancellationHandler {
            let page = try await task.value
            try Task.checkCancellation()
            return page
        } onCancel: {
            Task { await self.release(url, waiter) }
        }
    }

    private func release(_ url: URL, _ id: UUID) {
        guard var request = pending[url], request.waiters.remove(id) != nil else { return }
        if request.waiters.isEmpty {
            request.task.cancel()
            pending[url] = nil
        } else { pending[url] = request }
    }
}
