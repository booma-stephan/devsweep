import XCTest
@testable import DevSweepCore

final class SessionLogsTests: XCTestCase {
    var root = ""
    var worktree: String { root + "/worktrees/a1/app" }

    override func setUpWithError() throws {
        root = FileUtils.canonical(NSTemporaryDirectory()) + "/devsweep-sessions-" + UUID().uuidString
        for dir in ["/codex/2026/01/02", "/claude/project", "/worktrees/a1/app", "/worktrees/b2/app"] {
            try FileManager.default.createDirectory(atPath: root + dir, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    func mention(days: Double = 3) -> SessionLogs.Mention? {
        SessionLogs.recent(days: days, roots: [(.codex, root + "/codex"), (.claude, root + "/claude")])
            .outsideMention(of: worktree)
    }

    func writeCodex(cwd: String, _ rest: String, name: String = "one", age: Double = 0) throws {
        let path = root + "/codex/2026/01/02/\(name).jsonl"
        try "{\"type\":\"session_meta\",\"payload\":{\"cwd\":\"\(cwd)\"}}\n\(rest)\n"
            .write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age * 86_400)], ofItemAtPath: path)
    }

    func testSessionBorrowingAToolchainIsFound() throws {
        try writeCodex(cwd: root + "/worktrees/b2/app", "{\"command\":\"\(worktree)/.cache/tools/bin/build\"}")
        XCTAssertEqual(mention()?.sessionFolder, root + "/worktrees/b2/app")
    }

    func testOwnSessionDoesNotCount() throws {
        try writeCodex(cwd: worktree, "{\"command\":\"cat \(worktree)/README.md\"}")
        XCTAssertNil(mention())
    }

    func testCodexCommandRunInsideAnotherWorktreeCounts() throws {
        try writeCodex(cwd: root + "/worktrees/b2/app", "{\"cwd\":\"\(worktree)/tools\"}")
        XCTAssertNotNil(mention())
    }

    func testListingOrSimilarNamesDoNotCount() throws {
        try writeCodex(cwd: root + "/worktrees/b2/app", "{\"output\":\"\(worktree) abc [main]\\n\(worktree)-two/file\"}")
        XCTAssertNil(mention())
    }

    func testOldSessionsAreIgnored() throws {
        try writeCodex(cwd: root, "\(worktree)/file", age: 10)
        XCTAssertNil(mention())
        XCTAssertNotNil(mention(days: 30))
    }

    func testOwnSessionDoesNotHideABorrower() throws {
        try writeCodex(cwd: worktree, "\(worktree)/file", name: "own")
        try writeCodex(cwd: root + "/worktrees/b2/app", "\(worktree)/file", name: "other", age: 1)
        XCTAssertEqual(mention()?.sessionFolder, root + "/worktrees/b2/app")
    }

    func testClaudeSessionThatMovedIntoTheWorktreeOwnsIt() throws {
        let log = root + "/claude/project/s.jsonl"
        try "{\"cwd\":\"\(root)\"}\n{\"cwd\":\"\(worktree)\",\"text\":\"\(worktree)/file\"}\n"
            .write(toFile: log, atomically: true, encoding: .utf8)
        XCTAssertNil(mention())
        try "{\"cwd\":\"\(root)\",\"text\":\"\(worktree)/file\"}\n".write(toFile: log, atomically: true, encoding: .utf8)
        XCTAssertNotNil(mention())
    }

    func testEmptyOrMissingLogs() throws {
        try "".write(toFile: root + "/claude/project/empty.jsonl", atomically: true, encoding: .utf8)
        XCTAssertNil(mention())
        XCTAssertNil(SessionLogs.recent(days: 3, roots: [(.codex, root + "/missing")]).outsideMention(of: worktree))
    }

    func testRootsFollowTheEnvironment() {
        func roots(_ env: [String: String]) -> [String] { SessionLogs.defaultRoots(environment: env).map(\.1) }
        let standard = ["~/.codex/sessions", "~/.claude/projects"]
        XCTAssertEqual(roots([:]), standard)
        XCTAssertEqual(roots(["CODEX_HOME": "", "CLAUDE_CONFIG_DIR": ""]), standard)
        XCTAssertEqual(roots(["CODEX_HOME": "/a", "CLAUDE_CONFIG_DIR": "/b"]), ["/a/sessions", "/b/projects"])
    }

    func testNeedleMatchesShortForms() {
        XCTAssertEqual(SessionLogs.needle(for: "/Users/me/.codex/worktrees/a/app", home: "/Users/me"), "/.codex/worktrees/a/app/")
        XCTAssertEqual(SessionLogs.needle(for: "/private/tmp/app", home: "/Users/me"), "/tmp/app/")
        XCTAssertEqual(SessionLogs.needle(for: "/Volumes/x/app", home: "/Users/me"), "/Volumes/x/app/")
    }

