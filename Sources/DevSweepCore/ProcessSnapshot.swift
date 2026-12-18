import Foundation

/// Which folders running processes are using right now: every process's
/// working directory (from `lsof`), plus Xcode build folders and Postgres data
/// folders named on a running command line (from `ps`).
public struct ProcessSnapshot: Sendable {
    public struct Entry: Sendable, Equatable {
        public let pid: Int32
        public let command: String
        public let path: String

        public init(pid: Int32, command: String, path: String) {
            self.pid = pid
            self.command = command
            self.path = path
        }
    }

    public let entries: [Entry]
    /// False when `lsof` or `ps` failed or timed out. Then a folder that looks unused
    /// may be in use, so nothing should be deleted on the strength of this snapshot.
    public let isComplete: Bool

    public init(entries: [Entry], isComplete: Bool = true) {
        self.entries = entries
        self.isComplete = isComplete
    }

    public static func capture() -> ProcessSnapshot {
        let me = ProcessInfo.processInfo.processIdentifier
        let lsof = Shell.run("lsof", ["-nP", "-w", "-d", "cwd", "-F", "pcn"], timeout: 60)
        let ps = Shell.run("ps", ["-axww", "-o", "pid=,args="], timeout: 30)
        let cwds = parseLsof(lsof.stdout)
        // lsof can exit 1 over processes it isn't allowed to see, so judge it by its output:
        // a running Mac always has processes with a working directory.
        let complete = !lsof.timedOut && !cwds.isEmpty && ps.ok
        let raw = cwds + parsePs(ps.stdout)
        let entries = raw
            .filter { $0.pid != me && $0.path.hasPrefix("/") && $0.path != "/" }
            .map { Entry(pid: $0.pid, command: $0.command, path: FileUtils.canonical($0.path)) }
        return ProcessSnapshot(entries: entries, isComplete: complete)
    }

    /// Parses `lsof -F pcn` output: `p<pid>`, `c<command>`, `n<path>` lines.
    public static func parseLsof(_ text: String) -> [Entry] {
        var result: [Entry] = []
        var pid: Int32 = 0
        var command = ""
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let field = line.first else { continue }
            let value = String(line.dropFirst())
            switch field {
            case "p":
                pid = Int32(value) ?? 0
                command = ""
            case "c":
                command = value
            case "n":
                result.append(Entry(pid: pid, command: command, path: value))
            default:
                break
            }
        }
        return result
    }

    /// Finds `xcodebuild -derivedDataPath <dir>` and `postgres -D <dir>` in `ps` output.
    public static func parsePs(_ text: String) -> [Entry] {
        var result: [Entry] = []
        for line in text.split(separator: "\n") {
            let tokens = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard tokens.count >= 2, let pid = Int32(tokens[0]) else { continue }
            let args = Array(tokens.dropFirst())
            let executable = (args[0] as NSString).lastPathComponent
            let flag: String?
            switch executable {
            case "xcodebuild": flag = "-derivedDataPath"
            case "postgres", "postmaster": flag = "-D"
            default: flag = nil
            }
            guard let flag, let index = args.firstIndex(of: flag), index + 1 < args.count else { continue }
            result.append(Entry(pid: pid, command: executable, path: args[index + 1]))
        }
        return result
    }

    /// "zsh (pid 123)" if a process is using `path` or anything inside it.
    public func user(of path: String) -> String? {
        let target = FileUtils.canonical(path)
        guard let entry = entries.first(where: { FileUtils.isSameOrUnder($0.path, target) }) else {
            return nil
        }
        let name = entry.command.isEmpty ? "a process" : entry.command
        return "\(name) (pid \(entry.pid))"
    }

    public func isRunning(_ command: String) -> Bool {
        entries.contains { $0.command == command }
    }
}
