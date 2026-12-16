import XCTest
@testable import DevSweepCore

final class ParsingTests: XCTestCase {
    func testWorktreePorcelain() {
        let text = """
            worktree /repo
            HEAD aaa
            branch refs/heads/main

            worktree /wt/one
            HEAD bbb
            branch refs/heads/feature/x
            locked agent busy

            worktree /wt/two
            HEAD ccc
            detached
            prunable gitdir file points to non-existent location

            """
        let entries = WorktreePorcelain.parse(text)
        XCTAssertEqual(entries.count, 3)
        XCTAssertTrue(entries[0].isMain)
        XCTAssertEqual(entries[1].branch, "feature/x")
        XCTAssertTrue(entries[1].isLocked)
        XCTAssertFalse(entries[1].isMain)
        XCTAssertTrue(entries[2].isDetached)
        XCTAssertTrue(entries[2].isPrunable)
        XCTAssertNil(entries[2].branch)
    }

    func testLsofParsing() {
        let text = "p12\nczsh\nfcwd\nn/Users/me/Code/app\np40\ncnode\nfcwd\nn/private/tmp/x\n"
        let entries = ProcessSnapshot.parseLsof(text)
        XCTAssertEqual(entries, [
            .init(pid: 12, command: "zsh", path: "/Users/me/Code/app"),
            .init(pid: 40, command: "node", path: "/private/tmp/x"),
        ])
    }

    func testPsParsingFindsBuildAndDatabaseFolders() {
        let text = """
              101 /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild -scheme App -derivedDataPath /tmp/app-derived build
              102 /opt/homebrew/opt/postgresql/bin/postgres -D /tmp/pgdata
              103 /bin/zsh -l
            """
        let entries = ProcessSnapshot.parsePs(text)
        XCTAssertEqual(entries.map(\.path), ["/tmp/app-derived", "/tmp/pgdata"])
    }

    func testProcessUserMatchesFoldersInside() {
        let snapshot = ProcessSnapshot(entries: [.init(pid: 7, command: "next-server", path: "/private/tmp/a/b")])
        XCTAssertNotNil(snapshot.user(of: "/private/tmp/a"))
        XCTAssertNil(snapshot.user(of: "/private/tmp/ab"))
    }

    func testSwapParsing() {
        let text = "vm.swapusage: total = 13312.00M  used = 11809.00M  free = 1503.00M  (encrypted)"
        XCTAssertEqual(SystemScanner.parseSwapUsed(text), Int64(11809.0 * 1_048_576))
    }
}

final class RuleTests: XCTestCase {
    func facts(_ change: (inout WorktreeFacts) -> Void) -> WorktreeFacts {
        var f = WorktreeFacts()
        f.idleDays = 10
        f.hasRemote = true
        f.commitsNotOnRemote = 0
        change(&f)
        return f
    }

    func verdict(_ change: (inout WorktreeFacts) -> Void) -> Verdict {
        WorktreeRules.verdict(facts(change), minIdleDays: 3).0
    }

    let merged = PRInfo(number: 5, state: "MERGED", headRefName: "b", headRefOid: "abc", url: "")
    let open = PRInfo(number: 6, state: "OPEN", headRefName: "b", headRefOid: "abc", url: "")

    func testBlockersWinOverEverything() {
        XCTAssertEqual(verdict { $0.isLocked = true; $0.pr = self.merged; $0.headInPR = true }, .keep)
        XCTAssertEqual(verdict { $0.inUseBy = "zsh (pid 1)"; $0.pr = self.merged; $0.headInPR = true }, .keep)
        XCTAssertEqual(verdict { $0.trackedChanges = 2; $0.pr = self.merged; $0.headInPR = true }, .keep)
        XCTAssertEqual(verdict { $0.untrackedFiles = 1 }, .keep)
        XCTAssertEqual(verdict { $0.idleDays = 1 }, .keep)
        XCTAssertEqual(verdict { $0.statusFailed = true }, .keep)
    }

    func testPullRequestState() {
        XCTAssertEqual(verdict { $0.pr = self.open }, .keep)
        XCTAssertEqual(verdict { $0.pr = self.merged; $0.headInPR = true; $0.commitsNotOnRemote = 1 }, .safe)
        XCTAssertEqual(verdict { $0.pr = self.merged; $0.headInPR = false }, .review)
        XCTAssertEqual(verdict { $0.pr = self.merged; $0.headInPR = nil }, .review)
    }

    func testWithoutPullRequest() {
        XCTAssertEqual(verdict { _ in }, .safe)
        XCTAssertEqual(verdict { $0.commitsNotOnRemote = 2 }, .review)
        XCTAssertEqual(verdict { $0.hasRemote = false; $0.commitsNotOnRemote = nil }, .review)
    }
}

