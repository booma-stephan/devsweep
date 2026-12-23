import Foundation

public enum ItemCategory: String, CaseIterable, Sendable, Identifiable {
    case worktrees = "Agent worktrees"
    case buildCaches = "Build caches"
    case xcode = "Simulators and Xcode"
    case packageCaches = "Package caches"
    case system = "System"

    public var id: String { rawValue }

    public var symbol: String {
        switch self {
        case .worktrees: "arrow.triangle.branch"
        case .buildCaches: "hammer"
        case .xcode: "iphone"
        case .packageCaches: "shippingbox"
        case .system: "gearshape"
        }
    }
}

/// How sure DevSweep is that an item can go.
public enum Verdict: Int, Sendable, Comparable {
    /// Every check passed. Selected by default.
    case safe = 0
    /// Probably fine, but a person should look. Shown, not selected.
    case review = 1
    /// Something says it's in use or holds work. Never cleaned.
    case keep = 2

    public static func < (lhs: Verdict, rhs: Verdict) -> Bool { lhs.rawValue < rhs.rawValue }
}

public enum CleanupAction: Sendable, Equatable {
    /// `git -C repo worktree remove path` (never --force).
    case removeWorktree(repo: String, path: String)
    /// Delete a file or folder. Only allowed under known cache locations.
    case deletePath(String)
    /// Run a tool's own cleanup command.
    case command(String, [String])
    /// Advice only, nothing to run.
    case none
}

public struct Candidate: Identifiable, Sendable {
    public let id: String
    public let category: ItemCategory
    public var title: String
    public var detail: String
    public var path: String?
    public var sizeBytes: Int64?
    public var verdict: Verdict
    public var reason: String
    public var action: CleanupAction
    /// Measure `path` with du after the scan.
    public var measureSize: Bool
    /// Hide the item if it turns out smaller than this.
    public var minSizeToShow: Int64
    /// The main repository a build folder belongs to.
    public var project: String?

    public init(
        id: String,
        category: ItemCategory,
        title: String,
        detail: String = "",
        path: String? = nil,
        sizeBytes: Int64? = nil,
        verdict: Verdict,
        reason: String,
        action: CleanupAction,
        measureSize: Bool = true,
        minSizeToShow: Int64 = 0,
        project: String? = nil
    ) {
        self.id = id
        self.category = category
        self.title = title
        self.detail = detail
        self.path = path
        self.sizeBytes = sizeBytes
        self.verdict = verdict
        self.reason = reason
        self.action = action
        self.measureSize = measureSize
        self.minSizeToShow = minSizeToShow
        self.project = project
    }

    /// Removes a worktree or deletes a folder, rather than running a command.
    public var deletesFolder: Bool {
        switch action {
        case .removeWorktree, .deletePath: true
        case .command, .none: false
        }
    }

    /// Whether cleaning it is only right when no process is using its folder.
    public var dependsOnInUseCheck: Bool {
        if case .command = action { return path != nil }
        return deletesFolder
    }

    /// Can be selected and cleaned.
    public var isActionable: Bool { action != .none && verdict != .keep }
}

public struct ScanSettings: Sendable, Equatable {
    public static let defaultCodeFolders = [
        "~/Code", "~/code", "~/Developer", "~/Projects", "~/src", "~/dev", "~/repos", "~/GitHub",
    ]
    public static let defaultWorktreeFolders = ["~/.codex/worktrees", "~/.cursor/worktrees"]

    /// Where git repos and .next/.turbo caches live.
    public var codeFolders: [String]
    /// Where agent tools keep their worktrees outside the repo.
    public var worktreeFolders: [String]
    /// Worktrees changed more recently than this are kept.
    public var minIdleDays: Double
    /// Folders in /tmp changed more recently than this are kept.
    public var tmpMinIdleDays: Double
    /// Temp folders and build caches smaller than this aren't listed.
    public var minItemSizeBytes: Int64
    /// Folders that must not be deleted.
    public var protection: Protection

    public init(
        codeFolders: [String] = ScanSettings.defaultCodeFolders,
        worktreeFolders: [String] = ScanSettings.defaultWorktreeFolders,
        minIdleDays: Double = 3,
        tmpMinIdleDays: Double = 2,
        minItemSizeBytes: Int64 = 100_000_000,
        protection: Protection = Protection()
    ) {
        self.codeFolders = codeFolders
        self.worktreeFolders = worktreeFolders
        self.minIdleDays = minIdleDays
        self.tmpMinIdleDays = tmpMinIdleDays
        self.minItemSizeBytes = minItemSizeBytes
        self.protection = protection
    }

    /// Session logs written to this recently are searched for worktrees they use.
    public var sessionDays: Double { max(3, minIdleDays) }

    /// Existing folders, expanded and de-duplicated by their real path
    /// (`~/Code` and `~/code` are the same folder on a case-insensitive disk).
    public static func existingFolders(_ folders: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for folder in folders {
            let expanded = FileUtils.expand(folder)
            guard FileUtils.isDirectory(expanded) else { continue }
            let key = FileUtils.canonical(expanded).lowercased()
            if seen.insert(key).inserted { result.append(FileUtils.canonical(expanded)) }
        }
        return result
    }
}

public enum ByteFormat {
    public static func string(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

public enum Age {
    /// "2 hours ago", "5 days ago".
    public static func describe(days: Double) -> String {
        if days < 1.0 / 24 { return "less than an hour ago" }
        if days < 1 {
            let hours = Int(days * 24)
            return hours == 1 ? "1 hour ago" : "\(hours) hours ago"
        }
        let whole = Int(days)
        return whole == 1 ? "1 day ago" : "\(whole) days ago"
    }
}
