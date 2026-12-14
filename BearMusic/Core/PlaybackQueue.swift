import Foundation

enum PlayMode: String, Codable, CaseIterable, Sendable {
    case loop
    case shuffle
    case single
}

/// The shuffle permutation belongs to the queue, so a preview never draws a new song.
struct PlaybackQueue: Codable, Equatable, Sendable {
    private var originalIDs: [UUID]
    private(set) var ids: [UUID]
    private(set) var currentID: UUID?
    private(set) var mode: PlayMode

    init(ids: [UUID] = [], startingAt start: UUID? = nil, mode: PlayMode = .loop) {
        var seen = Set<UUID>()
        let ordered = ids.filter { seen.insert($0).inserted }
        originalIDs = ordered
        self.ids = ordered
        currentID = start.flatMap { seen.contains($0) ? $0 : nil } ?? ordered.first
        self.mode = .loop
        setMode(mode)
    }

    mutating func setMode(_ newMode: PlayMode) {
        guard mode != newMode else { return }
        mode = newMode
        if mode == .shuffle, let currentID {
            ids = [currentID] + originalIDs.filter { $0 != currentID }.shuffled()
        } else {
            ids = originalIDs
        }
    }

    mutating func select(_ id: UUID) {
        guard ids.contains(id) else { return }
        currentID = id
    }

    /// Single-track repeat applies to a natural finish only. A manual skip always moves.
    func nextID(automatic: Bool = true) -> UUID? {
        if automatic && mode == .single { return currentID }
        guard let currentID, let index = ids.firstIndex(of: currentID) else { return nil }
        return ids[(index + 1) % ids.count]
    }

    @discardableResult
    mutating func advance(automatic: Bool = false) -> UUID? {
        currentID = nextID(automatic: automatic)
        return currentID
    }

    @discardableResult
    mutating func previous() -> UUID? {
        guard let id = currentID, let index = ids.firstIndex(of: id) else { return nil }
        currentID = ids[index == 0 ? ids.count - 1 : index - 1]
        return currentID
    }

    /// Preserve the existing permutation and the next item that may already be preloaded.
    mutating func append(_ newIDs: [UUID]) {
        var seen = Set(originalIDs)
        let fresh = newIDs.filter { seen.insert($0).inserted }
        guard !fresh.isEmpty else { return }
        originalIDs.append(contentsOf: fresh)
        ids.append(contentsOf: mode == .shuffle ? fresh.shuffled() : fresh)
        if currentID == nil { currentID = ids.first }
    }

    @discardableResult
    mutating func remove(_ id: UUID) -> UUID? {
        guard let index = ids.firstIndex(of: id) else { return currentID }
        originalIDs.removeAll { $0 == id }
        ids.remove(at: index)
        if currentID == id {
            currentID = index < ids.count ? ids[index] : ids.first
        }
        return currentID
    }

    private enum CodingKeys: String, CodingKey {
        case originalIDs, ids, currentID, mode
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let original = try container.decode([UUID].self, forKey: .originalIDs)
        let selected = try container.decodeIfPresent(UUID.self, forKey: .currentID)
        let mode = try container.decode(PlayMode.self, forKey: .mode)
        self.init(ids: original, startingAt: selected)
        if mode == .shuffle,
           let saved = try container.decodeIfPresent([UUID].self, forKey: .ids),
           saved.count == ids.count, Set(saved) == Set(ids) {
            ids = saved
            self.mode = .shuffle
        } else {
            setMode(mode)
        }
    }
}
