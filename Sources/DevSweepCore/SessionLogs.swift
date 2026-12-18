import Foundation

/// Recent Codex and Claude Code session logs, used to notice when a session in one
/// folder uses files from another worktree, such as a toolchain in its `.cache`.
/// The process check can't see that: the session's working directory is elsewhere.
///
/// Logs are only searched for worktree paths. Nothing from them is stored or sent.
public struct SessionLogs: Sendable {
    public enum Tool: Sendable { case codex, claude }

    struct Log: Sendable {
        let path: String
        let tool: Tool
        let modified: Date
    }

    public struct Mention: Equatable, Sendable {
        /// The folder the session was started in, if the log says.
        public let sessionFolder: String?
        /// When the session last wrote to its log.
        public let lastActive: Date
    }

    /// Newest first.
    let logs: [Log]

    public static let none = SessionLogs(logs: [])

    /// Finds logs written to in the last `days` days.
    public static func recent(
        days: Double,
        roots: [(Tool, String)] = defaultRoots(),
        now: Date = Date()
    ) -> SessionLogs {
        let cutoff = now.addingTimeInterval(-days * 86_400)
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        var logs: [Log] = []
        for (tool, root) in roots {
            guard let files = FileManager.default.enumerator(
                at: URL(fileURLWithPath: FileUtils.expand(root)), includingPropertiesForKeys: keys
            ) else { continue }
            for case let url as URL in files where url.pathExtension == "jsonl" {
                guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                      let modified = values.contentModificationDate, modified >= cutoff else { continue }
                logs.append(Log(path: url.path, tool: tool, modified: modified))
            }
        }
        return SessionLogs(logs: logs.sorted { $0.modified > $1.modified })
    }

    public static func defaultRoots(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [(Tool, String)] {
        func folder(_ variable: String, _ standard: String) -> String {
            environment[variable].flatMap { $0.isEmpty ? nil : $0 } ?? standard
        }
        return [
            (.codex, folder("CODEX_HOME", "~/.codex") + "/sessions"),
            (.claude, folder("CLAUDE_CONFIG_DIR", "~/.claude") + "/projects"),
        ]
    }

    /// The most recent session that mentions a file inside `worktree` but doesn't belong to it.
    public func outsideMention(of worktree: String) -> Mention? {
        let target = FileUtils.canonical(worktree)
        let needle = Data(Self.needle(for: target).utf8)
        for log in logs {
            // Mapped, because logs can be large.
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: log.path), options: .alwaysMapped),
                  Self.contains(data, needle) else { continue }
            let folders = Self.sessionFolders(in: data, tool: log.tool)
            if folders.contains(where: { FileUtils.isSameOrUnder(FileUtils.canonical($0), target) }) { continue }
            return Mention(sessionFolder: folders.first, lastActive: log.modified)
        }
        return nil
    }

    /// What to search for. The home folder and `/private` are left off so that `~/x`,
    /// `$HOME/x` and `/tmp/x` match too. The trailing slash means a file inside: a plain
    /// `git worktree list` names every worktree without using any of them.
    static func needle(for path: String, home: String = FileUtils.canonical(NSHomeDirectory())) -> String {
        for prefix in [home, "/private"] where FileUtils.isStrictlyUnder(path, prefix) {
            return String(path.dropFirst(prefix.count)) + "/"
        }
        return path + "/"
    }

    /// Codex writes the session's folder on the first line; later ones belong to single
    /// commands. Claude Code writes the current folder on every line, and a session that
    /// moved into a worktree belongs to it.
    static func sessionFolders(in data: Data, tool: Tool) -> [String] {
        let key = Data("\"cwd\":\"".utf8)
        var folders: [String] = []
        var start = data.startIndex
        while let match = range(of: key, in: data, from: start) {
            guard let end = data[match.upperBound...].firstIndex(of: UInt8(ascii: "\"")) else { break }
            let folder = String(decoding: data[match.upperBound..<end], as: UTF8.self)
            if !folders.contains(folder) { folders.append(folder) }
            if tool == .codex { break }
            start = end
        }
        return folders
    }

    static func contains(_ data: Data, _ needle: Data) -> Bool {
        range(of: needle, in: data, from: data.startIndex) != nil
    }

    private static func range(of needle: Data, in data: Data, from start: Data.Index) -> Range<Data.Index>? {
        data.withUnsafeBytes { haystack -> Range<Data.Index>? in
            needle.withUnsafeBytes { pattern -> Range<Data.Index>? in
                let offset = start - data.startIndex
                guard let base = haystack.baseAddress, let wanted = pattern.baseAddress, offset < haystack.count,
                      let hit = memmem(base + offset, haystack.count - offset, wanted, pattern.count) else { return nil }
                let lower = data.startIndex + (UnsafeRawPointer(hit) - base)
                return lower..<(lower + pattern.count)
            }
        }
    }
}
