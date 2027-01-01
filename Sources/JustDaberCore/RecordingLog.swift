import AVFAudio
import Foundation

/// What was heard and written, next to the sound, so a wrong text can be read again with a new version.
public struct RecordingInfo: Codable, Sendable, Equatable {
    public var id: UUID
    public var date: Date
    public var language: String
    public var model: String
    public var version: String
    public var status: String
    /// Straight from the model, and after the dictionary and punctuation.
    public var heard: String
    public var written: String
    public var stopToDoneMs: Double
}

/// The sound of finished dictations, for finding the cause of a wrong text. Off unless switched on, and then for two weeks.
/// Files stay on this Mac and out of Time Machine. Each goes after two weeks, and the oldest go first when the folder is full.
public final class RecordingLog: @unchecked Sendable {
    public static let days: Double = 14
    public static let maxBytes = 500_000_000
    /// Shared, so a deletion can never overtake a recording that is still being written.
    private static let queue = DispatchQueue(label: "local.justdaber.JustDaber.recordings", qos: .utility)

    public let folder: URL
    private let limit: Int

    public init(directory: URL = SettingsStore.defaultAppSupportDirectory, maxBytes: Int = RecordingLog.maxBytes) {
        folder = Self.folder(in: directory)
        limit = maxBytes
    }

    static func folder(in directory: URL) -> URL { directory.appendingPathComponent("Recordings", isDirectory: true) }

    /// A failure here must never disturb the dictation, so it is silent.
    public func save(_ samples: [Float], info: RecordingInfo) {
        guard !samples.isEmpty else { return }
        Self.queue.async { [self] in
            try? write(samples, info: info)
            clean(now: Date())
        }
    }

    public func purge(now: Date = Date()) { Self.queue.async { [self] in clean(now: now) } }

    public func finishPendingWrites() { Self.queue.sync {} }

    /// One recording, or all of them.
    public static func remove(_ id: UUID?, in directory: URL) throws {
        try queue.sync {
            let fm = FileManager.default, folder = folder(in: directory)
            guard fm.fileExists(atPath: folder.path) else { return }
            guard let id else { return try fm.removeItem(at: folder) }
            for file in try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where file.lastPathComponent.contains(id.uuidString) {
                try fm.removeItem(at: file)
            }
        }
    }

    /// Number of recordings and their size on disk.
    public func usage() -> (count: Int, bytes: Int) {
        Self.queue.sync {
            let all = recordings()
            return (all.count, all.reduce(0) { $0 + $1.bytes })
        }
    }

    private func write(_ samples: [Float], info: RecordingInfo) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var place = folder, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try place.setResourceValues(values)

        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let name = "\(day.string(from: info.date))_\(info.id.uuidString)"
        let sound = folder.appendingPathComponent(name + ".flac"), text = folder.appendingPathComponent(name + ".json")
        do {
            // The file is finished when `file` goes away.
            try autoreleasepool {
                let file = try AVAudioFile(forWriting: sound, settings: [AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: 16000,
                    AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16], commonFormat: .pcmFormatFloat32, interleaved: false)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(samples.count)),
                      let channel = buffer.floatChannelData?[0] else { throw CocoaError(.fileWriteUnknown) }
                samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
                buffer.frameLength = AVAudioFrameCount(samples.count)
                try file.write(from: buffer)
            }
            try JSONEncoder().encode(info).write(to: text, options: .atomic)
            for file in [sound, text] { try fm.setAttributes([.posixPermissions: 0o600, .creationDate: info.date], ofItemAtPath: file.path) }
        } catch {
            for file in [sound, text] { try? fm.removeItem(at: file) }
            throw error
        }
    }

    private struct Recording { let name: String; let date: Date; let bytes: Int }

    /// Oldest first. A name begins with its time, so it sorts by age.
    private func recordings() -> [Recording] {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .creationDateKey])) ?? []
        return Dictionary(grouping: files) { $0.deletingPathExtension().lastPathComponent }.map { name, parts in
            let values = parts.compactMap { try? $0.resourceValues(forKeys: [.fileSizeKey, .creationDateKey]) }
            return Recording(name: name, date: values.compactMap(\.creationDate).min() ?? .distantPast, bytes: values.reduce(0) { $0 + ($1.fileSize ?? 0) })
        }.sorted { $0.name < $1.name }
    }

    private func clean(now: Date) {
        let all = recordings()
        var bytes = all.reduce(0) { $0 + $1.bytes }
        for item in all where bytes > limit || item.date < now.addingTimeInterval(-Self.days * 86400) {
            for kind in ["flac", "json"] { try? FileManager.default.removeItem(at: folder.appendingPathComponent("\(item.name).\(kind)")) }
            bytes -= item.bytes
        }
    }
}
