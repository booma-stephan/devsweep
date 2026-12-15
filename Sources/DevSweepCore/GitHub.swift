import Foundation

public struct PRInfo: Sendable, Equatable, Decodable {
    public let number: Int
    /// OPEN, MERGED or CLOSED.
    public let state: String
    public let headRefName: String
    public let headRefOid: String
    public let url: String

    public init(number: Int, state: String, headRefName: String, headRefOid: String, url: String) {
        self.number = number
        self.state = state
        self.headRefName = headRefName
        self.headRefOid = headRefOid
        self.url = url
    }

    public var isOpen: Bool { state == "OPEN" }
    public var isMerged: Bool { state == "MERGED" }
}

/// Looks up pull requests with the GitHub CLI, one `gh pr list` per repository.
public final class GitHubPRCache: @unchecked Sendable {
    private var cache: [String: [String: [PRInfo]]?] = [:]
    private let lock = NSLock()
    public let isAvailable: Bool

    public init() {
        isAvailable = Shell.which("gh") != nil && Shell.run("gh", ["auth", "status"], timeout: 20).ok
    }

    /// The PRs whose head branch is `branch`, `[]` if there are none,
    /// or nil if GitHub couldn't be asked (no gh, not a GitHub repo, offline).
    public func lookup(repo: String, branch: String) -> [PRInfo]? {
        guard isAvailable else { return nil }
        lock.lock()
        defer { lock.unlock() }

        let table: [String: [PRInfo]]?
        if let cached = cache[repo] {
            table = cached
        } else {
            table = Self.fetch(repo: repo)
            cache.updateValue(table, forKey: repo)
        }
        guard let table else { return nil }
        return table[branch] ?? []
    }

    private static func fetch(repo: String) -> [String: [PRInfo]]? {
        let result = Shell.run(
            "gh",
            ["pr", "list", "--state", "all", "--limit", "1000",
             "--json", "number,state,headRefName,headRefOid,url"],
            cwd: repo,
            timeout: 60
        )
        guard result.ok, let prs = try? JSONDecoder().decode([PRInfo].self, from: Data(result.stdout.utf8)) else {
            return nil
        }
        return Dictionary(grouping: prs, by: \.headRefName)
    }

    /// The PR that matters for a branch: an open one if there is one, otherwise the newest.
    public static func relevant(_ prs: [PRInfo]) -> PRInfo? {
        prs.first(where: \.isOpen) ?? prs.max(by: { $0.number < $1.number })
    }
}
