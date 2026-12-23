import Foundation

public struct WorktreeEntry: Equatable, Sendable {
    public var path: String
    public var head: String?
    public var branch: String?
    public var isDetached = false
    public var isLocked = false
    public var isPrunable = false
    public var isBare = false
    public var isMain = false

    public init(path: String) {
        self.path = path
    }
}

public enum WorktreePorcelain {
    /// Parses `git worktree list --porcelain`. The first entry is the main worktree.
    public static func parse(_ text: String) -> [WorktreeEntry] {
        var result: [WorktreeEntry] = []
        var current: WorktreeEntry?

        func flush() {
            if var entry = current {
                entry.isMain = result.isEmpty
                result.append(entry)
            }
            current = nil
        }

        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
            if line.isEmpty {
                flush()
                continue
            }
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(parts[0])
            let value = parts.count > 1 ? String(parts[1]) : ""
            switch key {
            case "worktree":
                flush()
                current = WorktreeEntry(path: value)
            case "HEAD":
                current?.head = value
            case "branch":
                current?.branch = value.hasPrefix("refs/heads/") ? String(value.dropFirst(11)) : value
            case "detached":
                current?.isDetached = true
            case "locked":
                current?.isLocked = true
            case "prunable":
                current?.isPrunable = true
            case "bare":
                current?.isBare = true
            default:
                break
            }
        }
        flush()
        return result
    }
}

/// Everything DevSweep learned about one worktree.
public struct WorktreeFacts: Sendable, Equatable {
    public var isLocked = false
    public var inUseBy: String?
    public var statusFailed = false
    /// A setting in the repository's own git config that runs a program, such as a filter.
    /// DevSweep doesn't run git status in such a repository.
    public var configCommand: String?
    /// The check for ignored files failed, so they're unknown.
    public var ignoredCheckFailed = false
    public var trackedChanges = 0
    public var untrackedFiles = 0
    /// Gitignored files that aren't build output, such as `.env.local` or a local database.
    /// `git worktree remove` deletes them without asking.
    public var ignoredWork: [String] = []
    public var idleDays: Double?
    public var hasRemote = false
    /// Commits reachable from HEAD that no remote branch has. Nil without a remote.
    public var commitsNotOnRemote: Int?
    public var isDetached = false
    /// Whether GitHub could be asked about PRs.
    public var prLookupDone = false
    public var pr: PRInfo?
    /// HEAD is the PR's head commit or an ancestor of it.
    public var headInPR: Bool?
    /// A recent session elsewhere that mentions files in this worktree. Only looked up
    /// when everything else says it's safe, because searching the logs takes a while.
    public var mentionedBy: SessionLogs.Mention?

    public init() {}
}

public enum WorktreeRules {
    /// The safety rules, in order. The first rule that matches decides.
    public static func verdict(_ f: WorktreeFacts, minIdleDays: Double, now: Date = Date()) -> (Verdict, String) {
        let (verdict, reason) = baseVerdict(f, minIdleDays: minIdleDays)
        if verdict == .safe && f.ignoredCheckFailed {
            return (.review, "\(reason) But DevSweep couldn't check it for ignored files like .env, which would be deleted too.")
        }
        if verdict == .safe && !f.ignoredWork.isEmpty {
            let shown = f.ignoredWork.prefix(3).joined(separator: ", ")
            let more = f.ignoredWork.count > 3 ? " and \(f.ignoredWork.count - 3) more" : ""
            return (.review, "\(reason) But it has ignored files that look like secrets or data, which would be deleted too: \(shown)\(more).")
        }
        if verdict == .safe, let mention = f.mentionedBy {
            let place = mention.sessionFolder.map { " in \(FileUtils.abbreviate($0))" } ?? ""
            let age = Age.describe(days: max(0, now.timeIntervalSince(mention.lastActive) / 86_400))
            return (.review, "\(reason) But a session\(place), last active \(age), mentions files in it and may still need them.")
        }
        return (verdict, reason)
    }

