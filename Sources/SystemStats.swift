import Darwin
import Foundation
import IOKit

// MARK: - Values

/// Whole-machine CPU load. Every field is a fraction, 0...1.
struct CPUStats: Sendable, Equatable {
    var total = 0.0
    var user = 0.0
    var system = 0.0
    var perCore: [Double] = []
}

/// Physical memory, split the way Activity Monitor splits it. Bytes.
struct MemoryStats: Sendable, Equatable {
    enum Pressure: Sendable { case normal, warning, critical }

    var total: UInt64 = 0
    var app: UInt64 = 0
    var wired: UInt64 = 0
    var compressed: UInt64 = 0
    var cached: UInt64 = 0
    var swapUsed: UInt64 = 0
    var pressure = Pressure.normal

    var used: UInt64 { app + wired + compressed }
    var free: UInt64 { total > used + cached ? total - used - cached : 0 }
    var usedFraction: Double { total == 0 ? 0 : Double(used) / Double(total) }
}

struct GPUStats: Sendable, Equatable {
    var name: String
    var utilization: Double  // 0...1
    var memoryInUse: UInt64  // bytes
}

func uptimeNanoseconds() -> UInt64 {
    clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
}

// MARK: - CPU and memory

struct SystemSampler {
    private struct CoreTicks {
        var user: UInt32, system: UInt32, idle: UInt32, nice: UInt32
    }

    private let host = mach_host_self()
    private var previous: [CoreTicks] = []
    private var last = CPUStats()

    mutating func cpu() -> CPUStats {
        var coreCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        let result = host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &coreCount, &info, &infoCount)
        guard result == KERN_SUCCESS, let info else { return last }
        defer {
            let size = vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), size)
        }

        let current = (0..<Int(coreCount)).map { core -> CoreTicks in
            let base = core * Int(CPU_STATE_MAX)
            return CoreTicks(
                user: UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]),
                system: UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]),
                idle: UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]),
                nice: UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]))
        }
        guard previous.count == current.count else {
            previous = current
            return last
        }

        var perCore: [Double] = []
        var user = 0.0, system = 0.0, all = 0.0
        for (now, before) in zip(current, previous) {
            let u = Double(now.user &- before.user) + Double(now.nice &- before.nice)
            let s = Double(now.system &- before.system)
            let i = Double(now.idle &- before.idle)
            let sum = u + s + i
            perCore.append(sum > 0 ? (u + s) / sum : 0)
            user += u
            system += s
            all += sum
        }
        // Two samples taken almost together give a noisy ratio: keep the last
        // reading, and the old baseline, until a real interval has passed.
        guard all >= Double(coreCount) * 20 else { return last }

        previous = current
        last = CPUStats(total: (user + system) / all, user: user / all, system: system / all, perCore: perCore)
        return last
    }

    func memory() -> MemoryStats {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return MemoryStats() }

        var pageSize: vm_size_t = 0
        host_page_size(host, &pageSize)
        let page = UInt64(pageSize)
        let purgeable = UInt64(stats.purgeable_count)
        let anonymous = UInt64(stats.internal_page_count)

        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0)

        var level: Int32 = 1
        var levelSize = MemoryLayout<Int32>.size
        sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &levelSize, nil, 0)

        return MemoryStats(
            total: ProcessInfo.processInfo.physicalMemory,
            app: (anonymous > purgeable ? anonymous - purgeable : 0) * page,
            wired: UInt64(stats.wire_count) * page,
            compressed: UInt64(stats.compressor_page_count) * page,
            cached: (UInt64(stats.external_page_count) + purgeable) * page,
            swapUsed: swap.xsu_used,
            pressure: level >= 4 ? .critical : level >= 2 ? .warning : .normal)
    }
}

// MARK: - GPU

/// Reads the GPU driver's own counters from the I/O Registry. There is no
/// public API for GPU load; these are the numbers Activity Monitor shows.
struct GPUSampler {
    private var previousClientTime: [UInt64: UInt64] = [:]  // registry entry ID -> GPU ns
    private var previousTime: UInt64 = 0

    mutating func reset() {
        previousClientTime.removeAll()
        previousTime = 0
    }

    /// - Returns: the busiest GPU, and when `includeClients` is set and a
    ///   baseline exists, each process's share of GPU time in percent.
    mutating func sample(includeClients: Bool) -> (gpu: GPUStats?, percentByPID: [pid_t: Double]) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else {
            return (nil, [:])
        }
        defer { IOObjectRelease(iterator) }

        var best: GPUStats?
        var clientTime: [UInt64: UInt64] = [:]
        var clientPID: [UInt64: pid_t] = [:]

        while case let accelerator = IOIteratorNext(iterator), accelerator != 0 {
            defer { IOObjectRelease(accelerator) }
            if let stats = property(accelerator, "PerformanceStatistics") as? [String: Any],
               let percent = (stats["Device Utilization %"] as? NSNumber)?.doubleValue {
                let gpu = GPUStats(
                    name: modelName(accelerator),
                    utilization: min(max(percent / 100, 0), 1),
                    memoryInUse: (stats["In use system memory"] as? NSNumber)?.uint64Value ?? 0)
                if best == nil || gpu.utilization > best!.utilization { best = gpu }
            }
            if includeClients {
                readClients(of: accelerator, time: &clientTime, pid: &clientPID)
            }
        }

        guard includeClients else {
            reset()
            return (best, [:])
        }

        let now = uptimeNanoseconds()
        var percentByPID: [pid_t: Double] = [:]
        if previousTime != 0, now > previousTime {
            let elapsed = Double(now - previousTime)
            for (id, time) in clientTime {
                guard let before = previousClientTime[id], time > before, let pid = clientPID[id] else { continue }
                percentByPID[pid, default: 0] += Double(time - before) / elapsed * 100
            }
        }
        previousClientTime = clientTime
        previousTime = now
        return (best, percentByPID)
    }

    private func readClients(of accelerator: io_registry_entry_t, time: inout [UInt64: UInt64], pid: inout [UInt64: pid_t]) {
        var children: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &children) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(children) }

        while case let client = IOIteratorNext(children), client != 0 {
            defer { IOObjectRelease(client) }
            // "pid 15079, WindowServer"
            guard let creator = property(client, "IOUserClientCreator") as? String,
                  let number = creator.dropFirst(4).split(separator: ",").first,
                  let owner = pid_t(number),
                  let usage = property(client, "AppUsage") as? [[String: Any]] else { continue }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(client, &id) == KERN_SUCCESS else { continue }
            time[id] = usage.reduce(0) { $0 + (($1["accumulatedGPUTime"] as? NSNumber)?.uint64Value ?? 0) }
            pid[id] = owner
        }
    }

    private func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private func modelName(_ entry: io_registry_entry_t) -> String {
        switch property(entry, "model") {
        case let name as String:
            return name
        case let data as Data:
            return String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
        default:
            return "GPU"
        }
    }
}
