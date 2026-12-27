import XCTest
@testable import DevSweepCore

final class XcodeCoverageTests: XCTestCase {
    var root = ""
    let idle = ProcessSnapshot(entries: [])
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func daysAgo(_ n: Double) -> Date { now.addingTimeInterval(-n * 86_400) }

    override func setUpWithError() throws {
        root = FileUtils.canonical(NSTemporaryDirectory()) + "/devsweep-xcode-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: root) }

    // MARK: Simulators

    func device(_ state: String = "Shutdown", used: Date?) -> SimctlDevice {
        SimctlDevice(udid: "A", name: "Phone", state: state, isAvailable: true, lastUsedAt: used,
                     runtimeIdentifier: "com.apple.CoreSimulator.SimRuntime.iOS-27-2")
    }

    func testSimulatorsAreNeverSafe() {
        let scanner = XcodeScanner(settings: ScanSettings(), processes: idle, now: now)
        func verdict(_ d: SimctlDevice) -> Verdict { scanner.judgeSimulator(d, path: "/x/A").0 }
        XCTAssertEqual(verdict(device(used: daysAgo(90))), .review)
        XCTAssertEqual(verdict(device(used: nil)), .review)
        XCTAssertEqual(verdict(device(used: daysAgo(1))), .keep)
        XCTAssertEqual(verdict(device("Booted", used: daysAgo(90))), .keep)
        let busy = ProcessSnapshot(entries: [.init(pid: 1, command: "launchd_sim", path: "/x/A")])
        XCTAssertEqual(XcodeScanner(settings: ScanSettings(), processes: busy, now: now)
            .judgeSimulator(device(used: daysAgo(90)), path: "/x/A").0, .keep)
    }

    func testDeviceListing() throws {
        let json = #"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4":[{"udid":"A","name":"Phone","state":"Booted","isAvailable":true,"lastUsedAt":"2026-12-01T10:00:00Z"},{"udid":"B","name":"Old","state":"Shutdown"}]}}"#
        let devices = try XCTUnwrap(SimctlDevices.parse(json))
        XCTAssertEqual(devices.map(\.udid), ["A", "B"])
        XCTAssertEqual(devices[0].runtimeName, "iOS 27.2")
        XCTAssertNotNil(devices[0].lastUsedAt)
        XCTAssertFalse(devices[1].isAvailable)
        XCTAssertNil(SimctlDevices.parse("not json"))
    }

    func testRuntimes() throws {
        func raw(_ id: String, _ version: String, deletable: Bool = true) -> String {
            "\"\(id)\":{\"identifier\":\"\(id)\",\"runtimeIdentifier\":\"r\(version)\",\"platformIdentifier\":\"com.apple.platform.iphonesimulator\",\"version\":\"\(version)\",\"sizeBytes\":5,\"deletable\":\(deletable)}"
        }
        let runtimes = try XCTUnwrap(SimctlRuntime.parse("{\(raw("a", "27.9")),\(raw("b", "27.10")),\(raw("c", "26.0", deletable: false))}"))
        let scanner = XcodeScanner(settings: ScanSettings(), processes: idle, now: now)
        var old = device(used: nil)
        old.runtimeIdentifier = "r27.9"
        XCTAssertEqual(scanner.runtimes(runtimes, devices: [old]).map(\.verdict), [.review, .keep], "27.10 is newer than 27.9")
        old.state = "Booted"
        XCTAssertEqual(scanner.runtimes(runtimes, devices: [old]).map(\.verdict), [.keep, .keep])
    }

    func testPreviewsAreKeptWhileXcodeIsOpen() {
        func verdict(_ p: ProcessSnapshot, _ d: SimctlDevice) -> Verdict {
            XcodeScanner(settings: ScanSettings(), processes: p, now: now).judgePreviews([d], path: "/x").0
        }
        XCTAssertEqual(verdict(idle, device(used: daysAgo(2))), .safe)
        XCTAssertEqual(verdict(idle, device(used: daysAgo(0.5))), .keep)
        XCTAssertEqual(verdict(idle, device("Booted", used: daysAgo(2))), .keep)
        let open = ProcessSnapshot(entries: ProcessSnapshot.parsePs("  7 /Applications/Xcode 27.app/Contents/MacOS/Xcode\n"))
        XCTAssertEqual(verdict(open, device(used: daysAgo(2))), .keep)
    }

    func testProcessPathsWithSpacesAndRelativeBuildFolders() {
        let entries = ProcessSnapshot.parsePs("""
          8 launchd_sim /Users/me/Previews/Simulator Devices/AB/data/var/run/launchd_bootstrap.plist
          9 /usr/bin/xcodebuild -derivedDataPath .cache/dd build
        """)
        XCTAssertEqual(entries.map(\.path), ["/Users/me/Previews/Simulator Devices/AB", ".cache/dd"])
        let resolved = ProcessSnapshot.resolve(entries, cwds: [.init(pid: 9, command: "xcodebuild", path: "/work/app")])
        XCTAssertEqual(resolved.last?.path, "/work/app/.cache/dd")
    }

    // MARK: Build output

    @discardableResult
    func git(_ args: String...) -> ShellResult {
        let r = Shell.run("git", ["-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "init.defaultBranch=main",
                                  "-c", "commit.gpgsign=false", "-C", root] + args)
        XCTAssertTrue(r.ok, r.stderr)
        return r
    }

    func write(_ path: String) throws {
        let full = root + "/" + path
        try FileManager.default.createDirectory(atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try "x".write(toFile: full, atomically: true, encoding: .utf8)
    }

    func makeCheckout() throws {
        git("init")
        try ".cache\n.build\n".write(toFile: root + "/.gitignore", atomically: true, encoding: .utf8)
        try write("src/main.swift")
        try write(".cache/a/Derived/Build/Products/app")
        try write(".cache/a/Derived/Logs/log")
        try write(".cache/traces/result.json")
        git("add", ".")
        git("commit", "-m", "a")
    }

    func judge(_ processes: ProcessSnapshot? = nil, after days: Double = 2) -> (Verdict, String)? {
        BuildOutputScanner(settings: ScanSettings(), processes: processes ?? idle, now: Date().addingTimeInterval(days * 86_400))
            .recheck(root + "/.cache/a/Derived")
    }

    func testBuildFolderInAnEditedCheckoutIsSafe() throws {
        try makeCheckout()
        try write("src/uncommitted.swift")
        XCTAssertEqual(BuildOutputScanner.buildFolders(in: root).map(\.0), [root + "/.cache/a/Derived"])
        XCTAssertEqual(judge()?.0, .safe)
        XCTAssertEqual(judge(after: 0)?.0, .keep, "just built")
        XCTAssertNil(BuildOutputScanner(settings: ScanSettings(), processes: idle).recheck(root + "/.cache/traces"))
    }

    func testBuildFolderInUseOrLockedIsKept() throws {
        try makeCheckout()
        XCTAssertEqual(judge(ProcessSnapshot(entries: [.init(pid: 1, command: "xcodebuild", path: root)]))?.0, .keep)
        XCTAssertEqual(judge(ProcessSnapshot(entries: [.init(pid: 1, command: "zsh", path: root)]))?.0, .safe)
        try write(".git/locked")
        XCTAssertEqual(judge()?.0, .keep)
    }

    func testTrackedUnignoredOrArchivedOutputIsNotSafe() throws {
        try makeCheckout()
        try write(".cache/a/Derived/Build/App.xcarchive/Info.plist")
        XCTAssertEqual(judge()?.0, .review)
        try FileManager.default.removeItem(atPath: root + "/.cache/a/Derived/Build/App.xcarchive")
        try "".write(toFile: root + "/.gitignore", atomically: true, encoding: .utf8)
        XCTAssertEqual(judge()?.0, .review)
        git("add", ".cache/a/Derived/Logs/log")
        XCTAssertEqual(judge()?.0, .keep)
    }

    func testUnrecognisedCacheIsAdviceOnly() throws {
        try makeCheckout()
        let item = try XCTUnwrap(BuildOutputScanner(settings: ScanSettings(), processes: idle).scan(checkout: root).last)
        XCTAssertEqual(item.verdict, .review)
        XCTAssertFalse(item.isActionable)
    }

    func makePackages() throws -> String {
        try makeCheckout()
        let packages = root + "/.cache/swift/packages"
        try write(".cache/swift/packages/workspace-state.json")
        try write(".cache/swift/packages/repositories/lib/HEAD")
        try write(".cache/swift/packages/checkouts/lib/Package.swift")
        git("-C", packages + "/checkouts/lib", "init")
        git("-C", packages + "/checkouts/lib", "add", ".")
        git("-C", packages + "/checkouts/lib", "commit", "-m", "a")
        return packages
    }

    func judgePackages(_ path: String, _ processes: ProcessSnapshot? = nil, after days: Double = 2) -> Verdict? {
        BuildOutputScanner(settings: ScanSettings(), processes: processes ?? idle, now: Date().addingTimeInterval(days * 86_400))
            .candidate(at: path)?.verdict
    }

    func testDownloadedSwiftPackagesAreSafeUnlessUsedOrEdited() throws {
        let packages = try makePackages()
        XCTAssertTrue(BuildOutputScanner.buildFolders(in: root).map(\.0).contains(packages))
        XCTAssertEqual(judgePackages(packages), .safe)
        XCTAssertTrue(Cleaner.isDeletable(packages, codeFolders: []))
        XCTAssertEqual(judgePackages(packages, after: 0), .keep, "just downloaded")
        XCTAssertEqual(judgePackages(packages, ProcessSnapshot(entries: [.init(pid: 1, command: "swift-build", path: root)])), .keep)
        try write(".cache/swift/packages/checkouts/lib/edited.swift")
        XCTAssertEqual(judgePackages(packages), .review)
    }

    func testPackageThatGitCannotCheckIsNotSafe() throws {
        let packages = try makePackages()
        try FileManager.default.removeItem(atPath: packages + "/checkouts/lib/.git")
        XCTAssertEqual(judgePackages(packages), .review)
    }

    func testNamingAnyOtherFolderIsRefused() throws {
        let packages = try makePackages()
        let found = ScanEngine(settings: ScanSettings()).buildOutput(at: [packages, packages, root + "/src", root + "/.cache", root])
        XCTAssertEqual(found.items.map(\.verdict), [.keep], "named twice, listed once, and just downloaded")
        XCTAssertEqual(found.unknown, [root + "/src", root + "/.cache", root])
    }

    func testClaudeSessionFoldersAreDeletableOneByOne() {
        let sessions = BuildCacheScanner.claudeSessions
        XCTAssertTrue(Cleaner.isDeletable(sessions + "/123", codeFolders: []))
        XCTAssertFalse(Cleaner.isDeletable(sessions, codeFolders: []))
        XCTAssertFalse(Cleaner.isDeletable(sessions + "/123/scratchpad", codeFolders: []))
    }

    func testDeletingBuildOutputLeavesTheRestAlone() throws {
        try makeCheckout()
        let parent = root + "/.cache/a", build = parent + "/Derived"
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: parent)
        let item = Candidate(id: BuildOutputScanner.idPrefix + build, category: .buildCaches, title: "", path: build,
                             verdict: .safe, reason: "", action: .deletePath(build))
        XCTAssertNil(Cleaner.clean(item, processes: idle))
        XCTAssertFalse(FileUtils.exists(build))
        XCTAssertTrue(FileUtils.exists(root + "/.cache/traces/result.json"))
        XCTAssertEqual(FileUtils.modificationDate(parent), old, "the worktree doesn't look edited")
        XCTAssertNil(Cleaner.clean(item, processes: idle), "already gone is fine")
        XCTAssertFalse(Cleaner.isDeletable(root + "/.cache", codeFolders: []))
        XCTAssertFalse(Cleaner.isDeletable(root + "/src", codeFolders: []))
    }

    func testCommandsOnAFolderNeedTheInUseCheck() {
        let item = Candidate(id: "x", category: .xcode, title: "", path: root, verdict: .safe, reason: "", action: .command("true", []))
        XCTAssertNotNil(Cleaner.clean(item, processes: ProcessSnapshot(entries: [], isComplete: false)))
        var items = [item]
        ScanEngine.markUnchecked(&items)
        XCTAssertEqual(items[0].verdict, .review)
    }
}
