import AVFoundation
import Foundation
import UIKit

/// A single import runs off the main actor. Only copies in the app container
/// survive after the picker has relinquished access to the provider's URLs.
actor AudioImporter {
    struct Result: Sendable {
        var imported: [Track] = []
        var lyrics: Set<UUID> = []
        var issues: [String] = []
    }

    enum Problem: LocalizedError {
        case unsupported, duplicate, unreadable, lyrics, ambiguous

        var errorDescription: String? {
            switch self {
            case .unsupported: return "不支持这种格式"
            case .duplicate: return "已在曲库中"
            case .unreadable: return "无法播放此文件"
            case .lyrics: return "请使用带时间标签的 UTF-8 或 UTF-16 LRC 歌词（最多 2 MB）"
            case .ambiguous: return "请在播放页为这首歌单独导入歌词"
            }
        }
    }

    static let extensions: Set<String> = ["mp3", "m4a", "aac", "wav", "flac", "aif", "aiff", "caf", "alac"]
    private let root: URL

    init(root: URL = LibraryFiles.root) { self.root = root }

    func read(_ urls: [URL], existing: [Track], lyricsFor target: Track?) async -> Result {
        var result = Result()
        var tracks = existing
        // Depend on filenames, not the order the document picker returns.
        let groups = Dictionary(grouping: urls) { $0.pathExtension.lowercased() == "lrc" }
        for url in (groups[false] ?? []) + (groups[true] ?? []) {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                if target != nil || url.pathExtension.lowercased() == "lrc" {
                    guard let track = target ?? LibraryFiles.matchLyrics(named: url.lastPathComponent, in: tracks)
                    else { throw Problem.ambiguous }
                    try importLyrics(url, for: track)
                    result.lyrics.insert(track.id)
                } else {
                    let track = try await copyAudio(url, existing: tracks)
                    result.imported.append(track)
                    tracks.append(track)
                }
            } catch {
                result.issues.append("\(url.lastPathComponent) · \(error.localizedDescription)")
            }
        }
        return result
    }

    private func copyAudio(_ url: URL, existing: [Track]) async throws -> Track {
        guard Self.extensions.contains(url.pathExtension.lowercased()) else { throw Problem.unsupported }
        let manager = FileManager.default
        let filename = url.lastPathComponent
        let name = url.deletingPathExtension().lastPathComponent
        var track = Track(title: name, artist: "未知歌手", album: "", filename: filename, duration: 0)
        let directory = LibraryFiles.folder(for: track.id, at: root)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let local = LibraryFiles.audioURL(for: track, at: root)
        do {
            try coordinatedRead(url) { try manager.copyItem(at: $0, to: local) }
            for other in existing where other.filename.caseInsensitiveCompare(filename) == .orderedSame {
                if manager.contentsEqual(atPath: local.path, andPath: LibraryFiles.audioURL(for: other, at: root).path) {
                    throw Problem.duplicate
                }
            }
            guard let player = try? AVAudioPlayer(contentsOf: local),
                  player.duration.isFinite, player.duration > 0 else { throw Problem.unreadable }
            track.duration = player.duration
            let asset = AVURLAsset(url: local)
            let tags = (try? await asset.load(.commonMetadata)) ?? []
            for item in tags {
                switch item.commonKey {
                case .commonKeyTitle:
                    if let value = await stringValue(item) { track.title = value }
                case .commonKeyArtist:
                    if let value = await stringValue(item) { track.artist = value }
                case .commonKeyAlbumName:
                    if let value = await stringValue(item) { track.album = value }
                case .commonKeyArtwork:
                    if let data = try? await item.load(.dataValue), data.count <= 20_000_000,
                       let cover = UIImage(data: data)?.preparingThumbnail(of: CGSize(width: 1024, height: 1024)),
                       let jpeg = cover.jpegData(compressionQuality: 0.9) {
                        try? jpeg.write(to: LibraryFiles.artworkURL(for: track, at: root), options: .atomic)
                    }
                default: break
                }
            }
            if track.artist == "未知歌手", track.title == name, let divider = name.range(of: " - ") {
                let artist = String(name[..<divider.lowerBound])
                let title = String(name[divider.upperBound...])
                if !title.isEmpty && !artist.isEmpty {
                    track.title = title
                    track.artist = artist
                }
            }
            return track
        } catch {
            try? manager.removeItem(at: directory)
            throw error
        }
    }

    private func stringValue(_ item: AVMetadataItem) async -> String? {
        guard let text = try? await item.load(.stringValue) else { return nil }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? nil : String(clean.prefix(512))
    }

    private func importLyrics(_ url: URL, for track: Track) throws {
        let source: String = try coordinatedRead(url) { url in
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let data = try file.read(upToCount: 2_000_001) ?? Data()
            guard data.count <= 2_000_000 else { throw Problem.lyrics }
            let encoding: String.Encoding = data.starts(with: [0xff, 0xfe]) ||
                data.starts(with: [0xfe, 0xff]) ? .utf16 : .utf8
            guard let text = String(data: data, encoding: encoding), !Lyrics(text).lines.isEmpty
            else { throw Problem.lyrics }
            return text
        }
        try FileManager.default.createDirectory(at: LibraryFiles.folder(for: track.id, at: root), withIntermediateDirectories: true)
        try source.write(to: LibraryFiles.lyricsURL(for: track, at: root), atomically: true, encoding: .utf8)
    }

    func importCover(_ url: URL, for track: Track) throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let jpeg: Data = try coordinatedRead(url) { fileURL in
            let file = try FileHandle(forReadingFrom: fileURL)
            defer { try? file.close() }
            let data = try file.read(upToCount: 15_000_001)
            guard let image = MetadataRepair.thumbnail(data) else { throw Problem.unreadable }
            return image
        }
        try FileManager.default.createDirectory(at: LibraryFiles.folder(for: track.id, at: root), withIntermediateDirectories: true)
        try jpeg.write(to: LibraryFiles.artworkURL(for: track, at: root), options: .atomic)
    }

    private func coordinatedRead<T>(_ url: URL, body: (URL) throws -> T) throws -> T {
        var coordinationError: NSError?
        var result: Swift.Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readableURL in
            result = Swift.Result { try body(readableURL) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw Problem.unreadable }
        return try result.get()
    }
}
