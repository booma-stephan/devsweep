import Foundation

/// Xcode DerivedData, build output and clones left in /tmp, and .next/.turbo caches.
public struct BuildCacheScanner {
    let settings: ScanSettings
    let processes: ProcessSnapshot
    /// Worktrees found by the worktree scanner. Temp folders holding one are left to it.
    let knownWorktrees: [String]
    let now: Date

    public init(settings: ScanSettings, processes: ProcessSnapshot, knownWorktrees: [String], now: Date = Date()) {
        self.settings = settings
        self.processes = processes
        self.knownWorktrees = knownWorktrees
        self.now = now
    }

    public func scan() -> [Candidate] {
        derivedData() + tempFolders() + webBuildCaches()
    }

    func derivedData() -> [Candidate] {
        let root = FileUtils.expand("~/Library/Developer/Xcode/DerivedData")
        return FileUtils.children(root).filter(FileUtils.isDirectory).map { dir in
            let name = (dir as NSString).lastPathComponent
            let project = name.split(separator: "-").dropLast().joined(separator: "-")
            let idle = FileUtils.idleDays(since: FileUtils.newestModification(in: dir, excluding: [], maxDepth: 1), now: now)
            let (verdict, reason): (Verdict, String)
            if let user = processes.user(of: dir) {
                (verdict, reason) = (.keep, "In use by \(user).")
            } else if let idle, idle < 1 {
                (verdict, reason) = (.keep, "Used \(Age.describe(days: idle)).")
            } else {
                (verdict, reason) = (.safe, "Xcode rebuilds it on the next build." + idleNote(idle))
            }
            return Candidate(
                id: "deriveddata:" + dir,
                category: .buildCaches,
                title: "DerivedData · \(project.isEmpty ? name : project)",
                detail: FileUtils.abbreviate(dir),
                path: dir,
                verdict: verdict,
                reason: reason,
                action: .deletePath(dir),
                minSizeToShow: 50_000_000
            )
        }
    }

    func tempFolders() -> [Candidate] {
        let root = "/private/tmp"
        let uid = getuid()
        var result: [Candidate] = []
        // Claude Code keeps all sessions in one folder, so one active session would keep the rest.
        let sessions = FileUtils.children(Self.claudeSessions)
        let claude = (Self.claudeSessions as NSString).deletingLastPathComponent
        let folders = FileUtils.children(root).filter { sessions.isEmpty || $0 != claude } + sessions
        for dir in folders {
            guard FileUtils.isDirectory(dir), !FileUtils.isSymlink(dir), FileUtils.ownerID(dir) == uid else { continue }
            if knownWorktrees.contains(where: { FileUtils.isSameOrUnder($0, dir) }) { continue }

            let (verdict, reason) = judgeTempFolder(dir)
            result.append(Candidate(
                id: "tmp:" + dir,
                category: .buildCaches,
                title: (Self.isClaudeSession(dir) ? "Claude Code session files · " : "Temp · ") + (dir as NSString).lastPathComponent,
                detail: dir,
                path: dir,
                verdict: verdict,
                reason: reason,
                action: .deletePath(dir),
                minSizeToShow: settings.minItemSizeBytes
            ))
        }
        return result
    }

    /// Where Claude Code keeps one folder of temporary files per session.
    static let claudeSessions = "/private/tmp/claude-\(getuid())/s"

    static func isClaudeSession(_ dir: String) -> Bool {
        (dir as NSString).deletingLastPathComponent == claudeSessions
    }

    public func judgeTempFolder(_ dir: String) -> (Verdict, String) {
        let (verdict, reason) = judgeContents(dir)
        // A session can be resumed, and its folder may hold results nobody copied yet.
        guard Self.isClaudeSession(dir), verdict == .safe else { return (verdict, reason) }
        return (.review, reason + " Check that the session is finished.")
    }

