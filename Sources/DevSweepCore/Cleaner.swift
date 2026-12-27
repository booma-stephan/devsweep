import Foundation

public enum Cleaner {
    /// Cleans one item. Returns an error message, or nil on success.
    /// `processes` should be captured just before cleaning starts: anything that
    /// came into use since the scan is skipped.
    public static func clean(_ item: Candidate, processes: ProcessSnapshot, codeFolders: [String] = [],
                             protection: Protection = Protection()) -> String? {
        guard item.isActionable else { return "This item can't be cleaned." }
        // Before anything else, so a mistake in a scanner can't get past it.
        if let block = protection.block(for: item) { return "Refused: \(block.reason)" }
        if item.dependsOnInUseCheck && !processes.isComplete {
            return "Couldn't check which folders are in use; skipped. Try again in a moment."
        }
        if let path = item.path, let user = processes.user(of: path) {
            return "Now in use by \(user); skipped."
        }

        switch item.action {
        case .none:
            return nil

        case let .removeWorktree(repo, path):
            // Without --force, git refuses if the worktree has changes or untracked files.
            let result = Shell.run("git", ["-C", repo, "worktree", "remove", path], timeout: 600)
            guard result.ok else { return firstLine(result.stderr) ?? "git worktree remove failed." }
            Shell.run("git", ["-C", repo, "worktree", "prune"])
            removeEmptyAgentFolder(around: path)
            return nil

        case let .deletePath(path):
            // Already gone, e.g. together with the worktree it was in.
            guard FileUtils.exists(path) || FileUtils.isSymlink(path) else { return nil }
            guard isDeletable(path, codeFolders: codeFolders) else { return "Refused: \(path) isn't in a known cache location." }
            do {
                // Deleting a build folder touches its parent, which would make an idle worktree look edited.
                let parent = (path as NSString).deletingLastPathComponent
                let parentDate = FileUtils.modificationDate(parent)
                try FileManager.default.removeItem(atPath: path)
                if BuildOutputScanner.checkout(containing: path) != nil, let parentDate {
                    try? FileManager.default.setAttributes([.modificationDate: parentDate], ofItemAtPath: parent)
                }
                return nil
            } catch {
                return error.localizedDescription
            }

        case let .command(executable, args):
            let result = Shell.run(executable, args, cwd: NSHomeDirectory(), timeout: 900)
            return result.ok ? nil : (firstLine(result.stderr) ?? "\(executable) failed.")
        }
    }

    /// Releases space held by Time Machine local snapshots, so deleted files
    /// actually show up as free space.
    public static func thinTimeMachineSnapshots() {
        Shell.run("tmutil", ["thinlocalsnapshots", "/", "107374182400", "4"], timeout: 300)
    }

    /// The only places DevSweep deletes from. Anything else is refused,
    /// whatever a scanner suggested.
    public static func isDeletable(_ path: String, codeFolders: [String]) -> Bool {
        let target = FileUtils.canonical(path)
        let name = (target as NSString).lastPathComponent
        let parent = (target as NSString).deletingLastPathComponent
        func same(_ a: String, _ b: String) -> Bool { a.lowercased() == b.lowercased() }

        // Projects inside DerivedData.
        if FileUtils.isStrictlyUnder(target, FileUtils.canonical("~/Library/Developer/Xcode/DerivedData")) { return true }
        // One OS version inside "iOS DeviceSupport" and friends.
        let xcode = FileUtils.canonical("~/Library/Developer/Xcode")
        if same((parent as NSString).deletingLastPathComponent, xcode) && parent.hasSuffix("DeviceSupport") { return true }
        // One archive inside Xcode's Archives/<date>.
        if name.hasSuffix(".xcarchive") && same((parent as NSString).deletingLastPathComponent, xcode + "/Archives") { return true }
        // Exact package-manager caches.
        let caches = ["~/.npm/_cacache", "~/.npm/_npx", "~/.cache/uv", "~/Library/Caches/Yarn", "~/Library/Caches/CocoaPods"]
        if caches.map(FileUtils.canonical).contains(where: { same($0, target) }) { return true }
        // One browser build inside the Playwright cache.
        if same(parent, FileUtils.canonical("~/Library/Caches/ms-playwright")) { return true }
        // A top-level folder in /tmp.
        if same(parent, "/private/tmp") { return true }
        // The temporary files of one Claude Code session.
        if BuildCacheScanner.isClaudeSession(target) { return true }
        // .next and .turbo inside a code folder.
        if name == ".next" || name == ".turbo" {
            if ScanSettings.existingFolders(codeFolders).contains(where: { FileUtils.isStrictlyUnder(target, $0) }) { return true }
        }
        // A recognised build folder inside a git checkout.
        if BuildOutputScanner.isBuildFolder(target) { return true }
        // Old macOS installers.
        if parent == "/Applications" && name.hasPrefix("Install macOS") && name.hasSuffix(".app") { return true }
        return false
    }

    /// Codex keeps each worktree in `~/.codex/worktrees/<id>/<repo>` and leaves
    /// `<id>` behind with a marker file. Remove it once nothing else is in it.
    static func removeEmptyAgentFolder(around worktreePath: String) {
        let parent = FileUtils.canonical((worktreePath as NSString).deletingLastPathComponent)
        let codexRoot = FileUtils.canonical("~/.codex/worktrees")
        guard (parent as NSString).deletingLastPathComponent == codexRoot else { return }
        let leftovers = FileUtils.children(parent).map { ($0 as NSString).lastPathComponent }
        if leftovers.allSatisfy({ $0 == ".codex-worktree-name" || $0 == ".DS_Store" }) {
            try? FileManager.default.removeItem(atPath: parent)
        }
    }

    private static func firstLine(_ text: String) -> String? {
        text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
    }
}
