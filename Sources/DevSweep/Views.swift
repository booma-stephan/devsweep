import AppKit
import DevSweepCore
import ServiceManagement
import SwiftUI
import UserNotifications

struct DevSweepApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuView(model: model)
        } label: {
            MenuLabel(model: model)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
        }
    }
}

struct MenuLabel: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: model.isLow ? "externaldrive.badge.exclamationmark" : "internaldrive")
            Text(ByteFormat.string(model.freeBytes))
        }
    }
}

struct MenuView: View {
    @Bindable var model: AppModel
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            diskBar
            scanRow
            Divider()
            content
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 460)
        .onAppear { model.refreshDiskSpace() }
    }

    private var header: some View {
        HStack {
            Text("DevSweep").font(.headline)
            Spacer()
            Button {
                NSApp.activate(ignoringOtherApps: true)
                openSettings()
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .help("Settings")
        }
    }

    private var diskBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            ProgressView(
                value: Double(max(0, model.totalBytes - model.freeBytes)),
                total: Double(max(model.totalBytes, 1))
            )
            .tint(model.isLow ? .orange : .accentColor)
            Text("\(ByteFormat.string(model.freeBytes)) free of \(ByteFormat.string(model.totalBytes))")
                .font(.subheadline)
                .foregroundStyle(model.isLow ? Color.orange : Color.secondary)
        }
    }

    private var scanRow: some View {
        HStack(spacing: 8) {
            Button(model.isScanning ? "Scanning…" : "Scan now") {
                Task { await model.scan() }
            }
            .disabled(model.isBusy)
            if model.isBusy {
                ProgressView().controlSize(.small)
            }
            Text(statusText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private var statusText: String {
        if !model.status.isEmpty { return model.status }
        if let last = model.lastScan {
            return "Last scan " + last.formatted(.relative(presentation: .named))
        }
        return "Not scanned yet."
    }

    @ViewBuilder
    private var content: some View {
        if model.candidates.isEmpty {
            Text(model.lastScan == nil ? "Run a scan to see what can be cleaned." : "Nothing to clean right now.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 60)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(ItemCategory.allCases) { category in
                        let items = model.candidates.filter { $0.category == category }
                        if !items.isEmpty {
                            CategorySection(category: category, items: items, selection: $model.selection)
                        }
                    }
                }
                .padding(.trailing, 6)
            }
            .frame(height: 420)
        }
        if !model.githubAvailable && !model.candidates.isEmpty {
            Text("The GitHub CLI (gh) isn't signed in, so PR status is unknown. Worktrees are judged by pushed commits only.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if !model.failures.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(model.failures) { failure in
                    Text("\(failure.title): \(failure.message)")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            Button("Quit") { NSApp.terminate(nil) }
                .buttonStyle(.borderless)
            Spacer()
            if model.selectedBytes > 0 {
                Text(ByteFormat.string(model.selectedBytes))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Button("Clean selected") {
                Task { await model.cleanSelected() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.selection.isEmpty || model.isBusy)
        }
    }
}

struct CategorySection: View {
    let category: ItemCategory
    let items: [Candidate]
    @Binding var selection: Set<String>
    @State private var showKept = false

    var body: some View {
        let active = items.filter { $0.verdict != .keep }
        let kept = items.filter { $0.verdict == .keep }
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(category.rawValue, systemImage: category.symbol)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                let total = active.filter(\.isActionable).compactMap(\.sizeBytes).reduce(0, +)
                if total > 0 {
                    Text(ByteFormat.string(total)).font(.caption).foregroundStyle(.secondary)
                }
            }
            ForEach(active) { item in
                CandidateRow(item: item, selection: $selection)
            }
            if !kept.isEmpty {
                DisclosureGroup(isExpanded: $showKept) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(kept) { item in
                            CandidateRow(item: item, selection: $selection)
                        }
                    }
                    .padding(.top, 4)
                } label: {
                    Text("Kept (\(kept.count))").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct CandidateRow: View {
    let item: Candidate
    @Binding var selection: Set<String>

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if item.isActionable {
                Toggle("", isOn: Binding(
                    get: { selection.contains(item.id) },
                    set: { isOn in
                        if isOn { selection.insert(item.id) } else { selection.remove(item.id) }
                    }
                ))
                .toggleStyle(.checkbox)
                .labelsHidden()
            } else {
                Image(systemName: item.verdict == .keep ? "lock" : "info.circle")
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if item.verdict == .review {
                        Circle().fill(.orange).frame(width: 6, height: 6).help("Check before cleaning")
                    }
                    Text(item.title).lineLimit(1).truncationMode(.middle)
                }
                Text(item.reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !item.detail.isEmpty {
                    Text(item.detail)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 8)
            Text(item.sizeBytes.map(ByteFormat.string) ?? "—")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .contextMenu {
            if let path = item.path {
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }
                Button("Copy Path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(path, forType: .string)
                }
            }
        }
    }
}

struct SettingsView: View {
    @AppStorage(Prefs.lowSpaceGB) private var lowSpaceGB = 30
    @AppStorage(Prefs.scanIntervalHours) private var scanIntervalHours = 24
    @AppStorage(Prefs.autoClean) private var autoClean = false
    @AppStorage(Prefs.thinAfterClean) private var thinAfterClean = false
    @AppStorage(Prefs.minIdleDays) private var minIdleDays = 3
    @AppStorage(Prefs.codeFolders) private var codeFolders = ScanSettings.defaultCodeFolders.joined(separator: "\n")
    @AppStorage(Prefs.worktreeFolders) private var worktreeFolders = ScanSettings.defaultWorktreeFolders.joined(separator: "\n")
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        Form {
            Section("Background") {
                Toggle("Open at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enabled in
                        do {
                            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                        } catch {
                            launchAtLogin = SMAppService.mainApp.status == .enabled
                        }
                    }
                Picker("Scan automatically", selection: $scanIntervalHours) {
                    Text("Every 6 hours").tag(6)
                    Text("Daily").tag(24)
                    Text("Weekly").tag(168)
                    Text("Never").tag(0)
                }
                Stepper("Warn when free space drops below \(lowSpaceGB) GB", value: $lowSpaceGB, in: 5...500, step: 5)
                Toggle("Clean safe items automatically after a scheduled scan", isOn: $autoClean)
                Toggle("Release Time Machine local snapshots after every clean", isOn: $thinAfterClean)
                    .help("Makes freed space show up right away, but the snapshots are then gone as a way to undo.")
            }
            Section("Worktrees") {
                Stepper("Keep anything changed in the last \(minIdleDays) days", value: $minIdleDays, in: 0...60)
            }
            Section {
                TextEditor(text: $codeFolders)
                    .font(.body.monospaced())
                    .frame(height: 90)
            } header: {
                Text("Code folders")
            } footer: {
                Text("One per line. DevSweep looks here for git repositories and .next/.turbo caches.")
                    .font(.caption)
            }
            Section {
                TextEditor(text: $worktreeFolders)
                    .font(.body.monospaced())
                    .frame(height: 60)
            } header: {
                Text("Agent worktree folders")
            } footer: {
                Text("Where coding agents keep worktrees outside the repository. Claude Code's .claude/worktrees are found through the repositories.")
                    .font(.caption)
            }
        }
        .formStyle(.grouped)
        .frame(width: 500, height: 620)
    }
}

enum Notifier {
    /// Notifications need a real app bundle; `swift run` has none.
    static var canNotify: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    static func requestPermission() {
        guard canNotify else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(title: String, body: String) {
        guard canNotify else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        )
    }
}