    private func judgeContents(_ dir: String) -> (Verdict, String) {
        let activity = FileUtils.activity(in: dir, maxDepth: 12, maxEntries: 300_000)
        let idle = FileUtils.idleDays(since: activity.newest, now: now)
        if let user = processes.user(of: dir) {
            return (.keep, "In use by \(user).")
        }
        let levels = [dir] + FileUtils.children(dir).filter(FileUtils.isDirectory)
        if levels.contains(where: { FileUtils.exists($0 + "/PG_VERSION") }) {
            return (.keep, "Holds a Postgres database.")
        }
        if let idle, idle < settings.tmpMinIdleDays {
            return (.keep, "Changed \(Age.describe(days: idle)).")
        }
        // Git clones: anything that exists only in this clone keeps it.
        var repos: [String] = []
        if FileUtils.exists(dir + "/.git") { repos.append(dir) }
        FileUtils.walkDirectories(dir, maxDepth: 6) { child, _ in
            if FileUtils.exists(child + "/.git") {
                repos.append(child)
                return .skip
            }
            return .descend
        }
        var reviewReasons: [String] = []
        for repo in repos {
            let risks = GitSafety.risksOfDeletingClone(repo, folder: FileUtils.canonical(dir))
            if let first = risks.keep.first { return (.keep, "Git checkout with \(first).") }
            reviewReasons += risks.review
        }
        if !reviewReasons.isEmpty {
            return (.review, "Git checkout with " + reviewReasons.joined(separator: ", ") + ".")
        }
        // A running xcodebuild is caught by the process check above, so a big
        // build folder is fine even when not every file could be checked.
        if repos.isEmpty && levels.contains(where: Self.looksLikeXcodeBuild) {
            return (.safe, "Xcode build output." + idleNote(idle))
        }
        if activity.truncated {
            return (.review, "Too many files to check them all for recent changes." + idleNote(idle))
        }
        if !repos.isEmpty {
            return (.safe, "Git checkout with nothing that isn't on the remote." + idleNote(idle))
        }
        return (.review, "Temporary files." + idleNote(idle))
    }

    static func looksLikeXcodeBuild(_ dir: String) -> Bool {
        guard FileUtils.isDirectory(dir + "/Build") else { return false }
        return ["Logs", "ModuleCache.noindex", "SourcePackages", "info.plist", "Index.noindex"]
            .contains { FileUtils.exists(dir + "/" + $0) }
    }

    func webBuildCaches() -> [Candidate] {
        var result: [Candidate] = []
        for root in ScanSettings.existingFolders(settings.codeFolders) {
            FileUtils.walkDirectories(root, maxDepth: 4) { dir, _ in
                let name = (dir as NSString).lastPathComponent
                guard name == ".next" || name == ".turbo" else { return .descend }
                let project = (dir as NSString).deletingLastPathComponent
                let projectName = String(project.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let idle = FileUtils.idleDays(since: FileUtils.newestModification(in: dir, excluding: [], maxDepth: 2), now: now)
                let (verdict, reason): (Verdict, String)
                if let user = processes.user(of: project) {
                    (verdict, reason) = (.keep, "Project is in use by \(user).")
                } else if let idle, idle < 1.0 / 24 {
                    (verdict, reason) = (.keep, "Written \(Age.describe(days: idle)).")
                } else {
                    (verdict, reason) = (.safe, "Rebuilt on the next build or dev run.")
                }
                result.append(Candidate(
                    id: "webcache:" + dir,
                    category: .buildCaches,
                    title: "\(projectName.isEmpty ? (root as NSString).lastPathComponent : projectName) · \(name)",
                    detail: FileUtils.abbreviate(dir),
                    path: dir,
                    verdict: verdict,
                    reason: reason,
                    action: .deletePath(dir),
                    minSizeToShow: 50_000_000,
                    project: BuildOutputScanner.checkout(containing: dir).flatMap(WorktreeScanner.mainRepo(ofWorktree:))
                ))
                return .skip
            }
        }
        return result
    }

    private func idleNote(_ idle: Double?) -> String {
        idle.map { " Last changed \(Age.describe(days: $0))." } ?? ""
    }
}

/// Download caches of package managers. All of them refill themselves when needed.
public struct PackageCacheScanner {
    let processes: ProcessSnapshot

    public init(processes: ProcessSnapshot) {
        self.processes = processes
    }

