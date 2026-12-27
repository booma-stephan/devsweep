import DevSweepCore
import Foundation

/// The commands people and agents can run without the app's window.
/// None of them can approve anything: that only happens in the app.
enum CommandLineTool {
    static let usage = """
        Usage: DevSweep <command>

          status               Free space, and what the last scan found
          ensure [--free GB]   Clean approved items until GB are free (default: your setting)
          clean FOLDER...      Check build folders you name. Add --confirm to delete the safe ones
          connect claude       Add the DevSweep plugin to Claude Code
          disconnect claude    Remove it again
          --scan               Print what a scan finds, without cleaning
          --folders            Print the folders a scan uses

        ensure exits with 0 when there's enough space and 1 when there isn't.
        """

    /// Leaves room for the 180 seconds the plugin allows.
    static let timeLimit: TimeInterval = 140
    /// After a cleanup, agents don't start another one for this long.
    static let pause: TimeInterval = 10 * 60

    /// Nil if the arguments aren't a command, so the app should start.
    static func run(_ args: [String]) -> Int32? {
        // macOS passes its own arguments, starting with "-", to apps it opens.
        guard let command = args.first, !command.hasPrefix("-") || command == "--help" else { return nil }
        Prefs.register()
        Prefs.migrate()
        switch (command, args.dropFirst().first) {
        case ("status", nil):
            print(status())
            return 0
        case ("ensure", _):
            guard let target = target(args) else { return fail(usage, 64) }
            let result = ensure(target: target)
            print(result.message)
            return free() >= target ? 0 : 1
        case ("clean", _):
            let paths = args.dropFirst().filter { $0 != "--confirm" }
            guard !paths.isEmpty, !paths.contains(where: { $0.hasPrefix("-") }) else { return fail(usage, 64) }
            return clean(paths, confirmed: args.contains("--confirm"))
        case ("hook", "session-start"):
            if free() < gigabytes(Prefs.lowSpaceGB) { print(sessionNote()) }
            return 0
        case ("hook", "before-command"):
            return beforeCommand(FileHandle.standardInput.readDataToEndOfFile())
        case ("connect", "claude"):
            if let error = connection.connect() { return fail(error, 1) }
            print("Connected. New Claude Code sessions check disk space before heavy commands.")
            return 0
        case ("disconnect", "claude"):
            if let error = connection.disconnect() { return fail(error, 1) }
            print("Disconnected.")
            return 0
        case ("help", _), ("--help", _):
            print(usage)
            return 0
        default:
            return fail(usage, 64)
        }
    }

    static var connection: ClaudeConnection {
        ClaudeConnection(marketplace: Bundle.main.bundlePath + "/Contents/Resources/claude-marketplace")
    }

    // MARK: Space

    static func gigabytes(_ key: String) -> Int64 {
        Int64(UserDefaults.standard.integer(forKey: key)) * 1_000_000_000
    }

    static func free() -> Int64 {
        #if DEBUG
        if let fake = ProcessInfo.processInfo.environment["DEVSWEEP_TEST_FREE_GB"].flatMap(Int64.init) { return fake * 1_000_000_000 }
        #endif
        return FileUtils.diskSpace().free
    }

    private static func target(_ args: [String]) -> Int64? {
        if args.count == 1 { return gigabytes(Prefs.agentTargetGB) }
        guard args.count == 3, args[1] == "--free", let gb = Int64(args[2]), (1...10_000).contains(gb) else { return nil }
        return gb * 1_000_000_000
    }

    /// Cleans approved items, largest first, until `target` is free.
    static func ensure(target: Int64) -> (cleaned: Bool, message: String) {
        let start = Date()
        guard free() < target else { return (false, "\(ByteFormat.string(free())) free. Nothing to do.") }
        let rules = Prefs.approvedRules
        guard Prefs.mode == .afterFirst, !rules.isEmpty else {
            return (false, "\(ByteFormat.string(free())) free. Nothing is approved for automatic cleaning, so nothing was cleaned.")
        }
        guard let lock = CleanupLock(wait: 60) else {
            return (false, "\(ByteFormat.string(free())) free. Another DevSweep is cleaning right now.")
        }
        // Another session may have made room while this one waited.
        guard free() < target else { return (false, "\(ByteFormat.string(free())) free. Nothing to do.") }

        let settings = Prefs.settings
        let found = ScanEngine(settings: settings).scan(approved: rules)
        let items = Approvals.automatic(found.candidates, mode: .afterFirst, approved: rules)
            .sorted { ($0.sizeBytes ?? 0) > ($1.sizeBytes ?? 0) }
        let outcome = CleanupRunner(settings: settings, backup: .current()).run(
            items, scannedAt: found.date, trigger: .agent,
            isDone: { free() >= target || Date().timeIntervalSince(start) > timeLimit }
        )
        withExtendedLifetime(lock) {}
        let count = outcome.cleaned.count
        return (count > 0, count == 0
            ? "\(ByteFormat.string(free())) free. Nothing approved could be cleaned."
            : "Cleaned \(count) approved item\(count == 1 ? "" : "s") (\(ByteFormat.string(outcome.removedBytes))). \(ByteFormat.string(free())) free now.")
    }

