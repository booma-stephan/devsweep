import Foundation

public struct ShellResult: Sendable {
    public let status: Int32
    public let stdout: String
    public let stderr: String
    /// The command ran past its time limit and was stopped.
    public var timedOut = false

    public var ok: Bool { status == 0 && !timedOut }
    public var trimmed: String { stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Runs command-line tools. GUI apps start with a minimal PATH, so tools are
/// looked up in the usual Homebrew and system locations.
public enum Shell {
    public static let searchPath: [String] = {
        let home = NSHomeDirectory()
        return [
            "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.cargo/bin",
            "/usr/bin", "/bin", "/usr/sbin", "/sbin",
        ]
    }()

    /// Settings put in front of every git command. Running git inside a repository reads
    /// its `.git/config`, which can name programs to run, such as `core.fsmonitor` on
    /// `git status`. A downloaded or unpacked repository could use that to run code.
    /// Filters can't be switched off this way, so `GitSafety.commandsInRepoConfig`
    /// checks for them before DevSweep looks inside a repository.
    static let gitSafetyArgs = ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "--no-optional-locks"]

    /// Seconds a command gets to stop after its time limit before it's killed.
    static let killGrace: TimeInterval = 5

    public static func which(_ name: String) -> String? {
        let fm = FileManager.default
        if name.hasPrefix("/") { return fm.isExecutableFile(atPath: name) ? name : nil }
        for dir in searchPath {
            let candidate = dir + "/" + name
            if fm.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    @discardableResult
    public static func run(
        _ executable: String,
        _ args: [String],
        cwd: String? = nil,
        timeout: TimeInterval = 120
    ) -> ShellResult {
        guard let path = which(executable) else {
            return ShellResult(status: 127, stdout: "", stderr: "\(executable): command not found")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        let isGit = (path as NSString).lastPathComponent == "git"
        process.arguments = isGit ? gitSafetyArgs + args : args
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }

        // Inherited GIT_* variables (GIT_DIR, GIT_CONFIG_PARAMETERS, GIT_SSH_COMMAND, …) could
        // point git at another repository or add settings, so none are passed on.
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        env["PATH"] = searchPath.joined(separator: ":")
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GH_PROMPT_DISABLED"] = "1"
        env["NO_COLOR"] = "1"
        process.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return ShellResult(status: 126, stdout: "", stderr: error.localizedDescription)
        }

        // Drain both pipes while the process runs so a full pipe can't block it.
        let output = OutputBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            output.set(out: outPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            output.set(err: errPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }

        // Ask the process to stop at the time limit, and kill it if it ignores that,
        // so a stuck tool can't hang a scan.
        let timedOut = Flag()
        let pid = process.processIdentifier
        let killer = DispatchWorkItem {
            guard process.isRunning else { return }
            timedOut.set()
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + killGrace) {
                if process.isRunning { kill(pid, SIGKILL) }
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        process.waitUntilExit()
        killer.cancel()
        // A child that outlives the process can hold the pipes open; don't wait forever.
        _ = group.wait(timeout: .now() + 5)

        let (outData, errData) = output.get()
        return ShellResult(
            status: process.terminationStatus,
            stdout: String(decoding: outData, as: UTF8.self),
            stderr: String(decoding: errData, as: UTF8.self),
            timedOut: timedOut.isSet
        )
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

private final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var out = Data()
    private var err = Data()

    func set(out data: Data) { lock.lock(); out = data; lock.unlock() }
    func set(err data: Data) { lock.lock(); err = data; lock.unlock() }
    func get() -> (Data, Data) { lock.lock(); defer { lock.unlock() }; return (out, err) }
}

public enum Toolchain {
    /// True when a real git is installed. `/usr/bin/git` is only a stub that opens
    /// an install dialog when the Command Line Tools are missing, so check first.
    public static let hasGit: Bool = {
        if FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/git")
            || FileManager.default.isExecutableFile(atPath: "/usr/local/bin/git") {
            return true
        }
        return hasDeveloperTools
    }()

    public static let hasDeveloperTools: Bool = Shell.run("xcode-select", ["-p"], timeout: 10).ok
}