    public func scan() -> [Candidate] {
        var result: [Candidate] = []

        func add(_ id: String, _ title: String, _ path: String, reason: String,
                 action: CleanupAction? = nil, verdict: Verdict = .safe, busyCommand: String? = nil) {
            let expanded = FileUtils.expand(path)
            guard FileUtils.exists(expanded) else { return }
            var verdict = verdict
            var reason = reason
            if let busyCommand, processes.isRunning(busyCommand) {
                verdict = .keep
                reason = "\(busyCommand) is running right now."
            }
            result.append(Candidate(
                id: "pkg:" + id,
                category: .packageCaches,
                title: title,
                detail: FileUtils.abbreviate(expanded),
                path: expanded,
                verdict: verdict,
                reason: reason,
                action: action ?? .deletePath(expanded),
                minSizeToShow: 50_000_000
            ))
        }

        add("npm", "npm cache", "~/.npm/_cacache", reason: "Packages are downloaded again when needed.", busyCommand: "npm")
        add("npx", "npx cache", "~/.npm/_npx", reason: "Packages run with npx; downloaded again when needed.", busyCommand: "npx")
        add("uv", "uv cache", "~/.cache/uv", reason: "Python packages are downloaded again when needed.",
            action: Shell.which("uv") != nil ? .command("uv", ["cache", "clean"]) : nil, busyCommand: "uv")
        add("yarn", "Yarn cache", "~/Library/Caches/Yarn", reason: "Packages are downloaded again when needed.", busyCommand: "yarn")
        add("cocoapods", "CocoaPods cache", "~/Library/Caches/CocoaPods", reason: "Pods are downloaded again when needed.", busyCommand: "pod")
        if Shell.which("brew") != nil {
            let cache = Shell.run("brew", ["--cache"], timeout: 30).trimmed
            if !cache.isEmpty {
                add("brew", "Homebrew downloads", cache, reason: "Old downloads and outdated versions.",
                    action: .command("brew", ["cleanup", "--prune=all", "-s"]), busyCommand: "brew")
            }
        }
        if Shell.which("pnpm") != nil {
            let store = Shell.run("pnpm", ["store", "path"], cwd: NSHomeDirectory(), timeout: 30).trimmed
            if !store.isEmpty {
                add("pnpm", "pnpm store", store,
                    reason: "Prune removes packages no project uses. The size shown is the whole store.",
                    action: .command("pnpm", ["store", "prune"]), verdict: .review, busyCommand: "pnpm")
            }
        }
        result += playwright()
        return result
    }

    /// Playwright keeps every browser build it ever downloaded. Keep the newest of each kind.
    func playwright() -> [Candidate] {
        let root = FileUtils.expand("~/Library/Caches/ms-playwright")
        var groups: [String: [(String, Int)]] = [:]
        for dir in FileUtils.children(root) where FileUtils.isDirectory(dir) {
            let name = (dir as NSString).lastPathComponent
            guard let dash = name.lastIndex(of: "-"), let build = Int(name[name.index(after: dash)...]) else { continue }
            groups[String(name[..<dash]), default: []].append((dir, build))
        }
        var result: [Candidate] = []
        for (kind, builds) in groups where builds.count > 1 {
            let newest = builds.map(\.1).max() ?? 0
            for (dir, build) in builds where build != newest {
                result.append(Candidate(
                    id: "pkg:playwright:" + dir,
                    category: .packageCaches,
                    title: "Playwright \(kind) build \(build)",
                    detail: FileUtils.abbreviate(dir),
                    path: dir,
                    verdict: .safe,
                    reason: "Older browser build; build \(newest) is kept.",
                    action: .deletePath(dir)
                ))
            }
        }
        return result
    }
}

/// Time Machine snapshots, unusable simulators, old device symbols, swap, old installers.
public struct SystemScanner {
    static let snapshotsID = "system:tm-snapshots"

    let now: Date

    public init(now: Date = Date()) {
        self.now = now
    }

    public func scan() -> [Candidate] {
        var result: [Candidate] = []
        let backup = BackupHealth.current()
        result += backupWarning(backup)
        result += timeMachineSnapshots(backup)
        if Toolchain.hasDeveloperTools {
            result += unavailableSimulators()
        }
        result += deviceSupport()
        result += swap()
        result += macOSInstallers()
        return result
    }

    /// Advice when Time Machine is set up but hasn't completed a backup lately.
    func backupWarning(_ backup: BackupHealth) -> [Candidate] {
        guard backup != .notSetUp, backup != .unknown, !backup.isRecent(now: now) else { return [] }
        return [Candidate(
            id: "system:backup-stale",
            category: .system,
            title: "Time Machine has no recent backup",
            verdict: .review,
            reason: "\(backup.summary) Deleted files may not be recoverable. Check System Settings → General → Time Machine.",
            action: .none,
            measureSize: false
        )]
    }

    static func judgeSnapshots(_ backup: BackupHealth, now: Date = Date()) -> (Verdict, String) {
        let reason = "They keep deleted files on disk."
        return backup.isRecent(now: now)
            ? (.safe, "\(reason) \(backup.summary)")
            : (.review, "\(reason) \(backup.summary) These snapshots may be the only way to get deleted files back.")
    }

    func timeMachineSnapshots(_ backup: BackupHealth) -> [Candidate] {
        let list = Shell.run("tmutil", ["listlocalsnapshots", "/"], timeout: 30)
        let count = list.stdout.split(separator: "\n").filter { $0.contains("com.apple.TimeMachine") }.count
        guard count > 0 else { return [] }
        let (verdict, reason) = Self.judgeSnapshots(backup, now: now)
        return [Candidate(
            id: Self.snapshotsID,
            category: .system,
            title: "Time Machine local snapshots (\(count))",
            verdict: verdict,
            reason: reason,
            action: .command("tmutil", ["thinlocalsnapshots", "/", "107374182400", "4"]),
            measureSize: false
        )]
    }

