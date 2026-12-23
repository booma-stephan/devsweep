import Foundation

/// Simulators, simulator runtimes, SwiftUI preview simulators and Xcode archives.
public struct XcodeScanner {
    static let simulatorPrefix = "xcode:sim:"
    static let runtimePrefix = "xcode:runtime:"
    static let previewPrefix = "xcode:previews:"

    let settings: ScanSettings
    let processes: ProcessSnapshot
    let now: Date

    public init(settings: ScanSettings, processes: ProcessSnapshot, now: Date = Date()) {
        self.settings = settings
        self.processes = processes
        self.now = now
    }

    public func scan() -> [Candidate] {
        simctlItems() + archives()
    }

    /// Everything that is cleaned through `simctl`. Also used to look again right before cleaning.
    func simctlItems() -> [Candidate] {
        guard Toolchain.hasDeveloperTools else { return [] }
        let result = Shell.run("xcrun", ["simctl", "list", "devices", "-j"], timeout: 60)
        // Without the device list, nobody knows what's booted: list nothing.
        guard result.ok, let devices = SimctlDevices.parse(result.stdout) else { return [] }
        let runtimes = Shell.run("xcrun", ["simctl", "runtime", "list", "-j"], timeout: 60)
        return simulators(devices)
            + (runtimes.ok ? self.runtimes(SimctlRuntime.parse(runtimes.stdout) ?? [], devices: devices) : [])
            + previews()
    }

    // MARK: Simulators

    func simulators(_ devices: [SimctlDevice]) -> [Candidate] {
        let root = FileUtils.expand("~/Library/Developer/CoreSimulator/Devices")
        // Unavailable simulators are one item of their own.
        return devices.filter(\.isAvailable).map { device in
            let path = root + "/" + device.udid
            let (verdict, reason) = judgeSimulator(device, path: path)
            return Candidate(
                id: Self.simulatorPrefix + device.udid,
                category: .xcode,
                title: "Simulator · \(device.name) (\(device.runtimeName))",
                detail: FileUtils.abbreviate(path),
                path: path,
                verdict: verdict,
                reason: reason,
                action: .command("xcrun", ["simctl", "erase", device.udid]),
                minSizeToShow: settings.minItemSizeBytes
            )
        }
    }

    /// Never safe: apps, sign-ins and test data in a simulator can't be rebuilt.
    func judgeSimulator(_ device: SimctlDevice, path: String) -> (Verdict, String) {
        if device.state != "Shutdown" {
            return (.keep, "It's running (\(device.state.lowercased())).")
        }
        if let user = processes.user(of: path) {
            return (.keep, "In use by \(user).")
        }
        let idle = FileUtils.idleDays(since: device.lastUsedAt, now: now)
        if let idle, idle < settings.minIdleDays {
            return (.keep, "Used \(Age.describe(days: idle)).")
        }
        let used = idle.map { "Last used \(Age.describe(days: $0))." } ?? "Last use unknown."
        return (.review, "\(used) Erasing resets it: its apps, sign-ins and test data are deleted, the simulator stays.")
    }

    // MARK: Runtimes

    func runtimes(_ runtimes: [SimctlRuntime], devices: [SimctlDevice]) -> [Candidate] {
        runtimes.filter(\.deletable).map { runtime in
            let users = devices.filter { $0.runtimeIdentifier == runtime.runtimeIdentifier }
            let isNewest = !runtimes.contains {
                $0.platform == runtime.platform && $0.version.compare(runtime.version, options: .numeric) == .orderedDescending
            }
            let verdict: Verdict, reason: String
            if users.contains(where: { $0.state != "Shutdown" }) {
                (verdict, reason) = (.keep, "A running simulator uses it.")
            } else if isNewest {
                (verdict, reason) = (.keep, "The newest runtime for its platform.")
            } else {
                let count = users.isEmpty ? "No simulator uses it."
                    : "\(WorktreeRules.plural(users.count, "simulator")) can't start without it."
                (verdict, reason) = (.review, "\(count) Xcode can download it again.")
            }
            return Candidate(
                id: Self.runtimePrefix + runtime.identifier,
                category: .xcode,
                title: "Simulator runtime · \(runtime.name)",
                sizeBytes: runtime.sizeBytes,
                verdict: verdict,
                reason: reason,
                action: .command("xcrun", ["simctl", "runtime", "delete", runtime.identifier]),
                measureSize: false
            )
        }
    }

    // MARK: Previews

    /// Xcode keeps separate simulators for SwiftUI previews and makes them again when needed.
    func previews() -> [Candidate] {
        let root = FileUtils.expand("~/Library/Developer/Xcode/UserData/Previews")
        return FileUtils.children(root).filter {
            // Some Xcode versions wrote the folder name URL-encoded, leaving a second copy.
            ["Simulator Devices", "Simulator%20Devices"].contains(($0 as NSString).lastPathComponent)
        }.compactMap { set in
            let list = Shell.run("xcrun", ["simctl", "--set", set, "list", "devices", "-j"], timeout: 60)
            guard list.ok, let devices = SimctlDevices.parse(list.stdout), !devices.isEmpty else { return nil }
            let (verdict, reason) = judgePreviews(devices, path: set)
            return Candidate(
                id: Self.previewPrefix + set,
                category: .xcode,
                title: "Xcode preview simulators (\(devices.count))",
                detail: FileUtils.abbreviate(set),
                path: set,
                verdict: verdict,
                reason: reason,
                action: .command("xcrun", ["simctl", "--set", set, "delete", "all"]),
                minSizeToShow: 50_000_000
            )
        }
    }

