import Foundation

public enum FileUtils {
    static var fm: FileManager { FileManager.default }

    /// Folders that hold generated files. Skipped when looking for recent changes,
    /// because builds and installs touch them without anyone editing anything.
    public static let generatedDirNames: Set<String> = [
        "node_modules", ".git", ".next", ".turbo", "DerivedData", ".build", "build", "dist",
        "Pods", ".cache", ".venv", "venv", "target", "__pycache__", ".gradle", ".expo",
        "ModuleCache.noindex", ".swiftpm", ".pnpm-store",
    ]

    public static func expand(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }

    /// The real path with symlinks resolved (`/tmp/x` → `/private/tmp/x`).
    /// Unlike `URL.resolvingSymlinksInPath`, this keeps the `/private` prefix.
    public static func canonical(_ path: String) -> String {
        let expanded = expand(path)
        if let resolved = realpath(expanded, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        // The path doesn't exist (any more): resolve the parent instead.
        let parent = (expanded as NSString).deletingLastPathComponent
        if parent != expanded, !parent.isEmpty, let resolved = realpath(parent, nil) {
            defer { free(resolved) }
            return String(cString: resolved) + "/" + (expanded as NSString).lastPathComponent
        }
        return URL(fileURLWithPath: expanded).standardized.path
    }

    /// `~/Code/x` instead of `/Users/name/Code/x`.
    public static func abbreviate(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    /// Case-insensitive, like the default APFS format: `~/code` and `~/Code` are the same folder.
    public static func isSameOrUnder(_ path: String, _ root: String) -> Bool {
        let p = path.lowercased()
        let r = root.lowercased()
        return p == r || p.hasPrefix(r.hasSuffix("/") ? r : r + "/")
    }

    public static func isStrictlyUnder(_ path: String, _ root: String) -> Bool {
        path.lowercased() != root.lowercased() && isSameOrUnder(path, root)
    }

    public static func exists(_ path: String) -> Bool {
        fm.fileExists(atPath: path)
    }

    public static func isDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    public static func isSymlink(_ path: String) -> Bool {
        (try? fm.attributesOfItem(atPath: path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    public static func ownerID(_ path: String) -> UInt32? {
        (try? fm.attributesOfItem(atPath: path)[.ownerAccountID] as? NSNumber)?.uint32Value
    }

    public static func modificationDate(_ path: String) -> Date? {
        (try? fm.attributesOfItem(atPath: path)[.modificationDate]) as? Date
    }

    /// Full paths of a folder's direct children, hidden ones included.
    public static func children(_ path: String) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: path)) ?? []).sorted().map { path + "/" + $0 }
    }

    /// Size on disk in bytes, as `du` reports it. Hard-linked files are counted
    /// once per call, so pnpm `node_modules` can still overstate what deleting frees.
    public static func allocatedSize(_ path: String) -> Int64? {
        let result = Shell.run("du", ["-skx", path], timeout: 300)
        guard let first = result.stdout.split(whereSeparator: { $0 == "\t" || $0 == " " }).first,
              let kb = Int64(first) else { return nil }
        return kb * 1024
    }

    public struct Activity {
        public let newest: Date?
        /// The walk stopped early (too many files), so something newer may exist.
        public let truncated: Bool
    }

    /// The newest modification time of anything inside `root`, skipping generated folders.
    public static func newestModification(
        in root: String,
        excluding: Set<String> = generatedDirNames,
        maxDepth: Int = 64,
        maxEntries: Int = 200_000
    ) -> Date? {
        activity(in: root, excluding: excluding, maxDepth: maxDepth, maxEntries: maxEntries).newest
    }

    public static func activity(
        in root: String,
        excluding: Set<String> = generatedDirNames,
        maxDepth: Int = 64,
        maxEntries: Int = 200_000
    ) -> Activity {
        var newest = modificationDate(root)
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey, .isSymbolicLinkKey]
        guard let enumerator = fm.enumerator(
            at: URL(fileURLWithPath: root),
            includingPropertiesForKeys: keys,
            options: [],
            errorHandler: { _, _ in true }
        ) else { return Activity(newest: newest, truncated: false) }

        var count = 0
        var truncated = false
        for case let url as URL in enumerator {
            count += 1
            if count > maxEntries {
                truncated = true
                break
            }
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isSymbolicLink == true { continue }
            if values?.isDirectory == true {
                if excluding.contains(url.lastPathComponent) {
                    enumerator.skipDescendants()
                    continue
                }
                if enumerator.level >= maxDepth {
                    enumerator.skipDescendants()
                    truncated = true
                }
            }
            if let date = values?.contentModificationDate, date > (newest ?? .distantPast) {
                newest = date
            }
        }
        return Activity(newest: newest, truncated: truncated)
    }

    public enum WalkDecision { case descend, skip }

    /// Visits folders under `root` breadth-first, up to `maxDepth` levels down.
    /// Symlinks, hidden folders and generated folders aren't entered.
    public static func walkDirectories(
        _ root: String,
        maxDepth: Int,
        visit: (_ path: String, _ depth: Int) -> WalkDecision
    ) {
        var queue: [(String, Int)] = [(root, 0)]
        var index = 0
        while index < queue.count {
            let (dir, depth) = queue[index]
            index += 1
            guard depth < maxDepth else { continue }
            for child in children(dir) {
                let name = (child as NSString).lastPathComponent
                guard isDirectory(child), !isSymlink(child) else { continue }
                if visit(child, depth + 1) == .skip { continue }
                if name.hasPrefix(".") || generatedDirNames.contains(name) { continue }
                queue.append((child, depth + 1))
            }
        }
    }

    /// Free space of the data volume.
    /// `free` is what Finder and System Settings show: free space plus what macOS can
    /// purge on request (caches, iCloud copies). `freeNow` is free right now, as `df` reports it.
    public static func diskSpace() -> (free: Int64, freeNow: Int64, total: Int64) {
        let keys: Set<URLResourceKey> = [
            .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey, .volumeTotalCapacityKey,
        ]
        let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: keys)
        let now = Int64(values?.volumeAvailableCapacity ?? 0)
        let important = values?.volumeAvailableCapacityForImportantUsage ?? now
        return (max(important, now), now, Int64(values?.volumeTotalCapacity ?? 0))
    }

    public static func idleDays(since date: Date?, now: Date = Date()) -> Double? {
        guard let date else { return nil }
        return max(0, now.timeIntervalSince(date) / 86_400)
    }
}
