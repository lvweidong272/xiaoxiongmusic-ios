import Foundation

/// A retry belongs to a single play request. Getting a few good packets must
/// not turn an intermittent connection into an infinite reconnect loop.
struct StreamPolicy {
    static let timeout: Duration = .seconds(18)
    private var attempts = 0
    private(set) var position: Double
    private(set) var duration: Double
    private(set) var pendingSeek: Double?

    init(startAt: Double, duration: Double) {
        self.duration = Self.validDuration(duration) ?? 0
        self.position = Self.clamp(startAt, to: self.duration)
        if self.duration > 0, self.position == self.duration { self.position = 0 }
        self.pendingSeek = self.position > 0 ? self.position : nil
    }

    static func accepts(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.isEmpty == false
    }

    static func validDuration(_ seconds: Double) -> Double? {
        seconds.isFinite && seconds > 0 ? seconds : nil
    }

    mutating func updateDuration(_ seconds: Double) {
        guard let actual = Self.validDuration(seconds) else { return }
        duration = actual
        position = min(position, duration)
        if pendingSeek != nil { pendingSeek = position }
    }

    mutating func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        position = Self.clamp(seconds, to: duration)
        pendingSeek = position
    }

    mutating func didSeek() { pendingSeek = nil }

    mutating func record(_ seconds: Double) {
        // A time update from the previous playback head can arrive while
        // a seek is waiting for the network or a new decoder.
        guard pendingSeek == nil, seconds.isFinite, seconds >= 0 else { return }
        position = Self.clamp(seconds, to: duration)
    }

    mutating func retryDelay() -> Duration? {
        guard attempts < 2 else { return nil }
        attempts += 1
        pendingSeek = position > 0 ? position : nil
        return attempts == 1 ? .seconds(1) : .seconds(3)
    }

    private static func clamp(_ seconds: Double, to duration: Double) -> Double {
        guard seconds.isFinite, seconds >= 0 else { return 0 }
        return duration > 0 ? min(seconds, duration) : seconds
    }
}
