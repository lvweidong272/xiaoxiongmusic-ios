import Foundation

struct Track: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var title: String
    var artist: String
    var album: String
    let filename: String
    var duration: Double
    let addedAt: Date
    var genre: String?
    var online: OnlineSong?

    init(
        id: UUID = UUID(),
        title: String,
        artist: String,
        album: String,
        filename: String,
        duration: Double,
        addedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.album = album
        self.filename = filename
        self.duration = duration.isFinite ? max(0, duration) : 0
        self.addedAt = addedAt
    }
}
