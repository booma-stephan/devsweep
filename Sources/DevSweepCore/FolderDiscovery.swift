import Foundation

/// Where DevSweep learned about a folder.
public enum FolderSource: String, Sendable, CaseIterable, Comparable {
    case manual = "Added by you"
    case claudeCode = "Claude Code"
    case vscode = "VS Code"
    case cursor = "Cursor"
    case windsurf = "Windsurf"
    case vscodium = "VSCodium"
    case codex = "Codex"
    case common = "Common location"

    public static func < (a: FolderSource, b: FolderSource) -> Bool {
        let order = allCases
        return order.firstIndex(of: a)! < order.firstIndex(of: b)!
    }
}

public enum FolderKind: String, Sendable {
    /// Holds repositories. Scanned for repos and .next/.turbo caches.
    case code
    /// Where an agent tool keeps its worktrees outside the repository.
    case agentWorktrees
}

public struct DiscoveredFolder: Identifiable, Sendable, Equatable {
    public let path: String
    public let kind: FolderKind
    public var sources: [FolderSource]
    /// How many projects the tools know of inside this folder.
    public var projectCount: Int

    public var id: String { path }
}

/// Finds the folders a developer keeps code in, from what their tools already record.
///
/// Privacy: only folder paths are read from these files, and only to decide what to
/// scan on this Mac. Nothing is sent anywhere, logged, or stored. Settings keep only
/// the folders the person added or turned off.
public struct FolderDiscovery {
    let home: String
    let environment: [String: String]

    public init(home: String = NSHomeDirectory(), environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.home = FileUtils.canonical(home)
        self.environment = environment
    }

    public func discover() -> [DiscoveredFolder] {
        var projects: [(String, FolderSource)] = []
        projects += claudeCodeProjects().map { ($0, .claudeCode) }
        let editors: [(String, FolderSource)] = [
            ("Code", .vscode), ("Code - Insiders", .vscode), ("Cursor", .cursor),
            ("Windsurf", .windsurf), ("VSCodium", .vscodium),
        ]
        for (app, source) in editors {
            projects += editorFolders(app: app).map { ($0, source) }
        }

        var folders: [String: DiscoveredFolder] = [:]
        func add(_ path: String, _ kind: FolderKind, _ source: FolderSource, projects: Int) {
            if var existing = folders[path.lowercased()] {
                if !existing.sources.contains(source) { existing.sources.append(source) }
                existing.projectCount += projects
                folders[path.lowercased()] = existing
            } else {
                folders[path.lowercased()] = DiscoveredFolder(path: path, kind: kind, sources: [source], projectCount: projects)
            }
        }

        let agentRoots = agentWorktreeRoots()
        for (root, source) in agentRoots {
            add(root, .agentWorktrees, source, projects: 0)
        }

        for (project, source) in projects {
            guard let folder = codeFolder(for: project, agentRoots: agentRoots.map(\.0)) else { continue }
            add(folder, .code, source, projects: 1)
        }
        for name in ScanSettings.defaultCodeFolders {
            let path = FileUtils.expand(name)
            if FileUtils.isDirectory(path) { add(FileUtils.canonical(path), .code, .common, projects: 0) }
        }

        return Self.removeNested(Array(folders.values)).sorted {
            if $0.kind != $1.kind { return $0.kind == .code }
            return $0.path.localizedStandardCompare($1.path) == .orderedAscending
        }
    }

    // MARK: Sources

    /// Project paths from Claude Code's `~/.claude.json` (the keys of `projects`).
    func claudeCodeProjects() -> [String] {
        var files = [home + "/.claude.json"]
        if let dir = environment["CLAUDE_CONFIG_DIR"], !dir.isEmpty {
            files.insert(FileUtils.expand(dir) + "/.claude.json", at: 0)
        }
        for file in files {
            guard let data = FileManager.default.contents(atPath: file),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let projects = json["projects"] as? [String: Any] else { continue }
            return Array(projects.keys)
        }
        return []
    }

    /// Folders opened in a VS Code–based editor, from its `workspaceStorage/*/workspace.json`.
    func editorFolders(app: String) -> [String] {
        let storage = home + "/Library/Application Support/\(app)/User/workspaceStorage"
        return FileUtils.children(storage).compactMap { dir in
            guard let data = FileManager.default.contents(atPath: dir + "/workspace.json"),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let folder = json["folder"] as? String,
                  let url = URL(string: folder), url.isFileURL else { return nil }
            return url.path
        }
    }

