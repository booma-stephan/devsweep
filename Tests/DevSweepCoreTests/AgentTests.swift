import XCTest
@testable import DevSweepCore

final class AgentTests: XCTestCase {
    var root = ""

    override func setUpWithError() throws {
        root = FileUtils.canonical(NSTemporaryDirectory()) + "/devsweep-agent-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: root) }

    func testHeavyCommands() {
        for command in ["xcodebuild -scheme App build", "cd app && xcodebuild test", "FOO=1 xcrun xcodebuild", "/usr/bin/xcodebuild build",
                        "xcrun simctl create A B", "git worktree add ../x", "git -C /a/b worktree add x", "time swift build",
                        "pnpm install --frozen-lockfile", "(npm ci)", "docker compose up -d", "echo a\nswift test"] {
            XCTAssertTrue(AgentGate.isHeavy(command: command), command)
        }
        for command in ["ls", "xcodebuild -list", "xcodebuild -version", "git status", "git worktree list", "grep xcodebuild README.md",
                        "xcrun simctl list", "npm test", "swift --version", "cat npm-install.md"] {
            XCTAssertFalse(AgentGate.isHeavy(command: command), command)
        }
    }

    func testEvents() {
        func needs(_ json: String) -> Bool { AgentGate.needsCheck(event: Data(json.utf8)) }
        XCTAssertTrue(needs(#"{"tool_name":"Bash","tool_input":{"command":"swift build"}}"#))
        XCTAssertTrue(needs(#"{"tool_name":"EnterWorktree","tool_input":{}}"#))
        XCTAssertFalse(needs(#"{"tool_name":"Read","tool_input":{"command":"swift build"}}"#))
        XCTAssertFalse(needs(#"{"tool_name":"Bash"}"#))
        XCTAssertFalse(needs("nonsense"))
    }

    func testSpaceLevels() {
        XCTAssertEqual(AgentGate.space(free: 20, target: 20, minimum: 5), .enough)
        XCTAssertEqual(AgentGate.space(free: 19, target: 20, minimum: 5), .low)
        XCTAssertEqual(AgentGate.space(free: 5, target: 20, minimum: 5), .low)
        XCTAssertEqual(AgentGate.space(free: 4, target: 20, minimum: 5), .critical)
    }

    func testPluginState() {
        XCTAssertEqual(ClaudeConnection.parse(#"[{"id":"other@x","enabled":true}]"#), .notConnected)
        XCTAssertEqual(ClaudeConnection.parse(#"[{"id":"devsweep@devsweep","enabled":true}]"#), .connected)
        XCTAssertEqual(ClaudeConnection.parse(#"[{"id":"devsweep@devsweep","enabled":false}]"#), .disabled)
        guard case .unknown = ClaudeConnection.parse("oops") else { return XCTFail() }
    }

    func testOnlyOneCleansAtATime() {
        let path = root + "/clean.lock"
        var first = CleanupLock(path: path)
        XCTAssertNotNil(first)
        XCTAssertNil(CleanupLock(path: path, wait: 0.3))
        first = nil
        XCTAssertNotNil(CleanupLock(path: path))
    }

    /// Two projects with old build output, one approved: only that one is found, and
    /// cleaning stops as soon as there's enough space.
    func testApprovedScanAndStoppingEarly() throws {
        func git(_ dir: String, _ args: String...) {
            let r = Shell.run("git", ["-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "init.defaultBranch=main",
                                      "-c", "commit.gpgsign=false", "-C", dir] + args)
            XCTAssertTrue(r.ok, r.stderr)
        }
        let old = Date().addingTimeInterval(-3 * 86_400)
        for name in ["one", "two"] {
            let repo = root + "/" + name
            for build in ["a", "b"] {
                let dir = repo + "/.cache/\(build)"
                for sub in ["/Build", "/Logs"] {
                    try FileManager.default.createDirectory(atPath: dir + sub, withIntermediateDirectories: true)
                    let file = dir + sub + "/data"
                    XCTAssertTrue(FileManager.default.createFile(atPath: file, contents: nil))
                    // Over the 50 MB below which build folders aren't listed.
                    if sub == "/Build" { try Data(count: 51_000_000).write(to: URL(fileURLWithPath: file)) }
                    for path in [file, dir + sub, dir] {
                        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: path)
                    }
                }
            }
            try ".cache\n".write(toFile: repo + "/.gitignore", atomically: true, encoding: .utf8)
            git(repo, "init")
        }
        let settings = ScanSettings(codeFolders: [root], worktreeFolders: [])
        let rule = ApprovalRule(key: "build:" + (root + "/one").lowercased(), label: "")
        let found = ScanEngine(settings: settings).scan(approved: [rule])
        XCTAssertEqual(found.candidates.compactMap(\.path), [root + "/one/.cache/a", root + "/one/.cache/b"])
        XCTAssertTrue(found.candidates.allSatisfy { $0.verdict == .safe })

        var calls = 0
        let outcome = CleanupRunner(settings: settings, backup: .unknown, historyPath: root + "/history.jsonl")
            .run(found.candidates, scannedAt: found.date, trigger: .agent, isDone: { calls += 1; return calls > 1 })
        XCTAssertEqual(outcome.cleaned.count, 1)
        XCTAssertFalse(FileUtils.exists(root + "/one/.cache/a"))
        XCTAssertTrue(FileUtils.exists(root + "/one/.cache/b"))
        XCTAssertTrue(FileUtils.exists(root + "/two/.cache/a"))
    }
}
