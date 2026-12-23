import Foundation

/// Folders DevSweep must not delete, whatever a scanner says. Checked when scanning
/// and again right before every deletion.
public struct Protection: Sendable, Equatable {
    public struct Block: Sendable, Equatable {
        public let folder: String
        /// The person can allow it in Settings.
        public let canAllow: Bool

        public var reason: String {
            "\(FileUtils.abbreviate(folder)) is protected."
                + (canAllow ? " You can change that in Settings → Safety." : "")
        }
    }

    /// Protected until the person allows them.
    public static let personalFolders = [
        "~/Desktop", "~/Documents", "~/Downloads", "~/Pictures", "~/Movies", "~/Music", "~/Library/Mobile Documents",
    ]

    /// Always protected, with everything inside.
    static let alwaysInside = [
        "/System", "/Library", "/usr", "/bin", "/sbin", "/private/etc", "/private/var/db",
        "~/.ssh", "~/.gnupg", "~/.aws", "~/.azure", "~/.kube", "~/.docker", "~/.config",
        "~/.codex/sessions", "~/.codex/archived_sessions", "~/.claude/projects",
        "~/Library/Keychains", "~/Library/Mail", "~/Library/Messages", "~/Library/CloudStorage",
        "~/Library/Application Support", "~/Library/Preferences", "~/Library/Containers", "~/Library/Group Containers",
    ]

    /// Always protected themselves. Single known items inside them can still be cleaned.
    static let alwaysItself = [
        "/", "/Users", "/Applications", "/Volumes", "/private", "/private/tmp", "/private/var",
        "~", "~/Library", "~/Library/Caches", "~/Library/Developer", "~/.codex", "~/.claude", "~/.cursor", "~/.cache",
    ]

    /// Personal folders the person allowed.
    public var allowed: [String]
    /// Folders the person added.
    public var added: [String]
    let home: String

    public init(allowed: [String] = [], added: [String] = [], home: String = NSHomeDirectory()) {
        self.allowed = allowed
        self.added = added
        self.home = home
    }

    public func isAllowed(_ folder: String) -> Bool {
        allowed.contains { $0.lowercased() == folder.lowercased() }
    }

    /// Why `path` can't be deleted, or nil if no protected folder is involved. Deleting a
    /// folder that contains a protected one is blocked too. Symlinks are followed first.
    public func block(for path: String) -> Block? {
        let target = FileUtils.canonical(path)
        func contains(_ folder: String) -> Bool { FileUtils.isSameOrUnder(folder, target) }
        func touches(_ folder: String) -> Bool { FileUtils.isSameOrUnder(target, folder) || contains(folder) }

        if target == "/" { return Block(folder: "/", canAllow: false) }
        if let folder = Self.alwaysItself.map(resolve).first(where: contains) { return Block(folder: folder, canAllow: false) }
        if let folder = Self.alwaysInside.map(resolve).first(where: touches) { return Block(folder: folder, canAllow: false) }
        if let folder = added.map(resolve).first(where: touches) { return Block(folder: folder, canAllow: true) }
        if let folder = Self.personalFolders.filter({ !isAllowed($0) }).map(resolve).first(where: touches) {
            return Block(folder: folder, canAllow: true)
        }
        return nil
    }

    /// Why an item can't be cleaned: its folder, or the path its action names.
    func block(for item: Candidate) -> Block? {
        var paths = item.path.map { [$0] } ?? []
        switch item.action {
        case let .removeWorktree(_, path), let .deletePath(path): paths.append(path)
        case .command, .none: break
        }
        return paths.lazy.compactMap { block(for: $0) }.first
    }

    /// Marks every protected item as kept.
    func apply(to candidates: inout [Candidate]) {
        for i in candidates.indices where candidates[i].isActionable {
            guard let block = block(for: candidates[i]) else { continue }
            candidates[i].verdict = .keep
            candidates[i].reason = block.reason
        }
    }

    private func resolve(_ folder: String) -> String {
        FileUtils.canonical(folder.hasPrefix("~") ? home + folder.dropFirst() : folder)
    }
}