final class CleanerGuardTests: XCTestCase {
    func testOnlyKnownCacheLocationsAreDeletable() throws {
        let code = FileUtils.canonical(NSTemporaryDirectory()) + "/devsweep-code-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: code + "/app", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: code) }
        func ok(_ path: String) -> Bool { Cleaner.isDeletable(path, codeFolders: [code]) }

        XCTAssertTrue(ok("~/Library/Developer/Xcode/DerivedData/App-abc"))
        XCTAssertTrue(ok("~/Library/Developer/Xcode/iOS DeviceSupport/iPhone 26.1"))
        XCTAssertTrue(ok("~/Library/Caches/ms-playwright/chromium-1100"))
        XCTAssertTrue(ok("~/.npm/_cacache"))
        XCTAssertTrue(ok("/tmp/some-build"))
        XCTAssertTrue(ok(code + "/app/.next"))
        XCTAssertTrue(ok("/Applications/Install macOS Ventura.app"))

        XCTAssertFalse(ok("/tmp"))
        XCTAssertFalse(ok("/private/tmp"))
        XCTAssertFalse(ok("/tmp/some-build/inner"))
        XCTAssertFalse(ok("~"))
        XCTAssertFalse(ok(code + "/app"))
        XCTAssertFalse(ok("~/Documents/.next"), ".next outside a code folder")
        XCTAssertFalse(ok("~/Library/Caches"))
        XCTAssertFalse(ok("~/Library/Caches/com.apple.Safari"))
        XCTAssertFalse(ok("~/Library/Developer/Xcode/Archives/2026-01-01"))
        XCTAssertFalse(ok("~/Library/Developer/Xcode/DerivedData"))
        XCTAssertFalse(ok("/Applications/Xcode.app"))
        XCTAssertFalse(ok("/"))
    }

    func testPathChecksIgnoreCase() {
        XCTAssertTrue(FileUtils.isSameOrUnder("/Users/me/code/app", "/Users/me/Code"))
        let snapshot = ProcessSnapshot(entries: [.init(pid: 3, command: "node", path: "/Users/me/code/app")])
        XCTAssertNotNil(snapshot.user(of: "/Users/me/Code/app"))
    }
}

/// Builds real repositories with worktrees in a temporary folder.
final class WorktreeScannerTests: XCTestCase {
    var root = ""