    func judgePreviews(_ devices: [SimctlDevice], path: String) -> (Verdict, String) {
        if processes.isRunning("Xcode") { return (.keep, "Xcode is open.") }
        if devices.contains(where: { $0.state != "Shutdown" }) { return (.keep, "A preview is running.") }
        if let user = processes.user(of: path) { return (.keep, "In use by \(user).") }
        let idle = FileUtils.idleDays(since: devices.compactMap(\.lastUsedAt).max(), now: now)
        if let idle, idle < 1 { return (.keep, "Used \(Age.describe(days: idle)).") }
        let used = idle.map { " Last used \(Age.describe(days: $0))." } ?? ""
        return (.safe, "Xcode makes them again; the next preview starts slower." + used)
    }

    // MARK: Archives

    func archives() -> [Candidate] {
        let root = FileUtils.expand("~/Library/Developer/Xcode/Archives")
        return FileUtils.children(root).filter(FileUtils.isDirectory).flatMap(FileUtils.children)
            .filter { $0.hasSuffix(".xcarchive") }
            .map { path in
                let idle = FileUtils.idleDays(since: FileUtils.modificationDate(path), now: now)
                let recent = idle.map { $0 < settings.minIdleDays } ?? false
                let made = idle.map { "Made \(Age.describe(days: $0))." } ?? ""
                return Candidate(
                    id: "xcode:archive:" + path,
                    category: .xcode,
                    title: "Archive · " + ((path as NSString).lastPathComponent as NSString).deletingPathExtension,
                    detail: FileUtils.abbreviate(path),
                    path: path,
                    verdict: recent ? .keep : .review,
                    reason: recent ? made
                        : "\(made) Can't be rebuilt exactly. You need it to read crash reports from that build or upload it again.",
                    action: .deletePath(path),
                    minSizeToShow: 50_000_000
                )
            }
    }
}

public struct SimctlDevice: Sendable, Equatable {
    public var udid: String
    public var name: String
    public var state: String
    public var isAvailable: Bool
    public var lastUsedAt: Date?
    public var runtimeIdentifier: String

    /// "iOS 27.3" from "com.apple.CoreSimulator.SimRuntime.iOS-27-3".
    var runtimeName: String {
        let parts = (runtimeIdentifier.split(separator: ".").last ?? "").split(separator: "-")
        guard let platform = parts.first else { return runtimeIdentifier }
        return "\(platform) " + parts.dropFirst().prefix { Int($0) != nil }.joined(separator: ".")
    }
}

enum SimctlDevices {
    /// Parses `simctl list devices -j`. Nil if it isn't what we expect.
    static func parse(_ json: String) -> [SimctlDevice]? {
        struct Raw: Decodable { let udid, name, state: String; let isAvailable: Bool?; let lastUsedAt: String? }
        struct Listing: Decodable { let devices: [String: [Raw]] }
        guard let listing = try? JSONDecoder().decode(Listing.self, from: Data(json.utf8)) else { return nil }
        let dates = ISO8601DateFormatter()
        return listing.devices.sorted { $0.key < $1.key }.flatMap { runtime, devices in
            devices.map {
                SimctlDevice(udid: $0.udid, name: $0.name, state: $0.state, isAvailable: $0.isAvailable ?? false,
                             lastUsedAt: $0.lastUsedAt.flatMap(dates.date(from:)), runtimeIdentifier: runtime)
            }
        }
    }
}

public struct SimctlRuntime: Sendable, Equatable {
    public var identifier: String
    public var runtimeIdentifier: String
    public var platform: String
    public var version: String
    public var sizeBytes: Int64?
    public var deletable: Bool

    var name: String {
        let platforms = ["iphonesimulator": "iOS", "watchsimulator": "watchOS", "appletvsimulator": "tvOS", "xrsimulator": "visionOS"]
        let key = platform.split(separator: ".").last.map(String.init) ?? platform
        return "\(platforms[key] ?? key) \(version)"
    }

    /// Parses `simctl runtime list -j`.
    static func parse(_ json: String) -> [SimctlRuntime]? {
        struct Raw: Decodable {
            let identifier: String
            let runtimeIdentifier, platformIdentifier, version: String?
            let sizeBytes: Int64?
            let deletable: Bool?
        }
        guard let listing = try? JSONDecoder().decode([String: Raw].self, from: Data(json.utf8)) else { return nil }
        return listing.values.compactMap { raw in
            guard let runtime = raw.runtimeIdentifier, let platform = raw.platformIdentifier, let version = raw.version else { return nil }
            return SimctlRuntime(identifier: raw.identifier, runtimeIdentifier: runtime, platform: platform,
                                 version: version, sizeBytes: raw.sizeBytes, deletable: raw.deletable ?? false)
        }.sorted { $0.identifier < $1.identifier }
    }
}
