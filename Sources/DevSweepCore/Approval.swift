import Foundation

public enum ApprovalMode: String, Sendable, CaseIterable {
    /// Nothing is cleaned without a click.
    case ask
    /// After a scheduled scan, clean safe items of a kind the person approved before.
    case afterFirst
}

/// What one approval covers: a kind of item, in one project where that makes sense.
public struct ApprovalRule: Codable, Sendable, Hashable, Identifiable {
    public let key: String
    public let label: String
    public var id: String { key }

    public init(key: String, label: String) {
        self.key = key
        self.label = label
    }
}

public enum Approvals {
    /// Safe items that may be cleaned without asking. Items to review never are.
    public static func automatic(_ items: [Candidate], mode: ApprovalMode, approved: [ApprovalRule]) -> [Candidate] {
        guard mode == .afterFirst else { return [] }
        let keys = Set(approved.map(\.key))
        return items.filter { $0.verdict == .safe && $0.isActionable && $0.approvalRule.map { keys.contains($0.key) } == true }
    }

    /// The approvals that cleaning `items` by hand would give. Cleaning an item that
    /// needed review approves nothing.
    public static func rules(for items: [Candidate]) -> [ApprovalRule] {
        var seen = Set<String>()
        return items.filter { $0.verdict == .safe && $0.isActionable }
            .compactMap(\.approvalRule)
            .filter { seen.insert($0.key).inserted }
    }
}

extension Candidate {
    /// Nil for anything that must always be confirmed: only known, rebuildable kinds have a rule.
    public var approvalRule: ApprovalRule? {
        func name(_ path: String) -> String { (path as NSString).lastPathComponent }
        if case let .removeWorktree(repo, _) = action {
            return ApprovalRule(key: "worktree:" + repo.lowercased(), label: "Finished worktrees of \(name(repo))")
        }
        if id.hasPrefix(BuildOutputScanner.idPrefix) || id.hasPrefix("webcache:") {
            guard let project else { return nil }
            return ApprovalRule(key: "build:" + project.lowercased(), label: "Build output of \(name(project))")
        }
        if id.hasPrefix("deriveddata:") { return ApprovalRule(key: "deriveddata", label: "Xcode DerivedData") }
        if id.hasPrefix("tmp:") { return ApprovalRule(key: "tmp", label: "Old folders in /tmp") }
        if id.hasPrefix(XcodeScanner.previewPrefix) { return ApprovalRule(key: "previews", label: "Xcode preview simulators") }
        if id.hasPrefix("system:devicesupport:") { return ApprovalRule(key: "devicesupport", label: "Old device symbols") }
        if id.hasPrefix("pkg:playwright:") { return ApprovalRule(key: "pkg:playwright", label: "Old Playwright browsers") }
        if id.hasPrefix("pkg:") { return ApprovalRule(key: id, label: title) }
        return nil
    }
}

/// A local record of what was cleaned, one JSON object per line.
public enum CleanupHistory {
    public static let defaultPath = "~/Library/Logs/DevSweep/history.jsonl"

    struct Entry: Codable {
        let date: Date
        let title: String
        let path: String?
        let bytes: Int64?
        let trigger: String
        /// Nil if it was cleaned.
        let error: String?
    }

    public static func record(_ item: Candidate, trigger: CleanupTrigger, error: String?, date: Date = Date(), to file: String = defaultPath) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let entry = Entry(date: date, title: item.title, path: item.path, bytes: item.sizeBytes, trigger: trigger.rawValue, error: error)
        guard var line = try? encoder.encode(entry) else { return }
        line.append(0x0A)
        let path = FileUtils.expand(file)
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if let handle = FileHandle(forWritingAtPath: path) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            FileManager.default.createFile(atPath: path, contents: line, attributes: [.posixPermissions: 0o600])
        }
    }
}
