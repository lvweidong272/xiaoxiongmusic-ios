import Foundation

struct LyricLine: Identifiable, Hashable, Sendable {
    let time: TimeInterval
    let text: String
    var id: TimeInterval { time }
}

struct Lyrics: Equatable, Sendable {
    let lines: [LyricLine]
    let plainLines: [String]
    var hasSynchronizedText: Bool {
        let markers = ["纯音乐", "純音樂", "暂无歌词", "暂无同步歌词", "暂时没有歌词", "此歌曲为纯音乐",
                       "instrumental", "no lyrics", "lyrics unavailable"]
        return lines.contains { line in
            !markers.contains { line.text.lowercased().hasPrefix($0) }
        }
    }

    static func adjustedTime(_ time: Double, offset: Double) -> Double {
        max(0, time + offset)
    }

    init(_ source: String = "") {
        var grouped: [Int: [String]] = [:]
        var offset = 0
        let trim = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\u{FEFF}"))
        for raw in source.split(whereSeparator: \.isNewline) {
            var rest = raw.trimmingCharacters(in: trim)[...]
            var stamps: [Int] = []
            while rest.first == "[", let close = rest.firstIndex(of: "]") {
                let tag = rest[rest.index(after: rest.startIndex)..<close]
                if let stamp = Self.milliseconds(tag) {
                    stamps.append(stamp)
                } else if tag.lowercased().hasPrefix("offset:"),
                          let value = Int(tag.dropFirst(7).trimmingCharacters(in: .whitespaces)) {
                    offset = value
                } else {
                    break
                }
                rest = rest[rest.index(after: close)...].drop(while: \.isWhitespace)
            }
            guard !stamps.isEmpty, !rest.isEmpty else { continue }
            let text = String(rest)
            for stamp in stamps where grouped[stamp]?.last != text {
                grouped[stamp, default: []].append(text)
            }
        }

        // LRC positive offsets bring lyrics forward. Apply the file-wide tag once,
        // even when it appears after the lyrics. Keep bilingual lines together.
        var result: [LyricLine] = []
        for stamp in grouped.keys.sorted() {
            let seconds = max(0, (Double(stamp) - Double(offset)) / 1000)
            let text = grouped[stamp, default: []].joined(separator: "\n")
            if result.last?.time == seconds { result.removeLast() }
            result.append(LyricLine(time: seconds, text: text))
        }
        lines = result
        plainLines = result.isEmpty ? source.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: trim) }
            .filter { !$0.isEmpty && !$0.hasPrefix("[") } : []
    }

    /// The last line starting at or before the playhead, including after a backward seek.
    func index(at seconds: TimeInterval) -> Int? {
        guard seconds.isFinite else { return nil }
        var lower = 0, upper = lines.count
        while lower < upper {
            let mid = lower + (upper - lower) / 2
            if lines[mid].time <= seconds {
                lower = mid + 1
            } else {
                upper = mid
            }
        }
        return lower == 0 ? nil : lower - 1
    }

    private static func milliseconds(_ tag: Substring) -> Int? {
        let fields = tag.split(omittingEmptySubsequences: false) { $0 == ":" || $0 == "." }
        guard (2...3).contains(fields.count),
              tag.firstIndex(of: ":") == fields[0].endIndex,
              fields.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
              let minutes = Int(fields[0]), minutes < 1_000_000,
              let seconds = Int(fields[1]), seconds < 60 else { return nil }
        let base = (minutes * 60 + seconds) * 1000
        guard fields.count == 3 else { return base }
        let fraction = fields[2]
        guard let digits = Int(fraction.prefix(3)) else { return nil }
        return base + digits * (fraction.count == 1 ? 100 : fraction.count == 2 ? 10 : 1)
    }
}