    static func baseVerdict(_ f: WorktreeFacts, minIdleDays: Double) -> (Verdict, String) {
        if f.isLocked {
            return (.keep, "Locked with git worktree lock.")
        }
        if let user = f.inUseBy {
            return (.keep, "In use by \(user).")
        }
        if let key = f.configCommand {
            return (.keep, "Its git settings run a program (\(key)), so DevSweep didn't look inside. Check it yourself.")
        }
        if f.statusFailed {
            return (.keep, "Couldn't read git status.")
        }
        if f.trackedChanges > 0 {
            return (.keep, plural(f.trackedChanges, "uncommitted change") + ".")
        }
        if f.untrackedFiles > 0 {
            return (.keep, plural(f.untrackedFiles, "untracked file") + " (git won't remove it without --force).")
        }
        if let idle = f.idleDays, idle < minIdleDays {
            return (.keep, "Changed \(Age.describe(days: idle)).")
        }
        let idleNote = f.idleDays.map { " Last changed \(Age.describe(days: $0))." } ?? ""

        if let pr = f.pr {
            if pr.isOpen {
                return (.keep, "PR #\(pr.number) is still open.")
            }
            let outcome = pr.isMerged ? "merged" : "closed without merging"
            switch f.headInPR {
            case true?:
                return (.safe, "PR #\(pr.number) was \(outcome).\(idleNote)")
            case false?:
                return (.review, "PR #\(pr.number) was \(outcome), but this worktree has commits that aren't in it.")
            case nil:
                return (.review, "PR #\(pr.number) was \(outcome); couldn't compare its commits.")
            }
        }

        guard f.hasRemote, let missing = f.commitsNotOnRemote else {
            return (.review, "No remote to compare against.\(idleNote)")
        }
        if missing == 0 {
            let prNote = f.prLookupDone ? "No PR, but every" : "Every"
            return (.safe, "\(prNote) commit is already on the remote.\(idleNote)")
        }
        let where_ = f.isDetached ? "Detached HEAD with " : ""
        return (.review, "\(where_)\(plural(missing, "commit")) not on any remote.")
    }

    static func plural(_ n: Int, _ word: String) -> String {
        "\(n) \(word)\(n == 1 ? "" : "s")"
    }
}

/// Finds git worktrees that agents (Codex, Claude Code, Cursor, scripts) left behind.
public struct WorktreeScanner {
    public typealias PRLookup = (_ repo: String, _ branch: String) -> [PRInfo]?

    let settings: ScanSettings
    let processes: ProcessSnapshot
    let prLookup: PRLookup
    let sessions: SessionLogs
    let now: Date

    public init(
        settings: ScanSettings,
        processes: ProcessSnapshot,
        prLookup: @escaping PRLookup,
        sessions: SessionLogs = .none,
        now: Date = Date()
    ) {
        self.settings = settings
        self.processes = processes
        self.prLookup = prLookup
        self.sessions = sessions
        self.now = now
    }

    /// Main repositories found in the code folders, plus the repositories that
    /// own any worktree found in the worktree folders or /tmp.
    public func discoverRepos() -> [String] {
        var repos = Set<String>()

        func visit(_ dir: String, _ depth: Int) -> FileUtils.WalkDecision {
            let git = dir + "/.git"
            if FileUtils.isDirectory(git) {
                repos.insert(FileUtils.canonical(dir))
                return .skip
            }
            if FileUtils.exists(git) {
                if let main = Self.mainRepo(ofWorktree: dir) { repos.insert(main) }
                return .skip
            }
            return .descend
        }

        for root in ScanSettings.existingFolders(settings.codeFolders) {
            FileUtils.walkDirectories(root, maxDepth: 3, visit: visit)
        }
        for root in ScanSettings.existingFolders(settings.worktreeFolders + ["/private/tmp"]) {
            FileUtils.walkDirectories(root, maxDepth: 3, visit: visit)
        }
        return repos.sorted()
    }

    static func mainRepo(ofWorktree dir: String) -> String? {
        let result = Shell.run("git", ["-C", dir, "rev-parse", "--path-format=absolute", "--git-common-dir"])
        guard result.ok else { return nil }
        let common = result.trimmed
        let repo = common.hasSuffix("/.git") ? String(common.dropLast(5)) : common
        return FileUtils.isDirectory(repo) ? FileUtils.canonical(repo) : nil
    }

