import Foundation

/// Stores only finished text. A serial queue keeps bounded file operations off the microphone and UI.
public struct HistoryEntry: Identifiable, Equatable, Sendable, Codable {
    public let id: UUID
    public let date: Date
    public let text: String
    public let status: DeliveryStatus

    public init(id: UUID, text: String, status: DeliveryStatus, date: Date = Date()) {
        self.id = id
        self.date = date
        self.text = text
        self.status = status
    }
}

public final class TranscriptHistory: @unchecked Sendable {
    /// The newest ones always stay. Everything from the last day stays too, up to the hard cap.
    public static let limit = 100
    public static let dayLimit = 1000
    public static let correctionsFile = "corrections.json"

    /// `entries` is newest first.
    static func retained(_ entries: [HistoryEntry], now: Date = Date()) -> [HistoryEntry] {
        let dayAgo = now.addingTimeInterval(-25 * 3600)
        return entries.prefix(dayLimit).enumerated().filter { $0.offset < limit || $0.element.date >= dayAgo }.map(\.element)
    }

    private let queue = DispatchQueue(label: "local.justdaber.JustDaber.history", qos: .utility)
    private let file: URL
    public init(directory: URL = SettingsStore.defaultAppSupportDirectory) {
        file = directory.appendingPathComponent("History", isDirectory: true).appendingPathComponent("transcripts.json")
    }

    public static func maySave(enabled: Bool, strict: Bool, reason: DeliveryBlockReason?) -> Bool {
        guard enabled && !strict else { return false }
        switch reason {
        case .securePasswordField, .sessionCancelled, .screenLocked, .emptySpeech:
            return false
        default: return true
        }
    }

    public func append(_ item: HistoryEntry, onError: @escaping @Sendable () -> Void) {
        guard !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !DictationOutput.containsArabic(item.text) else { return }
        queue.async {
            do {
                var entries = try self.read().filter { $0.id != item.id }
                entries.insert(item, at: 0)
                try self.save(Self.retained(entries))
            } catch { onError() }
        }
    }

    public func list() async throws -> [HistoryEntry] {
        try await withCheckedThrowingContinuation { cont in
            queue.async { cont.resume(with: Result { try self.read() }) }
        }
    }

    /// Also deletes the recording of the same dictation, if there is one.
    public func delete(_ id: UUID?) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async {
                cont.resume(with: Result {
                    try RecordingLog.remove(id, in: self.file.deletingLastPathComponent().deletingLastPathComponent())
                    if let id { try self.save(self.read().filter { $0.id != id }) }
                    else {
                        try self.save([])
                        let corrections = self.file.deletingLastPathComponent().appendingPathComponent(Self.correctionsFile)
                        for extra in [self.damagedFile, corrections] where FileManager.default.fileExists(atPath: extra.path) {
                            try FileManager.default.removeItem(at: extra)
                        }
                    }
                })
            }
        }
    }

    public func finishPendingWrites() { queue.sync {} }

    private var damagedFile: URL { file.deletingLastPathComponent().appendingPathComponent("transcripts-damaged.json") }

    private func read() throws -> [HistoryEntry] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let data = try Data(contentsOf: file)
        do { return try JSONDecoder().decode([HistoryEntry].self, from: data) } catch {
            // One unreadable file must not stop every later save. Keep it aside and start a new list.
            try? FileManager.default.removeItem(at: damagedFile)
            try FileManager.default.moveItem(at: file, to: damagedFile)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: damagedFile.path)
            return []
        }
    }

    private func save(_ entries: [HistoryEntry]) throws {
        let fm = FileManager.default
        if entries.isEmpty {
            if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
            return
        }
        var dir = file.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try dir.setResourceValues(values)
        try JSONEncoder().encode(entries).write(to: file, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
