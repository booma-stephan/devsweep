import DevSweepCore
import Foundation

// Commands such as `DevSweep status`. Without one, the app starts.
if let code = CommandLineTool.run(Array(CommandLine.arguments.dropFirst())) { exit(code) }

// `DevSweep --folders` prints the folders a scan would use and where each was found.
if CommandLine.arguments.contains("--folders") {
    let choice = Prefs.folderChoice
    for folder in choice.folders(discovered: FolderDiscovery().discover()) {
        let state = choice.isEnabled(folder.path) ? "on " : "off"
        let kind = folder.kind == .agentWorktrees ? "worktrees" : "code     "
        print("\(state) \(kind) \(FileUtils.abbreviate(folder.path))  [\(folder.sources.map(\.rawValue).joined(separator: ", ")); \(folder.projectCount) project\(folder.projectCount == 1 ? "" : "s")]")
    }
    exit(0)
}

// `DevSweep --scan` prints what a scan finds and exits. It never deletes anything.
if CommandLine.arguments.contains("--scan") {
    let result = ScanEngine(settings: Prefs.settings).scan { message in
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
    for category in ItemCategory.allCases {
        let items = result.candidates.filter { $0.category == category }
        guard !items.isEmpty else { continue }
        print("\n== \(category.rawValue)")
        for item in items {
            let size = item.sizeBytes.map(ByteFormat.string) ?? "-"
            let mark = switch item.verdict { case .safe: "SAFE  "; case .review: "REVIEW"; case .keep: "KEEP  " }
            print("\(mark) \(size.padding(toLength: 10, withPad: " ", startingAt: 0)) \(item.title)")
            print("       \(item.reason)")
        }
    }
    let safe = result.candidates.filter { $0.verdict == .safe && $0.isActionable }
    print("\nSafe to clean: \(ByteFormat.string(safe.compactMap(\.sizeBytes).reduce(0, +))) in \(safe.count) items")
    if !result.githubAvailable { print("GitHub CLI not available or not signed in: PR status unknown.") }
    exit(0)
}

DevSweepApp.main()
