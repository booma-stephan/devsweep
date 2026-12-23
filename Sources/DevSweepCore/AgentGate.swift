import Foundation

/// Decides when an agent's command needs a disk space check, and what follows from it.
public enum AgentGate {
    public enum Space: Sendable, Equatable {
        case enough
        /// Below the target: clean what's approved, then let the command run.
        case low
        /// Below the minimum: a heavy command would probably fail or fill the disk.
        case critical
    }

    public static func space(free: Int64, target: Int64, minimum: Int64) -> Space {
        if free < minimum { return .critical }
        return free < target ? .low : .enough
    }

    /// Commands that can write gigabytes, wherever they stand in a command line.
    /// Text inside quotes can match too, which costs one extra check.
    public static func isHeavy(command: String) -> Bool {
        let start = #"(?:^|[;&|(\n]|\$\()\s*(?:(?:env|time|nice|sudo|xcrun|command|[A-Za-z_][A-Za-z0-9_]*=\S*)\s+)*(?:\S*/)?"#
        let heavy = [
            #"xcodebuild\b(?![^;&|\n]*\s-(?:list|version|showsdks|showBuildSettings|showdestinations)\b)"#,
            #"simctl\s+(?:create|clone|boot|install|runtime\s+add)\b"#,
            #"git\s+(?:-C\s+\S+\s+)?(?:worktree\s+add|clone)\b"#,
            #"swift\s+(?:build|test|run)\b"#,
            #"docker\s+(?:build|buildx|pull|compose\s+(?:up|build|pull))\b"#,
            #"(?:npm|pnpm|yarn|bun)\s+(?:install|i|ci|add)\b"#,
        ]
        return command.range(of: start + "(?:" + heavy.joined(separator: "|") + ")", options: .regularExpression) != nil
    }

    /// Reads a Claude Code `PreToolUse` event. False for anything it doesn't understand.
    public static func needsCheck(event: Data) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: event) as? [String: Any] else { return false }
        switch json["tool_name"] as? String {
        case "EnterWorktree": return true
        case "Bash": return ((json["tool_input"] as? [String: Any])?["command"] as? String).map(isHeavy) ?? false
        default: return false
        }
    }
}
