import AppKit
import Darwin
import SwiftUI

enum Metric: String, CaseIterable, Identifiable {
    case cpu, memory, gpu

    var id: Self { self }
    var title: String {
        switch self {
        case .cpu: "CPU"
        case .memory: "Memory"
        case .gpu: "GPU"
        }
    }
}

struct Sample: Sendable {
    var cpu: CPUStats
    var memory: MemoryStats
    var gpu: GPUStats?
    var processes: ProcessSample?
}

/// Does all the reading off the main thread. The per-process sweep is the
/// costly part, so it only runs while the panel is open.
actor Sampler {
    private var system = SystemSampler()
    private var gpu = GPUSampler()
    private var processes = ProcessSampler()

    func sample(includeProcesses: Bool) -> Sample {
        let cpu = system.cpu()
        let memory = system.memory()
        let (gpuStats, gpuByPID) = gpu.sample(includeClients: includeProcesses)
        guard includeProcesses else {
            processes.reset()
            return Sample(cpu: cpu, memory: memory, gpu: gpuStats, processes: nil)
        }
        return Sample(cpu: cpu, memory: memory, gpu: gpuStats, processes: processes.sample(gpuPercentByPID: gpuByPID))
    }
}

@MainActor
final class StatsStore: ObservableObject {
    struct State {
        var cpu = CPUStats()
        var memory = MemoryStats()
        var gpu: GPUStats?
        var apps: [AppUsage] = []
        var processCount = 0
        var cpuHistory: [Double] = []
        var memoryHistory: [Double] = []
        var gpuHistory: [Double] = []
    }

    static let historyLength = 60

    @Published private(set) var state = State()
    @Published private(set) var menuBarImage = MenuBarImage.make(cpu: 0, memory: 0, gpu: nil)
    @Published var metric = Metric.cpu
    /// The app whose row is asking "Force quit?", if any.
    @Published var confirmingAppID: String?

    private let sampler = Sampler()
    private var loop: Task<Void, Never>?
    private(set) var isPanelOpen = false
    private var lastHistoryTime: UInt64 = 0

    init(autostart: Bool = true) {
        if autostart { restartLoop() }
    }

    func setPanelOpen(_ open: Bool) {
        guard open != isPanelOpen else { return }
        isPanelOpen = open
        if !open { confirmingAppID = nil }
        if open { restartLoop() }  // sample now instead of waiting out the sleep
    }

    /// Apps ordered by the given metric, biggest first.
    func topApps(by metric: Metric, limit: Int) -> [AppUsage] {
        let sorted = state.apps.sorted { a, b in
            let (x, y) = (Self.value(of: a, metric), Self.value(of: b, metric))
            return x != y ? x > y : a.memory > b.memory
        }
        let visible = metric == .gpu ? sorted.filter { $0.gpu >= 0.05 } : sorted
        return Array(visible.prefix(limit))
    }

    static func value(of app: AppUsage, _ metric: Metric) -> Double {
        switch metric {
        case .cpu: app.cpu
        case .memory: Double(app.memory)
        case .gpu: app.gpu
        }
    }

    // MARK: Quitting apps

    /// Kills every process of the app at once. Each pid is checked against the
    /// path it had when sampled, so a pid reused since then is left alone.
    func forceQuit(_ app: AppUsage) {
        guard app.canForceQuit, !isDemo else { return }
        for target in app.targets where executablePath(of: target.pid) == target.path {
            kill(target.pid, SIGKILL)
        }
        refreshSoon()
    }

    /// Asks the app to quit the normal way, so it can save first.
    func quit(_ app: AppUsage) {
        guard app.canForceQuit, !isDemo, let bundle = app.bundlePath else { return }
        for running in NSWorkspace.shared.runningApplications where running.bundleURL?.path == bundle {
            running.terminate()
        }
        refreshSoon()
    }

    // MARK: Demo data

    private var isDemo = false

