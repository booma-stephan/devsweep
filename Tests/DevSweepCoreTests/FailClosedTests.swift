import XCTest
@testable import DevSweepCore

/// Checks that fail must keep or review an item, never let it pass as safe.
final class FailClosedTests: XCTestCase {
    var root = ""

    override func setUpWithError() throws {
        root = FileUtils.canonical(NSTemporaryDirectory()) + "/devsweep-failclosed-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    @discardableResult
    func git(_ dir: String, _ args: String...) -> ShellResult {
        let r = Shell.run("git", ["-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "init.defaultBranch=main",
                                  "-c", "commit.gpgsign=false", "-C", dir] + args)
        XCTAssertTrue(r.ok, r.stderr)
        return r
    }

    /// A pushed, merged-looking worktree that DevSweep would call safe.
    func pushedWorktree() -> (repo: String, path: String) {
        let repo = root + "/repo", path = root + "/wt"
        git(root, "init", "--bare", root + "/remote.git")
        git(root, "clone", root + "/remote.git", repo)
        git(repo, "commit", "--allow-empty", "-m", "a")
        git(repo, "push", "-u", "origin", "main")
        git(repo, "worktree", "add", "-b", "done", path)
        return (repo, path)
    }

    func verdict(_ repo: String) -> Candidate? {
        WorktreeScanner(settings: ScanSettings(codeFolders: [], worktreeFolders: [], minIdleDays: 0),
                        processes: ProcessSnapshot(entries: []), prLookup: { _, _ in [] })
            .scan(repos: [repo]).candidates.first
    }

    // MARK: Repository config can't run programs

    func testFsmonitorInRepoConfigDoesNotRun() throws {
        let (repo, _) = pushedWorktree()
        let marker = root + "/ran"
        git(repo, "config", "core.fsmonitor", "touch '\(marker)'; false")
        _ = verdict(repo)
        _ = GitSafety.risksOfDeletingClone(repo, folder: root)
        XCTAssertFalse(FileUtils.exists(marker), "git ran the repository's fsmonitor command")
    }

    func testRepoWithAFilterIsKeptAndNotOpened() throws {
        let (repo, _) = pushedWorktree()
        let marker = root + "/ran"
        git(repo, "config", "filter.x.clean", "touch '\(marker)'; cat")
        let item = try XCTUnwrap(verdict(repo))
        XCTAssertEqual(item.verdict, .keep)
        XCTAssertTrue(item.reason.contains("filter.x.clean"), item.reason)
        XCTAssertFalse(GitSafety.risksOfDeletingClone(repo, folder: root).keep.isEmpty)
        XCTAssertFalse(FileUtils.exists(marker))
    }

    func testOnlyRepoLevelFiltersCount() {
        func risky(_ entries: [(String, String)]) -> String? {
            GitSafety.riskyConfig(entries.map { "\($0.0)\0\($0.1)\0" }.joined())
        }
        XCTAssertNil(risky([("global", "filter.lfs.clean\ngit-lfs clean -- %f"), ("global", "filter.x.clean\nanything")]))
        XCTAssertNil(risky([("local", "filter.lfs.process\ngit-lfs filter-process"), ("local", "core.bare\nfalse")]))
        XCTAssertNil(risky([("local", "filter.x.clean\n")]), "an empty command runs nothing")
        XCTAssertEqual(risky([("local", "filter.lfs.clean\ngit-lfs clean -- %f; touch x")]), "filter.lfs.clean")
        XCTAssertEqual(risky([("worktree", "Filter.Evil.Process\nsh run.sh")]), "filter.evil.process")
    }

    // MARK: Local remotes

    func testCloneWhoseRemoteIsInTheSameFolderIsKept() throws {
        let folder = root + "/work"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        git(folder, "init", "--bare", "bare.git")
        git(folder, "clone", folder + "/bare.git", "clone")
        git(folder + "/clone", "commit", "--allow-empty", "-m", "a")
        git(folder + "/clone", "push", "-u", "origin", "main")
        let risks = GitSafety.risksOfDeletingClone(folder + "/clone", folder: folder)
        XCTAssertEqual(risks.keep, ["its remote inside the same folder"])
        // Deleting only the clone is fine: the remote stays.
        XCTAssertTrue(GitSafety.risksOfDeletingClone(folder + "/clone", folder: folder + "/clone").keep.isEmpty)
    }

    func testRemoteURLs() {
        XCTAssertNil(GitSafety.localPath(of: "https://github.com/a/b.git", relativeTo: root))
        XCTAssertNil(GitSafety.localPath(of: "git@github.com:a/b.git", relativeTo: root))
        XCTAssertNil(GitSafety.localPath(of: "ssh://host/x", relativeTo: root))
        XCTAssertEqual(GitSafety.localPath(of: "file://\(root)/b.git", relativeTo: "/x"), root + "/b.git")
        XCTAssertEqual(GitSafety.localPath(of: "../b.git", relativeTo: root + "/clone"), root + "/b.git")
        XCTAssertEqual(GitSafety.localPath(of: "/tmp/b.git", relativeTo: root), "/private/tmp/b.git")
    }

    // MARK: Ignored files

    func testIgnoredNamesWithAccentsAreFound() throws {
        let (repo, path) = pushedWorktree()
        try ".env*\n".write(toFile: path + "/.gitignore", atomically: true, encoding: .utf8)
        try "x".write(toFile: path + "/.env.geheim_ü", atomically: true, encoding: .utf8)
        _ = repo
        XCTAssertEqual(GitSafety.ignoredWork(in: path), [".env.geheim_ü"])
    }

    func testFailedIgnoredCheckMeansReview() {
        var facts = WorktreeFacts()
        facts.hasRemote = true
        facts.commitsNotOnRemote = 0
        XCTAssertEqual(WorktreeRules.verdict(facts, minIdleDays: 0).0, .safe)
        facts.ignoredCheckFailed = true
        XCTAssertEqual(WorktreeRules.verdict(facts, minIdleDays: 0).0, .review)
        XCTAssertNil(GitSafety.ignoredWork(in: root + "/missing"))
    }

    // MARK: In-use check

    func testIncompleteProcessCheckBlocksDeleting() throws {
        let folder = root + "/cache"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let item = Candidate(id: "x", category: .system, title: "", verdict: .safe, reason: "Old.",
                             action: .deletePath(folder))
        let unknown = ProcessSnapshot(entries: [], isComplete: false)
        XCTAssertNotNil(Cleaner.clean(item, processes: unknown))
        XCTAssertTrue(FileUtils.exists(folder))

        var items = [item, Candidate(id: "c", category: .system, title: "", verdict: .safe, reason: "",
                                     action: .command("true", []))]
        ScanEngine.markUnchecked(&items)
        XCTAssertEqual(items.map(\.verdict), [.review, .safe], "commands don't depend on the in-use check")
    }

    // MARK: Hung tools

    func testToolThatIgnoresStopIsKilled() {
        let start = Date()
        let result = Shell.run("sh", ["-c", "trap '' TERM; sleep 60"], timeout: 1)
        XCTAssertTrue(result.timedOut)
        XCTAssertFalse(result.ok)
        // Time limit, grace period, then up to 5 s for a leftover child to let go of the pipes.
        XCTAssertLessThan(Date().timeIntervalSince(start), 1 + Shell.killGrace + 5 + 3)
    }

    func testInheritedGitVariablesAreDropped() throws {
        setenv("GIT_DIR", "/nonexistent", 1)
        defer { unsetenv("GIT_DIR") }
        let (repo, _) = pushedWorktree()
        XCTAssertTrue(Shell.run("git", ["-C", repo, "rev-parse", "--git-dir"]).ok)
    }
}
