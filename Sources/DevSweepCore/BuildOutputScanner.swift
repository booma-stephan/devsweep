import Foundation

/// Rebuildable output inside git checkouts, so a worktree that has to stay can still give
/// back its build folders. Only recognised build folders that git ignores can be safe.
public struct BuildOutputScanner {
    static let idPrefix = "buildout:"
    /// Folders that are never build output, or have an owner of their own.
    static let skipped: Set<String> = [".git", "node_modules", "Pods", ".claude", ".venv", "venv"]

    let settings: ScanSettings
    let processes: ProcessSnapshot
    let now: Date

    public init(settings: ScanSettings, processes: ProcessSnapshot, now: Date = Date()) {
        self.settings = settings
        self.processes = processes
        self.now = now
    }

    enum Kind: String {
        case xcode = "Xcode build"
        case swift = "Swift build"
        case web = "Web build"
        case packages = "Swift packages"
    }

    public func scan(checkouts: [String]) -> [Candidate] {
        var seen = Set<String>()
        return checkouts.map(FileUtils.canonical).filter { seen.insert($0.lowercased()).inserted }.flatMap(scan(checkout:))
    }

    func scan(checkout: String) -> [Candidate] {
        let builds = Self.buildFolders(in: checkout)
        let project = builds.isEmpty ? nil : WorktreeScanner.mainRepo(ofWorktree: checkout)
        var result = builds.map { candidate($0, kind: $1, checkout: checkout, project: project) }
        if let rest = unrecognisedCache(in: checkout, builds: builds.map(\.0)) { result.append(rest) }
        return result
    }

    /// One folder a person named, judged like in a scan. Nil if it isn't build output in a git checkout.
    public func candidate(at path: String) -> Candidate? {
        let path = FileUtils.canonical(path)
        guard let kind = Self.kind(of: path), let checkout = Self.checkout(containing: path) else { return nil }
        return candidate(path, kind: kind, checkout: checkout, project: WorktreeScanner.mainRepo(ofWorktree: checkout))
    }

    private func candidate(_ path: String, kind: Kind, checkout: String, project: String?) -> Candidate {
        let (verdict, reason) = judge(path, kind: kind, checkout: checkout)
        return Candidate(
            id: Self.idPrefix + path,
            category: .buildCaches,
            title: "\(kind.rawValue) · \((checkout as NSString).lastPathComponent)\(path.dropFirst(checkout.count))",
            detail: FileUtils.abbreviate(path),
            path: path,
            verdict: verdict,
            reason: reason,
            action: .deletePath(path),
            minSizeToShow: 50_000_000,
            project: project
        )
    }

    /// `.cache` can hold anything, including results someone still needs, so what isn't a
    /// known build folder is only pointed out.
    func unrecognisedCache(in checkout: String, builds: [String]) -> Candidate? {
        let cache = checkout + "/.cache"
        guard FileUtils.isDirectory(cache), !FileUtils.isSymlink(cache),
              let total = FileUtils.allocatedSize(cache) else { return nil }
        let known = builds.filter { FileUtils.isStrictlyUnder($0, cache) }.compactMap(FileUtils.allocatedSize).reduce(0, +)
        return Candidate(
            id: "cachefolder:" + cache,
            category: .buildCaches,
            title: "Other files in \((checkout as NSString).lastPathComponent)/.cache",
            detail: FileUtils.abbreviate(cache),
            sizeBytes: max(0, total - known),
            verdict: .review,
            reason: "DevSweep doesn't recognise these files, so it won't delete them. Check the folder yourself.",
            action: .none,
            measureSize: false,
            minSizeToShow: settings.minItemSizeBytes
        )
    }

    // MARK: Finding

    static func kind(of dir: String) -> Kind? {
        let name = (dir as NSString).lastPathComponent
        let parent = (dir as NSString).deletingLastPathComponent
        if name == ".next" || name == ".turbo" { return .web }
        if name == ".build" && FileUtils.exists(parent + "/Package.swift") { return .swift }
        if BuildCacheScanner.looksLikeXcodeBuild(dir) { return .xcode }
        return name != ".build" && looksLikeSwiftPackages(dir) ? .packages : nil
    }

    /// What `xcodebuild -clonedSourcePackagesDirPath` and `swift build --scratch-path` put Swift packages in.
    static func looksLikeSwiftPackages(_ dir: String) -> Bool {
        FileUtils.isDirectory(dir + "/checkouts") && FileUtils.isDirectory(dir + "/repositories")
            && FileUtils.exists(dir + "/workspace-state.json")
    }

    /// A downloaded package someone changed by hand, or that couldn't be checked.
    static func changedPackage(in dir: String) -> String? {
        FileUtils.children(dir + "/checkouts").filter(FileUtils.isDirectory).first { package in
            // Without its own .git, git would answer for the checkout around it.
            guard FileUtils.exists(package + "/.git"), GitSafety.commandsInRepoConfig(package) == nil else { return true }
            let status = Shell.run("git", ["-C", package, "status", "--porcelain"])
            return !status.ok || !status.trimmed.isEmpty
        }.map { ($0 as NSString).lastPathComponent }
    }

