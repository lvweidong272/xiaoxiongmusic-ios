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