    public func scan(
        repos: [String],
        progress: (String) -> Void = { _ in }
    ) -> (candidates: [Candidate], worktreePaths: [String]) {
        var candidates: [Candidate] = []
        var seen = Set<String>()

        for repo in repos {
            let list = Shell.run("git", ["-C", repo, "worktree", "list", "--porcelain"])
            guard list.ok else { continue }
            for entry in WorktreePorcelain.parse(list.stdout) {
                guard !entry.isMain, !entry.isBare, !entry.isPrunable,
                      FileUtils.isDirectory(entry.path) else { continue }
                let key = FileUtils.canonical(entry.path)
                guard seen.insert(key.lowercased()).inserted else { continue }

                progress("Checking \(FileUtils.abbreviate(entry.path))…")
                let (verdict, reason) = judge(entry, repo: repo)
                let repoName = (repo as NSString).lastPathComponent
                candidates.append(Candidate(
                    id: "worktree:" + key,
                    category: .worktrees,
                    title: "\(repoName) · \(entry.branch ?? "detached HEAD")",
                    detail: "\(Self.source(of: key)) · \(FileUtils.abbreviate(entry.path))",
                    path: key,
                    verdict: verdict,
                    reason: reason,
                    action: .removeWorktree(repo: repo, path: entry.path)
                ))
            }
        }
        return (candidates, candidates.compactMap(\.path))
    }

    /// The worktrees of `repo`, without judging them.
    static func worktreePaths(of repo: String) -> [String] {
        let list = Shell.run("git", ["-C", repo, "worktree", "list", "--porcelain"])
        guard list.ok else { return [] }
        return WorktreePorcelain.parse(list.stdout)
            .filter { !$0.isMain && !$0.isBare && !$0.isPrunable && FileUtils.isDirectory($0.path) }
            .map { FileUtils.canonical($0.path) }
    }

    /// Re-reads one worktree, e.g. right before removing it.
    public func recheck(repo: String, path: String) -> (Verdict, String)? {
        let list = Shell.run("git", ["-C", repo, "worktree", "list", "--porcelain"])
        let target = FileUtils.canonical(path).lowercased()
        guard list.ok, let entry = WorktreePorcelain.parse(list.stdout).first(where: {
            !$0.isMain && FileUtils.canonical($0.path).lowercased() == target
        }) else { return nil }
        return judge(entry, repo: repo)
    }

    private func judge(_ entry: WorktreeEntry, repo: String) -> (Verdict, String) {
        var facts = facts(for: entry, repo: repo)
        let first = WorktreeRules.verdict(facts, minIdleDays: settings.minIdleDays, now: now)
        guard first.0 == .safe, let mention = sessions.outsideMention(of: entry.path) else { return first }
        facts.mentionedBy = mention
        return WorktreeRules.verdict(facts, minIdleDays: settings.minIdleDays, now: now)
    }

    func facts(for entry: WorktreeEntry, repo: String) -> WorktreeFacts {
        let path = entry.path
        var f = WorktreeFacts()
        f.isLocked = entry.isLocked
        f.isDetached = entry.isDetached
        f.inUseBy = processes.user(of: path)

        if let risk = GitSafety.commandsInRepoConfig(path) {
            f.configCommand = risk
            return f
        }
        let status = git(path, ["status", "--porcelain=v1", "--untracked-files=normal"])
        if status.ok {
            for line in status.stdout.split(separator: "\n") where !line.isEmpty {
                if line.hasPrefix("??") { f.untrackedFiles += 1 } else { f.trackedChanges += 1 }
            }
            if let ignored = GitSafety.ignoredWork(in: path) {
                f.ignoredWork = ignored
            } else {
                f.ignoredCheckFailed = true
            }
        } else {
            f.statusFailed = true
        }

        // Last activity: newest edited file, or the last git operation in this worktree.
        var newest = FileUtils.newestModification(in: path)
        let gitDir = git(path, ["rev-parse", "--absolute-git-dir"]).trimmed
        if !gitDir.isEmpty {
            for name in ["index", "HEAD", "logs/HEAD"] {
                if let date = FileUtils.modificationDate(gitDir + "/" + name), date > (newest ?? .distantPast) {
                    newest = date
                }
            }
        }
        f.idleDays = FileUtils.idleDays(since: newest, now: now)

        f.hasRemote = !git(path, ["remote"]).trimmed.isEmpty
        if f.hasRemote {
            f.commitsNotOnRemote = Int(git(path, ["rev-list", "--count", "HEAD", "--not", "--remotes"]).trimmed)
        }

        if let branch = entry.branch, let prs = prLookup(repo, branch) {
            f.prLookupDone = true
            f.pr = GitHubPRCache.relevant(prs)
            if let pr = f.pr, let head = entry.head {
                if head == pr.headRefOid {
                    f.headInPR = true
                } else {
                    // Exit 0: ancestor. 1: not an ancestor. Anything else: the PR's
                    // commit isn't fetched here, so we can't tell.
                    let check = git(path, ["merge-base", "--is-ancestor", head, pr.headRefOid])
                    f.headInPR = check.status == 0 ? true : (check.status == 1 ? false : nil)
                }
            }
        }
        return f
    }

