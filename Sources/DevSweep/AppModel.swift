import AppKit
import DevSweepCore
import Foundation
import Observation

enum Prefs {
    static let lowSpaceGB = "lowSpaceGB"
    static let scanIntervalHours = "scanIntervalHours"
    static let approvalMode = "approvalMode"
    static let approvals = "approvals"
    static let allowedFolders = "allowedFolders"
    static let protectedFolders = "protectedFolders"
    /// The old switch that cleaned everything safe. Read once, to carry the choice over.
    static let oldAutoClean = "autoClean"
    static let thinAfterClean = "thinAfterClean"
    static let minIdleDays = "minIdleDays"
    static let autoDiscover = "autoDiscoverFolders"
    static let addedFolders = "addedFolders"
    static let disabledFolders = "disabledFolders"
    static let foldersReviewed = "foldersReviewed"
    static let lastScan = "lastScan"
    static let agentTargetGB = "agentTargetGB"
    static let agentMinimumGB = "agentMinimumGB"
    static let lastAgentCheck = "lastAgentCheck"
    static let lastSafeBytes = "lastSafeBytes"
    static let lastReviewBytes = "lastReviewBytes"
    static let lastLowSpaceAlert = "lastLowSpaceAlert"

    static func register() {
        UserDefaults.standard.register(defaults: [
            lowSpaceGB: 30,
            scanIntervalHours: 24,
            approvalMode: ApprovalMode.ask.rawValue,
            thinAfterClean: false,
            minIdleDays: 3,
            agentTargetGB: 20,
            agentMinimumGB: 5,
            autoDiscover: true,
            foldersReviewed: false,
        ])
    }

    /// People who had automatic cleaning on keep it, but approve each kind once first.
    static func migrate() {
        let d = UserDefaults.standard
        guard d.object(forKey: oldAutoClean) != nil else { return }
        if d.bool(forKey: oldAutoClean) { d.set(ApprovalMode.afterFirst.rawValue, forKey: approvalMode) }
        d.removeObject(forKey: oldAutoClean)
    }

    static var mode: ApprovalMode {
        UserDefaults.standard.string(forKey: approvalMode).flatMap(ApprovalMode.init) ?? .ask
    }

    static var approvedRules: [ApprovalRule] {
        get {
            UserDefaults.standard.data(forKey: approvals)
                .flatMap { try? JSONDecoder().decode([ApprovalRule].self, from: $0) } ?? []
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: approvals) }
    }

    static var protection: Protection {
        get {
            let d = UserDefaults.standard
            return Protection(allowed: d.stringArray(forKey: allowedFolders) ?? [], added: d.stringArray(forKey: protectedFolders) ?? [])
        }
        set {
            UserDefaults.standard.set(newValue.allowed, forKey: allowedFolders)
            UserDefaults.standard.set(newValue.added, forKey: protectedFolders)
        }
    }

    static var folderChoice: FolderChoice {
        get {
            register()
            let d = UserDefaults.standard
            return FolderChoice(
                autoDiscover: d.bool(forKey: autoDiscover),
                added: d.stringArray(forKey: addedFolders) ?? [],
                disabled: d.stringArray(forKey: disabledFolders) ?? []
            )
        }
        set {
            let d = UserDefaults.standard
            d.set(newValue.autoDiscover, forKey: autoDiscover)
            d.set(newValue.added, forKey: addedFolders)
            d.set(newValue.disabled, forKey: disabledFolders)
        }
    }

    /// Discovers folders, so call it off the main thread.
    static var settings: ScanSettings {
        register()
        let base = ScanSettings(minIdleDays: Double(UserDefaults.standard.integer(forKey: minIdleDays)), protection: protection)
        return folderChoice.scanSettings(discovered: FolderDiscovery().discover(), base: base)
    }
}

struct Failure: Identifiable, Sendable {
    let id: String
    let title: String
    let message: String
}

