import Foundation

/// Everything dictated in a recent period as one plain text, oldest first.
public enum RecentRange: String, CaseIterable, Identifiable, Sendable {
    case hour = "Last hour"
    case twoHours = "Last 2 hours"
    case today = "Today"
    public var id: String { rawValue }

    func start(now: Date, calendar: Calendar) -> Date {
        switch self {
        case .hour: return now.addingTimeInterval(-3600)
        case .twoHours: return now.addingTimeInterval(-7200)
        case .today: return calendar.startOfDay(for: now)
        }
    }
}

public struct RecentDictations: Equatable, Sendable {
    public let text: String
    public let count: Int
    /// The saved list is full and does not reach back to the start of the period.
    public let mayBeCut: Bool

    /// `entries` is newest first, as stored.
    public static func collect(_ entries: [HistoryEntry], range: RecentRange, now: Date = Date(), calendar: Calendar = .current) -> RecentDictations {
        let start = range.start(now: now, calendar: calendar)
        let rows = entries.filter { $0.date >= start && $0.date <= now }.sorted { $0.date < $1.date }
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.calendar = calendar
        clock.timeZone = calendar.timeZone
        clock.dateFormat = "HH:mm"
        // The time has its own line, so it never disturbs right-to-left text.
        let text = rows.map { clock.string(from: $0.date) + "\n" + $0.text }.joined(separator: "\n\n")
        let oldest = entries.map(\.date).min() ?? .distantPast
        return .init(text: text, count: rows.count, mayBeCut: entries.count >= TranscriptHistory.limit && oldest > start)
    }

    public func notice(for range: RecentRange) -> String {
        guard count > 0 else { return "No dictations: \(range.rawValue.lowercased())" }
        return "Copied \(count) dictation\(count == 1 ? "" : "s")" + (mayBeCut ? " · earlier ones may be missing" : "")
    }

    public static let savingOff = "History saving is off"
}
