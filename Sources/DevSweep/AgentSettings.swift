import DevSweepCore
import SwiftUI

/// Connects coding agents, so they check disk space before heavy commands.
struct AgentSettings: View {
    @AppStorage(Prefs.agentTargetGB) private var targetGB = 20
    @AppStorage(Prefs.agentMinimumGB) private var minimumGB = 5
    @State private var state: ClaudeConnection.State?
    @State private var isWorking = false
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Claude Code")
                        Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if isWorking || state == nil { ProgressView().controlSize(.small) }
                    switch state {
                    case .connected: Button("Disconnect") { change { $0.disconnect() } }.disabled(isWorking)
                    case .notConnected, .disabled: Button("Connect") { change { $0.connect() } }.disabled(isWorking)
                    case .unknown: Button("Try Again") { Task { await load() } }.disabled(isWorking)
                    case .notInstalled, nil: EmptyView()
                    }
                }
                if let error { Text(error).font(.caption).foregroundStyle(.red) }
            } header: {
                Text("Coding agents")
            } footer: {
                footer("""
                    Connecting adds a DevSweep plugin to Claude Code. It tells new sessions when space is low, and checks \
                    before builds, new worktrees, simulators and installs. Agents can't approve anything or see your files \
                    through it. Disconnect removes only this plugin.
                    """)
            }
            Section {
                Stepper("Clean approved items below \(targetGB) GB", value: $targetGB, in: 5...500, step: 5)
                Stepper("Stop heavy commands below \(minimumGB) GB", value: $minimumGB, in: 1...50)
            } header: {
                Text("Before a heavy command")
            } footer: {
                footer("DevSweep cleans only the kinds listed under Safety → Approval. With “Always ask me”, it cleans nothing.")
            }
        }
        .formStyle(.grouped)
        .frame(height: 340)
        .task { await load() }
    }

    private var subtitle: String {
        switch state {
        case nil: "Checking…"
        case .notInstalled: "Not found on this Mac"
        case .notConnected: "Not connected"
        case .disabled: "Turned off in Claude Code"
        case .connected: "Connected. Applies to new sessions."
        case let .unknown(message): message
        }
    }

    private func footer(_ text: String) -> some View {
        Text(text).font(.caption).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func load() async {
        let connection = CommandLineTool.connection
        state = await Task.detached { connection.state() }.value
    }

    private func change(_ action: @escaping @Sendable (ClaudeConnection) -> String?) {
        isWorking = true
        let connection = CommandLineTool.connection
        Task {
            error = await Task.detached { action(connection) }.value
            await load()
            isWorking = false
        }
    }
}