    private func git(_ dir: String, _ args: [String]) -> ShellResult {
        Shell.run("git", ["-C", dir] + args)
    }

    static func source(of path: String) -> String {
        let home = FileUtils.canonical(NSHomeDirectory())
        if FileUtils.isSameOrUnder(path, home + "/.codex") { return "Codex" }
        if FileUtils.isSameOrUnder(path, home + "/.cursor") { return "Cursor" }
        if path.contains("/.claude/worktrees/") { return "Claude Code" }
        if FileUtils.isSameOrUnder(path, "/private/tmp") { return "Temp folder" }
        return "Worktree"
    }
}

/// Checks for work that only exists in one checkout.
public enum GitSafety {
    /// Ignored files that look like secrets or local data rather than build output:
    /// `.env*`, keys and certificates, local databases.
    public static func looksPrecious(_ path: String) -> Bool {
        let name = ((path as NSString).lastPathComponent).lowercased()
        if name.hasPrefix(".env") && !name.hasSuffix(".example") && !name.hasSuffix(".sample") { return true }
        let suffixes = [".pem", ".key", ".p8", ".p12", ".pfx", ".keystore", ".jks", ".mobileprovision",
                        ".sqlite", ".sqlite3", ".db", ".dump", ".tfstate", ".tfvars"]
        if suffixes.contains(where: { name.hasSuffix($0) }) { return true }
        return name.contains("secret") || name.contains("credential") || name == "local.settings.json"
    }

    /// Gitignored files in `dir` that look like secrets or local data. Ignored
    /// folders are searched too, except generated ones like node_modules.
    /// Symlinks don't count: removing one loses nothing.
    /// Nil if git couldn't list them: then they're unknown, not absent.
    public static func ignoredWork(in dir: String) -> [String]? {
        // -z: names aren't quoted or escaped, so `geheim_ü.env` stays readable.
        let result = Shell.run("git", ["-C", dir, "status", "--porcelain=v1", "-z", "--ignored=matching", "--untracked-files=all"])
        guard result.ok else { return nil }
        return result.stdout.split(separator: "\0").compactMap { line -> String? in
            guard line.hasPrefix("!! ") else { return nil }
            let path = String(line.dropFirst(3))
            let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
            let parts = trimmed.split(separator: "/").map(String.init)
            if parts.dropLast().contains(where: { FileUtils.generatedDirNames.contains($0) }) { return nil }
            guard looksPrecious(trimmed), !FileUtils.isSymlink(dir + "/" + trimmed) else { return nil }
            return trimmed
        }
    }