    /// Worktree folders of agent tools that keep them outside the repository.
    /// Claude Code keeps its worktrees inside the repo, so git finds those.
    func agentWorktreeRoots() -> [(String, FolderSource)] {
        var roots: [(String, FolderSource)] = []
        let codexHome = environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : FileUtils.expand($0) } ?? home + "/.codex"
        for (path, source) in [(codexHome + "/worktrees", FolderSource.codex), (home + "/.cursor/worktrees", .cursor)] {
            if FileUtils.isDirectory(path) { roots.append((FileUtils.canonical(path), source)) }
        }
        return roots
    }

    // MARK: Grouping

    /// The folder to scan for one project: its parent, so sibling repositories
    /// are found too. Nil for places that shouldn't be scanned.
    func codeFolder(for project: String, agentRoots: [String]) -> String? {
        guard project.hasPrefix("/"), FileUtils.isDirectory(project) else { return nil }
        let path = FileUtils.canonical(project)
        // Only folders inside the home folder, and not the home folder itself.
        guard FileUtils.isStrictlyUnder(path, home) else { return nil }
        // Not app data, hidden tool folders or agent worktrees.
        let relative = String(path.dropFirst(home.count + 1))
        let first = relative.split(separator: "/").first.map(String.init) ?? ""
        if first == "Library" || first.hasPrefix(".") { return nil }
        if agentRoots.contains(where: { FileUtils.isSameOrUnder(path, $0) }) { return nil }
        if path.contains("/.claude/worktrees/") { return nil }

        let parent = (path as NSString).deletingLastPathComponent
        // A repo directly in the home folder is scanned on its own.
        return parent.lowercased() == home.lowercased() ? path : parent
    }

    /// Drops folders that sit inside another folder of the same kind.
    static func removeNested(_ folders: [DiscoveredFolder]) -> [DiscoveredFolder] {
        let sorted = folders.sorted { $0.path.count < $1.path.count }
        var kept: [DiscoveredFolder] = []
        for folder in sorted {
            if let index = kept.firstIndex(where: { $0.kind == folder.kind && FileUtils.isStrictlyUnder(folder.path, $0.path) }) {
                kept[index].projectCount += folder.projectCount
                for source in folder.sources where !kept[index].sources.contains(source) {
                    kept[index].sources.append(source)
                }
            } else {
                kept.append(folder)
            }
        }
        return kept.map { var f = $0; f.sources.sort(); return f }
    }
}

/// The folders a scan uses: discovered ones, plus ones the person added,
/// minus ones they turned off.
public struct FolderChoice: Sendable, Equatable {
    public var autoDiscover: Bool
    public var added: [String]
    public var disabled: [String]

    public init(autoDiscover: Bool = true, added: [String] = [], disabled: [String] = []) {
        self.autoDiscover = autoDiscover
        self.added = added
        self.disabled = disabled
    }

    public func isEnabled(_ path: String) -> Bool {
        !disabled.contains { $0.lowercased() == path.lowercased() }
    }

    /// Discovered folders (when on) and added folders, with on/off state.
    public func folders(discovered: [DiscoveredFolder]) -> [DiscoveredFolder] {
        var result = autoDiscover ? discovered : []
        for path in added {
            let canonical = FileUtils.canonical(path)
            if let index = result.firstIndex(where: { $0.path.lowercased() == canonical.lowercased() }) {
                if !result[index].sources.contains(.manual) { result[index].sources.insert(.manual, at: 0) }
            } else {
                let kind: FolderKind = canonical.hasSuffix("/worktrees") && canonical.contains("/.") ? .agentWorktrees : .code
                result.append(DiscoveredFolder(path: canonical, kind: kind, sources: [.manual], projectCount: 0))
            }
        }
        return result
    }

    public func scanSettings(discovered: [DiscoveredFolder], base: ScanSettings = ScanSettings()) -> ScanSettings {
        let active = folders(discovered: discovered).filter { isEnabled($0.path) }
        var settings = base
        settings.codeFolders = active.filter { $0.kind == .code }.map(\.path)
        settings.worktreeFolders = active.filter { $0.kind == .agentWorktrees }.map(\.path)
        return settings
    }
}
