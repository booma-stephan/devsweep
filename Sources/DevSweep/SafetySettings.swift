import AppKit
import DevSweepCore
import SwiftUI

/// What DevSweep may delete without asking, and which folders it must leave alone.
struct SafetySettings: View {
    @AppStorage(Prefs.approvalMode) private var mode = ApprovalMode.ask.rawValue
    @State private var approved = Prefs.approvedRules
    @State private var protection = Prefs.protection

    var body: some View {
        Form {
            Section {
                Picker("Before deleting", selection: $mode) {
                    Text("Always ask me").tag(ApprovalMode.ask.rawValue)
                    Text("Ask the first time, then clean automatically").tag(ApprovalMode.afterFirst.rawValue)
                }
                .pickerStyle(.radioGroup)
                if mode == ApprovalMode.afterFirst.rawValue {
                    if approved.isEmpty {
                        Text("Nothing approved yet. DevSweep asks when you clean something for the first time.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(approved) { rule in
                        removableRow(rule.label, help: "Ask again for this kind") {
                            approved.removeAll { $0.key == rule.key }
                            Prefs.approvedRules = approved
                        }
                    }
                }
            } header: {
                Text("Approval")
            } footer: {
                Text("""
                    Automatic cleaning runs after a scheduled scan and only takes items that pass every check. \
                    Simulators, runtimes, archives and anything marked for review always need your click.
                    """)
                    .font(.caption)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section {
                ForEach(Protection.personalFolders, id: \.self) { folder in
                    Toggle(folder == "~/Library/Mobile Documents" ? "iCloud Drive" : folder, isOn: Binding(
                        get: { !protection.isAllowed(folder) },
                        set: { on in
                            protection.allowed.removeAll { $0.lowercased() == folder.lowercased() }
                            if !on { protection.allowed.append(folder) }
                            Prefs.protection = protection
                        }
                    ))
                }
                ForEach(protection.added, id: \.self) { folder in
                    removableRow(FileUtils.abbreviate(folder), help: "Stop protecting this folder") {
                        protection.added.removeAll { $0 == folder }
                        Prefs.protection = protection
                    }
                }
                Button("Protect Folder…", action: addFolders)
            } header: {
                Text("Protected folders")
            } footer: {
                Text("""
                    DevSweep never deletes a protected folder or anything in it. System folders, passwords and keys, \
                    mail, app data and agent session logs are always protected.
                    """)
                    .font(.caption)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section("History") {
                Button("Show Cleaning History") {
                    let file = URL(fileURLWithPath: FileUtils.expand(CleanupHistory.defaultPath))
                    NSWorkspace.shared.activateFileViewerSelecting([file])
                }
                .disabled(!FileUtils.exists(FileUtils.expand(CleanupHistory.defaultPath)))
            }
        }
        .formStyle(.grouped)
        .frame(height: 560)
        .onAppear {
            approved = Prefs.approvedRules
            protection = Prefs.protection
        }
    }

    private func removableRow(_ title: String, help: String, onRemove: @escaping () -> Void) -> some View {
        HStack {
            Text(title).lineLimit(1).truncationMode(.middle)
            Spacer()
            Button(role: .destructive, action: onRemove) { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless)
                .help(help)
                .accessibilityLabel(help)
        }
    }

    private func addFolders() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Protect"
        panel.message = "Choose folders DevSweep must never delete from."
        guard panel.runModal() == .OK else { return }
        for path in panel.urls.map({ FileUtils.canonical($0.path) }) where !protection.added.contains(path) {
            protection.added.append(path)
        }
        Prefs.protection = protection
    }
}