    /// Cleans only the named folders, and only those that pass every check of a scan.
    /// Exits with 1 if one of them can't be cleaned.
    static func clean(_ paths: [String], confirmed: Bool) -> Int32 {
        let settings = Prefs.settings
        let scannedAt = Date()
        let (items, unknown) = ScanEngine(settings: settings).buildOutput(at: paths)
        for path in unknown { print("REFUSED \(path)\n        Not build output in a git checkout.") }
        for item in items {
            print("\(item.verdict == .safe ? "SAFE   " : "SKIPPED") \(item.sizeBytes.map(ByteFormat.string) ?? "-")  \(item.detail)\n        \(item.reason)")
        }
        let safe = items.filter { $0.verdict == .safe }
        let allSafe = unknown.isEmpty && safe.count == items.count
        guard confirmed else {
            print("Nothing was deleted. Add --confirm to delete the safe ones.")
            return allSafe ? 0 : 1
        }
        guard let lock = CleanupLock(wait: 60) else { return fail("Another DevSweep is cleaning right now.", 1) }
        let outcome = CleanupRunner(settings: settings, backup: .current()).run(safe, scannedAt: scannedAt, trigger: .command)
        withExtendedLifetime(lock) {}
        for problem in outcome.problems { print("SKIPPED \(problem.item.detail)\n        \(problem.message)") }
        print("Cleaned \(outcome.cleaned.count) of \(paths.count) (\(ByteFormat.string(outcome.removedBytes))). \(ByteFormat.string(free())) free now.")
        return allSafe && outcome.problems.isEmpty ? 0 : 1
    }

    // MARK: Text

    static func status() -> String {
        var lines = ["\(ByteFormat.string(free())) free of \(ByteFormat.string(FileUtils.diskSpace().total))"]
        let d = UserDefaults.standard
        if let date = d.object(forKey: Prefs.lastScan) as? Date, let safe = d.object(forKey: Prefs.lastSafeBytes) as? Int64 {
            let review = d.object(forKey: Prefs.lastReviewBytes) as? Int64 ?? 0
            let age = Age.describe(days: max(0, Date().timeIntervalSince(date) / 86_400))
            lines.append("Last scan \(age): \(ByteFormat.string(safe)) safe to clean, \(ByteFormat.string(review)) to review")
        }
        let approved = Prefs.approvedRules.map(\.label)
        lines.append(Prefs.mode == .afterFirst && !approved.isEmpty
            ? "Cleaned automatically: " + approved.joined(separator: ", ")
            : "Nothing is cleaned automatically")
        return lines.joined(separator: "\n")
    }

    static func sessionNote() -> String {
        """
        Disk space on this Mac is low.
        \(status())
        The user cleans up in the DevSweep app. Reuse existing build folders where possible, and don't delete files of other projects or sessions to make room.
        """
    }

    // MARK: Hook

    static func beforeCommand(_ event: Data) -> Int32 {
        guard AgentGate.needsCheck(event: event) else { return 0 }
        let target = gigabytes(Prefs.agentTargetGB)
        let minimum = min(target, gigabytes(Prefs.agentMinimumGB))
        guard AgentGate.space(free: free(), target: target, minimum: minimum) != .enough else { return 0 }

        // Don't repeat a cleanup, or the note about it, for every command of a busy session.
        let last = UserDefaults.standard.object(forKey: Prefs.lastAgentCheck) as? Date
        let isPaused = last.map { (0..<pause).contains(Date().timeIntervalSince($0)) } ?? false
        var message = "\(ByteFormat.string(free())) free."
        if !isPaused {
            message = ensure(target: target).message
            UserDefaults.standard.set(Date(), forKey: Prefs.lastAgentCheck)
        }

        switch AgentGate.space(free: free(), target: target, minimum: minimum) {
        case .critical:
            return fail("""
                DevSweep stopped this command because the disk is almost full. \(message) \
                Heavy commands need at least \(ByteFormat.string(minimum)). \
                Ask the user to open DevSweep and clean up, then try again. Don't delete files yourself to make room.
                """, 2)
        case .low where !isPaused:
            note("DevSweep: \(message) That's below the \(ByteFormat.string(target)) the user wants to keep free, so avoid extra build folders and worktrees.")
        case .enough where !isPaused:
            note("DevSweep: \(message)")
        case .low, .enough:
            break
        }
        return 0
    }

    private static func note(_ text: String) {
        let output = ["hookSpecificOutput": ["hookEventName": "PreToolUse", "additionalContext": text]]
        if let data = try? JSONSerialization.data(withJSONObject: output) { print(String(decoding: data, as: UTF8.self)) }
    }

    private static func fail(_ message: String, _ code: Int32) -> Int32 {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        return code
    }
}
