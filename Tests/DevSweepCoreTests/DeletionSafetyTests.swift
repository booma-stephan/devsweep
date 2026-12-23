import XCTest
@testable import DevSweepCore

final class DeletionSafetyTests: XCTestCase {
    var home = ""
    let idle = ProcessSnapshot(entries: [])

    override func setUpWithError() throws {
        home = FileUtils.canonical(NSTemporaryDirectory()) + "/devsweep-home-" + UUID().uuidString
        for dir in ["/Documents/app", "/Code/app/keep", "/.ssh", "/Library/Keychains", "/Library/Developer/x"] {
            try FileManager.default.createDirectory(atPath: home + dir, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: home) }

    func protection(allowed: [String] = [], added: [String] = []) -> Protection {
        Protection(allowed: allowed, added: added, home: home)
    }

    // MARK: Protected folders

    func testSystemAndCredentialFoldersCannotBeAllowed() {
        let p = protection(allowed: ["~/.ssh", "/System", "~"])
        for path in ["/", "/Users", "/System/Library/x", "/usr/local/x", home, home + "/Library", home + "/.ssh/id",
                     home + "/Library/Keychains/x", home + "/.SSH/id", "/private/tmp", "/tmp"] {
            XCTAssertEqual(p.block(for: path)?.canAllow, false, path)
        }
        XCTAssertNil(p.block(for: home + "/Library/Developer/x"))
        XCTAssertNil(p.block(for: "/private/tmp/some-build"))
        XCTAssertNil(p.block(for: home + "/Code/app"))
    }

    func testPersonalFoldersAreProtectedUntilAllowed() {
        XCTAssertEqual(protection().block(for: home + "/Documents/app")?.canAllow, true)
        XCTAssertNil(protection(allowed: ["~/Documents"]).block(for: home + "/Documents/app"))
        XCTAssertNotNil(protection(allowed: ["~/Documents"]).block(for: home + "/Desktop/app"))
    }

    func testAddedFolderAlsoProtectsWhatContainsIt() {
        let p = protection(added: [home + "/Code/app/keep"])
        XCTAssertNotNil(p.block(for: home + "/Code/app/keep/file"))
        XCTAssertNotNil(p.block(for: home + "/Code/app"), "deleting the parent would delete it too")
        XCTAssertNil(p.block(for: home + "/Code/app/other"))
        XCTAssertNil(p.block(for: home + "/Code/app/keep-not"))
    }

    func testSymlinksAndDotsDoNotGetAround() throws {
        try FileManager.default.createSymbolicLink(atPath: home + "/Code/link", withDestinationPath: home + "/Documents")
        XCTAssertNotNil(protection().block(for: home + "/Code/link/app"))
        XCTAssertNotNil(protection().block(for: home + "/Code/../Documents/app"))
    }

    func testCleanerRefusesProtectedItems() {
        let path = home + "/Documents/app"
        let actions: [CleanupAction] = [.deletePath(path), .removeWorktree(repo: home, path: path), .command("rm", ["-r", path])]
        for action in actions {
            let item = Candidate(id: "x", category: .worktrees, title: "", path: path, verdict: .safe, reason: "", action: action)
            let error = Cleaner.clean(item, processes: idle, protection: protection())
            XCTAssertTrue(error?.hasPrefix("Refused:") == true, "\(action)")
            XCTAssertTrue(FileUtils.exists(path))
            var items = [item]
            protection().apply(to: &items)
            XCTAssertEqual(items[0].verdict, .keep)
        }
    }

    // MARK: Approval

    func build(_ project: String?, _ verdict: Verdict = .safe) -> Candidate {
        Candidate(id: "buildout:/x", category: .buildCaches, title: "", path: "/x", verdict: verdict, reason: "",
                  action: .deletePath("/x"), project: project)
    }

    func testOnlyApprovedSafeKindsAreAutomatic() {
        let approved = Approvals.rules(for: [build("/Code/one")])
        func automatic(_ item: Candidate, _ mode: ApprovalMode = .afterFirst) -> Bool {
            !Approvals.automatic([item], mode: mode, approved: approved).isEmpty
        }
        XCTAssertTrue(automatic(build("/Code/one")))
        XCTAssertFalse(automatic(build("/Code/one"), .ask))
        XCTAssertFalse(automatic(build("/Code/two")), "another project needs its own approval")
        XCTAssertFalse(automatic(build("/Code/one", .review)))
        XCTAssertFalse(automatic(build("/Code/one", .keep)))
        XCTAssertFalse(automatic(build(nil)))
        XCTAssertTrue(Approvals.rules(for: [build("/Code/one", .review)]).isEmpty, "cleaning a review item approves nothing")
    }

    func testSomeKindsAlwaysAsk() {
        for id in [SystemScanner.snapshotsID, "system:installer:/a", "xcode:archive:/a", XcodeScanner.simulatorPrefix + "A",
                   XcodeScanner.runtimePrefix + "A", "something-new"] {
            let item = Candidate(id: id, category: .system, title: "", verdict: .safe, reason: "", action: .command("true", []))
            XCTAssertNil(item.approvalRule, id)
        }
    }

    func testHistory() throws {
        let file = home + "/logs/history.jsonl"
        CleanupHistory.record(build("/p"), trigger: .agent, error: nil, to: file)
        CleanupHistory.record(build("/p"), trigger: .manual, error: "Refused", to: file)
        let lines = try String(contentsOfFile: file, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].contains("\"trigger\":\"agent\""))
        XCTAssertTrue(lines[1].contains("\"error\":\"Refused\""))
    }
}
