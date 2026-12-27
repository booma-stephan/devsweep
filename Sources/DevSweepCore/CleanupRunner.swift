import Foundation

/// What started a cleanup. Stored in the history.
public enum CleanupTrigger: String, Sendable {
    case manual, scheduled, agent, command
}

/// Cleans items one by one, checking each again first. Used by the app and the command line.
public struct CleanupRunner {
    public struct Problem: Sendable {
        public let item: Candidate
        public let message: String
    }

    public struct Outcome: Sendable {
        public var cleaned: [Candidate] = []
        public var problems: [Problem] = []
        public var removedBytes: Int64 { cleaned.compactMap(\.sizeBytes).reduce(0, +) }
    }

    let settings: ScanSettings
    let backup: BackupHealth
    let historyPath: String

    public init(settings: ScanSettings, backup: BackupHealth, historyPath: String = CleanupHistory.defaultPath) {
        self.settings = settings
        self.backup = backup
        self.historyPath = historyPath
    }

    /// `isDone` is asked before each item, so cleaning can end once there's enough space.
    public func run(
        _ items: [Candidate],
        scannedAt: Date,
        trigger: CleanupTrigger,
        isDone: () -> Bool = { false },
        progress: (Int, Candidate) -> Void = { _, _ in }
    ) -> Outcome {
        var outcome = Outcome()
        guard !items.isEmpty else { return outcome }
        let processes = ProcessSnapshot.capture()
        let revalidator = Revalidator(settings: settings, processes: processes, prLookup: GitHubPRCache().lookup,
                                      sessions: .recent(days: settings.sessionDays), backup: backup)
        for (index, item) in items.enumerated() {
            if isDone() { break }
            progress(index, item)
            let problem = revalidator.problem(with: item, scannedAt: scannedAt)
                ?? Cleaner.clean(item, processes: processes, codeFolders: settings.codeFolders, protection: settings.protection)
            CleanupHistory.record(item, trigger: trigger, error: problem, to: historyPath)
            if let problem {
                outcome.problems.append(Problem(item: item, message: problem))
            } else {
                outcome.cleaned.append(item)
            }
        }
        return outcome
    }
}

/// Lets only one DevSweep clean at a time: the app, or a command an agent started.
public final class CleanupLock {
    public static let defaultPath = "~/Library/Application Support/DevSweep/clean.lock"
    private let descriptor: Int32

    /// Waits up to `wait` seconds. Nil if another DevSweep is still cleaning then.
    public init?(path: String = CleanupLock.defaultPath, wait: TimeInterval = 0) {
        let file = FileUtils.expand(path)
        try? FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        // O_CLOEXEC: a tool started while cleaning must not keep holding the lock.
        let fd = open(file, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        let deadline = Date().addingTimeInterval(wait)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard Date() < deadline else {
                close(fd)
                return nil
            }
            usleep(250_000)
        }
        descriptor = fd
    }

    deinit { close(descriptor) }
}
