import Foundation

public struct ScanResult: Sendable {
    public let candidates: [Candidate]
    public let date: Date
    public let githubAvailable: Bool
}

public final class ScanEngine {
    let settings: ScanSettings

    public init(settings: ScanSettings) {
        self.settings = settings
    }

    public func scan(progress: @escaping (String) -> Void = { _ in }) -> ScanResult {
        progress("Looking at running processes…")
        let processes = ProcessSnapshot.capture()
        var all: [Candidate] = []
        var worktreePaths: [String] = []
        var checkouts: [String] = []
        var githubAvailable = false

        if Toolchain.hasGit {
            progress("Checking the GitHub CLI…")
            let github = GitHubPRCache()
            githubAvailable = github.isAvailable
            let scanner = WorktreeScanner(settings: settings, processes: processes, prLookup: github.lookup,
                                          sessions: .recent(days: settings.sessionDays))
            progress("Finding git repositories…")
            let repos = scanner.discoverRepos()
            let found = scanner.scan(repos: repos, progress: progress)
            all += found.candidates
            worktreePaths = found.worktreePaths
            // A worktree that can go takes its build output with it.
            checkouts = repos + found.candidates.filter { $0.verdict != .safe }.compactMap(\.path)
        }

        progress("Looking for build caches…")
        all += BuildCacheScanner(settings: settings, processes: processes, knownWorktrees: worktreePaths).scan()
        let listed = Set(all.compactMap(\.path))
        all += BuildOutputScanner(settings: settings, processes: processes).scan(checkouts: checkouts)
            .filter { !listed.contains($0.path ?? "") }
        progress("Looking at simulators and Xcode…")
        all += XcodeScanner(settings: settings, processes: processes).scan()
        progress("Looking for package caches…")
        all += PackageCacheScanner(processes: processes).scan()
        progress("Checking the system…")
        all += SystemScanner().scan()

        progress("Measuring sizes…")
        return finish(all, processes: processes, githubAvailable: githubAvailable)
    }

    /// Looks only for approved kinds of items, so it's quick enough to run before a command.
    public func scan(approved rules: [ApprovalRule]) -> ScanResult {
        let keys = Set(rules.map(\.key))
        let processes = ProcessSnapshot.capture()
        var all: [Candidate] = []
        var githubAvailable = false

        if Toolchain.hasGit, keys.contains(where: { $0.hasPrefix("worktree:") || $0.hasPrefix("build:") || $0 == "tmp" }) {
            let github = GitHubPRCache()
            let scanner = WorktreeScanner(settings: settings, processes: processes, prLookup: github.lookup,
                                          sessions: .recent(days: settings.sessionDays))
            let repos = scanner.discoverRepos()
            let forWorktrees = repos.filter { keys.contains("worktree:" + $0.lowercased()) }
            if !forWorktrees.isEmpty {
                githubAvailable = github.isAvailable
                all += scanner.scan(repos: forWorktrees).candidates
            }
            let going = Set(all.filter { $0.verdict == .safe }.compactMap(\.path))
            let checkouts = repos.filter { keys.contains("build:" + $0.lowercased()) }
                .flatMap { [$0] + WorktreeScanner.worktreePaths(of: $0) }
                .filter { !going.contains($0) }
            all += BuildOutputScanner(settings: settings, processes: processes).scan(checkouts: checkouts)
            if keys.contains("tmp") {
                all += BuildCacheScanner(settings: settings, processes: processes,
                                         knownWorktrees: repos.flatMap(WorktreeScanner.worktreePaths(of:))).tempFolders()
            }
        }
        if keys.contains("deriveddata") {
            all += BuildCacheScanner(settings: settings, processes: processes, knownWorktrees: []).derivedData()
        }
        if keys.contains("previews"), Toolchain.hasDeveloperTools {
            all += XcodeScanner(settings: settings, processes: processes).previews()
        }
        if keys.contains(where: { $0.hasPrefix("pkg:") }) { all += PackageCacheScanner(processes: processes).scan() }
        if keys.contains("devicesupport") { all += SystemScanner().deviceSupport() }

        all.removeAll { $0.approvalRule.map { keys.contains($0.key) } != true }
        return finish(all, processes: processes, githubAvailable: githubAvailable)
    }

    /// Judges only the named folders. `unknown` are those that aren't build output in a git checkout.
    public func buildOutput(at paths: [String]) -> (items: [Candidate], unknown: [String]) {
        let processes = ProcessSnapshot.capture()
        let scanner = BuildOutputScanner(settings: settings, processes: processes)
        var items: [Candidate] = [], unknown: [String] = [], seen = Set<String>()
        for path in paths {
            guard var item = scanner.candidate(at: path) else {
                unknown.append(path)
                continue
            }
            guard seen.insert(item.id.lowercased()).inserted else { continue }
            item.minSizeToShow = 0
            items.append(item)
        }
        return (finish(items, processes: processes, githubAvailable: false).candidates, unknown)
    }

