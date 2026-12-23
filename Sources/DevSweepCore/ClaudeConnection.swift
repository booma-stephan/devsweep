import Foundation

/// Adds and removes DevSweep's Claude Code plugin, through Claude Code's own commands.
public struct ClaudeConnection: Sendable {
    public enum State: Sendable, Equatable {
        case notInstalled
        case notConnected
        /// Installed in Claude Code but switched off there.
        case disabled
        case connected
        case unknown(String)
    }

    static let pluginID = "devsweep@devsweep"
    /// The folder inside the app that Claude Code installs the plugin from.
    let marketplace: String

    public init(marketplace: String) { self.marketplace = marketplace }

    public func state() -> State {
        guard Shell.which("claude") != nil else { return .notInstalled }
        let list = Shell.run("claude", ["plugin", "list", "--json"], timeout: 30)
        guard list.ok else { return .unknown(Self.message(list)) }
        return Self.parse(list.stdout)
    }

    static func parse(_ json: String) -> State {
        struct Plugin: Decodable { let id: String; let enabled: Bool? }
        guard let plugins = try? JSONDecoder().decode([Plugin].self, from: Data(json.utf8)) else {
            return .unknown("Couldn't read Claude Code's plugin list.")
        }
        let mine = plugins.filter { $0.id == pluginID }
        if mine.isEmpty { return .notConnected }
        return mine.contains { $0.enabled ?? true } ? .connected : .disabled
    }

    /// Returns an error message, or nil once the plugin is installed and enabled.
    public func connect() -> String? {
        guard Shell.which("claude") != nil else { return "Claude Code isn't installed." }
        guard FileUtils.exists(marketplace + "/.claude-plugin/marketplace.json") else {
            return "The plugin is missing from this copy of DevSweep. Build the app with scripts/build-app.sh."
        }
        let before = state()
        if before == .connected { return nil }
        if before == .disabled { return run(["plugin", "enable", Self.pluginID]) ?? verify() }
        return run(["plugin", "marketplace", "add", marketplace])
            ?? run(["plugin", "install", Self.pluginID, "--scope", "user"])
            ?? verify()
    }

    /// Removes the plugin and its marketplace. Other plugins and settings stay.
    public func disconnect() -> String? {
        switch state() {
        case .notInstalled, .notConnected: return nil
        case let .unknown(message): return message
        case .connected, .disabled: break
        }
        return run(["plugin", "uninstall", Self.pluginID]) ?? run(["plugin", "marketplace", "remove", "devsweep"])
    }

    private func verify() -> String? {
        let now = state()
        return now == .connected ? nil : "Claude Code didn't list the plugin as enabled afterwards."
    }

    private func run(_ args: [String]) -> String? {
        let result = Shell.run("claude", args, cwd: NSHomeDirectory(), timeout: 60)
        return result.ok ? nil : Self.message(result)
    }

    private static func message(_ result: ShellResult) -> String {
        if result.timedOut { return "Claude Code didn't answer in time." }
        let text = result.stderr.isEmpty ? result.stdout : result.stderr
        return text.split(separator: "\n").first.map(String.init) ?? "Claude Code reported an error."
    }
}
