import XCTest
@testable import DevSweepCore

/// Builds a fake home folder with the files developer tools leave behind.
final class FolderDiscoveryTests: XCTestCase {
    var home = ""

    override func setUpWithError() throws {
        home = FileUtils.canonical(NSTemporaryDirectory()) + "/devsweep-home-" + UUID().uuidString
        try mkdir("")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: home)
    }

    func mkdir(_ relative: String) throws {
        try FileManager.default.createDirectory(atPath: home + "/" + relative, withIntermediateDirectories: true)
    }

    func write(_ relative: String, _ text: String) throws {
        try text.write(toFile: home + "/" + relative, atomically: true, encoding: .utf8)
    }

    func testFindsFoldersFromToolsAndGroupsThem() throws {
        for dir in ["work/clients/acme/app", "work/clients/acme/api", "side/tool", "solo",
                    "Library/Application Support/Thing", ".config/x", "agents/worktrees/abc/repo"] {
            try mkdir(dir)
        }
        let projects = ["work/clients/acme/app", "work/clients/acme/api", "solo",
                        "Library/Application Support/Thing", ".config/x", "agents/worktrees/abc/repo", "gone"]
            .map { "\"\(home)/\($0)\": {}" }
            .joined(separator: ",")
        try write(".claude.json", #"{"oauthAccount": {"emailAddress": "x@example.com"}, "projects": {"# + projects + "}}")

        try mkdir("Library/Application Support/Cursor/User/workspaceStorage/abc")
        let folderURL = URL(fileURLWithPath: home + "/side/tool").absoluteString
        try write("Library/Application Support/Cursor/User/workspaceStorage/abc/workspace.json", #"{"folder": "\#(folderURL)"}"#)
        try mkdir("Library/Application Support/Code/User/workspaceStorage/def")
        try write("Library/Application Support/Code/User/workspaceStorage/def/workspace.json",
                  #"{"folder": "vscode-remote://ssh-remote+box/home/x"}"#)

        let discovery = FolderDiscovery(home: home, environment: ["CODEX_HOME": home + "/agents"])
        try mkdir("agents/worktrees")
        let found = discovery.discover().filter { !$0.sources.contains(.common) }
        let byPath = Dictionary(uniqueKeysWithValues: found.map { (String($0.path.dropFirst(home.count + 1)), $0) })

        XCTAssertEqual(byPath["work/clients/acme"]?.projectCount, 2, "sibling repos share one parent folder")
        XCTAssertEqual(byPath["work/clients/acme"]?.sources, [.claudeCode])
        XCTAssertEqual(byPath["side"]?.sources, [.cursor])
        XCTAssertNotNil(byPath["solo"], "a repo directly in home is scanned on its own")
        XCTAssertEqual(byPath["agents/worktrees"]?.kind, .agentWorktrees, "CODEX_HOME is honoured")
        XCTAssertNil(byPath["Library/Application Support"])
        XCTAssertNil(byPath[".config"])
        XCTAssertNil(byPath["agents/worktrees/abc"], "projects inside agent worktrees aren't code folders")
        XCTAssertFalse(found.contains { $0.path == home }, "never the home folder itself")
        XCTAssertFalse(found.contains { $0.path.contains("ssh-remote") })
    }

    func testNestedFoldersCollapseIntoTheOuterOne() {
        let folders = FolderDiscovery.removeNested([
            DiscoveredFolder(path: "/h/code", kind: .code, sources: [.common], projectCount: 0),
            DiscoveredFolder(path: "/h/code/team", kind: .code, sources: [.claudeCode], projectCount: 3),
            DiscoveredFolder(path: "/h/.codex/worktrees", kind: .agentWorktrees, sources: [.codex], projectCount: 0),
        ])
        XCTAssertEqual(folders.map(\.path).sorted(), ["/h/.codex/worktrees", "/h/code"])
        XCTAssertEqual(folders.first { $0.path == "/h/code" }?.projectCount, 3)
        XCTAssertEqual(folders.first { $0.path == "/h/code" }?.sources, [.claudeCode, .common])
    }

    func testChoiceAddsAndDisablesFolders() throws {
        try mkdir("mine")
        let discovered = [
            DiscoveredFolder(path: home + "/work", kind: .code, sources: [.vscode], projectCount: 4),
            DiscoveredFolder(path: home + "/.codex/worktrees", kind: .agentWorktrees, sources: [.codex], projectCount: 0),
        ]
        let choice = FolderChoice(autoDiscover: true, added: [home + "/mine"], disabled: [home + "/WORK"])
        let settings = choice.scanSettings(discovered: discovered)
        XCTAssertEqual(settings.codeFolders, [home + "/mine"], "disabled match ignores case")
        XCTAssertEqual(settings.worktreeFolders, [home + "/.codex/worktrees"])

        let manualOnly = FolderChoice(autoDiscover: false, added: [home + "/mine"], disabled: [])
        XCTAssertEqual(manualOnly.scanSettings(discovered: discovered).codeFolders, [home + "/mine"])
        XCTAssertTrue(manualOnly.scanSettings(discovered: discovered).worktreeFolders.isEmpty)
    }
}
