import Darwin
import Foundation

/// The app that macOS holds responsible for a process: Safari for a WebKit
/// content process, for example. Private, but stable and long used by tools.
@_silgen_name("responsibility_get_pid_responsible_for_pid")
private func responsiblePID(for pid: pid_t) -> pid_t

/// One process this user is allowed to signal. The path is checked again
/// right before a kill, so a recycled pid is never hit.
struct KillTarget: Sendable, Equatable {
    let pid: pid_t
    let path: String
}

/// An app together with all of its helper processes, or a group of bare
/// executables that share a name.
struct AppUsage: Identifiable, Sendable, Equatable {
    let id: String
    var name: String
    var bundlePath: String?
    var executablePath: String
    var cpu = 0.0           // percent of one core, so it can pass 100
    var memory: UInt64 = 0  // bytes
    var gpu = 0.0           // percent of GPU time
    var processCount = 0
    var targets: [KillTarget] = []
    var isProtected = false

    var canForceQuit: Bool { !isProtected && !targets.isEmpty }
}

struct ProcessSample: Sendable {
    var apps: [AppUsage]
    var processCount: Int
    /// False on the first sample after a reset: CPU needs two readings.
    var hasRates: Bool
}

func executablePath(of pid: pid_t) -> String {
    var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
    return length > 0 ? String(cString: buffer) : ""
}

struct ProcessSampler {
    private struct Identity {
        /// Start time, or for system processes a hash of the command: tells a
        /// recycled pid from the process that had it before.
        let stamp: UInt64
        let path: String
        let key: String
        let name: String
        let bundlePath: String?
    }

    /// Killing these logs the user out or takes the whole screen down.
    private static let protectedNames: Set<String> = ["kernel_task", "launchd", "loginwindow", "WindowServer"]

    private let ownPID = getpid()
    private let ownBundle = Bundle.main.bundlePath
    private let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    private var identities: [pid_t: Identity] = [:]
    private var previousCPU: [pid_t: UInt64] = [:]  // nanoseconds
    private var previousTime: UInt64 = 0

    mutating func reset() {
        previousCPU.removeAll()
        previousTime = 0
    }