    /// Build folders up to four levels down. Hidden folders are searched too; other git
    /// checkouts inside this one aren't, because each is scanned by itself.
    static func buildFolders(in checkout: String, maxDepth: Int = 4, maxFolders: Int = 20_000) -> [(String, Kind)] {
        var result: [(String, Kind)] = []
        var queue = [(checkout, 0)]
        var index = 0
        while index < queue.count, index < maxFolders {
            let (dir, depth) = queue[index]
            index += 1
            guard depth < maxDepth else { continue }
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
            let entries = (try? FileManager.default.contentsOfDirectory(
                at: URL(fileURLWithPath: dir), includingPropertiesForKeys: Array(keys))) ?? []
            for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = url.lastPathComponent
                guard !skipped.contains(name), let values = try? url.resourceValues(forKeys: keys),
                      values.isDirectory == true, values.isSymbolicLink != true else { continue }
                let child = dir + "/" + name
                if FileUtils.exists(child + "/.git") { continue }
                if let kind = kind(of: child) {
                    result.append((child, kind))
                } else {
                    queue.append((child, depth + 1))
                }
            }
        }
        return result
    }

    /// The git checkout `path` is inside of, not counting `path` itself.
    static func checkout(containing path: String) -> String? {
        var dir = (path as NSString).deletingLastPathComponent
        while dir.count > 1 {
            if FileUtils.exists(dir + "/.git") { return dir }
            dir = (dir as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// Whether `path` has the shape of a build folder inside a git checkout.
    static func isBuildFolder(_ path: String) -> Bool {
        kind(of: path) != nil && checkout(containing: path) != nil
    }

    // MARK: Judging

    /// Looks at one folder again, e.g. right before deleting it. Nil if it isn't build output any more.
    func recheck(_ path: String) -> (Verdict, String)? {
        guard let kind = Self.kind(of: path), let checkout = Self.checkout(containing: path) else { return nil }
        return judge(path, kind: kind, checkout: checkout)
    }

    func judge(_ path: String, kind: Kind, checkout: String) -> (Verdict, String) {
        if let user = processes.user(of: path) { return (.keep, "In use by \(user).") }
        // Dev servers and swift run in the project folder, not in the build folder.
        // A project at the top of the checkout is where shells and agents sit too, so this is cautious.
        let project = (path as NSString).deletingLastPathComponent
        if kind != .xcode, let user = processes.user(of: project) {
            return (.keep, "Project is in use by \(user).")
        }
        // xcodebuild doesn't always name its build folder.
        let builders = switch kind {
        case .xcode: ["xcodebuild"]
        case .packages: ["xcodebuild", "swift-build", "swift-test", "swift-run", "swift-package"]
        case .swift, .web: [String]()
        }
        if let user = builders.lazy.compactMap({ processes.user(of: checkout, command: $0) }).first {
            return (.keep, "\(user) is running in this checkout.")
        }
        let gitDir = Shell.run("git", ["-C", checkout, "rev-parse", "--absolute-git-dir"])
        guard gitDir.ok else { return (.keep, "Couldn't read its git checkout.") }
        if FileUtils.exists(gitDir.trimmed + "/locked") { return (.keep, "Its worktree is locked with git worktree lock.") }

        let activity = FileUtils.activity(in: path, excluding: [], maxDepth: 3)
        let idle = FileUtils.idleDays(since: activity.newest, now: now)
        if let idle, idle < 1 { return (.keep, "Built \(Age.describe(days: idle)).") }

        let tracked = Shell.run("git", ["-C", checkout, "ls-files", "-z", "--", path])
        guard tracked.ok else { return (.keep, "Couldn't check whether git tracks files in it.") }
        if !tracked.stdout.isEmpty { return (.keep, "Git tracks files in it.") }
        guard Shell.run("git", ["-C", checkout, "check-ignore", "-q", path]).ok else {
            return (.review, "Looks like build output, but git doesn't ignore it.")
        }
        if let product = Self.keepsake(in: path) {
            return (.review, "Build output, but it holds \(product), which can't be rebuilt exactly.")
        }
        if kind == .packages {
            if let package = Self.changedPackage(in: path) {
                return (.review, "Downloaded Swift packages, but \(package) may have local changes.")
            }
            return (.safe, "Downloaded and built again when needed." + (idle.map { " Last changed \(Age.describe(days: $0))." } ?? ""))
        }
        let last = idle.map { " Last built \(Age.describe(days: $0))." } ?? ""
        return (.safe, "Rebuilt on the next build; the code around it stays." + last)
    }

    /// An archive or signed app someone may have put in a build folder.
    static func keepsake(in dir: String) -> String? {
        guard let files = FileManager.default.enumerator(atPath: dir) else { return nil }
        for case let file as String in files {
            if file.hasSuffix(".xcarchive") || file.hasSuffix(".ipa") { return (file as NSString).lastPathComponent }
            if files.level >= 4 { files.skipDescendants() }
        }
        return nil
    }
}
