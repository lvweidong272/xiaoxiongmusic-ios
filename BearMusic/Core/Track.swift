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
    /// Verified same-recording catalog ID only. The provider must still
    /// authorize a fresh stream after an app restart or a quality change.
    var alternateCloudID: String?
    /// An unplayed suggestion belongs to the active queue, not the listener's library.
    var queueOnly: Bool?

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
