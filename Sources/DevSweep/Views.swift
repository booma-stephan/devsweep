import AppKit
import DevSweepCore
import ServiceManagement
import SwiftUI
import UserNotifications

struct DevSweepApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel.shared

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
            Image(nsImage: model.isLow ? MenuBarIcon.low : MenuBarIcon.normal)
            Text(ByteFormat.string(model.freeBytes))
        }
    }
}

struct MenuView: View {
    @Bindable var model: AppModel
    @Environment(\.openSettings) private var openSettings
    @AppStorage(Prefs.foldersReviewed) private var foldersReviewed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if !foldersReviewed {
                FirstRunBanner(reviewed: $foldersReviewed) {
                    NSApp.activate(ignoringOtherApps: true)
                    openSettings()
                }
            }
            diskBar
            scanRow
            if let note = model.cleanupNote {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            content
            Divider()
            footer
        }
        .padding(16)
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
            Text("\(ByteFormat.string(model.freeBytes)) available of \(ByteFormat.string(model.totalBytes))")
                .font(.subheadline)
                .foregroundStyle(model.isLow ? Color.orange : Color.secondary)
                .help("The same number Finder shows.")
            if model.freeBytes - model.freeNowBytes >= 100_000_000 {
                Text("\(ByteFormat.string(model.freeNowBytes)) free right now; macOS frees the rest when it's needed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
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
            }
            // As tall as the list, up to a limit, so a short list leaves no empty space.
            .frame(maxHeight: 420)
            .fixedSize(horizontal: false, vertical: true)
            .scrollBounceBehavior(.basedOnSize)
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
                // The marker goes after the title, so every title starts at the same place.
                HStack(spacing: 6) {
                    Text(item.title).lineLimit(1).truncationMode(.middle)
                    if item.verdict == .review {
                        Circle().fill(.orange).frame(width: 6, height: 6).help("Check before cleaning")
                    }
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
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        TabView {
            general.tabItem { Label("General", systemImage: "gearshape") }
            folders.tabItem { Label("Folders", systemImage: "folder") }
        }
        .frame(width: 560)
        .translucentWindow()
    }

    private var general: some View {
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
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: 380)
    }

    private var folders: some View {
        Form { FoldersSection() }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(height: 520)
    }
}

extension View {
    /// Translucent, like the menu bar panel, where macOS supports it.
    @ViewBuilder
    func translucentWindow() -> some View {
        if #available(macOS 15, *) {
            containerBackground(.thinMaterial, for: .window)
        } else {
            self
        }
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

struct FirstRunBanner: View {
    @Binding var reviewed: Bool
    let openSettings: () -> Void
    @State private var count: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(count.map { "DevSweep found \($0) folder\($0 == 1 ? "" : "s") with code on this Mac." } ?? "Finding your code folders…")
                .font(.callout.weight(.semibold))
            Text("It looked at the projects your editors and coding agents have opened. Check the list, or add folders it missed.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Review folders…") {
                    reviewed = true
                    openSettings()
                }
                Button("Looks good") { reviewed = true }
                    .buttonStyle(.borderless)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .task {
            let found = await Task.detached(priority: .userInitiated) {
                Prefs.folderChoice.folders(discovered: FolderDiscovery().discover()).count
            }.value
            count = found
        }
    }
}

/// The folder list in Settings: discovered and added folders, each with a checkbox.
struct FoldersSection: View {
    @State private var choice = Prefs.folderChoice
    @State private var discovered: [DiscoveredFolder] = []
    @State private var isLoading = true