    /// Swaps the live readings for fixed sample data, so a screenshot shows no real
    /// apps. Sampling stops, and quitting is switched off, for the rest of the run.
    func showDemoData() {
        isDemo = true
        loop?.cancel()

        func wave(_ base: Double, _ swing: Double, _ speed: Double) -> [Double] {
            (0..<Self.historyLength).map { base + swing * sin(Double($0) * speed) * cos(Double($0) * speed * 0.37) }
        }
        func app(_ name: String, _ bundle: String?, cpu: Double, gb: Double, gpu: Double = 0, count: Int = 1, system: Bool = false) -> AppUsage {
            AppUsage(
                id: bundle ?? "exec:" + name, name: name, bundlePath: bundle, executablePath: bundle ?? "",
                cpu: cpu, memory: UInt64(gb * 1_073_741_824), gpu: gpu, processCount: count,
                // A pid that cannot exist: these rows show the quit button but can never signal anything.
                targets: system ? [] : [KillTarget(pid: .max, path: "demo")], isProtected: system)
        }
        let gigabyte: UInt64 = 1_073_741_824
        var demo = State()
        demo.cpu = CPUStats(total: 0.27, user: 0.21, system: 0.06, perCore: [0.82, 0.64, 0.71, 0.38, 0.22, 0.31, 0.12, 0.09, 0.05, 0.04])
        demo.memory = MemoryStats(
            total: 32 * gigabyte, app: 11 * gigabyte + gigabyte / 2, wired: 3 * gigabyte, compressed: 2 * gigabyte,
            cached: 9 * gigabyte, swapUsed: 0, pressure: .normal)
        demo.gpu = GPUStats(name: "Apple M4 Pro", utilization: 0.18, memoryInUse: gigabyte + gigabyte / 4)
        demo.cpuHistory = wave(0.30, 0.16, 0.31)
        demo.memoryHistory = wave(0.50, 0.03, 0.12)
        demo.gpuHistory = wave(0.20, 0.12, 0.45)
        demo.processCount = 612
        demo.apps = [
            app("Safari", "/Applications/Safari.app", cpu: 86.4, gb: 3.42, gpu: 6.1, count: 14),
            app("Photos", "/System/Applications/Photos.app", cpu: 41.7, gb: 1.87, gpu: 9.3, count: 3),
            app("WindowServer", nil, cpu: 22.3, gb: 0.31, gpu: 2.4, system: true),
            app("Music", "/System/Applications/Music.app", cpu: 9.8, gb: 0.42, count: 2),
            app("Mail", "/System/Applications/Mail.app", cpu: 4.1, gb: 0.61, count: 4),
            app("Maps", "/System/Applications/Maps.app", cpu: 3.6, gb: 0.74, gpu: 1.2, count: 2),
            app("Notes", "/System/Applications/Notes.app", cpu: 1.2, gb: 0.28),
            app("Finder", "/System/Library/CoreServices/Finder.app", cpu: 0.6, gb: 0.19),
        ]
        state = demo
        menuBarImage = MenuBarImage.make(cpu: demo.cpu.total, memory: demo.memory.usedFraction, gpu: demo.gpu?.utilization)
    }

    // MARK: Sampling

    /// One sample outside the loop, for the command-line modes.
    func sampleOnce(includeProcesses: Bool) async {
        isPanelOpen = includeProcesses
        apply(await sampler.sample(includeProcesses: includeProcesses))
    }