    /// Reasons deleting a whole clone at `repo` could lose work, empty if none.
    /// `folder` is the folder that would be deleted.
    public static func risksOfDeletingClone(_ repo: String, folder: String) -> (keep: [String], review: [String]) {
        var keep: [String] = []
        var review: [String] = []
        if let risk = commandsInRepoConfig(repo) {
            return (["git settings that run a program (\(risk))"], [])
        }
        for remote in localRemotes(repo) {
            if FileUtils.isSameOrUnder(remote, folder) {
                keep.append("its remote inside the same folder")
            } else if FileUtils.isSameOrUnder(remote, "/private/tmp") {
                review.append("its remote in another temporary folder")
            }
        }
        let status = Shell.run("git", ["-C", repo, "status", "--porcelain=v1"])
        if !status.ok { keep.append("couldn't read git status") }
        else if !status.trimmed.isEmpty { keep.append("uncommitted changes") }

        let worktrees = WorktreePorcelain.parse(Shell.run("git", ["-C", repo, "worktree", "list", "--porcelain"]).stdout)
        if worktrees.contains(where: { !$0.isMain && !FileUtils.isSameOrUnder(FileUtils.canonical($0.path), folder) }) {
            keep.append("worktrees elsewhere depend on it")
        }
        if !Shell.run("git", ["-C", repo, "stash", "list"]).trimmed.isEmpty {
            review.append("stashed changes")
        }
        if Shell.run("git", ["-C", repo, "remote"]).trimmed.isEmpty {
            review.append("no remote")
        } else {
            let missing = Int(Shell.run("git", ["-C", repo, "rev-list", "--count", "HEAD", "--branches", "--not", "--remotes"]).trimmed) ?? 1
            if missing > 0 { review.append(WorktreeRules.plural(missing, "commit") + " not on any remote") }
        }
        if let ignored = ignoredWork(in: repo) {
            if !ignored.isEmpty { review.append("ignored files like " + ignored.prefix(2).joined(separator: ", ")) }
        } else {
            review.append("ignored files that couldn't be checked")
        }
        return (keep, review)
    }

    /// The Git LFS settings `git lfs install --local` writes. They're the only filters allowed.
    static let knownFilters: Set<String> = [
        "git-lfs clean -- %f", "git-lfs smudge -- %f", "git-lfs filter-process",
        "git-lfs smudge --skip -- %f", "git-lfs filter-process --skip",
    ]

    /// The first setting in the repository's own config (not your global one) that makes
    /// `git status` run a program, or a note if the config couldn't be read. Nil if none.
    public static func commandsInRepoConfig(_ dir: String) -> String? {
        let result = Shell.run("git", ["-C", dir, "config", "--list", "--show-scope", "-z"], timeout: 30)
        guard result.ok else { return "couldn't read its git config" }
        return riskyConfig(result.stdout)
    }

    /// Parses `git config --list --show-scope -z`: `scope\0key\nvalue\0` entries.
    static func riskyConfig(_ output: String) -> String? {
        let fields = output.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var i = 0
        while i + 1 < fields.count {
            let scope = fields[i], entry = fields[i + 1]
            i += 2
            guard scope == "local" || scope == "worktree" else { continue }
            let parts = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            let key = parts[0].lowercased()
            let value = parts.count > 1 ? String(parts[1]) : ""
            let name = key.split(separator: ".")
            guard name.count >= 3, name.first == "filter",
                  ["clean", "smudge", "process"].contains(name.last!) else { continue }
            if !value.isEmpty && !knownFilters.contains(value) { return key }
        }
        return nil
    }

    /// Remotes that are folders on this Mac, as canonical paths.
    static func localRemotes(_ repo: String) -> [String] {
        let result = Shell.run("git", ["-C", repo, "config", "--get-regexp", "^remote\\..*\\.url$"], timeout: 30)
        return result.stdout.split(separator: "\n").compactMap { line in
            guard let space = line.firstIndex(of: " ") else { return nil }
            return localPath(of: String(line[line.index(after: space)...]), relativeTo: repo)
        }
    }

    /// The folder a remote URL points to, or nil for a network remote.
    static func localPath(of url: String, relativeTo repo: String) -> String? {
        var path = url
        if path.hasPrefix("file://") {
            path = String(path.dropFirst("file://".count))
        } else if path.contains("://") {
            return nil
        } else if let colon = path.firstIndex(of: ":"), !path[..<colon].contains("/") {
            return nil // user@host:path
        }
        if path.hasPrefix("~") { path = FileUtils.expand(path) }
        if !path.hasPrefix("/") { path = repo + "/" + path }
        return FileUtils.canonical(path)
    }
}