    var body: some View {
        Section {
            Toggle("Find folders automatically", isOn: Binding(
                get: { choice.autoDiscover },
                set: { choice.autoDiscover = $0; save() }
            ))
            if isLoading {
                HStack { ProgressView().controlSize(.small); Text("Looking for your code…").foregroundStyle(.secondary) }
            } else {
                let folders = choice.folders(discovered: discovered)
                if folders.isEmpty {
                    Text("No folders yet. Add the folders where you keep your code.").foregroundStyle(.secondary)
                }
                ForEach(folders) { folder in
                    FolderRow(
                        folder: folder,
                        isOn: Binding(
                            get: { choice.isEnabled(folder.path) },
                            set: { on in
                                choice.disabled.removeAll { $0.lowercased() == folder.path.lowercased() }
                                if !on { choice.disabled.append(folder.path) }
                                save()
                            }
                        ),
                        onRemove: folder.sources.contains(.manual) ? {
                            choice.added.removeAll { FileUtils.canonical($0).lowercased() == folder.path.lowercased() }
                            save()
                        } : nil
                    )
                }
            }
            HStack {
                Button("Add Folder…", action: addFolders)
                Spacer()
                Button("Find Again") { Task { await load() } }
                    .disabled(isLoading)
            }
        } header: {
            Text("Folders to scan")
        } footer: {
            Text("""
                DevSweep reads only folder paths from Claude Code, VS Code, Cursor and Codex, to decide what to scan.                 Nothing leaves your Mac. Worktrees are found through git, wherever they are.
                """)
            .font(.caption)
        }
        .task { await load() }
    }

    private func load() async {
        isLoading = true
        discovered = await Task.detached(priority: .userInitiated) { FolderDiscovery().discover() }.value
        isLoading = false
    }

    private func save() {
        Prefs.folderChoice = choice
    }

    private func addFolders() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Choose folders that contain your code or your agents' worktrees."
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            let path = FileUtils.canonical(url.path)
            if !choice.added.contains(where: { $0.lowercased() == path.lowercased() }) { choice.added.append(path) }
            choice.disabled.removeAll { $0.lowercased() == path.lowercased() }
        }
        save()
    }
}

struct FolderRow: View {
    let folder: DiscoveredFolder
    @Binding var isOn: Bool
    let onRemove: (() -> Void)?

    var body: some View {
        HStack(alignment: .top) {
            Toggle(isOn: $isOn) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(FileUtils.abbreviate(folder.path))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.checkbox)
            Spacer()
            if let onRemove {
                Button(role: .destructive, action: onRemove) { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless)
                    .help("Remove this folder")
            }
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        if folder.kind == .agentWorktrees { parts.append("Agent worktrees") }
        if folder.projectCount > 0 { parts.append("\(folder.projectCount) project\(folder.projectCount == 1 ? "" : "s")") }
        parts.append(folder.sources.map(\.rawValue).joined(separator: ", "))
        return parts.joined(separator: " · ")
    }
}

/// Opens DevSweep in a normal window when it's launched again (from Finder,
/// Spotlight or the Dock) and on first launch. The menu bar icon can be hidden,
/// for example behind the notch on a full menu bar, so this is always a way in.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !UserDefaults.standard.bool(forKey: Prefs.foldersReviewed) {
            showWindow()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    /// Closing the window keeps DevSweep running in the menu bar.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func showWindow() {
        if window == nil {
            let root = VStack(spacing: 0) {
                MenuView(model: AppModel.shared)
                Text("""
                    Can't see DevSweep in the menu bar? On a full menu bar macOS hides icons behind the notch. \
                    Open DevSweep again any time to get this window. Closing it keeps DevSweep running; quit with ⌘Q.
                    """)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding([.horizontal, .bottom], 14)
                    .frame(width: 460, alignment: .leading)
            }
            let window = NSWindow(contentViewController: NSHostingController(rootView: root))
            window.title = "DevSweep"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            self.window = window
        }
        // While the window is open, DevSweep is a normal app: Dock icon and an
        // app menu with Quit. Without it there's no obvious way to close it.
        NSApp.setActivationPolicy(.regular)
        AppModel.shared.refreshDiskSpace()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        addCloseCommand()
    }

    /// SwiftUI's Window menu has no Close item for this window, so add one with ⌘W.
    private func addCloseCommand() {
        guard let windowMenu = NSApp.mainMenu?.items.first(where: { $0.title == "Window" })?.submenu,
              !windowMenu.items.contains(where: { $0.keyEquivalent == "w" }) else { return }
        let close = NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.insertItem(close, at: 0)
    }

    func windowWillClose(_ notification: Notification) {
        // Back to a menu bar–only app once the window is closed.
        NSApp.setActivationPolicy(.accessory)
    }
}