    private func finish(_ candidates: [Candidate], processes: ProcessSnapshot, githubAvailable: Bool) -> ScanResult {
        var all = candidates
        settings.protection.apply(to: &all)
        if !processes.isComplete { Self.markUnchecked(&all) }
        Self.measure(&all)

        let visible = all
            .filter { ($0.sizeBytes ?? .max) >= $0.minSizeToShow }
            .sorted { a, b in
                let ca = ItemCategory.allCases.firstIndex(of: a.category) ?? 0
                let cb = ItemCategory.allCases.firstIndex(of: b.category) ?? 0
                if ca != cb { return ca < cb }
                if a.verdict != b.verdict { return a.verdict < b.verdict }
                return (a.sizeBytes ?? 0) > (b.sizeBytes ?? 0)
            }
        return ScanResult(candidates: visible, date: Date(), githubAvailable: githubAvailable)
    }

    /// When the in-use check failed, nothing that clears a folder is safe.
    static func markUnchecked(_ candidates: inout [Candidate]) {
        for i in candidates.indices where candidates[i].verdict == .safe && candidates[i].dependsOnInUseCheck {
            candidates[i].verdict = .review
            candidates[i].reason += " But DevSweep couldn't check which folders are in use, so make sure nothing is using it."
        }
    }

    static func measure(_ candidates: inout [Candidate]) {
        let indices = candidates.indices.filter { candidates[$0].measureSize && candidates[$0].path != nil }
        let paths = indices.map { candidates[$0].path! }
        var sizes = [Int64?](repeating: nil, count: paths.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: paths.count) { i in
            let size = FileUtils.allocatedSize(paths[i])
            lock.lock()
            sizes[i] = size
            lock.unlock()
        }
        for (n, index) in indices.enumerated() {
            candidates[index].sizeBytes = sizes[n]
        }
    }
}

/// Checks an item again right before it's cleaned, because hours can pass
/// between a scan and a click.
public struct Revalidator {
    let settings: ScanSettings
    let processes: ProcessSnapshot
    let prLookup: WorktreeScanner.PRLookup
    let sessions: SessionLogs
    let backup: BackupHealth

    public init(
        settings: ScanSettings,
        processes: ProcessSnapshot,
        prLookup: @escaping WorktreeScanner.PRLookup,
        sessions: SessionLogs,
        backup: BackupHealth
    ) {
        self.settings = settings
        self.processes = processes
        self.prLookup = prLookup
        self.sessions = sessions
        self.backup = backup
    }

    /// Nil if the item can still be cleaned, otherwise why not.
    public func problem(with item: Candidate, scannedAt: Date) -> String? {
        let now: (Verdict, String)?
        switch item.action {
        case let .removeWorktree(repo, path):
            now = WorktreeScanner(settings: settings, processes: processes, prLookup: prLookup, sessions: sessions)
                .recheck(repo: repo, path: path)
            if now == nil { return "It's no longer a worktree of \((repo as NSString).lastPathComponent)." }
        case let .deletePath(path) where item.id.hasPrefix("tmp:"):
            now = BuildCacheScanner(settings: settings, processes: processes, knownWorktrees: []).judgeTempFolder(path)
        case let .deletePath(path) where item.id.hasPrefix(BuildOutputScanner.idPrefix):
            guard FileUtils.exists(path) else { return nil }
            now = BuildOutputScanner(settings: settings, processes: processes).recheck(path)
            if now == nil { return "It doesn't look like build output any more." }
        case .command where item.id.hasPrefix(XcodeScanner.simulatorPrefix)
            || item.id.hasPrefix(XcodeScanner.runtimePrefix) || item.id.hasPrefix(XcodeScanner.previewPrefix):
            guard let current = XcodeScanner(settings: settings, processes: processes).simctlItems()
                .first(where: { $0.id == item.id }) else { return "simctl doesn't list it any more; scan again." }
            now = (current.verdict, current.reason)
        case let .deletePath(path):
            if let changed = FileUtils.newestModification(in: path, excluding: [], maxDepth: 3, maxEntries: 50_000),
               changed > scannedAt {
                return "Changed since the scan; scan again."
            }
            now = nil
        case .command where item.id == SystemScanner.snapshotsID:
            now = SystemScanner.judgeSnapshots(backup)
        case .command, .none:
            now = nil
        }
        guard let (verdict, reason) = now else { return nil }
        if verdict == .keep { return "Now kept: \(reason)" }
        if verdict > item.verdict { return "Needs a look now: \(reason)" }
        return nil
    }
}
