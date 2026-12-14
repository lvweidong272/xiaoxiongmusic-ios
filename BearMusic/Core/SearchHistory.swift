import Foundation

/// One small device-only list. Never inferred from listening history or filled
/// with sample queries. The search UI records committed terms, not keystrokes.
struct SearchHistory: Equatable, Sendable {
    static let limit = 30
    private(set) var terms: [String] = []

    mutating func record(_ value: String) {
        let term = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !term.isEmpty, term.utf8.count <= 512 else { return }
        terms.removeAll { Self.same($0, term) }
        terms.insert(term, at: 0)
        if terms.count > Self.limit { terms.removeLast(terms.count - Self.limit) }
    }

    mutating func remove(_ term: String) {
        terms.removeAll { Self.same($0, term) }
    }

    mutating func clear() { terms.removeAll() }

    private static func same(_ a: String, _ b: String) -> Bool {
        a.compare(b, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame
    }

    static func load(at root: URL = LibraryFiles.root) -> Self {
        var history = Self()
        let url = root.appendingPathComponent("SearchHistory.json")
        guard let data = try? Data(contentsOf: url), data.count <= 100_000,
              let items = try? JSONDecoder().decode([String].self, from: data) else { return history }
        for term in items.prefix(limit).reversed() { history.record(term) }
        return history
    }

    func save(at root: URL = LibraryFiles.root) throws {
        let files = FileManager.default
        var file = root.appendingPathComponent("SearchHistory.json")
        if terms.isEmpty {
            if files.fileExists(atPath: file.path) { try files.removeItem(at: file) }
            return
        }
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(terms)
        #if os(iOS)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try file.setResourceValues(attributes)
        #else
        try data.write(to: file, options: .atomic)
        #endif
    }
}