    /// A real, pushed worktree goes to review, and the recheck before cleaning notices too.
    func testBorrowedWorktreeGoesToReview() throws {
        func git(_ dir: String, _ args: String...) {
            let r = Shell.run("git", ["-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "init.defaultBranch=main",
                                      "-c", "commit.gpgsign=false", "-C", dir] + args)
            XCTAssertTrue(r.ok, r.stderr)
        }
        let repo = root + "/repo", path = root + "/wt"
        git(root, "init", "--bare", root + "/remote.git")
        git(root, "clone", root + "/remote.git", repo)
        git(repo, "commit", "--allow-empty", "-m", "a")
        git(repo, "push", "-u", "origin", "main")
        git(repo, "worktree", "add", "-b", "done", path)

        let settings = ScanSettings(codeFolders: [], worktreeFolders: [], minIdleDays: 0)
        let idle = ProcessSnapshot(entries: [])
        func scan(_ sessions: SessionLogs) -> Candidate? {
            WorktreeScanner(settings: settings, processes: idle, prLookup: { _, _ in [] }, sessions: sessions)
                .scan(repos: [repo]).candidates.first
        }
        let safe = try XCTUnwrap(scan(.none))
        XCTAssertEqual(safe.verdict, .safe)

        try writeCodex(cwd: root + "/elsewhere", "\(path)/.cache/tools/bin/build")
        let sessions = SessionLogs.recent(days: 3, roots: [(.codex, root + "/codex")])
        let review = try XCTUnwrap(scan(sessions))
        XCTAssertEqual(review.verdict, .review)
        XCTAssertTrue(review.reason.contains("may still need them"), review.reason)

        let revalidator = Revalidator(settings: settings, processes: idle, prLookup: { _, _ in [] },
                                      sessions: sessions, backup: .unknown)
        XCTAssertNotNil(revalidator.problem(with: safe, scannedAt: Date()))
        XCTAssertNil(revalidator.problem(with: review, scannedAt: Date()), "a person chose it after seeing the reason")
    }
}

final class BackupHealthTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func daysAgo(_ n: Double) -> Date { now.addingTimeInterval(-n * 86_400) }

    func parse(_ root: [String: Any]) throws -> BackupHealth {
        BackupHealth.parse(try PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0))
    }

    func testParsing() throws {
        XCTAssertEqual(try parse(["AutoBackup": true]), .notSetUp)
        XCTAssertEqual(try parse(["Destinations": [[String: Any]]()]), .notSetUp)
        XCTAssertEqual(try parse(["Destinations": [["AttemptDates": [now]]]]), .neverCompleted, "attempts aren't backups")
        XCTAssertEqual(try parse(["Destinations": [
            ["SnapshotDates": [daysAgo(30)], "AttemptDates": [now]],
            ["SnapshotDates": [daysAgo(9), daysAgo(5)]],
        ]]), .lastCompleted(daysAgo(5)))
        XCTAssertEqual(BackupHealth.parse(Data("nonsense".utf8)), .unknown)
    }

    func testOnlyARecentBackupMakesSnapshotsSafe() {
        func verdict(_ b: BackupHealth) -> Verdict { SystemScanner.judgeSnapshots(b, now: now).0 }
        XCTAssertEqual(verdict(.lastCompleted(daysAgo(8))), .safe)
        for health: BackupHealth in [.lastCompleted(daysAgo(15)), .neverCompleted, .notSetUp, .unknown] {
            XCTAssertEqual(verdict(health), .review)
        }
    }

    func testWarningOnlyWhenASetUpBackupIsStale() {
        func warned(_ b: BackupHealth) -> Bool { !SystemScanner(now: now).backupWarning(b).isEmpty }
        XCTAssertTrue(warned(.lastCompleted(daysAgo(30))))
        XCTAssertTrue(warned(.neverCompleted))
        XCTAssertFalse(warned(.lastCompleted(daysAgo(1))))
        XCTAssertFalse(warned(.notSetUp))
        XCTAssertFalse(warned(.unknown))
    }

    func testSnapshotsAreRecheckedBeforeCleaning() {
        func problem(_ verdict: Verdict, _ backup: BackupHealth) -> String? {
            let item = Candidate(id: SystemScanner.snapshotsID, category: .system, title: "", verdict: verdict, reason: "",
                                 action: .command("true", []))
            return Revalidator(settings: ScanSettings(), processes: ProcessSnapshot(entries: []), prLookup: { _, _ in [] },
                               sessions: .none, backup: backup).problem(with: item, scannedAt: Date())
        }
        XCTAssertNotNil(problem(.safe, .neverCompleted))
        XCTAssertNil(problem(.review, .neverCompleted), "a person chose it after seeing the warning")
        XCTAssertNil(problem(.safe, .lastCompleted(Date())))
    }
}