@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    /// Free space as Finder shows it (includes what macOS can purge on request).
    var freeBytes: Int64 = 0
    /// Free right now, without purging.
    var freeNowBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var candidates: [Candidate] = []
    var selection: Set<String> = []
    var isScanning = false
    var isCleaning = false
    var status = ""
    /// Shown after a clean when free space rose much less than what was removed.
    var cleanupNote: String?
    var failures: [Failure] = []
    var githubAvailable = true
    var lastScan: Date? = UserDefaults.standard.object(forKey: Prefs.lastScan) as? Date

    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var diskTimer: Timer?

    init() {
        Prefs.register()
        Prefs.migrate()
        refreshDiskSpace()
        Notifier.requestPermission()
        timer = Timer.scheduledTimer(withTimeInterval: 15 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        diskTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshDiskSpace() }
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(10))
            self?.tick()
        }
    }

    var isBusy: Bool { isScanning || isCleaning }

    var lowSpaceThreshold: Int64 {
        Int64(UserDefaults.standard.integer(forKey: Prefs.lowSpaceGB)) * 1_000_000_000
    }

    var isLow: Bool { freeBytes > 0 && freeBytes < lowSpaceThreshold }

    var selectedBytes: Int64 {
        candidates.filter { selection.contains($0.id) }.compactMap(\.sizeBytes).reduce(0, +)
    }

    func refreshDiskSpace() {
        let space = FileUtils.diskSpace()
        freeBytes = space.free
        freeNowBytes = space.freeNow
        totalBytes = space.total
    }

    /// Runs every 15 minutes: low-space warning, and a scan when one is due.
    func tick() {
        refreshDiskSpace()
        warnIfLow()
        let hours = UserDefaults.standard.double(forKey: Prefs.scanIntervalHours)
        let due = lastScan.map { Date().timeIntervalSince($0) > hours * 3600 } ?? true
        if hours > 0, due, !isBusy {
            Task { await scan(scheduled: true) }
        }
    }

    private func warnIfLow() {
        guard isLow else { return }
        let last = UserDefaults.standard.object(forKey: Prefs.lastLowSpaceAlert) as? Date
        guard last.map({ Date().timeIntervalSince($0) > 6 * 3600 }) ?? true else { return }
        UserDefaults.standard.set(Date(), forKey: Prefs.lastLowSpaceAlert)
        Notifier.post(
            title: "Disk space is low",
            body: "\(ByteFormat.string(freeBytes)) free. Open DevSweep to see what can be cleaned."
        )
    }

    func scan(scheduled: Bool = false) async {
        guard !isBusy else { return }
        isScanning = true
        failures = []
        cleanupNote = nil
        status = "Finding your code folders…"
        let result = await Task.detached(priority: .utility) {
            ScanEngine(settings: Prefs.settings).scan { message in
                Task { @MainActor in
                    if self.isScanning { self.status = message }
                }
            }
        }.value

        candidates = result.candidates
        selection = Set(result.candidates.filter { $0.verdict == .safe && $0.isActionable }.map(\.id))
        githubAvailable = result.githubAvailable
        lastScan = result.date
        UserDefaults.standard.set(result.date, forKey: Prefs.lastScan)
        // Only totals, so `DevSweep status` can show them.
        func total(_ verdict: Verdict) -> Int64 {
            candidates.filter { $0.verdict == verdict && $0.isActionable }.compactMap(\.sizeBytes).reduce(0, +)
        }
        UserDefaults.standard.set(total(.safe), forKey: Prefs.lastSafeBytes)
        UserDefaults.standard.set(total(.review), forKey: Prefs.lastReviewBytes)
        isScanning = false
        status = ""
        refreshDiskSpace()

        guard scheduled else { return }
        let safe = candidates.filter { selection.contains($0.id) }
        let bytes = safe.compactMap(\.sizeBytes).reduce(0, +)
        let automatic = Approvals.automatic(safe, mode: Prefs.mode, approved: Prefs.approvedRules)
        let waiting = bytes - automatic.compactMap(\.sizeBytes).reduce(0, +)
        if !automatic.isEmpty { await clean(automatic, automatic: true) }
        if waiting >= 5_000_000_000 {
            Notifier.post(
                title: "\(ByteFormat.string(waiting)) can be cleaned",
                body: automatic.isEmpty ? "Open DevSweep to review it." : "You haven't approved these kinds yet. Open DevSweep to review them."
            )
        }
    }

    func cleanSelected() async {
        let items = candidates.filter { selection.contains($0.id) }
        guard !items.isEmpty, !isBusy, let approved = confirm(items) else { return }
        // A scheduled scan may have started while the dialog was open.
        guard !isBusy else { return }
        let failed = await clean(items, automatic: false)
        // Only what was really cleaned counts as approved.
        let cleaned = Set(Approvals.rules(for: items.filter { !failed.contains($0.id) }))
        let known = Prefs.approvedRules
        Prefs.approvedRules = known + approved.filter { cleaned.contains($0) && !known.map(\.key).contains($0.key) }
    }

    /// Nil if cancelled, otherwise the kinds to clean automatically from now on.
    private func confirm(_ items: [Candidate]) -> [ApprovalRule]? {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        let size = ByteFormat.string(items.compactMap(\.sizeBytes).reduce(0, +))
        alert.messageText = "Clean \(items.count) item\(items.count == 1 ? "" : "s") (\(size))?"
        alert.informativeText = """
            Worktrees are removed with git worktree remove. Their branches stay in the repository, \
            but commits on a detached HEAD that aren't on a remote can be lost. Caches are deleted for good, \
            not moved to the Trash. Simulators are reset, which deletes their apps and data. Each item is checked again first, and anything that changed since the scan is skipped.
            """
        let known = Set(Prefs.approvedRules.map(\.key))
        let new = Prefs.mode == .afterFirst ? Approvals.rules(for: items).filter { !known.contains($0.key) } : []
        if !new.isEmpty {
            let shown = new.prefix(6).map(\.label).joined(separator: "\n• ")
            alert.informativeText += "\n\nNew kinds in this selection:\n• \(shown)" + (new.count > 6 ? "\n• and \(new.count - 6) more" : "")
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Clean these kinds automatically next time, if they pass every check"
            alert.suppressionButton?.state = .on
        }
        alert.addButton(withTitle: "Clean")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return alert.suppressionButton?.state == .on ? new : []
    }

    /// Returns the ids of items that weren't cleaned.
    @discardableResult
    private func clean(_ items: [Candidate], automatic: Bool) async -> Set<String> {
        isCleaning = true
        failures = []
        let before = FileUtils.diskSpace().freeNow
        let thin = UserDefaults.standard.bool(forKey: Prefs.thinAfterClean)
        let scannedAt = lastScan ?? .distantPast

        let (failed, backup): ([Failure], BackupHealth) = await Task.detached(priority: .utility) {
            let backup = BackupHealth.current()
            guard let lock = CleanupLock(wait: 60) else {
                return (items.map { Failure(id: $0.id, title: $0.title, message: "Another DevSweep is cleaning right now. Try again in a moment.") }, backup)
            }
            defer { withExtendedLifetime(lock) {} }
            let outcome = CleanupRunner(settings: Prefs.settings, backup: backup).run(
                items, scannedAt: scannedAt, trigger: automatic ? .scheduled : .manual,
                progress: { index, item in
                let message = "Cleaning \(index + 1) of \(items.count): \(item.title)"
                Task { @MainActor in self.status = message }
            })
            let failed = outcome.problems.map { Failure(id: $0.item.id, title: $0.item.title, message: $0.message) }
            if thin, backup.isRecent() {
                Task { @MainActor in self.status = "Releasing Time Machine snapshots…" }
                Cleaner.thinTimeMachineSnapshots()
            }
            return (failed, backup)
        }.value

        refreshDiskSpace()
        let freed = max(0, freeNowBytes - before)
        let cleanedIDs = Set(items.map(\.id)).subtracting(failed.map(\.id))
        candidates.removeAll { cleanedIDs.contains($0.id) }
        selection.subtract(cleanedIDs)
        failures = failed
        isCleaning = false
        let removed = items.filter { cleanedIDs.contains($0.id) }.compactMap(\.sizeBytes).reduce(0, +)
        status = "Removed \(ByteFormat.string(removed)). Free space went up by \(ByteFormat.string(freed))."
            + (failed.isEmpty ? "" : " \(failed.count) item\(failed.count == 1 ? "" : "s") failed.")
        cleanupNote = removed > 500_000_000 && freed < removed / 2 ? """
            Free space went up by less than what was removed. Usually some files were shared with another \
            folder (pnpm links node_modules to its package store, so that copy stays), or swap or Time Machine \
            snapshots took the space. Restarting the Mac releases swap.
            """ : nil
        if thin, !backup.isRecent() {
            let kept = "Time Machine local snapshots were kept, because there's no recent backup. \(backup.summary)"
            cleanupNote = [cleanupNote, kept].compactMap { $0 }.joined(separator: "\n\n")
        }

        if automatic {
            Notifier.post(title: "DevSweep freed \(ByteFormat.string(freed))", body: status)
        }
        return Set(failed.map(\.id))
    }
}
