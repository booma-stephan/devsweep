import AppKit
import DevSweepCore
import Foundation
import Observation

enum Prefs {
    static let lowSpaceGB = "lowSpaceGB"
    static let scanIntervalHours = "scanIntervalHours"
    static let autoClean = "autoClean"
    static let thinAfterClean = "thinAfterClean"
    static let minIdleDays = "minIdleDays"
    static let autoDiscover = "autoDiscoverFolders"
    static let addedFolders = "addedFolders"
    static let disabledFolders = "disabledFolders"
    static let foldersReviewed = "foldersReviewed"
    static let lastScan = "lastScan"
    static let lastLowSpaceAlert = "lastLowSpaceAlert"

    static func register() {
        UserDefaults.standard.register(defaults: [
            lowSpaceGB: 30,
            scanIntervalHours: 24,
            autoClean: false,
            thinAfterClean: false,
            minIdleDays: 3,
            autoDiscover: true,
            foldersReviewed: false,
        ])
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
        let base = ScanSettings(minIdleDays: Double(UserDefaults.standard.integer(forKey: minIdleDays)))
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
        isScanning = false
        status = ""
        refreshDiskSpace()

        guard scheduled else { return }
        let safe = candidates.filter { selection.contains($0.id) }
        let bytes = safe.compactMap(\.sizeBytes).reduce(0, +)
        if UserDefaults.standard.bool(forKey: Prefs.autoClean), !safe.isEmpty {
            await clean(safe, notify: true)
        } else if bytes >= 5_000_000_000 {
            Notifier.post(
                title: "\(ByteFormat.string(bytes)) can be cleaned",
                body: "Open DevSweep to review it."
            )
        }
    }

    func cleanSelected() async {
        let items = candidates.filter { selection.contains($0.id) }
        guard !items.isEmpty, !isBusy, confirm(items) else { return }
        // A scheduled scan may have started while the dialog was open.
        guard !isBusy else { return }
        await clean(items, notify: false)
    }

    private func confirm(_ items: [Candidate]) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        let size = ByteFormat.string(items.compactMap(\.sizeBytes).reduce(0, +))
        alert.messageText = "Clean \(items.count) item\(items.count == 1 ? "" : "s") (\(size))?"
        alert.informativeText = """
            Worktrees are removed with git worktree remove. Their branches stay in the repository, \
            but commits on a detached HEAD that aren't on a remote can be lost. Caches are deleted for good, \
            not moved to the Trash. Simulators are reset, which deletes their apps and data. Each item is checked again first, and anything that changed since the scan is skipped.
            """
        alert.addButton(withTitle: "Clean")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func clean(_ items: [Candidate], notify: Bool) async {
        isCleaning = true
        failures = []
        let before = FileUtils.diskSpace().freeNow
        let thin = UserDefaults.standard.bool(forKey: Prefs.thinAfterClean)
        let scannedAt = lastScan ?? .distantPast

        let (failed, backup): ([Failure], BackupHealth) = await Task.detached(priority: .utility) {
            let settings = Prefs.settings
            let processes = ProcessSnapshot.capture()
            let github = GitHubPRCache()
            let backup = BackupHealth.current()
            let revalidator = Revalidator(settings: settings, processes: processes, prLookup: github.lookup,
                                          sessions: .recent(days: settings.sessionDays), backup: backup)
            var failed: [Failure] = []
            for (index, item) in items.enumerated() {
                let message = "Cleaning \(index + 1) of \(items.count): \(item.title)"
                Task { @MainActor in self.status = message }
                if let problem = revalidator.problem(with: item, scannedAt: scannedAt) {
                    failed.append(Failure(id: item.id, title: item.title, message: problem))
                    continue
                }
                if let error = Cleaner.clean(item, processes: processes, codeFolders: settings.codeFolders) {
                    failed.append(Failure(id: item.id, title: item.title, message: error))
                }
            }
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

        if notify {
            Notifier.post(title: "DevSweep freed \(ByteFormat.string(freed))", body: status)
        }
    }
}
