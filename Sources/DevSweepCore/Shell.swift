import Foundation

public struct ShellResult: Sendable {
    public let status: Int32
    public let stdout: String
    public let stderr: String

    public var ok: Bool { status == 0 }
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
        process.arguments = args
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }

        var env = ProcessInfo.processInfo.environment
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

        let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        process.waitUntilExit()
        killer.cancel()
        // A child that outlives the process can hold the pipes open; don't wait forever.
        _ = group.wait(timeout: .now() + 5)

        let (outData, errData) = output.get()
        return ShellResult(
            status: process.terminationStatus,
            stdout: String(decoding: outData, as: UTF8.self),
            stderr: String(decoding: errData, as: UTF8.self)
        )
    }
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