    func unavailableSimulators() -> [Candidate] {
        let devicesDir = FileUtils.expand("~/Library/Developer/CoreSimulator/Devices")
        guard FileUtils.isDirectory(devicesDir) else { return [] }
        let list = Shell.run("xcrun", ["simctl", "list", "devices", "unavailable", "-j"], timeout: 60)
        struct Device: Decodable { let udid: String }
        struct Listing: Decodable { let devices: [String: [Device]] }
        guard list.ok, let listing = try? JSONDecoder().decode(Listing.self, from: Data(list.stdout.utf8)) else {
            return []
        }
        let udids = listing.devices.values.flatMap { $0 }.map(\.udid)
        guard !udids.isEmpty else { return [] }
        let size = udids.compactMap { FileUtils.allocatedSize(devicesDir + "/" + $0) }.reduce(0, +)
        return [Candidate(
            id: "system:simulators",
            category: .xcode,
            title: "Unavailable simulators (\(udids.count))",
            detail: FileUtils.abbreviate(devicesDir),
            sizeBytes: size,
            verdict: .safe,
            reason: "Their iOS runtime is gone, so they can't start any more.",
            action: .command("xcrun", ["simctl", "delete", "unavailable"]),
            measureSize: false
        )]
    }

    /// Xcode copies debug symbols for every OS version of every device you connect.
    /// Keeps the most recently used one per platform.
    func deviceSupport() -> [Candidate] {
        let xcode = FileUtils.expand("~/Library/Developer/Xcode")
        var result: [Candidate] = []
        for platformDir in FileUtils.children(xcode) where platformDir.hasSuffix("DeviceSupport") {
            let platform = (platformDir as NSString).lastPathComponent.replacingOccurrences(of: " DeviceSupport", with: "")
            let versions = FileUtils.children(platformDir)
                .filter(FileUtils.isDirectory)
                .map { ($0, FileUtils.modificationDate($0) ?? .distantPast) }
                .sorted { $0.1 > $1.1 }
            for (dir, date) in versions.dropFirst() {
                let idle = FileUtils.idleDays(since: date, now: now) ?? 0
                result.append(Candidate(
                    id: "system:devicesupport:" + dir,
                    category: .xcode,
                    title: "\(platform) symbols · \((dir as NSString).lastPathComponent)",
                    detail: FileUtils.abbreviate(dir),
                    path: dir,
                    verdict: idle >= 30 ? .safe : .review,
                    reason: "Xcode copies them again if a device with this version connects. Last used \(Age.describe(days: idle)).",
                    action: .deletePath(dir),
                    minSizeToShow: 50_000_000
                ))
            }
        }
        return result
    }

    func swap() -> [Candidate] {
        let text = Shell.run("sysctl", ["vm.swapusage"], timeout: 10).stdout
        guard let used = Self.parseSwapUsed(text), used >= 4_000_000_000 else { return [] }
        return [Candidate(
            id: "system:swap",
            category: .system,
            title: "Restart to free \(ByteFormat.string(used)) of swap",
            sizeBytes: used,
            verdict: .review,
            reason: "macOS keeps swap files on disk until you restart.",
            action: .none,
            measureSize: false
        )]
    }

    /// Reads "used = 11809.00M" from `sysctl vm.swapusage`.
    public static func parseSwapUsed(_ text: String) -> Int64? {
        guard let range = text.range(of: #"used = ([0-9.]+)([KMG])"#, options: .regularExpression) else { return nil }
        let match = text[range].replacingOccurrences(of: "used = ", with: "")
        guard let unit = match.last, let value = Double(match.dropLast()) else { return nil }
        let factor: Double = unit == "G" ? 1_073_741_824 : unit == "M" ? 1_048_576 : 1024
        return Int64(value * factor)
    }

    func macOSInstallers() -> [Candidate] {
        FileUtils.children("/Applications")
            .filter { ($0 as NSString).lastPathComponent.hasPrefix("Install macOS") && $0.hasSuffix(".app") }
            .map { app in
                Candidate(
                    id: "system:installer:" + app,
                    category: .system,
                    title: (app as NSString).lastPathComponent,
                    detail: app,
                    path: app,
                    verdict: .review,
                    reason: "An old macOS installer. If cleaning fails, delete it in Finder.",
                    action: .deletePath(app)
                )
            }
    }
}
