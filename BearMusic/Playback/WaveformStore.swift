import AVFoundation

/// Serializes decoding and cache deletion independently of the playback thread.
actor WaveformStore {
    private struct Entry: Codable {
        let size: Int
        let samples: [Float]
    }

    private let directory: URL?

    init(directory: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
        .first?.appendingPathComponent("Waveforms-v1", isDirectory: true)) {
        self.directory = directory
    }

    private func cacheURL(_ id: UUID) -> URL? {
        directory?.appendingPathComponent(id.uuidString).appendingPathExtension("plist")
    }

    func remove(_ id: UUID) {
        guard let url = cacheURL(id) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    func samples(for id: UUID, at url: URL) throws -> [Float] {
        try Task.checkCancellation()
        // Imports are immutable. Replacing a track assigns a new UUID.
        let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        if let cache = cacheURL(id),
           let data = try? Data(contentsOf: cache),
           let entry = try? PropertyListDecoder().decode(Entry.self, from: data),
           entry.size == size,
           (1...WaveformEnvelope.resolution).contains(entry.samples.count),
           entry.samples.allSatisfy({ (0...1).contains($0) }) {
            return entry.samples
        }

        let samples = try Self.decode(url)
        try Task.checkCancellation()
        if !samples.isEmpty, let cache = cacheURL(id), let size {
            let entry = Entry(size: size, samples: samples)
            // A full or purged cache must never prevent displaying decoded data.
            if let data = try? PropertyListEncoder().encode(entry) {
                try? FileManager.default.createDirectory(
                    at: cache.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try? data.write(to: cache, options: .atomic)
            }
        }
        return samples
    }

    private static func decode(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let length = Int(file.length)
        let format = file.processingFormat
        guard length > 0, length <= Int.max / WaveformEnvelope.resolution,
              format.channelCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_384) else { return [] }
        var envelope = WaveformEnvelope(frameCount: length)
        var offset = 0
        while offset < length {
            try Task.checkCancellation()
            let requested = min(Int(buffer.frameCapacity), length - offset)
            try file.read(into: buffer, frameCount: AVAudioFrameCount(requested))
            let count = Int(buffer.frameLength)
            guard count > 0, let channels = buffer.floatChannelData else { break }
            for index in 0..<Int(format.channelCount) {
                let samples = UnsafeBufferPointer(start: channels[index], count: count)
                envelope.append(samples, startingAt: offset)
            }
            offset += count
        }
        return offset > 0 ? envelope.normalized() : []
    }
}