    override func setUpWithError() throws {
        root = FileUtils.canonical(NSTemporaryDirectory()) + "/devsweep-test-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    @discardableResult
    func git(_ dir: String, _ args: String...) -> String {
        let result = Shell.run("git", [
            "-c", "user.name=Test", "-c", "user.email=test@example.com",
            "-c", "init.defaultBranch=main", "-c", "commit.gpgsign=false", "-C", dir,
        ] + args)
        XCTAssertTrue(result.ok, "git \(args.joined(separator: " ")): \(result.stderr)")
        return result.trimmed
    }

    func write(_ path: String, _ text: String) throws {
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    func testVerdictsForRealWorktrees() throws {
        let remote = root + "/remote.git"
        let repo = root + "/repo"
        git(root, "init", "--bare", remote)
        git(root, "clone", remote, repo)
        try write(repo + "/README.md", "hello\n")
        git(repo, "add", ".")
        git(repo, "commit", "-m", "initial")
        git(repo, "push", "-u", "origin", "main")

        git(repo, "worktree", "add", "-b", "pushed", root + "/wt-pushed")
        git(root + "/wt-pushed", "push", "-u", "origin", "pushed")

        git(repo, "worktree", "add", "-b", "unpushed", root + "/wt-unpushed")
        try write(root + "/wt-unpushed/new.txt", "work\n")
        git(root + "/wt-unpushed", "add", ".")
        git(root + "/wt-unpushed", "commit", "-m", "local work")
        let unpushedHead = git(root + "/wt-unpushed", "rev-parse", "HEAD")

        git(repo, "worktree", "add", "-b", "dirty", root + "/wt-dirty")
        try write(root + "/wt-dirty/README.md", "edited\n")

        git(repo, "worktree", "add", "-b", "busy", root + "/wt-busy")
        git(root + "/wt-busy", "push", "-u", "origin", "busy")

        let settings = ScanSettings(codeFolders: [], worktreeFolders: [], minIdleDays: 0)
        let processes = ProcessSnapshot(entries: [.init(pid: 1, command: "node", path: root + "/wt-busy/app")])

        func verdicts(prs: [String: [PRInfo]]) -> [String: Verdict] {
            let scanner = WorktreeScanner(settings: settings, processes: processes, prLookup: { _, branch in prs[branch] ?? [] })
            let found = scanner.scan(repos: [repo]).candidates
            return Dictionary(uniqueKeysWithValues: found.map { (($0.path! as NSString).lastPathComponent, $0.verdict) })
        }

        let plain = verdicts(prs: [:])
        XCTAssertEqual(plain["wt-pushed"], .safe)
        XCTAssertEqual(plain["wt-unpushed"], .review)
        XCTAssertEqual(plain["wt-dirty"], .keep)
        XCTAssertEqual(plain["wt-busy"], .keep)
        XCTAssertEqual(plain.count, 4, "the main worktree must never be listed")

        // A squash-merged PR whose head is the local commit makes the unpushed worktree safe.
        let merged = PRInfo(number: 9, state: "MERGED", headRefName: "unpushed", headRefOid: unpushedHead, url: "")
        XCTAssertEqual(verdicts(prs: ["unpushed": [merged]])["wt-unpushed"], .safe)

        // An open PR keeps it.
        let open = PRInfo(number: 10, state: "OPEN", headRefName: "pushed", headRefOid: "0", url: "")
        XCTAssertEqual(verdicts(prs: ["pushed": [open]])["wt-pushed"], .keep)

        // Cleaning removes the safe worktree with git and keeps its branch.
        let item = WorktreeScanner(settings: settings, processes: processes, prLookup: { _, _ in [] })
            .scan(repos: [repo]).candidates.first { $0.path!.hasSuffix("/wt-pushed") }!
        XCTAssertNil(Cleaner.clean(item, processes: processes))
        XCTAssertFalse(FileUtils.exists(root + "/wt-pushed"))
        XCTAssertEqual(git(repo, "branch", "--list", "pushed"), "pushed")

        // A gitignored .env.local is real work: git worktree remove would delete it.
        try write(repo + "/.gitignore", ".env.local\nnode_modules/\n")
        git(repo, "add", ".gitignore")
        git(repo, "commit", "-m", "ignore")
        git(repo, "push")
        git(repo, "worktree", "add", "-b", "secrets", root + "/wt-secrets")
        git(root + "/wt-secrets", "push", "-u", "origin", "secrets")
        try write(root + "/wt-secrets/.env.local", "TOKEN=1\n")
        try FileManager.default.createDirectory(atPath: root + "/wt-secrets/node_modules/x", withIntermediateDirectories: true)
        XCTAssertEqual(verdicts(prs: [:])["wt-secrets"], .review)
        try FileManager.default.removeItem(atPath: root + "/wt-secrets/.env.local")
        XCTAssertEqual(verdicts(prs: [:])["wt-secrets"], .safe, "node_modules alone is fine")

        // The recheck before cleaning notices new changes.
        let secrets = WorktreeScanner(settings: settings, processes: processes, prLookup: { _, _ in [] })
            .scan(repos: [repo]).candidates.first { $0.path!.hasSuffix("/wt-secrets") }!
        try write(root + "/wt-secrets/README.md", "changed after the scan\n")
        let revalidator = Revalidator(settings: settings, processes: processes, prLookup: { _, _ in [] },
                                      sessions: .none, backup: .unknown)
        XCTAssertNotNil(revalidator.problem(with: secrets, scannedAt: Date()))

        // git refuses to remove a dirty worktree, even if asked.
        let dirty = Candidate(id: "x", category: .worktrees, title: "dirty", verdict: .safe, reason: "",
                              action: .removeWorktree(repo: repo, path: root + "/wt-dirty"))
        XCTAssertNotNil(Cleaner.clean(dirty, processes: ProcessSnapshot(entries: [])))
        XCTAssertTrue(FileUtils.exists(root + "/wt-dirty/README.md"))
    }
}

final class TempFolderTests: XCTestCase {
    func testCloneWithStashIsNotSafe() throws {
        let root = FileUtils.canonical(NSTemporaryDirectory()) + "/devsweep-tmp-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        func git(_ dir: String, _ args: String...) {
            let r = Shell.run("git", ["-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "init.defaultBranch=main",
                                      "-c", "commit.gpgsign=false", "-C", dir] + args)
            XCTAssertTrue(r.ok, r.stderr)
        }
        git(root, "init", "--bare", root + "/remote.git")
        git(root, "clone", root + "/remote.git", root + "/scratch/clone")
        try "a\n".write(toFile: root + "/scratch/clone/a.txt", atomically: true, encoding: .utf8)
        git(root + "/scratch/clone", "add", ".")
        git(root + "/scratch/clone", "commit", "-m", "a")
        git(root + "/scratch/clone", "push", "-u", "origin", "main")

        let settings = ScanSettings(codeFolders: [], worktreeFolders: [], tmpMinIdleDays: 0)
        let scanner = BuildCacheScanner(settings: settings, processes: ProcessSnapshot(entries: []), knownWorktrees: [])
        XCTAssertEqual(scanner.judgeTempFolder(root + "/scratch").0, .safe)

        try "b\n".write(toFile: root + "/scratch/clone/a.txt", atomically: true, encoding: .utf8)
        git(root + "/scratch/clone", "stash")
        XCTAssertEqual(scanner.judgeTempFolder(root + "/scratch").0, .review)

        git(root + "/scratch/clone", "checkout", "-b", "local-only")
        try "c\n".write(toFile: root + "/scratch/clone/c.txt", atomically: true, encoding: .utf8)
        XCTAssertEqual(scanner.judgeTempFolder(root + "/scratch").0, .keep, "untracked file")
    }
}