    mutating func sample(gpuPercentByPID: [pid_t: Double]) -> ProcessSample {
        let pids = allPIDs()
        let now = uptimeNanoseconds()
        let elapsed = previousTime != 0 && now > previousTime ? Double(now - previousTime) : 0

        var cpuTime: [pid_t: UInt64] = [:]
        var memory: [pid_t: UInt64] = [:]
        var stamp: [pid_t: UInt64] = [:]
        var unreadable: Set<pid_t> = [0]  // kernel_task

        for pid in pids {
            var usage = rusage_info_v4()
            let status = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
                }
            }
            if status == 0 {
                // Mach ticks, not nanoseconds, on Apple silicon.
                let ticks = usage.ri_user_time + usage.ri_system_time
                cpuTime[pid] = ticks * UInt64(timebase.numer) / UInt64(timebase.denom)
                memory[pid] = usage.ri_phys_footprint
                stamp[pid] = usage.ri_proc_start_abstime
            } else {
                unreadable.insert(pid)
            }
        }

        // The kernel only gives usage for the user's own processes. `ps` is
        // allowed to see the rest, so system processes still show up.
        var fallbackNames: [pid_t: String] = [:]
        for row in systemProcessRows() where unreadable.contains(row.pid) {
            cpuTime[row.pid] = row.cpuTime
            memory[row.pid] = row.residentBytes
            stamp[row.pid] = UInt64(truncatingIfNeeded: row.command.hashValue)
            fallbackNames[row.pid] = row.command
        }

        var groups: [String: AppUsage] = [:]
        var live: [pid_t: Identity] = [:]
        for pid in cpuTime.keys {
            let identity: Identity
            if let known = identities[pid], known.stamp == stamp[pid] {
                identity = known
            } else {
                identity = identify(pid: pid, stamp: stamp[pid] ?? 0, fallbackName: fallbackNames[pid])
            }
            live[pid] = identity
            let path = identity.path

            var group = groups[identity.key] ?? AppUsage(
                id: identity.key, name: identity.name, bundlePath: identity.bundlePath, executablePath: path)
            if elapsed > 0, let now = cpuTime[pid], let before = previousCPU[pid], now > before {
                group.cpu += Double(now - before) / elapsed * 100
            }
            group.memory += memory[pid] ?? 0
            group.gpu += gpuPercentByPID[pid] ?? 0
            group.processCount += 1
            if !unreadable.contains(pid), pid != ownPID, !path.isEmpty {
                group.targets.append(KillTarget(pid: pid, path: path))
            }
            if pid == ownPID || identity.bundlePath == ownBundle || Self.protectedNames.contains(identity.name) {
                group.isProtected = true
            }
            groups[identity.key] = group
        }

        identities = live
        previousCPU = cpuTime
        previousTime = now
        return ProcessSample(apps: Array(groups.values), processCount: cpuTime.count, hasRates: elapsed > 0)
    }

    // MARK: Grouping

    private func identify(pid: pid_t, stamp: UInt64, fallbackName: String?) -> Identity {
        let path = executablePath(of: pid)
        if let bundle = outermostApp(in: path) {
            return appIdentity(stamp: stamp, path: path, bundle: bundle)
        }
        // An XPC service outside any app belongs to the app it works for.
        if path.contains(".xpc/") {
            let owner = responsiblePID(for: pid)
            if owner > 0, owner != pid, let bundle = outermostApp(in: executablePath(of: owner)) {
                return appIdentity(stamp: stamp, path: path, bundle: bundle)
            }
        }
        var name = (path as NSString).lastPathComponent
        // Tools installed as "…/versions/2.1.340" are known by the name they were launched with.
        if name.allSatisfy({ $0.isNumber || $0 == "." }), let launched = launchName(of: pid) { name = launched }
        if name.isEmpty { name = ((fallbackName ?? "") as NSString).lastPathComponent }
        if name.isEmpty { name = "pid \(pid)" }
        return Identity(stamp: stamp, path: path, key: "exec:" + name, name: name, bundlePath: nil)
    }

    private func appIdentity(stamp: UInt64, path: String, bundle: String) -> Identity {
        let name = ((bundle as NSString).lastPathComponent as NSString).deletingPathExtension
        return Identity(stamp: stamp, path: path, key: bundle, name: name, bundlePath: bundle)
    }

    /// The last path component of argv[0].
    private func launchName(of pid: pid_t) -> String? {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        // Layout: argc, the executable path, zero padding, then argv[0].
        var index = MemoryLayout<Int32>.size
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        let start = index
        while index < size, buffer[index] != 0 { index += 1 }
        guard start < index else { return nil }
        let name = (String(decoding: buffer[start..<index], as: UTF8.self) as NSString).lastPathComponent
        return name.isEmpty ? nil : name
    }

    /// "/Applications/Slack.app/Contents/Frameworks/Slack Helper.app/…" -> "/Applications/Slack.app"
    private func outermostApp(in path: String) -> String? {
        guard let range = path.range(of: ".app/") else { return nil }
        return String(path[..<range.lowerBound]) + ".app"
    }

    // MARK: Reading

    private func allPIDs() -> [pid_t] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard count > 0 else { return [] }
        return pids.prefix(Int(count)).filter { $0 > 0 }
    }

    private struct SystemRow {
        let pid: pid_t
        let cpuTime: UInt64  // nanoseconds
        let residentBytes: UInt64
        let command: String
    }

    private func systemProcessRows() -> [SystemRow] {
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-axo", "pid=,time=,rss=,comm="]
        ps.environment = ["LC_ALL": "C"]  // keep the decimal point a point
        let output = Pipe()
        ps.standardOutput = output
        ps.standardError = FileHandle.nullDevice
        do { try ps.run() } catch { return [] }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()

        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
            let fields = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard fields.count >= 3, let pid = pid_t(fields[0]), let kilobytes = UInt64(fields[2]) else { return nil }
            let command = fields.count > 3 ? fields[3].trimmingCharacters(in: .whitespaces) : ""
            return SystemRow(pid: pid, cpuTime: cpuNanoseconds(fields[1]), residentBytes: kilobytes * 1024, command: command)
        }
    }

    /// Parses ps's accumulated CPU time: "12:34.56", or "1:02:03.45" once it has hours.
    private func cpuNanoseconds(_ text: Substring) -> UInt64 {
        var seconds = 0.0
        for part in text.replacingOccurrences(of: ",", with: ".").split(whereSeparator: { $0 == ":" || $0 == "-" }) {
            seconds = seconds * 60 + (Double(part) ?? 0)
        }
        return UInt64(seconds * 1_000_000_000)
    }
}
