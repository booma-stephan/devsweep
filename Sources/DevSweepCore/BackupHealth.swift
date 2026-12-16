import Foundation

/// Whether Time Machine has a recent backup. Local snapshots may be the only way to get
/// a deleted file back when it doesn't.
public enum BackupHealth: Equatable, Sendable {
    /// No backup disk is set up.
    case notSetUp
    /// A backup disk is set up, but no backup has completed.
    case neverCompleted
    case lastCompleted(Date)
    /// The settings couldn't be read.
    case unknown

    /// Time Machine can be set to back up weekly, so allow for one missed week.
    public static let maxAgeDays: Double = 14

    public static func current() -> BackupHealth {
        // `defaults` can read this without Full Disk Access; opening the file can't.
        let result = Shell.run("defaults", ["export", "/Library/Preferences/com.apple.TimeMachine", "-"], timeout: 30)
        return result.ok ? parse(Data(result.stdout.utf8)) : .unknown
    }

    static func parse(_ plist: Data) -> BackupHealth {
        guard let root = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any] else {
            return .unknown
        }
        guard let destinations = root["Destinations"] as? [[String: Any]], !destinations.isEmpty else { return .notSetUp }
        // AttemptDates also counts failed backups. SnapshotDates lists the completed ones.
        let completed = destinations.flatMap { $0["SnapshotDates"] as? [Date] ?? [] }
        return completed.max().map(BackupHealth.lastCompleted) ?? .neverCompleted
    }

    public func isRecent(now: Date = Date()) -> Bool {
        guard case let .lastCompleted(date) = self else { return false }
        return now.timeIntervalSince(date) <= Self.maxAgeDays * 86_400
    }

    public var summary: String {
        switch self {
        case .notSetUp: "Time Machine has no backup disk."
        case .neverCompleted: "Time Machine hasn't completed a backup yet."
        case let .lastCompleted(date): "Last completed backup: \(date.formatted(date: .long, time: .omitted))."
        case .unknown: "Couldn't check when Time Machine last completed a backup."
        }
    }
}