    private func refreshSoon() {
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            restartLoop()
        }
    }

    private func restartLoop() {
        guard !isDemo else { return }
        loop?.cancel()
        loop = Task {
            var isFirst = true
            while !Task.isCancelled {
                let open = isPanelOpen
                let sample = await sampler.sample(includeProcesses: open)
                if Task.isCancelled { return }
                apply(sample)
                // Per-app CPU needs two readings, so follow the first one quickly.
                let pause: Duration = open && isFirst ? .milliseconds(800) : .seconds(2)
                isFirst = false
                try? await Task.sleep(for: pause)
            }
        }
    }

    private func apply(_ sample: Sample) {
        var next = state
        next.cpu = sample.cpu
        next.memory = sample.memory
        next.gpu = sample.gpu
        if let processes = sample.processes {
            // The first sweep after opening has no CPU rates yet. Keep the
            // previous list for that moment rather than flash a row of zeros.
            if processes.hasRates || next.apps.isEmpty {
                next.apps = processes.apps
            }
            next.processCount = processes.processCount
        }

        let now = uptimeNanoseconds()
        if now - lastHistoryTime > 1_500_000_000 {
            lastHistoryTime = now
            Self.push(sample.cpu.total, onto: &next.cpuHistory)
            Self.push(sample.memory.usedFraction, onto: &next.memoryHistory)
            Self.push(sample.gpu?.utilization ?? 0, onto: &next.gpuHistory)
        }
        state = next

        menuBarImage = MenuBarImage.make(
            cpu: sample.cpu.total, memory: sample.memory.usedFraction, gpu: sample.gpu?.utilization)
    }

    private static func push(_ value: Double, onto history: inout [Double]) {
        history.append(value)
        if history.count > historyLength { history.removeFirst(history.count - historyLength) }
    }
}

// MARK: - Menu bar label

enum MenuBarImage {
    /// Three small columns, a caption over a value. Drawn as a template image
    /// so the menu bar tints it for light, dark and highlighted states.
    static func make(cpu: Double, memory: Double, gpu: Double?) -> NSImage {
        let columns: [(String, String)] = [
            ("CPU", Format.percent(cpu)),
            ("MEM", Format.percent(memory)),
            ("GPU", gpu.map(Format.percent) ?? "–"),
        ]
        let columnWidth: CGFloat = 29
        let size = NSSize(width: columnWidth * CGFloat(columns.count), height: 22)

        let image = NSImage(size: size, flipped: false) { _ in
            let centered = NSMutableParagraphStyle()
            centered.alignment = .center
            let captionStyle: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 7, weight: .semibold),
                .foregroundColor: NSColor.black.withAlphaComponent(0.75),
                .kern: 0.4,
                .paragraphStyle: centered,
            ]
            let valueStyle: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                .foregroundColor: NSColor.black,
                .paragraphStyle: centered,
            ]
            for (index, column) in columns.enumerated() {
                let x = CGFloat(index) * columnWidth
                column.0.draw(in: NSRect(x: x, y: 12.5, width: columnWidth, height: 9), withAttributes: captionStyle)
                column.1.draw(in: NSRect(x: x, y: -0.5, width: columnWidth, height: 14), withAttributes: valueStyle)
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}

// MARK: - Number formatting

enum Format {
    /// A 0...1 fraction as "42%".
    static func percent(_ fraction: Double) -> String {
        "\(Int((fraction * 100).rounded()))%"
    }

    /// A per-app load, already in percent: "3.4%" or "212%".
    static func load(_ percent: Double) -> String {
        percent >= 100 ? String(format: "%.0f%%", percent) : String(format: "%.1f%%", percent)
    }

    /// Gigabytes without the unit, and without a pointless ".0": "30.1", "48".
    static func gigabytes(_ bytes: UInt64) -> String {
        let value = Double(bytes) / 1_073_741_824
        let text = String(format: "%.1f", value)
        return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }

    /// Bytes in binary units, like Activity Monitor.
    static func bytes(_ bytes: UInt64) -> String {
        let megabytes = Double(bytes) / 1_048_576
        if megabytes < 1 { return "0 MB" }
        if megabytes < 1000 { return String(format: "%.0f MB", megabytes) }
        let gigabytes = megabytes / 1024
        return String(format: gigabytes < 10 ? "%.2f GB" : "%.1f GB", gigabytes)
    }
}
